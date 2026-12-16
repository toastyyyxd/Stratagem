//! Standing accept subscriptions. A workload owns the listener, gets each
//! accepted connection as a plain handle, and gets one terminal event when the
//! subscription ends. Accepted handles are non-blocking and close-on-exec.
//!
//! Migrating between workers follows the same protocol as `RecvSubscription`.

const std = @import("std");
const request = @import("request.zig");

const Handle = request.Handle;
const IoContext = request.IoContext;

pub const Terminal = union(enum) {
    /// The subscription ended cleanly. Multishot accept reports 0 here. If the
    /// final completion carried a handle, we deliver it as `.accepted` first.
    ok: usize,
    err: anyerror,
};

pub const AcceptEvent = union(enum) {
    /// A new connection. The workload owns the handle and has to close it.
    accepted: Handle,
    terminal: Terminal,
};

pub const Callback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, sub: *AcceptSubscription, event: AcceptEvent, io: IoContext) void,
};

pub const State = enum(u8) { idle, armed, canceling, done };

pub const AcceptSubscription = struct {
    fd: Handle,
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
    /// Backend-private links. `next` is the owner driver's active list, and
    /// `incoming_next` is the owner driver's cross-worker cancel inbox.
    next: ?*AcceptSubscription = null,
    incoming_next: ?*AcceptSubscription = null,
    /// Backend-private deferred terminal. Readiness backends detach the
    /// subscription when it ends, then deliver its terminal on the next drain
    /// of the owner's event queue.
    event_next: ?*AcceptSubscription = null,
    pending_terminal: ?Terminal = null,

    pub fn init(
        fd: Handle,
        ctx: anytype,
        comptime on_event: fn (*anyopaque, *AcceptSubscription, AcceptEvent, IoContext) void,
    ) AcceptSubscription {
        return .{
            .fd = fd,
            .callback = .{
                .ctx = @ptrCast(@alignCast(ctx)),
                .func = on_event,
            },
        };
    }

    pub fn deliver(self: *AcceptSubscription, event: AcceptEvent, io: IoContext) void {
        self.callback.func(self.callback.ctx, self, event, io);
    }

    pub fn lock(self: *AcceptSubscription) void {
        while (self.handshake.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *AcceptSubscription) void {
        self.handshake.store(false, .release);
    }
};
