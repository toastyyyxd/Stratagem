//! Runtime backend pick on Linux. io_uring is the default, but it may be
//! unavailable under seccomp, on old kernels, or in restricted containers. We
//! choose once per process before the first worker starts. If the probe ring
//! fails, every worker uses epoll and the pool creates the file sidecar.
//!
//! The wrapper forwards every driver call to the chosen backend. A route points
//! at that backend, so handles created before or after selection keep working.

const std = @import("std");
const linux = std.os.linux;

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
const sidecar = @import("../sidecar.zig");
const capabilities_mod = @import("../capabilities.zig");
const uring = @import("uring.zig");
const epoll = @import("epoll.zig");

pub const Capabilities = capabilities_mod.Capabilities;

pub const Driver = struct {
    const Kind = enum(u8) { unknown, uring, epoll };
    const Selection = enum(u8) { unknown, uring, epoll };

    kind: Kind = .unknown,
    uring_driver: uring.Driver = .{},
    epoll_driver: epoll.Driver = .{},

    var selected: std.atomic.Value(u8) = .init(@backingInt(Selection.unknown));
    var caps_bits: std.atomic.Value(u32) = .init(0);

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

    /// io_uring accepts a handle's ops on any worker. epoll binds sockets to
    /// the worker that registered them, so handles need an owner there.
    /// Selection is process-wide and fixed on first use.
    pub fn needsOwnerRouting() bool {
        return ensureSelected() == .epoll;
    }

    /// Probe io_uring and its optional features once, then remember the result
    /// for the process. A failed setup picks epoll. A working setup stays
    /// io_uring even without optional features, so the one-shot paths still
    /// work.
    fn ensureSelected() Selection {
        const current = selected.load(.acquire);
        if (current != @backingInt(Selection.unknown)) return @fromBackingInt(@intCast(current));

        var choice: Selection = .epoll;
        var bits: u32 = 0;
        if (uring.probeCapabilities()) |caps| {
            choice = .uring;
            bits = caps.encode();
        } else {
            bits = epoll.Driver.capabilities().encode();
        }
        caps_bits.store(bits, .release);

        _ = selected.cmpxchgStrong(
            @backingInt(Selection.unknown),
            @backingInt(choice),
            .acq_rel,
            .acquire,
        );
        return @fromBackingInt(@intCast(selected.load(.acquire)));
    }

    pub fn capabilities() Capabilities {
        _ = ensureSelected();
        return Capabilities.decode(caps_bits.load(.acquire));
    }

    /// True when the pool's file ops need the sidecar. Probes on first call.
    pub fn needsSidecar() bool {
        return ensureSelected() == .epoll;
    }

    pub fn backendName() []const u8 {
        return switch (ensureSelected()) {
            .uring => "uring",
            .epoll => "epoll",
            .unknown => unreachable,
        };
    }

    pub fn init(self: *Driver, options: Options) !void {
        const choice = ensureSelected();
        switch (choice) {
            .uring => {
                try self.uring_driver.init(.{
                    .dispatch = .{
                        .ctx = options.dispatch.ctx,
                        .func = options.dispatch.func,
                        .recv = options.dispatch.recv,
                        .accept = options.dispatch.accept,
                        .send = options.dispatch.send,
                    },
                    .sidecar = options.sidecar,
                });
                self.kind = .uring;
            },
            .epoll => {
                try self.epoll_driver.init(.{
                    .dispatch = .{
                        .ctx = options.dispatch.ctx,
                        .func = options.dispatch.func,
                        .recv = options.dispatch.recv,
                        .accept = options.dispatch.accept,
                        .send = options.dispatch.send,
                    },
                    .sidecar = options.sidecar,
                });
                self.kind = .epoll;
            },
            .unknown => unreachable,
        }
    }

    pub fn deinit(self: *Driver) void {
        switch (self.kind) {
            .uring => self.uring_driver.deinit(),
            .epoll => self.epoll_driver.deinit(),
            .unknown => {},
        }
        self.kind = .unknown;
    }

    pub fn inflight(self: *const Driver) usize {
        return switch (self.kind) {
            .uring => self.uring_driver.inflight(),
            .epoll => self.epoll_driver.inflight(),
            .unknown => 0,
        };
    }

    /// Safe from any thread.
    pub fn wake(self: *Driver) void {
        switch (self.kind) {
            .uring => self.uring_driver.wake(),
            .epoll => self.epoll_driver.wake(),
            .unknown => {},
        }
    }

    pub fn route(self: *Driver) request.Route {
        return switch (self.kind) {
            .uring => self.uring_driver.route(),
            .epoll => self.epoll_driver.route(),
            .unknown => .{},
        };
    }

    pub fn submit(self: *Driver, req: *Request) void {
        switch (self.kind) {
            .uring => self.uring_driver.submit(req),
            .epoll => self.epoll_driver.submit(req),
            .unknown => {},
        }
    }

    pub fn wait(self: *Driver, timeout_ns: ?u64) u32 {
        return switch (self.kind) {
            .uring => self.uring_driver.wait(timeout_ns),
            .epoll => self.epoll_driver.wait(timeout_ns),
            .unknown => 0,
        };
    }

    pub fn cancelAll(self: *Driver) void {
        switch (self.kind) {
            .uring => self.uring_driver.cancelAll(),
            .epoll => self.epoll_driver.cancelAll(),
            .unknown => {},
        }
    }

    pub fn startRecv(self: *Driver, io: request.IoContext, sub: *RecvSubscription) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.startRecv(io, sub),
            .epoll => self.epoll_driver.startRecv(io, sub),
            .unknown => error.Unsupported,
        };
    }

    pub fn cancelRecv(self: *Driver, io: request.IoContext, sub: *RecvSubscription) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.cancelRecv(io, sub),
            .epoll => self.epoll_driver.cancelRecv(io, sub),
            .unknown => error.Unsupported,
        };
    }

    pub fn startAccept(self: *Driver, io: request.IoContext, sub: *AcceptSubscription) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.startAccept(io, sub),
            .epoll => self.epoll_driver.startAccept(io, sub),
            .unknown => error.Unsupported,
        };
    }

    pub fn cancelAccept(self: *Driver, io: request.IoContext, sub: *AcceptSubscription) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.cancelAccept(io, sub),
            .epoll => self.epoll_driver.cancelAccept(io, sub),
            .unknown => error.Unsupported,
        };
    }

    pub fn returnRecvSlab(self: *Driver, raw_pool: *anyopaque, tier: u8, slab_id: u32) void {
        switch (self.kind) {
            .uring => self.uring_driver.returnRecvSlab(raw_pool, tier, slab_id),
            .epoll => self.epoll_driver.returnRecvSlab(raw_pool, tier, slab_id),
            .unknown => {},
        }
    }

    pub fn startSend(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.startSend(io, op),
            .epoll => self.epoll_driver.startSend(io, op),
            .unknown => error.Unsupported,
        };
    }

    pub fn startSendFallback(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.startSendFallback(io, op),
            .epoll => self.epoll_driver.startSendFallback(io, op),
            .unknown => error.Unsupported,
        };
    }

    pub fn startSendBundle(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.startSendBundle(io, op),
            .epoll => self.epoll_driver.startSendBundle(io, op),
            .unknown => error.Unsupported,
        };
    }

    pub fn cancelSend(self: *Driver, io: request.IoContext, op: *SendOperation) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.cancelSend(io, op),
            .epoll => self.epoll_driver.cancelSend(io, op),
            .unknown => error.Unsupported,
        };
    }

    pub fn postSendCancel(self: *Driver, cancel_token: u64) !void {
        return switch (self.kind) {
            .uring => self.uring_driver.postSendCancel(cancel_token),
            .epoll => self.epoll_driver.postSendCancel(cancel_token),
            .unknown => error.Unsupported,
        };
    }

    pub fn migrateRecv(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        return switch (self.kind) {
            .uring => self.uring_driver.migrateRecv(io, target),
            .epoll => self.epoll_driver.migrateRecv(io, target),
            .unknown => 0,
        };
    }

    pub fn postRecvCancel(self: *Driver, sub: *RecvSubscription) void {
        switch (self.kind) {
            .uring => self.uring_driver.postRecvCancel(sub),
            .epoll => self.epoll_driver.postRecvCancel(sub),
            .unknown => {},
        }
    }

    pub fn migrateAccept(self: *Driver, io: request.IoContext, target: request.IoContext) !usize {
        return switch (self.kind) {
            .uring => self.uring_driver.migrateAccept(io, target),
            .epoll => self.epoll_driver.migrateAccept(io, target),
            .unknown => 0,
        };
    }

    pub fn postAcceptCancel(self: *Driver, sub: *AcceptSubscription) void {
        switch (self.kind) {
            .uring => self.uring_driver.postAcceptCancel(sub),
            .epoll => self.epoll_driver.postAcceptCancel(sub),
            .unknown => {},
        }
    }

    pub fn recvSubscriptionCount(self: *const Driver) usize {
        return switch (self.kind) {
            .uring => self.uring_driver.recvSubscriptionCount(),
            .epoll => self.epoll_driver.recvSubscriptionCount(),
            .unknown => 0,
        };
    }

    pub fn acceptSubscriptionCount(self: *const Driver) usize {
        return switch (self.kind) {
            .uring => self.uring_driver.acceptSubscriptionCount(),
            .epoll => self.epoll_driver.acceptSubscriptionCount(),
            .unknown => 0,
        };
    }

    pub fn sendOperationCount(self: *const Driver) usize {
        return switch (self.kind) {
            .uring => self.uring_driver.sendOperationCount(),
            .epoll => self.epoll_driver.sendOperationCount(),
            .unknown => 0,
        };
    }
};
