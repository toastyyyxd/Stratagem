const std = @import("std");
const builtin = @import("builtin");
const PaddedAtomic = @import("../mem/PaddedAtomic.zig").PaddedAtomic;
const cpu = @import("../utils/cpu.zig");
const conduit = @import("conduit");
const io_request = @import("../io/request.zig");
const io_driver = @import("../io/driver.zig");
const io_sidecar = @import("../io/sidecar.zig");
const io_buffer_pool = @import("../io/buffer_pool.zig");
const io_recv = @import("../io/recv_subscription.zig");
const io_accept = @import("../io/accept_subscription.zig");
const io_send = @import("../io/send.zig");
const RecvSubscription = io_recv.RecvSubscription;
const RecvEvent = io_recv.RecvEvent;
const AcceptSubscription = io_accept.AcceptSubscription;
const AcceptEvent = io_accept.AcceptEvent;
const SendOperation = io_send.SendOperation;
const SendEvent = io_send.SendEvent;

const View = conduit.View;
const ThreadPool = @This();

pub const Workload = bitpack struct(u128) {
    ctx_ptr: usize,
    fn_ptr: usize,

    pub fn init(ctx: *anyopaque, function: WorkFn) Workload {
        return .{
            .ctx_ptr = @intFromPtr(ctx),
            .fn_ptr = @intFromPtr(function),
        };
    }
};

pub const WorkFn = *const fn (*anyopaque, *Thread) void;

pub const Jobs = struct {
    workload: []Workload,
    /// Must match `workload.len`.
    load: []u16,
};

/// A small control command run on a worker's own loop. The controller uses
/// these to coordinate subscription migration without touching another
/// worker's ring.
const ThreadCommand = struct {
    next: ?*ThreadCommand = null,
    ctx: ?*anyopaque = null,
    func: *const fn (pool: *ThreadPool, thread: *Thread, ctx: ?*anyopaque) void,
};

/// Context for a target-arm command. The source index lets a busy handle send
/// its subscription back for a later migration attempt.
const ArmRecvContext = struct {
    sub: *RecvSubscription,
    source_index: u16,
};

const ArmAcceptContext = struct {
    sub: *AcceptSubscription,
    source_index: u16,
};

/// Test-only hook for the busy-handle handback on backends without completion
/// ports. Windows IOCP exercises the real CompletionPortBusy path.
const test_hooks = if (builtin.is_test) struct {
    var arm_recv_busy: std.atomic.Value(bool) = .init(false);
    var arm_accept_busy: std.atomic.Value(bool) = .init(false);
} else struct {};

const QueueExternalImmutableJobs = struct {
    workload: []const Workload,
    load: []const u16,
};
const QueueInternalJobs = struct {
    workload: View(Workload),
    load: View(u16),
};
const Queue = conduit.Conduit(.{
    .structure = .soa,
    .concurrency = .mpsc,
    .ordering = .fifo,
    .cross_cluster = true,
    .ExternalMutable = Jobs,
    .ExternalImmutable = QueueExternalImmutableJobs,
    .Internal = QueueInternalJobs,
});

pub const Mode = enum {
    performance_first,
    efficiency_first,
};

pub const SmtPacking = enum {
    interlaced,
    primaries_first,
};

pub const Options = struct {
    stack_size: usize = std.Thread.SpawnConfig.default_stack_size,
    /// Must be a power of two.
    queue_capacity: u64,
    /// Clamped to the discovered topology.
    max_threads: u16,
    /// Clamped to `max_threads`.
    init_threads: u16,
    /// Buffer tiers for the backend's pbuf ring pool. Null uses
    /// `io_buffer_pool.default_configs`. The slice is only read during
    /// `ThreadPool.init`, and the pool copies the tiers into its own slabs.
    buffer_tiers: ?[]const io_buffer_pool.TierConfig = null,
    mode: Mode = .performance_first,
    smt_packing: SmtPacking = .interlaced,
    batch_size: u64 = 64,
    /// Soft load budget per worker, normalized by capacity. The pool treats 255
    /// as about 1 ms. An oversized job still gets admitted to an idle worker.
    max_load_per_thread: u32 = 510,
    smt_headroom_percent: u8 = 25,
    spin_limit: u32 = 64,
    ema_shift: u3 = 3,
    shrink_after_ns: u64 = 4 * std.time.ns_per_ms,
    shrink_cooldown_ns: u64 = 2 * std.time.ns_per_ms,
    monitor_interval_ns: u64 = 500 * std.time.ns_per_us,
    ema_half_life_ns: u64 = 4 * std.time.ns_per_ms,

    pub fn validate(self: *const Options) void {
        std.debug.assert(self.stack_size >= std.heap.pageSize());
        std.debug.assert(std.mem.isAligned(self.stack_size, std.heap.pageSize()));
        std.debug.assert(self.queue_capacity > 0);
        std.debug.assert(std.math.isPowerOfTwo(self.queue_capacity));
        std.debug.assert(self.max_threads > 0 and self.max_threads <= 0xFFFE);
        std.debug.assert(self.init_threads > 0 and self.init_threads <= self.max_threads);
        std.debug.assert(self.batch_size > 0 and self.batch_size <= self.queue_capacity);
        std.debug.assert(self.max_load_per_thread > 0);
        std.debug.assert(self.smt_headroom_percent <= 100);
        std.debug.assert(self.shrink_after_ns > 0);
        std.debug.assert(self.shrink_cooldown_ns > 0);
        std.debug.assert(self.monitor_interval_ns > 0);
        std.debug.assert(self.ema_half_life_ns > 0);
        if (self.buffer_tiers) |tiers| {
            std.debug.assert(tiers.len > 0 and tiers.len <= io_buffer_pool.max_tiers);
            for (tiers) |tier| tier.validate();
        }
    }
};

pub const Load = bitpack struct(u64) {
    immediate: u32,
    unorm_ema: u32,
};

const io_completion_load: u32 = 1;

pub const Thread = struct {
    internal: ?std.Thread,
    pool: *ThreadPool,
    index: u16,
    cluster: u16,
    inv_capacity: u32,
    headroom_capacity: u16,
    /// This worker's io backend. Created and destroyed on the worker thread.
    driver: io_driver.Driver = .{},
    commands: std.atomic.Value(?*ThreadCommand) = .init(null),
    driver_ready: std.atomic.Value(bool) = .init(false),
    startup_done: std.atomic.Value(bool) = .init(false),
    startup_error: ?anyerror = null,
    load: PaddedAtomic(Load, true),
    last_activity_ns: PaddedAtomic(u64, true),

    pub fn alignOf() usize {
        return @max(Queue.alignOf(), @alignOf(Thread));
    }

    fn queueOffset() usize {
        return std.mem.alignForward(usize, @sizeOf(Thread), Queue.alignOf());
    }

    pub fn sizeOf(queue_capacity: u64) usize {
        const end = queueOffset() + Queue.sizeOf(queue_capacity);
        return std.mem.alignForward(usize, end, Thread.alignOf());
    }

    fn getQueue(self: *Thread) *Queue {
        return @ptrFromInt(@intFromPtr(self) + queueOffset());
    }

    pub fn queuedJobs(self: *Thread) u64 {
        return self.getQueue().estimateCountHigher();
    }

    pub fn loadSnapshot(self: *const Thread) Load {
        return self.load.value.load(.acquire);
    }

    fn run(self: *Thread) void {
        tls_worker = self;
        defer tls_worker = null;

        const physical = self.pool.topology.threads[self.index];
        self.pool.topology.pin(physical) catch |err| {
            // pinning is best-effort
            std.log.warn("could not pin pool thread {d}: {t}", .{ self.index, err });
        };

        // We create the backend on the worker thread because DEFER_TASKRUN
        // requires the first wait to come from the thread that created the
        // ring.
        self.driver.init(.{
            .dispatch = .{
                .ctx = self,
                .func = dispatchCompletion,
                .recv = dispatchRecvEvent,
                .accept = dispatchAcceptEvent,
                .send = dispatchSendEvent,
            },
            .sidecar = self.pool.sidecar,
        }) catch |err| {
            self.startup_error = err;
            self.startup_done.store(true, .release);
            return;
        };
        self.driver_ready.store(true, .release);
        self.startup_done.store(true, .release);

        defer {
            self.driver_ready.store(false, .release);
            // We cancel outstanding ops first, then drain their completions.
            // Readiness and IOCP backends complete synchronous cancellations
            // into the ready queue without keeping inflight work, so one
            // non-blocking wait dispatches them before the loop checks
            // inflight count.
            self.driver.cancelAll();
            _ = self.driver.wait(0);
            var drain_rounds: u32 = 0;
            while (self.driver.inflight() != 0) {
                _ = self.driver.wait(10 * std.time.ns_per_ms);
                drain_rounds += 1;
                if (drain_rounds > 1000) {
                    std.log.err("pool thread {d}: io drain stuck with {d} ops", .{ self.index, self.driver.inflight() });
                    break;
                }
            }
            self.driver.deinit();
        }

        var mark_idle = false;
        while (!self.pool.stopping.load(.acquire)) {
            self.runCommands();
            const consumed = self.getQueue().computeSome(
                self.pool.options.batch_size,
                self,
                void,
                consume,
            );
            if (consumed != 0) {
                mark_idle = true;
                continue;
            }
            if (mark_idle) {
                self.last_activity_ns.value.store(nowNs(self.pool.io), .release);
                mark_idle = false;
            }

            // We block in a single wait. Job wakeups and io completions both
            // arrive through it. Inactive workers still wait here because they
            // only receive io completions for ops submitted while they were
            // active.
            if (self.index == 0 and self.pool.shrinkMonitorActive()) self.pool.maybeShrink();
            const monitor = self.index == 0 and self.pool.shrinkMonitorActive();
            const timeout: ?u64 = if (monitor) self.pool.options.monitor_interval_ns else null;
            if (self.driver.wait(timeout) != 0) {
                self.last_activity_ns.value.store(nowNs(self.pool.io), .release);
            }
            self.runCommands();
            if (monitor) self.pool.maybeShrink();
        }
    }

    fn runCommands(self: *Thread) void {
        var maybe = self.commands.swap(null, .acq_rel);
        var ordered: ?*ThreadCommand = null;
        while (maybe) |cmd| {
            const next = cmd.next;
            cmd.next = ordered;
            ordered = cmd;
            maybe = next;
        }
        while (ordered) |cmd| {
            const next = cmd.next;
            cmd.next = null;
            cmd.func(self.pool, self, cmd.ctx);
            std.heap.page_allocator.destroy(cmd);
            ordered = next;
        }
    }

    fn consume(self: *Thread, internal: QueueInternalJobs) void {
        const total = effectiveLoad(loadOfViews(internal.load), self.inv_capacity);
        runView(self, internal.workload.first);
        runView(self, internal.workload.second);
        self.pool.completeLoad(self, total);
    }

    fn runView(self: *Thread, workloads: []const Workload) void {
        for (workloads) |job| {
            const function: WorkFn = @ptrFromInt(job.fn_ptr);
            const ctx: *anyopaque = @ptrFromInt(job.ctx_ptr);
            function(ctx, self);
        }
    }

    /// Handle an io completion on the worker that owns the backend. Active
    /// workers run the continuation inline and pay for it in load. Inactive
    /// workers only hand the continuation back to the pool, so state-machine
    /// code never runs outside the active set.
    fn onIoCompletion(self: *Thread, req: *io_request.Request) void {
        const active = self.index < self.pool.active.value.load(.acquire).limit;
        if (active or self.pool.stopping.load(.acquire)) {
            addLoad(&self.load, io_completion_load);
            req.continuation.call(req, self.ioContext());
            self.pool.completeLoad(self, io_completion_load);
            self.last_activity_ns.value.store(nowNs(self.pool.io), .release);
            return;
        }

        var workloads = [1]Workload{Workload.init(req, runIoContinuation)};
        var loads = [1]u16{io_completion_load};
        const jobs: Jobs = .{ .workload = &workloads, .load = &loads };
        // Handoff has to reach a queue owned by an active worker. We retry when
        // the active queues are full instead of running the continuation here.
        while (true) {
            if (self.pool.stopping.load(.acquire)) {
                addLoad(&self.load, io_completion_load);
                req.continuation.call(req, self.ioContext());
                self.pool.completeLoad(self, io_completion_load);
                return;
            }
            if (self.pool.submitHandoff(jobs) != 0) return;
            std.Thread.yield() catch {};
        }
    }

    /// Deliver a standing receive event on the owner worker. A subscription
    /// stays on an active worker: migration drains it on the source and re-arms
    /// it on another active worker before the source can sleep.
    fn onRecvEvent(self: *Thread, sub: *RecvSubscription, event: RecvEvent) void {
        switch (event) {
            .terminal => |terminal| {
                if (self.handleStandingTerminal(sub, terminal, postArmRecvCommand)) return;
            },
            .data => {},
        }
        self.deliverStandingEvent(sub, event);
    }

    fn onAcceptEvent(self: *Thread, sub: *AcceptSubscription, event: AcceptEvent) void {
        switch (event) {
            .terminal => |terminal| {
                if (self.handleStandingTerminal(sub, terminal, postArmAcceptCommand)) return;
            },
            .accepted => {},
        }
        self.deliverStandingEvent(sub, event);
    }

    fn deliverStandingEvent(self: *Thread, sub: anytype, event: anytype) void {
        addLoad(&self.load, io_completion_load);
        sub.deliver(event, self.ioContext());
        self.pool.completeLoad(self, io_completion_load);
        self.last_activity_ns.value.store(nowNs(self.pool.io), .release);
    }

    /// Common terminal handling for a standing subscription. Returns true when
    /// the event belongs to a migration drain that will re-arm on the target,
    /// because the target arm command delivers that terminal. `migrate_to`
    /// stays set until the target publishes the new owner and clears it. A
    /// cancel before that sets the flag the source terminal or target arm
    /// checks, and a cancel after that follows the new owner.
    fn handleStandingTerminal(
        self: *Thread,
        sub: anytype,
        terminal: anytype,
        comptime post_arm: fn (*Thread, io_request.IoContext, @TypeOf(sub)) void,
    ) bool {
        sub.lock();
        const target_io = sub.migrate_to;
        if (target_io) |target| {
            const canceled = switch (terminal) {
                .err => |err| err == error.Canceled,
                .ok => false,
            };
            // During teardown, we deliver the terminal on the source instead of
            // handing a re-arm command to a worker that may already be exiting.
            if (canceled and
                !sub.cancel_requested.load(.acquire) and
                !self.pool.stopping.load(.acquire))
            {
                sub.unlock();
                post_arm(self, target, sub);
                return true;
            }
            sub.migrate_to = null;
        }
        sub.unlock();
        if (target_io != null) _ = self.pool.migrations_pending.fetchSub(1, .acq_rel);
        return false;
    }

    fn postArmRecvCommand(self: *Thread, target_io: io_request.IoContext, sub: *RecvSubscription) void {
        const arm = std.heap.page_allocator.create(ArmRecvContext) catch {
            self.failArmRecv(sub);
            return;
        };
        arm.* = .{ .sub = sub, .source_index = self.index };
        const command = std.heap.page_allocator.create(ThreadCommand) catch {
            std.heap.page_allocator.destroy(arm);
            self.failArmRecv(sub);
            return;
        };
        command.* = .{ .func = runArmRecvCommand, .ctx = arm };
        self.pool.postCommand(target_io.worker_id, command);
    }

    fn failArmRecv(self: *Thread, sub: *RecvSubscription) void {
        sub.lock();
        sub.migrate_to = null;
        sub.unlock();
        _ = self.pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = error.OutOfMemory } }, self.ioContext());
    }

    fn postArmAcceptCommand(self: *Thread, target_io: io_request.IoContext, sub: *AcceptSubscription) void {
        const arm = std.heap.page_allocator.create(ArmAcceptContext) catch {
            self.failArmAccept(sub);
            return;
        };
        arm.* = .{ .sub = sub, .source_index = self.index };
        const command = std.heap.page_allocator.create(ThreadCommand) catch {
            std.heap.page_allocator.destroy(arm);
            self.failArmAccept(sub);
            return;
        };
        command.* = .{ .func = runArmAcceptCommand, .ctx = arm };
        self.pool.postCommand(target_io.worker_id, command);
    }

    fn failArmAccept(self: *Thread, sub: *AcceptSubscription) void {
        sub.lock();
        sub.migrate_to = null;
        sub.unlock();
        _ = self.pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = error.OutOfMemory } }, self.ioContext());
    }

    fn onSendEvent(self: *Thread, op: *SendOperation, event: SendEvent) void {
        addLoad(&self.load, io_completion_load);
        op.deliver(event, self.ioContext());
        self.pool.completeLoad(self, io_completion_load);
        self.last_activity_ns.value.store(nowNs(self.pool.io), .release);
    }

    pub fn ioDriver(self: *Thread) *io_driver.Driver {
        return &self.driver;
    }

    /// This worker's explicit io context. Jobs and continuations pass it to
    /// forms that must run on the caller's ring.
    pub fn ioContext(self: *Thread) io_request.IoContext {
        return io_driver.context(&self.driver, self, self.index);
    }

    pub fn bufferPool(self: *Thread) ?*io_buffer_pool.Pool {
        return self.pool.buffers;
    }

    /// The worker executing the current job, if any. Io continuations use this
    /// to reach the driver of whatever thread they resumed on.
    pub fn current() ?*Thread {
        return tls_worker;
    }

    fn wake(self: *Thread) void {
        if (!self.driver_ready.load(.acquire)) return;
        self.driver.wake();
    }
};

