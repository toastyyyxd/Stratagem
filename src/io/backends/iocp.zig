//! IOCP backend. One completion port per worker, created and polled on that
//! worker.
//!
//! Every socket and file handle is bound to a worker's completion port. The
//! kernel only delivers that handle's completions to that port, so ops for a
//! handle owned by another worker forward to its current owner, like epoll and
//! kqueue. A standing subscription moves by draining on the source and
//! reassociating its idle handle with the target port. File io uses native
//! overlapped ReadFile and WriteFile, so no sidecar is needed.
//!
//! `wake` posts a completion packet with a null OVERLAPPED, so the same wait
//! serves job wakeups, timers, and io completions.

const std = @import("std");
const request = @import("../request.zig");
const Request = request.Request;
const recv_subscription = @import("../recv_subscription.zig");
const accept_subscription = @import("../accept_subscription.zig");
const send = @import("../send.zig");
const RecvSubscription = recv_subscription.RecvSubscription;
const RecvEvent = recv_subscription.RecvEvent;
const AcceptSubscription = accept_subscription.AcceptSubscription;
const AcceptEvent = accept_subscription.AcceptEvent;
const SendOperation = send.SendOperation;
const SendEvent = send.SendEvent;
const sys = @import("../sys.zig").sys;
const sidecar = @import("../sidecar.zig");
const send_fallback = @import("../send_fallback.zig");
const buffer_pool = @import("../buffer_pool.zig");
const capabilities_mod = @import("../capabilities.zig");

const max_events = 64;
const ns_per_ms = std.time.ns_per_ms;
const infinite_ms: u32 = std.math.maxInt(u32);
const accept_buffer_len = 96;

/// One outstanding receive for a standing subscription. OVERLAPPED must be
/// first, so the completion pointer recovers the slot.
const RecvSlot = struct {
    overlapped: sys.Overlapped = .{},
    sub: *RecvSubscription = undefined,
    slab_id: u32 = 0,
    has_slab: bool = false,
    wsabuf: sys.WsaBuf = .{ .len = 0, .buf = undefined },
    bytes: u32 = 0,
    flags: u32 = 0,
    /// Kernel owns an outstanding WSARecv for this slot.
    pending: bool = false,
    /// The owner thread is inside the completion handler for this slot.
    handling: bool = false,
    next: ?*RecvSlot = null,
};

const AcceptSlot = struct {
    overlapped: sys.Overlapped = .{},
    sub: *AcceptSubscription = undefined,
    listener: sys.Handle = undefined,
    accept_socket: ?sys.Handle = null,
    address: [accept_buffer_len]u8 = undefined,
    pending: bool = false,
    handling: bool = false,
    next: ?*AcceptSlot = null,
};

