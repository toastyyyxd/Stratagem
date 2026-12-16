//! One-shot io requests. A job embeds a `Request`, fills in an op and a
//! continuation, and submits it. The owning worker writes the result and calls
//! the continuation.

const std = @import("std");
const builtin = @import("builtin");

pub const Handle = switch (builtin.os.tag) {
    .windows => std.os.windows.HANDLE,
    else => i32,
};

/// The executing worker's ring identity. Callers pass this explicitly to forms
/// that need their ring, because we do not read a TLS slot.
///
/// `driver` is type-erased so this type does not import backends. `io/driver.zig`
/// installs the `submit_fn` trampoline. Calling `submit` is only valid on the
/// worker that owns the ring.
pub const IoContext = struct {
    driver: ?*anyopaque = null,
    submit_fn: ?*const fn (driver: ?*anyopaque, req: *Request) void = null,
    /// The pool is type-erased so this type stays independent of the buffer modules.
    return_recv_fn: ?*const fn (driver: ?*anyopaque, pool: *anyopaque, tier: u8, slab_id: u32) void = null,
    /// Forward a receive cancel to the worker that owns the subscription. The
    /// caller sets `cancel_requested` first. Safe from any thread.
    cancel_recv_fn: ?*const fn (driver: ?*anyopaque, sub: *anyopaque) void = null,
    /// Forward an accept cancel to the worker that owns the subscription. The
    /// caller sets `cancel_requested` first. Safe from any thread.
    cancel_accept_fn: ?*const fn (driver: ?*anyopaque, sub: *anyopaque) void = null,
    /// Ask this worker to cancel a send it owns, using the backend's cancel
    /// token. Safe from any thread. The driver queues the cancel and wakes its
    /// worker.
    cancel_send_fn: ?*const fn (driver: ?*anyopaque, cancel_token: u64) anyerror!void = null,
    /// Pool/controller token for the executing worker, if any.
    worker: ?*anyopaque = null,
    worker_id: u16 = 0,

    pub inline fn submit(self: IoContext, req: *Request) void {
        if (self.submit_fn) |func| func(self.driver, req);
    }

    pub inline fn returnRecvSlab(self: IoContext, pool: *anyopaque, tier: u8, slab_id: u32) void {
        if (self.return_recv_fn) |func| func(self.driver, pool, tier, slab_id);
    }

    pub inline fn postSendCancel(self: IoContext, cancel_token: u64) !void {
        if (self.cancel_send_fn) |func| return func(self.driver, cancel_token);
        return error.WrongWorker;
    }
};

/// Called on the worker that owns the backend, while it waits. The continuation
/// gets the executing worker's context, so follow-up io runs on the worker that
/// actually runs it, even after a handoff.
pub const Continuation = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, req: *Request, io: IoContext) void,

    pub fn call(self: Continuation, req: *Request, io: IoContext) void {
        self.func(self.ctx, req, io);
    }
};

/// Type-erases the request context. `func` gets the raw ctx and casts it back.
/// It must not suspend, wait, or free the request.
pub inline fn initContinuation(ctx: anytype, comptime func: fn (*anyopaque, *Request, IoContext) void) Continuation {
    return .{
        .ctx = @ptrCast(@alignCast(ctx)),
        .func = func,
    };
}

pub const Result = union(enum) {
    none,

    /// Transfer count for reads and writes. 0 for timers and close.
    ok: usize,

    err: anyerror,
};

/// How an operation reaches the handle's owner. epoll and kqueue register a
/// socket on one worker, and IOCP binds a handle to a worker's completion
/// port, so the handle carries the route and ops are forwarded there. IOCP
/// resolves the current owner from the handle's port association after a
/// migration. The route is only the fallback for an unassociated handle.
/// io_uring does not bind handles to a ring, so its accepting driver stores
/// itself in `Request.route` only to forward cancels to the owning ring.
pub const Route = struct {
    ctx: ?*anyopaque = null,
    submit: ?*const fn (ctx: ?*anyopaque, req: *Request) void = null,
};

/// Portable socket address. Ports are host byte order.
pub const Address = union(enum) {
    ipv4: struct { bytes: [4]u8, port: u16 },
    ipv6: struct { bytes: [16]u8, port: u16 },
};

pub const Domain = enum(u8) { ipv4, ipv6 };

pub const SocketKind = enum(u8) { stream, dgram };

pub const Op = union(enum) {
    net_open: NetOpen,
    net_bind: NetBind,
    net_listen: NetListen,
    net_accept: NetAccept,
    net_connect: NetConnect,
    net_recv: NetRecv,
    net_send: NetSend,
    net_close: NetClose,
    cancel: Cancel,
    timer: Timer,
    file_open: FileOpen,
    file_read: FileRead,
    file_write: FileWrite,
    file_close: FileClose,

    pub const NetOpen = struct {
        domain: Domain,
        kind: SocketKind,
    };

    pub const NetBind = struct {
        fd: Handle,
        address: Address,
    };

    pub const NetListen = struct {
        fd: Handle,
        backlog: u16,
    };

    pub const NetAccept = struct {
        fd: Handle,
    };

    pub const NetConnect = struct {
        fd: Handle,
        address: Address,
    };

    pub const NetRecv = struct {
        fd: Handle,
        buffer: []u8,
    };

    pub const NetSend = struct {
        fd: Handle,
        buffer: []const u8,
    };

    pub const NetClose = struct {
        fd: Handle,
    };

    pub const Cancel = struct {
        target: *Request,
    };

    pub const Timer = struct {
        duration_ns: u64,
    };

    pub const FileOpen = struct {
        path: [:0]const u8,
        flags: u32,
        mode: u32,
    };

    pub const FileRead = struct {
        fd: Handle,
        buffer: []u8,
        offset: u64,
    };

    pub const FileWrite = struct {
        fd: Handle,
        buffer: []const u8,
        offset: u64,
    };

    pub const FileClose = struct {
        fd: Handle,
    };
};