fn dispatchCompletion(raw: ?*anyopaque, req: *io_request.Request) void {
    const thread: *Thread = @ptrCast(@alignCast(raw.?));
    thread.onIoCompletion(req);
}

fn dispatchRecvEvent(raw: ?*anyopaque, sub: *RecvSubscription, event: RecvEvent) void {
    const thread: *Thread = @ptrCast(@alignCast(raw.?));
    thread.onRecvEvent(sub, event);
}

fn dispatchAcceptEvent(raw: ?*anyopaque, sub: *AcceptSubscription, event: AcceptEvent) void {
    const thread: *Thread = @ptrCast(@alignCast(raw.?));
    thread.onAcceptEvent(sub, event);
}

fn dispatchSendEvent(raw: ?*anyopaque, op: *SendOperation, event: SendEvent) void {
    const thread: *Thread = @ptrCast(@alignCast(raw.?));
    thread.onSendEvent(op, event);
}

/// Runs on the retiring source worker. Choose another active worker as the
/// migration target, cancel its armed subscriptions, and mark them for
/// re-arming there. The pool reserved one migration count, and each
/// subscription that starts draining adds one more.
fn runMigrateCommand(pool: *ThreadPool, source: *Thread, ctx: ?*anyopaque) void {
    _ = ctx;
    if (!io_driver.capabilities().subscription_migration) {
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        return;
    }
    const target_index = pool.selectMigrationTarget(source.index) orelse {
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        return;
    };
    const target_io = pool.getThread(target_index).ioContext();
    const moved_recv = source.driver.migrateRecv(source.ioContext(), target_io) catch 0;
    const moved_accept = source.driver.migrateAccept(source.ioContext(), target_io) catch 0;
    const moved = moved_recv + moved_accept;
    if (moved == 0) {
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
    } else if (moved > 1) {
        _ = pool.migrations_pending.fetchAdd(@intCast(moved - 1), .acq_rel);
    }
}

/// Runs on the target worker after the source's migration terminal. Arm the
/// receive subscription on this worker's ring and release the migration
/// reservation. If the handle still has another op outstanding, hand the
/// subscription back to the source for a later migration attempt.
fn runArmRecvCommand(pool: *ThreadPool, target: *Thread, ctx: ?*anyopaque) void {
    const arm: *ArmRecvContext = @ptrCast(@alignCast(ctx.?));
    defer std.heap.page_allocator.destroy(arm);
    const sub = arm.sub;
    const target_io = target.ioContext();
    sub.lock();
    if (sub.cancel_requested.load(.acquire)) {
        sub.migrate_to = null;
        sub.state = .done;
        sub.owner = null;
        sub.group = null;
        sub.unlock();
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = error.Canceled } }, target_io);
        return;
    }
    sub.state = .idle;
    sub.group = null;
    // We publish the new owner before arming. A cancel that sees it forwards
    // to this worker, and the forwarded cancel is processed after the arm
    // command.
    sub.owner = target_io;
    sub.migrate_to = null;
    sub.unlock();
    if (comptime builtin.is_test) {
        if (test_hooks.arm_recv_busy.swap(false, .acq_rel)) {
            handleRecvArmError(pool, target_io, arm, sub, error.CompletionPortBusy);
            return;
        }
    }
    io_driver.startRecv(target_io, sub) catch |err| {
        handleRecvArmError(pool, target_io, arm, sub, @as(anyerror, err));
        return;
    };
    _ = pool.migrations_pending.fetchSub(1, .acq_rel);
}

fn handleRecvArmError(
    pool: *ThreadPool,
    target_io: io_request.IoContext,
    arm: *ArmRecvContext,
    sub: *RecvSubscription,
    err: anyerror,
) void {
    if (err == error.CompletionPortBusy) {
        sub.lock();
        if (sub.cancel_requested.load(.acquire)) {
            sub.migrate_to = null;
            sub.state = .done;
            sub.owner = null;
            sub.group = null;
            sub.unlock();
            _ = pool.migrations_pending.fetchSub(1, .acq_rel);
            sub.deliver(.{ .terminal = .{ .err = error.Canceled } }, target_io);
            return;
        }
        if (!pool.stopping.load(.acquire)) {
            const source = pool.getThread(arm.source_index);
            sub.state = .idle;
            sub.owner = source.ioContext();
            sub.group = null;
            sub.migrate_to = null;
            sub.unlock();
            if (postRearmRecvCommand(pool, arm.source_index, sub)) return;
        } else {
            sub.unlock();
        }
    }
    sub.lock();
    sub.state = .done;
    sub.owner = null;
    sub.group = null;
    sub.migrate_to = null;
    sub.unlock();
    _ = pool.migrations_pending.fetchSub(1, .acq_rel);
    sub.deliver(.{ .terminal = .{ .err = err } }, target_io);
}

/// Runs on the target worker after the source's migration terminal. Arm the
/// accept subscription on this worker's ring and release the migration
/// reservation. A busy listener returns to the source like a busy receive.
fn runArmAcceptCommand(pool: *ThreadPool, target: *Thread, ctx: ?*anyopaque) void {
    const arm: *ArmAcceptContext = @ptrCast(@alignCast(ctx.?));
    defer std.heap.page_allocator.destroy(arm);
    const sub = arm.sub;
    const target_io = target.ioContext();
    sub.lock();
    if (sub.cancel_requested.load(.acquire)) {
        sub.migrate_to = null;
        sub.state = .done;
        sub.owner = null;
        sub.unlock();
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = error.Canceled } }, target_io);
        return;
    }
    sub.state = .idle;
    // We publish the new owner before arming. A cancel that sees it forwards
    // to this worker, and the forwarded cancel is processed after the arm
    // command.
    sub.owner = target_io;
    sub.migrate_to = null;
    sub.unlock();
    if (comptime builtin.is_test) {
        if (test_hooks.arm_accept_busy.swap(false, .acq_rel)) {
            handleAcceptArmError(pool, target_io, arm, sub, error.CompletionPortBusy);
            return;
        }
    }
    io_driver.startAccept(target_io, sub) catch |err| {
        handleAcceptArmError(pool, target_io, arm, sub, @as(anyerror, err));
        return;
    };
    _ = pool.migrations_pending.fetchSub(1, .acq_rel);
}

fn handleAcceptArmError(
    pool: *ThreadPool,
    target_io: io_request.IoContext,
    arm: *ArmAcceptContext,
    sub: *AcceptSubscription,
    err: anyerror,
) void {
    if (err == error.CompletionPortBusy) {
        sub.lock();
        if (sub.cancel_requested.load(.acquire)) {
            sub.migrate_to = null;
            sub.state = .done;
            sub.owner = null;
            sub.unlock();
            _ = pool.migrations_pending.fetchSub(1, .acq_rel);
            sub.deliver(.{ .terminal = .{ .err = error.Canceled } }, target_io);
            return;
        }
        if (!pool.stopping.load(.acquire)) {
            const source = pool.getThread(arm.source_index);
            sub.state = .idle;
            sub.owner = source.ioContext();
            sub.migrate_to = null;
            sub.unlock();
            if (postRearmAcceptCommand(pool, arm.source_index, sub)) return;
        } else {
            sub.unlock();
        }
    }
    sub.lock();
    sub.state = .done;
    sub.owner = null;
    sub.migrate_to = null;
    sub.unlock();
    _ = pool.migrations_pending.fetchSub(1, .acq_rel);
    sub.deliver(.{ .terminal = .{ .err = err } }, target_io);
}

fn postRearmRecvCommand(pool: *ThreadPool, source_index: u16, sub: *RecvSubscription) bool {
    const command = std.heap.page_allocator.create(ThreadCommand) catch return false;
    command.* = .{ .func = runRearmRecvCommand, .ctx = sub };
    pool.postCommand(source_index, command);
    return true;
}

fn postRearmAcceptCommand(pool: *ThreadPool, source_index: u16, sub: *AcceptSubscription) bool {
    const command = std.heap.page_allocator.create(ThreadCommand) catch return false;
    command.* = .{ .func = runRearmAcceptCommand, .ctx = sub };
    pool.postCommand(source_index, command);
    return true;
}

/// Runs on the source worker when the target arm found the handle busy. The
/// subscription never armed on the target, so re-arm it here, and a later
/// monitor pass tries the migration again.
fn runRearmRecvCommand(pool: *ThreadPool, source: *Thread, ctx: ?*anyopaque) void {
    const sub: *RecvSubscription = @ptrCast(@alignCast(ctx.?));
    const source_io = source.ioContext();
    sub.lock();
    if (sub.cancel_requested.load(.acquire)) {
        sub.migrate_to = null;
        sub.state = .done;
        sub.owner = null;
        sub.group = null;
        sub.unlock();
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = error.Canceled } }, source_io);
        return;
    }
    sub.state = .idle;
    sub.group = null;
    sub.owner = source_io;
    sub.migrate_to = null;
    sub.unlock();
    io_driver.startRecv(source_io, sub) catch |err| {
        sub.lock();
        sub.state = .done;
        sub.owner = null;
        sub.group = null;
        sub.migrate_to = null;
        sub.unlock();
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = err } }, source_io);
        return;
    };
    _ = pool.migrations_pending.fetchSub(1, .acq_rel);
}

