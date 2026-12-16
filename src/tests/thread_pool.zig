const std = @import("std");
const ThreadPool = @import("../orca/ThreadPool.zig");

fn options(queue_capacity: u64, threads: u16) ThreadPool.Options {
    return .{
        .queue_capacity = queue_capacity,
        .max_threads = threads,
        .init_threads = 1,
        .batch_size = @min(16, queue_capacity),
        .spin_limit = 4,
    };
}

fn waitFor(counter: *const std.atomic.Value(usize), expected: usize) !void {
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (counter.load(.acquire) != expected) {
        const elapsed = start.durationFromNow(std.testing.io);
        if (elapsed.raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
}

fn waitForActive(pool: *const ThreadPool, expected: u16) !void {
    const start = std.Io.Clock.Timestamp.now(std.testing.io, .awake);
    while (pool.activeThreads() != expected) {
        const elapsed = start.durationFromNow(std.testing.io);
        if (elapsed.raw.toNanoseconds() > 5 * std.time.ns_per_s) return error.Timeout;
        std.Io.sleep(std.testing.io, .fromMicroseconds(100), .awake) catch {};
    }
}

fn shrinkOptions(queue_capacity: u64) ThreadPool.Options {
    var config = options(queue_capacity, 2);
    config.init_threads = 2;
    config.shrink_after_ns = 1 * std.time.ns_per_ms;
    config.shrink_cooldown_ns = 1 * std.time.ns_per_ms;
    config.monitor_interval_ns = 200 * std.time.ns_per_us;
    config.ema_half_life_ns = 500 * std.time.ns_per_us;
    return config;
}

const Counter = struct {
    value: std.atomic.Value(usize) = .init(0),

    fn run(ctx: *anyopaque, thread: *ThreadPool.Thread) void {
        _ = thread;
        const self: *Counter = @ptrCast(@alignCast(ctx));
        _ = self.value.fetchAdd(1, .acq_rel);
    }
};

const Gate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn run(ctx: *anyopaque, thread: *ThreadPool.Thread) void {
        _ = thread;
        const self: *Gate = @ptrCast(@alignCast(ctx));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
};

fn fill(workloads: []ThreadPool.Workload, loads: []u16, ctx: *Counter) void {
    for (workloads, loads) |*workload, *load| {
        workload.* = .init(ctx, Counter.run);
        load.* = 1;
    }
}

test "localized and global submissions execute every job once" {
    var config = options(256, 4);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    var counter: Counter = .{};
    var workloads: [64]ThreadPool.Workload = undefined;
    var loads: [64]u16 = undefined;
    fill(&workloads, &loads, &counter);

    pool.setActiveLimit(2);
    try std.testing.expectEqual(@as(u16, 2), pool.activeThreads());
    var hint = ThreadPool.AISF.init(42, 2);
    const jobs: ThreadPool.Jobs = .{ .workload = &workloads, .load = &loads };
    try std.testing.expectEqual(@as(usize, workloads.len), pool.submitLocalized(&hint, jobs));

    const global_accepted = pool.submitGlobal(7, jobs);
    try std.testing.expect(global_accepted > 0);
    if (global_accepted < workloads.len) {
        var consumed = global_accepted;
        while (consumed < workloads.len) {
            consumed += pool.submitGlobal(7, .{
                .workload = workloads[consumed..],
                .load = loads[consumed..],
            });
        }
    }
    try waitFor(&counter.value, workloads.len * 2);
    try std.testing.expectEqual(@as(usize, 0), pool.getThread(0).queuedJobs());
}

test "a full local queue returns backpressure without losing later work" {
    var config = options(8, 1);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    var gate: Gate = .{};
    errdefer gate.release.store(true, .release);
    var gate_workload = [_]ThreadPool.Workload{.init(&gate, Gate.run)};
    var gate_load = [_]u16{1};
    var hint = ThreadPool.AISF.init(9, 1);
    try std.testing.expectEqual(@as(usize, 1), pool.submitLocalized(&hint, .{
        .workload = &gate_workload,
        .load = &gate_load,
    }));
    while (!gate.entered.load(.acquire)) std.Thread.yield() catch {};

    var counter: Counter = .{};
    var workloads: [8]ThreadPool.Workload = undefined;
    var loads: [8]u16 = undefined;
    fill(&workloads, &loads, &counter);
    // the slot stays held until the callback returns
    try std.testing.expectEqual(@as(usize, workloads.len - 1), pool.submitLocalized(&hint, .{
        .workload = &workloads,
        .load = &loads,
    }));
    try std.testing.expectEqual(@as(usize, 0), pool.submitUnlocalized(.{
        .workload = workloads[0..1],
        .load = loads[0..1],
    }));

    gate.release.store(true, .release);
    try waitFor(&counter.value, workloads.len - 1);
}

test "unlocalized submission accepts caller-owned work" {
    var config = options(64, 2);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    var counter: Counter = .{};
    var workloads: [32]ThreadPool.Workload = undefined;
    var loads: [32]u16 = undefined;
    fill(&workloads, &loads, &counter);
    try std.testing.expectEqual(@as(usize, workloads.len), pool.submitUnlocalized(.{
        .workload = &workloads,
        .load = &loads,
    }));
    try waitFor(&counter.value, workloads.len);
}

const Producer = struct {
    pool: *ThreadPool,
    counter: *Counter,
    identity: u16,
    total: usize,

    fn run(self: *const Producer) void {
        var hint = ThreadPool.AISF.init(self.identity, 1);
        var workloads: [32]ThreadPool.Workload = undefined;
        var loads: [32]u16 = undefined;
        fill(&workloads, &loads, self.counter);

        var sent: usize = 0;
        while (sent < self.total) {
            const remaining = @min(workloads.len, self.total - sent);
            const accepted = self.pool.submitLocalized(&hint, .{
                .workload = workloads[0..remaining],
                .load = loads[0..remaining],
            });
            if (accepted == 0) {
                std.Thread.yield() catch {};
                continue;
            }
            sent += accepted;
        }
    }
};

test "concurrent localized producers deliver every job exactly once" {
    var config = options(64, 4);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();
    pool.setActiveLimit(config.max_threads);
    try std.testing.expectEqual(pool.thread_count, pool.activeThreads());

    var counter: Counter = .{};
    const per_producer: usize = 256;
    const producers = [_]Producer{
        .{ .pool = pool, .counter = &counter, .identity = 11, .total = per_producer },
        .{ .pool = pool, .counter = &counter, .identity = 29, .total = per_producer },
        .{ .pool = pool, .counter = &counter, .identity = 47, .total = per_producer },
    };
    var threads: [producers.len]std.Thread = undefined;
    for (&threads, &producers) |*thread, *producer| {
        thread.* = try std.Thread.spawn(.{}, Producer.run, .{producer});
    }
    for (&threads) |*thread| thread.join();

    try waitFor(&counter.value, per_producer * producers.len);
}

test "queued load blocks shrink until the work completes" {
    var config = shrinkOptions(64);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    var gate: Gate = .{};
    errdefer gate.release.store(true, .release);
    var gate_workload = [_]ThreadPool.Workload{.init(&gate, Gate.run)};
    var gate_load = [_]u16{510};
    var hint = ThreadPool.AISF.init(5, 1);
    try std.testing.expectEqual(@as(usize, 1), pool.submitLocalized(&hint, .{
        .workload = &gate_workload,
        .load = &gate_load,
    }));
    while (!gate.entered.load(.acquire)) std.Thread.yield() catch {};

    std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(3), .awake) catch {};
    try std.testing.expectEqual(@as(u16, 2), pool.activeThreads());

    gate.release.store(true, .release);
    try waitForActive(pool, 1);
    try std.testing.expectEqual(@as(u16, 0), pool.targetThread(1));
}

test "idle shrink converges to one thread and demand grows it back" {
    var config = shrinkOptions(64);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    try std.testing.expectEqual(@as(u16, 2), pool.activeThreads());
    try waitForActive(pool, 1);
    try std.testing.expectEqual(@as(u16, 0), pool.targetThread(1));

    var counter: Counter = .{};
    var workloads: [128]ThreadPool.Workload = undefined;
    var loads: [128]u16 = undefined;
    fill(&workloads, &loads, &counter);
    var hint = ThreadPool.AISF.init(17, 2);
    const jobs: ThreadPool.Jobs = .{ .workload = &workloads, .load = &loads };

    const first = pool.submitLocalized(&hint, jobs);
    try std.testing.expect(first < workloads.len);
    try std.testing.expectEqual(@as(u16, 2), pool.activeThreads());
    try std.testing.expectEqual(@as(u16, 1), pool.targetThread(1));
    // the retired worker's queue is not a spill buffer
    try std.testing.expectEqual(@as(u64, 0), pool.getThread(1).queuedJobs());

    var sent = first;
    var spins: usize = 0;
    while (sent < workloads.len) : (spins += 1) {
        try std.testing.expect(spins < 10_000);
        const accepted = pool.submitLocalized(&hint, .{
            .workload = workloads[sent..],
            .load = loads[sent..],
        });
        if (accepted == 0) {
            std.Thread.yield() catch {};
        } else {
            sent += accepted;
        }
    }
    try waitFor(&counter.value, workloads.len);
}

test "load budget admits an affordable prefix" {
    var config = options(16, 1);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    var counter: Counter = .{};
    var workloads: [2]ThreadPool.Workload = undefined;
    for (&workloads) |*workload| workload.* = .init(&counter, Counter.run);

    const inv_capacity = pool.getThread(0).inv_capacity;
    const raw_load: u16 = @intCast(@max(1, (@as(u64, 256) << 16) / inv_capacity));
    var loads = [_]u16{ raw_load, raw_load };
    var hint = ThreadPool.AISF.init(23, 1);
    const accepted = pool.submitLocalized(&hint, .{
        .workload = &workloads,
        .load = &loads,
    });
    try std.testing.expectEqual(@as(usize, 1), accepted);
    try waitFor(&counter.value, 1);
}

test "active limit bounds and fixed mode" {
    var config = options(16, 4);
    const pool = try ThreadPool.init(std.testing.allocator, std.testing.io, &config);
    defer pool.deinit();

    const thread_count = pool.thread_count;
    try std.testing.expectEqual(@as(u16, 1), pool.activeThreads());
    pool.setActiveLimitBounds(2, 3);
    try std.testing.expectEqual(@min(@as(u16, 2), thread_count), pool.activeThreads());

    pool.setActiveLimit(99);
    try std.testing.expectEqual(thread_count, pool.activeThreads());
    pool.setActiveLimitBounds(0, 99);
    try std.testing.expectEqual(thread_count, pool.activeThreads());

    pool.setActiveLimit(1);
    try std.testing.expectEqual(@as(u16, 1), pool.activeThreads());

    var counter: Counter = .{};
    var workloads: [16]ThreadPool.Workload = undefined;
    var loads: [16]u16 = undefined;
    fill(&workloads, &loads, &counter);
    var hint = ThreadPool.AISF.init(31, 1);
    _ = pool.submitLocalized(&hint, .{
        .workload = &workloads,
        .load = &loads,
    });
    try std.testing.expectEqual(@as(u16, 1), pool.activeThreads());

    pool.enableAutoLimit();
    try std.testing.expectEqual(@as(u16, 1), pool.activeThreads());
}
