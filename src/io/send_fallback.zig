//! One-shot send fallback for backends without send bundles. Each outbound
//! lease goes out as an ordinary `net_send` request embedded in the operation.
//! Each completed lease produces one batch event, and the terminal event
//! reports the fully consumed prefix and any partial tail.
//!
//! Active operations sit on an owner-only list under a monotonic backend token.
//! A cancel from another worker queues only that token and wakes the owner. We
//! never dereference a token as a pointer and never reuse one, so a cancel that
//! arrives after the operation finished cannot touch freed memory.

const std = @import("std");
const request = @import("request.zig");
const send = @import("send.zig");

const Request = request.Request;
const SendOperation = send.SendOperation;

pub const CancelNode = struct {
    token: u64,
    next: ?*CancelNode = null,
};

pub const Callbacks = struct {
    ctx: *anyopaque,
    /// Deliver a batch or terminal event to the operation's callback on the
    /// owner worker.
    emit: *const fn (ctx: *anyopaque, op: *SendOperation, event: send.SendEvent) void,
    /// Cancel the backend request carrying the next chunk. The backend ignores
    /// the call when the request is not pending.
    cancel_request: *const fn (ctx: *anyopaque, req: *Request) void,
};

pub const Engine = struct {
    sends: ?*SendOperation = null,
    incoming: std.atomic.Value(?*CancelNode) = .init(null),
    next_token: u64 = 1,
    active: std.atomic.Value(usize) = .init(0),

    fn nextToken(self: *Engine) u64 {
        var token = self.next_token;
        if (token == 0) token = 1;
        self.next_token = if (token == std.math.maxInt(u64)) 1 else token + 1;
        return token;
    }

    /// Release queued cancel nodes that were never drained. Active operations
    /// must already be gone.
    pub fn deinit(self: *Engine) void {
        var maybe = self.incoming.swap(null, .acq_rel);
        while (maybe) |node| {
            const next = node.next;
            std.heap.page_allocator.destroy(node);
            maybe = next;
        }
    }
};

