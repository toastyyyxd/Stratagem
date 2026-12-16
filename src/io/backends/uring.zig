//! io_uring backend. One driver per worker, created and polled on that worker.
//!
//! The backend contract, on the owning worker unless noted:
//!
//!   init()              create the backend and arm its wake source
//!   deinit()            free it, only when inflight() == 0
//!   submit(req)         queue one op without blocking
//!   wait(timeout_ns)    block for a completion or wake, then run each
//!                       completion's continuation inline
//!   wake()              make a blocked wait return, safe from any thread
//!   inflight()          ops submitted and not yet completed
//!
//! Submit and wait are owner-thread only. A foreign thread queues its own
//! request and then calls wake. A continuation must not call wait, deinit, or
//! free its own request. The caller leaves a request alone until its
//! continuation runs.

const std = @import("std");
const linux = std.os.linux;

const request = @import("../request.zig");
const Request = request.Request;
const sys = @import("../sys/linux.zig");
const sidecar = @import("../sidecar.zig");
const capabilities = @import("../capabilities.zig");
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

pub const Capabilities = capabilities.Capabilities;

/// user_data tags. Request and subscription pointers are 8-byte aligned, so
/// the low bits are free for internal completions.
const waker_ud: u64 = 1;
const cancel_tag: u64 = 2;
const accept_tag: u64 = 3;
const recv_tag: u64 = 4;
const recv_tag_mask: u64 = 7;
/// Send-bundle operation pointers use the top bit. User pointers never set it.
const send_tag: u64 = 1 << 63;

pub const max_tiers = buffer_pool.max_tiers;

const timeout_result: i32 = -@as(i32, @intCast(@backingInt(linux.E.TIME)));

/// `IORING_FEAT_RECVSEND_BUNDLE` from `io_uring_setup(2)`. The pinned std
/// headers do not define this feature bit.
const feat_recvsend_bundle: u32 = 1 << 14;

var cached_caps = std.atomic.Value(u32).init(std.math.maxInt(u32));

/// Probe the optional io_uring features once. A null result means io_uring
/// itself could not be created.
///
/// `pbuf_ring` comes from registering and freeing a one-entry non-incremental
/// buffer ring. `send_bundle` comes from the setup feature bit. Multishot recv
/// and accept each run on a real socket and must produce a `MORE` completion
/// and a cancel terminal. `msg_ring` is probed by sending a data message
/// between two rings.
pub fn probeCapabilities() ?Capabilities {
    var ring = linux.IoUring.init(8, 0) catch return null;
    defer ring.deinit();

    var caps: Capabilities = .{ .subscription_migration = true };
    caps.send_bundle = (ring.features & feat_recvsend_bundle) != 0;

    if (linux.IoUring.setup_buf_ring(ring.fd, 1, 0, .{ .inc = false })) |br| {
        caps.pbuf_ring = true;
        linux.IoUring.free_buf_ring(ring.fd, br, 1, 0);
    } else |_| {}

    caps.multishot_recv = probeMultishotRecv();
    if (caps.multishot_recv) caps.pbuf_ring = true;
    caps.multishot_accept = probeMultishotAccept();

    if (linux.IoUring.init(2, 0)) |target| {
        var target_ring = target;
        defer target_ring.deinit();
        if (ring.get_sqe()) |sqe| {
            sqe.prep_rw(.MSG_RING, target_ring.fd, 0, 0x1234, 0x5678);
            sqe.user_data = 0x9abc;
            if (ring.submit()) |_| {
                var cqes: [1]linux.io_uring_cqe = undefined;
                var tries: usize = 0;
                while (tries < 10) : (tries += 1) {
                    const n = target_ring.copy_cqes(&cqes, 0) catch break;
                    if (n > 0) {
                        caps.msg_ring = cqes[0].user_data == 0x5678 and cqes[0].res == 0x1234;
                        break;
                    }
                    var ts = linux.timespec{ .sec = 0, .nsec = 1_000_000 };
                    _ = linux.nanosleep(&ts, null);
                }
            } else |_| {}
        } else |_| {}
    } else |_| {}

    return caps;
}

pub fn cachedCapabilities() Capabilities {
    const raw = cached_caps.load(.acquire);
    if (raw != std.math.maxInt(u32)) return Capabilities.decode(raw);
    const caps = probeCapabilities() orelse Capabilities{};
    cached_caps.store(caps.encode(), .release);
    return caps;
}

const probe_recv_ud: u64 = 0x7001;
const probe_recv_cancel_ud: u64 = 0x7002;
const probe_accept_ud: u64 = 0x7101;
const probe_accept_cancel_ud: u64 = 0x7102;
const probe_timeout_ticks = 100;

/// The recv probe offers a buffer that a broken kernel may keep visible
/// forever. File lifetime keeps it valid.
var probe_recv_buffer: [32]u8 align(8) = undefined;

fn probeWaitTick() void {
    var ts = linux.timespec{ .sec = 0, .nsec = 1_000_000 };
    _ = linux.nanosleep(&ts, null);
}

/// Try a real multishot recv with a provided buffer. We need a data completion
/// with `BUFFER | MORE`, then a cancel terminal without `MORE`. A kernel that
/// leaves the request pending fails the probe. We leave the ring and its pbuf
/// mapping allocated, because the kernel may still reference them.
fn probeMultishotRecv() bool {
    var ring = linux.IoUring.init(8, 0) catch return false;
    const pair = sys.makeSocketPair() catch {
        ring.deinit();
        return false;
    };
    defer {
        sys.closeFd(pair[0]);
        sys.closeFd(pair[1]);
    }

    const br = linux.IoUring.setup_buf_ring(ring.fd, 1, 0, .{ .inc = false }) catch {
        ring.deinit();
        return false;
    };
    linux.IoUring.buf_ring_add(br, &probe_recv_buffer, 1, 0, 0);
    linux.IoUring.buf_ring_advance(br, 1);

    const sqe = ring.get_sqe() catch {
        linux.IoUring.free_buf_ring(ring.fd, br, 1, 0);
        ring.deinit();
        return false;
    };
    sqe.prep_rw(.RECV, pair[0], 0, 0, 0);
    sqe.flags = linux.IOSQE_BUFFER_SELECT;
    sqe.ioprio = linux.IORING_RECV_MULTISHOT;
    sqe.buf_index = 0;
    sqe.user_data = probe_recv_ud;
    _ = ring.submit() catch {
        // The SQE may already be visible, so we do not free memory it could
        // still reach.
        return false;
    };

    const message = "multishot-probe";
    const wrote = sys.writeFd(pair[1], message);
    var cancel_sent = false;
    var saw_multishot_data = false;
    var terminal = false;
    var tries: usize = 0;
    while (tries < probe_timeout_ticks and !terminal) : (tries += 1) {
        var cqes: [8]linux.io_uring_cqe = undefined;
        const count = ring.copy_cqes(&cqes, 0) catch 0;
        for (cqes[0..count]) |cqe| {
            if (cqe.user_data != probe_recv_ud) continue;
            if (cqe.res >= 0 and
                (cqe.flags & linux.IORING_CQE_F_BUFFER) != 0 and
                cqe.res == message.len and
                (cqe.flags & linux.IORING_CQE_F_MORE) != 0)
            {
                saw_multishot_data = true;
            }
            if (cqe.flags & linux.IORING_CQE_F_MORE == 0) terminal = true;
        }
        if (!terminal and (saw_multishot_data or wrote.rc != message.len) and !cancel_sent) {
            if (ring.get_sqe()) |cancel_sqe| {
                cancel_sqe.prep_cancel(probe_recv_ud, 0);
                cancel_sqe.user_data = probe_recv_cancel_ud;
                if (ring.submit()) |_| {
                    cancel_sent = true;
                } else |_| {}
            } else |_| {}
        }
        if (!terminal) probeWaitTick();
    }

    if (!terminal) return false;
    linux.IoUring.free_buf_ring(ring.fd, br, 1, 0);
    ring.deinit();
    return wrote.rc == message.len and saw_multishot_data;
}

