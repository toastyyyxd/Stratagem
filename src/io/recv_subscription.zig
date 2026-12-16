//! Receive subscriptions. A workload gets data leases and exactly one terminal
//! event, then releases each lease back to the buffer pool.

const std = @import("std");
const request = @import("request.zig");
const buffer_pool = @import("buffer_pool.zig");

const Handle = request.Handle;
const IoContext = request.IoContext;

pub const RecvLease = struct {
    pool: *buffer_pool.Pool,
    tier: u8,
    slab_id: u32,
    /// Bytes the kernel filled. The lease still owns the rest of the slab
    /// until we release it.
    data: []u8,

    pub fn release(self: RecvLease, io: IoContext) void {
        if (io.return_recv_fn) |func| {
            func(io.driver, @ptrCast(self.pool), self.tier, self.slab_id);
        } else {
            self.pool.giveOne(self.tier, self.slab_id);
        }
    }

    pub fn releaseToPool(self: RecvLease) void {
        self.pool.giveOne(self.tier, self.slab_id);
    }
};

pub const Terminal = union(enum) {
    /// The subscription ended cleanly. EOF reports 0, and a final data CQE
    /// without `MORE` reports its byte count.
    ok: usize,
    err: anyerror,
};

pub const RecvEvent = union(enum) {
    data: RecvLease,
    terminal: Terminal,
};

pub const Callback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, sub: *RecvSubscription, event: RecvEvent, io: IoContext) void,
};

pub const State = enum(u8) { idle, armed, canceling, done };

pub const RecvSubscription = struct {
    fd: Handle,
    tier: u8,
    pool: *buffer_pool.Pool,
    callback: Callback,
    state: State = .idle,
    /// The context that started the subscription and still owns it. This is
    /// the top-level driver context, not a backend-internal one.
    owner: ?IoContext = null,
    /// Set while the subscription drains on a retiring worker. The target
    /// re-arms it with this context.
    migrate_to: ?IoContext = null,
    /// Set if the workload cancels during a migration drain. The drain then
    /// ends the subscription instead of re-arming on the target.
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Guards ownership handoff against a cancel that reads the owner.
    handshake: std.atomic.Value(bool) = .init(false),
    /// Backend-private links. `next` is the owner group's active list, and
    /// `incoming_next` is the owner driver's cross-worker cancel inbox.
    next: ?*RecvSubscription = null,
    incoming_next: ?*RecvSubscription = null,
    group: ?*anyopaque = null,
    /// Backend-private deferred terminal. Readiness backends detach the
    /// subscription when it ends, then deliver its terminal on the next drain
    /// of the owner's event queue.
    event_next: ?*RecvSubscription = null,
    pending_terminal: ?Terminal = null,

    pub fn init(
        fd: Handle,
        tier: u8,
        pool: *buffer_pool.Pool,
        ctx: anytype,
        comptime on_event: fn (*anyopaque, *RecvSubscription, RecvEvent, IoContext) void,
    ) RecvSubscription {
        return .{
            .fd = fd,
            .tier = tier,
            .pool = pool,
            .callback = .{
                .ctx = @ptrCast(@alignCast(ctx)),
                .func = on_event,
            },
        };
    }

    pub fn deliver(self: *RecvSubscription, event: RecvEvent, io: IoContext) void {
        self.callback.func(self.callback.ctx, self, event, io);
    }

    pub fn lock(self: *RecvSubscription) void {
        while (self.handshake.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *RecvSubscription) void {
        self.handshake.store(false, .release);
    }
};