pub const Host = struct {
    engine: Engine = .{},
    callbacks: Callbacks,

    pub fn init(callbacks: Callbacks) Host {
        return .{ .callbacks = callbacks };
    }

    pub fn start(self: *Host, io: request.IoContext, op: *SendOperation) !void {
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
        const total_bytes = try validateLeases(op);

        op.lock();
        if (op.cancel_requested.load(.acquire)) {
            op.state = .done;
            op.unlock();
            return error.Canceled;
        }
        op.owner = io;
        op.cancel_token = self.engine.nextToken();
        op.bytes_sent = 0;
        op.total_bytes = total_bytes;
        op.fallback.index = 0;
        op.fallback.offset = 0;
        op.group = @ptrCast(self);
        op.next = self.engine.sends;
        self.engine.sends = op;
        op.state = .armed;
        op.unlock();
        _ = self.engine.active.fetchAdd(1, .acq_rel);
        self.submitChunk(io, op);
    }

    /// Cancel the operation from its owner context. `driver.zig` has already
    /// marked the operation canceling and recorded the request.
    pub fn cancelLocal(self: *Host, op: *SendOperation) void {
        op.lock();
        const state = op.state;
        op.unlock();
        if (state == .done) return;
        self.callbacks.cancel_request(self.callbacks.ctx, &op.fallback.req);
    }

    /// Queue a cancel token for the owner. Thread-safe.
    pub fn postCancel(self: *Host, cancel_token: u64) !void {
        const node = std.heap.page_allocator.create(CancelNode) catch return error.OutOfMemory;
        node.* = .{ .token = cancel_token };
        var head = self.engine.incoming.load(.acquire);
        while (true) {
            node.next = head;
            head = self.engine.incoming.cmpxchgWeak(head, node, .acq_rel, .acquire) orelse break;
        }
    }

    /// Apply queued token cancels to active operations on the owner thread. We
    /// match the token against backend-assigned tokens and never dereference
    /// it.
    pub fn drainIncoming(self: *Host) void {
        var maybe = self.engine.incoming.swap(null, .acq_rel);
        while (maybe) |node| {
            const next = node.next;
            const token = node.token;
            std.heap.page_allocator.destroy(node);
            maybe = next;

            var current = self.engine.sends;
            var found: ?*SendOperation = null;
            while (current) |op| {
                op.lock();
                const match = op.state != .done and op.cancel_token == token;
                if (match) {
                    op.state = .canceling;
                    found = op;
                }
                op.unlock();
                if (found != null) break;
                current = op.next;
            }
            if (found) |op| {
                self.callbacks.cancel_request(self.callbacks.ctx, &op.fallback.req);
            }
        }
    }

    /// Tear down on the owner thread. Mark every active operation canceling and
    /// cancel the request carrying its current chunk. Completions drain
    /// normally.
    pub fn cancelAll(self: *Host) void {
        var current = self.engine.sends;
        while (current) |op| {
            const next = op.next;
            var started = false;
            op.lock();
            if (op.state == .armed) {
                op.cancel_requested.store(true, .release);
                op.state = .canceling;
                started = true;
            }
            op.unlock();
            if (started) {
                self.callbacks.cancel_request(self.callbacks.ctx, &op.fallback.req);
            }
            current = next;
        }
    }

    pub fn count(self: *const Host) usize {
        return self.engine.active.load(.acquire);
    }

    fn submitChunk(self: *Host, io: request.IoContext, op: *SendOperation) void {
        _ = self;
        const index = op.fallback.index;
        const offset = op.fallback.offset;
        std.debug.assert(index < op.leases.len);
        const lease = op.leases[index];
        op.fallback.req = .{
            .op = .{ .net_send = .{ .fd = op.fd, .buffer = lease.data()[offset..] } },
            .continuation = request.initContinuation(op, fallbackContinuation),
        };
        io.submit(&op.fallback.req);
    }

    fn finish(self: *Host, op: *SendOperation, terminal: send.Terminal) void {
        op.lock();
        if (op.state == .done) {
            op.unlock();
            return;
        }
        op.state = .done;
        var link = &self.engine.sends;
        while (link.*) |current| {
            if (current == op) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        op.next = null;
        op.group = null;
        op.owner = null;
        op.cancel_token = 0;
        op.unlock();
        _ = self.engine.active.fetchSub(1, .acq_rel);
        self.callbacks.emit(self.callbacks.ctx, op, .{ .terminal = terminal });
    }
};

fn fallbackContinuation(ctx: *anyopaque, req: *Request, io: request.IoContext) void {
    const op: *SendOperation = @ptrCast(@alignCast(ctx));
    const host: *Host = @ptrCast(@alignCast(op.group orelse return));
    const index = op.fallback.index;
    const current_len: usize = op.leases[index].len;
    const offset = op.fallback.offset;

    if (req.errorOrNull()) |err| {
        host.finish(op, .{
            .bytes = op.bytes_sent,
            .consumed = index,
            .partial_bytes = offset,
            .err = err,
        });
        return;
    }

    const sent: usize = req.bytes() orelse 0;
    if (sent == 0 and offset < current_len) {
        host.finish(op, .{
            .bytes = op.bytes_sent,
            .consumed = index,
            .partial_bytes = offset,
            .err = error.Unexpected,
        });
        return;
    }

    op.bytes_sent += sent;
    var next_offset = offset + sent;
    if (next_offset > current_len) next_offset = current_len;
    op.fallback.offset = next_offset;

    if (op.fallback.offset == current_len) {
        op.fallback.index += 1;
        op.fallback.offset = 0;
        host.callbacks.emit(host.callbacks.ctx, op, .{
            .batch = .{ .first = index, .count = 1, .bytes = current_len },
        });
    }

    if (op.fallback.index >= op.leases.len) {
        host.finish(op, .{
            .bytes = op.bytes_sent,
            .consumed = op.leases.len,
            .err = null,
        });
        return;
    }

    if (op.cancel_requested.load(.acquire)) {
        host.finish(op, .{
            .bytes = op.bytes_sent,
            .consumed = op.fallback.index,
            .partial_bytes = op.fallback.offset,
            .err = error.Canceled,
        });
        return;
    }

    host.submitChunk(io, op);
}

fn validateLeases(op: *const SendOperation) !usize {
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
