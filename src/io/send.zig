//! Send operations. The workload fills outbound slabs and keeps them valid
//! until a batch reports them consumed or the send ends. Backends with kernel
//! send bundles use them, the rest send one lease at a time through the
//! fallback.

const std = @import("std");
const request = @import("request.zig");
const buffer_pool = @import("buffer_pool.zig");

const Handle = request.Handle;
const IoContext = request.IoContext;

pub const OutBuffer = struct {
    pool: *buffer_pool.Pool,
    tier: u8,
    slab_id: u32,
    len: u32,

    pub fn data(self: OutBuffer) []u8 {
        return self.pool.slice(self.tier, self.slab_id)[0..self.len];
    }

    pub fn release(self: OutBuffer) void {
        self.pool.giveOne(self.tier, self.slab_id);
    }
};

pub const Batch = struct {
    first: usize,
    /// Leases fully sent by this batch. If `partial_bytes` is nonzero, the
    /// last lease was only partly sent.
    count: usize,
    bytes: usize,
    /// Bytes sent from `leases[first + count]` when the batch stops inside a
    /// lease. Zero when the batch ends on a lease boundary.
    partial_bytes: usize = 0,
};

pub const Terminal = struct {
    /// Total bytes reported across all batches and the terminal CQE.
    bytes: usize,
    /// Leading leases fully sent. The workload still owns `leases[consumed..]`.
    /// If `partial_bytes` is nonzero, that many leading bytes of
    /// `leases[consumed]` went out.
    consumed: usize,
    /// Bytes sent from `leases[consumed]` when the operation stops inside a
    /// lease. Zero on a lease boundary.
    partial_bytes: usize = 0,
    err: ?anyerror = null,
};

pub const SendEvent = union(enum) {
    batch: Batch,
    terminal: Terminal,
};

pub const Callback = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, op: *SendOperation, event: SendEvent, io: IoContext) void,
};

pub const State = enum(u8) { idle, armed, canceling, done };

/// One-shot fallback state. The request lives in the operation so the workload
/// owns its lifetime, like any other request. We reuse it for each chunk.
pub const Fallback = struct {
    req: request.Request = undefined,
    index: usize = 0,
    offset: usize = 0,
};

pub const SendOperation = struct {
    fd: Handle,
    pool: *buffer_pool.Pool,
    leases: []const OutBuffer,
    callback: Callback,
    state: State = .idle,
    owner: ?IoContext = null,
    /// Backend-private token that a kernel cancel matches. Set when we arm
    /// the operation.
    cancel_token: u64 = 0,
    next: ?*SendOperation = null,
    group: ?*anyopaque = null,
    group_id: u16 = 0,
    group_entries: u16 = 0,
    bytes_sent: usize = 0,
    total_bytes: usize = 0,
    /// Guards state changes against a cancel from another worker.
    handshake: std.atomic.Value(bool) = .init(false),
    cancel_requested: std.atomic.Value(bool) = .init(false),
    fallback: Fallback = .{},

    pub fn init(
        fd: Handle,
        pool: *buffer_pool.Pool,
        leases: []const OutBuffer,
        ctx: anytype,
        comptime on_event: fn (*anyopaque, *SendOperation, SendEvent, IoContext) void,
    ) SendOperation {
        return .{
            .fd = fd,
            .pool = pool,
            .leases = leases,
            .callback = .{
                .ctx = @ptrCast(@alignCast(ctx)),
                .func = on_event,
            },
        };
    }

    pub fn deliver(self: *SendOperation, event: SendEvent, io: IoContext) void {
        self.callback.func(self.callback.ctx, self, event, io);
    }

    pub fn lock(self: *SendOperation) void {
        while (self.handshake.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *SendOperation) void {
        self.handshake.store(false, .release);
    }
};
