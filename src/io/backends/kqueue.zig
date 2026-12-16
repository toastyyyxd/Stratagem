//! kqueue backend. One driver per worker, created and polled on that worker.
//!
//! Same contract as the other backends. `init`, `deinit`, `submit`, and `wait`
//! run on the owner thread, `wake` is safe from any thread, and completions go
//! through the injected `Dispatch`. Sockets belong to the worker whose kqueue
//! carries their registration, and file io runs on the sidecar pool.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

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
const registration = @import("../registration.zig");
const sys = @import("../sys.zig").sys;
const sidecar = @import("../sidecar.zig");
const send_fallback = @import("../send_fallback.zig");
const buffer_pool = @import("../buffer_pool.zig");
const capabilities_mod = @import("../capabilities.zig");

const waker_tag: u64 = 1;
const max_events = 64;
/// Most receive or accept events we handle for one standing subscription in one
/// readiness event. Standing interest is level-triggered, so more work arrives
/// on the next wait.
const max_sub_batch = 32;
const registry_bucket_count = registration.Registry.bucket_count;

const read_mask: u32 = 1;
const write_mask: u32 = 2;

const ev_add: u16 = 0x0001;
const ev_delete: u16 = 0x0002;
const ev_clear: u16 = 0x0020;
const ev_eof: u16 = 0x8000;
const ev_error: u16 = 0x4000;
const ev_receipt: u16 = 0x0040;
const is_debug = builtin.mode == .debug;
const filt_read: i16 = -1;
const filt_write: i16 = -2;
const accept_flags: i32 = sys.sock.NONBLOCK | sys.sock.CLOEXEC;

