//! epoll backend. One driver per worker, created and polled on that worker.
//!
//! Same contract as io_uring: `init`, `deinit`, `submit`, and `wait` run on the
//! owner thread, `wake` is safe from any thread, and completions go through the
//! injected `Dispatch`. Sockets are owned by the registration instance that
//! carries them, so ops from another worker forward to the owner.
//!
//! Handles must be non-blocking. Each op tries its syscall first and registers
//! interest only when the kernel says it would block.

const std = @import("std");
const linux = std.os.linux;

const request = @import("../request.zig");
const Request = request.Request;
const recv_subscription = @import("../recv_subscription.zig");
const accept_subscription = @import("../accept_subscription.zig");
const send = @import("../send.zig");
const buffer_pool = @import("../buffer_pool.zig");
const RecvSubscription = recv_subscription.RecvSubscription;
const RecvEvent = recv_subscription.RecvEvent;
const AcceptSubscription = accept_subscription.AcceptSubscription;
const AcceptEvent = accept_subscription.AcceptEvent;
const SendOperation = send.SendOperation;
const SendEvent = send.SendEvent;
const registration = @import("../registration.zig");
const sys = @import("../sys/linux.zig");
const sidecar = @import("../sidecar.zig");
const send_fallback = @import("../send_fallback.zig");
const capabilities_mod = @import("../capabilities.zig");