pub const Driver = struct {
    port: ?sys.Handle = null,
    /// Link in the process-wide port-to-driver registry. A handle's current
    /// port identifies the driver that must run its operations.
    registry_next: ?*Driver = null,
    dispatch: Dispatch = undefined,
    dispatched: u32 = 0,
    inflight_count: usize = 0,
    pending_head: ?*Request = null,
    pending_tail: ?*Request = null,
    ready_head: ?*Request = null,
    ready_tail: ?*Request = null,
    timer_head: ?*Request = null,
    incoming: std.atomic.Value(?*Request) = .init(null),
    completions: [max_events]sys.Completion = undefined,
    sidecar: ?*sidecar.Sidecar = null,
    recv_subs: ?*RecvSubscription = null,
    accept_subs: ?*AcceptSubscription = null,
    recv_slots: ?*RecvSlot = null,
    accept_slots: ?*AcceptSlot = null,
    recv_event_head: ?*RecvSubscription = null,
    recv_event_tail: ?*RecvSubscription = null,
    accept_event_head: ?*AcceptSubscription = null,
    accept_event_tail: ?*AcceptSubscription = null,
    incoming_subs: std.atomic.Value(?*RecvSubscription) = .init(null),
    incoming_accepts: std.atomic.Value(?*AcceptSubscription) = .init(null),
    recv_active: std.atomic.Value(usize) = .init(0),
    accept_active: std.atomic.Value(usize) = .init(0),
    send_host: send_fallback.Host = undefined,

    pub const Dispatch = struct {
        ctx: ?*anyopaque,
        func: *const fn (ctx: ?*anyopaque, req: *Request) void,
        recv: ?*const fn (ctx: ?*anyopaque, sub: *RecvSubscription, event: RecvEvent) void = null,
        accept: ?*const fn (ctx: ?*anyopaque, sub: *AcceptSubscription, event: AcceptEvent) void = null,
        send: ?*const fn (ctx: ?*anyopaque, op: *SendOperation, event: SendEvent) void = null,
    };

    pub const Options = struct {
        dispatch: Dispatch,
        /// Unused, since file io is native overlapped io.
        sidecar: ?*sidecar.Sidecar = null,
    };

    /// Per-request scratch. OVERLAPPED must be first, because the kernel hands
    /// it back on completion and that address recovers this record.
    ///
    /// The union holds either a connect address or an AcceptEx address buffer.
    /// Both have to stay valid until the kernel completes the op.
    const Storage = extern struct {
        overlapped: sys.Overlapped = .{},
        req: *Request = undefined,
        pending_prev: ?*Request = null,
        pending_next: ?*Request = null,
        deadline_ns: u64 = 0,
        timer_next: ?*Request = null,
        data: extern union {
            addr: sys.SockaddrStorage,
            accept: [accept_buffer_len]u8,
        },
        wsabuf: sys.WsaBuf = .{ .len = 0, .buf = undefined },
        bytes: u32 = 0,
        flags: u32 = 0,
        accept_socket: ?sys.Handle = null,
        pending: u8 = 0,
    };

    comptime {
        std.debug.assert(@offsetOf(Storage, "overlapped") == 0);
        std.debug.assert(@sizeOf(Storage) <= request.storage_size);
        std.debug.assert(@offsetOf(RecvSlot, "overlapped") == 0);
        std.debug.assert(@offsetOf(AcceptSlot, "overlapped") == 0);
    }

    pub const needs_owner_routing = true;
    pub const needs_sidecar = false;

    pub fn init(self: *Driver, options: Options) !void {
        self.dispatch = options.dispatch;
        self.sidecar = options.sidecar;
        self.send_host = .init(.{
            .ctx = self,
            .emit = emitSendEvent,
            .cancel_request = cancelFallbackRequest,
        });
        try sys.wsaStartup();
        self.port = try sys.createCompletionPort();
        registerDriver(self);
    }

    pub fn deinit(self: *Driver) void {
        std.debug.assert(self.inflight_count == 0);
        std.debug.assert(self.recv_subs == null and self.accept_subs == null);
        std.debug.assert(self.recv_slots == null and self.accept_slots == null);
        std.debug.assert(self.recv_event_head == null and self.accept_event_head == null);
        std.debug.assert(self.send_host.count() == 0);
        unregisterDriver(self);
        self.send_host.engine.deinit();
        if (self.port) |port| sys.closeCompletionPort(port);
        self.port = null;
    }

    pub fn inflight(self: *const Driver) usize {
        return self.inflight_count;
    }

    /// Safe from any thread.
    pub fn wake(self: *Driver) void {
        if (self.port) |port| sys.postWake(port);
    }

    /// Start a standing receive subscription. IOCP has no kernel buffer groups,
    /// so the driver posts one overlapped WSARecv at a time into a slab from
    /// the subscription's tier. A completed read becomes a lease, and we arm
    /// the next read after its callback runs.
    pub fn startRecv(self: *Driver, io: request.IoContext, sub: *RecvSubscription) !void {
        if (self.dispatch.recv == null) return error.Unsupported;
        sub.lock();
        if (sub.state != .idle) {
            sub.unlock();
            return error.InvalidState;
        }
        if (sub.cancel_requested.load(.acquire)) {
            sub.state = .done;
            sub.unlock();
            return error.Canceled;
        }
        if (@as(usize, sub.tier) >= sub.pool.tierCount()) {
            sub.unlock();
            return error.InvalidArgument;
        }
        // We publish ownership before arming, so a foreign cancel forwards here.
        sub.owner = io;
        sub.state = .armed;
        sub.next = self.recv_subs;
        self.recv_subs = sub;
        sub.unlock();
        self.inflight_count += 1;
        _ = self.recv_active.fetchAdd(1, .acq_rel);

        sys.associate(self.port.?, sub.fd, sys.handle_key) catch |err| {
            self.rollbackRecvStart(sub);
            return err;
        };
        const slot = std.heap.page_allocator.create(RecvSlot) catch {
            self.rollbackRecvStart(sub);
            return error.OutOfMemory;
        };
        slot.* = .{ .sub = sub };
        self.armRecvSlot(slot) catch |err| {
            std.heap.page_allocator.destroy(slot);
            self.rollbackRecvStart(sub);
            return err;
        };
        slot.next = self.recv_slots;
        self.recv_slots = slot;
    }

    pub fn cancelRecv(self: *Driver, io: request.IoContext, sub: *RecvSubscription) !void {
        _ = io;
        self.requestCancelLocal(sub);
    }

    pub fn returnRecvSlab(self: *Driver, raw_pool: *anyopaque, tier: u8, slab_id: u32) void {
        _ = self;
        const pool: *buffer_pool.Pool = @ptrCast(@alignCast(raw_pool));
        pool.giveOne(tier, slab_id);
    }

    pub fn startSend(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        if (self.dispatch.send == null) return error.Unsupported;
        try self.requireSendOwner(op.fd);
        return self.send_host.start(io, op);
    }

    pub fn startSendFallback(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        if (self.dispatch.send == null) return error.Unsupported;
        try self.requireSendOwner(op.fd);
        return self.send_host.start(io, op);
    }

    /// The shared fallback host belongs to the worker that starts the send, so
    /// its embedded send requests must not be forwarded away from that host.
    /// After a migration the caller has to start a send from the handle's
    /// current owner. We reject a stale worker instead of corrupting host
    /// ownership.
    fn requireSendOwner(self: *Driver, fd: sys.Handle) !void {
        if (ownerForHandle(fd)) |owner| {
            if (owner != self) return error.WrongWorker;
        }
    }

    pub fn startSendBundle(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        _ = self;
        _ = io;
        _ = op;
        return error.Unsupported;
    }

    pub fn cancelSend(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        _ = io;
        self.send_host.cancelLocal(op);
    }

    pub fn postSendCancel(self: *Driver, cancel_token: u64) !void {
        try self.send_host.postCancel(cancel_token);
        self.wake();
    }

    /// Cancel standing receives on this worker and mark them to re-arm on
    /// `target`, where the idle handle is reassociated with the target port. We
    /// leave a handle with other outstanding work on this worker, so the pool
    /// can retry migration later.
    pub fn migrateRecv(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        _ = io;
        var count: usize = 0;
        var sub = self.recv_subs;
        while (sub) |active| {
            const next = active.next;
            if (!self.handleBusy(active.fd, active, null)) {
                var started = false;
                active.lock();
                if (active.state == .armed and
                    active.migrate_to == null and
                    !active.cancel_requested.load(.acquire))
                {
                    active.migrate_to = target;
                    active.state = .canceling;
                    started = true;
                }
                active.unlock();
                if (started) {
                    self.drainRecvForMigration(active);
                    count += 1;
                }
            }
            sub = next;
        }
        return count;
    }

    /// Start the source terminal for a receive migration without marking it
    /// user-canceled. The pool tells a migration drain from a cancel by
    /// `migrate_to` and `cancel_requested`.
    fn drainRecvForMigration(self: *Driver, sub: *RecvSubscription) void {
        if (self.findRecvSlotForSub(sub)) |slot| {
            if (slot.pending) {
                _ = sys.cancelOverlapped(sub.fd, &slot.overlapped);
                return;
            }
            // A callback already running on this worker sees the canceling
            // state and finishes the subscription after it returns.
            if (slot.handling) return;
        }
        self.finishRecv(sub, .{ .err = error.Canceled });
    }

    pub fn postRecvCancel(self: *Driver, sub: *RecvSubscription) void {
        var head = self.incoming_subs.load(.acquire);
        while (true) {
            sub.incoming_next = head;
            head = self.incoming_subs.cmpxchgWeak(head, sub, .acq_rel, .acquire) orelse break;
        }
        self.wake();
    }

    /// Start a standing accept subscription. We keep one AcceptEx outstanding,
    /// and each completion delivers an accepted handle and arms the next one.
    pub fn startAccept(self: *Driver, io: request.IoContext, sub: *AcceptSubscription) !void {
        if (self.dispatch.accept == null) return error.Unsupported;
        sub.lock();
        if (sub.state != .idle) {
            sub.unlock();
            return error.InvalidState;
        }
        if (sub.cancel_requested.load(.acquire)) {
            sub.state = .done;
            sub.unlock();
            return error.Canceled;
        }
        sub.owner = io;
        sub.state = .armed;
        sub.next = self.accept_subs;
        self.accept_subs = sub;
        sub.unlock();
        self.inflight_count += 1;
        _ = self.accept_active.fetchAdd(1, .acq_rel);

        sys.associate(self.port.?, sub.fd, sys.handle_key) catch |err| {
            self.rollbackAcceptStart(sub);
            return err;
        };
        const slot = std.heap.page_allocator.create(AcceptSlot) catch {
            self.rollbackAcceptStart(sub);
            return error.OutOfMemory;
        };
        slot.* = .{ .sub = sub, .listener = sub.fd };
        self.armAcceptSlot(slot) catch |err| {
            std.heap.page_allocator.destroy(slot);
            self.rollbackAcceptStart(sub);
            return err;
        };
        slot.next = self.accept_slots;
        self.accept_slots = slot;
    }

    pub fn cancelAccept(self: *Driver, io: request.IoContext, sub: *AcceptSubscription) !void {
        _ = io;
        self.requestCancelLocalAccept(sub);
    }

    /// Cancel standing accepts on this worker and mark them to re-arm on
    /// `target`, where the idle listener is reassociated with the target port.
    /// We leave a listener with other outstanding work on this worker, so the
    /// pool can retry migration later.
    pub fn migrateAccept(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        _ = io;
        var count: usize = 0;
        var sub = self.accept_subs;
        while (sub) |active| {
            const next = active.next;
            if (!self.handleBusy(active.fd, null, active)) {
                var started = false;
                active.lock();
                if (active.state == .armed and
                    active.migrate_to == null and
                    !active.cancel_requested.load(.acquire))
                {
                    active.migrate_to = target;
                    active.state = .canceling;
                    started = true;
                }
                active.unlock();
                if (started) {
                    self.drainAcceptForMigration(active);
                    count += 1;
                }
            }
            sub = next;
        }
        return count;
    }

    fn drainAcceptForMigration(self: *Driver, sub: *AcceptSubscription) void {
        if (self.findAcceptSlotForSub(sub)) |slot| {
            if (slot.pending) {
                _ = sys.cancelOverlapped(sub.fd, &slot.overlapped);
                return;
            }
            if (slot.handling) return;
        }
        self.finishAccept(sub, .{ .err = error.Canceled });
    }

    /// True when another operation holds an overlapped request on `handle`.
    /// Pending requests cover one-shot calls and send fallback chunks, and
    /// active sends cover the gap between chunks. Other standing subscriptions
    /// on the same handle also block the move.
    fn handleBusy(
        self: *Driver,
        handle: sys.Handle,
        exclude_recv: ?*RecvSubscription,
        exclude_accept: ?*AcceptSubscription,
    ) bool {
        var req = self.pending_head;
        while (req) |pending| : (req = requestStorage(pending).pending_next) {
            if (reqOperationFd(pending.op)) |fd| {
                if (fd == handle) return true;
            }
        }
        var send_op = self.send_host.engine.sends;
        while (send_op) |op| : (send_op = op.next) {
            op.lock();
            const active = op.state != .done and op.fd == handle;
            op.unlock();
            if (active) return true;
        }
        var recv = self.recv_subs;
        while (recv) |sub| : (recv = sub.next) {
            if (sub.fd == handle and sub != exclude_recv) return true;
        }
        var accept = self.accept_subs;
        while (accept) |sub| : (accept = sub.next) {
            if (sub.fd == handle and sub != exclude_accept) return true;
        }
        return false;
    }

    pub fn postAcceptCancel(self: *Driver, sub: *AcceptSubscription) void {
        var head = self.incoming_accepts.load(.acquire);
        while (true) {
            sub.incoming_next = head;
            head = self.incoming_accepts.cmpxchgWeak(head, sub, .acq_rel, .acquire) orelse break;
        }
        self.wake();
    }

    pub fn recvSubscriptionCount(self: *const Driver) usize {
        return self.recv_active.load(.acquire);
    }

    pub fn acceptSubscriptionCount(self: *const Driver) usize {
        return self.accept_active.load(.acquire);
    }

    pub fn sendOperationCount(self: *const Driver) usize {
        return self.send_host.count();
    }

    /// What this driver supports. Provided-buffer recv and multishot accept run
    /// as overlapped loops. Send bundles are not available, so sends use the
    /// one-shot fallback. Subscription migration reassociates an idle handle
    /// with another worker's port (Windows 8.1 and later).
    pub fn capabilities() capabilities_mod.Capabilities {
        return .{
            .pbuf_ring = true,
            .multishot_recv = true,
            .multishot_accept = true,
            .subscription_migration = true,
        };
    }

    /// Handles are bound to their current owner's completion port, so an op for
    /// another worker's handle forwards to that worker.
    pub fn route(self: *Driver) request.Route {
        return .{ .ctx = @ptrCast(self), .submit = forwardToOwner };
    }

    pub fn submit(self: *Driver, req: *Request) void {
        if (req.op == .cancel) {
            self.resolveCancelRoute(req);
        } else if (ownerForRequest(req)) |owner| {
            // The port association is authoritative after a migration. The
            // route carried by a Stream can name the previous owner.
            req.route = owner.route();
        }
        if (req.route.submit) |forward| {
            if (req.route.ctx != @as(?*anyopaque, @ptrCast(self))) {
                forward(req.route.ctx, req);
                return;
            }
        }
        self.submitLocal(req);
    }

    /// A cancel has to run on the target's current owner, even if the caller
    /// left the cancel route empty or stale.
    fn resolveCancelRoute(self: *Driver, req: *Request) void {
        _ = self;
        const target = req.op.cancel.target;
        if (ownerForRequest(target)) |owner| {
            req.route = owner.route();
        } else if (target.route.submit != null) {
            req.route = target.route;
        }
    }

    fn submitLocal(self: *Driver, req: *Request) void {
        if (req.op == .cancel) {
            const target = req.op.cancel.target;
            if (ownerForRequest(target)) |owner| {
                if (owner != self) {
                    req.route = owner.route();
                    owner.submitForeign(req);
                    return;
                }
            } else if (target.route.submit) |forward| {
                if (target.route.ctx != @as(?*anyopaque, @ptrCast(self))) {
                    req.route = target.route;
                    forward(target.route.ctx, req);
                    return;
                }
            }
        } else if (ownerForRequest(req)) |owner| {
            // A handle can move while a foreign request waits in this inbox.
            // We resolve the current owner again before running the op.
            if (owner != self) {
                req.route = owner.route();
                owner.submitForeign(req);
                return;
            }
        }

        // Completed requests carry the driver that actually ran them, so a
        // continuation can build a Stream or File handle for anything this op
        // produced.
        req.route = self.route();

        if (request.isCancelable(req.op) and req.takeCancel()) {
            self.rejectNow(req, error.Canceled);
            return;
        }

        self.inflight_count += 1;
        const storage = requestStorage(req);
        storage.req = req;
        storage.accept_socket = null;
        storage.overlapped = .{};
        storage.bytes = 0;
        storage.flags = 0;
        self.addPending(req);
        req.setState(.pending);

        switch (req.op) {
            .net_open => |op| self.openSocket(req, op.domain, op.kind),
            .net_bind => |op| self.completeErrno(req, sys.bindFd(op.fd, op.address), 0),
            .net_listen => |op| self.completeErrno(req, sys.listenFd(op.fd, op.backlog), 0),
            .net_accept => |op| self.startNetAccept(req, op.fd),
            .net_connect => |op| self.startConnect(req, op),
            .net_recv => |op| self.startNetRecv(req, op.fd, op.buffer),
            .net_send => |op| self.startNetSend(req, op.fd, op.buffer),
            .net_close => |op| self.closeSocket(req, op.fd),
            .cancel => |op| self.cancelTarget(req, op.target),
            .timer => |op| self.startTimer(req, op.duration_ns),
            .file_open => self.openFile(req),
            .file_read => |op| self.startFileRead(req, op.fd, op.buffer, op.offset),
            .file_write => |op| self.startFileWrite(req, op.fd, op.buffer, op.offset),
            .file_close => |op| self.closeFile(req, op.fd),
        }
    }

    fn forwardToOwner(ctx: ?*anyopaque, req: *Request) void {
        const owner: *Driver = @ptrCast(@alignCast(ctx.?));
        owner.submitForeign(req);
    }

    fn submitForeign(self: *Driver, req: *Request) void {
        req.setState(.queued);
        var head = self.incoming.load(.acquire);
        while (true) {
            req.next = head;
            head = self.incoming.cmpxchgWeak(head, req, .acq_rel, .acquire) orelse break;
        }
        self.wake();
    }

    fn drainIncoming(self: *Driver) void {
        var maybe = self.incoming.swap(null, .acq_rel);
        while (maybe) |req| {
            const next = req.next;
            req.next = null;
            self.submitLocal(req);
            maybe = next;
        }
    }

    fn settle(self: *Driver) void {
        while (true) {
            self.drainIncoming();
            self.drainSubscriptionIncoming();
            self.send_host.drainIncoming();
            if (self.ready_head != null) {
                self.dispatchReady();
                continue;
            }
            if (self.recv_event_head != null or self.accept_event_head != null) {
                self.dispatchSubEvents();
                continue;
            }
            if (self.incoming.load(.acquire) == null and
                self.incoming_subs.load(.acquire) == null and
                self.incoming_accepts.load(.acquire) == null and
                self.send_host.engine.incoming.load(.acquire) == null)
            {
                break;
            }
        }
    }

    fn drainSubscriptionIncoming(self: *Driver) void {
        var maybe = self.incoming_subs.swap(null, .acq_rel);
        while (maybe) |sub| {
            const next = sub.incoming_next;
            sub.incoming_next = null;
            self.requestCancelLocal(sub);
            maybe = next;
        }
        var maybe_accept = self.incoming_accepts.swap(null, .acq_rel);
        while (maybe_accept) |sub| {
            const next = sub.incoming_next;
            sub.incoming_next = null;
            self.requestCancelLocalAccept(sub);
            maybe_accept = next;
        }
    }

    pub fn wait(self: *Driver, timeout_ns: ?u64) u32 {
        self.dispatched = 0;
        self.settle();

        const now = sys.nowNs();
        const timeout_ms = self.pollTimeoutMs(now, timeout_ns);
        const entries = sys.waitCompletions(self.port.?, self.completions[0..], timeout_ms);
        for (self.completions[0..entries]) |entry| self.handleCompletion(entry);

        self.checkTimers();
        self.settle();
        return self.dispatched;
    }

    fn pollTimeoutMs(self: *Driver, now: u64, user_timeout_ns: ?u64) u32 {
        var timeout: ?u64 = user_timeout_ns;

        if (self.timer_head) |req| {
            var earliest = requestStorage(req).deadline_ns;
            var maybe = requestStorage(req).timer_next;
            while (maybe) |next| {
                earliest = @min(earliest, requestStorage(next).deadline_ns);
                maybe = requestStorage(next).timer_next;
            }
            const remaining = earliest -| now;
            timeout = if (timeout) |t| @min(t, remaining) else remaining;
        }

        const ns = timeout orelse return infinite_ms;
        if (ns == 0) return 0;
        const ms = (ns + ns_per_ms - 1) / ns_per_ms;
        return @intCast(@min(ms, @as(u64, infinite_ms - 1)));
    }

    fn handleCompletion(self: *Driver, entry: sys.Completion) void {
        // Wake packets carry no OVERLAPPED.
        const overlapped = entry.overlapped orelse return;
        if (self.findRecvSlotByOverlapped(overlapped)) |slot| {
            self.handleRecvSlotCompletion(slot, entry);
            return;
        }
        if (self.findAcceptSlotByOverlapped(overlapped)) |slot| {
            self.handleAcceptSlotCompletion(slot, entry);
            return;
        }
        const storage: *Storage = @ptrCast(@alignCast(overlapped));
        const req = storage.req;

        switch (req.op) {
            .net_accept => |op| self.finishNetAccept(req, op.fd, entry),
            .net_connect => |op| self.finishConnect(req, op.fd, entry),
            .net_recv, .net_send => {
                if (entry.internal == sys.status_cancelled) {
                    self.completeErr(req, error.Canceled);
                } else if (entry.internal != 0) {
                    self.completeErr(req, self.socketCompletionError(reqOperationFd(req.op).?, entry));
                } else {
                    self.completeOk(req, entry.bytes);
                }
            },
            .file_read, .file_write => {
                if (entry.internal == sys.status_cancelled) {
                    self.completeErr(req, error.Canceled);
                } else if (entry.internal != 0) {
                    self.completeErr(req, self.fileCompletionError(reqOperationFd(req.op).?, entry));
                } else {
                    self.completeOk(req, entry.bytes);
                }
            },
            else => self.completeErr(req, error.Unexpected),
        }
    }

    fn finishNetAccept(self: *Driver, req: *Request, listener: sys.Handle, entry: sys.Completion) void {
        const storage = requestStorage(req);
        const accepted = storage.accept_socket orelse {
            self.completeErr(req, error.Unexpected);
            return;
        };

        if (entry.internal != 0) {
            const err: anyerror = if (entry.internal == sys.status_cancelled)
                error.Canceled
            else
                self.socketCompletionError(listener, entry);
            storage.accept_socket = null;
            sys.closeFd(accepted);
            self.completeErr(req, err);
            return;
        }

        const code = sys.updateAcceptContext(listener, accepted);
        if (code != 0) {
            storage.accept_socket = null;
            sys.closeFd(accepted);
            self.completeErr(req, sys.mapErr(code));
            return;
        }

        storage.accept_socket = null;
        self.completeOk(req, @intFromPtr(accepted));
    }

    fn finishConnect(self: *Driver, req: *Request, fd: sys.Handle, entry: sys.Completion) void {
        if (entry.internal != 0) {
            const err: anyerror = if (entry.internal == sys.status_cancelled)
                error.Canceled
            else
                self.socketCompletionError(fd, entry);
            self.completeErr(req, err);
            return;
        }

        const code = sys.updateConnectContext(fd);
        if (code != 0) {
            self.completeErr(req, sys.mapErr(code));
            return;
        }
        self.completeOk(req, 0);
    }

    fn socketCompletionError(self: *Driver, handle: sys.Handle, entry: sys.Completion) anyerror {
        _ = self;
        const overlapped = entry.overlapped.?;
        const code = sys.overlappedSocketError(handle, overlapped);
        if (code != 0) return sys.mapErr(code);
        std.log.warn("socket op failed without a Winsock error (status=0x{x})", .{entry.internal});
        return error.Unexpected;
    }

    fn fileCompletionError(self: *Driver, handle: sys.Handle, entry: sys.Completion) anyerror {
        _ = self;
        const overlapped = entry.overlapped.?;
        const code = sys.overlappedFileError(handle, overlapped);
        if (code != 0) return sys.mapErr(code);
        std.log.warn("file op failed without a Win32 error (status=0x{x})", .{entry.internal});
        return error.Unexpected;
    }

    fn findRecvSlotByOverlapped(self: *Driver, overlapped: *sys.Overlapped) ?*RecvSlot {
        var slot = self.recv_slots;
        while (slot) |current| : (slot = current.next) {
            if (&current.overlapped == overlapped) return current;
        }
        return null;
    }

    fn findAcceptSlotByOverlapped(self: *Driver, overlapped: *sys.Overlapped) ?*AcceptSlot {
        var slot = self.accept_slots;
        while (slot) |current| : (slot = current.next) {
            if (&current.overlapped == overlapped) return current;
        }
        return null;
    }

    fn findRecvSlotForSub(self: *Driver, sub: *RecvSubscription) ?*RecvSlot {
        var slot = self.recv_slots;
        while (slot) |current| : (slot = current.next) {
            if (current.sub == sub) return current;
        }
        return null;
    }

    fn findAcceptSlotForSub(self: *Driver, sub: *AcceptSubscription) ?*AcceptSlot {
        var slot = self.accept_slots;
        while (slot) |current| : (slot = current.next) {
            if (current.sub == sub) return current;
        }
        return null;
    }

    fn rollbackRecvStart(self: *Driver, sub: *RecvSubscription) void {
        sub.lock();
        var link = &self.recv_subs;
        while (link.*) |current| {
            if (current == sub) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        sub.next = null;
        sub.owner = null;
        sub.state = .idle;
        sub.unlock();
        self.inflight_count -= 1;
        _ = self.recv_active.fetchSub(1, .acq_rel);
    }

    fn rollbackAcceptStart(self: *Driver, sub: *AcceptSubscription) void {
        sub.lock();
        var link = &self.accept_subs;
        while (link.*) |current| {
            if (current == sub) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        sub.next = null;
        sub.owner = null;
        sub.state = .idle;
        sub.unlock();
        self.inflight_count -= 1;
        _ = self.accept_active.fetchSub(1, .acq_rel);
    }

    fn armRecvSlot(self: *Driver, slot: *RecvSlot) !void {
        _ = self;
        const sub = slot.sub;
        const tier = sub.pool.tier(sub.tier);
        var slab_id: u32 = undefined;
        if (!tier.takeOne(&slab_id)) return error.NoBuffers;
        const slab = tier.slice(slab_id);
        slot.slab_id = slab_id;
        slot.has_slab = true;
        slot.wsabuf = .{ .len = @intCast(slab.len), .buf = slab.ptr };
        slot.bytes = 0;
        slot.flags = 0;
        slot.overlapped = .{};
        sys.startRecv(sub.fd, &slot.wsabuf, &slot.bytes, &slot.flags, &slot.overlapped) catch |err| {
            tier.giveOne(slab_id);
            slot.has_slab = false;
            return err;
        };
        slot.pending = true;
    }

    fn armAcceptSlot(self: *Driver, slot: *AcceptSlot) !void {
        const family = try sys.socketFamily(slot.listener);
        const accept_socket = try sys.acceptSocket(family);
        sys.associate(self.port.?, accept_socket, sys.handle_key) catch |err| {
            sys.closeFd(accept_socket);
            return err;
        };
        slot.accept_socket = accept_socket;
        slot.overlapped = .{};
        sys.startAccept(slot.listener, accept_socket, &slot.address, family, &slot.overlapped) catch |err| {
            slot.accept_socket = null;
            sys.closeFd(accept_socket);
            return err;
        };
        slot.pending = true;
    }

    fn releaseRecvSlotSlab(self: *Driver, slot: *RecvSlot) void {
        _ = self;
        if (slot.has_slab) {
            slot.sub.pool.giveOne(slot.sub.tier, slot.slab_id);
            slot.has_slab = false;
        }
    }

    fn handleRecvSlotCompletion(self: *Driver, slot: *RecvSlot, entry: sys.Completion) void {
        slot.handling = true;
        slot.pending = false;
        const sub = slot.sub;
        const tier = sub.pool.tier(sub.tier);

        var err: ?anyerror = null;
        if (entry.internal == sys.status_cancelled) {
            err = error.Canceled;
        } else if (entry.internal != 0) {
            err = self.socketCompletionError(sub.fd, entry);
        }

        if (err == null and entry.bytes > 0) {
            std.debug.assert(slot.has_slab);
            const slab = tier.slice(slot.slab_id);
            const lease: recv_subscription.RecvLease = .{
                .pool = sub.pool,
                .tier = sub.tier,
                .slab_id = slot.slab_id,
                .data = slab[0..@min(@as(usize, entry.bytes), slab.len)],
            };
            slot.has_slab = false;
            if (self.dispatch.recv) |func| func(self.dispatch.ctx, sub, .{ .data = lease });
        }

        if (err) |failure| {
            self.releaseRecvSlotSlab(slot);
            slot.handling = false;
            self.finishRecv(sub, .{ .err = failure });
            return;
        }

        if (entry.bytes == 0) {
            self.releaseRecvSlotSlab(slot);
            slot.handling = false;
            if (sub.state == .armed) {
                self.finishRecv(sub, .{ .ok = 0 });
            } else {
                self.finishRecv(sub, .{ .err = error.Canceled });
            }
            return;
        }

        // Positive bytes were delivered. We stop if cancellation or migration
        // began while the callback ran, otherwise we arm the next read.
        if (sub.state != .armed) {
            slot.handling = false;
            self.finishRecv(sub, .{ .err = error.Canceled });
            return;
        }

        self.armRecvSlot(slot) catch |arm_err| {
            slot.handling = false;
            self.finishRecv(sub, .{ .err = arm_err });
            return;
        };
        slot.handling = false;
    }

    fn handleAcceptSlotCompletion(self: *Driver, slot: *AcceptSlot, entry: sys.Completion) void {
        slot.handling = true;
        slot.pending = false;
        const sub = slot.sub;
        const accepted = slot.accept_socket;
        slot.accept_socket = null;

        var err: ?anyerror = null;
        if (entry.internal == sys.status_cancelled) {
            err = error.Canceled;
        } else if (entry.internal != 0) {
            err = self.socketCompletionError(slot.listener, entry);
        }
        if (err) |failure| {
            if (accepted) |handle| sys.closeFd(handle);
            slot.handling = false;
            self.finishAccept(sub, .{ .err = failure });
            return;
        }

        const handle = accepted orelse {
            slot.handling = false;
            self.finishAccept(sub, .{ .err = error.Unexpected });
            return;
        };
        const code = sys.updateAcceptContext(slot.listener, handle);
        if (code != 0) {
            sys.closeFd(handle);
            slot.handling = false;
            self.finishAccept(sub, .{ .err = sys.mapErr(code) });
            return;
        }

        if (self.dispatch.accept) |func| func(self.dispatch.ctx, sub, .{ .accepted = handle });
        if (sub.state != .armed) {
            slot.handling = false;
            self.finishAccept(sub, .{ .err = error.Canceled });
            return;
        }

        self.armAcceptSlot(slot) catch |arm_err| {
            slot.handling = false;
            self.finishAccept(sub, .{ .err = arm_err });
            return;
        };
        slot.handling = false;
    }

    fn requestCancelLocal(self: *Driver, sub: *RecvSubscription) void {
        sub.lock();
        if ((sub.state == .idle or sub.state == .done) and sub.migrate_to == null) {
            sub.unlock();
            return;
        }
        sub.cancel_requested.store(true, .release);
        if (sub.migrate_to != null or sub.state == .canceling) {
            sub.unlock();
            return;
        }
        sub.state = .canceling;
        sub.unlock();
        if (self.findRecvSlotForSub(sub)) |slot| {
            if (slot.pending) {
                _ = sys.cancelOverlapped(sub.fd, &slot.overlapped);
                return;
            }
            // A completion handler is delivering the last read. It observes the
            // canceling state and delivers the terminal event itself.
            if (slot.handling) return;
        }
        self.finishRecv(sub, .{ .err = error.Canceled });
    }

    fn requestCancelLocalAccept(self: *Driver, sub: *AcceptSubscription) void {
        sub.lock();
        if ((sub.state == .idle or sub.state == .done) and sub.migrate_to == null) {
            sub.unlock();
            return;
        }
        sub.cancel_requested.store(true, .release);
        if (sub.migrate_to != null or sub.state == .canceling) {
            sub.unlock();
            return;
        }
        sub.state = .canceling;
        sub.unlock();
        if (self.findAcceptSlotForSub(sub)) |slot| {
            if (slot.pending) {
                _ = sys.cancelOverlapped(sub.fd, &slot.overlapped);
                return;
            }
            if (slot.handling) return;
        }
        self.finishAccept(sub, .{ .err = error.Canceled });
    }

    fn finishRecv(self: *Driver, sub: *RecvSubscription, terminal: recv_subscription.Terminal) void {
        sub.lock();
        if (sub.state == .done) {
            sub.unlock();
            return;
        }
        sub.state = .done;
        var link = &self.recv_subs;
        while (link.*) |current| {
            if (current == sub) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        sub.next = null;
        if (self.findRecvSlotForSub(sub)) |slot| {
            std.debug.assert(!slot.pending);
            self.releaseRecvSlotSlab(slot);
            var slot_link = &self.recv_slots;
            while (slot_link.*) |current| {
                if (current == slot) {
                    slot_link.* = current.next;
                    break;
                }
                slot_link = &current.next;
            }
            slot.next = null;
            std.heap.page_allocator.destroy(slot);
        }
        sub.owner = null;
        sub.group = null;
        sub.pending_terminal = terminal;
        sub.event_next = null;
        if (self.recv_event_tail) |tail| {
            tail.event_next = sub;
        } else {
            self.recv_event_head = sub;
        }
        self.recv_event_tail = sub;
        sub.unlock();
    }

    fn finishAccept(self: *Driver, sub: *AcceptSubscription, terminal: accept_subscription.Terminal) void {
        sub.lock();
        if (sub.state == .done) {
            sub.unlock();
            return;
        }
        sub.state = .done;
        var link = &self.accept_subs;
        while (link.*) |current| {
            if (current == sub) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        sub.next = null;
        if (self.findAcceptSlotForSub(sub)) |slot| {
            std.debug.assert(!slot.pending);
            if (slot.accept_socket) |handle| {
                sys.closeFd(handle);
                slot.accept_socket = null;
            }
            var slot_link = &self.accept_slots;
            while (slot_link.*) |current| {
                if (current == slot) {
                    slot_link.* = current.next;
                    break;
                }
                slot_link = &current.next;
            }
            slot.next = null;
            std.heap.page_allocator.destroy(slot);
        }
        sub.owner = null;
        sub.pending_terminal = terminal;
        sub.event_next = null;
        if (self.accept_event_tail) |tail| {
            tail.event_next = sub;
        } else {
            self.accept_event_head = sub;
        }
        self.accept_event_tail = sub;
        sub.unlock();
    }

    fn dispatchSubEvents(self: *Driver) void {
        while (self.recv_event_head) |sub| {
            self.recv_event_head = sub.event_next;
            if (self.recv_event_head == null) self.recv_event_tail = null;
            sub.event_next = null;
            const terminal = sub.pending_terminal orelse continue;
            sub.pending_terminal = null;
            self.inflight_count -= 1;
            _ = self.recv_active.fetchSub(1, .acq_rel);
            if (self.dispatch.recv) |func| func(self.dispatch.ctx, sub, .{ .terminal = terminal });
        }
        while (self.accept_event_head) |sub| {
            self.accept_event_head = sub.event_next;
            if (self.accept_event_head == null) self.accept_event_tail = null;
            sub.event_next = null;
            const terminal = sub.pending_terminal orelse continue;
            sub.pending_terminal = null;
            self.inflight_count -= 1;
            _ = self.accept_active.fetchSub(1, .acq_rel);
            if (self.dispatch.accept) |func| func(self.dispatch.ctx, sub, .{ .terminal = terminal });
        }
    }

    fn openSocket(self: *Driver, req: *Request, domain: request.Domain, kind: request.SocketKind) void {
        const handle = sys.openSocket(domain, kind) catch |err| {
            self.completeErr(req, err);
            return;
        };
        sys.associate(self.port.?, handle, sys.handle_key) catch |err| {
            sys.closeFd(handle);
            self.completeErr(req, err);
            return;
        };
        self.completeOk(req, @intFromPtr(handle));
    }

    fn openFile(self: *Driver, req: *Request) void {
        const op = req.op.file_open;
        const handle = sys.openFile(op.path, op.flags) catch |err| {
            self.completeErr(req, err);
            return;
        };
        sys.associate(self.port.?, handle, sys.handle_key) catch |err| {
            sys.closeFile(handle);
            self.completeErr(req, err);
            return;
        };
        self.completeOk(req, @intFromPtr(handle));
    }

    fn startNetAccept(self: *Driver, req: *Request, listener: sys.Handle) void {
        const storage = requestStorage(req);
        sys.associate(self.port.?, listener, sys.handle_key) catch |err| {
            self.completeErr(req, err);
            return;
        };
        const family = sys.socketFamily(listener) catch |err| {
            self.completeErr(req, err);
            return;
        };
        const accept_socket = sys.acceptSocket(family) catch |err| {
            self.completeErr(req, err);
            return;
        };
        sys.associate(self.port.?, accept_socket, sys.handle_key) catch |err| {
            sys.closeFd(accept_socket);
            self.completeErr(req, err);
            return;
        };

        storage.accept_socket = accept_socket;
        sys.startAccept(listener, accept_socket, &storage.data.accept, family, &storage.overlapped) catch |err| {
            storage.accept_socket = null;
            sys.closeFd(accept_socket);
            self.completeErr(req, err);
            return;
        };
    }

    fn startConnect(self: *Driver, req: *Request, op: request.Op.NetConnect) void {
        const storage = requestStorage(req);
        sys.associate(self.port.?, op.fd, sys.handle_key) catch |err| {
            self.completeErr(req, err);
            return;
        };
        const length = sys.fillSockaddr(op.address, &storage.data.addr);
        sys.startConnect(op.fd, &storage.data.addr, length, &storage.overlapped) catch |err| {
            self.completeErr(req, err);
            return;
        };
    }

    fn startNetRecv(self: *Driver, req: *Request, fd: sys.Handle, buffer: []u8) void {
        const storage = requestStorage(req);
        sys.associate(self.port.?, fd, sys.handle_key) catch |err| {
            self.completeErr(req, err);
            return;
        };
        storage.wsabuf = .{ .len = @intCast(buffer.len), .buf = buffer.ptr };
        sys.startRecv(fd, &storage.wsabuf, &storage.bytes, &storage.flags, &storage.overlapped) catch |err| {
            self.completeErr(req, err);
            return;
        };
    }

    fn startNetSend(self: *Driver, req: *Request, fd: sys.Handle, buffer: []const u8) void {
        const storage = requestStorage(req);
        sys.associate(self.port.?, fd, sys.handle_key) catch |err| {
            self.completeErr(req, err);
            return;
        };
        storage.wsabuf = .{ .len = @intCast(buffer.len), .buf = @constCast(buffer.ptr) };
        sys.startSend(fd, &storage.wsabuf, &storage.bytes, &storage.overlapped) catch |err| {
            self.completeErr(req, err);
            return;
        };
    }

    fn startFileRead(self: *Driver, req: *Request, fd: sys.Handle, buffer: []u8, offset: u64) void {
        const storage = requestStorage(req);
        sys.startReadFile(fd, buffer, offset, &storage.bytes, &storage.overlapped) catch |err| {
            self.completeErr(req, err);
            return;
        };
    }

    fn startFileWrite(self: *Driver, req: *Request, fd: sys.Handle, buffer: []const u8, offset: u64) void {
        const storage = requestStorage(req);
        sys.startWriteFile(fd, buffer, offset, &storage.bytes, &storage.overlapped) catch |err| {
            self.completeErr(req, err);
            return;
        };
    }

    fn startTimer(self: *Driver, req: *Request, duration_ns: u64) void {
        const storage = requestStorage(req);
        storage.deadline_ns = sys.nowNs() + duration_ns;
        storage.timer_next = self.timer_head;
        self.timer_head = req;
    }

    fn checkTimers(self: *Driver) void {
        const now = sys.nowNs();
        var link = &self.timer_head;
        while (link.*) |req| {
            const storage = requestStorage(req);
            if (storage.deadline_ns <= now) {
                link.* = storage.timer_next;
                storage.timer_next = null;
                self.completeOk(req, 0);
            } else {
                link = &storage.timer_next;
            }
        }
    }

    fn takeTimer(self: *Driver, target: *Request) bool {
        var link = &self.timer_head;
        while (link.*) |req| {
            if (req == target) {
                const storage = requestStorage(req);
                link.* = storage.timer_next;
                storage.timer_next = null;
                return true;
            }
            link = &requestStorage(req).timer_next;
        }
        return false;
    }

    fn cancelTarget(self: *Driver, req: *Request, target: *Request) void {
        if (!request.isCancelable(target.op)) {
            self.completeOk(req, 0);
            return;
        }
        switch (target.getState()) {
            .idle, .queued => target.requestCancel(),
            .pending => {
                if (self.isPendingLocal(target)) {
                    if (target.op == .timer) {
                        if (self.takeTimer(target)) {
                            self.completeErr(target, error.Canceled);
                        } else {
                            target.requestCancel();
                        }
                    } else if (pendingHandle(target.op)) |handle| {
                        // CancelIoEx names the OVERLAPPED directly. The target
                        // still completes when the kernel posts its packet, so
                        // its storage stays valid until then.
                        _ = sys.cancelOverlapped(handle, &requestStorage(target).overlapped);
                    } else {
                        target.requestCancel();
                    }
                } else {
                    target.requestCancel();
                }
            },
            .done => {},
        }
        self.completeOk(req, 0);
    }

    fn cancelPending(self: *Driver, target: *Request) void {
        switch (target.op) {
            .timer => {
                if (self.takeTimer(target)) {
                    self.completeErr(target, error.Canceled);
                    return;
                }
                target.requestCancel();
            },
            .net_accept, .net_connect, .net_recv, .net_send, .file_read, .file_write => {
                if (pendingHandle(target.op)) |handle| {
                    _ = sys.cancelOverlapped(handle, &requestStorage(target).overlapped);
                } else {
                    target.requestCancel();
                }
            },
            .net_open, .net_bind, .net_listen, .net_close, .cancel, .file_open, .file_close => {},
        }
    }

    fn isPendingLocal(self: *Driver, target: *Request) bool {
        var cursor = self.pending_head;
        while (cursor) |req| {
            if (req == target) return true;
            cursor = requestStorage(req).pending_next;
        }
        return false;
    }

    fn pendingHandle(op: request.Op) ?sys.Handle {
        return switch (op) {
            .net_accept => |o| o.fd,
            .net_connect => |o| o.fd,
            .net_recv => |o| o.fd,
            .net_send => |o| o.fd,
            .file_read => |o| o.fd,
            .file_write => |o| o.fd,
            else => null,
        };
    }

    /// Cancel every cancelable outstanding op during teardown. Ops such as
    /// opens and closes stay and finish on their own.
    pub fn cancelAll(self: *Driver) void {
        var cursor = self.pending_head;
        while (cursor) |target| {
            const next = requestStorage(target).pending_next;
            if (request.isCancelable(target.op)) {
                self.cancelPending(target);
            }
            cursor = next;
        }
        var recv_sub = self.recv_subs;
        while (recv_sub) |active| {
            const next = active.next;
            self.requestCancelLocal(active);
            recv_sub = next;
        }
        var accept_sub = self.accept_subs;
        while (accept_sub) |active| {
            const next = active.next;
            self.requestCancelLocalAccept(active);
            accept_sub = next;
        }
        self.send_host.cancelAll();
    }

    /// Close a socket. A close is only a close. Outstanding operations on the
    /// handle belong to the caller, and we do not cancel or drain them here.
    fn closeSocket(self: *Driver, req: *Request, fd: sys.Handle) void {
        sys.closeFd(fd);
        self.completeOk(req, 0);
    }

    fn closeFile(self: *Driver, req: *Request, fd: sys.Handle) void {
        sys.closeFile(fd);
        self.completeOk(req, 0);
    }

    fn addPending(self: *Driver, req: *Request) void {
        const storage = requestStorage(req);
        storage.pending = 1;
        storage.pending_prev = self.pending_tail;
        storage.pending_next = null;
        if (self.pending_tail) |tail| {
            requestStorage(tail).pending_next = req;
        } else {
            self.pending_head = req;
        }
        self.pending_tail = req;
    }

    fn removePending(self: *Driver, req: *Request) void {
        const storage = requestStorage(req);
        if (storage.pending == 0) return;
        if (storage.pending_prev) |prev| {
            requestStorage(prev).pending_next = storage.pending_next;
        } else {
            self.pending_head = storage.pending_next;
        }
        if (storage.pending_next) |next| {
            requestStorage(next).pending_prev = storage.pending_prev;
        } else {
            self.pending_tail = storage.pending_prev;
        }
        storage.pending = 0;
        storage.pending_prev = null;
        storage.pending_next = null;
    }

    fn completeErrno(self: *Driver, req: *Request, code: i32, ok_value: usize) void {
        if (code == 0) {
            self.completeOk(req, ok_value);
        } else {
            self.completeErr(req, sys.mapErr(code));
        }
    }

    fn rejectNow(self: *Driver, req: *Request, err: anyerror) void {
        req.result = .{ .err = err };
        req.setState(.done);
        self.pushReady(req);
    }

    fn complete(self: *Driver, req: *Request, result: request.Result) void {
        var final = result;
        if (request.isCancelable(req.op) and req.takeCancel()) {
            final = .{ .err = error.Canceled };
        }
        self.removePending(req);
        self.inflight_count -= 1;
        req.result = final;
        req.setState(.done);
        self.pushReady(req);
    }

    fn completeOk(self: *Driver, req: *Request, bytes: usize) void {
        self.complete(req, .{ .ok = bytes });
    }

    fn completeErr(self: *Driver, req: *Request, err: anyerror) void {
        self.complete(req, .{ .err = err });
    }

    fn pushReady(self: *Driver, req: *Request) void {
        req.next = null;
        if (self.ready_tail) |tail| {
            tail.next = req;
            self.ready_tail = req;
        } else {
            self.ready_head = req;
            self.ready_tail = req;
        }
    }

    fn dispatchReady(self: *Driver) void {
        while (self.ready_head) |req| {
            self.ready_head = req.next;
            if (self.ready_head == null) self.ready_tail = null;
            req.next = null;
            self.dispatched += 1;
            self.dispatch.func(self.dispatch.ctx, req);
        }
    }

    fn requestStorage(req: *Request) *Storage {
        return @ptrCast(@alignCast(&req.storage));
    }
};

var registry_lock = std.atomic.Value(u8).init(0);
var registry_head: ?*Driver = null;

fn lockRegistry() void {
    while (registry_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        while (registry_lock.load(.monotonic) != 0) std.atomic.spinLoopHint();
    }
}

fn unlockRegistry() void {
    registry_lock.store(0, .release);
}

fn registerDriver(driver: *Driver) void {
    lockRegistry();
    defer unlockRegistry();
    driver.registry_next = registry_head;
    registry_head = driver;
}

fn unregisterDriver(driver: *Driver) void {
    lockRegistry();
    defer unlockRegistry();
    var link = &registry_head;
    while (link.*) |current| {
        if (current == driver) {
            link.* = current.registry_next;
            break;
        }
        link = &current.registry_next;
    }
    driver.registry_next = null;
}

fn driverForPort(port: sys.Handle) ?*Driver {
    lockRegistry();
    defer unlockRegistry();
    var current = registry_head;
    while (current) |driver| : (current = driver.registry_next) {
        if (driver.port) |candidate| {
            if (candidate == port) return driver;
        }
    }
    return null;
}

fn ownerForHandle(fd: sys.Handle) ?*Driver {
    const port = sys.completionPortOf(fd) orelse return null;
    return driverForPort(port);
}

fn ownerForRequest(req: *const Request) ?*Driver {
    const fd = reqOperationFd(req.op) orelse return null;
    return ownerForHandle(fd);
}

fn reqOperationFd(op: request.Op) ?sys.Handle {
    return switch (op) {
        .net_open => null,
        .net_bind => |o| o.fd,
        .net_listen => |o| o.fd,
        .net_accept => |o| o.fd,
        .net_connect => |o| o.fd,
        .net_recv => |o| o.fd,
        .net_send => |o| o.fd,
        .net_close => |o| o.fd,
        .cancel => null,
        .timer => null,
        .file_open => null,
        .file_read => |o| o.fd,
        .file_write => |o| o.fd,
        .file_close => |o| o.fd,
    };
}

fn emitSendEvent(raw: ?*anyopaque, op: *SendOperation, event: SendEvent) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    if (self.dispatch.send) |func| func(self.dispatch.ctx, op, event);
}

fn cancelFallbackRequest(raw: ?*anyopaque, req: *Request) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    if (req.getState() != .pending) return;
    self.cancelPending(req);
}