pub const Driver = struct {
    kq: i32 = -1,
    waker: sys.Wake = .{ .read_fd = -1, .write_fd = -1 },
    dispatch: Dispatch = undefined,
    dispatched: u32 = 0,
    inflight_count: usize = 0,
    pending_head: ?*Request = null,
    pending_tail: ?*Request = null,
    registry: registration.Registry = .{},
    events: [max_events]sys.Kevent = undefined,
    ready_head: ?*Request = null,
    ready_tail: ?*Request = null,
    timer_head: ?*Request = null,
    incoming: std.atomic.Value(?*Request) = .init(null),
    remote: std.atomic.Value(?*Request) = .init(null),
    sidecar: ?*sidecar.Sidecar = null,
    recv_subs: ?*RecvSubscription = null,
    accept_subs: ?*AcceptSubscription = null,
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
        sidecar: ?*sidecar.Sidecar = null,
    };

    const Storage = struct {
        deadline_ns: u64 = 0,
        timer_next: ?*Request = null,
        pending_prev: ?*Request = null,
        pending_next: ?*Request = null,
        pending: u8 = 0,
        file_task: FileTask = undefined,
    };

    const FileTask = struct {
        task: sidecar.Task = .{},
        driver: *Driver = undefined,
        req: *Request = undefined,
        path: [256]u8 = undefined,
    };

    comptime {
        std.debug.assert(@sizeOf(Storage) <= request.storage_size);
    }

    pub const needs_owner_routing = true;
    pub const needs_sidecar = true;

    pub fn init(self: *Driver, options: Options) !void {
        self.dispatch = options.dispatch;
        self.sidecar = options.sidecar;
        self.send_host = .init(.{
            .ctx = self,
            .emit = emitSendEvent,
            .cancel_request = cancelFallbackRequest,
        });

        self.kq = try sys.kqueueFd();
        errdefer sys.closeFd(self.kq);

        self.waker = try sys.wakeCreate();
        errdefer sys.wakeClose(self.waker);

        const change: sys.Kevent = .{
            .ident = @intCast(self.waker.read_fd),
            .filter = filt_read,
            .flags = ev_add | ev_clear,
            .fflags = 0,
            .data = 0,
            .udata = waker_tag,
        };
        if (sys.keventChange(self.kq, &[_]sys.Kevent{change}) != 0) {
            return error.KqueueCtlFailed;
        }
    }

    pub fn deinit(self: *Driver) void {
        std.debug.assert(self.inflight_count == 0);
        std.debug.assert(self.recv_subs == null and self.accept_subs == null);
        std.debug.assert(self.recv_event_head == null and self.accept_event_head == null);
        std.debug.assert(self.send_host.count() == 0);
        self.send_host.engine.deinit();
        self.registry.deinit();
        sys.closeFd(self.kq);
        sys.wakeClose(self.waker);
    }

    pub fn inflight(self: *const Driver) usize {
        return self.inflight_count;
    }

    pub fn wake(self: *Driver) void {
        sys.wakeWrite(self.waker);
    }

    /// kqueue has no kernel provided-buffer groups, so the driver emulates the
    /// subscription API. Level-triggered readiness wakes the owner, which takes
    /// a slab from the tier pool and fills it with one read.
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
        sub.unlock();

        const record = self.registry.getOrCreate(sub.fd);
        if (record.read != null or record.recv_sub != null or record.accept_sub != null) {
            return error.InvalidArgument;
        }
        record.recv_sub = sub;
        if (!self.applyInterest(record)) {
            record.recv_sub = null;
            return error.KqueueCtlFailed;
        }
        sub.lock();
        if (sub.cancel_requested.load(.acquire)) {
            record.recv_sub = null;
            _ = self.applyInterest(record);
            sub.state = .done;
            sub.unlock();
            return error.Canceled;
        }
        sub.owner = io;
        sub.state = .armed;
        sub.next = self.recv_subs;
        self.recv_subs = sub;
        sub.unlock();
        self.inflight_count += 1;
        _ = self.recv_active.fetchAdd(1, .acq_rel);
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
        return self.send_host.start(io, op);
    }

    pub fn startSendFallback(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        if (self.dispatch.send == null) return error.Unsupported;
        return self.send_host.start(io, op);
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

    pub fn migrateRecv(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        _ = io;
        var count: usize = 0;
        var sub = self.recv_subs;
        while (sub) |active| {
            const next = active.next;
            var started = false;
            active.lock();
            if (active.state == .armed and active.migrate_to == null) {
                active.migrate_to = target;
                active.state = .canceling;
                started = true;
            }
            active.unlock();
            if (started) {
                self.finishRecv(active, .{ .err = error.Canceled });
                count += 1;
            }
            sub = next;
        }
        return count;
    }

    pub fn postRecvCancel(self: *Driver, sub: *RecvSubscription) void {
        var head = self.incoming_subs.load(.acquire);
        while (true) {
            sub.incoming_next = head;
            head = self.incoming_subs.cmpxchgWeak(head, sub, .acq_rel, .acquire) orelse break;
        }
        self.wake();
    }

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
        sub.unlock();

        const record = self.registry.getOrCreate(sub.fd);
        if (record.read != null or record.recv_sub != null or record.accept_sub != null) {
            return error.InvalidArgument;
        }
        record.accept_sub = sub;
        if (!self.applyInterest(record)) {
            record.accept_sub = null;
            return error.KqueueCtlFailed;
        }
        sub.lock();
        if (sub.cancel_requested.load(.acquire)) {
            record.accept_sub = null;
            _ = self.applyInterest(record);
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
    }

    pub fn cancelAccept(self: *Driver, io: request.IoContext, sub: *AcceptSubscription) !void {
        _ = io;
        self.requestCancelLocalAccept(sub);
    }

    pub fn migrateAccept(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        _ = io;
        var count: usize = 0;
        var sub = self.accept_subs;
        while (sub) |active| {
            const next = active.next;
            var started = false;
            active.lock();
            if (active.state == .armed and active.migrate_to == null) {
                active.migrate_to = target;
                active.state = .canceling;
                started = true;
            }
            active.unlock();
            if (started) {
                self.finishAccept(active, .{ .err = error.Canceled });
                count += 1;
            }
            sub = next;
        }
        return count;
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

    /// What this driver supports. Provided-buffer recv and multishot accept are
    /// user-space loops over readiness. Send bundles are not available, so
    /// sends use the one-shot fallback.
    pub fn capabilities() capabilities_mod.Capabilities {
        return .{
            .pbuf_ring = true,
            .multishot_recv = true,
            .multishot_accept = true,
            .subscription_migration = true,
        };
    }

    pub fn route(self: *Driver) request.Route {
        return .{ .ctx = @ptrCast(self), .submit = forwardToOwner };
    }

    pub fn submit(self: *Driver, req: *Request) void {
        if (req.op == .cancel) self.resolveCancelRoute(req);
        if (req.route.submit) |forward| {
            if (req.route.ctx != @as(?*anyopaque, @ptrCast(self))) {
                forward(req.route.ctx, req);
                return;
            }
        }
        self.submitLocal(req);
    }

    /// A cancel has to run on the target's owner, even if the caller left the
    /// cancel route empty or stale.
    fn resolveCancelRoute(self: *Driver, req: *Request) void {
        _ = self;
        const target = req.op.cancel.target;
        if (target.route.submit != null) req.route = target.route;
    }

    fn submitLocal(self: *Driver, req: *Request) void {
        if (req.op == .cancel) {
            const target = req.op.cancel.target;
            if (target.route.submit) |forward| {
                if (target.route.ctx != @as(?*anyopaque, @ptrCast(self))) {
                    req.route = target.route;
                    forward(target.route.ctx, req);
                    return;
                }
            }
        }

        // A request accepted by this worker carries its owner, so a later
        // continuation can recover the owner from the completed request.
        if (req.route.submit == null) req.route = self.route();

        // A cancel can reach the owner before the target itself. It leaves a
        // flag on the target, which then completes as canceled on arrival.
        if (request.isCancelable(req.op) and req.takeCancel()) {
            self.rejectNow(req, error.Canceled);
            return;
        }

        self.inflight_count += 1;
        self.addPending(req);
        req.setState(.pending);
        switch (req.op) {
            .net_open => |op| {
                if (sys.openSocket(op.domain, op.kind)) |fd| {
                    self.completeOk(req, @intCast(fd));
                } else |err| {
                    self.completeErr(req, err);
                }
            },
            .net_bind => |op| self.completeErrno(req, sys.bindFd(op.fd, op.address), 0),
            .net_listen => |op| self.completeErrno(req, sys.listenFd(op.fd, op.backlog), 0),
            .net_accept => |op| self.tryAccept(op.fd, req),
            .net_connect => |op| self.tryConnect(req, op),
            .net_recv => |op| self.tryRead(op.fd, req, op.buffer),
            .net_send => |op| self.tryWrite(op.fd, req, op.buffer),
            .net_close => |op| self.closeSocket(req, op.fd),
            .cancel => |op| self.cancelTarget(req, op.target),
            .timer => |op| self.startTimer(req, op.duration_ns),
            .file_open, .file_read, .file_write => self.submitFile(req),
            .file_close => self.submitFile(req),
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
            self.drainRemote();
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
                self.remote.load(.acquire) == null and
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
        var ts: c.timespec = undefined;
        var timeout_ptr: ?*const c.timespec = null;
        if (self.pollTimeout(now, timeout_ns)) |ns| {
            ts = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            timeout_ptr = &ts;
        }

        const count = sys.keventWait(self.kq, &self.events, timeout_ptr);
        if (count < 0) {
            if (count != -sys.e.INTR) std.log.err("kevent failed: {}", .{-count});
        } else {
            for (self.events[0..@intCast(count)]) |event| self.handleEvent(event);
        }

        self.checkTimers();
        self.settle();
        return self.dispatched;
    }

    fn handleEvent(self: *Driver, event: sys.Kevent) void {
        if (event.udata == waker_tag) {
            sys.wakeRead(self.waker);
            return;
        }

        const record: *registration.Registration = @ptrFromInt(event.udata);
        var read_more = false;

        if (event.flags & ev_error != 0) {
            const code: i32 = @intCast(event.data);
            self.failRecord(record, sys.mapErr(code));
            return;
        }

        if (event.filter == filt_read) {
            if (record.read) |req| self.readyRead(record, req);
            if (record.recv_sub) |sub| read_more = self.readyRecvSub(record, sub);
            if (record.accept_sub) |sub| read_more = self.readyAcceptSub(record, sub);
        } else if (event.filter == filt_write) {
            if (record.write) |req| self.readyWrite(record, req);
        }

        if (event.flags & ev_eof != 0) {
            // We let the next syscall report the EOF or reset.
            if (event.filter == filt_read) {
                if (record.read) |req| self.readyRead(record, req);
                if (!read_more) {
                    if (record.recv_sub) |sub| {
                        self.finishRecv(sub, .{ .err = error.ConnectionResetByPeer });
                    }
                    if (record.accept_sub) |sub| {
                        self.finishAccept(sub, .{ .err = error.ConnectionResetByPeer });
                    }
                }
            }
            if (event.filter == filt_write) {
                if (record.write) |req| self.readyWrite(record, req);
            }
        }
    }

    fn failRecord(self: *Driver, record: *registration.Registration, err: anyerror) void {
        if (record.read) |req| {
            record.read = null;
            self.completeErr(req, err);
        }
        if (record.write) |req| {
            record.write = null;
            self.completeErr(req, err);
        }
        if (record.recv_sub) |sub| {
            record.recv_sub = null;
            self.finishRecv(sub, .{ .err = err });
        }
        if (record.accept_sub) |sub| {
            record.accept_sub = null;
            self.finishAccept(sub, .{ .err = err });
        }
        if (record.events != 0) {
            var changes: [2]sys.Kevent = undefined;
            var n: usize = 0;
            if (record.events & read_mask != 0) {
                changes[n] = .{
                    .ident = @intCast(record.fd),
                    .filter = filt_read,
                    .flags = ev_delete,
                    .fflags = 0,
                    .data = 0,
                    .udata = @intFromPtr(record),
                };
                n += 1;
            }
            if (record.events & write_mask != 0) {
                changes[n] = .{
                    .ident = @intCast(record.fd),
                    .filter = filt_write,
                    .flags = ev_delete,
                    .fflags = 0,
                    .data = 0,
                    .udata = @intFromPtr(record),
                };
                n += 1;
            }
            _ = self.applyChanges(changes[0..n]);
            record.events = 0;
        }
    }

    fn tryRead(self: *Driver, fd: i32, req: *Request, buffer: []u8) void {
        const res = sys.readFd(fd, buffer);
        if (res.err == 0) {
            self.completeOk(req, @intCast(res.rc));
        } else if (res.err == sys.e.AGAIN or res.err == sys.e.INTR) {
            self.arm(fd, req, true);
        } else {
            self.completeErr(req, sys.mapErr(res.err));
        }
    }

    fn tryWrite(self: *Driver, fd: i32, req: *Request, buffer: []const u8) void {
        const res = sys.writeFd(fd, buffer);
        if (res.err == 0) {
            self.completeOk(req, @intCast(res.rc));
        } else if (res.err == sys.e.AGAIN or res.err == sys.e.INTR) {
            self.arm(fd, req, false);
        } else {
            self.completeErr(req, sys.mapErr(res.err));
        }
    }

    fn tryAccept(self: *Driver, listener: i32, req: *Request) void {
        const res = sys.acceptFd(listener);
        if (res >= 0) {
            self.completeOk(req, @intCast(res));
        } else {
            const code = -res;
            if (code == sys.e.AGAIN or code == sys.e.INTR) {
                self.arm(listener, req, true);
            } else {
                self.completeErr(req, sys.mapErr(code));
            }
        }
    }

    fn tryConnect(self: *Driver, req: *Request, op: request.Op.NetConnect) void {
        const code = sys.connectFd(op.fd, op.address);
        if (code == 0) {
            self.completeOk(req, 0);
        } else if (code == sys.e.INPROGRESS or code == sys.e.AGAIN or code == sys.e.INTR) {
            self.arm(op.fd, req, false);
        } else {
            self.completeErr(req, sys.mapErr(code));
        }
    }

    fn finishConnect(self: *Driver, record: *registration.Registration, req: *Request) void {
        const so_error = sys.socketError(record.fd);
        record.write = null;
        self.updateInterest(record);
        if (so_error == 0) {
            self.completeOk(req, 0);
        } else {
            self.completeErr(req, sys.mapErr(so_error));
        }
    }

    fn arm(self: *Driver, fd: i32, req: *Request, is_read: bool) void {
        const record = self.registry.getOrCreate(fd);
        if (is_read) {
            std.debug.assert(record.read == null);
            record.read = req;
        } else {
            std.debug.assert(record.write == null);
            record.write = req;
        }
        self.updateInterest(record);
    }

    /// Apply the current read/write interest to kqueue. One-shot reads use
    /// edge-triggered interest. Standing subscriptions and accepts use
    /// level-triggered interest, so a partially drained batch is reported
    /// again. Returns false when the kernel rejects a change.
    fn applyInterest(self: *Driver, record: *registration.Registration) bool {
        const standing_read = record.recv_sub != null or record.accept_sub != null;
        const want_read = record.read != null or standing_read;
        const want_write = record.write != null;
        const have_read = record.events & read_mask != 0;
        const have_write = record.events & write_mask != 0;

        var changes: [2]sys.Kevent = undefined;
        var n: usize = 0;

        if (want_read != have_read) {
            changes[n] = .{
                .ident = @intCast(record.fd),
                .filter = filt_read,
                .flags = if (want_read) (if (standing_read) ev_add else ev_add | ev_clear) else ev_delete,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(record),
            };
            n += 1;
        }
        if (want_write != have_write) {
            changes[n] = .{
                .ident = @intCast(record.fd),
                .filter = filt_write,
                .flags = if (want_write) ev_add | ev_clear else ev_delete,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(record),
            };
            n += 1;
        }

        if (n != 0 and !self.applyChanges(changes[0..n])) return false;
        record.events = (if (want_read) read_mask else 0) | (if (want_write) write_mask else 0);
        return true;
    }

    fn updateInterest(self: *Driver, record: *registration.Registration) void {
        if (!self.applyInterest(record)) {
            self.failRecord(record, error.Unexpected);
        }
    }

    /// Fill slabs from the subscription's tier while the socket is readable.
    /// Returns true when the batch limit stopped the loop with the socket still
    /// armed, so a failure flag must not end the subscription yet.
    fn readyRecvSub(self: *Driver, record: *registration.Registration, sub: *RecvSubscription) bool {
        var handled: usize = 0;
        while (handled < max_sub_batch) {
            if (sub.state != .armed) return false;
            const tier = sub.pool.tier(sub.tier);
            var slab_id: u32 = undefined;
            if (!tier.takeOne(&slab_id)) {
                self.finishRecv(sub, .{ .err = error.NoBuffers });
                return false;
            }
            const slab = tier.slice(slab_id);
            const res = sys.readFd(record.fd, slab);
            if (res.err == 0) {
                if (res.rc == 0) {
                    tier.giveOne(slab_id);
                    self.finishRecv(sub, .{ .ok = 0 });
                    return false;
                }
                const n: usize = @intCast(res.rc);
                const lease: recv_subscription.RecvLease = .{
                    .pool = sub.pool,
                    .tier = sub.tier,
                    .slab_id = slab_id,
                    .data = slab[0..@min(n, slab.len)],
                };
                if (self.dispatch.recv) |func| func(self.dispatch.ctx, sub, .{ .data = lease });
                handled += 1;
                continue;
            }
            tier.giveOne(slab_id);
            if (res.err == sys.e.AGAIN or res.err == sys.e.INTR) return false;
            self.finishRecv(sub, .{ .err = sys.mapErr(res.err) });
            return false;
        }
        return true;
    }

    fn readyAcceptSub(self: *Driver, record: *registration.Registration, sub: *AcceptSubscription) bool {
        var handled: usize = 0;
        while (handled < max_sub_batch) {
            if (sub.state != .armed) return false;
            const res = sys.acceptFd(record.fd);
            if (res >= 0) {
                const accepted: request.Handle = @intCast(res);
                if (self.dispatch.accept) |func| func(self.dispatch.ctx, sub, .{ .accepted = accepted });
                handled += 1;
                continue;
            }
            const code = -res;
            if (code == sys.e.AGAIN or code == sys.e.INTR) return false;
            self.finishAccept(sub, .{ .err = sys.mapErr(code) });
            return false;
        }
        return true;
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
        if (self.registry.find(sub.fd)) |record| {
            if (record.recv_sub == sub) {
                record.recv_sub = null;
                self.updateInterest(record);
            }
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
        if (self.registry.find(sub.fd)) |record| {
            if (record.accept_sub == sub) {
                record.accept_sub = null;
                self.updateInterest(record);
            }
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

    /// Apply kevent changes. Debug builds ask for a receipt per change, so a
    /// failed item names itself. Release builds only use the batch return.
    fn applyChanges(self: *Driver, changes: []sys.Kevent) bool {
        if (changes.len == 0) return true;
        if (comptime is_debug) {
            var receipts: [2]sys.Kevent = undefined;
            for (changes) |*change| change.flags |= ev_receipt;
            const rc = sys.keventChangeReceipts(self.kq, changes, receipts[0..changes.len]);
            if (rc < 0) {
                std.log.warn("kevent change batch failed: errno {d}", .{-rc});
                return false;
            }
            var ok = true;
            for (receipts[0..@intCast(rc)]) |receipt| {
                if (receipt.flags & ev_error != 0 and receipt.data != 0) {
                    std.log.warn(
                        "kevent change failed: ident={d} filter={d} errno={d}",
                        .{ receipt.ident, receipt.filter, receipt.data },
                    );
                    ok = false;
                }
            }
            return ok;
        }
        return sys.keventChange(self.kq, changes) == 0;
    }
    fn readyRead(self: *Driver, record: *registration.Registration, req: *Request) void {
        switch (req.op) {
            .net_recv => |op| {
                const res = sys.readFd(record.fd, op.buffer);
                if (res.err == 0) {
                    record.read = null;
                    self.updateInterest(record);
                    self.completeOk(req, @intCast(res.rc));
                } else if (res.err != sys.e.AGAIN and res.err != sys.e.INTR) {
                    record.read = null;
                    self.updateInterest(record);
                    self.completeErr(req, sys.mapErr(res.err));
                }
            },
            .net_accept => {
                const res = sys.acceptFd(record.fd);
                if (res >= 0) {
                    record.read = null;
                    self.updateInterest(record);
                    self.completeOk(req, @intCast(res));
                } else {
                    const code = -res;
                    if (code != sys.e.AGAIN and code != sys.e.INTR) {
                        record.read = null;
                        self.updateInterest(record);
                        self.completeErr(req, sys.mapErr(code));
                    }
                }
            },
            else => unreachable,
        }
    }

    fn readyWrite(self: *Driver, record: *registration.Registration, req: *Request) void {
        switch (req.op) {
            .net_send => |op| {
                const res = sys.writeFd(record.fd, op.buffer);
                if (res.err == 0) {
                    record.write = null;
                    self.updateInterest(record);
                    self.completeOk(req, @intCast(res.rc));
                } else if (res.err != sys.e.AGAIN and res.err != sys.e.INTR) {
                    record.write = null;
                    self.updateInterest(record);
                    self.completeErr(req, sys.mapErr(res.err));
                }
            },
            .net_connect => self.finishConnect(record, req),
            else => unreachable,
        }
    }

    /// Close a socket. A close is only a close. Outstanding operations on the
    /// handle belong to the caller, and we do not cancel or drain them here.
    /// Removing the socket registration lets a reused fd start clean.
    fn closeSocket(self: *Driver, req: *Request, fd: i32) void {
        self.unregisterSocket(fd);
        sys.closeFd(fd);
        self.completeOk(req, 0);
    }

    fn unregisterSocket(self: *Driver, fd: i32) void {
        if (self.registry.find(fd)) |record| {
            if (record.events != 0) {
                var changes: [2]sys.Kevent = undefined;
                var n: usize = 0;
                if (record.events & read_mask != 0) {
                    changes[n] = .{ .ident = @intCast(fd), .filter = filt_read, .flags = ev_delete, .fflags = 0, .data = 0, .udata = @intFromPtr(record) };
                    n += 1;
                }
                if (record.events & write_mask != 0) {
                    changes[n] = .{ .ident = @intCast(fd), .filter = filt_write, .flags = ev_delete, .fflags = 0, .data = 0, .udata = @intFromPtr(record) };
                    n += 1;
                }
                _ = self.applyChanges(changes[0..n]);
            }
            self.registry.remove(fd);
        }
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

    /// Remaining wait time, or null to block until an event. Returns 0 for "do
    /// not block".
    fn pollTimeout(self: *Driver, now: u64, user_timeout_ns: ?u64) ?u64 {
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

        return timeout;
    }

    fn submitFile(self: *Driver, req: *Request) void {
        const pool = self.sidecar orelse {
            self.completeErr(req, error.FileIoUnavailable);
            return;
        };
        const storage = requestStorage(req);
        const file_task = &storage.file_task;
        file_task.driver = self;
        file_task.req = req;
        file_task.task = .{ .ctx = file_task, .run = runFileTask };
        pool.submit(&file_task.task);
    }

    fn runFileTask(raw: ?*anyopaque, task: *sidecar.Task) void {
        _ = task;
        const file_task: *FileTask = @ptrCast(@alignCast(raw.?));
        const req = file_task.req;
        const driver = file_task.driver;

        switch (req.op) {
            .file_open => |op| {
                if (op.path.len >= file_task.path.len) {
                    req.result = .{ .err = error.NameTooLong };
                } else {
                    @memcpy(file_task.path[0..op.path.len], op.path);
                    file_task.path[op.path.len] = 0;
                    const fd = sys.openFile(file_task.path[0..op.path.len :0], op.flags, op.mode);
                    req.result = if (fd >= 0) .{ .ok = @intCast(fd) } else .{ .err = sys.mapErr(-fd) };
                }
            },
            .file_read => |op| {
                const res = sys.preadvFd(op.fd, op.buffer, op.offset);
                req.result = if (res.err == 0) .{ .ok = @intCast(res.rc) } else .{ .err = sys.mapErr(res.err) };
            },
            .file_write => |op| {
                const res = sys.pwritevFd(op.fd, op.buffer, op.offset);
                req.result = if (res.err == 0) .{ .ok = @intCast(res.rc) } else .{ .err = sys.mapErr(res.err) };
            },
            .file_close => |op| {
                sys.closeFd(op.fd);
                req.result = .{ .ok = 0 };
            },
            else => req.result = .{ .err = error.Unexpected },
        }

        driver.postRemote(req);
    }

    fn postRemote(self: *Driver, req: *Request) void {
        var head = self.remote.load(.acquire);
        while (true) {
            req.next = head;
            head = self.remote.cmpxchgWeak(head, req, .acq_rel, .acquire) orelse break;
        }
        self.wake();
    }

    fn drainRemote(self: *Driver) void {
        var maybe = self.remote.swap(null, .acq_rel);
        while (maybe) |req| {
            const next = req.next;
            req.next = null;
            self.complete(req, req.result);
            maybe = next;
        }
    }

    /// Cancel a target request. Socket ops and timers leave their pending state
    /// right away. Sidecar file ops cannot interrupt their blocking syscall, so
    /// we flag them and report Canceled once the task finishes.
    fn cancelTarget(self: *Driver, req: *Request, target: *Request) void {
        if (!request.isCancelable(target.op)) {
            self.completeOk(req, 0);
            return;
        }
        switch (target.getState()) {
            .idle, .queued => target.requestCancel(),
            .pending => self.cancelPending(target),
            .done => {},
        }
        self.completeOk(req, 0);
    }

    /// Cancel one pending op. We return after removing it from the pending
    /// list, or leave it pending when its sidecar task has to finish first.
    fn cancelPending(self: *Driver, target: *Request) void {
        switch (target.op) {
            .file_read, .file_write => target.requestCancel(),
            .timer => {
                if (self.takeTimer(target)) {
                    self.completeErr(target, error.Canceled);
                    return;
                }
                target.requestCancel();
            },
            .net_accept, .net_connect, .net_recv, .net_send => {
                if (self.takeRegistered(target)) |_| {
                    self.completeErr(target, error.Canceled);
                    return;
                }
                target.requestCancel();
            },
            .net_open, .net_bind, .net_listen, .net_close, .cancel, .file_open, .file_close => {},
        }
    }

    fn takeRegistered(self: *Driver, target: *Request) ?*registration.Registration {
        var bucket: usize = 0;
        while (bucket < registry_bucket_count) : (bucket += 1) {
            var maybe = self.registry.buckets[bucket];
            while (maybe) |record| {
                if (record.read == target) {
                    record.read = null;
                    self.updateInterest(record);
                    return record;
                }
                if (record.write == target) {
                    record.write = null;
                    self.updateInterest(record);
                    return record;
                }
                maybe = record.hash_next;
            }
        }
        return null;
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

    /// Cancel every cancelable outstanding op during teardown. Ops such as
    /// opens and closes stay and finish on their own, so their sidecar tasks
    /// are not completed twice.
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

fn emitSendEvent(raw: ?*anyopaque, op: *SendOperation, event: SendEvent) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    if (self.dispatch.send) |func| func(self.dispatch.ctx, op, event);
}

fn cancelFallbackRequest(raw: ?*anyopaque, req: *Request) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    if (req.getState() != .pending) return;
    self.cancelPending(req);
}