fn runRearmAcceptCommand(pool: *ThreadPool, source: *Thread, ctx: ?*anyopaque) void {
    const sub: *AcceptSubscription = @ptrCast(@alignCast(ctx.?));
    const source_io = source.ioContext();
    sub.lock();
    if (sub.cancel_requested.load(.acquire)) {
        sub.migrate_to = null;
        sub.state = .done;
        sub.owner = null;
        sub.unlock();
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = error.Canceled } }, source_io);
        return;
    }
    sub.state = .idle;
    sub.owner = source_io;
    sub.migrate_to = null;
    sub.unlock();
    io_driver.startAccept(source_io, sub) catch |err| {
        sub.lock();
        sub.state = .done;
        sub.owner = null;
        sub.migrate_to = null;
        sub.unlock();
        _ = pool.migrations_pending.fetchSub(1, .acq_rel);
        sub.deliver(.{ .terminal = .{ .err = err } }, source_io);
        return;
    };
    _ = pool.migrations_pending.fetchSub(1, .acq_rel);
}

fn runIoContinuation(ctx: *anyopaque, thread: *Thread) void {
    const req: *io_request.Request = @ptrCast(@alignCast(ctx));
    req.continuation.call(req, thread.ioContext());
}

pub const AISF = bitpack struct(u64) {
    submitter_active_limit: u16,
    identity: u16,
    spread: u16,
    frustration: u16,

    pub fn init(identity: u16, spread: u16) AISF {
        return .{
            .submitter_active_limit = 0,
            .identity = identity,
            .spread = @max(spread, 1),
            .frustration = 0,
        };
    }

    fn atomic(self: *AISF) *std.atomic.Value(AISF) {
        return @ptrCast(self);
    }

    fn atomicConst(self: *const AISF) *const std.atomic.Value(AISF) {
        return @ptrCast(self);
    }

    pub fn snapshot(self: *const AISF) AISF {
        return self.atomicConst().load(.acquire);
    }

    pub fn set(self: *AISF, value: AISF) void {
        self.atomic().store(value, .release);
    }
};

const PhysIdentity = bitpack struct(u48) {
    const NO_TWIN = 0xFFFF;
    thread: u16,
    cluster: u16,
    _twin: u16 = NO_TWIN,

    pub fn getTwin(self: PhysIdentity) ?u16 {
        return if (self._twin != NO_TWIN) self._twin else null;
    }
};

const Indirector = bitpack struct(u64) {
    phys: PhysIdentity,
    redirection: u16,

    fn atomic(self: *Indirector) *std.atomic.Value(Indirector) {
        return @ptrCast(self);
    }

    fn snapshot(self: *const Indirector) Indirector {
        return @as(*const std.atomic.Value(Indirector), @ptrCast(self)).load(.acquire);
    }

    fn setRedirection(self: *Indirector, target: u16) void {
        var current = self.snapshot();
        while (true) {
            if (current.redirection == target) return;
            var next = current;
            next.redirection = target;
            current = self.atomic().cmpxchgWeak(current, next, .acq_rel, .acquire) orelse return;
        }
    }
};

const Cluster = struct {
    first: u16,
    count: u16,
};

const SortTopology = struct {
    count: u16,
};

const ActiveState = bitpack struct(u64) {
    limit: u16,
    min: u16,
    max: u16,
    _reserved: u16 = 0,
};

allocator: std.mem.Allocator,
io: std.Io,
options: Options,
topology: cpu.Topology,
topology_map: SortTopology,
thread_count: u16,
active: PaddedAtomic(ActiveState, true),
stopping: std.atomic.Value(bool),

last_scale_ns: PaddedAtomic(u64, true),
sidecar: ?*io_sidecar.Sidecar = null,
buffers: ?*io_buffer_pool.Pool = null,
/// Subscriptions currently draining for migration. Shrink waits for these to
/// finish, so a target worker stays active until it has armed the new request.
migrations_pending: std.atomic.Value(u32) = .init(0),

threadlocal var tls_worker: ?*Thread = null;

fn nowNs(io: std.Io) u64 {
    const timestamp = std.Io.Clock.awake.now(io);
    if (timestamp.nanoseconds <= 0) return 0;
    return @intCast(timestamp.nanoseconds);
}

fn indirectorOffset() usize {
    return std.mem.alignForward(usize, @sizeOf(ThreadPool), @alignOf(Indirector));
}

fn clusterOffset(real_max_threads: u16) usize {
    const end = indirectorOffset() + @sizeOf(Indirector) * @as(usize, real_max_threads);
    return std.mem.alignForward(usize, end, @alignOf(Cluster));
}

fn threadOffset(real_max_threads: u16) usize {
    const end = clusterOffset(real_max_threads) + @sizeOf(Cluster) * @as(usize, real_max_threads);
    return std.mem.alignForward(usize, end, Thread.alignOf());
}

fn storageSize(options: *const Options, real_max_threads: u16, committed_threads: u16) usize {
    const stride = Thread.sizeOf(options.queue_capacity);
    const end = threadOffset(real_max_threads) + stride * @as(usize, committed_threads);
    return std.mem.alignForward(usize, end, std.heap.pageSize());
}

pub fn sizeOf(options: *const Options, real_max_threads: u16, configured_threads: u16) usize {
    return storageSize(options, real_max_threads, configured_threads);
}

const ClusterSummary = struct {
    numa: u16,
    die: u16,
    hardware_id: u16,
    first: u16,
    count: u16,
    best_capacity: u16,
};

const LocalityOrder = struct {
    mode: Mode,
    smt_packing: SmtPacking,
};

fn localityLessThan(order: LocalityOrder, lhs: cpu.PhysThreadId, rhs: cpu.PhysThreadId) bool {
    if (lhs.numa != rhs.numa) return lhs.numa < rhs.numa;
    if (lhs.die != rhs.die) return lhs.die < rhs.die;
    if (lhs.cluster != rhs.cluster) return lhs.cluster < rhs.cluster;
    const lhs_capacity = capacityOf(lhs);
    const rhs_capacity = capacityOf(rhs);
    if (lhs_capacity != rhs_capacity) {
        return if (order.mode == .efficiency_first) lhs_capacity < rhs_capacity else lhs_capacity > rhs_capacity;
    }
    if (order.smt_packing == .interlaced) {
        if (lhs.core != rhs.core) return lhs.core < rhs.core;
        return lhs.thread < rhs.thread;
    }
    if (lhs.thread != rhs.thread) return lhs.thread < rhs.thread;
    return lhs.core < rhs.core;
}

fn clusterLessThan(mode: Mode, lhs: ClusterSummary, rhs: ClusterSummary) bool {
    if (lhs.best_capacity != rhs.best_capacity) {
        return if (mode == .efficiency_first) lhs.best_capacity < rhs.best_capacity else lhs.best_capacity > rhs.best_capacity;
    }
    if (lhs.numa != rhs.numa) return lhs.numa < rhs.numa;
    if (lhs.die != rhs.die) return lhs.die < rhs.die;
    return lhs.hardware_id < rhs.hardware_id;
}

fn sortTopology(allocator: std.mem.Allocator, threads: []cpu.PhysThreadId, mode: Mode, smt_packing: SmtPacking) !void {
    if (threads.len == 0) return;
    std.mem.sort(cpu.PhysThreadId, threads, LocalityOrder{
        .mode = mode,
        .smt_packing = smt_packing,
    }, localityLessThan);

    const summaries = try allocator.alloc(ClusterSummary, threads.len);
    defer allocator.free(summaries);
    var summary_count: usize = 0;
    var index: usize = 0;
    while (index < threads.len) {
        const first = index;
        const physical = threads[index];
        var best_capacity: u16 = 0;
        while (index < threads.len and sameCluster(physical, threads[index])) : (index += 1) {
            best_capacity = @max(best_capacity, capacityOf(threads[index]));
        }
        summaries[summary_count] = .{
            .numa = physical.numa,
            .die = physical.die,
            .hardware_id = physical.cluster,
            .first = @intCast(first),
            .count = @intCast(index - first),
            .best_capacity = best_capacity,
        };
        summary_count += 1;
    }

    std.mem.sort(ClusterSummary, summaries[0..summary_count], mode, clusterLessThan);

    const copy = try allocator.dupe(cpu.PhysThreadId, threads);
    defer allocator.free(copy);
    var destination: usize = 0;
    for (summaries[0..summary_count]) |summary| {
        const first: usize = summary.first;
        const count: usize = summary.count;
        @memcpy(
            threads[destination..][0..count],
            copy[first..][0..count],
        );
        destination += count;
    }
    std.debug.assert(destination == threads.len);
}

pub fn init(allocator: std.mem.Allocator, io: std.Io, options: *const Options) !*ThreadPool {
    options.validate();

    var topology = try cpu.Topology.init(allocator, io);
    errdefer topology.deinit();
    try topology.load();
    if (topology.count() == 0) return error.NoThreads;
    const real_max_threads: u16 = @intCast(topology.count());

    try sortTopology(allocator, topology.threads, options.mode, options.smt_packing);

    const thread_count: u16 = @min(options.max_threads, real_max_threads);
    const initial_active: u16 = @min(options.init_threads, thread_count);
    const pool_size = sizeOf(options, real_max_threads, thread_count);
    const storage = try std.heap.page_allocator.alignedAlloc(
        u8,
        std.mem.Alignment.fromByteUnits(Thread.alignOf()),
        pool_size,
    );
    errdefer std.heap.page_allocator.free(storage);

    const self: *ThreadPool = @ptrCast(storage.ptr);
    self.* = .{
        .allocator = allocator,
        .io = io,
        .options = options.*,
        .topology = topology,
        .topology_map = .{ .count = 0 },
        .thread_count = thread_count,
        .active = .init(.{
            .limit = initial_active,
            .min = 1,
            .max = thread_count,
        }),
        .stopping = .init(false),
        .last_scale_ns = .init(nowNs(io)),
    };

    if (io_driver.needsSidecar()) {
        self.sidecar = try io_sidecar.Sidecar.init(allocator, 4);
    }
    errdefer if (self.sidecar) |sidecar| sidecar.deinit();
    if (io_driver.capabilities().pbuf_ring) {
        const tier_configs: []const io_buffer_pool.TierConfig = if (options.buffer_tiers) |tiers|
            tiers
        else
            &io_buffer_pool.default_configs;
        self.buffers = try io_buffer_pool.Pool.init(allocator, tier_configs);
    }
    errdefer if (self.buffers) |buffers| buffers.deinit();

    var spawned: u16 = 0;
    errdefer {
        self.stopping.store(true, .release);
        for (0..spawned) |i| {
            const thread = self.getThread(@intCast(i));
            thread.wake();
            if (thread.internal) |handle| handle.join();
        }
    }

    self.buildTopologyMap();
    for (0..thread_count) |i| self.initThread(@intCast(i));
    self.refreshRedirections(initial_active);

    // We build the slots and redirections before starting the workers.
    for (0..thread_count) |i| {
        try self.startThread(@intCast(i));
        spawned += 1;
    }

    // We create each backend on its worker thread, so we wait for every worker
    // to report success before returning a usable pool.
    for (0..thread_count) |i| {
        const thread = self.getThread(@intCast(i));
        while (!thread.startup_done.load(.acquire)) {
            std.Thread.yield() catch {};
        }
        if (thread.startup_error) |err| return err;
    }
    return self;
}

pub fn deinit(self: *ThreadPool) void {
    self.stopping.store(true, .release);
    for (0..self.thread_count) |i| {
        const thread = self.getThread(@intCast(i));
        thread.wake();
        if (thread.internal) |handle| handle.join();
        thread.internal = null;
    }

    if (self.buffers) |buffers| buffers.deinit();
    if (self.sidecar) |sidecar| sidecar.deinit();

    const real_max_threads = self.getRealMaxThreads();
    const pool_size = sizeOf(&self.options, real_max_threads, self.thread_count);
    const ptr = @intFromPtr(self);
    self.topology.deinit();
    const bytes: [*]u8 = @ptrFromInt(ptr);
    std.heap.page_allocator.free(bytes[0..pool_size]);
}

fn capacityOf(thread: cpu.PhysThreadId) u16 {
    return if (thread.capacity == 0) 1024 else thread.capacity;
}

fn capacityInverse(capacity: u16) u32 {
    return (@as(u32, 1024) << 16) / capacity;
}

fn effectiveLoad(load: u64, inv_capacity: u32) u32 {
    const scaled = (load * inv_capacity) >> 16;
    return @intCast(@min(scaled, std.math.maxInt(u32)));
}

fn averageActiveCapacity(self: *const ThreadPool, limit: u16) u64 {
    var total: u64 = 0;
    for (0..limit) |i| total += capacityOf(self.topology.threads[@intCast(i)]);
    return @max(1, total / limit);
}

fn sameCluster(lhs: cpu.PhysThreadId, rhs: cpu.PhysThreadId) bool {
    return lhs.numa == rhs.numa and lhs.die == rhs.die and lhs.cluster == rhs.cluster;
}

fn buildTopologyMap(self: *ThreadPool) void {
    var cluster_count: u16 = 0;
    var i: u16 = 0;
    while (i < self.getRealMaxThreads()) {
        const first = i;
        const physical = self.topology.threads[i];
        while (i < self.getRealMaxThreads() and sameCluster(physical, self.topology.threads[i])) : (i += 1) {}
        const cluster = self.getCluster(cluster_count);
        cluster.* = .{
            .first = first,
            .count = i - first,
        };
        cluster_count += 1;
    }
    self.topology_map.count = cluster_count;
}

