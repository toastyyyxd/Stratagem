//! Picks and exposes the io backend. A root module can declare
//! `pub const io_backend` to force one, which is how the smoke checks test a
//! backend directly. Linux defaults to a runtime wrapper that probes io_uring
//! once and falls back to epoll for the whole process.

const builtin = @import("builtin");
const root = @import("root");
const io_options = @import("io_options");
const capabilities_mod = @import("capabilities.zig");
const request = @import("request.zig");
const recv_subscription = @import("recv_subscription.zig");
const accept_subscription = @import("accept_subscription.zig");
const send = @import("send.zig");

pub const BackendKind = enum { uring, epoll, kqueue, iocp };
pub const Capabilities = capabilities_mod.Capabilities;

const linux_auto = builtin.os.tag == .linux and
    !builtin.abi.isAndroid() and
    !@hasDecl(root, "io_backend") and
    !io_options.force_epoll;

pub const backend_kind: BackendKind = if (@hasDecl(root, "io_backend"))
    root.io_backend
else if (io_options.force_epoll)
    .epoll
else
    defaultKind();

fn defaultKind() BackendKind {
    return switch (builtin.os.tag) {
        .linux => if (builtin.abi.isAndroid()) .epoll else .uring,
        .freebsd, .macos, .ios, .tvos, .watchos, .netbsd, .openbsd, .dragonfly => .kqueue,
        .windows => .iocp,
        else => @compileError("io: no backend for this target yet"),
    };
}

pub const Driver = if (linux_auto)
    @import("backends/linux.zig").Driver
else switch (backend_kind) {
    .uring => @import("backends/uring.zig").Driver,
    .epoll => @import("backends/epoll.zig").Driver,
    .kqueue => @import("backends/kqueue.zig").Driver,
    .iocp => @import("backends/iocp.zig").Driver,
};

/// True when the selected backend binds handles to a worker and routes ops to
/// that owner. On Linux the backend is chosen at runtime, so the first call
/// probes and selects it.
pub fn needsOwnerRouting() bool {
    if (linux_auto) return Driver.needsOwnerRouting();
    return Driver.needs_owner_routing;
}

/// True when the selected backend needs the blocking file sidecar. On Linux
/// this probes io_uring on first use, so create the sidecar and start workers
/// only after this call.
pub fn needsSidecar() bool {
    if (linux_auto) return Driver.needsSidecar();
    return Driver.needs_sidecar;
}

pub fn backendName() []const u8 {
    if (linux_auto) return Driver.backendName();
    return @tagName(backend_kind);
}

pub fn capabilities() Capabilities {
    if (linux_auto) return Driver.capabilities();
    switch (backend_kind) {
        .uring => return @import("backends/uring.zig").cachedCapabilities(),
        .epoll => return @import("backends/epoll.zig").Driver.capabilities(),
        .kqueue => return @import("backends/kqueue.zig").Driver.capabilities(),
        .iocp => return @import("backends/iocp.zig").Driver.capabilities(),
    }
}

/// Build the ring context for the executing worker. `worker` is an optional
/// pool/controller token carried through for sleep and migration negotiation.
/// `worker_id` is diagnostic and ordering identity.
pub fn context(driver: *Driver, worker: ?*anyopaque, worker_id: u16) request.IoContext {
    return .{
        .driver = @ptrCast(driver),
        .submit_fn = submitViaContext,
        .return_recv_fn = returnRecvViaContext,
        .cancel_recv_fn = postRecvCancelViaContext,
        .cancel_accept_fn = postAcceptCancelViaContext,
        .cancel_send_fn = postSendCancelViaContext,
        .worker = worker,
        .worker_id = worker_id,
    };
}

/// Recover the driver from an explicit context. The context must belong to the
/// caller's own worker.
pub fn driverFromContext(io: request.IoContext) *Driver {
    return @ptrCast(@alignCast(io.driver.?));
}

fn submitViaContext(raw: ?*anyopaque, req: *request.Request) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    self.submit(req);
}

fn returnRecvViaContext(raw: ?*anyopaque, pool: *anyopaque, tier: u8, slab_id: u32) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    self.returnRecvSlab(pool, tier, slab_id);
}

fn postRecvCancelViaContext(raw: ?*anyopaque, sub: *anyopaque) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    const typed: *recv_subscription.RecvSubscription = @ptrCast(@alignCast(sub));
    self.postRecvCancel(typed);
}

fn postAcceptCancelViaContext(raw: ?*anyopaque, sub: *anyopaque) void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    const typed: *accept_subscription.AcceptSubscription = @ptrCast(@alignCast(sub));
    self.postAcceptCancel(typed);
}

fn postSendCancelViaContext(raw: ?*anyopaque, cancel_token: u64) anyerror!void {
    const self: *Driver = @ptrCast(@alignCast(raw.?));
    return self.postSendCancel(cancel_token);
}

pub fn startRecv(io: request.IoContext, sub: *recv_subscription.RecvSubscription) !void {
    return Driver.startRecv(driverFromContext(io), io, sub);
}