/// Try a real multishot accept on a loopback listener with a pending
/// connection. We need one accepted handle with `MORE`, then a cancel terminal
/// without `MORE`. If the probe times out, we leave the ring allocated rather
/// than free one the kernel may still use.
fn probeMultishotAccept() bool {
    var ring = linux.IoUring.init(8, 0) catch return false;

    const listener_raw = linux.socket(
        linux.AF.INET,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
    );
    if (linux.errno(listener_raw) != .SUCCESS) {
        ring.deinit();
        return false;
    }
    const listener: i32 = @intCast(listener_raw);
    defer _ = linux.close(listener);

    var addr = std.mem.zeroes(linux.sockaddr.in);
    addr.family = linux.AF.INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (linux.errno(linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        ring.deinit();
        return false;
    }
    if (linux.errno(linux.listen(listener, 8)) != .SUCCESS) {
        ring.deinit();
        return false;
    }
    var bound = std.mem.zeroes(linux.sockaddr.in);
    var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(listener, @ptrCast(&bound), &bound_len)) != .SUCCESS) {
        ring.deinit();
        return false;
    }

    const client_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(client_raw) != .SUCCESS) {
        ring.deinit();
        return false;
    }
    const client: i32 = @intCast(client_raw);
    defer _ = linux.close(client);
    // We connect before arming so a failed connect leaves no pending request. A
    // completed connect against a listening socket queues the connection for
    // accept.
    if (linux.errno(linux.connect(client, @ptrCast(&bound), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        ring.deinit();
        return false;
    }

    const sqe = ring.get_sqe() catch {
        ring.deinit();
        return false;
    };
    sqe.prep_multishot_accept(listener, null, null, @intCast(linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC));
    sqe.user_data = probe_accept_ud;
    _ = ring.submit() catch return false;

    var cancel_sent = false;
    var saw_multishot_accept = false;
    var terminal = false;
    var tries: usize = 0;
    while (tries < probe_timeout_ticks and !terminal) : (tries += 1) {
        var cqes: [8]linux.io_uring_cqe = undefined;
        const count = ring.copy_cqes(&cqes, 0) catch 0;
        for (cqes[0..count]) |cqe| {
            if (cqe.user_data != probe_accept_ud) continue;
            if (cqe.res >= 0) {
                _ = linux.close(cqe.res);
                if (cqe.flags & linux.IORING_CQE_F_MORE != 0) saw_multishot_accept = true;
            }
            if (cqe.flags & linux.IORING_CQE_F_MORE == 0) terminal = true;
        }
        if (!terminal and saw_multishot_accept and !cancel_sent) {
            if (ring.get_sqe()) |cancel_sqe| {
                cancel_sqe.prep_cancel(probe_accept_ud, 0);
                cancel_sqe.user_data = probe_accept_cancel_ud;
                if (ring.submit()) |_| {
                    cancel_sent = true;
                } else |_| {}
            } else |_| {}
        }
        if (!terminal) probeWaitTick();
    }

    if (!terminal) return false;
    ring.deinit();
    return saw_multishot_accept;
}

const GroupSlot = struct {
    slab_id: u32 = 0,
    offered: bool = false,
};

/// One worker-local pbuf group for a tier. `slots` maps a kernel bid directly
/// to its slab ID and offer state. `free_slots` is a stack of slots that can
/// take new descriptors. Only the owner worker touches these fields.
const BufferGroup = struct {
    pool: *buffer_pool.Pool,
    tier: u8,
    group_id: u16,
    entries: u16,
    br: *align(std.heap.page_size_min) linux.io_uring_buf_ring,
    slots: []GroupSlot,
    free_slots: []u16,
    free_count: usize,
    subs: ?*RecvSubscription = null,
};

const SendGroup = struct {
    entries: u16,
    group_id: u16,
    br: *align(std.heap.page_size_min) linux.io_uring_buf_ring,
};

/// A forwarded send cancel. The token names the kernel request, so the owner
/// worker never dereferences workload-owned memory.
const SendCancel = struct {
    next: ?*SendCancel = null,
    cancel_token: u64,
};

pub const Driver = struct {
    ring: linux.IoUring = undefined,
    waker_fd: i32 = -1,
    waker_needs_rearm: bool = true,
    inflight_count: usize = 0,
    pending_head: ?*Request = null,
    pending_tail: ?*Request = null,
    cqe_buf: [64]linux.io_uring_cqe = undefined,
    dispatch: Dispatch = undefined,
    dispatched: u32 = 0,
    ready_head: ?*Request = null,
    ready_tail: ?*Request = null,
    incoming: std.atomic.Value(?*Request) = .init(null),
    incoming_subs: std.atomic.Value(?*RecvSubscription) = .init(null),
    incoming_accepts: std.atomic.Value(?*AcceptSubscription) = .init(null),
    incoming_sends: std.atomic.Value(?*SendCancel) = .init(null),
    accepts: ?*AcceptSubscription = null,
    groups: [max_tiers]?*BufferGroup = @splat(null),
    sends: ?*SendOperation = null,
    next_send_group: u16 = 256,
    recv_active: std.atomic.Value(u32) = .init(0),
    accept_active: std.atomic.Value(u32) = .init(0),
    send_active: std.atomic.Value(u32) = .init(0),

    /// Where completions go. The owner is the worker, and the pool decides
    /// whether to run the continuation inline or hand it back to the job
    /// queue.
    pub const Dispatch = struct {
        ctx: ?*anyopaque,
        func: *const fn (ctx: ?*anyopaque, req: *Request) void,
        /// Standing receive events. Runs on the owner worker.
        recv: ?*const fn (ctx: ?*anyopaque, sub: *RecvSubscription, event: RecvEvent) void = null,
        /// Standing accept events. Runs on the owner worker.
        accept: ?*const fn (ctx: ?*anyopaque, sub: *AcceptSubscription, event: AcceptEvent) void = null,
        /// Finite send-bundle events. Runs on the owner worker.
        send: ?*const fn (ctx: ?*anyopaque, op: *SendOperation, event: SendEvent) void = null,
    };

    pub const Options = struct {
        dispatch: Dispatch,
        /// Unused, since io_uring has native file io.
        sidecar: ?*sidecar.Sidecar = null,
    };

    /// Per-request backend scratch. Timer deadlines must stay valid in kernel
    /// space until the completion arrives.
    const Storage = struct {
        ts: linux.kernel_timespec = undefined,
        sa: linux.sockaddr.storage = undefined,
        pending_prev: ?*Request = null,
        pending_next: ?*Request = null,
        pending: u8 = 0,
        /// True while the one-shot accept request waits for listener readiness
        /// before retrying an accept that returned EAGAIN.
        accept_polling: bool = false,
    };

    comptime {
        std.debug.assert(@sizeOf(Storage) <= request.storage_size);
    }

    pub fn init(self: *Driver, options: Options) !void {
        self.dispatch = options.dispatch;
        const flags: u32 = linux.IORING_SETUP_SINGLE_ISSUER |
            linux.IORING_SETUP_DEFER_TASKRUN |
            linux.IORING_SETUP_COOP_TASKRUN;
        self.ring = linux.IoUring.init(256, flags) catch |err| switch (err) {
            error.ArgumentsInvalid => try linux.IoUring.init(256, 0),
            else => return err,
        };
        errdefer self.ring.deinit();

        self.waker_fd = try sys.eventfdCreate(linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        errdefer _ = linux.close(self.waker_fd);

        try self.armWaker();
        _ = try self.ring.submit();
    }

    pub fn deinit(self: *Driver) void {
        std.debug.assert(self.inflight_count == 0);
        for (&self.groups) |*slot| {
            if (slot.*) |group| {
                slot.* = null;
                self.destroyGroup(group);
            }
        }
        var send_op = self.sends;
        while (send_op) |op| {
            const next = op.next;
            if (op.group) |raw| {
                const group: *SendGroup = @ptrCast(@alignCast(raw));
                linux.IoUring.free_buf_ring(self.ring.fd, group.br, group.entries, group.group_id);
                std.heap.page_allocator.destroy(group);
            }
            send_op = next;
        }
        self.sends = null;
        self.ring.deinit();
        _ = linux.close(self.waker_fd);
    }

    pub fn inflight(self: *const Driver) usize {
        return self.inflight_count;
    }

    /// Safe from any thread.
    pub fn wake(self: *Driver) void {
        sys.eventfdWrite(self.waker_fd);
    }

    /// io_uring has no per-handle registration state, so handle ops run on the
    /// ring of the worker that submits them. A request records the driver that
    /// accepted it, so a cancel from another worker can be forwarded to that
    /// ring.
    pub const needs_owner_routing = false;
    pub const needs_sidecar = false;

    pub fn route(self: *Driver) request.Route {
        return .{ .ctx = @ptrCast(self), .submit = forwardCancel };
    }

    pub fn submit(self: *Driver, req: *Request) void {
        if (req.op == .cancel) {
            self.submitCancel(req);
            return;
        }
        self.submitLocal(req);
    }

    /// A cancel for another worker's ring is queued there and wakes that
    /// worker. Only cancels are forwarded on io_uring.
    fn forwardCancel(ctx: ?*anyopaque, req: *Request) void {
        const owner: *Driver = @ptrCast(@alignCast(ctx.?));
        owner.submitForeignCancel(req);
    }

    fn submitForeignCancel(self: *Driver, req: *Request) void {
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
            self.submitCancel(req);
            maybe = next;
        }
        var maybe_sub = self.incoming_subs.swap(null, .acq_rel);
        while (maybe_sub) |sub| {
            const next = sub.incoming_next;
            sub.incoming_next = null;
            self.requestCancelLocal(sub);
            maybe_sub = next;
        }
        var maybe_accept = self.incoming_accepts.swap(null, .acq_rel);
        while (maybe_accept) |sub| {
            const next = sub.incoming_next;
            sub.incoming_next = null;
            self.requestCancelLocalAccept(sub);
            maybe_accept = next;
        }
        var maybe_send = self.incoming_sends.swap(null, .acq_rel);
        while (maybe_send) |node| {
            const next = node.next;
            self.submitSendCancel(node.cancel_token);
            std.heap.page_allocator.destroy(node);
            maybe_send = next;
        }
    }

    fn settle(self: *Driver) void {
        while (true) {
            self.drainIncoming();
            if (self.ready_head == null) {
                if (self.incoming.load(.acquire) == null and
                    self.incoming_subs.load(.acquire) == null and
                    self.incoming_accepts.load(.acquire) == null and
                    self.incoming_sends.load(.acquire) == null) break;
                continue;
            }
            self.dispatchReady();
        }
    }

    fn submitLocal(self: *Driver, req: *Request) void {
        self.inflight_count += 1;
        self.addPending(req);

        // We publish the accepting driver before the pending state, so a cancel
        // that sees pending can read a valid route and forward here.
        req.route = self.route();

        if (request.isCancelable(req.op)) {
            // This is the target side of the cancel handshake. We publish
            // pending and learn whether a cancel set the flag first. If so, we
            // complete as canceled without arming the SQE.
            if (req.publishPending()) {
                self.complete(req, .{ .err = error.Canceled });
                return;
            }
        } else {
            req.setState(.pending);
        }

        switch (req.op) {
            .net_open => |op| {
                if (sys.openSocket(op.domain, op.kind)) |fd| {
                    self.completeOk(req, @intCast(fd));
                } else |err| {
                    self.completeErr(req, err);
                }
            },
            .net_bind => |op| {
                const storage = requestStorage(req);
                const len = sys.fillSockaddr(op.address, &storage.sa);
                self.completeSyscall(req, linux.bind(op.fd, @ptrCast(&storage.sa), len), 0);
            },
            .net_listen => |op| {
                self.completeSyscall(req, linux.listen(op.fd, op.backlog), 0);
            },
            .net_accept => self.armAcceptSqe(req),
            .net_connect => |op| {
                const storage = requestStorage(req);
                const len = sys.fillSockaddr(op.address, &storage.sa);
                const sqe = self.getSqe();
                sqe.prep_connect(op.fd, @ptrCast(&storage.sa), len);
                sqe.user_data = @intFromPtr(req);
            },
            .net_recv => |op| {
                const sqe = self.getSqe();
                sqe.prep_recv(op.fd, op.buffer, 0);
                sqe.user_data = @intFromPtr(req);
            },
            .net_send => |op| {
                const sqe = self.getSqe();
                sqe.prep_send(op.fd, op.buffer, 0);
                sqe.user_data = @intFromPtr(req);
            },
            .net_close => |op| {
                const sqe = self.getSqe();
                sqe.prep_close(op.fd);
                sqe.user_data = @intFromPtr(req);
            },
            .cancel => unreachable,
            .file_open => |op| {
                const sqe = self.getSqe();
                sqe.prep_openat(linux.AT.FDCWD, op.path.ptr, @bitCast(op.flags), op.mode);
                sqe.user_data = @intFromPtr(req);
            },
            .file_read => |op| {
                const sqe = self.getSqe();
                sqe.prep_read(op.fd, op.buffer, op.offset);
                sqe.user_data = @intFromPtr(req);
            },
            .file_write => |op| {
                const sqe = self.getSqe();
                sqe.prep_write(op.fd, op.buffer, op.offset);
                sqe.user_data = @intFromPtr(req);
            },
            .file_close => |op| {
                const sqe = self.getSqe();
                sqe.prep_close(op.fd);
                sqe.user_data = @intFromPtr(req);
            },
            .timer => |op| {
                const storage: *Storage = @ptrCast(@alignCast(&req.storage));
                storage.ts = .{
                    .sec = @intCast(op.duration_ns / sys.ns_per_s),
                    .nsec = @intCast(op.duration_ns % sys.ns_per_s),
                };
                const sqe = self.getSqe();
                sqe.prep_timeout(&storage.ts, 1, 0);
                sqe.user_data = @intFromPtr(req);
            },
        }
    }

    pub fn wait(self: *Driver, timeout_ns: ?u64) u32 {
        self.dispatched = 0;
        self.settle();

        if (self.waker_needs_rearm) {
            self.armWaker() catch return 0;
        }

        const to_submit = self.ring.flush_sq();

        var ts: linux.kernel_timespec = undefined;
        var arg: sys.io_uring_getevents_arg = .{};
        const min_complete: u32 = 1;
        if (timeout_ns) |ns| {
            ts = .{
                .sec = @intCast(ns / sys.ns_per_s),
                .nsec = @intCast(ns % sys.ns_per_s),
            };
            arg.ts = @intFromPtr(&ts);
        }

        _ = sys.io_uring_enter2(
            self.ring.fd,
            to_submit,
            min_complete,
            linux.IORING_ENTER_GETEVENTS | linux.IORING_ENTER_EXT_ARG,
            &arg,
            @sizeOf(sys.io_uring_getevents_arg),
        ) catch |err| switch (err) {
            error.SignalInterrupt => {},
            error.WouldBlock => {},
            else => {
                std.log.err("io_uring wait failed: {}", .{err});
                return self.dispatched;
            },
        };

        self.reap();
        self.settle();
        return self.dispatched;
    }

    fn reap(self: *Driver) void {
        while (true) {
            const count = self.ring.copy_cqes(&self.cqe_buf, 0) catch return;
            if (count == 0) return;
            for (self.cqe_buf[0..count]) |cqe| self.handleCqe(cqe);
        }
    }

    fn handleCqe(self: *Driver, cqe: linux.io_uring_cqe) void {
        if (cqe.user_data == waker_ud) {
            sys.eventfdRead(self.waker_fd);
            if (cqe.flags & linux.IORING_CQE_F_MORE == 0) self.waker_needs_rearm = true;
            return;
        }
        if (cqe.user_data == cancel_tag) return; // internal cancel completion

        if ((cqe.user_data & send_tag) != 0) {
            const op: *SendOperation = @ptrFromInt(@as(usize, @intCast(cqe.user_data & ~send_tag)));
            self.handleSendCqe(op, cqe);
            return;
        }
        if ((cqe.user_data & recv_tag_mask) == recv_tag) {
            const sub: *RecvSubscription = @ptrFromInt(@as(usize, @intCast(cqe.user_data & ~recv_tag_mask)));
            self.handleRecvCqe(sub, cqe);
            return;
        }
        if ((cqe.user_data & recv_tag_mask) == accept_tag) {
            const sub: *AcceptSubscription = @ptrFromInt(@as(usize, @intCast(cqe.user_data & ~recv_tag_mask)));
            self.handleAcceptCqe(sub, cqe);
            return;
        }

        const req: *Request = @ptrFromInt(@as(usize, @intCast(cqe.user_data)));
        if (req.op == .net_accept and self.handleAcceptRequestCqe(req, cqe)) return;
        storeResult(req, cqe.res);
        self.complete(req, req.result);
    }

    fn armAcceptSqe(self: *Driver, req: *Request) void {
        const storage = requestStorage(req);
        storage.accept_polling = false;
        const op = req.op.net_accept;
        const sqe = self.getSqe();
        sqe.prep_accept(op.fd, null, null, @intCast(linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC));
        sqe.user_data = @intFromPtr(req);
    }

    fn armAcceptPoll(self: *Driver, req: *Request) void {
        const storage = requestStorage(req);
        storage.accept_polling = true;
        const op = req.op.net_accept;
        const sqe = self.getSqe();
        sqe.prep_poll_add(op.fd, linux.POLL.IN);
        sqe.user_data = @intFromPtr(req);
    }

    /// One-shot accept on older kernels can return `-EAGAIN` right away from a
    /// non-blocking listener instead of waiting. We wait for readiness with an
    /// internal poll and retry the accept while the request stays pending.
    /// Returns true when we consumed the CQE here.
    fn handleAcceptRequestCqe(self: *Driver, req: *Request, cqe: linux.io_uring_cqe) bool {
        const storage = requestStorage(req);
        if (storage.accept_polling) {
            storage.accept_polling = false;
            if (cqe.res < 0) {
                storeResult(req, cqe.res);
                self.complete(req, req.result);
                return true;
            }
            if (req.isCancelRequested()) {
                self.complete(req, .{ .err = error.Canceled });
                return true;
            }
            self.armAcceptSqe(req);
            return true;
        }
        if (errIs(cqe.res, .AGAIN)) {
            if (req.isCancelRequested()) {
                self.complete(req, .{ .err = error.Canceled });
                return true;
            }
            self.armAcceptPoll(req);
            return true;
        }
        if (cqe.res >= 0) {
            // The descriptor is already installed. We deliver it even if a
            // cancel raced the completion, since closing it here would hide the
            // handle and leak the connection.
            _ = req.takeCancel();
            storeResult(req, cqe.res);
            self.complete(req, req.result);
            return true;
        }
        return false;
    }

    fn armWaker(self: *Driver) !void {
        const sqe = self.getSqe();
        sqe.prep_poll_add(self.waker_fd, linux.POLL.IN);
        sqe.len = linux.IORING_POLL_ADD_MULTI;
        sqe.user_data = waker_ud;
        self.waker_needs_rearm = false;
    }

    /// Cancel every cancelable pending op during teardown. Ops such as opens
    /// and closes stay and finish on their own.
    pub fn cancelAll(self: *Driver) void {
        if (self.inflight_count == 0) return;
        var cursor = self.pending_head;
        while (cursor) |target| {
            const next = requestStorage(target).pending_next;
            if (request.isCancelable(target.op)) {
                const sqe = self.getSqe();
                sqe.prep_cancel(@intFromPtr(target), 0);
                sqe.user_data = cancel_tag;
            }
            cursor = next;
        }
        for (&self.groups) |*slot| {
            if (slot.*) |group| {
                var sub = group.subs;
                while (sub) |active| {
                    const next = active.next;
                    if (active.state == .armed) {
                        active.state = .canceling;
                        const sqe = self.getSqe();
                        sqe.prep_cancel(@intFromPtr(active) | recv_tag, 0);
                        sqe.user_data = cancel_tag;
                    }
                    sub = next;
                }
            }
        }
        var accept_sub = self.accepts;
        while (accept_sub) |active| {
            const next = active.next;
            if (active.state == .armed) {
                active.state = .canceling;
                const sqe = self.getSqe();
                sqe.prep_cancel(@intFromPtr(active) | accept_tag, 0);
                sqe.user_data = cancel_tag;
            }
            accept_sub = next;
        }
        var send_op = self.sends;
        while (send_op) |op| {
            const next = op.next;
            op.lock();
            if (op.state == .armed) {
                op.cancel_requested.store(true, .release);
                op.state = .canceling;
                self.submitSendCancel(op.cancel_token);
            }
            op.unlock();
            send_op = next;
        }
        _ = self.ring.submit() catch {};
    }

    /// Submit a cancel request from this driver. The target may be unsubmitted,
    /// pending on this ring, pending on another ring, or already done.
    ///
    /// The handshake with `submitLocal` uses one atomic word. The target
    /// publishes `.pending` with `publishPending`, which reports whether a
    /// cancel set the flag first. If it did, the target completes as canceled
    /// without arming. The cancel sets the flag with `requestCancelGetState`,
    /// which returns the state seen in the same exchange. If the target had not
    /// published yet, it sees the flag when it does. If it had published, we
    /// forward the cancel to the owner ring.
    ///
    /// Both exchanges touch the same word, so at least one sees the other. A
    /// cancel is never lost.
    fn submitCancel(self: *Driver, req: *Request) void {
        const target = req.op.cancel.target;
        if (!request.isCancelable(target.op)) {
            self.completeCancelNow(req);
            return;
        }

        switch (target.requestCancelGetState()) {
            .idle, .queued => {
                // The target sees the flag when it publishes pending and
                // completes itself as canceled.
                self.completeCancelNow(req);
            },
            .pending => self.forwardOrArmCancel(req, target),
            .done => self.completeCancelNow(req),
        }
    }

    fn forwardOrArmCancel(self: *Driver, req: *Request, target: *Request) void {
        const self_ctx: *anyopaque = @ptrCast(self);
        const ctx = target.route.ctx orelse {
            self.completeCancelNow(req);
            return;
        };
        if (ctx == self_ctx) {
            if (self.isPendingLocal(target)) {
                self.armCancelRequest(req, target);
            } else {
                self.completeCancelNow(req);
            }
            return;
        }
        const forward = target.route.submit orelse {
            self.completeCancelNow(req);
            return;
        };
        req.setState(.queued);
        forward(target.route.ctx, req);
    }

    fn armCancelRequest(self: *Driver, req: *Request, target: *Request) void {
        self.inflight_count += 1;
        self.addPending(req);
        req.route = self.route();
        req.setState(.pending);
        const sqe = self.getSqe();
        sqe.prep_cancel(@intFromPtr(target), 0);
        sqe.user_data = @intFromPtr(req);
    }

    /// Complete a cancel request without arming an SQE. The target already
    /// finished, or it was unsubmitted and flagged so it cancels itself.
    fn completeCancelNow(self: *Driver, req: *Request) void {
        req.result = .{ .ok = 0 };
        req.setState(.done);
        self.pushReady(req);
    }

    fn isPendingLocal(self: *Driver, target: *Request) bool {
        var cursor = self.pending_head;
        while (cursor) |req| {
            if (req == target) return true;
            cursor = requestStorage(req).pending_next;
        }
        return false;
    }

    /// Start a standing multishot recv on this worker's ring. The subscription
    /// uses the worker-local pbuf group for its tier. We create a group on
    /// demand and tear it down when its last subscription ends.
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
        if (@as(usize, sub.tier) >= self.groups.len or
            @as(usize, sub.tier) >= sub.pool.tierCount())
        {
            sub.unlock();
            return error.InvalidArgument;
        }
        const group = self.groups[sub.tier] orelse blk: {
            const created = self.createGroup(sub.pool, sub.tier) catch |err| {
                sub.unlock();
                return err;
            };
            self.groups[sub.tier] = created;
            break :blk created;
        };
        if (group.pool != sub.pool) {
            sub.unlock();
            return error.InvalidArgument;
        }

        self.offerAvailable(group, group.free_count);

        sub.owner = io;
        sub.group = @ptrCast(group);
        sub.next = group.subs;
        group.subs = sub;
        sub.state = .armed;
        sub.unlock();
        self.inflight_count += 1;
        _ = self.recv_active.fetchAdd(1, .acq_rel);

        const sqe = self.getSqe();
        sqe.prep_rw(.RECV, sub.fd, 0, 0, 0);
        sqe.flags = linux.IOSQE_BUFFER_SELECT;
        sqe.ioprio = linux.IORING_RECV_MULTISHOT;
        sqe.buf_index = group.group_id;
        sqe.user_data = @intFromPtr(sub) | recv_tag;
    }

    /// Request cancellation of a subscription. The terminal event comes from
    /// the request's own terminal CQE, not from the cancel SQE.
    pub fn cancelRecv(self: *Driver, io: request.IoContext, sub: *RecvSubscription) !void {
        _ = io;
        self.requestCancelLocal(sub);
    }

    pub fn postRecvCancel(self: *Driver, sub: *RecvSubscription) void {
        var head = self.incoming_subs.load(.acquire);
        while (true) {
            sub.incoming_next = head;
            head = self.incoming_subs.cmpxchgWeak(head, sub, .acq_rel, .acquire) orelse break;
        }
        self.wake();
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
        const sqe = self.getSqe();
        sqe.prep_cancel(@intFromPtr(sub) | recv_tag, 0);
        sqe.user_data = cancel_tag;
    }

    /// Cancel all armed receive subscriptions on this worker and mark them to
    /// re-arm on `target`. The pool calls this when retiring the worker.
    /// Subscriptions already canceling or migrating are left alone.
    pub fn migrateRecv(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        _ = io;
        var count: usize = 0;
        for (&self.groups) |*slot| {
            if (slot.*) |group| {
                var sub = group.subs;
                while (sub) |active| {
                    const next = active.next;
                    var started = false;
                    active.lock();
                    if (active.state == .armed and active.migrate_to == null) {
                        // A user cancel that arrived before migration set the
                        // flag. We keep it so the source terminal does not
                        // re-arm on the target.
                        active.migrate_to = target;
                        active.state = .canceling;
                        started = true;
                    }
                    active.unlock();
                    if (started) {
                        const sqe = self.getSqe();
                        sqe.prep_cancel(@intFromPtr(active) | recv_tag, 0);
                        sqe.user_data = cancel_tag;
                        count += 1;
                    }
                    sub = next;
                }
            }
        }
        if (count != 0) _ = self.ring.submit() catch {};
        return count;
    }

    pub fn recvSubscriptionCount(self: *const Driver) usize {
        return self.recv_active.load(.acquire);
    }

    /// Start a standing multishot accept on this worker's ring. Accepted
    /// connections are plain handles, and the listener fd stays the workload's.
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
        sub.next = self.accepts;
        self.accepts = sub;
        sub.state = .armed;
        sub.unlock();
        self.inflight_count += 1;
        _ = self.accept_active.fetchAdd(1, .acq_rel);

        const sqe = self.getSqe();
        sqe.prep_multishot_accept(sub.fd, null, null, @intCast(linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC));
        sqe.user_data = @intFromPtr(sub) | accept_tag;
    }

    /// Request cancellation of an accept subscription. The terminal event comes
    /// from the request's own terminal CQE, not from the cancel SQE.
    pub fn cancelAccept(self: *Driver, io: request.IoContext, sub: *AcceptSubscription) !void {
        _ = io;
        self.requestCancelLocalAccept(sub);
    }

    pub fn postAcceptCancel(self: *Driver, sub: *AcceptSubscription) void {
        var head = self.incoming_accepts.load(.acquire);
        while (true) {
            sub.incoming_next = head;
            head = self.incoming_accepts.cmpxchgWeak(head, sub, .acq_rel, .acquire) orelse break;
        }
        self.wake();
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
        const sqe = self.getSqe();
        sqe.prep_cancel(@intFromPtr(sub) | accept_tag, 0);
        sqe.user_data = cancel_tag;
    }

    /// Cancel all armed accept subscriptions on this worker and mark them to
    /// re-arm on `target`. The pool calls this when retiring the worker.
    /// Subscriptions already canceling or migrating are left alone.
    pub fn migrateAccept(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        _ = io;
        var count: usize = 0;
        var sub = self.accepts;
        while (sub) |active| {
            const next = active.next;
            var started = false;
            active.lock();
            if (active.state == .armed and active.migrate_to == null) {
                // We keep a user cancel that arrived before migration, so the
                // source terminal does not re-arm on the target.
                active.migrate_to = target;
                active.state = .canceling;
                started = true;
            }
            active.unlock();
            if (started) {
                const sqe = self.getSqe();
                sqe.prep_cancel(@intFromPtr(active) | accept_tag, 0);
                sqe.user_data = cancel_tag;
                count += 1;
            }
            sub = next;
        }
        if (count != 0) _ = self.ring.submit() catch {};
        return count;
    }

    pub fn acceptSubscriptionCount(self: *const Driver) usize {
        return self.accept_active.load(.acquire);
    }

    pub fn sendOperationCount(self: *const Driver) usize {
        return self.send_active.load(.acquire);
    }

    pub fn returnRecvSlab(self: *Driver, raw_pool: *anyopaque, tier: u8, slab_id: u32) void {
        const pool: *buffer_pool.Pool = @ptrCast(@alignCast(raw_pool));
        if (@as(usize, tier) < self.groups.len) {
            if (self.groups[tier]) |group| {
                if (group.pool == pool) {
                    self.offerReturned(group, slab_id);
                    return;
                }
            }
        }
        pool.giveOne(tier, slab_id);
    }

    fn createGroup(self: *Driver, pool: *buffer_pool.Pool, tier: u8) !*BufferGroup {
        const tier_info = pool.tier(tier);
        const entries = tier_info.group_entries;
        const count: usize = entries;

        const group = try std.heap.page_allocator.create(BufferGroup);
        errdefer std.heap.page_allocator.destroy(group);
        const slots = try std.heap.page_allocator.alloc(GroupSlot, count);
        errdefer std.heap.page_allocator.free(slots);
        const free_slots = try std.heap.page_allocator.alloc(u16, count);
        errdefer std.heap.page_allocator.free(free_slots);

        const br = linux.IoUring.setup_buf_ring(self.ring.fd, entries, @intCast(tier), .{ .inc = false }) catch |err| switch (err) {
            error.ArgumentsInvalid => return error.Unsupported,
            else => return err,
        };
        errdefer linux.IoUring.free_buf_ring(self.ring.fd, br, entries, @intCast(tier));

        for (0..count) |i| {
            slots[i] = .{};
            free_slots[i] = @intCast(count - 1 - i);
        }
        group.* = .{
            .pool = pool,
            .tier = tier,
            .group_id = @intCast(tier),
            .entries = entries,
            .br = br,
            .slots = slots,
            .free_slots = free_slots,
            .free_count = count,
        };
        self.offerAvailable(group, count);
        return group;
    }

    fn destroyGroup(self: *Driver, group: *BufferGroup) void {
        for (group.slots) |slot| {
            if (slot.offered) group.pool.giveOne(group.tier, slot.slab_id);
        }
        linux.IoUring.free_buf_ring(self.ring.fd, group.br, group.entries, group.group_id);
        std.heap.page_allocator.free(group.slots);
        std.heap.page_allocator.free(group.free_slots);
        std.heap.page_allocator.destroy(group);
    }

    fn offerAvailable(self: *Driver, group: *BufferGroup, max_offer: usize) void {
        _ = self;
        const limit = @min(@as(usize, group.entries), max_offer);
        var added: u16 = 0;
        while (@as(usize, added) < limit and group.free_count > 0) {
            var slab_id: u32 = undefined;
            if (!group.pool.tier(group.tier).takeOne(&slab_id)) break;
            const slot_index = group.free_slots[group.free_count - 1];
            group.free_count -= 1;
            group.slots[slot_index] = .{ .slab_id = slab_id, .offered = true };
            const slab = group.pool.slice(group.tier, slab_id);
            linux.IoUring.buf_ring_add(group.br, slab, slot_index, linux.IoUring.buf_ring_mask(group.entries), added);
            added += 1;
        }
        if (added != 0) linux.IoUring.buf_ring_advance(group.br, added);
    }

    fn offerReturned(self: *Driver, group: *BufferGroup, slab_id: u32) void {
        _ = self;
        if (group.free_count == 0) {
            group.pool.giveOne(group.tier, slab_id);
            return;
        }
        const slot_index = group.free_slots[group.free_count - 1];
        group.free_count -= 1;
        group.slots[slot_index] = .{ .slab_id = slab_id, .offered = true };
        const slab = group.pool.slice(group.tier, slab_id);
        linux.IoUring.buf_ring_add(group.br, slab, slot_index, linux.IoUring.buf_ring_mask(group.entries), 0);
        linux.IoUring.buf_ring_advance(group.br, 1);
    }

    fn takeRecvLease(self: *Driver, group: *BufferGroup, bid: u16, bytes: usize) ?recv_subscription.RecvLease {
        if (bid >= group.entries) return null;
        const slot = &group.slots[bid];
        if (!slot.offered) return null;
        const slab_id = slot.slab_id;
        slot.offered = false;
        group.free_slots[group.free_count] = bid;
        group.free_count += 1;
        self.offerAvailable(group, 1);
        const slab = group.pool.slice(group.tier, slab_id);
        const len = @min(bytes, slab.len);
        return .{
            .pool = group.pool,
            .tier = group.tier,
            .slab_id = slab_id,
            .data = slab[0..len],
        };
    }

    fn handleRecvCqe(self: *Driver, sub: *RecvSubscription, cqe: linux.io_uring_cqe) void {
        if (sub.state == .done) return;
        const group: *BufferGroup = @ptrCast(@alignCast(sub.group orelse return));

        if (cqe.flags & linux.IORING_CQE_F_BUFFER != 0 and cqe.res >= 0) {
            const bid: u16 = @intCast(cqe.flags >> linux.IORING_CQE_BUFFER_SHIFT);
            if (self.takeRecvLease(group, bid, @intCast(cqe.res))) |lease| {
                if (self.dispatch.recv) |func| func(self.dispatch.ctx, sub, .{ .data = lease });
            }
        }

        if (cqe.flags & linux.IORING_CQE_F_MORE == 0) {
            const terminal: recv_subscription.Terminal = if (cqe.res < 0)
                .{ .err = completionError(cqe.res) }
            else
                .{ .ok = @intCast(cqe.res) };
            self.finishRecv(sub, terminal);
        }
    }

    fn finishRecv(self: *Driver, sub: *RecvSubscription, terminal: recv_subscription.Terminal) void {
        const group: *BufferGroup = @ptrCast(@alignCast(sub.group orelse return));
        sub.lock();
        if (sub.state == .done) {
            sub.unlock();
            return;
        }
        sub.state = .done;
        var link = &group.subs;
        while (link.*) |current| {
            if (current == sub) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        sub.next = null;
        sub.group = null;
        sub.owner = null;
        sub.unlock();
        self.inflight_count -= 1;
        _ = self.recv_active.fetchSub(1, .acq_rel);

        if (group.subs == null) {
            self.groups[group.tier] = null;
            self.destroyGroup(group);
        }
        if (self.dispatch.recv) |func| func(self.dispatch.ctx, sub, .{ .terminal = terminal });
    }

    fn handleAcceptCqe(self: *Driver, sub: *AcceptSubscription, cqe: linux.io_uring_cqe) void {
        if (sub.state == .done) return;

        if (cqe.res >= 0) {
            // Multishot accept installs the new fd before posting the CQE. A
            // final success CQE without MORE still carries an accepted handle,
            // so we deliver it before the terminal event.
            const accepted: request.Handle = @intCast(cqe.res);
            if (self.dispatch.accept) |func| func(self.dispatch.ctx, sub, .{ .accepted = accepted });
            if (cqe.flags & linux.IORING_CQE_F_MORE == 0) {
                self.finishAccept(sub, .{ .ok = 0 });
            }
            return;
        }

        if (cqe.flags & linux.IORING_CQE_F_MORE == 0) {
            self.finishAccept(sub, .{ .err = completionError(cqe.res) });
        }
    }

    fn finishAccept(self: *Driver, sub: *AcceptSubscription, terminal: accept_subscription.Terminal) void {
        sub.lock();
        if (sub.state == .done) {
            sub.unlock();
            return;
        }
        sub.state = .done;
        var link = &self.accepts;
        while (link.*) |current| {
            if (current == sub) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        sub.next = null;
        sub.owner = null;
        sub.unlock();
        self.inflight_count -= 1;
        _ = self.accept_active.fetchSub(1, .acq_rel);
        if (self.dispatch.accept) |func| func(self.dispatch.ctx, sub, .{ .terminal = terminal });
    }

    /// Start a finite send. Uses a send bundle when the kernel supports it,
    /// otherwise one-shot sends. Batch events and one terminal event go through
    /// the worker's dispatch.
    pub fn startSend(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        if (self.dispatch.send == null) return error.Unsupported;
        if (cachedCapabilities().send_bundle) {
            return self.startSendBundle(io, op) catch |err| switch (err) {
                error.Unsupported => self.startSendFallback(io, op),
                else => err,
            };
        }
        return self.startSendFallback(io, op);
    }

    /// Start a finite send bundle whose buffers the workload owns. The group
    /// belongs to this operation alone and is unregistered when it ends.
    pub fn startSendBundle(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        if (self.dispatch.send == null) return error.Unsupported;
        op.lock();
        if (op.state != .idle) {
            op.unlock();
            return error.InvalidState;
        }
        if (op.cancel_requested.load(.acquire)) {
            op.state = .done;
            op.unlock();
            return error.Canceled;
        }
        op.unlock();
        if (op.leases.len > 1 << 15) return error.TooManyBuffers;
        const total_bytes = try validateSendLeases(op);

        const entries = pbufEntriesFor(op.leases.len);
        const group_id = try self.allocSendGroupId();
        const group = try std.heap.page_allocator.create(SendGroup);
        errdefer std.heap.page_allocator.destroy(group);
        const br = linux.IoUring.setup_buf_ring(self.ring.fd, entries, group_id, .{ .inc = false }) catch |err| switch (err) {
            error.ArgumentsInvalid => return error.Unsupported,
            else => return err,
        };
        errdefer linux.IoUring.free_buf_ring(self.ring.fd, br, entries, group_id);
        group.* = .{ .entries = entries, .group_id = group_id, .br = br };

        const mask = linux.IoUring.buf_ring_mask(entries);
        for (op.leases, 0..) |lease, i| {
            const data = lease.pool.slice(lease.tier, lease.slab_id)[0..lease.len];
            linux.IoUring.buf_ring_add(br, data, @intCast(i), mask, @intCast(i));
        }
        linux.IoUring.buf_ring_advance(br, @intCast(op.leases.len));

        op.lock();
        if (op.cancel_requested.load(.acquire)) {
            op.state = .done;
            op.unlock();
            return error.Canceled;
        }
        op.group = @ptrCast(group);
        op.group_id = group_id;
        op.group_entries = entries;
        op.owner = io;
        op.cancel_token = @intFromPtr(op) | send_tag;
        op.bytes_sent = 0;
        op.total_bytes = total_bytes;
        op.next = self.sends;
        self.sends = op;
        op.state = .armed;
        op.unlock();
        self.inflight_count += 1;
        _ = self.send_active.fetchAdd(1, .acq_rel);

        const sqe = self.getSqe();
        sqe.prep_rw(.SEND, op.fd, 0, 0, 0);
        sqe.flags = linux.IOSQE_BUFFER_SELECT;
        sqe.ioprio = linux.IORING_RECVSEND_BUNDLE;
        sqe.buf_index = group_id;
        sqe.user_data = @intFromPtr(op) | send_tag;
    }

    /// Start the one-shot fallback for kernels without send bundles. Leases go
    /// out in order, one chunk at a time. A completed lease produces one batch
    /// event, and the terminal event reports any partial tail.
    pub fn startSendFallback(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        if (self.dispatch.send == null) return error.Unsupported;
        op.lock();
        if (op.state != .idle) {
            op.unlock();
            return error.InvalidState;
        }
        if (op.cancel_requested.load(.acquire)) {
            op.state = .done;
            op.unlock();
            return error.Canceled;
        }
        op.unlock();
        const total_bytes = try validateSendLeases(op);

        op.lock();
        if (op.cancel_requested.load(.acquire)) {
            op.state = .done;
            op.unlock();
            return error.Canceled;
        }
        op.owner = io;
        op.cancel_token = @intFromPtr(&op.fallback.req);
        op.bytes_sent = 0;
        op.total_bytes = total_bytes;
        op.fallback.index = 0;
        op.fallback.offset = 0;
        op.next = self.sends;
        self.sends = op;
        op.state = .armed;
        op.unlock();
        _ = self.send_active.fetchAdd(1, .acq_rel);
        self.submitFallbackSend(op, io);
    }

    /// Cancel a send on its owner ring. The terminal event comes from the
    /// operation's own CQE, not from this cancel SQE.
    pub fn cancelSend(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        _ = io;
        self.submitSendCancel(op.cancel_token);
    }

    /// Queue a cancel token for this worker and wake it. Safe from any thread.
    /// We never dereference the target memory, here or on the owner.
    pub fn postSendCancel(self: *Driver, cancel_token: u64) !void {
        const node = try std.heap.page_allocator.create(SendCancel);
        node.* = .{ .cancel_token = cancel_token };
        var head = self.incoming_sends.load(.acquire);
        while (true) {
            node.next = head;
            head = self.incoming_sends.cmpxchgWeak(head, node, .acq_rel, .acquire) orelse break;
        }
        self.wake();
    }

    fn submitSendCancel(self: *Driver, cancel_token: u64) void {
        const sqe = self.getSqe();
        sqe.prep_cancel(cancel_token, 0);
        sqe.user_data = cancel_tag;
    }

    fn submitFallbackSend(self: *Driver, op: *SendOperation, io: request.IoContext) void {
        _ = self;
        const index = op.fallback.index;
        const offset = op.fallback.offset;
        std.debug.assert(index < op.leases.len);
        const lease = op.leases[index];
        op.fallback.req = .{
            .op = .{ .net_send = .{ .fd = op.fd, .buffer = lease.data()[offset..] } },
            .continuation = request.initContinuation(op, fallbackSendContinuation),
        };
        io.submit(&op.fallback.req);
    }

    fn allocSendGroupId(self: *Driver) !u16 {
        var candidate: u16 = if (self.next_send_group < 256) 256 else self.next_send_group;
        var tries: usize = 0;
        while (tries < 65536 - 256) : (tries += 1) {
            var in_use = false;
            var current = self.sends;
            while (current) |op| {
                if (op.state != .done and op.group_id == candidate) {
                    in_use = true;
                    break;
                }
                current = op.next;
            }
            if (!in_use) {
                self.next_send_group = if (candidate == std.math.maxInt(u16)) 256 else candidate + 1;
                return candidate;
            }
            candidate = if (candidate == std.math.maxInt(u16)) 256 else candidate + 1;
        }
        return error.OutOfGroupIds;
    }

    fn handleSendCqe(self: *Driver, op: *SendOperation, cqe: linux.io_uring_cqe) void {
        op.lock();
        const state = op.state;
        op.unlock();
        if (state == .done) return;

        if (cqe.flags & linux.IORING_CQE_F_BUFFER != 0 and cqe.res >= 0) {
            const bid: u16 = @intCast(cqe.flags >> linux.IORING_CQE_BUFFER_SHIFT);
            const bytes: usize = @intCast(cqe.res);
            const start: usize = bid;
            const span = mapSendBytes(op.leases, start, bytes);
            op.bytes_sent += bytes;
            if (self.dispatch.send) |func| {
                func(self.dispatch.ctx, op, .{
                    .batch = .{
                        .first = start,
                        .count = span.count,
                        .bytes = bytes,
                        .partial_bytes = span.partial_bytes,
                    },
                });
            }
        } else if (cqe.res >= 0) {
            op.bytes_sent += @intCast(cqe.res);
        }

        if (cqe.flags & linux.IORING_CQE_F_MORE == 0) {
            const prefix = mapSendBytes(op.leases, 0, op.bytes_sent);
            var err: ?anyerror = if (cqe.res < 0) completionError(cqe.res) else null;
            // The kernel reports partial progress as a positive final CQE even
            // when cancellation or a socket error ended the request. We keep
            // that progress, but a requested cancel still surfaces as Canceled.
            if (err == null and op.cancel_requested.load(.acquire) and op.bytes_sent < op.total_bytes) {
                err = error.Canceled;
            }
            const terminal: send.Terminal = .{
                .bytes = op.bytes_sent,
                .consumed = prefix.count,
                .partial_bytes = prefix.partial_bytes,
                .err = err,
            };
            self.finishSend(op, terminal, true);
        }
    }

    fn finishSend(self: *Driver, op: *SendOperation, terminal: send.Terminal, counted_inflight: bool) void {
        op.lock();
        if (op.state == .done) {
            op.unlock();
            return;
        }
        op.state = .done;
        var link = &self.sends;
        while (link.*) |current| {
            if (current == op) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        op.next = null;
        const group_raw = op.group;
        op.group = null;
        op.owner = null;
        op.cancel_token = 0;
        op.unlock();
        if (group_raw) |raw| {
            const group: *SendGroup = @ptrCast(@alignCast(raw));
            linux.IoUring.free_buf_ring(self.ring.fd, group.br, group.entries, group.group_id);
            std.heap.page_allocator.destroy(group);
        }
        if (counted_inflight) self.inflight_count -= 1;
        _ = self.send_active.fetchSub(1, .acq_rel);
        if (self.dispatch.send) |func| func(self.dispatch.ctx, op, .{ .terminal = terminal });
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

    fn completeSyscall(self: *Driver, req: *Request, rc: usize, ok_value: usize) void {
        switch (linux.errno(rc)) {
            .SUCCESS => self.completeOk(req, ok_value),
            else => |err| self.completeErr(req, sys.mapErr(err)),
        }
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

    fn getSqe(self: *Driver) *linux.io_uring_sqe {
        while (true) {
            return self.ring.get_sqe() catch {
                _ = self.ring.submit() catch @panic("io_uring submit failed");
                continue;
            };
        }
    }
};

const SendSpan = struct {
    count: usize,
    partial_bytes: usize,
};

/// Map a reported byte count starting at `start` onto the lease list. `count`
/// is how many leases were fully covered. `partial_bytes` is the prefix of
/// `leases[start + count]` covered when the span ends inside a lease.
fn mapSendBytes(leases: []const send.OutBuffer, start: usize, bytes: usize) SendSpan {
    if (start >= leases.len) return .{ .count = 0, .partial_bytes = 0 };
    var remaining = bytes;
    var index = start;
    var count: usize = 0;
    while (index < leases.len) : (index += 1) {
        const len: usize = leases[index].len;
        if (remaining < len) return .{ .count = count, .partial_bytes = remaining };
        remaining -= len;
        count += 1;
    }
    return .{ .count = count, .partial_bytes = 0 };
}

fn validateSendLeases(op: *const SendOperation) !usize {
    if (op.leases.len == 0) return error.InvalidArgument;
    var total: usize = 0;
    for (op.leases) |lease| {
        if (lease.pool != op.pool) return error.InvalidArgument;
        if (@as(usize, lease.tier) >= op.pool.tierCount()) return error.InvalidArgument;
        const slab = lease.pool.slice(lease.tier, lease.slab_id);
        if (lease.len == 0 or lease.len > slab.len) return error.InvalidArgument;
        total += lease.len;
    }
    return total;
}

/// Continue the one-shot fallback. Send the rest of the current lease or move
/// to the next one. Each completed lease produces one batch event. Stops with
/// Canceled if a cancel was requested before the list finished.
fn fallbackSendContinuation(ctx: *anyopaque, req: *Request, io: request.IoContext) void {
    const op: *SendOperation = @ptrCast(@alignCast(ctx));
    const self: *Driver = @ptrCast(@alignCast(io.driver.?));
    const index = op.fallback.index;
    const current_len: usize = op.leases[index].len;
    const offset = op.fallback.offset;

    if (req.errorOrNull()) |err| {
        const terminal: send.Terminal = .{
            .bytes = op.bytes_sent,
            .consumed = index,
            .partial_bytes = offset,
            .err = err,
        };
        self.finishSend(op, terminal, false);
        return;
    }

    const sent: usize = req.bytes() orelse 0;
    if (sent == 0 and offset < current_len) {
        const terminal: send.Terminal = .{
            .bytes = op.bytes_sent,
            .consumed = index,
            .partial_bytes = offset,
            .err = error.Unexpected,
        };
        self.finishSend(op, terminal, false);
        return;
    }

    op.bytes_sent += sent;
    var next_offset = offset + sent;
    if (next_offset > current_len) next_offset = current_len;
    op.fallback.offset = next_offset;

    if (op.fallback.offset == current_len) {
        op.fallback.index += 1;
        op.fallback.offset = 0;
        if (self.dispatch.send) |func| {
            func(self.dispatch.ctx, op, .{
                .batch = .{ .first = index, .count = 1, .bytes = current_len },
            });
        }
    }

    if (op.fallback.index >= op.leases.len) {
        const terminal: send.Terminal = .{
            .bytes = op.bytes_sent,
            .consumed = op.leases.len,
            .err = null,
        };
        self.finishSend(op, terminal, false);
        return;
    }

    if (op.cancel_requested.load(.acquire)) {
        const terminal: send.Terminal = .{
            .bytes = op.bytes_sent,
            .consumed = op.fallback.index,
            .partial_bytes = op.fallback.offset,
            .err = error.Canceled,
        };
        self.finishSend(op, terminal, false);
        return;
    }

    self.submitFallbackSend(op, io);
}

fn storeResult(req: *Request, res: i32) void {
    if (res >= 0) {
        req.result = .{ .ok = @intCast(res) };
        return;
    }

    if (req.op == .timer and res == timeout_result) {
        req.result = .{ .ok = 0 };
        return;
    }

    if (req.op == .cancel and errIs(res, .NOENT)) {
        // The target already finished, so there is nothing left to cancel.
        req.result = .{ .ok = 0 };
        return;
    }

    req.result = .{ .err = mapError(res) };
}

fn errIs(res: i32, comptime err: linux.E) bool {
    return res == -@as(i32, @intCast(@backingInt(err)));
}

fn pbufEntriesFor(count: usize) u16 {
    var entries: usize = 1;
    while (entries < count) entries <<= 1;
    return @intCast(entries);
}

fn completionError(res: i32) anyerror {
    if (errIs(res, .CANCELED)) return error.Canceled;
    if (errIs(res, .NOBUFS)) return error.NoBuffers;
    return mapError(res);
}

fn mapError(res: i32) anyerror {
    if (errIs(res, .CANCELED)) return error.Canceled;
    if (errIs(res, .CONNRESET) or errIs(res, .CONNABORTED)) return error.ConnectionResetByPeer;
    if (errIs(res, .CONNREFUSED)) return error.ConnectionRefused;
    if (errIs(res, .NOTCONN)) return error.SocketNotConnected;
    if (errIs(res, .PIPE)) return error.BrokenPipe;
    if (errIs(res, .AGAIN)) return error.WouldBlock;
    if (errIs(res, .TIMEDOUT)) return error.Timeout;
    if (errIs(res, .INTR)) return error.Interrupted;
    if (errIs(res, .ADDRINUSE)) return error.AddressInUse;
    if (errIs(res, .ADDRNOTAVAIL)) return error.AddressNotAvailable;
    if (errIs(res, .NETUNREACH)) return error.NetworkUnreachable;
    if (errIs(res, .NAMETOOLONG)) return error.NameTooLong;
    if (errIs(res, .NOENT)) return error.FileNotFound;
    if (errIs(res, .EXIST)) return error.PathAlreadyExists;
    if (errIs(res, .ACCES) or errIs(res, .PERM)) return error.AccessDenied;
    if (errIs(res, .NOMEM) or errIs(res, .NOBUFS)) return error.SystemResources;
    if (errIs(res, .MFILE) or errIs(res, .NFILE)) return error.ProcessFdQuotaExceeded;
    if (errIs(res, .BADF)) return error.InvalidArgument;
    return error.Unexpected;
}