fn findCluster(self: *const ThreadPool, thread_index: u16) u16 {
    for (0..self.topology_map.count) |i| {
        const cluster = self.getCluster(@intCast(i));
        if (thread_index >= cluster.first and thread_index < cluster.first + cluster.count) return @intCast(i);
    }
    unreachable;
}

fn initThread(self: *ThreadPool, index: u16) void {
    std.debug.assert(index < self.thread_count);
    const physical = self.topology.threads[index];
    const cluster_index = self.findCluster(index);
    var twin: u16 = PhysIdentity.NO_TWIN;

    // Sorting may split twins, so search the whole configured list.
    for (self.topology.threads[0..self.thread_count], 0..) |candidate, candidate_i| {
        if (candidate_i == index) continue;
        if (candidate.numa == physical.numa and
            candidate.die == physical.die and
            candidate.cluster == physical.cluster and
            candidate.core == physical.core)
        {
            twin = @intCast(candidate_i);
            break;
        }
    }

    self.getIndirector(index).* = .{
        .phys = .{
            .thread = index - self.getCluster(cluster_index).first,
            .cluster = cluster_index,
            ._twin = twin,
        },
        .redirection = index,
    };

    const capacity = capacityOf(physical);
    const core_capacity = if (twin == PhysIdentity.NO_TWIN)
        capacity
    else
        @max(capacity, capacityOf(self.topology.threads[twin]));
    const headroom_capacity: u16 = if (twin == PhysIdentity.NO_TWIN or physical.thread == 0)
        core_capacity
    else
        @intCast((@as(u32, core_capacity) * self.options.smt_headroom_percent) / 100);

    const thread = self.getThread(index);
    thread.* = .{
        .internal = null,
        .pool = self,
        .index = index,
        .cluster = cluster_index,
        .inv_capacity = capacityInverse(capacity),
        .headroom_capacity = headroom_capacity,
        .load = .init(.{ .immediate = 0, .unorm_ema = 0 }),
        .last_activity_ns = .init(nowNs(self.io)),
    };
    _ = Queue.initAtPtr(
        @intFromPtr(thread) + Thread.queueOffset(),
        self.options.queue_capacity,
    );
}

fn startThread(self: *ThreadPool, index: u16) !void {
    const thread = self.getThread(index);
    std.debug.assert(thread.internal == null);
    thread.internal = try std.Thread.spawn(.{
        .stack_size = self.options.stack_size,
        .allocator = self.allocator,
    }, Thread.run, .{thread});
}

fn getIndirector(self: *ThreadPool, index: u16) *Indirector {
    std.debug.assert(index < self.getRealMaxThreads());
    return @ptrFromInt(indirectorOffset() + @intFromPtr(self) + @sizeOf(Indirector) * @as(usize, index));
}

fn getIndirectorConst(self: *const ThreadPool, index: u16) *const Indirector {
    std.debug.assert(index < self.getRealMaxThreads());
    return @ptrFromInt(indirectorOffset() + @intFromPtr(self) + @sizeOf(Indirector) * @as(usize, index));
}

fn getCluster(self: *const ThreadPool, index: u16) *Cluster {
    std.debug.assert(index < self.getRealMaxThreads());
    return @ptrFromInt(clusterOffset(self.getRealMaxThreads()) + @intFromPtr(self) + @sizeOf(Cluster) * @as(usize, index));
}

pub fn getThread(self: *const ThreadPool, index: u16) *Thread {
    std.debug.assert(index < self.thread_count);
    const address = @intFromPtr(self) + threadOffset(self.getRealMaxThreads()) + Thread.sizeOf(self.options.queue_capacity) * @as(usize, index);
    return @ptrFromInt(address);
}

fn getRealMaxThreads(self: *const ThreadPool) u16 {
    return @intCast(self.topology.threads.len);
}

pub fn activeThreads(self: *const ThreadPool) u16 {
    return self.active.value.load(.acquire).limit;
}

pub fn setActiveLimit(self: *ThreadPool, requested: u16) void {
    const limit = @max(1, @min(requested, self.thread_count));
    self.setActiveLimitBounds(limit, limit);
}

pub fn setActiveLimitBounds(self: *ThreadPool, requested_min: u16, requested_max: u16) void {
    std.debug.assert(requested_min <= requested_max);
    const max = @max(1, @min(requested_max, self.thread_count));
    const min = @max(1, @min(requested_min, max));
    self.updateActiveBounds(min, max);
}

pub fn enableAutoLimit(self: *ThreadPool) void {
    self.updateActiveBounds(1, self.thread_count);
}

fn updateActiveBounds(self: *ThreadPool, min: u16, max: u16) void {
    var current = self.active.value.load(.acquire);
    while (true) {
        const requested = @max(min, @min(current.limit, max));
        // We do not retire a worker that still owns inline event streams.
        // Standing subscriptions are migrated by the monitor where supported.
        // IOCP defers a handle that has other outstanding work, so its
        // subscription keeps the worker active until a later attempt. Sends
        // finish on their own. The limit may sit above `max` until those
        // workers clear.
        var limit = requested;
        if (limit < current.limit) {
            var index = current.limit;
            while (index > limit) : (index -= 1) {
                if (workerHasLiveEvents(self, index - 1)) {
                    limit = index;
                    break;
                }
            }
        }
        // We do not retire any worker while a standing subscription is being
        // handed to a target. The target may not have armed yet, so its current
        // event count cannot protect it.
        if (limit < current.limit and self.migrations_pending.load(.acquire) != 0) {
            limit = current.limit;
        }
        if (current.min == min and current.max == max and current.limit == limit) return;

        var next = current;
        next.min = min;
        next.max = max;
        next.limit = limit;
        current = self.active.value.cmpxchgWeak(current, next, .acq_rel, .acquire) orelse {
            self.noteScaleChange();
            self.wakeMonitor(limit);
            self.refreshRedirections(limit);
            return;
        };
    }
}

fn workerHasLiveEvents(self: *const ThreadPool, index: u16) bool {
    const thread = self.getThread(index);
    return thread.driver.recvSubscriptionCount() != 0 or
        thread.driver.acceptSubscriptionCount() != 0 or
        thread.driver.sendOperationCount() != 0;
}

fn growActiveLimit(self: *ThreadPool, requested: u16, allow_cluster_boundary: bool) void {
    var current = self.active.value.load(.acquire);
    while (current.limit < current.max) {
        const limit = @min(requested, current.max);
        if (limit <= current.limit) return;
        if (!allow_cluster_boundary and self.startsCluster(current.limit)) return;

        var next = current;
        next.limit = limit;
        current = self.active.value.cmpxchgWeak(current, next, .acq_rel, .acquire) orelse {
            self.noteScaleChange();
            self.wakeMonitor(limit);
            self.refreshRedirections(limit);
            return;
        };
    }
}

fn sleepOne(self: *ThreadPool, observed: ActiveState) bool {
    std.debug.assert(observed.limit > observed.min);
    var next = observed;
    next.limit -= 1;
    const result = self.active.value.cmpxchgWeak(observed, next, .acq_rel, .acquire);
    if (result != null) return false;
    self.noteScaleChange();
    self.resetRetiredEma(next.limit, observed.limit);
    self.refreshRedirections(next.limit);
    return true;
}

fn resetThreadEma(self: *ThreadPool, index: u16) void {
    const counter = &self.getThread(index).load;
    var current = counter.value.load(.monotonic);
    while (current.unorm_ema != 0) {
        var next = current;
        next.unorm_ema = 0;
        current = counter.value.cmpxchgWeak(current, next, .release, .monotonic) orelse return;
    }
}

fn resetRetiredEma(self: *ThreadPool, first: u16, end: u16) void {
    // Shrink only starts when immediate load is zero.
    for (first..end) |i| self.resetThreadEma(@intCast(i));
}

fn noteScaleChange(self: *ThreadPool) void {
    self.last_scale_ns.value.store(nowNs(self.io), .release);
}

fn wakeMonitor(self: *ThreadPool, limit: u16) void {
    if (limit > 1) self.getThread(0).wake();
}

fn shrinkMonitorActive(self: *const ThreadPool) bool {
    const state = self.active.value.load(.acquire);
    return state.limit > state.min;
}

fn maybeShrink(self: *ThreadPool) void {
    if (self.stopping.load(.acquire)) return;
    // A migration reservation covers both the source drain and the target arm.
    // We wait for it before retiring another worker, especially the target.
    if (self.migrations_pending.load(.acquire) != 0) return;
    const state = self.active.value.load(.acquire);
    if (state.limit <= state.min) return;
    const limit = state.limit;

    const timestamp = nowNs(self.io);
    var demand_capacity: u128 = 0;
    var last_activity: u64 = 0;

    for (0..limit) |i| {
        const index: u16 = @intCast(i);
        const thread = self.getThread(index);
        const load = thread.loadSnapshot();
        if (load.immediate != 0) return;
        demand_capacity += @as(u128, load.unorm_ema) * capacityOf(self.topology.threads[index]);
        last_activity = @max(
            last_activity,
            thread.last_activity_ns.value.load(.acquire),
        );
    }

    if (last_activity == 0) last_activity = timestamp;
    const idle_ns = timestamp -| last_activity;
    if (idle_ns < self.options.shrink_after_ns) return;

    const last_scale = self.last_scale_ns.value.load(.acquire);
    if (timestamp -| last_scale < self.options.shrink_cooldown_ns) return;

    const half_lives = idle_ns / self.options.ema_half_life_ns;
    const decayed_capacity = if (half_lives >= 127)
        0
    else
        demand_capacity >> @as(u7, @intCast(half_lives));

    const required_capacity: u128 = (decayed_capacity +
        (self.options.max_load_per_thread - 1)) / self.options.max_load_per_thread;
    var remaining_capacity: u128 = 0;
    // The active prefix is performance ordered.
    for (0..limit - 1) |i| {
        remaining_capacity += self.getThread(@intCast(i)).headroom_capacity;
    }

    const trailing = self.getCluster(self.findCluster(limit - 1));
    const occupancy = self.activeCount(trailing, limit);
    const domain_size = self.configuredCount(trailing);
    // Domain headroom is 2x at full occupancy and 1x at the last thread.
    if (domain_size > 1 and occupancy > 1) {
        const lhs = remaining_capacity * (@as(u128, domain_size) - 1);
        const rhs = required_capacity * (@as(u128, domain_size) + occupancy - 2);
        if (lhs < rhs) return;
    } else if (remaining_capacity < required_capacity) {
        return;
    }

    // We never retire a worker that still owns inline event streams. Sends are
    // finite and simply delay the shrink. Standing receive and accept
    // subscriptions drain and move to another active worker when the backend
    // supports it, and the shrink waits until the migration is armed there. On
    // IOCP a handle with other outstanding work stays on its worker, and the
    // migration retries on a later monitor pass.
    const guard_index = limit - 1;
    const guard = self.getThread(guard_index);
    if (guard.driver.recvSubscriptionCount() != 0 or
        guard.driver.acceptSubscriptionCount() != 0)
    {
        if (io_driver.capabilities().subscription_migration and
            self.migrations_pending.load(.acquire) == 0)
        {
            const command = std.heap.page_allocator.create(ThreadCommand) catch return;
            command.* = .{ .func = runMigrateCommand };
            _ = self.migrations_pending.fetchAdd(1, .acq_rel);
            self.postCommand(guard_index, command);
        }
        return;
    }
    if (guard.driver.sendOperationCount() != 0) return;

    _ = self.sleepOne(state);
}

/// Pick another active worker for a standing subscription. Least immediate
/// load wins, and ties go to the higher index so monitor worker 0 is not the
/// default destination.
fn selectMigrationTarget(self: *const ThreadPool, source_index: u16) ?u16 {
    const limit = self.active.value.load(.acquire).limit;
    var best: ?u16 = null;
    var best_score: u64 = std.math.maxInt(u64);
    var index: u16 = 0;
    while (index < limit) : (index += 1) {
        if (index == source_index) continue;
        const load = self.getThread(index).loadSnapshot();
        const score = (@as(u64, load.immediate) << 32) | load.unorm_ema;
        if (best == null or score <= best_score) {
            best = index;
            best_score = score;
        }
    }
    return best;
}

fn postCommand(self: *ThreadPool, index: u16, command: *ThreadCommand) void {
    const thread = self.getThread(index);
    var head = thread.commands.load(.acquire);
    while (true) {
        command.next = head;
        head = thread.commands.cmpxchgWeak(head, command, .acq_rel, .acquire) orelse break;
    }
    thread.wake();
}

fn redirectTargetFor(self: *const ThreadPool, index: u16, limit: u16) u16 {
    const indirector = self.getIndirectorConst(index).snapshot();
    if (indirector.phys.getTwin()) |twin| {
        if (twin < limit) return twin;
    }

    const cluster = self.getCluster(indirector.phys.cluster);
    const active = self.activeCount(cluster, limit);
    if (active != 0) {
        return cluster.first + indirector.phys.thread % active;
    }

    // An inactive cluster spreads over the active prefix.
    return index % limit;
}

fn refreshRedirections(self: *ThreadPool, limit: u16) void {
    for (0..self.thread_count) |i| {
        const index: u16 = @intCast(i);
        const target = if (index < limit) index else self.redirectTargetFor(index, limit);
        self.getIndirector(index).setRedirection(target);
    }
}

pub fn targetThread(self: *const ThreadPool, index: u16) u16 {
    std.debug.assert(index < self.thread_count);
    const limit = self.active.value.load(.acquire).limit;
    if (index < limit) return index;

    const redirect = self.getIndirectorConst(index).snapshot().redirection;
    if (redirect < limit and redirect != index) return redirect;
    return self.redirectTargetFor(index, limit);
}