/// Request cancellation of a receive subscription. A cancel from another
/// worker forwards to the current owner. The terminal event carries
/// `error.Canceled` or the natural result.
pub fn cancelRecv(io: request.IoContext, sub: *recv_subscription.RecvSubscription) !void {
    sub.lock();
    const state = sub.state;
    const owner = sub.owner;
    const migrating = sub.migrate_to != null;
    if (state == .done and !migrating) {
        sub.unlock();
        return;
    }
    // We set the flag before checking the owner. The target arm command and
    // the source completion both observe it, which closes the gap between a
    // source terminal and the target arming.
    sub.cancel_requested.store(true, .release);
    sub.unlock();

    // A migration drain is already canceling the source, so we leave the flag
    // for the source terminal handler or the target arm to observe.
    if (migrating) return;
    // Another request already started cancellation on the owner. The terminal
    // event is on its way, so we do not queue a duplicate owner inbox entry.
    if (state == .canceling) return;

    if (owner) |own| {
        if (own.driver != io.driver) {
            if (own.cancel_recv_fn) |func| {
                func(own.driver, @ptrCast(sub));
                return;
            }
            return error.WrongWorker;
        }
    } else {
        // Not owned yet. The start or target arm will see the flag.
        return;
    }
    return Driver.cancelRecv(driverFromContext(io), io, sub);
}

/// Start a standing accept subscription on the caller's ring. The caller keeps
/// the listener fd open, and accepted handles arrive through the worker's
/// dispatch.
pub fn startAccept(io: request.IoContext, sub: *accept_subscription.AcceptSubscription) !void {
    return Driver.startAccept(driverFromContext(io), io, sub);
}

/// Request cancellation of an accept subscription. A cancel from another
/// worker forwards to the current owner. The terminal event carries
/// `error.Canceled` or the natural result.
pub fn cancelAccept(io: request.IoContext, sub: *accept_subscription.AcceptSubscription) !void {
    sub.lock();
    const state = sub.state;
    const owner = sub.owner;
    const migrating = sub.migrate_to != null;
    if (state == .done and !migrating) {
        sub.unlock();
        return;
    }
    // We set the flag before checking the owner. The target arm command and
    // the source completion both observe it, which closes the gap between a
    // source terminal and the target arming.
    sub.cancel_requested.store(true, .release);
    sub.unlock();

    // A migration drain is already canceling the source, so we leave the flag
    // for the source terminal handler or the target arm to observe.
    if (migrating) return;
    // Another request already started cancellation on the owner. The terminal
    // event is on its way, so we do not queue a duplicate owner inbox entry.
    if (state == .canceling) return;

    if (owner) |own| {
        if (own.driver != io.driver) {
            if (own.cancel_accept_fn) |func| {
                func(own.driver, @ptrCast(sub));
                return;
            }
            return error.WrongWorker;
        }
    } else {
        // Not owned yet. The start or target arm will see the flag.
        return;
    }
    return Driver.cancelAccept(driverFromContext(io), io, sub);
}

/// Start a finite send on the caller's ring. io_uring uses send bundles when
/// the kernel supports them, otherwise its one-shot fallback. epoll, kqueue,
/// and IOCP use the shared one-shot fallback. Batch events and one terminal
/// event arrive through the worker's dispatch. On IOCP the caller must be the
/// handle's current owner. A stale worker gets `error.WrongWorker`, so the
/// fallback host stays with the worker that receives the completions.
pub fn startSend(io: request.IoContext, op: *send.SendOperation) !void {
    return Driver.startSend(driverFromContext(io), io, op);
}

/// Force the one-shot fallback even when the backend supports send bundles.
/// Checks use this to exercise the pre-6.10 io_uring path. IOCP still requires
/// the current owner, like `startSend`.
pub fn startSendFallback(io: request.IoContext, op: *send.SendOperation) !void {
    return Driver.startSendFallback(driverFromContext(io), io, op);
}

/// Request cancellation of a send. A cancel from another worker forwards the
/// operation's kernel token to its owner. The terminal event carries
/// `error.Canceled` if execution stops before all offered bytes go out.
pub fn cancelSend(io: request.IoContext, op: *send.SendOperation) !void {
    op.lock();
    switch (op.state) {
        .idle => {
            // The start path observes this flag and fails with Canceled.
            op.cancel_requested.store(true, .release);
            op.unlock();
            return;
        },
        .done, .canceling => {
            op.unlock();
            return;
        },
        .armed => {
            const owner = op.owner orelse {
                op.unlock();
                return error.InvalidState;
            };
            op.cancel_requested.store(true, .release);
            op.state = .canceling;
            const cancel_token = op.cancel_token;
            op.unlock();
            if (owner.driver != io.driver) {
                try owner.postSendCancel(cancel_token);
                return;
            }
            return Driver.cancelSend(driverFromContext(io), io, op);
        },
    }
}

/// Drain all armed receive subscriptions on the caller's ring and re-arm them
/// on `target`. Returns how many started draining. IOCP reassociates each idle
/// handle with the target's completion port when it arms there. A handle with
/// other outstanding work stays on the source for a later retry.
pub fn migrateRecv(io: request.IoContext, target: request.IoContext) !usize {
    return Driver.migrateRecv(driverFromContext(io), io, target);
}

/// Drain all armed accept subscriptions on the caller's ring and re-arm them
/// on `target`. Returns how many started draining. IOCP applies the same
/// idle-handle reassociation and busy-handle deferral.
pub fn migrateAccept(io: request.IoContext, target: request.IoContext) !usize {
    return Driver.migrateAccept(driverFromContext(io), io, target);
}