const waker_tag: u64 = 1; // records are 8-byte aligned, so the tag cannot collide
const max_events = 64;
/// Most receive or accept events we handle for one standing subscription in one
/// readiness event. Level-triggered interest reports the socket again when more
/// work remains.
const max_sub_batch = 32;
const ns_per_ms: u64 = std.time.ns_per_ms;
const registry_bucket_count = registration.Registry.bucket_count;
const accept_flags: u32 = @intCast(linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
const err_again: i32 = @intCast(@backingInt(linux.E.AGAIN));
const err_intr: i32 = @intCast(@backingInt(linux.E.INTR));

pub const Driver = struct {
    epfd: i32 = -1,
    waker_fd: i32 = -1,
    dispatch: Dispatch = undefined,
    dispatched: u32 = 0,
    inflight_count: usize = 0,
    pending_head: ?*Request = null,
    pending_tail: ?*Request = null,
    registry: registration.Registry = .{},
    events: [max_events]linux.epoll_event = undefined,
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

    pub fn init(self: *Driver, options: Options) !void {
        self.dispatch = options.dispatch;
        self.sidecar = options.sidecar;
        self.send_host = .init(.{
            .ctx = self,
            .emit = emitSendEvent,
            .cancel_request = cancelFallbackRequest,
        });

        const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => self.epfd = @intCast(rc),
            else => return error.EpollCreateFailed,
        }
        errdefer _ = linux.close(self.epfd);

        self.waker_fd = try sys.eventfdCreate(linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        errdefer _ = linux.close(self.waker_fd);

        var event: linux.epoll_event = .{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = waker_tag },
        };
        if (linux.errno(linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, self.waker_fd, &event)) != .SUCCESS) {
            return error.EpollCtlFailed;
        }
    }

    pub fn deinit(self: *Driver) void {
        std.debug.assert(self.inflight_count == 0);
        std.debug.assert(self.recv_subs == null and self.accept_subs == null);
        std.debug.assert(self.recv_event_head == null and self.accept_event_head == null);
        std.debug.assert(self.send_host.count() == 0);
        self.send_host.engine.deinit();
        self.registry.deinit();
        _ = linux.close(self.epfd);
        _ = linux.close(self.waker_fd);
    }

    pub fn inflight(self: *const Driver) usize {
        return self.inflight_count;
    }

    /// Safe from any thread.
    pub fn wake(self: *Driver) void {
        sys.eventfdWrite(self.waker_fd);
    }

    /// epoll has no kernel provided-buffer groups, so the driver emulates the
    /// subscription API. Readiness wakes the owner, which takes a slab from the
    /// tier pool and fills it with one read.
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
            return error.EpollCtlFailed;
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

    /// Request cancellation of a receive subscription. We queue the terminal
    /// event and deliver it on the owner's next drain, as on io_uring.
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
            return error.EpollCtlFailed;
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

    /// epoll keeps per-socket registration state, so ops for a socket owned by
    /// another worker forward to that worker.
    pub const needs_owner_routing = true;
    pub const needs_sidecar = true;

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
            .net_bind => |op| {
                var storage: linux.sockaddr.storage = undefined;
                const len = sys.fillSockaddr(op.address, &storage);
                self.completeSyscall(req, linux.bind(op.fd, @ptrCast(&storage), len), 0);
            },
            .net_listen => |op| {
                self.completeSyscall(req, linux.listen(op.fd, op.backlog), 0);
            },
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

        const now = nowNs();
        const timeout = self.pollTimeout(now, timeout_ns);

        const rc = linux.epoll_wait(self.epfd, &self.events, max_events, timeout);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => {},
            else => |err| {
                std.log.err("epoll_wait failed: {}", .{err});
                return self.dispatched;
            },
        }

        for (self.events[0..rc]) |event| self.handleEvent(event);
        self.checkTimers();
        self.settle();
        return self.dispatched;
    }

    fn tryRead(self: *Driver, fd: i32, req: *Request, buffer: []u8) void {
        const rc = linux.read(fd, buffer.ptr, buffer.len);
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, rc),
            .INTR, .AGAIN => self.arm(fd, req, true),
            else => |err| self.completeErr(req, sys.mapErr(err)),
        }
    }

    fn tryWrite(self: *Driver, fd: i32, req: *Request, buffer: []const u8) void {
        // MSG_NOSIGNAL keeps a closed peer from raising SIGPIPE, so the send
        // reports EPIPE instead.
        const rc = linux.sendto(fd, buffer.ptr, buffer.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, rc),
            .INTR, .AGAIN => self.arm(fd, req, false),
            else => |err| self.completeErr(req, sys.mapErr(err)),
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

    /// File ops have no epoll equivalent, so they run on the sidecar pool.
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
                    const rc = linux.openat(
                        linux.AT.FDCWD,
                        file_task.path[0..op.path.len :0],
                        @bitCast(op.flags),
                        op.mode,
                    );
                    req.result = switch (linux.errno(rc)) {
                        .SUCCESS => .{ .ok = rc },
                        else => |err| .{ .err = sys.mapErr(err) },
                    };
                }
            },
            .file_read => |op| {
                var iovec = [1]linux.iovec{.{ .base = op.buffer.ptr, .len = op.buffer.len }};
                const rc = linux.preadv(op.fd, &iovec, 1, @intCast(op.offset));
                req.result = switch (linux.errno(rc)) {
                    .SUCCESS => .{ .ok = rc },
                    else => |err| .{ .err = sys.mapErr(err) },
                };
            },
            .file_write => |op| {
                var iovec = [1]linux.iovec_const{.{ .base = op.buffer.ptr, .len = op.buffer.len }};
                const rc = linux.pwritev(op.fd, &iovec, 1, @intCast(op.offset));
                req.result = switch (linux.errno(rc)) {
                    .SUCCESS => .{ .ok = rc },
                    else => |err| .{ .err = sys.mapErr(err) },
                };
            },
            .file_close => |op| {
                const rc = linux.close(op.fd);
                req.result = switch (linux.errno(rc)) {
                    .SUCCESS => .{ .ok = 0 },
                    else => |err| .{ .err = sys.mapErr(err) },
                };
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

    /// Close a socket. A close is only a close. Outstanding operations on the
    /// handle belong to the caller, and we do not cancel or drain them here.
    /// Removing the socket registration lets a reused fd start clean.
    fn closeSocket(self: *Driver, req: *Request, fd: i32) void {
        self.unregisterSocket(fd);
        const rc = linux.close(fd);
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, 0),
            else => |err| self.completeErr(req, sys.mapErr(err)),
        }
    }

    fn unregisterSocket(self: *Driver, fd: i32) void {
        if (self.registry.find(fd)) |record| {
            if (record.events != 0) {
                _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, fd, null);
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

    /// Apply the current read/write interest to epoll. Returns false when the
    /// kernel rejects the registration, and the caller decides how to fail
    /// pending work. The record keeps its previous event mask.
    fn applyInterest(self: *Driver, record: *registration.Registration) bool {
        var mask: u32 = 0;
        if (record.read != null or record.recv_sub != null or record.accept_sub != null) {
            mask |= linux.EPOLL.IN;
        }
        if (record.write != null) mask |= linux.EPOLL.OUT;

        if (mask == 0) {
            if (record.events != 0) {
                _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, record.fd, null);
                record.events = 0;
            }
            return true;
        }

        var event: linux.epoll_event = .{
            .events = mask,
            .data = .{ .u64 = @intFromPtr(record) },
        };
        const op: u32 = if (record.events == 0) linux.EPOLL.CTL_ADD else linux.EPOLL.CTL_MOD;
        if (linux.errno(linux.epoll_ctl(self.epfd, op, record.fd, &event)) != .SUCCESS) {
            return false;
        }
        record.events = mask;
        return true;
    }

    fn updateInterest(self: *Driver, record: *registration.Registration) void {
        if (!self.applyInterest(record)) {
            self.failRecord(record, error.Unexpected);
        }
    }

    /// The registration is unusable, so fail every read-side and write-side
    /// op to avoid stranding any.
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
            _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, record.fd, null);
            record.events = 0;
        }
    }

    fn handleEvent(self: *Driver, event: linux.epoll_event) void {
        if (event.data.u64 == waker_tag) {
            sys.eventfdRead(self.waker_fd);
            return;
        }

        const record: *registration.Registration = @ptrFromInt(@as(usize, @intCast(event.data.u64)));
        var read_more = false;

        if (event.events & linux.EPOLL.IN != 0) {
            if (record.read) |req| self.readyRead(record, req);
            if (record.recv_sub) |sub| read_more = self.readyRecvSub(record, sub);
            if (record.accept_sub) |sub| read_more = self.readyAcceptSub(record, sub);
        }
        if (event.events & linux.EPOLL.OUT != 0) {
            if (record.write) |req| self.readyWrite(record, req);
        }

        const failed = event.events & (linux.EPOLL.ERR | linux.EPOLL.HUP) != 0;
        if (failed) {
            if (record.read) |req| {
                record.read = null;
                self.updateInterest(record);
                self.completeErr(req, error.ConnectionResetByPeer);
            }
            if (record.write) |req| {
                record.write = null;
                self.updateInterest(record);
                self.completeErr(req, error.ConnectionResetByPeer);
            }
            // A standing subscription reports EOF or its error through the
            // read/accept syscall. We force an error only when the handler
            // could not drain and left no pending result. A full batch leaves
            // the level-triggered registration armed for the next wait.
            if (!read_more) {
                if (record.recv_sub) |sub| {
                    self.finishRecv(sub, .{ .err = error.ConnectionResetByPeer });
                }
                if (record.accept_sub) |sub| {
                    self.finishAccept(sub, .{ .err = error.ConnectionResetByPeer });
                }
            }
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
            if (res.err == err_again or res.err == err_intr) return false;
            self.finishRecv(sub, .{ .err = sys.mapErr(@fromBackingInt(@intCast(res.err))) });
            return false;
        }
        return true;
    }

    fn readyAcceptSub(self: *Driver, record: *registration.Registration, sub: *AcceptSubscription) bool {
        var handled: usize = 0;
        while (handled < max_sub_batch) {
            if (sub.state != .armed) return false;
            const rc = linux.accept4(record.fd, null, null, accept_flags);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    const accepted: request.Handle = @intCast(rc);
                    if (self.dispatch.accept) |func| func(self.dispatch.ctx, sub, .{ .accepted = accepted });
                    handled += 1;
                },
                .INTR, .AGAIN => return false,
                else => |err| {
                    self.finishAccept(sub, .{ .err = sys.mapErr(err) });
                    return false;
                },
            }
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

    fn completeSyscall(self: *Driver, req: *Request, rc: usize, ok_value: usize) void {
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, ok_value),
            else => |err| self.completeErr(req, sys.mapErr(err)),
        }
    }

    fn tryAccept(self: *Driver, listener: i32, req: *Request) void {
        const rc = linux.accept4(listener, null, null, accept_flags);
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, rc),
            .INTR, .AGAIN => self.arm(listener, req, true),
            else => |err| self.completeErr(req, sys.mapErr(err)),
        }
    }

    fn tryConnect(self: *Driver, req: *Request, op: request.Op.NetConnect) void {
        var storage: linux.sockaddr.storage = undefined;
        const len = sys.fillSockaddr(op.address, &storage);
        const rc = linux.connect(op.fd, @ptrCast(&storage), len);
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, 0),
            .INPROGRESS, .AGAIN, .INTR => self.arm(op.fd, req, false),
            else => |err| self.completeErr(req, sys.mapErr(err)),
        }
    }

    fn finishConnect(self: *Driver, record: *registration.Registration, req: *Request) void {
        var so_error: i32 = 0;
        var len: linux.socklen_t = @sizeOf(i32);
        const rc = linux.getsockopt(record.fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&so_error), &len);
        record.write = null;
        self.updateInterest(record);
        if (linux.errno(rc) != .SUCCESS) {
            self.completeErr(req, error.Unexpected);
            return;
        }
        if (so_error == 0) {
            self.completeOk(req, 0);
        } else {
            self.completeErr(req, sys.mapErr(@fromBackingInt(@intCast(@as(u16, @intCast(so_error))))));
        }
    }

    fn readyRead(self: *Driver, record: *registration.Registration, req: *Request) void {
        switch (req.op) {
            .net_recv => |op| {
                const rc = linux.read(record.fd, op.buffer.ptr, op.buffer.len);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        record.read = null;
                        self.updateInterest(record);
                        self.completeOk(req, rc);
                    },
                    .INTR, .AGAIN => {},
                    else => |err| {
                        record.read = null;
                        self.updateInterest(record);
                        self.completeErr(req, sys.mapErr(err));
                    },
                }
            },
            .net_accept => {
                const rc = linux.accept4(record.fd, null, null, accept_flags);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        record.read = null;
                        self.updateInterest(record);
                        self.completeOk(req, rc);
                    },
                    .INTR, .AGAIN => {},
                    else => |err| {
                        record.read = null;
                        self.updateInterest(record);
                        self.completeErr(req, sys.mapErr(err));
                    },
                }
            },
            else => unreachable,
        }
    }

    fn readyWrite(self: *Driver, record: *registration.Registration, req: *Request) void {
        switch (req.op) {
            .net_send => |op| {
                const rc = linux.sendto(record.fd, op.buffer.ptr, op.buffer.len, linux.MSG.NOSIGNAL, null, 0);
                switch (linux.errno(rc)) {
                    .SUCCESS => {
                        record.write = null;
                        self.updateInterest(record);
                        self.completeOk(req, rc);
                    },
                    .INTR, .AGAIN => {},
                    else => |err| {
                        record.write = null;
                        self.updateInterest(record);
                        self.completeErr(req, sys.mapErr(err));
                    },
                }
            },
            .net_connect => self.finishConnect(record, req),
            else => unreachable,
        }
    }
    fn startTimer(self: *Driver, req: *Request, duration_ns: u64) void {
        const storage = requestStorage(req);
        storage.deadline_ns = nowNs() + duration_ns;
        storage.timer_next = self.timer_head;
        self.timer_head = req;
    }

    fn checkTimers(self: *Driver) void {
        const now = nowNs();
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

    fn pollTimeout(self: *Driver, now: u64, user_timeout_ns: ?u64) i32 {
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

        const ns = timeout orelse return -1;
        const ms = (ns + ns_per_ms - 1) / ns_per_ms;
        return @intCast(@min(ms, @as(u64, std.math.maxInt(i32) - 1)));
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

    fn nowNs() u64 {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(linux.CLOCK.MONOTONIC, &ts)) != .SUCCESS) return 0;
        const sec: u64 = if (ts.sec < 0) 0 else @intCast(ts.sec);
        const nsec: u64 = if (ts.nsec < 0) 0 else @intCast(ts.nsec);
        return sec * std.time.ns_per_s + nsec;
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