fn activeClusterCount(self: *const ThreadPool, limit: u16) u16 {
    for (0..self.topology_map.count) |i| {
        if (self.getCluster(@intCast(i)).first >= limit) return @intCast(i);
    }
    return self.topology_map.count;
}

fn activeCount(self: *const ThreadPool, cluster: *const Cluster, limit: u16) u16 {
    _ = self;
    if (cluster.first >= limit) return 0;
    return @min(cluster.count, limit - cluster.first);
}

fn configuredCount(self: *const ThreadPool, cluster: *const Cluster) u16 {
    const end = @min(@as(u32, cluster.first) + cluster.count, self.thread_count);
    return @intCast(end - cluster.first);
}

fn startsCluster(self: *const ThreadPool, index: u16) bool {
    const cluster = self.getCluster(self.findCluster(index));
    return cluster.first == index;
}

fn primaryCluster(self: *const ThreadPool, identity: u16, limit: u16) u16 {
    const count = self.activeClusterCount(limit);
    var best: u16 = 0;
    var best_weight: u32 = 0;
    for (0..count) |i| {
        const cluster_index: u16 = @intCast(i);
        const weight = clusterMix(identity, cluster_index);
        if (i == 0 or weight > best_weight) {
            best = cluster_index;
            best_weight = weight;
        }
    }
    return best;
}

fn mix(value: u64) u32 {
    var x = value +% 0x9E3779B97F4A7C15;
    x = (x ^ (x >> 30)) *% 0xBF58476D1CE4E5B9;
    x = (x ^ (x >> 27)) *% 0x94D049BB133111EB;
    x = x ^ (x >> 31);
    return @truncate(x >> 32);
}

fn clusterMix(identity: u16, cluster_index: u16) u32 {
    return mix(@as(u64, identity) ^ (@as(u64, cluster_index) << 32));
}

const PushReport = struct { accepted: usize, threads_used: u16 };
const PushContext = struct {
    thread: *Thread,
    jobs: QueueExternalImmutableJobs,
};

fn sliceJobs(jobs: Jobs, first: usize) Jobs {
    return .{ .workload = jobs.workload[first..], .load = jobs.load[first..] };
}

fn prefixJobs(jobs: Jobs, count: usize) Jobs {
    return .{ .workload = jobs.workload[0..count], .load = jobs.load[0..count] };
}

fn totalLoad(loads: []const u16) u32 {
    var total: u32 = 0;
    for (loads) |load| total +|= load;
    return total;
}

fn affordableCount(loads: []const u16, budget: u32, inv_capacity: u32) usize {
    var raw_total: u64 = 0;
    for (loads, 0..) |load, i| {
        raw_total += load;
        if (effectiveLoad(raw_total, inv_capacity) > budget) return i;
    }
    return loads.len;
}

fn rejectedLoadAllowsBoundary(self: *const ThreadPool, limit: u16, jobs: Jobs, accepted: usize) bool {
    if (accepted == 0) return true;
    if (accepted >= jobs.workload.len) return false;
    const average_capacity = self.averageActiveCapacity(limit);
    const rejected_load = (@as(u64, totalLoad(jobs.load[accepted..])) * 1024) / average_capacity;
    return rejected_load >= self.options.max_load_per_thread;
}

fn loadOfViews(loads: View(u16)) u32 {
    return totalLoad(loads.first) +| totalLoad(loads.second);
}

fn copyIntoViews(comptime T: type, source: []const T, destination: View(T)) void {
    const count = destination.first.len + destination.second.len;
    const claimed_source = source[0..count];
    @memcpy(destination.first, claimed_source[0..destination.first.len]);
    @memcpy(destination.second, claimed_source[destination.first.len..]);
}

fn publish(ctx: PushContext, internal: QueueInternalJobs) void {
    copyIntoViews(Workload, ctx.jobs.workload, internal.workload);
    copyIntoViews(u16, ctx.jobs.load, internal.load);
    const amount = effectiveLoad(loadOfViews(internal.load), ctx.thread.inv_capacity);
    addLoad(&ctx.thread.load, amount);
}

fn addLoad(counter: *PaddedAtomic(Load, true), amount: u32) void {
    var current = counter.value.load(.monotonic);
    while (true) {
        const next: Load = .{
            .immediate = current.immediate +| amount,
            .unorm_ema = current.unorm_ema,
        };
        current = counter.value.cmpxchgWeak(current, next, .release, .monotonic) orelse return;
    }
}

fn completeLoad(self: *ThreadPool, thread: *Thread, amount: u32) void {
    subtractAndSample(self, &thread.load, amount);
}

fn subtractAndSample(self: *const ThreadPool, counter: *PaddedAtomic(Load, true), amount: u32) void {
    var current = counter.value.load(.monotonic);
    while (true) {
        const ema = current.unorm_ema - (current.unorm_ema >> self.options.ema_shift) + (amount >> self.options.ema_shift);
        const next: Load = .{
            .immediate = current.immediate -| amount,
            .unorm_ema = ema,
        };
        current = counter.value.cmpxchgWeak(current, next, .release, .monotonic) orelse return;
    }
}

fn pushOne(self: *ThreadPool, index: u16, jobs: Jobs) usize {
    std.debug.assert(jobs.workload.len == jobs.load.len);
    if (jobs.workload.len == 0) return 0;

    const target = self.targetThread(index);
    const thread = self.getThread(target);
    const current_load = thread.load.value.load(.acquire).immediate;
    const budget = self.options.max_load_per_thread -| current_load;

    var admitted = affordableCount(jobs.load, budget, thread.inv_capacity);
    if (admitted == 0) {
        if (current_load != 0) return 0;
        admitted = 1;
    }

    const admitted_jobs = prefixJobs(jobs, admitted);
    const ctx: PushContext = .{
        .thread = thread,
        .jobs = .{ .workload = admitted_jobs.workload, .load = admitted_jobs.load },
    };
    const accepted = thread.getQueue().produceSome(admitted, ctx, void, publish);
    if (accepted != 0) thread.wake();
    return @intCast(accepted);
}

fn pushCluster(self: *ThreadPool, cluster_index: u16, identity: u16, jobs: Jobs, max_targets: u16, limit: u16) PushReport {
    const cluster = self.getCluster(cluster_index);
    const candidates = @min(self.activeCount(cluster, limit), max_targets);
    if (candidates == 0 or jobs.workload.len == 0) return .{ .accepted = 0, .threads_used = 0 };

    const start = clusterMix(identity, cluster_index) % candidates;
    var accepted: usize = 0;
    var used: u16 = 0;
    var remaining_targets = candidates;

    for (0..candidates) |ordinal| {
        if (accepted == jobs.workload.len) break;
        const local_index: u16 = @intCast((start + @as(u32, @intCast(ordinal))) % candidates);
        const thread_index = cluster.first + local_index;
        const share = (jobs.workload.len - accepted + remaining_targets - 1) / remaining_targets;
        const chunk = prefixJobs(sliceJobs(jobs, accepted), share);
        const consumed = self.pushOne(thread_index, chunk);
        if (consumed != 0) {
            accepted += consumed;
            used += 1;
        }
        remaining_targets -= 1;
    }
    return .{ .accepted = accepted, .threads_used = used };
}

pub fn submitLocalized(self: *ThreadPool, hint: *AISF, jobs: Jobs) usize {
    std.debug.assert(jobs.workload.len == jobs.load.len);
    if (jobs.workload.len == 0) return 0;

    const initial = hint.snapshot();
    const limit = self.active.value.load(.acquire).limit;
    if (limit == 0) return 0;

    const cluster_count = self.activeClusterCount(limit);
    const primary = self.primaryCluster(initial.identity, limit);
    const primary_active = self.activeCount(self.getCluster(primary), limit);
    var accepted: usize = 0;
    var used: u16 = 0;
    var targets: u16 = @min(@max(initial.spread, 1), limit);

    for (0..cluster_count) |ordinal| {
        if (accepted == jobs.workload.len or targets == 0) break;
        const cluster_index = (primary + @as(u16, @intCast(ordinal))) % cluster_count;
        const cluster_targets = @min(targets, self.activeCount(self.getCluster(cluster_index), limit));
        const report = self.pushCluster(cluster_index, initial.identity +% @as(u16, @intCast(ordinal)), sliceJobs(jobs, accepted), cluster_targets, limit);
        accepted += report.accepted;
        used += report.threads_used;
        targets -|= cluster_targets;
    }

    self.updateHint(hint, limit, primary_active, jobs.workload.len - accepted, accepted != 0, used);
    if (accepted != jobs.workload.len and initial.spread >= primary_active) self.growActiveLimit(limit + 1, self.rejectedLoadAllowsBoundary(limit, jobs, accepted));
    return accepted;
}

fn updateHint(self: *ThreadPool, hint: *AISF, limit: u16, primary_active: u16, remaining: usize, any_accepted: bool, used: u16) void {
    _ = self;
    var current = hint.snapshot();
    while (true) {
        var next = current;
        // A resize invalidates the saved width.
        if (current.submitter_active_limit != 0 and current.submitter_active_limit != limit) {
            next.spread = @min(current.spread, @max(limit, 1));
        }
        next.submitter_active_limit = limit;
        if (any_accepted) next.frustration -|= 1;

        if (remaining != 0) {
            if (current.spread < primary_active) {
                next.spread = current.spread + 1;
            } else if (current.frustration < 6) {
                next.identity = current.identity +% 1;
                next.frustration = current.frustration +| 3;
            } else {
                next.spread = current.spread +| 2;
                next.frustration = 0;
            }
        } else if (current.spread > 1 and (used == 0 or used < current.spread)) {
            next.spread = current.spread - 1;
        }

        current = hint.atomic().cmpxchgWeak(current, next, .acq_rel, .acquire) orelse return;
    }
}

const ClusterScore = struct {
    index: u16,
    pressure: u64,
    tie: u32,
};

fn clusterPressure(self: *const ThreadPool, cluster: *const Cluster, limit: u16) u64 {
    const active = self.activeCount(cluster, limit);
    if (active == 0) return std.math.maxInt(u64);
    var pressure: u128 = 0;
    for (cluster.first..cluster.first + active) |i| {
        const load = self.getThread(@intCast(i)).loadSnapshot();
        pressure += load.immediate + load.unorm_ema;
    }
    const scaled = pressure * 65536 / active;
    return @intCast(@min(scaled, std.math.maxInt(u64)));
}

/// `identity` breaks ties.
pub fn submitGlobal(self: *ThreadPool, identity: u16, jobs: Jobs) usize {
    std.debug.assert(jobs.workload.len == jobs.load.len);
    if (jobs.workload.len == 0) return 0;

    const limit = self.active.value.load(.acquire).limit;
    const count = self.activeClusterCount(limit);
    if (count == 0) return 0;

    const scores = self.allocator.alloc(ClusterScore, count) catch return 0;
    defer self.allocator.free(scores);
    for (scores, 0..) |*score, i| {
        const cluster = self.getCluster(@intCast(i));
        score.* = .{
            .index = @intCast(i),
            .pressure = self.clusterPressure(cluster, limit),
            .tie = clusterMix(identity, @intCast(i)),
        };
    }
    std.mem.sort(ClusterScore, scores, {}, struct {
        fn lessThan(_: void, lhs: ClusterScore, rhs: ClusterScore) bool {
            if (lhs.pressure != rhs.pressure) return lhs.pressure < rhs.pressure;
            return lhs.tie > rhs.tie;
        }
    }.lessThan);

    const average_capacity = self.averageActiveCapacity(limit);
    const normalized_load = (@as(u64, totalLoad(jobs.load)) * 1024) / average_capacity;
    const needed_threads = @max(1, (normalized_load + self.options.max_load_per_thread - 1) / self.options.max_load_per_thread);
    const selected = @min(@as(usize, count), @min(jobs.workload.len, @as(usize, needed_threads *| 2)));
    var accepted: usize = 0;
    for (scores[0..selected], 0..) |score, i| {
        if (accepted == jobs.workload.len) break;
        const live = selected - i;
        const share = (jobs.workload.len - accepted + live - 1) / live;
        const chunk = prefixJobs(sliceJobs(jobs, accepted), share);
        const report = self.pushCluster(score.index, identity +% @as(u16, @intCast(i)), chunk, self.activeCount(self.getCluster(score.index), limit), limit);
        accepted += report.accepted;
    }
    if (accepted != jobs.workload.len) self.growActiveLimit(limit + 1, self.rejectedLoadAllowsBoundary(limit, jobs, accepted));
    return accepted;
}

/// Submit work that has to run on an active worker. Io handoffs from inactive
/// workers use this. It deliberately skips the caller's own queue, which may
/// belong to a retired worker.
fn submitHandoff(self: *ThreadPool, jobs: Jobs) usize {
    std.debug.assert(jobs.workload.len == jobs.load.len);
    if (jobs.workload.len == 0) return 0;

    const caller_hash = mix(@as(u64, @intCast(std.Thread.getCurrentId())));
    var hint = AISF.init(@truncate(caller_hash), 1);
    const limit = self.active.value.load(.acquire).limit;
    if (limit == 0) return 0;
    const primary = self.primaryCluster(hint.identity, limit);
    hint.spread = self.activeCount(self.getCluster(primary), limit);

    var accepted = self.submitLocalized(&hint, jobs);
    if (accepted != jobs.workload.len) {
        accepted += self.submitGlobal(hint.identity, sliceJobs(jobs, accepted));
    }
    return accepted;
}