/// Backends cast `Request.storage` to their own scratch type and assert at
/// compile time that it fits. The kqueue and epoll sidecar file tasks, which
/// carry a path, are the largest users so far.
pub const storage_size = 384;

/// Lifecycle of a request as its owning driver sees it.
///
/// `idle` means the caller has not handed it to a driver yet. `queued` means it
/// waits in a driver's foreign-submission inbox. `pending` means the driver
/// took it and it holds a registration, timer, sidecar task, or kernel
/// request. `done` means the result is fixed and the continuation has not run
/// yet.
///
/// State and cancel flag share one atomic word, so the io_uring handshake is
/// one compare-exchange per side. The target publishes `.pending` and learns
/// whether a cancel came first. A cancel sets the flag and learns the target's
/// state. One of the two exchanges always sees the other. Other backends use
/// the same word through `getState`/`setState` and the cancel helpers.
pub const State = enum(u8) { idle, queued, pending, done };

pub const Request = struct {
    op: Op,
    continuation: Continuation,
    result: Result = .none,

    /// Empty means this driver can run the op itself. `Stream.init` sets it on
    /// backends that need an owner.
    route: Route = .{},

    /// Backend-private scratch that must stay valid until the completion
    /// arrives. Backends cast it to their own per-op storage type.
    storage: [storage_size]u8 align(8) = undefined,

    next: ?*Request = null,

    /// Low bits hold `State`, the high bit holds a pending cancel request.
    /// State and the cancel bit share one word so the handshake is one
    /// atomic operation.
    state: std.atomic.Value(u8) = .init(@backingInt(State.idle)),

    const state_mask: u8 = 0x03;
    const cancel_bit: u8 = 0x80;

    fn decodeState(word: u8) State {
        return @fromBackingInt(@intCast(word & state_mask));
    }

    pub fn getState(self: *const Request) State {
        return decodeState(self.state.load(.acquire));
    }

    pub fn setState(self: *Request, state: State) void {
        var word = self.state.load(.monotonic);
        while (true) {
            const next = (word & ~state_mask) | @backingInt(state);
            if (self.state.cmpxchgWeak(word, next, .release, .monotonic)) |actual| {
                word = actual;
                continue;
            }
            return;
        }
    }

    /// Target side of the io_uring cancel handshake. Publishes `.pending` and
    /// keeps the cancel bit. Returns whether a cancel flagged the request
    /// before we published.
    pub fn publishPending(self: *Request) bool {
        var word = self.state.load(.acquire);
        while (true) {
            const next = (word & ~state_mask) | @backingInt(State.pending);
            if (self.state.cmpxchgWeak(word, next, .acq_rel, .acquire)) |actual| {
                word = actual;
                continue;
            }
            return (word & cancel_bit) != 0;
        }
    }

    pub fn isCancelRequested(self: *const Request) bool {
        return (self.state.load(.acquire) & cancel_bit) != 0;
    }

    /// Safe before the target reaches its owner.
    pub fn requestCancel(self: *Request) void {
        var word = self.state.load(.acquire);
        while (true) {
            if ((word & cancel_bit) != 0) return;
            if (self.state.cmpxchgWeak(word, word | cancel_bit, .release, .acquire)) |actual| {
                word = actual;
                continue;
            }
            return;
        }
    }

    /// Cancel side of the io_uring handshake. Sets the cancel bit and returns
    /// the target's state from the same exchange. A target that has not
    /// published `.pending` yet sees the flag when it does. If the target
    /// already published, we forward the cancel to its owner ring or cancel
    /// there.
    pub fn requestCancelGetState(self: *Request) State {
        var word = self.state.load(.acquire);
        while (true) {
            const next = word | cancel_bit;
            if (self.state.cmpxchgWeak(word, next, .acq_rel, .acquire)) |actual| {
                word = actual;
                continue;
            }
            return decodeState(word);
        }
    }

    pub fn takeCancel(self: *Request) bool {
        var word = self.state.load(.acquire);
        while (true) {
            if ((word & cancel_bit) == 0) return false;
            if (self.state.cmpxchgWeak(word, word & ~cancel_bit, .acq_rel, .acquire)) |actual| {
                word = actual;
                continue;
            }
            return true;
        }
    }

    pub fn bytes(self: *const Request) ?usize {
        return switch (self.result) {
            .ok => |n| n,
            else => null,
        };
    }

    pub fn errorOrNull(self: *const Request) ?anyerror {
        return switch (self.result) {
            .err => |e| e,
            else => null,
        };
    }
};

/// Ops we can cancel. Opens stay out because canceling an open after the
/// syscall would leak the descriptor. Closes stay out because they are a plain
/// close, not part of a teardown drain.
pub fn isCancelable(op: Op) bool {
    return switch (op) {
        .net_accept, .net_connect, .net_recv, .net_send, .timer, .file_read, .file_write => true,
        .net_open, .net_bind, .net_listen, .net_close, .cancel, .file_open, .file_close => false,
    };
}