/// Submits work, using caller locality when available.
pub fn submitUnlocalized(self: *ThreadPool, jobs: Jobs) usize {
    std.debug.assert(jobs.workload.len == jobs.load.len);
    if (jobs.workload.len == 0) return 0;

    const caller_hash = mix(@as(u64, @intCast(std.Thread.getCurrentId())));
    var accepted: usize = 0;
    if (tls_worker) |thread| {
        if (thread.pool == self) {
            accepted = self.pushOne(thread.index, jobs);
            if (accepted != jobs.workload.len) {
                const limit = self.active.value.load(.acquire).limit;
                const candidates = self.activeCount(self.getCluster(thread.cluster), limit);
                accepted += self.pushCluster(thread.cluster, thread.index, sliceJobs(jobs, accepted), candidates, limit).accepted;
            }
            if (accepted != jobs.workload.len) accepted += self.submitGlobal(thread.index, sliceJobs(jobs, accepted));
            return accepted;
        }
    }

    var hint = AISF.init(@truncate(caller_hash), 1);
    const limit = self.active.value.load(.acquire).limit;
    const primary = self.primaryCluster(hint.identity, limit);
    hint.spread = self.activeCount(self.getCluster(primary), limit);
    accepted = self.submitLocalized(&hint, jobs);
    if (accepted != jobs.workload.len) accepted += self.submitGlobal(hint.identity, sliceJobs(jobs, accepted));
    return accepted;
}

/// Non-blocking socket pair for io pool tests. epoll, kqueue, and IOCP require
/// non-blocking handles for one-shot operations, while io_uring accepts either.
fn makePoolTestPair() ![2]i32 {
    const linux = std.os.linux;
    var pair: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair)) != .SUCCESS) {
        return error.SocketPairFailed;
    }
    for (pair) |fd| {
        const flags_rc = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags_rc) != .SUCCESS) return error.FcntlFailed;
        var flags: linux.O = @bitCast(@as(u32, @intCast(flags_rc)));
        flags.NONBLOCK = true;
        const set_rc = linux.fcntl(fd, linux.F.SETFL, @intCast(@as(u32, @bitCast(flags))));
        if (linux.errno(set_rc) != .SUCCESS) return error.FcntlFailed;
    }
    return pair;
}

/// Trigger one migration directly in pool tests without changing the active
/// limit or letting the monitor start a retry loop.
fn postPoolMigrationForTest(pool: *ThreadPool, source_index: u16) !void {
    const command = try std.heap.page_allocator.create(ThreadCommand);
    command.* = .{ .func = runMigrateCommand };
    _ = pool.migrations_pending.fetchAdd(1, .acq_rel);
    pool.postCommand(source_index, command);
}

test "hint atomics preserve all fields" {
    var hint = AISF.init(42, 3);
    var snapshot = hint.snapshot();
    snapshot.frustration = 7;
    hint.set(snapshot);
    try std.testing.expectEqual(@as(u16, 42), hint.identity);
    try std.testing.expectEqual(@as(u16, 3), hint.spread);
    try std.testing.expectEqual(@as(u16, 7), hint.frustration);
}

test "rendezvous mix is deterministic" {
    try std.testing.expectEqual(mix(1234), mix(1234));
    try std.testing.expect(mix(1234) != mix(1235));
}

fn syntheticThread(cluster: u16, core: u16, thread: u16, capacity: u16) cpu.PhysThreadId {
    return .{
        .os_index = 0,
        .numa = 0,
        .die = 0,
        .cluster = cluster,
        .core = core,
        .thread = thread,
        .efficiency_class = if (capacity < cpu.nominal_capacity) 0 else 1,
        .capacity = capacity,
    };
}

test "active prefix prefers high capacity clusters on asymmetric topology" {
    var threads = [_]cpu.PhysThreadId{
        syntheticThread(0, 0, 0, 256),
        syntheticThread(0, 0, 1, 256),
        syntheticThread(0, 1, 0, 256),
        syntheticThread(0, 1, 1, 256),
        syntheticThread(1, 0, 0, 1024),
        syntheticThread(1, 0, 1, 1024),
        syntheticThread(1, 1, 0, 1024),
        syntheticThread(1, 1, 1, 1024),
    };
    try sortTopology(std.testing.allocator, &threads, .performance_first, .primaries_first);
    try std.testing.expectEqual(@as(u16, 1), threads[0].cluster);
    try std.testing.expectEqual(@as(u16, 1024), threads[0].capacity);
    try std.testing.expectEqual(@as(u16, 1), threads[3].cluster);
    try std.testing.expectEqual(@as(u16, 0), threads[4].cluster);
    // Primaries come before their twins.
    try std.testing.expectEqual(@as(u16, 0), threads[0].thread);
    try std.testing.expectEqual(@as(u16, 0), threads[1].thread);
    try std.testing.expectEqual(@as(u16, 1), threads[2].thread);
    try std.testing.expectEqual(@as(u16, 0), threads[2].core);

    try sortTopology(std.testing.allocator, &threads, .efficiency_first, .primaries_first);
    try std.testing.expectEqual(@as(u16, 0), threads[0].cluster);
    try std.testing.expectEqual(@as(u16, 256), threads[0].capacity);
}

test "effective load scales with capacity" {
    try std.testing.expectEqual(@as(u32, 300), effectiveLoad(300, capacityInverse(1024)));
    try std.testing.expectEqual(@as(u32, 1200), effectiveLoad(300, capacityInverse(256)));
}

test "affordable count stops at the load budget" {
    const loads = [_]u16{ 300, 300 };
    try std.testing.expectEqual(@as(usize, 1), affordableCount(&loads, 510, capacityInverse(1024)));
}

test "interlaced smt packing" {
    var threads = [_]cpu.PhysThreadId{
        syntheticThread(0, 0, 0, 256),
        syntheticThread(0, 0, 1, 256),
        syntheticThread(0, 1, 0, 256),
        syntheticThread(0, 1, 1, 256),
        syntheticThread(1, 0, 0, 1024),
        syntheticThread(1, 0, 1, 1024),
        syntheticThread(1, 1, 0, 1024),
        syntheticThread(1, 1, 1, 1024),
    };
    try sortTopology(std.testing.allocator, &threads, .performance_first, .interlaced);
    try std.testing.expectEqual(@as(u16, 1), threads[0].cluster);
    try std.testing.expectEqual(@as(u16, 0), threads[0].core);
    try std.testing.expectEqual(@as(u16, 0), threads[0].thread);
    try std.testing.expectEqual(@as(u16, 0), threads[1].core);
    try std.testing.expectEqual(@as(u16, 1), threads[1].thread);
    try std.testing.expectEqual(@as(u16, 1), threads[2].core);
}

test "pool dispatches io completions on a worker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const linux = std.os.linux;
    const pair = makePoolTestPair() catch return error.SkipZigTest;
    defer {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
    }

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    const message = "io-through-pool";
    const Probe = struct {
        fd: i32,
        req: io_request.Request = undefined,
        buf: [32]u8 = undefined,
        done: std.atomic.Value(bool) = .init(false),
        bytes: isize = -1,
        on_worker: bool = false,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.req = .{
                .op = .{ .net_recv = .{ .fd = self.fd, .buffer = &self.buf } },
                .continuation = io_request.initContinuation(self, onComplete),
            };
            thread.ioContext().submit(&self.req);
        }

        fn onComplete(ctx: *anyopaque, req: *io_request.Request, io: io_request.IoContext) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.bytes = if (req.bytes()) |n| @intCast(n) else -1;
            self.on_worker = io.worker != null;
            self.done.store(true, .release);
        }
    };

    var probe: Probe = .{ .fd = pair[0] };
    var workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var loads = [1]u16{1};
    try std.testing.expectEqual(
        @as(usize, 1),
        pool.submitUnlocalized(.{ .workload = &workloads, .load = &loads }),
    );

    _ = linux.write(pair[1], message.ptr, message.len);

    const start_time = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (!probe.done.load(.acquire)) {
        if (start_time.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) {
            return error.Timeout;
        }
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }

    try std.testing.expectEqual(@as(isize, @intCast(message.len)), probe.bytes);
    try std.testing.expect(std.mem.eql(u8, probe.buf[0..@intCast(probe.bytes)], message));
    try std.testing.expect(probe.on_worker);
}

test "pool teardown cancels outstanding io" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const linux = std.os.linux;
    const pair = makePoolTestPair() catch return error.SkipZigTest;
    defer {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
    }

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 1,
        .init_threads = 1,
        .batch_size = 8,
        .spin_limit = 4,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);

    const Probe = struct {
        fd: i32,
        req: io_request.Request = undefined,
        buf: [16]u8 = undefined,
        submitted: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        canceled: bool = false,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.req = .{
                .op = .{ .net_recv = .{ .fd = self.fd, .buffer = &self.buf } },
                .continuation = io_request.initContinuation(self, onComplete),
            };
            thread.ioContext().submit(&self.req);
            self.submitted.store(true, .release);
        }

        fn onComplete(ctx: *anyopaque, req: *io_request.Request, io: io_request.IoContext) void {
            _ = io;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const maybe_error = req.errorOrNull();
            self.canceled = maybe_error != null and maybe_error.? == error.Canceled;
            self.done.store(true, .release);
        }
    };

    var probe: Probe = .{ .fd = pair[0] };
    var workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var loads = [1]u16{1};
    try std.testing.expectEqual(
        @as(usize, 1),
        pool.submitUnlocalized(.{ .workload = &workloads, .load = &loads }),
    );

    const start_time = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (!probe.submitted.load(.acquire)) {
        if (start_time.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) {
            return error.Timeout;
        }
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }

    // Nothing ever arrives on the socket, so teardown has to cancel the recv.
    pool.deinit();

    try std.testing.expect(probe.done.load(.acquire));
    try std.testing.expect(probe.canceled);
}

test "inactive worker hands io completion to an active worker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const linux = std.os.linux;
    const pair = makePoolTestPair() catch return error.SkipZigTest;
    defer {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
    }

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;

    const Probe = struct {
        fd: i32,
        req: io_request.Request = undefined,
        buf: [32]u8 = undefined,
        started_on: ?u16 = null,
        submitted: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        completion_worker: ?u16 = null,
        bytes: ?usize = null,
        errored: bool = false,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.started_on = thread.index;
            self.req = .{
                .op = .{ .net_recv = .{ .fd = self.fd, .buffer = &self.buf } },
                .continuation = io_request.initContinuation(self, onComplete),
            };
            thread.ioContext().submit(&self.req);
            self.submitted.store(true, .release);
        }

        fn onComplete(ctx: *anyopaque, req: *io_request.Request, io: io_request.IoContext) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const worker: *Thread = @ptrCast(@alignCast(io.worker.?));
            self.completion_worker = worker.index;
            self.bytes = req.bytes();
            self.errored = req.errorOrNull() != null;
            self.done.store(true, .release);
        }
    };

    var probe: Probe = .{ .fd = pair[0] };
    var workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var loads = [1]u16{1};
    // While both workers are active, we push the start job directly to worker 1.
    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(1, .{ .workload = &workloads, .load = &loads }),
    );

    const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (!probe.submitted.load(.acquire)) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
    try std.testing.expectEqual(@as(?u16, 1), probe.started_on);

    // We retire worker 1 while its recv is outstanding. The completion still
    // has to be handed to the active set, not run inline on the retired worker.
    pool.setActiveLimit(1);
    const message = "handoff";
    _ = linux.write(pair[1], message.ptr, message.len);

    while (!probe.done.load(.acquire)) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }

    try std.testing.expectEqual(@as(?u16, 0), probe.completion_worker);
    try std.testing.expect(!probe.errored);
    try std.testing.expectEqual(@as(?usize, message.len), probe.bytes);
    try std.testing.expect(std.mem.eql(u8, probe.buf[0..message.len], message));
}

test "pool migrates a standing recv before shrinking" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    const linux = std.os.linux;
    const pair = makePoolTestPair() catch return error.SkipZigTest;
    defer {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
    }

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
        .shrink_after_ns = 20 * std.time.ns_per_ms,
        .shrink_cooldown_ns = 2 * std.time.ns_per_ms,
        .monitor_interval_ns = 200 * std.time.ns_per_us,
        .ema_half_life_ns = 2 * std.time.ns_per_ms,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;
    const buffers = pool.buffers orelse return error.SkipZigTest;

    const Probe = struct {
        sub: RecvSubscription = undefined,
        fd: i32,
        buffers: *io_buffer_pool.Pool,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        data_count: std.atomic.Value(u32) = .init(0),
        last_worker: std.atomic.Value(i32) = .init(-1),
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_recv.Terminal = null,
        data: [2][32]u8 = undefined,
        lens: [2]usize = .{ 0, 0 },

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = RecvSubscription.init(self.fd, 0, self.buffers, self, onEvent);
            io_driver.startRecv(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelRecv(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *RecvSubscription, event: RecvEvent, io: io_request.IoContext) void {
            _ = sub;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .data => |lease| {
                    const index: usize = self.data_count.load(.acquire);
                    if (index < self.data.len) {
                        const n = @min(lease.data.len, self.data[index].len);
                        @memcpy(self.data[index][0..n], lease.data[0..n]);
                        self.lens[index] = n;
                    }
                    if (io.worker) |raw| {
                        const worker: *Thread = @ptrCast(@alignCast(raw));
                        self.last_worker.store(worker.index, .release);
                    }
                    lease.release(io);
                    self.data_count.store(@intCast(index + 1), .release);
                },
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    var probe: Probe = .{ .fd = pair[0], .buffers = buffers };
    var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
    var start_loads = [1]u16{1};
    var cancel_loads = [1]u16{1};

    const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(1, .{ .workload = &start_workloads, .load = &start_loads }),
    );
    while (!probe.started.load(.acquire)) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
    try std.testing.expect(probe.start_error == null);
    _ = linux.write(pair[1], "first".ptr, 5);
    while (probe.data_count.load(.acquire) < 1) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
    try std.testing.expectEqual(@as(i32, 1), probe.last_worker.load(.acquire));

    // We force the controller limit down. The guard cannot be retired until its
    // subscription drains and re-arms on worker 0, so the limit stays at two
    // until the migration completes.
    pool.setActiveLimit(1);
    while (pool.activeThreads() != 1) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(200), .awake) catch {};
    }

    _ = linux.write(pair[1], "second".ptr, 6);
    while (probe.data_count.load(.acquire) < 2) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
    try std.testing.expectEqual(@as(i32, 0), probe.last_worker.load(.acquire));
    try std.testing.expectEqualStrings("first", probe.data[0][0..probe.lens[0]]);
    try std.testing.expectEqualStrings("second", probe.data[1][0..probe.lens[1]]);

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
    );
    while (!probe.terminal_done.load(.acquire)) {
        if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
    switch (probe.terminal.?) {
        .err => |err| try std.testing.expectEqual(error.Canceled, err),
        .ok => return error.ExpectedCanceled,
    }
}

test "pool migrates a standing accept before shrinking" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().multishot_accept) return error.SkipZigTest;

    const linux = std.os.linux;
    const listener_raw = linux.socket(
        linux.AF.INET,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
    );
    if (linux.errno(listener_raw) != .SUCCESS) return error.SkipZigTest;
    const listener: i32 = @intCast(listener_raw);
    defer _ = linux.close(listener);

    var addr = std.mem.zeroes(linux.sockaddr.in);
    addr.family = linux.AF.INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (linux.errno(linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        return error.SkipZigTest;
    }
    if (linux.errno(linux.listen(listener, 8)) != .SUCCESS) return error.SkipZigTest;
    var bound = std.mem.zeroes(linux.sockaddr.in);
    var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(listener, @ptrCast(&bound), &bound_len)) != .SUCCESS) {
        return error.SkipZigTest;
    }

    const Client = struct {
        fn connect(address: *const linux.sockaddr.in) !i32 {
            const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
            const fd: i32 = @intCast(raw);
            if (linux.errno(linux.connect(fd, @ptrCast(address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
                _ = linux.close(fd);
                return error.ConnectFailed;
            }
            return fd;
        }
    };

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
        .shrink_after_ns = 20 * std.time.ns_per_ms,
        .shrink_cooldown_ns = 2 * std.time.ns_per_ms,
        .monitor_interval_ns = 200 * std.time.ns_per_us,
        .ema_half_life_ns = 2 * std.time.ns_per_ms,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;

    const Wait = struct {
        fn flag(the_flag: *const std.atomic.Value(bool)) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (!the_flag.load(.acquire)) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn count(counter: *const std.atomic.Value(u32), target: u32) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (counter.load(.acquire) < target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn active(thread_pool: *ThreadPool, target: u16) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.activeThreads() != target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(200), .awake) catch {};
            }
        }
    };

    const Probe = struct {
        sub: AcceptSubscription = undefined,
        fd: i32,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        accepted_count: std.atomic.Value(u32) = .init(0),
        last_worker: std.atomic.Value(i32) = .init(-1),
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_accept.Terminal = null,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = AcceptSubscription.init(self.fd, self, onEvent);
            io_driver.startAccept(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelAccept(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *AcceptSubscription, event: AcceptEvent, io: io_request.IoContext) void {
            _ = sub;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .accepted => |handle| {
                    if (io.worker) |raw| {
                        const worker: *Thread = @ptrCast(@alignCast(raw));
                        self.last_worker.store(worker.index, .release);
                    }
                    _ = linux.close(@intCast(handle));
                    _ = self.accepted_count.fetchAdd(1, .acq_rel);
                },
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    var probe: Probe = .{ .fd = listener };
    var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
    var start_loads = [1]u16{1};
    var cancel_loads = [1]u16{1};

    var clients: [2]i32 = .{ -1, -1 };
    defer for (&clients) |*client| {
        if (client.* >= 0) _ = linux.close(client.*);
    };

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(1, .{ .workload = &start_workloads, .load = &start_loads }),
    );
    try Wait.flag(&probe.started);
    try std.testing.expect(probe.start_error == null);

    clients[0] = try Client.connect(&bound);
    try Wait.count(&probe.accepted_count, 1);
    try std.testing.expectEqual(@as(i32, 1), probe.last_worker.load(.acquire));

    // We force the controller limit down. The guard cannot be retired until its
    // accept subscription drains and re-arms on worker 0.
    pool.setActiveLimit(1);
    try Wait.active(pool, 1);

    clients[1] = try Client.connect(&bound);
    try Wait.count(&probe.accepted_count, 2);
    try std.testing.expectEqual(@as(i32, 0), probe.last_worker.load(.acquire));

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
    );
    try Wait.flag(&probe.terminal_done);
    switch (probe.terminal.?) {
        .err => |err| try std.testing.expectEqual(error.Canceled, err),
        .ok => return error.ExpectedCanceled,
    }
}

test "cancel wins around standing accept migration" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().multishot_accept) return error.SkipZigTest;

    const linux = std.os.linux;
    const listener_raw = linux.socket(
        linux.AF.INET,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
    );
    if (linux.errno(listener_raw) != .SUCCESS) return error.SkipZigTest;
    const listener: i32 = @intCast(listener_raw);
    defer _ = linux.close(listener);

    var addr = std.mem.zeroes(linux.sockaddr.in);
    addr.family = linux.AF.INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (linux.errno(linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        return error.SkipZigTest;
    }
    if (linux.errno(linux.listen(listener, 8)) != .SUCCESS) return error.SkipZigTest;
    var bound = std.mem.zeroes(linux.sockaddr.in);
    var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(listener, @ptrCast(&bound), &bound_len)) != .SUCCESS) {
        return error.SkipZigTest;
    }

    const Client = struct {
        fn connect(address: *const linux.sockaddr.in) !i32 {
            const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
            const fd: i32 = @intCast(raw);
            if (linux.errno(linux.connect(fd, @ptrCast(address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
                _ = linux.close(fd);
                return error.ConnectFailed;
            }
            return fd;
        }
    };

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
        .shrink_after_ns = 2 * std.time.ns_per_ms,
        .shrink_cooldown_ns = 500 * std.time.ns_per_us,
        .monitor_interval_ns = 100 * std.time.ns_per_us,
        .ema_half_life_ns = 2 * std.time.ns_per_ms,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;

    const Wait = struct {
        fn active(thread_pool: *ThreadPool, target: u16) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.activeThreads() != target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn count(counter: *const std.atomic.Value(u32), target: u32) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (counter.load(.acquire) < target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn flag(the_flag: *const std.atomic.Value(bool)) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (!the_flag.load(.acquire)) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn migrationStarted(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.migrations_pending.load(.acquire) == 0 and thread_pool.activeThreads() != 1) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }
    };

    const Probe = struct {
        sub: AcceptSubscription = undefined,
        fd: i32,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        accepted_count: std.atomic.Value(u32) = .init(0),
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_accept.Terminal = null,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = AcceptSubscription.init(self.fd, self, onEvent);
            io_driver.startAccept(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelAccept(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *AcceptSubscription, event: AcceptEvent, io: io_request.IoContext) void {
            _ = sub;
            _ = io;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .accepted => |handle| {
                    _ = linux.close(@intCast(handle));
                    _ = self.accepted_count.fetchAdd(1, .acq_rel);
                },
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    var round: usize = 0;
    while (round < 16) : (round += 1) {
        pool.setActiveLimit(2);
        try Wait.active(pool, 2);

        var probe: Probe = .{ .fd = listener };
        var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
        var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
        var start_loads = [1]u16{1};
        var cancel_loads = [1]u16{1};

        try std.testing.expectEqual(
            @as(usize, 1),
            pool.pushOne(1, .{ .workload = &start_workloads, .load = &start_loads }),
        );
        try Wait.flag(&probe.started);
        try std.testing.expect(probe.start_error == null);

        const client = try Client.connect(&bound);
        defer _ = linux.close(client);
        try Wait.count(&probe.accepted_count, 1);

        pool.setActiveLimit(1);
        try Wait.migrationStarted(pool);
        try std.testing.expectEqual(
            @as(usize, 1),
            pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
        );
        try Wait.flag(&probe.terminal_done);
        switch (probe.terminal.?) {
            .err => |err| try std.testing.expectEqual(error.Canceled, err),
            .ok => return error.ExpectedCanceled,
        }
        try Wait.active(pool, 1);
    }
}

test "cancel wins around standing recv migration" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().subscription_migration) return error.SkipZigTest;

    const linux = std.os.linux;
    const pair = makePoolTestPair() catch return error.SkipZigTest;
    defer {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
    }

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
        .shrink_after_ns = 2 * std.time.ns_per_ms,
        .shrink_cooldown_ns = 500 * std.time.ns_per_us,
        .monitor_interval_ns = 100 * std.time.ns_per_us,
        .ema_half_life_ns = 2 * std.time.ns_per_ms,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;
    const buffers = pool.buffers orelse return error.SkipZigTest;

    const Wait = struct {
        fn active(thread_pool: *ThreadPool, target: u16) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.activeThreads() != target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn flag(the_flag: *const std.atomic.Value(bool)) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (!the_flag.load(.acquire)) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn migrationStarted(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.migrations_pending.load(.acquire) == 0 and thread_pool.activeThreads() != 1) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn quiet(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.migrations_pending.load(.acquire) != 0 or
                thread_pool.getThread(0).driver.recvSubscriptionCount() != 0 or
                thread_pool.getThread(1).driver.recvSubscriptionCount() != 0)
            {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }
    };

    const Probe = struct {
        sub: RecvSubscription = undefined,
        fd: i32,
        buffers: *io_buffer_pool.Pool,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_recv.Terminal = null,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = RecvSubscription.init(self.fd, 0, self.buffers, self, onEvent);
            io_driver.startRecv(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelRecv(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *RecvSubscription, event: RecvEvent, io: io_request.IoContext) void {
            _ = sub;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .data => |lease| lease.release(io),
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    var round: usize = 0;
    while (round < 16) : (round += 1) {
        pool.setActiveLimit(2);
        try Wait.active(pool, 2);

        var probe: Probe = .{ .fd = pair[0], .buffers = buffers };
        var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
        var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
        var start_loads = [1]u16{1};
        var cancel_loads = [1]u16{1};

        try std.testing.expectEqual(
            @as(usize, 1),
            pool.pushOne(1, .{ .workload = &start_workloads, .load = &start_loads }),
        );
        try Wait.flag(&probe.started);
        try std.testing.expect(probe.start_error == null);

        pool.setActiveLimit(1);
        try Wait.migrationStarted(pool);
        try std.testing.expectEqual(
            @as(usize, 1),
            pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
        );
        try Wait.flag(&probe.terminal_done);
        switch (probe.terminal.?) {
            .err => |err| try std.testing.expectEqual(error.Canceled, err),
            .ok => return error.ExpectedCanceled,
        }
        try Wait.quiet(pool);
        try Wait.active(pool, 1);
    }
}

test "pool uses configured buffer tiers" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().pbuf_ring) return error.SkipZigTest;

    const custom_tiers = [_]io_buffer_pool.TierConfig{
        .{ .slab_size = 256, .slab_count = 8, .group_entries = 4 },
        .{ .slab_size = 1024, .slab_count = 4, .group_entries = 2 },
    };
    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 1,
        .init_threads = 1,
        .batch_size = 8,
        .buffer_tiers = &custom_tiers,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    const buffers = pool.buffers orelse return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 2), buffers.tierCount());
    try std.testing.expectEqual(@as(u32, 256), buffers.tier(0).slab_size);
    try std.testing.expectEqual(@as(u32, 1024), buffers.tier(1).slab_size);
    try std.testing.expectEqual(@as(u16, 4), buffers.tier(0).group_entries);
    try std.testing.expectEqual(@as(u16, 2), buffers.tier(1).group_entries);
    try std.testing.expectEqual(@as(usize, 256), buffers.slice(0, 0).len);
    try std.testing.expectEqual(@as(usize, 1024), buffers.slice(1, 0).len);
}

test "pool migrates to a non-monitor active worker" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().multishot_accept) return error.SkipZigTest;

    const linux = std.os.linux;
    const listener_raw = linux.socket(
        linux.AF.INET,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
    );
    if (linux.errno(listener_raw) != .SUCCESS) return error.SkipZigTest;
    const listener: i32 = @intCast(listener_raw);
    defer _ = linux.close(listener);

    var addr = std.mem.zeroes(linux.sockaddr.in);
    addr.family = linux.AF.INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (linux.errno(linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        return error.SkipZigTest;
    }
    if (linux.errno(linux.listen(listener, 8)) != .SUCCESS) return error.SkipZigTest;
    var bound = std.mem.zeroes(linux.sockaddr.in);
    var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(listener, @ptrCast(&bound), &bound_len)) != .SUCCESS) {
        return error.SkipZigTest;
    }

    const Client = struct {
        fn connect(address: *const linux.sockaddr.in) !i32 {
            const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
            const fd: i32 = @intCast(raw);
            if (linux.errno(linux.connect(fd, @ptrCast(address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
                _ = linux.close(fd);
                return error.ConnectFailed;
            }
            return fd;
        }
    };

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 3,
        .init_threads = 3,
        .batch_size = 8,
        .spin_limit = 4,
        .shrink_after_ns = 20 * std.time.ns_per_ms,
        .shrink_cooldown_ns = 2 * std.time.ns_per_ms,
        .monitor_interval_ns = 200 * std.time.ns_per_us,
        .ema_half_life_ns = 2 * std.time.ns_per_ms,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 3) return error.SkipZigTest;

    const Wait = struct {
        fn flag(the_flag: *const std.atomic.Value(bool)) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (!the_flag.load(.acquire)) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn count(counter: *const std.atomic.Value(u32), target: u32) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (counter.load(.acquire) < target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn active(thread_pool: *ThreadPool, target: u16) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.activeThreads() != target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(200), .awake) catch {};
            }
        }
    };

    const Probe = struct {
        sub: AcceptSubscription = undefined,
        fd: i32,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        accepted_count: std.atomic.Value(u32) = .init(0),
        last_worker: std.atomic.Value(i32) = .init(-1),
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_accept.Terminal = null,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = AcceptSubscription.init(self.fd, self, onEvent);
            io_driver.startAccept(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelAccept(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *AcceptSubscription, event: AcceptEvent, io: io_request.IoContext) void {
            _ = sub;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .accepted => |handle| {
                    if (io.worker) |raw| {
                        const worker: *Thread = @ptrCast(@alignCast(raw));
                        self.last_worker.store(worker.index, .release);
                    }
                    _ = linux.close(@intCast(handle));
                    _ = self.accepted_count.fetchAdd(1, .acq_rel);
                },
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    pool.setActiveLimit(3);
    try Wait.active(pool, 3);

    var probe: Probe = .{ .fd = listener };
    var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
    var start_loads = [1]u16{1};
    var cancel_loads = [1]u16{1};

    var clients: [2]i32 = .{ -1, -1 };
    defer for (&clients) |*client| {
        if (client.* >= 0) _ = linux.close(client.*);
    };

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(2, .{ .workload = &start_workloads, .load = &start_loads }),
    );
    try Wait.flag(&probe.started);
    try std.testing.expect(probe.start_error == null);

    clients[0] = try Client.connect(&bound);
    try Wait.count(&probe.accepted_count, 1);
    try std.testing.expectEqual(@as(i32, 2), probe.last_worker.load(.acquire));

    // We retire worker 2 while the subscription is standing. Workers 1 and 0
    // are both active and idle, and the tie rule picks the higher index, so the
    // target is worker 1 rather than monitor worker 0.
    pool.setActiveLimit(2);
    try Wait.active(pool, 2);

    clients[1] = try Client.connect(&bound);
    try Wait.count(&probe.accepted_count, 2);
    try std.testing.expectEqual(@as(i32, 1), probe.last_worker.load(.acquire));

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
    );
    try Wait.flag(&probe.terminal_done);
    switch (probe.terminal.?) {
        .err => |err| try std.testing.expectEqual(error.Canceled, err),
        .ok => return error.ExpectedCanceled,
    }
}

test "pool hands a busy recv target back to its source" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().subscription_migration) return error.SkipZigTest;

    const linux = std.os.linux;
    const pair = makePoolTestPair() catch return error.SkipZigTest;
    defer {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
    }

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;
    const buffers = pool.buffers orelse return error.SkipZigTest;
    // We pin both workers active, so only the explicit migration commands
    // below can move the subscription.
    pool.setActiveLimit(2);
    defer test_hooks.arm_recv_busy.store(false, .release);

    const Wait = struct {
        fn flag(the_flag: *const std.atomic.Value(bool)) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (!the_flag.load(.acquire)) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn count(counter: *const std.atomic.Value(u32), target: u32) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (counter.load(.acquire) < target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn handback(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (test_hooks.arm_recv_busy.load(.acquire) or
                thread_pool.migrations_pending.load(.acquire) != 0 or
                thread_pool.getThread(1).driver.recvSubscriptionCount() != 1 or
                thread_pool.getThread(0).driver.recvSubscriptionCount() != 0)
            {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn moved(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.migrations_pending.load(.acquire) != 0 or
                thread_pool.getThread(1).driver.recvSubscriptionCount() != 0 or
                thread_pool.getThread(0).driver.recvSubscriptionCount() != 1)
            {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }
    };

    const Probe = struct {
        sub: RecvSubscription = undefined,
        fd: i32,
        buffers: *io_buffer_pool.Pool,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        data_count: std.atomic.Value(u32) = .init(0),
        last_worker: std.atomic.Value(i32) = .init(-1),
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_recv.Terminal = null,
        data: [2][32]u8 = undefined,
        lens: [2]usize = .{ 0, 0 },

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = RecvSubscription.init(self.fd, 0, self.buffers, self, onEvent);
            io_driver.startRecv(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelRecv(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *RecvSubscription, event: RecvEvent, io: io_request.IoContext) void {
            _ = sub;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .data => |lease| {
                    const index: usize = self.data_count.load(.acquire);
                    if (index < self.data.len) {
                        const n = @min(lease.data.len, self.data[index].len);
                        @memcpy(self.data[index][0..n], lease.data[0..n]);
                        self.lens[index] = n;
                    }
                    if (io.worker) |raw| {
                        const worker: *Thread = @ptrCast(@alignCast(raw));
                        self.last_worker.store(worker.index, .release);
                    }
                    lease.release(io);
                    self.data_count.store(@intCast(index + 1), .release);
                },
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    var probe: Probe = .{ .fd = pair[0], .buffers = buffers };
    var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
    var start_loads = [1]u16{1};
    var cancel_loads = [1]u16{1};

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(1, .{ .workload = &start_workloads, .load = &start_loads }),
    );
    try Wait.flag(&probe.started);
    try std.testing.expect(probe.start_error == null);

    test_hooks.arm_recv_busy.store(true, .release);
    try postPoolMigrationForTest(pool, 1);
    try Wait.handback(pool);
    try std.testing.expect(!probe.terminal_done.load(.acquire));

    _ = linux.write(pair[1], "source".ptr, "source".len);
    try Wait.count(&probe.data_count, 1);
    try std.testing.expectEqual(@as(i32, 1), probe.last_worker.load(.acquire));
    try std.testing.expectEqualStrings("source", probe.data[0][0..probe.lens[0]]);
    try std.testing.expect(!probe.terminal_done.load(.acquire));

    // A later attempt moves the subscription normally after the busy handoff.
    try postPoolMigrationForTest(pool, 1);
    try Wait.moved(pool);
    _ = linux.write(pair[1], "target".ptr, "target".len);
    try Wait.count(&probe.data_count, 2);
    try std.testing.expectEqual(@as(i32, 0), probe.last_worker.load(.acquire));
    try std.testing.expectEqualStrings("target", probe.data[1][0..probe.lens[1]]);

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
    );
    try Wait.flag(&probe.terminal_done);
    switch (probe.terminal.?) {
        .err => |err| try std.testing.expectEqual(error.Canceled, err),
        .ok => return error.ExpectedCanceled,
    }
}

test "pool hands a busy accept target back to its source" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    if (!io_driver.capabilities().subscription_migration) return error.SkipZigTest;
    if (!io_driver.capabilities().multishot_accept) return error.SkipZigTest;

    const linux = std.os.linux;
    const listener_raw = linux.socket(
        linux.AF.INET,
        linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC,
        0,
    );
    if (linux.errno(listener_raw) != .SUCCESS) return error.SkipZigTest;
    const listener: i32 = @intCast(listener_raw);
    defer _ = linux.close(listener);

    var addr = std.mem.zeroes(linux.sockaddr.in);
    addr.family = linux.AF.INET;
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (linux.errno(linux.bind(listener, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
        return error.SkipZigTest;
    }
    if (linux.errno(linux.listen(listener, 8)) != .SUCCESS) return error.SkipZigTest;
    var bound = std.mem.zeroes(linux.sockaddr.in);
    var bound_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    if (linux.errno(linux.getsockname(listener, @ptrCast(&bound), &bound_len)) != .SUCCESS) {
        return error.SkipZigTest;
    }

    const Client = struct {
        fn connect(address: *const linux.sockaddr.in) !i32 {
            const raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
            if (linux.errno(raw) != .SUCCESS) return error.SocketFailed;
            const fd: i32 = @intCast(raw);
            if (linux.errno(linux.connect(fd, @ptrCast(address), @sizeOf(linux.sockaddr.in))) != .SUCCESS) {
                _ = linux.close(fd);
                return error.ConnectFailed;
            }
            return fd;
        }
    };

    var config: Options = .{
        .queue_capacity = 64,
        .max_threads = 2,
        .init_threads = 2,
        .batch_size = 8,
        .spin_limit = 4,
    };
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    if (pool.thread_count < 2) return error.SkipZigTest;
    // We pin both workers active, so only the explicit migration commands
    // below can move the subscription.
    pool.setActiveLimit(2);
    defer test_hooks.arm_accept_busy.store(false, .release);

    const Wait = struct {
        fn flag(the_flag: *const std.atomic.Value(bool)) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (!the_flag.load(.acquire)) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn count(counter: *const std.atomic.Value(u32), target: u32) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (counter.load(.acquire) < target) {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn handback(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (test_hooks.arm_accept_busy.load(.acquire) or
                thread_pool.migrations_pending.load(.acquire) != 0 or
                thread_pool.getThread(1).driver.acceptSubscriptionCount() != 1 or
                thread_pool.getThread(0).driver.acceptSubscriptionCount() != 0)
            {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }

        fn moved(thread_pool: *ThreadPool) !void {
            const deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
            while (thread_pool.migrations_pending.load(.acquire) != 0 or
                thread_pool.getThread(1).driver.acceptSubscriptionCount() != 0 or
                thread_pool.getThread(0).driver.acceptSubscriptionCount() != 1)
            {
                if (deadline.durationFromNow(std.testing.io).raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
                std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
            }
        }
    };

    const Probe = struct {
        sub: AcceptSubscription = undefined,
        fd: i32,
        started: std.atomic.Value(bool) = .init(false),
        start_error: ?anyerror = null,
        accepted_count: std.atomic.Value(u32) = .init(0),
        last_worker: std.atomic.Value(i32) = .init(-1),
        terminal_done: std.atomic.Value(bool) = .init(false),
        terminal: ?io_accept.Terminal = null,

        fn start(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.sub = AcceptSubscription.init(self.fd, self, onEvent);
            io_driver.startAccept(thread.ioContext(), &self.sub) catch |err| {
                self.start_error = err;
            };
            self.started.store(true, .release);
        }

        fn cancel(ctx: *anyopaque, thread: *Thread) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            io_driver.cancelAccept(thread.ioContext(), &self.sub) catch {};
        }

        fn onEvent(ctx: *anyopaque, sub: *AcceptSubscription, event: AcceptEvent, io: io_request.IoContext) void {
            _ = sub;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .accepted => |handle| {
                    if (io.worker) |raw| {
                        const worker: *Thread = @ptrCast(@alignCast(raw));
                        self.last_worker.store(worker.index, .release);
                    }
                    _ = linux.close(@intCast(handle));
                    _ = self.accepted_count.fetchAdd(1, .acq_rel);
                },
                .terminal => |terminal| {
                    self.terminal = terminal;
                    self.terminal_done.store(true, .release);
                },
            }
        }
    };

    var probe: Probe = .{ .fd = listener };
    var start_workloads = [1]Workload{Workload.init(&probe, Probe.start)};
    var cancel_workloads = [1]Workload{Workload.init(&probe, Probe.cancel)};
    var start_loads = [1]u16{1};
    var cancel_loads = [1]u16{1};
    var clients: [2]i32 = .{ -1, -1 };
    defer for (&clients) |*client| {
        if (client.* >= 0) _ = linux.close(client.*);
    };

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(1, .{ .workload = &start_workloads, .load = &start_loads }),
    );
    try Wait.flag(&probe.started);
    try std.testing.expect(probe.start_error == null);

    test_hooks.arm_accept_busy.store(true, .release);
    try postPoolMigrationForTest(pool, 1);
    try Wait.handback(pool);
    try std.testing.expect(!probe.terminal_done.load(.acquire));

    clients[0] = try Client.connect(&bound);
    try Wait.count(&probe.accepted_count, 1);
    try std.testing.expectEqual(@as(i32, 1), probe.last_worker.load(.acquire));
    try std.testing.expect(!probe.terminal_done.load(.acquire));

    // A later attempt moves the listener normally after the busy handoff.
    try postPoolMigrationForTest(pool, 1);
    try Wait.moved(pool);
    clients[1] = try Client.connect(&bound);
    try Wait.count(&probe.accepted_count, 2);
    try std.testing.expectEqual(@as(i32, 0), probe.last_worker.load(.acquire));

    try std.testing.expectEqual(
        @as(usize, 1),
        pool.pushOne(0, .{ .workload = &cancel_workloads, .load = &cancel_loads }),
    );
    try Wait.flag(&probe.terminal_done);
    switch (probe.terminal.?) {
        .err => |err| try std.testing.expectEqual(error.Canceled, err),
        .ok => return error.ExpectedCanceled,
    }
}
