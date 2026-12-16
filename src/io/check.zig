//! Smoke check for the io layer. Run it with `zig build check-io`.
//!
//! Each worker thread owns one backend instance. The main thread submits
//! requests through the same queue-plus-wake path the threadpool will use, and
//! the check asserts that continuations run inline on the owning worker.
//!
//! The same source builds for Linux, FreeBSD, macOS, and Windows. Handles are
//! `i32` file descriptors on Unix and `HANDLE` pointers on Windows, and results
//! carry them as `usize` bits.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig").sys;
const Thread = std.Thread;

const request_mod = @import("request.zig");
const Request = request_mod.Request;
const Handle = request_mod.Handle;
const initContinuation = request_mod.initContinuation;
const IoContext = request_mod.IoContext;
const io_driver = @import("driver.zig");
const Driver = io_driver.Driver;
const handle_mod = @import("handle.zig");
const Stream = handle_mod.Stream;
const File = handle_mod.File;
const sidecar_mod = @import("sidecar.zig");
const recv_subscription = @import("recv_subscription.zig");
const accept_subscription = @import("accept_subscription.zig");
const send = @import("send.zig");
const RecvSubscription = recv_subscription.RecvSubscription;
const RecvEvent = recv_subscription.RecvEvent;
const AcceptSubscription = accept_subscription.AcceptSubscription;
const AcceptEvent = accept_subscription.AcceptEvent;
const SendOperation = send.SendOperation;
const SendEvent = send.SendEvent;
const buffer_pool = @import("buffer_pool.zig");

fn handleFromBits(bits: usize) Handle {
    if (comptime builtin.os.tag == .windows) {
        return @ptrFromInt(bits);
    } else {
        return @intCast(bits);
    }
}

fn dispatchCompletion(raw: ?*anyopaque, req: *Request) void {
    const worker: *Worker = @ptrCast(@alignCast(raw.?));
    req.continuation.call(req, io_driver.context(&worker.driver, worker, 0));
}

fn dispatchRecvEvent(raw: ?*anyopaque, sub: *RecvSubscription, event: RecvEvent) void {
    const worker: *Worker = @ptrCast(@alignCast(raw.?));
    sub.deliver(event, io_driver.context(&worker.driver, worker, 0));
}

fn dispatchAcceptEvent(raw: ?*anyopaque, sub: *AcceptSubscription, event: AcceptEvent) void {
    const worker: *Worker = @ptrCast(@alignCast(raw.?));
    sub.deliver(event, io_driver.context(&worker.driver, worker, 0));
}

fn dispatchSendEvent(raw: ?*anyopaque, op: *SendOperation, event: SendEvent) void {
    const worker: *Worker = @ptrCast(@alignCast(raw.?));
    op.deliver(event, io_driver.context(&worker.driver, worker, 0));
}

const Task = struct {
    next: ?*Task = null,
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, worker: *Worker) void,
    done: std.atomic.Value(bool) = .init(false),
};

const Worker = struct {
    driver: Driver = .{},
    id: Thread.Id = undefined,
    ready: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    queue: std.atomic.Value(?*Request) = .init(null),
    tasks: std.atomic.Value(?*Task) = .init(null),
    sidecar: ?*sidecar_mod.Sidecar = null,
    thread: ?Thread = null,

    fn start(self: *Worker) !void {
        self.thread = try Thread.spawn(.{}, Worker.run, .{self});
    }

    fn run(self: *Worker) void {
        self.id = Thread.getCurrentId();
        self.driver.init(.{
            .dispatch = .{
                .ctx = self,
                .func = dispatchCompletion,
                .recv = dispatchRecvEvent,
                .accept = dispatchAcceptEvent,
                .send = dispatchSendEvent,
            },
            .sidecar = self.sidecar,
        }) catch @panic("io driver init failed");
        defer self.driver.deinit();
        self.ready.store(true, .release);

        while (!self.stop.load(.acquire)) {
            self.drainTasks();
            self.drain();
            _ = self.driver.wait(20 * std.time.ns_per_ms);
        }
    }

    fn drainTasks(self: *Worker) void {
        var maybe = self.tasks.swap(null, .acq_rel);
        var ordered: ?*Task = null;
        while (maybe) |task| {
            const next = task.next;
            task.next = ordered;
            ordered = task;
            maybe = next;
        }
        while (ordered) |task| {
            const next = task.next;
            task.next = null;
            task.func(task.ctx, self);
            task.done.store(true, .release);
            ordered = next;
        }
    }

    fn call(self: *Worker, task: *Task) void {
        var head = self.tasks.load(.acquire);
        while (true) {
            task.next = head;
            head = self.tasks.cmpxchgWeak(head, task, .acq_rel, .acquire) orelse break;
        }
        self.driver.wake();
    }

    fn drain(self: *Worker) void {
        // The Treiber stack pops newest first, so we reverse the list to keep
        // submission order.
        var maybe = self.queue.swap(null, .acq_rel);
        var ordered: ?*Request = null;
        while (maybe) |req| {
            const next = req.next;
            req.next = ordered;
            ordered = req;
            maybe = next;
        }
        while (ordered) |req| {
            const next = req.next;
            req.next = null;
            self.driver.submit(req);
            ordered = next;
        }
    }

    fn submit(self: *Worker, req: *Request) void {
        var head = self.queue.load(.acquire);
        while (true) {
            req.next = head;
            head = self.queue.cmpxchgWeak(head, req, .acq_rel, .acquire) orelse break;
        }
        self.driver.wake();
    }

    fn waitReady(self: *Worker) void {
        while (!self.ready.load(.acquire)) Thread.yield() catch {};
    }

    fn shutdown(self: *Worker) void {
        self.stop.store(true, .release);
        self.driver.wake();
        if (self.thread) |t| t.join();
    }
};

const RecvProbe = struct {
    done: std.atomic.Value(bool) = .init(false),
    thread_id: ?Thread.Id = null,
    ok: bool = false,
    /// Transfer count, or the handle bits for open/accept operations.
    bytes: usize = 0,
    errored: bool = false,
    canceled: bool = false,
    error_value: ?anyerror = null,

    fn onComplete(ctx: *anyopaque, req: *Request, io: IoContext) void {
        _ = io;
        const self: *RecvProbe = @ptrCast(@alignCast(ctx));
        self.thread_id = Thread.getCurrentId();
        const maybe_error = req.errorOrNull();
        self.errored = maybe_error != null;
        self.error_value = maybe_error;
        self.canceled = maybe_error != null and maybe_error.? == error.Canceled;
        if (req.bytes()) |n| {
            self.ok = true;
            self.bytes = n;
        }
        self.done.store(true, .release);
    }
};

const SubProbe = struct {
    sub: RecvSubscription = undefined,
    data_count: std.atomic.Value(u32) = .init(0),
    terminal_done: std.atomic.Value(bool) = .init(false),
    terminal: ?recv_subscription.Terminal = null,
    data: [2][32]u8 = undefined,
    lens: [2]usize = .{ 0, 0 },
    callback_worker: ?*Worker = null,

    fn onEvent(ctx: *anyopaque, sub: *RecvSubscription, event: RecvEvent, io: IoContext) void {
        _ = sub;
        const self: *SubProbe = @ptrCast(@alignCast(ctx));
        self.callback_worker = @ptrCast(@alignCast(io.worker.?));
        switch (event) {
            .data => |lease| {
                const index: usize = self.data_count.load(.acquire);
                if (index < self.data.len) {
                    const n = @min(lease.data.len, self.data[index].len);
                    @memcpy(self.data[index][0..n], lease.data[0..n]);
                    self.lens[index] = n;
                    self.data_count.store(@intCast(index + 1), .release);
                }
                lease.release(io);
            },
            .terminal => |terminal| {
                self.terminal = terminal;
                self.terminal_done.store(true, .release);
            },
        }
    }
};

const SubStart = struct {
    probe: *SubProbe,
    pool: *buffer_pool.Pool,
    fd: Handle,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *SubStart = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        self.probe.sub = RecvSubscription.init(self.fd, 0, self.pool, self.probe, SubProbe.onEvent);
        io_driver.startRecv(io, &self.probe.sub) catch |err| {
            self.result = err;
        };
    }
};

const SubCancel = struct {
    probe: *SubProbe,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *SubCancel = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        io_driver.cancelRecv(io, &self.probe.sub) catch |err| {
            self.result = err;
        };
    }
};

const AcceptProbe = struct {
    sub: AcceptSubscription = undefined,
    accepted_count: std.atomic.Value(u32) = .init(0),
    accepted: [4]Handle = undefined,
    terminal_done: std.atomic.Value(bool) = .init(false),
    terminal: ?accept_subscription.Terminal = null,
    callback_worker: ?*Worker = null,

    fn onEvent(ctx: *anyopaque, sub: *AcceptSubscription, event: AcceptEvent, io: IoContext) void {
        _ = sub;
        const self: *AcceptProbe = @ptrCast(@alignCast(ctx));
        self.callback_worker = @ptrCast(@alignCast(io.worker.?));
        switch (event) {
            .accepted => |handle| {
                const index: usize = self.accepted_count.load(.acquire);
                if (index < self.accepted.len) self.accepted[index] = handle;
                self.accepted_count.store(@intCast(index + 1), .release);
            },
            .terminal => |terminal| {
                self.terminal = terminal;
                self.terminal_done.store(true, .release);
            },
        }
    }
};

const AcceptStart = struct {
    probe: *AcceptProbe,
    fd: Handle,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *AcceptStart = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        self.probe.sub = AcceptSubscription.init(self.fd, self.probe, AcceptProbe.onEvent);
        io_driver.startAccept(io, &self.probe.sub) catch |err| {
            self.result = err;
        };
    }
};

const AcceptCancel = struct {
    probe: *AcceptProbe,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *AcceptCancel = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        io_driver.cancelAccept(io, &self.probe.sub) catch |err| {
            self.result = err;
        };
    }
};

const SubMigrate = struct {
    target: *Worker,
    moved: usize = 0,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *SubMigrate = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        const target_io = io_driver.context(&self.target.driver, self.target, 0);
        self.moved = io_driver.migrateRecv(io, target_io) catch |err| blk: {
            self.result = err;
            break :blk 0;
        };
    }
};

/// Submit a one-shot request and immediately try recv migration on the same
/// worker. The request is pending when migration runs, so IOCP has to defer.
const BusyMigrate = struct {
    req: *Request,
    target: *Worker,
    moved: usize = 0,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *BusyMigrate = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        io.submit(self.req);
        const target_io = io_driver.context(&self.target.driver, self.target, 0);
        self.moved = io_driver.migrateRecv(io, target_io) catch |err| blk: {
            self.result = err;
            break :blk 0;
        };
    }
};

/// Re-arm a drained subscription on the target worker, like the pool command
/// does after the source terminal.
const SubRearm = struct {
    probe: *SubProbe,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *SubRearm = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        const sub = &self.probe.sub;
        sub.lock();
        sub.state = .idle;
        sub.owner = io;
        sub.migrate_to = null;
        sub.pending_terminal = null;
        sub.event_next = null;
        sub.next = null;
        sub.incoming_next = null;
        sub.unlock();
        io_driver.startRecv(io, sub) catch |err| {
            self.result = err;
        };
    }
};

const AcceptMigrate = struct {
    target: *Worker,
    moved: usize = 0,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *AcceptMigrate = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        const target_io = io_driver.context(&self.target.driver, self.target, 0);
        self.moved = io_driver.migrateAccept(io, target_io) catch |err| blk: {
            self.result = err;
            break :blk 0;
        };
    }
};

const AcceptRearm = struct {
    probe: *AcceptProbe,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *AcceptRearm = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        const sub = &self.probe.sub;
        sub.lock();
        sub.state = .idle;
        sub.owner = io;
        sub.migrate_to = null;
        sub.pending_terminal = null;
        sub.event_next = null;
        sub.next = null;
        sub.incoming_next = null;
        sub.unlock();
        io_driver.startAccept(io, sub) catch |err| {
            self.result = err;
        };
    }
};

const SendProbe = struct {
    op: SendOperation = undefined,
    batch_count: std.atomic.Value(u32) = .init(0),
    batches: [8]send.Batch = undefined,
    terminal_done: std.atomic.Value(bool) = .init(false),
    terminal: ?send.Terminal = null,
    callback_worker: ?*Worker = null,

    fn onEvent(ctx: *anyopaque, op: *SendOperation, event: SendEvent, io: IoContext) void {
        const self: *SendProbe = @ptrCast(@alignCast(ctx));
        self.callback_worker = @ptrCast(@alignCast(io.worker.?));
        switch (event) {
            .batch => |batch| {
                const index: usize = self.batch_count.load(.acquire);
                if (index < self.batches.len) self.batches[index] = batch;
                self.batch_count.store(@intCast(index + 1), .release);
                for (op.leases[batch.first .. batch.first + batch.count]) |lease| lease.release();
            },
            .terminal => |terminal| {
                for (op.leases[terminal.consumed..]) |lease| lease.release();
                self.terminal = terminal;
                self.terminal_done.store(true, .release);
            },
        }
    }
};

const SendStart = struct {
    probe: *SendProbe,
    pool: *buffer_pool.Pool,
    fd: Handle,
    leases: []const send.OutBuffer,
    fallback: bool = false,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *SendStart = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        self.probe.op = SendOperation.init(self.fd, self.pool, self.leases, self.probe, SendProbe.onEvent);
        const start_result = if (self.fallback)
            io_driver.startSendFallback(io, &self.probe.op)
        else
            io_driver.startSend(io, &self.probe.op);
        start_result catch |err| {
            self.result = err;
        };
    }
};

const SendCancel = struct {
    probe: *SendProbe,
    result: ?anyerror = null,

    fn run(ctx: *anyopaque, worker: *Worker) void {
        const self: *SendCancel = @ptrCast(@alignCast(ctx));
        const io = io_driver.context(&worker.driver, worker, 0);
        io_driver.cancelSend(io, &self.probe.op) catch |err| {
            self.result = err;
        };
    }
};

const TimerProbe = struct {
    done: std.atomic.Value(bool) = .init(false),
    thread_id: ?Thread.Id = null,
    failed: bool = false,

    fn onComplete(ctx: *anyopaque, req: *Request, io: IoContext) void {
        _ = io;
        const self: *TimerProbe = @ptrCast(@alignCast(ctx));
        self.thread_id = Thread.getCurrentId();
        self.failed = req.errorOrNull() != null;
        self.done.store(true, .release);
    }
};

fn makePair(fds: *[2]Handle) !void {
    fds.* = try sys.makeSocketPair();
}

fn waitFor(flag: *const std.atomic.Value(bool)) void {
    while (!flag.load(.acquire)) Thread.yield() catch {};
}

fn waitForRounds(flag: *const std.atomic.Value(bool), max_rounds: usize) bool {
    var rounds: usize = 0;
    while (!flag.load(.acquire)) : (rounds += 1) {
        if (rounds >= max_rounds) return false;
        Thread.yield() catch {};
    }
    return true;
}

fn waitCountFor(count: *const std.atomic.Value(u32), target: u32, max_rounds: usize) bool {
    var rounds: usize = 0;
    while (count.load(.acquire) < target) : (rounds += 1) {
        if (rounds >= max_rounds) return false;
        Thread.yield() catch {};
    }
    return true;
}

fn awaitRequest(worker: *Worker, req: *Request, probe: *RecvProbe) void {
    worker.submit(req);
    waitFor(&probe.done);
}

const TcpListener = struct {
    fd: Handle,
    stream: Stream,
};

fn openTcpListener(worker: *Worker, port: u16) !TcpListener {
    const address: request_mod.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };

    var open_probe: RecvProbe = .{};
    var open_req: Request = .{
        .op = .{ .net_open = .{ .domain = .ipv4, .kind = .stream } },
        .continuation = initContinuation(&open_probe, RecvProbe.onComplete),
    };
    awaitRequest(worker, &open_req, &open_probe);
    if (open_probe.errored) return open_probe.error_value orelse error.OpenFailed;
    const fd = handleFromBits(open_probe.bytes);
    const stream = Stream.fromCompletion(fd, &open_req);

    var bind_probe: RecvProbe = .{};
    var bind_req: Request = undefined;
    stream.fillBind(&bind_req, address, initContinuation(&bind_probe, RecvProbe.onComplete));
    awaitRequest(worker, &bind_req, &bind_probe);
    if (bind_probe.errored) {
        sys.closeFd(fd);
        return bind_probe.error_value orelse error.BindFailed;
    }

    var listen_probe: RecvProbe = .{};
    var listen_req: Request = undefined;
    stream.fillListen(&listen_req, 8, initContinuation(&listen_probe, RecvProbe.onComplete));
    awaitRequest(worker, &listen_req, &listen_probe);
    if (listen_probe.errored) {
        sys.closeFd(fd);
        return listen_probe.error_value orelse error.ListenFailed;
    }
    return .{ .fd = fd, .stream = stream };
}

fn connectTcpClient(worker: *Worker, address: request_mod.Address) !Handle {
    var open_probe: RecvProbe = .{};
    var open_req: Request = .{
        .op = .{ .net_open = .{ .domain = .ipv4, .kind = .stream } },
        .continuation = initContinuation(&open_probe, RecvProbe.onComplete),
    };
    awaitRequest(worker, &open_req, &open_probe);
    if (open_probe.errored) return open_probe.error_value orelse error.OpenFailed;
    const fd = handleFromBits(open_probe.bytes);
    const stream = Stream.fromCompletion(fd, &open_req);

    var connect_probe: RecvProbe = .{};
    var connect_req: Request = undefined;
    stream.fillConnect(&connect_req, address, initContinuation(&connect_probe, RecvProbe.onComplete));
    awaitRequest(worker, &connect_req, &connect_probe);
    if (connect_probe.errored) {
        sys.closeFd(fd);
        return connect_probe.error_value orelse error.ConnectFailed;
    }
    return fd;
}

pub fn main() !void {
    var failures: usize = 0;
    // We probe the Linux backend before deciding whether file io needs a sidecar.
    const needs_sidecar = io_driver.needsSidecar();
    const caps = io_driver.capabilities();
    std.debug.print("backend: {s} sidecar={}\n", .{ io_driver.backendName(), needs_sidecar });
    std.debug.print(
        "capabilities: pbuf_ring={} multishot_recv={} multishot_accept={} send_bundle={} msg_ring={} migration={}\n",
        .{
            caps.pbuf_ring,
            caps.multishot_recv,
            caps.multishot_accept,
            caps.send_bundle,
            caps.msg_ring,
            caps.subscription_migration,
        },
    );

    var workers: [2]Worker = .{ .{}, .{} };
    var pairs: [2][2]Handle = undefined;
    for (&pairs) |*pair| try makePair(pair);
    defer for (&pairs) |pair| {
        sys.closeFd(pair[0]);
        sys.closeFd(pair[1]);
    };

    // File io needs the sidecar on epoll and kqueue. io_uring and IOCP do it
    // natively.
    var sidecar_instance: ?*sidecar_mod.Sidecar = null;
    if (needs_sidecar) {
        sidecar_instance = try sidecar_mod.Sidecar.init(std.heap.page_allocator, 4);
    }
    defer if (sidecar_instance) |pool| pool.deinit();
    for (&workers) |*worker| worker.sidecar = sidecar_instance;

    for (&workers) |*worker| try worker.start();
    for (&workers) |*worker| worker.waitReady();
    defer for (&workers) |*worker| worker.shutdown();

    const messages = [2][]const u8{ "io-first", "io-second" };

    var probes: [2]RecvProbe = .{ .{}, .{} };
    var buffers: [2][64]u8 = undefined;
    var reqs: [2]Request = undefined;
    for (&reqs, 0..) |*req, i| {
        const stream = Stream.init(pairs[i][0], &workers[i].driver);
        stream.fillRecv(req, &buffers[i], initContinuation(&probes[i], RecvProbe.onComplete));
        std.debug.print("main: submit recv to worker {d}\n", .{i});
        workers[i].submit(req);
        _ = sys.writeFd(pairs[i][1], messages[i]);
    }

    for (&probes) |*probe| waitFor(&probe.done);
    for (&probes, 0..) |*probe, i| {
        const bytes = @min(probe.bytes, buffers[i].len);
        std.debug.print(
            "worker {d}: bytes={d} thread_match={} data='{s}'\n",
            .{ i, probe.bytes, probe.thread_id.? == workers[i].id, buffers[i][0..bytes] },
        );
        if (!probe.ok or probe.bytes != messages[i].len) failures += 1;
        if (!std.mem.eql(u8, buffers[i][0..bytes], messages[i])) failures += 1;
        if (probe.thread_id.? != workers[i].id) failures += 1;
    }

    // We run a timer through the same driver to cover timeout handling and
    // per-request scratch that has to outlive submission.
    var timer_probe: TimerProbe = .{};
    var timer_req: Request = .{
        .op = .{ .timer = .{ .duration_ns = 2 * std.time.ns_per_ms } },
        .continuation = initContinuation(&timer_probe, TimerProbe.onComplete),
    };
    std.debug.print("main: submit 2ms timer to worker 0\n", .{});
    workers[0].submit(&timer_req);
    waitFor(&timer_probe.done);
    std.debug.print(
        "worker 0: timer fired thread_match={} failed={}\n",
        .{ timer_probe.thread_id.? == workers[0].id, timer_probe.failed },
    );
    if (timer_probe.thread_id.? != workers[0].id) failures += 1;
    if (timer_probe.failed) failures += 1;

    // We test forwarding. On backends that bind handles to a worker, an op
    // submitted on another worker has to reach the handle's owner and complete
    // there.
    if (io_driver.needsOwnerRouting()) {
        var forward_probe: RecvProbe = .{};
        var forward_buf: [64]u8 = undefined;
        var forward_req: Request = undefined;
        const forward_stream = Stream.init(pairs[0][0], &workers[0].driver);
        forward_stream.fillRecv(&forward_req, &forward_buf, initContinuation(&forward_probe, RecvProbe.onComplete));
        std.debug.print("main: submit worker 0 stream recv through worker 1\n", .{});
        workers[1].submit(&forward_req);
        _ = sys.writeFd(pairs[0][1], "forwarded");
        waitFor(&forward_probe.done);
        const forward_bytes = @min(forward_probe.bytes, forward_buf.len);
        std.debug.print(
            "forwarded: bytes={d} owner_match={} data={s}\n",
            .{ forward_probe.bytes, forward_probe.thread_id.? == workers[0].id, forward_buf[0..forward_bytes] },
        );
        if (!forward_probe.ok or forward_probe.bytes != 9) failures += 1;
        if (!std.mem.eql(u8, forward_buf[0..forward_bytes], "forwarded")) failures += 1;
        if (forward_probe.thread_id.? != workers[0].id) failures += 1;
    }

    // We test cancellation. A pending recv resumes with error.Canceled. The
    // cancel is submitted on the same worker that owns the recv here.
    {
        var cancel_pair: [2]Handle = undefined;
        try makePair(&cancel_pair);
        var target_probe: RecvProbe = .{};
        var target_buf: [32]u8 = undefined;
        var target_req: Request = undefined;
        const target_stream = Stream.init(cancel_pair[0], &workers[0].driver);
        target_stream.fillRecv(&target_req, &target_buf, initContinuation(&target_probe, RecvProbe.onComplete));

        var cancel_probe: RecvProbe = .{};
        var cancel_req: Request = .{
            .op = .{ .cancel = .{ .target = &target_req } },
            .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
            .route = target_stream.route,
        };
        workers[0].submit(&target_req);
        std.debug.print("main: cancel a pending recv\n", .{});
        workers[0].submit(&cancel_req);
        waitFor(&target_probe.done);
        waitFor(&cancel_probe.done);
        std.debug.print(
            "cancel: target_canceled={} target_errored={} cancel_ok={} thread_match={}\n",
            .{
                target_probe.canceled,
                target_probe.errored,
                !cancel_probe.errored,
                cancel_probe.thread_id.? == workers[0].id,
            },
        );
        if (!target_probe.canceled) failures += 1;
        if (!target_probe.errored) failures += 1;
        if (cancel_probe.errored) failures += 1;
        if (cancel_probe.thread_id.? != workers[0].id) failures += 1;
        sys.closeFd(cancel_pair[0]);
        sys.closeFd(cancel_pair[1]);
    }

    // We cancel before the target reaches its owner. The target still has to
    // end with error.Canceled, and the cancel cannot be lost.
    {
        var pair: [2]Handle = undefined;
        try makePair(&pair);
        var target_probe: RecvProbe = .{};
        var target_buf: [16]u8 = undefined;
        var target_req: Request = undefined;
        const target_stream = Stream.init(pair[0], &workers[0].driver);
        target_stream.fillRecv(&target_req, &target_buf, initContinuation(&target_probe, RecvProbe.onComplete));

        var cancel_probe: RecvProbe = .{};
        var cancel_req: Request = .{
            .op = .{ .cancel = .{ .target = &target_req } },
            .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
        };
        workers[0].submit(&cancel_req);
        workers[0].submit(&target_req);
        waitFor(&target_probe.done);
        waitFor(&cancel_probe.done);
        std.debug.print(
            "cancel-before-submit: target_canceled={} cancel_ok={}\n",
            .{ target_probe.canceled, !cancel_probe.errored },
        );
        if (!target_probe.canceled or !target_probe.errored) failures += 1;
        if (cancel_probe.errored) failures += 1;
        if (target_probe.thread_id.? != workers[0].id) failures += 1;
        sys.closeFd(pair[0]);
        sys.closeFd(pair[1]);
    }

    // We submit a cancel on another worker and require it to reach the worker
    // that owns the target. Routed backends forward by handle owner, and
    // io_uring forwards the cancel to the ring that accepted the target. Both
    // have to win regardless of which request arrives first.
    {
        var pair: [2]Handle = undefined;
        try makePair(&pair);
        var target_probe: RecvProbe = .{};
        var target_buf: [16]u8 = undefined;
        var target_req: Request = undefined;
        const target_stream = Stream.init(pair[0], &workers[0].driver);
        target_stream.fillRecv(&target_req, &target_buf, initContinuation(&target_probe, RecvProbe.onComplete));

        var cancel_probe: RecvProbe = .{};
        var cancel_req: Request = .{
            .op = .{ .cancel = .{ .target = &target_req } },
            .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
        };
        workers[0].submit(&target_req);
        // We wait until the target is pending so this test exercises the
        // forwarding path, not the cancel-before-publish fast path that
        // completes the cancel on the submitting worker.
        while (target_req.getState() != .pending) Thread.yield() catch {};
        workers[1].submit(&cancel_req);
        waitFor(&target_probe.done);
        waitFor(&cancel_probe.done);
        std.debug.print(
            "cancel-cross-worker: target_canceled={} cancel_ok={} owner_match={}\n",
            .{
                target_probe.canceled,
                !cancel_probe.errored,
                cancel_probe.thread_id.? == workers[0].id,
            },
        );
        if (!target_probe.canceled or !target_probe.errored) failures += 1;
        if (cancel_probe.errored) failures += 1;
        if (target_probe.thread_id.? != workers[0].id) failures += 1;
        if (cancel_probe.thread_id.? != workers[0].id) failures += 1;
        sys.closeFd(pair[0]);
        sys.closeFd(pair[1]);
    }

    // We arm a pending one-shot accept on a listener with no connection. On
    // older io_uring kernels this is the readiness-retry state, on other
    // backends the accept is armed on the listener.
    {
        const port: u16 = @intCast(50000 + ((@as(u32, sys.processId()) + 73) % 3000));
        if (openTcpListener(&workers[0], port)) |listener| {
            defer sys.closeFd(listener.fd);
            var target_probe: RecvProbe = .{};
            var target_req: Request = undefined;
            listener.stream.fillAccept(&target_req, initContinuation(&target_probe, RecvProbe.onComplete));
            workers[0].submit(&target_req);
            while (target_req.getState() != .pending) Thread.yield() catch {};
            // We let the accept reach its wait state before cancelling.
            var spins: usize = 0;
            while (spins < 100_000) : (spins += 1) Thread.yield() catch {};
            var cancel_probe: RecvProbe = .{};
            var cancel_req: Request = .{
                .op = .{ .cancel = .{ .target = &target_req } },
                .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
                .route = listener.stream.route,
            };
            workers[1].submit(&cancel_req);
            waitFor(&target_probe.done);
            waitFor(&cancel_probe.done);
            std.debug.print(
                "cancel-accept: target_canceled={} cancel_ok={} owner_match={}\n",
                .{
                    target_probe.canceled,
                    !cancel_probe.errored,
                    cancel_probe.thread_id.? == workers[0].id,
                },
            );
            if (!target_probe.canceled or !target_probe.errored) failures += 1;
            if (cancel_probe.errored) failures += 1;
            if (cancel_probe.thread_id.? != workers[0].id) failures += 1;
        } else |err| {
            std.debug.print("cancel-accept: listener setup failed err={s}\n", .{@errorName(err)});
            failures += 1;
        }
    }

    // We race target submission against a cancel from another worker. There is
    // no data to receive, so the target has to end canceled whether the cancel
    // sees it unsubmitted, queued, or already pending. This exercises both
    // sides of the publication/flag handshake on io_uring.
    {
        var pair: [2]Handle = undefined;
        try makePair(&pair);
        var target_buf: [16]u8 = undefined;
        const target_stream = Stream.init(pair[0], &workers[0].driver);
        var lost: usize = 0;
        for (0..64) |iter| {
            var target_probe: RecvProbe = .{};
            var target_req: Request = undefined;
            target_stream.fillRecv(&target_req, &target_buf, initContinuation(&target_probe, RecvProbe.onComplete));
            var cancel_probe: RecvProbe = .{};
            var cancel_req: Request = .{
                .op = .{ .cancel = .{ .target = &target_req } },
                .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
            };
            if (iter % 2 == 0) {
                workers[0].submit(&target_req);
                workers[1].submit(&cancel_req);
            } else {
                workers[1].submit(&cancel_req);
                workers[0].submit(&target_req);
            }
            waitFor(&target_probe.done);
            waitFor(&cancel_probe.done);
            if (!target_probe.canceled) lost += 1;
            if (cancel_probe.errored) lost += 1;
        }
        std.debug.print("cancel-race: iterations=64 lost={d}\n", .{lost});
        if (lost != 0) failures += 1;
        sys.closeFd(pair[0]);
        sys.closeFd(pair[1]);
    }

    // We run a standing multishot recv with a tiered slab pool and
    // worker-local pbuf group. The second message relies on the first lease
    // being returned and the group being replenished. Cancellation ends with
    // error.Canceled, and the group is torn down with no slabs leaked.
    if (caps.multishot_recv) {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 16, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer {
            sys.closeFd(pair[0]);
            sys.closeFd(pair[1]);
        }

        var probe: SubProbe = .{};
        var start = SubStart{ .probe = &probe, .pool = pool, .fd = pair[0] };
        var start_task = Task{ .ctx = &start, .func = SubStart.run };
        workers[0].call(&start_task);
        waitFor(&start_task.done);

        if (start.result) |err| {
            std.debug.print("multishot-recv: start failed err={s}\n", .{@errorName(err)});
            failures += 1;
        } else {
            _ = sys.writeFd(pair[1], "first");
            while (probe.data_count.load(.acquire) < 1) Thread.yield() catch {};
            _ = sys.writeFd(pair[1], "second");
            while (probe.data_count.load(.acquire) < 2) Thread.yield() catch {};

            var cancel = SubCancel{ .probe = &probe };
            var cancel_task = Task{ .ctx = &cancel, .func = SubCancel.run };
            // We cancel from another worker. The call forwards to the
            // subscription owner.
            workers[1].call(&cancel_task);
            waitFor(&cancel_task.done);
            while (!probe.terminal_done.load(.acquire)) Thread.yield() catch {};

            var terminal_ok = false;
            if (probe.terminal) |terminal| {
                switch (terminal) {
                    .err => |err| terminal_ok = err == error.Canceled,
                    .ok => {},
                }
            }
            const first_ok = std.mem.eql(u8, probe.data[0][0..probe.lens[0]], "first");
            const second_ok = std.mem.eql(u8, probe.data[1][0..probe.lens[1]], "second");
            const owner_ok = probe.callback_worker == &workers[0];
            std.debug.print(
                "multishot-recv: data1={} data2={} terminal_canceled={} owner_match={} cancel_ok={}\n",
                .{ first_ok, second_ok, terminal_ok, owner_ok, cancel.result == null },
            );
            if (!first_ok or !second_ok) failures += 1;
            if (!terminal_ok) failures += 1;
            if (!owner_ok) failures += 1;
            if (cancel.result != null) failures += 1;
        }
    }

    // For subscription migration, we drain a standing recv on worker 0 and
    // re-arm it on worker 1. The source terminal is Canceled, the next message
    // arrives on the new owner, and a cross-worker cancel ends it there.
    if (caps.subscription_migration and caps.multishot_recv) {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 16, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer {
            sys.closeFd(pair[0]);
            sys.closeFd(pair[1]);
        }

        var probe: SubProbe = .{};
        const old_owner_stream = Stream.init(pair[0], &workers[0].driver);
        var start = SubStart{ .probe = &probe, .pool = pool, .fd = pair[0] };
        var start_task = Task{ .ctx = &start, .func = SubStart.run };
        workers[0].call(&start_task);
        _ = waitForRounds(&start_task.done, 10_000_000);

        var migration_ok = start.result == null and start_task.done.load(.acquire);
        if (!migration_ok) {
            std.debug.print("migrate-recv: start failed err={s}\n", .{@errorName(start.result orelse error.TimedOut)});
            failures += 1;
        } else {
            _ = sys.writeFd(pair[1], "first");
            migration_ok = migration_ok and waitCountFor(&probe.data_count, 1, 10_000_000);
            migration_ok = migration_ok and probe.callback_worker == &workers[0];

            var migrate = SubMigrate{ .target = &workers[1] };
            var migrate_task = Task{ .ctx = &migrate, .func = SubMigrate.run };
            workers[0].call(&migrate_task);
            _ = waitForRounds(&migrate_task.done, 10_000_000);
            const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);
            var terminal_canceled = false;
            if (probe.terminal) |terminal| {
                switch (terminal) {
                    .err => |err| terminal_canceled = err == error.Canceled,
                    .ok => {},
                }
            }
            const source_ok = migrate.result == null and migrate.moved == 1 and terminal_seen and terminal_canceled;

            // If another overlapped op starts before the target arms,
            // reassociation has to fail with CompletionPortBusy and succeed
            // once that op completes.
            var reassoc_busy_ok: ?bool = null;
            if (io_driver.backend_kind == .iocp) {
                reassoc_busy_ok = false;
                var busy_probe: RecvProbe = .{};
                var busy_buf: [32]u8 = undefined;
                var busy_req: Request = undefined;
                old_owner_stream.fillRecv(
                    &busy_req,
                    &busy_buf,
                    initContinuation(&busy_probe, RecvProbe.onComplete),
                );
                workers[0].submit(&busy_req);
                var busy_spins: usize = 0;
                while (busy_req.getState() != .pending and busy_spins < 10_000_000) : (busy_spins += 1) {
                    Thread.yield() catch {};
                }
                const busy_pending = busy_req.getState() == .pending;

                var blocked_rearm = SubRearm{ .probe = &probe };
                var blocked_task = Task{ .ctx = &blocked_rearm, .func = SubRearm.run };
                workers[1].call(&blocked_task);
                _ = waitForRounds(&blocked_task.done, 10_000_000);
                const blocked_busy = blocked_task.done.load(.acquire) and
                    blocked_rearm.result != null and
                    blocked_rearm.result.? == error.CompletionPortBusy;

                var busy_cancel_probe: RecvProbe = .{};
                var busy_cancel_req: Request = .{
                    .op = .{ .cancel = .{ .target = &busy_req } },
                    .continuation = initContinuation(&busy_cancel_probe, RecvProbe.onComplete),
                    .route = old_owner_stream.route,
                };
                workers[0].submit(&busy_cancel_req);
                const busy_canceled = waitForRounds(&busy_probe.done, 10_000_000);
                _ = waitForRounds(&busy_cancel_probe.done, 10_000_000);
                reassoc_busy_ok = busy_pending and blocked_busy and busy_canceled and busy_probe.canceled;
            }

            probe.terminal_done.store(false, .release);
            var rearm = SubRearm{ .probe = &probe };
            var rearm_task = Task{ .ctx = &rearm, .func = SubRearm.run };
            workers[1].call(&rearm_task);
            _ = waitForRounds(&rearm_task.done, 10_000_000);

            var target_ok = rearm.result == null and rearm_task.done.load(.acquire);
            if (target_ok) {
                _ = sys.writeFd(pair[1], "second");
                target_ok = waitCountFor(&probe.data_count, 2, 10_000_000) and target_ok;
            }
            const data_ok = target_ok and
                std.mem.eql(u8, probe.data[0][0..probe.lens[0]], "first") and
                std.mem.eql(u8, probe.data[1][0..probe.lens[1]], "second") and
                probe.callback_worker == &workers[1];

            var cancel = SubCancel{ .probe = &probe };
            var cancel_task = Task{ .ctx = &cancel, .func = SubCancel.run };
            workers[0].call(&cancel_task);
            _ = waitForRounds(&cancel_task.done, 10_000_000);
            const end_seen = waitForRounds(&probe.terminal_done, 10_000_000);
            var end_canceled = false;
            if (probe.terminal) |terminal| {
                switch (terminal) {
                    .err => |err| end_canceled = err == error.Canceled,
                    .ok => {},
                }
            }
            const end_owner_ok = probe.callback_worker == &workers[1];

            // A one-shot op through the Stream that still names the old owner
            // has to reach the handle's current owner after reassociation.
            var stale_probe: RecvProbe = .{};
            var stale_buf: [32]u8 = undefined;
            var stale_req: Request = undefined;
            old_owner_stream.fillRecv(
                &stale_req,
                &stale_buf,
                initContinuation(&stale_probe, RecvProbe.onComplete),
            );
            workers[0].submit(&stale_req);
            _ = sys.writeFd(pair[1], "third");
            const stale_seen = waitForRounds(&stale_probe.done, 10_000_000);
            const stale_n = @min(stale_probe.bytes, stale_buf.len);
            const stale_owner_ok = if (io_driver.backend_kind == .iocp)
                stale_probe.thread_id == workers[1].id
            else
                true;
            const stale_ok = stale_seen and !stale_probe.errored and stale_probe.ok and
                stale_probe.bytes == "third".len and
                std.mem.eql(u8, stale_buf[0..stale_n], "third") and
                stale_owner_ok;

            // A cancel whose target and route still name the old worker has to
            // resolve the handle's current owner too.
            var stale_cancel_ok: ?bool = null;
            if (io_driver.backend_kind == .iocp) {
                stale_cancel_ok = false;
                var pending_probe: RecvProbe = .{};
                var pending_buf: [32]u8 = undefined;
                var pending_req: Request = undefined;
                old_owner_stream.fillRecv(
                    &pending_req,
                    &pending_buf,
                    initContinuation(&pending_probe, RecvProbe.onComplete),
                );
                workers[0].submit(&pending_req);
                var spins: usize = 0;
                while (pending_req.getState() != .pending and spins < 10_000_000) : (spins += 1) {
                    Thread.yield() catch {};
                }
                const became_pending = pending_req.getState() == .pending;

                var cancel_probe: RecvProbe = .{};
                var cancel_req: Request = .{
                    .op = .{ .cancel = .{ .target = &pending_req } },
                    .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
                    .route = old_owner_stream.route,
                };
                workers[0].submit(&cancel_req);
                const pending_seen = waitForRounds(&pending_probe.done, 10_000_000);
                const cancel_seen = waitForRounds(&cancel_probe.done, 10_000_000);
                stale_cancel_ok = became_pending and pending_seen and pending_probe.canceled and
                    cancel_seen and !cancel_probe.errored and
                    cancel_probe.thread_id == workers[1].id;
            }

            // A finite send started from the stale worker cannot keep its
            // fallback host there after the handle moved. IOCP has to reject
            // the start instead of forwarding the embedded send request away.
            var stale_send_ok: ?bool = null;
            if (io_driver.backend_kind == .iocp) {
                stale_send_ok = false;
                var send_slab_id: u32 = 0;
                if (pool.takeOne(0, &send_slab_id)) {
                    var send_leases = [1]send.OutBuffer{.{
                        .pool = pool,
                        .tier = 0,
                        .slab_id = send_slab_id,
                        .len = 1,
                    }};
                    send_leases[0].data()[0] = 'x';
                    var send_probe: SendProbe = .{};
                    var send_start = SendStart{
                        .probe = &send_probe,
                        .pool = pool,
                        .fd = pair[0],
                        .leases = &send_leases,
                    };
                    var send_task = Task{ .ctx = &send_start, .func = SendStart.run };
                    workers[0].call(&send_task);
                    _ = waitForRounds(&send_task.done, 10_000_000);
                    const unexpected_start = send_task.done.load(.acquire) and send_start.result == null;
                    if (unexpected_start) {
                        // We let an unexpected send finish so its probe returns
                        // the lease before the stack frame disappears.
                        _ = waitForRounds(&send_probe.terminal_done, 10_000_000);
                    } else {
                        send_leases[0].release();
                    }
                    stale_send_ok = send_task.done.load(.acquire) and
                        send_start.result != null and send_start.result.? == error.WrongWorker;
                }
            }

            std.debug.print(
                "migrate-recv: source={} data={} terminal={} owner_match={} moved={d} one_shot={} reassoc_busy={?} stale_cancel={?} stale_send={?}\n",
                .{
                    source_ok,
                    data_ok,
                    end_seen and end_canceled,
                    end_owner_ok,
                    migrate.moved,
                    stale_ok,
                    reassoc_busy_ok,
                    stale_cancel_ok,
                    stale_send_ok,
                },
            );
            if (!source_ok or !data_ok) failures += 1;
            if (!end_seen or !end_canceled or !end_owner_ok) failures += 1;
            if (!stale_ok) failures += 1;
            if (reassoc_busy_ok) |ok| {
                if (!ok) failures += 1;
            }
            if (stale_cancel_ok) |ok| {
                if (!ok) failures += 1;
            }
            if (stale_send_ok) |ok| {
                if (!ok) failures += 1;
            }
            if (cancel.result != null) failures += 1;
        }
    }

    // A handle with another pending overlapped op cannot move to a new
    // completion port. IOCP defers the subscription migration and leaves it
    // armed on the source worker.
    if (caps.subscription_migration and caps.multishot_recv and io_driver.backend_kind == .iocp) {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 16, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer {
            sys.closeFd(pair[0]);
            sys.closeFd(pair[1]);
        }

        var probe: SubProbe = .{};
        var start = SubStart{ .probe = &probe, .pool = pool, .fd = pair[0] };
        var start_task = Task{ .ctx = &start, .func = SubStart.run };
        workers[0].call(&start_task);
        _ = waitForRounds(&start_task.done, 10_000_000);

        var defer_ok = start.result == null and start_task.done.load(.acquire);
        if (!defer_ok) {
            std.debug.print("migrate-defer: start failed err={s}\n", .{@errorName(start.result orelse error.TimedOut)});
            failures += 1;
        } else {
            var one_shot_probe: RecvProbe = .{};
            var one_shot_buf: [32]u8 = undefined;
            var one_shot_req: Request = undefined;
            const one_shot_stream = Stream.init(pair[0], &workers[0].driver);
            one_shot_stream.fillRecv(
                &one_shot_req,
                &one_shot_buf,
                initContinuation(&one_shot_probe, RecvProbe.onComplete),
            );

            var migrate = BusyMigrate{ .req = &one_shot_req, .target = &workers[1] };
            var migrate_task = Task{ .ctx = &migrate, .func = BusyMigrate.run };
            workers[0].call(&migrate_task);
            _ = waitForRounds(&migrate_task.done, 10_000_000);

            probe.sub.lock();
            const still_armed = probe.sub.state == .armed;
            probe.sub.unlock();
            const source_kept = workers[0].driver.recvSubscriptionCount() == 1 and
                workers[1].driver.recvSubscriptionCount() == 0;
            defer_ok = defer_ok and migrate_task.done.load(.acquire) and
                migrate.result == null and migrate.moved == 0 and
                still_armed and source_kept;

            var cancel_probe: RecvProbe = .{};
            var cancel_req: Request = .{
                .op = .{ .cancel = .{ .target = &one_shot_req } },
                .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
                .route = one_shot_stream.route,
            };
            workers[0].submit(&cancel_req);
            const one_shot_seen = waitForRounds(&one_shot_probe.done, 10_000_000);
            const cancel_seen = waitForRounds(&cancel_probe.done, 10_000_000);

            var sub_cancel = SubCancel{ .probe = &probe };
            var sub_cancel_task = Task{ .ctx = &sub_cancel, .func = SubCancel.run };
            workers[0].call(&sub_cancel_task);
            _ = waitForRounds(&sub_cancel_task.done, 10_000_000);
            const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);

            var terminal_canceled = false;
            if (probe.terminal) |terminal| {
                switch (terminal) {
                    .err => |err| terminal_canceled = err == error.Canceled,
                    .ok => {},
                }
            }
            defer_ok = defer_ok and one_shot_seen and one_shot_probe.canceled and
                cancel_seen and !cancel_probe.errored and
                terminal_seen and terminal_canceled;
            std.debug.print(
                "migrate-defer: moved={d} still_armed={} source_kept={} one_shot_canceled={} terminal={}\n",
                .{
                    migrate.moved,
                    still_armed,
                    source_kept,
                    one_shot_probe.canceled,
                    terminal_seen and terminal_canceled,
                },
            );
            if (!defer_ok) failures += 1;
        }
    }

    // We test a standing multishot accept. Plain accepted handles arrive
    // through the owner worker, a cancel from another worker forwards to the
    // owner, and the listener stays owned by the workload until it closes.
    if (caps.multishot_accept) {
        const port: u16 = @intCast(32000 + (@as(u32, sys.processId()) % 12000));
        const address: request_mod.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
        if (openTcpListener(&workers[0], port)) |listener| {
            defer sys.closeFd(listener.fd);

            var probe: AcceptProbe = .{};
            var start = AcceptStart{ .probe = &probe, .fd = listener.fd };
            var start_task = Task{ .ctx = &start, .func = AcceptStart.run };
            workers[0].call(&start_task);
            _ = waitForRounds(&start_task.done, 10_000_000);

            if (!start_task.done.load(.acquire)) {
                std.debug.print("multishot-accept: start timed out\n", .{});
                failures += 1;
            } else if (start.result) |err| {
                std.debug.print("multishot-accept: start failed err={s}\n", .{@errorName(err)});
                failures += 1;
            } else {
                defer {
                    var i: usize = 0;
                    while (i < @min(probe.accepted_count.load(.acquire), probe.accepted.len)) : (i += 1) {
                        sys.closeFd(probe.accepted[i]);
                    }
                }
                var clients: [2]Handle = undefined;
                var client_count: usize = 0;
                defer for (clients[0..client_count]) |fd| sys.closeFd(fd);

                var accepted_ok = true;
                for (0..2) |i| {
                    const client = connectTcpClient(&workers[1], address) catch |err| {
                        std.debug.print("multishot-accept: connect failed err={s}\n", .{@errorName(err)});
                        failures += 1;
                        accepted_ok = false;
                        break;
                    };
                    clients[client_count] = client;
                    client_count += 1;
                    if (!waitCountFor(&probe.accepted_count, @intCast(i + 1), 10_000_000)) {
                        std.debug.print("multishot-accept: accepted {d} of 2 timed out\n", .{i});
                        failures += 1;
                        accepted_ok = false;
                        break;
                    }
                }

                if (accepted_ok) {
                    var accepted_data_ok = true;
                    const accepted_message = "accept-check";
                    if (sys.writeFd(clients[0], accepted_message).rc != accepted_message.len) {
                        accepted_data_ok = false;
                    } else {
                        var accepted_buf: [32]u8 = undefined;
                        var read_probe: RecvProbe = .{};
                        var read_req: Request = undefined;
                        const accepted_stream = Stream.init(probe.accepted[0], &workers[0].driver);
                        accepted_stream.fillRecv(
                            &read_req,
                            &accepted_buf,
                            initContinuation(&read_probe, RecvProbe.onComplete),
                        );
                        awaitRequest(&workers[0], &read_req, &read_probe);
                        const accepted_got = @min(read_probe.bytes, accepted_buf.len);
                        accepted_data_ok = !read_probe.errored and read_probe.ok and
                            read_probe.bytes == accepted_message.len and
                            std.mem.eql(u8, accepted_buf[0..accepted_got], accepted_message);
                    }

                    var cancel = AcceptCancel{ .probe = &probe };
                    var cancel_task = Task{ .ctx = &cancel, .func = AcceptCancel.run };
                    // We cancel from another worker. The call forwards to the
                    // subscription owner.
                    workers[1].call(&cancel_task);
                    _ = waitForRounds(&cancel_task.done, 10_000_000);
                    const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);

                    var terminal_ok = false;
                    if (probe.terminal) |terminal| {
                        switch (terminal) {
                            .err => |err| terminal_ok = err == error.Canceled,
                            .ok => {},
                        }
                    }
                    const owner_ok = probe.callback_worker == &workers[0];
                    std.debug.print(
                        "multishot-accept: accepted={d} data={} terminal_canceled={} owner_match={} cancel_ok={}\n",
                        .{
                            probe.accepted_count.load(.acquire),
                            accepted_data_ok,
                            terminal_ok,
                            owner_ok,
                            cancel.result == null,
                        },
                    );
                    if (probe.accepted_count.load(.acquire) != 2) failures += 1;
                    if (!accepted_data_ok) failures += 1;
                    if (!terminal_seen or !terminal_ok) failures += 1;
                    if (!owner_ok) failures += 1;
                    if (cancel.result != null or !cancel_task.done.load(.acquire)) failures += 1;
                }
            }
        } else |err| {
            std.debug.print("multishot-accept: listener setup failed err={s}\n", .{@errorName(err)});
            failures += 1;
        }
    }

    // For accept migration, we drain a standing accept on worker 0 and re-arm
    // it on worker 1. The next connection arrives on the new owner, and a
    // cross-worker cancel ends the subscription there.
    if (caps.subscription_migration and caps.multishot_accept) {
        const port: u16 = @intCast(32000 + ((@as(u32, sys.processId()) + 37) % 12000));
        const address: request_mod.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
        if (openTcpListener(&workers[0], port)) |listener| {
            defer sys.closeFd(listener.fd);

            var probe: AcceptProbe = .{};
            var start = AcceptStart{ .probe = &probe, .fd = listener.fd };
            var start_task = Task{ .ctx = &start, .func = AcceptStart.run };
            workers[0].call(&start_task);
            _ = waitForRounds(&start_task.done, 10_000_000);

            const started = start_task.done.load(.acquire) and start.result == null;
            if (!started) {
                std.debug.print("migrate-accept: start failed err={s}\n", .{@errorName(start.result orelse error.TimedOut)});
                failures += 1;
            } else {
                defer {
                    var i: usize = 0;
                    while (i < @min(probe.accepted_count.load(.acquire), probe.accepted.len)) : (i += 1) {
                        sys.closeFd(probe.accepted[i]);
                    }
                }
                var clients: [2]Handle = undefined;
                var client_count: usize = 0;
                defer for (clients[0..client_count]) |fd| sys.closeFd(fd);

                var source_ok = false;
                if (connectTcpClient(&workers[1], address)) |client| {
                    clients[client_count] = client;
                    client_count += 1;
                    const first_seen = waitCountFor(&probe.accepted_count, 1, 10_000_000);
                    source_ok = first_seen and probe.callback_worker == &workers[0];

                    var migrate = AcceptMigrate{ .target = &workers[1] };
                    var migrate_task = Task{ .ctx = &migrate, .func = AcceptMigrate.run };
                    workers[0].call(&migrate_task);
                    _ = waitForRounds(&migrate_task.done, 10_000_000);
                    const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);
                    var terminal_canceled = false;
                    if (probe.terminal) |terminal| {
                        switch (terminal) {
                            .err => |err| terminal_canceled = err == error.Canceled,
                            .ok => {},
                        }
                    }
                    source_ok = source_ok and migrate.result == null and migrate.moved == 1 and
                        terminal_seen and terminal_canceled;
                } else |err| {
                    std.debug.print("migrate-accept: first connect failed err={s}\n", .{@errorName(err)});
                }

                var target_ok = false;
                if (source_ok) {
                    probe.terminal_done.store(false, .release);
                    var rearm = AcceptRearm{ .probe = &probe };
                    var rearm_task = Task{ .ctx = &rearm, .func = AcceptRearm.run };
                    workers[1].call(&rearm_task);
                    _ = waitForRounds(&rearm_task.done, 10_000_000);
                    target_ok = rearm_task.done.load(.acquire) and rearm.result == null;
                    if (target_ok) {
                        if (connectTcpClient(&workers[1], address)) |client| {
                            clients[client_count] = client;
                            client_count += 1;
                            target_ok = waitCountFor(&probe.accepted_count, 2, 10_000_000) and
                                probe.callback_worker == &workers[1];
                        } else |err| {
                            std.debug.print("migrate-accept: second connect failed err={s}\n", .{@errorName(err)});
                            target_ok = false;
                        }
                    }
                }

                var end_ok = false;
                var end_canceled = false;
                var end_owner_ok = false;
                if (target_ok) {
                    var cancel = AcceptCancel{ .probe = &probe };
                    var cancel_task = Task{ .ctx = &cancel, .func = AcceptCancel.run };
                    workers[0].call(&cancel_task);
                    _ = waitForRounds(&cancel_task.done, 10_000_000);
                    const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);
                    if (probe.terminal) |terminal| {
                        switch (terminal) {
                            .err => |err| end_canceled = err == error.Canceled,
                            .ok => {},
                        }
                    }
                    end_owner_ok = probe.callback_worker == &workers[1];
                    end_ok = terminal_seen and end_canceled and end_owner_ok and cancel.result == null;
                }

                std.debug.print(
                    "migrate-accept: source={} target={} accepted={d} terminal={} owner_match={}\n",
                    .{ source_ok, target_ok, probe.accepted_count.load(.acquire), end_canceled, end_owner_ok },
                );
                if (!source_ok or !target_ok or !end_ok) failures += 1;
            }
        } else |err| {
            std.debug.print("migrate-accept: listener setup failed err={s}\n", .{@errorName(err)});
            failures += 1;
        }
    }

    // We test a send bundle. The workload owns three outbound slabs in one send
    // group. The driver translates the batch's start bid and byte count back to
    // the lease range and delivers the batch before the terminal event.
    if (caps.send_bundle) {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 16, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer {
            sys.closeFd(pair[0]);
            sys.closeFd(pair[1]);
        }

        const send_messages = [3][]const u8{ "abc", "defg", "hijkl" };
        var leases: [3]send.OutBuffer = undefined;
        for (&leases, send_messages) |*lease, message| {
            var slab_id: u32 = 0;
            if (!pool.takeOne(0, &slab_id)) {
                failures += 1;
                return error.OutOfBuffers;
            }
            lease.* = .{ .pool = pool, .tier = 0, .slab_id = slab_id, .len = @intCast(message.len) };
            @memcpy(lease.data(), message);
        }

        var probe: SendProbe = .{};
        var start = SendStart{ .probe = &probe, .pool = pool, .fd = pair[0], .leases = &leases };
        var start_task = Task{ .ctx = &start, .func = SendStart.run };
        workers[0].call(&start_task);
        waitFor(&start_task.done);

        if (start.result) |err| {
            std.debug.print("send-bundle: start failed err={s}\n", .{@errorName(err)});
            for (&leases) |lease| lease.release();
            failures += 1;
        } else {
            while (!probe.terminal_done.load(.acquire)) Thread.yield() catch {};

            var got: [32]u8 = undefined;
            var total: usize = 0;
            while (total < got.len) {
                const result = sys.readFd(pair[1], got[total..]);
                if (result.err != 0 or result.rc <= 0) break;
                total += @intCast(result.rc);
            }

            const data_ok = total == 12 and std.mem.eql(u8, got[0..total], "abcdefghijkl");
            var terminal_ok = false;
            var consumed_ok = false;
            if (probe.terminal) |terminal| {
                terminal_ok = terminal.err == null and terminal.bytes == 12;
                consumed_ok = terminal.consumed == leases.len;
            }
            const batch_ok = probe.batch_count.load(.acquire) == 1 and
                probe.batches[0].first == 0 and probe.batches[0].count == 3 and probe.batches[0].bytes == 12;
            const owner_ok = probe.callback_worker == &workers[0];
            std.debug.print(
                "send-bundle: data={} batches={} consumed={} terminal_ok={} owner_match={}\n",
                .{ data_ok, batch_ok, consumed_ok, terminal_ok, owner_ok },
            );
            if (!data_ok or !batch_ok) failures += 1;
            if (!consumed_ok or !terminal_ok) failures += 1;
            if (!owner_ok) failures += 1;
        }
    }

    // We test send bundle batching with more buffers than one kernel batch.
    // Each batch reports its starting bid and byte count. The driver maps every
    // batch back to contiguous lease ranges, and the terminal event reports the
    // totals.
    if (caps.send_bundle) {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 512, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer {
            sys.closeFd(pair[0]);
            sys.closeFd(pair[1]);
        }

        const send_count = 300;
        var leases: [send_count]send.OutBuffer = undefined;
        var expected: [send_count]u8 = undefined;
        for (&leases, 0..) |*lease, i| {
            var slab_id: u32 = 0;
            if (!pool.takeOne(0, &slab_id)) return error.OutOfBuffers;
            lease.* = .{ .pool = pool, .tier = 0, .slab_id = slab_id, .len = 1 };
            expected[i] = 'a' + @as(u8, @intCast(i % 26));
            lease.data()[0] = expected[i];
        }

        var probe: SendProbe = .{};
        var start = SendStart{ .probe = &probe, .pool = pool, .fd = pair[0], .leases = &leases };
        var start_task = Task{ .ctx = &start, .func = SendStart.run };
        workers[0].call(&start_task);
        waitFor(&start_task.done);

        if (start.result) |err| {
            std.debug.print("send-bundle-batch: start failed err={s}\n", .{@errorName(err)});
            for (&leases) |lease| lease.release();
            failures += 1;
        } else {
            while (!probe.terminal_done.load(.acquire)) Thread.yield() catch {};

            var got: [send_count]u8 = undefined;
            var total: usize = 0;
            while (total < got.len) {
                const result = sys.readFd(pair[1], got[total..]);
                if (result.err != 0 or result.rc <= 0) break;
                total += @intCast(result.rc);
            }

            const batch_total = probe.batch_count.load(.acquire);
            var ranges_ok = batch_total > 0;
            var covered: usize = 0;
            var bytes: usize = 0;
            var i: usize = 0;
            while (i < @min(batch_total, probe.batches.len)) : (i += 1) {
                const batch = probe.batches[i];
                if (batch.first != covered) ranges_ok = false;
                covered += batch.count;
                bytes += batch.bytes;
            }
            var terminal_ok = false;
            if (probe.terminal) |terminal| {
                terminal_ok = terminal.err == null and terminal.bytes == send_count and terminal.consumed == send_count;
            }
            const data_ok = total == send_count and std.mem.eql(u8, got[0..total], &expected);
            std.debug.print(
                "send-bundle-batch: buffers={d} batches={d} covered={d} bytes={d} data={} terminal_ok={}\n",
                .{ send_count, batch_total, covered, bytes, data_ok, terminal_ok },
            );
            if (!data_ok) failures += 1;
            if (!ranges_ok or covered != send_count or bytes != send_count) failures += 1;
            if (!terminal_ok) failures += 1;
        }
    }

    // We test the send error path with a peer that is already closed. It
    // produces a terminal error and consumes none of the offered leases.
    // Windows reports a reset for a closed peer on a stream socket rather than
    // EPIPE, so the exact BrokenPipe check stays on POSIX backends.
    if (caps.send_bundle or builtin.os.tag != .windows) {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 16, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer sys.closeFd(pair[0]);
        sys.closeFd(pair[1]);

        var slab_id: u32 = 0;
        if (!pool.takeOne(0, &slab_id)) return error.OutOfBuffers;
        var error_leases = [1]send.OutBuffer{
            .{ .pool = pool, .tier = 0, .slab_id = slab_id, .len = 1 },
        };
        error_leases[0].data()[0] = 'e';

        var probe: SendProbe = .{};
        var start = SendStart{ .probe = &probe, .pool = pool, .fd = pair[0], .leases = &error_leases };
        var start_task = Task{ .ctx = &start, .func = SendStart.run };
        workers[0].call(&start_task);
        _ = waitForRounds(&start_task.done, 10_000_000);

        if (start.result) |err| {
            std.debug.print("send-error: start failed err={s}\n", .{@errorName(err)});
            error_leases[0].release();
            failures += 1;
        } else {
            const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);
            var error_ok = false;
            if (probe.terminal) |terminal| {
                error_ok = terminal.err != null and terminal.err.? == error.BrokenPipe and
                    terminal.bytes == 0 and terminal.consumed == 0 and terminal.partial_bytes == 0;
            }
            std.debug.print(
                "send-error: terminal={} error_ok={}\n",
                .{ terminal_seen, error_ok },
            );
            if (!terminal_seen or !error_ok) failures += 1;
        }
    }

    // We use the one-shot send fallback before Linux 6.10 and on every backend
    // without kernel send bundles. On io_uring we force it explicitly when
    // bundles are available, and startSend selects it otherwise.
    {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64, .slab_count = 16, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();

        var pair: [2]Handle = undefined;
        try makePair(&pair);
        defer {
            sys.closeFd(pair[0]);
            sys.closeFd(pair[1]);
        }

        const fallback_messages = [3][]const u8{ "abc", "defg", "hijkl" };
        var leases: [3]send.OutBuffer = undefined;
        for (&leases, fallback_messages) |*lease, message| {
            var slab_id: u32 = 0;
            if (!pool.takeOne(0, &slab_id)) return error.OutOfBuffers;
            lease.* = .{ .pool = pool, .tier = 0, .slab_id = slab_id, .len = @intCast(message.len) };
            @memcpy(lease.data(), message);
        }

        var probe: SendProbe = .{};
        var start = SendStart{
            .probe = &probe,
            .pool = pool,
            .fd = pair[0],
            .leases = &leases,
            .fallback = true,
        };
        var start_task = Task{ .ctx = &start, .func = SendStart.run };
        workers[0].call(&start_task);
        _ = waitForRounds(&start_task.done, 10_000_000);

        if (start.result) |err| {
            std.debug.print("send-fallback: start failed err={s}\n", .{@errorName(err)});
            for (&leases) |lease| lease.release();
            failures += 1;
        } else {
            const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);
            var got: [32]u8 = undefined;
            var total: usize = 0;
            const expected_len: usize = 12;
            while (total < expected_len) {
                const result = sys.readFd(pair[1], got[total..]);
                if (result.err != 0 or result.rc <= 0) break;
                total += @intCast(result.rc);
            }
            const data_ok = total == expected_len and std.mem.eql(u8, got[0..total], "abcdefghijkl");
            const batch_total = probe.batch_count.load(.acquire);
            var batches_ok = batch_total == 3;
            if (batches_ok) {
                for (0..3) |i| {
                    const batch = probe.batches[i];
                    if (batch.first != i or batch.count != 1 or
                        batch.bytes != fallback_messages[i].len or batch.partial_bytes != 0)
                    {
                        batches_ok = false;
                    }
                }
            }
            var terminal_ok = false;
            if (probe.terminal) |terminal| {
                terminal_ok = terminal.err == null and terminal.bytes == 12 and
                    terminal.consumed == 3 and terminal.partial_bytes == 0;
            }
            const owner_ok = probe.callback_worker == &workers[0];
            std.debug.print(
                "send-fallback: data={} batches={} terminal_ok={} owner_match={}\n",
                .{ data_ok, batches_ok, terminal_ok, owner_ok },
            );
            if (!data_ok or !batches_ok) failures += 1;
            if (!terminal_seen or !terminal_ok) failures += 1;
            if (!owner_ok) failures += 1;
        }
    }

    // We test a short send with explicit cancellation. The peer is not read
    // until the send has partly filled its small send buffer. Cancellation then
    // stops the operation with partially sent bytes. Bundle batches report the
    // partial tail, and the fallback reports it in the terminal event.
    if (comptime builtin.os.tag == .linux or
        builtin.os.tag == .freebsd or
        builtin.os.tag == .windows)
    {
        const tier_configs = [_]buffer_pool.TierConfig{
            .{ .slab_size = 64 * 1024, .slab_count = 8, .group_entries = 8 },
        };
        const pool = try buffer_pool.Pool.init(std.heap.page_allocator, &tier_configs);
        defer pool.deinit();
        const lease_count = 8;
        const lease_len = 64 * 1024;
        const offered_bytes = lease_count * lease_len;

        const modes = [_]bool{ false, true };
        for (modes) |use_fallback| {
            if (!use_fallback and !caps.send_bundle) continue;
            var pair: [2]Handle = undefined;
            try makePair(&pair);
            defer {
                sys.closeFd(pair[0]);
                sys.closeFd(pair[1]);
            }
            sys.setSendBufferSize(pair[0], 4096) catch |err| {
                std.debug.print("send-cancel: setsockopt failed err={s}\n", .{@errorName(err)});
                failures += 1;
                continue;
            };

            var leases: [lease_count]send.OutBuffer = undefined;
            for (&leases, 0..) |*lease, i| {
                var slab_id: u32 = 0;
                if (!pool.takeOne(0, &slab_id)) return error.OutOfBuffers;
                lease.* = .{ .pool = pool, .tier = 0, .slab_id = slab_id, .len = lease_len };
                @memset(lease.data(), @intCast('a' + (i % 26)));
            }

            var probe: SendProbe = .{};
            var start = SendStart{
                .probe = &probe,
                .pool = pool,
                .fd = pair[0],
                .leases = &leases,
                .fallback = use_fallback,
            };
            var start_task = Task{ .ctx = &start, .func = SendStart.run };
            workers[0].call(&start_task);
            _ = waitForRounds(&start_task.done, 10_000_000);
            if (start.result) |err| {
                std.debug.print("send-cancel: start failed err={s}\n", .{@errorName(err)});
                for (&leases) |lease| lease.release();
                failures += 1;
                continue;
            }

            var received: usize = 0;
            var read_buf: [65536]u8 = undefined;
            var rounds: usize = 0;
            while (received == 0 and rounds < 10_000_000) : (rounds += 1) {
                const result = sys.readFd(pair[1], &read_buf);
                if (result.rc > 0) {
                    received += @intCast(result.rc);
                    break;
                }
                Thread.yield() catch {};
            }

            var cancel = SendCancel{ .probe = &probe };
            var cancel_task = Task{ .ctx = &cancel, .func = SendCancel.run };
            workers[1].call(&cancel_task);
            _ = waitForRounds(&cancel_task.done, 10_000_000);
            const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);

            if (comptime builtin.os.tag == .windows) {
                // Peer reads on Windows are blocking. We drain exactly the
                // bytes the terminal reports as sent, so no extra read can
                // block with the peer still open.
                if (probe.terminal) |terminal| {
                    while (received < terminal.bytes) {
                        const want = @min(read_buf.len, terminal.bytes - received);
                        const result = sys.readFd(pair[1], read_buf[0..want]);
                        if (result.err != 0 or result.rc <= 0) break;
                        received += @intCast(result.rc);
                    }
                }
            } else {
                while (true) {
                    const result = sys.readFd(pair[1], &read_buf);
                    if (result.err != 0 or result.rc <= 0) break;
                    received += @intCast(result.rc);
                }
            }

            var cancel_ok = false;
            var partial_ok = false;
            var terminal_consumed: usize = 0;
            if (probe.terminal) |terminal| {
                cancel_ok = terminal.err != null and terminal.err.? == error.Canceled;
                terminal_consumed = terminal.consumed;
                // Cancellation can stop inside a lease or exactly at a lease
                // boundary after some fully sent leases. The terminal has to
                // account for the delivered prefix either way.
                partial_ok = terminal.bytes == received and
                    terminal.bytes > 0 and terminal.bytes < offered_bytes and
                    terminal.consumed * lease_len + terminal.partial_bytes == terminal.bytes and
                    terminal.partial_bytes < lease_len;
            }
            const batch_total = probe.batch_count.load(.acquire);
            var batch_ok = false;
            if (use_fallback) {
                // The fallback emits one batch per completed lease and
                // reports a partial tail only in the terminal event.
                batch_ok = batch_total == terminal_consumed;
                if (batch_ok) {
                    for (0..batch_total) |i| {
                        const batch = probe.batches[i];
                        if (batch.first != i or batch.count != 1 or
                            batch.bytes != lease_len or batch.partial_bytes != 0)
                        {
                            batch_ok = false;
                        }
                    }
                }
            } else {
                batch_ok = batch_total == 1 and
                    probe.batches[0].first == 0 and
                    probe.batches[0].count == 0 and
                    probe.batches[0].bytes == received and
                    probe.batches[0].partial_bytes == received;
            }
            std.debug.print(
                "send-cancel({s}): bytes={d} terminal={} cancel={} partial={} batch={} cancel_ok={}\n",
                .{
                    if (use_fallback) "fallback" else "bundle",
                    received,
                    terminal_seen,
                    cancel_ok,
                    partial_ok,
                    batch_ok,
                    cancel.result == null,
                },
            );
            if (!terminal_seen or !cancel_ok or !partial_ok or !batch_ok) failures += 1;
            if (cancel.result != null or !cancel_task.done.load(.acquire)) failures += 1;
        }

        // A peer close while a bundle is partly sent returns a positive final
        // CQE with no error. The terminal still accounts for the delivered
        // prefix, and the short test's small send buffer keeps the operation
        // from completing.
        if (caps.send_bundle) short_peer_close: {
            var pair: [2]Handle = undefined;
            try makePair(&pair);
            defer sys.closeFd(pair[0]);
            sys.setSendBufferSize(pair[0], 4096) catch |err| {
                std.debug.print("send-peer-close: setsockopt failed err={s}\n", .{@errorName(err)});
                sys.closeFd(pair[1]);
                failures += 1;
                break :short_peer_close;
            };

            var leases: [lease_count]send.OutBuffer = undefined;
            for (&leases, 0..) |*lease, i| {
                var slab_id: u32 = 0;
                if (!pool.takeOne(0, &slab_id)) return error.OutOfBuffers;
                lease.* = .{ .pool = pool, .tier = 0, .slab_id = slab_id, .len = lease_len };
                @memset(lease.data(), @intCast('a' + (i % 26)));
            }

            var probe: SendProbe = .{};
            var start = SendStart{
                .probe = &probe,
                .pool = pool,
                .fd = pair[0],
                .leases = &leases,
            };
            var start_task = Task{ .ctx = &start, .func = SendStart.run };
            workers[0].call(&start_task);
            _ = waitForRounds(&start_task.done, 10_000_000);
            if (start.result) |err| {
                std.debug.print("send-peer-close: start failed err={s}\n", .{@errorName(err)});
                for (&leases) |lease| lease.release();
                sys.closeFd(pair[1]);
                failures += 1;
                break :short_peer_close;
            }

            var received: usize = 0;
            var read_buf: [65536]u8 = undefined;
            var rounds: usize = 0;
            while (received == 0 and rounds < 10_000_000) : (rounds += 1) {
                const result = sys.readFd(pair[1], &read_buf);
                if (result.rc > 0) {
                    received += @intCast(result.rc);
                    break;
                }
                Thread.yield() catch {};
            }
            sys.closeFd(pair[1]);

            const terminal_seen = waitForRounds(&probe.terminal_done, 10_000_000);
            var terminal_ok = false;
            var terminal_bytes: usize = 0;
            if (probe.terminal) |terminal| {
                terminal_bytes = terminal.bytes;
                terminal_ok = terminal.err == null and
                    terminal.bytes >= received and
                    terminal.bytes > 0 and terminal.bytes < offered_bytes and
                    terminal.consumed == terminal.bytes / lease_len and
                    terminal.partial_bytes == terminal.bytes % lease_len;
            }
            const batch_total = probe.batch_count.load(.acquire);
            const batch_ok = batch_total == 1 and
                probe.batches[0].first == 0 and
                probe.batches[0].count == terminal_bytes / lease_len and
                probe.batches[0].bytes == terminal_bytes and
                probe.batches[0].partial_bytes == terminal_bytes % lease_len;
            std.debug.print(
                "send-peer-close: peer={d} terminal_bytes={d} terminal={} batch={}\n",
                .{ received, terminal_bytes, terminal_seen and terminal_ok, batch_ok },
            );
            if (!terminal_seen or !terminal_ok or !batch_ok) failures += 1;
        }
    }

    // On close, the caller accounts for outstanding ops itself. Close does not
    // cancel or wait for them.
    {
        var close_pair: [2]Handle = undefined;
        try makePair(&close_pair);
        var close_probe: RecvProbe = .{};
        var close_req: Request = undefined;
        const close_stream = Stream.init(close_pair[0], &workers[0].driver);
        close_stream.fillClose(&close_req, initContinuation(&close_probe, RecvProbe.onComplete));
        std.debug.print("main: close through worker 0\n", .{});
        workers[0].submit(&close_req);
        waitFor(&close_probe.done);
        std.debug.print(
            "close: bytes={d} thread_match={}\n",
            .{ close_probe.bytes, close_probe.thread_id.? == workers[0].id },
        );
        if (!close_probe.ok or close_probe.bytes != 0) failures += 1;
        if (close_probe.thread_id.? != workers[0].id) failures += 1;
        sys.closeFd(close_pair[1]);
    }

    // We test file io. It is native on io_uring and IOCP and uses the sidecar
    // on epoll and kqueue. We open the handle on worker 0 and submit reads and
    // writes through worker 1, so on routing backends they have to come back to
    // worker 0.
    {
        const path: [:0]const u8 = "io_check.tmp";
        sys.unlinkPath(path);

        var open_probe: RecvProbe = .{};
        var open_req: Request = .{
            .op = .{ .file_open = .{
                .path = path,
                .flags = sys.open_write_flags,
                .mode = 0o644,
            } },
            .continuation = initContinuation(&open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &open_req, &open_probe);
        if (open_probe.errored) failures += 1;
        const write_fd = handleFromBits(open_probe.bytes);
        const write_file = File.fromCompletion(write_fd, &open_req);
        const routed_owner = if (io_driver.needsOwnerRouting()) workers[0].id else workers[1].id;

        const message = "file-through-io";
        var write_probe: RecvProbe = .{};
        var write_req: Request = undefined;
        write_file.fillWrite(&write_req, message, 0, initContinuation(&write_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &write_req, &write_probe);
        if (write_probe.errored) failures += 1;
        if (!write_probe.ok or write_probe.bytes != message.len) failures += 1;
        if (write_probe.thread_id.? != routed_owner) failures += 1;

        var close_write_probe: RecvProbe = .{};
        var close_write_req: Request = undefined;
        write_file.fillClose(&close_write_req, initContinuation(&close_write_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_write_req, &close_write_probe);
        if (close_write_probe.errored) failures += 1;

        var read_open_probe: RecvProbe = .{};
        var read_open_req: Request = .{
            .op = .{ .file_open = .{
                .path = path,
                .flags = sys.open_read_flags,
                .mode = 0,
            } },
            .continuation = initContinuation(&read_open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &read_open_req, &read_open_probe);
        if (read_open_probe.errored) failures += 1;
        const read_fd = handleFromBits(read_open_probe.bytes);
        const read_file = File.fromCompletion(read_fd, &read_open_req);

        var read_buf: [64]u8 = undefined;
        var read_probe: RecvProbe = .{};
        var read_req: Request = undefined;
        read_file.fillRead(&read_req, &read_buf, 0, initContinuation(&read_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &read_req, &read_probe);
        if (read_probe.errored) failures += 1;
        if (!read_probe.ok or read_probe.bytes != message.len) failures += 1;
        const read_bytes = @min(read_probe.bytes, read_buf.len);
        if (!std.mem.eql(u8, read_buf[0..read_bytes], message)) failures += 1;
        if (read_probe.thread_id.? != routed_owner) failures += 1;

        var close_read_probe: RecvProbe = .{};
        var close_read_req: Request = undefined;
        read_file.fillClose(&close_read_req, initContinuation(&close_read_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_read_req, &close_read_probe);
        if (close_read_probe.errored) failures += 1;

        std.debug.print(
            "file: ok={} bytes={d} owner_match={}\n",
            .{
                !open_probe.errored and !write_probe.errored and !read_probe.errored,
                read_probe.bytes,
                read_probe.thread_id.? == routed_owner,
            },
        );
        sys.unlinkPath(path);
    }

    // Opening a missing file has to report a portable errno mapping.
    {
        const missing: [:0]const u8 = "io_check_missing.tmp";
        sys.unlinkPath(missing);
        var open_probe: RecvProbe = .{};
        var open_req: Request = .{
            .op = .{ .file_open = .{
                .path = missing,
                .flags = sys.open_read_flags,
                .mode = 0,
            } },
            .continuation = initContinuation(&open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &open_req, &open_probe);
        const mapped_ok = open_probe.error_value != null and open_probe.error_value.? == error.FileNotFound;
        std.debug.print("missing-file: map_ok={} error={?}\n", .{ mapped_ok, open_probe.error_value });
        if (!open_probe.errored or !mapped_ok) failures += 1;
    }

    // EOF is a successful zero-byte recv, not an error.
    {
        var pair: [2]Handle = undefined;
        try makePair(&pair);
        sys.closeFd(pair[1]);
        var recv_probe: RecvProbe = .{};
        var recv_buf: [8]u8 = undefined;
        var recv_req: Request = undefined;
        const stream = Stream.init(pair[0], &workers[0].driver);
        stream.fillRecv(&recv_req, &recv_buf, initContinuation(&recv_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &recv_req, &recv_probe);
        std.debug.print("eof: ok={} bytes={d} errored={}\n", .{ recv_probe.ok, recv_probe.bytes, recv_probe.errored });
        if (!recv_probe.ok or recv_probe.errored or recv_probe.bytes != 0) failures += 1;

        var close_probe: RecvProbe = .{};
        var close_req: Request = undefined;
        stream.fillClose(&close_req, initContinuation(&close_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_req, &close_probe);
        if (close_probe.errored) failures += 1;
    }

    // We cancel a large in-flight file read with an explicit cancel.
    // Cancellation is best effort. A fast read may complete before the cancel
    // is processed, so a successful read is a valid outcome when the backend
    // has no sidecar. On epoll and kqueue the sidecar read cannot be
    // interrupted, so the cancel flags the request and its completion waits for
    // the blocking task to end. The socket recv checks cover deterministic
    // pending cancellation.
    {
        const big_path: [:0]const u8 = "io_check_big.tmp";
        const big_len: usize = 64 * 1024 * 1024;
        sys.unlinkPath(big_path);
        const read_buf = try std.heap.page_allocator.alloc(u8, big_len);
        defer std.heap.page_allocator.free(read_buf);

        var create_open_probe: RecvProbe = .{};
        var create_open_req: Request = .{
            .op = .{ .file_open = .{ .path = big_path, .flags = sys.open_write_flags, .mode = 0o644 } },
            .continuation = initContinuation(&create_open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &create_open_req, &create_open_probe);
        if (create_open_probe.errored) failures += 1;
        const create_fd = handleFromBits(create_open_probe.bytes);
        const create_file = File.fromCompletion(create_fd, &create_open_req);

        const marker = [1]u8{'x'};
        var write_probe: RecvProbe = .{};
        var write_req: Request = undefined;
        create_file.fillWrite(&write_req, &marker, big_len - 1, initContinuation(&write_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &write_req, &write_probe);
        if (write_probe.errored or write_probe.bytes != 1) failures += 1;

        var close_create_probe: RecvProbe = .{};
        var close_create_req: Request = undefined;
        create_file.fillClose(&close_create_req, initContinuation(&close_create_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_create_req, &close_create_probe);
        if (close_create_probe.errored) failures += 1;

        var open_read_probe: RecvProbe = .{};
        var open_read_req: Request = .{
            .op = .{ .file_open = .{ .path = big_path, .flags = sys.open_read_flags, .mode = 0 } },
            .continuation = initContinuation(&open_read_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &open_read_req, &open_read_probe);
        if (open_read_probe.errored) failures += 1;
        const read_fd = handleFromBits(open_read_probe.bytes);
        const read_file = File.fromCompletion(read_fd, &open_read_req);

        var read_probe: RecvProbe = .{};
        var read_req: Request = undefined;
        read_file.fillRead(&read_req, read_buf, 0, initContinuation(&read_probe, RecvProbe.onComplete));
        var cancel_probe: RecvProbe = .{};
        var cancel_req: Request = .{
            .op = .{ .cancel = .{ .target = &read_req } },
            .continuation = initContinuation(&cancel_probe, RecvProbe.onComplete),
        };
        workers[0].submit(&read_req);
        workers[0].submit(&cancel_req);
        waitFor(&read_probe.done);
        waitFor(&cancel_probe.done);
        std.debug.print(
            "file-cancel: target_canceled={} target_ok={} cancel_ok={}\n",
            .{ read_probe.canceled, read_probe.ok, !cancel_probe.errored },
        );
        // We test best-effort cancellation. The target may finish before the
        // cancel reaches the kernel. The cancel request itself still has to
        // succeed.
        if (needs_sidecar and !read_probe.canceled) failures += 1;
        if (!needs_sidecar and !read_probe.canceled and !read_probe.ok) failures += 1;
        if (cancel_probe.errored) failures += 1;

        var close_read_probe: RecvProbe = .{};
        var close_read_req: Request = undefined;
        read_file.fillClose(&close_read_req, initContinuation(&close_read_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_read_req, &close_read_probe);
        if (close_read_probe.errored) failures += 1;

        sys.unlinkPath(big_path);
    }

    {
        const port: u16 = @intCast(30000 + (@as(u32, sys.processId()) % 20000));
        const loopback: request_mod.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };

        var open_probe: RecvProbe = .{};
        var open_req: Request = .{
            .op = .{ .net_open = .{ .domain = .ipv4, .kind = .stream } },
            .continuation = initContinuation(&open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &open_req, &open_probe);
        if (open_probe.errored) failures += 1;
        const listener_bits = open_probe.bytes;
        const listener = handleFromBits(listener_bits);
        const listener_stream = Stream.fromCompletion(listener, &open_req);

        var bind_probe: RecvProbe = .{};
        var bind_req: Request = undefined;
        listener_stream.fillBind(&bind_req, loopback, initContinuation(&bind_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &bind_req, &bind_probe);
        if (bind_probe.errored) failures += 1;

        var listen_probe: RecvProbe = .{};
        var listen_req: Request = undefined;
        listener_stream.fillListen(&listen_req, 8, initContinuation(&listen_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &listen_req, &listen_probe);
        if (listen_probe.errored) failures += 1;

        // We arm accept on worker 0 before anyone connects.
        var accept_probe: RecvProbe = .{};
        var accept_req: Request = undefined;
        listener_stream.fillAccept(&accept_req, initContinuation(&accept_probe, RecvProbe.onComplete));
        workers[0].submit(&accept_req);

        var client_open_probe: RecvProbe = .{};
        var client_open_req: Request = .{
            .op = .{ .net_open = .{ .domain = .ipv4, .kind = .stream } },
            .continuation = initContinuation(&client_open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[1], &client_open_req, &client_open_probe);
        if (client_open_probe.errored) failures += 1;
        const client_bits = client_open_probe.bytes;
        const client_fd = handleFromBits(client_bits);
        const client_stream = Stream.fromCompletion(client_fd, &client_open_req);

        var connect_probe: RecvProbe = .{};
        var connect_req: Request = undefined;
        client_stream.fillConnect(&connect_req, loopback, initContinuation(&connect_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &connect_req, &connect_probe);
        if (connect_probe.errored) {
            std.debug.print("tcp: connect error {?}\n", .{connect_probe.error_value});
            failures += 1;
        }

        waitFor(&accept_probe.done);
        if (accept_probe.errored) {
            std.debug.print("tcp: accept error {?} bytes={d}\n", .{ accept_probe.error_value, accept_probe.bytes });
            failures += 1;
        }
        const accepted_bits = accept_probe.bytes;
        const accepted_fd = handleFromBits(accepted_bits);
        const accepted_stream = Stream.fromCompletion(accepted_fd, &accept_req);

        const tcp_message = "tcp-echo";
        var recv_probe: RecvProbe = .{};
        var recv_buf: [64]u8 = undefined;
        var recv_req: Request = undefined;
        client_stream.fillRecv(&recv_req, &recv_buf, initContinuation(&recv_probe, RecvProbe.onComplete));
        workers[1].submit(&recv_req);

        var send_probe: RecvProbe = .{};
        var send_req: Request = undefined;
        accepted_stream.fillSend(&send_req, tcp_message, initContinuation(&send_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &send_req, &send_probe);
        waitFor(&recv_probe.done);

        const got = @min(recv_probe.bytes, recv_buf.len);
        const tcp_ok = !connect_probe.errored and !accept_probe.errored and
            !send_probe.errored and !recv_probe.errored and
            recv_probe.ok and std.mem.eql(u8, recv_buf[0..got], tcp_message);
        std.debug.print(
            "tcp: accepted={d} client={d} bytes={d} ok={}\n",
            .{ accepted_bits, client_bits, recv_probe.bytes, tcp_ok },
        );
        if (!tcp_ok) failures += 1;

        var close_a_probe: RecvProbe = .{};
        var close_a_req: Request = undefined;
        accepted_stream.fillClose(&close_a_req, initContinuation(&close_a_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_a_req, &close_a_probe);
        if (close_a_probe.errored) failures += 1;

        var close_b_probe: RecvProbe = .{};
        var close_b_req: Request = undefined;
        client_stream.fillClose(&close_b_req, initContinuation(&close_b_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &close_b_req, &close_b_probe);
        if (close_b_probe.errored) failures += 1;

        var close_l_probe: RecvProbe = .{};
        var close_l_req: Request = undefined;
        listener_stream.fillClose(&close_l_req, initContinuation(&close_l_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_l_req, &close_l_probe);
        if (close_l_probe.errored) failures += 1;
    }

    // A refused connect has to report error.ConnectionRefused through every
    // backend's error mapping. We reserve the server port with a bind and then
    // close it before connecting because macOS drops SYNs to a bound but
    // non-listening socket, which turns the refusal into a timeout. The client
    // binds its own port so it cannot reuse the server port as its source.
    {
        const port: u16 = @intCast(55000 + (@as(u32, sys.processId()) % 2000));
        const client_port: u16 = @intCast(57000 + (@as(u32, sys.processId()) % 2000));
        const endpoint: request_mod.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
        const client_endpoint: request_mod.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = client_port } };

        var server_open_probe: RecvProbe = .{};
        var server_open_req: Request = .{
            .op = .{ .net_open = .{ .domain = .ipv4, .kind = .stream } },
            .continuation = initContinuation(&server_open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[0], &server_open_req, &server_open_probe);
        if (server_open_probe.errored) failures += 1;
        const server_fd = handleFromBits(server_open_probe.bytes);
        const server_stream = Stream.fromCompletion(server_fd, &server_open_req);

        var bind_probe: RecvProbe = .{};
        var bind_req: Request = undefined;
        server_stream.fillBind(&bind_req, endpoint, initContinuation(&bind_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &bind_req, &bind_probe);
        if (bind_probe.errored) {
            std.debug.print("refused-connect: bind setup failed error={?}\n", .{bind_probe.error_value});
            failures += 1;
        }

        var client_open_probe: RecvProbe = .{};
        var client_open_req: Request = .{
            .op = .{ .net_open = .{ .domain = .ipv4, .kind = .stream } },
            .continuation = initContinuation(&client_open_probe, RecvProbe.onComplete),
        };
        awaitRequest(&workers[1], &client_open_req, &client_open_probe);
        if (client_open_probe.errored) failures += 1;
        const client_fd = handleFromBits(client_open_probe.bytes);
        const client_stream = Stream.fromCompletion(client_fd, &client_open_req);

        var client_bind_probe: RecvProbe = .{};
        var client_bind_req: Request = undefined;
        client_stream.fillBind(&client_bind_req, client_endpoint, initContinuation(&client_bind_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &client_bind_req, &client_bind_probe);
        if (client_bind_probe.errored) {
            std.debug.print("refused-connect: client bind setup failed error={?}\n", .{client_bind_probe.error_value});
            failures += 1;
        }

        var close_server_probe: RecvProbe = .{};
        var close_server_req: Request = undefined;
        server_stream.fillClose(&close_server_req, initContinuation(&close_server_probe, RecvProbe.onComplete));
        awaitRequest(&workers[0], &close_server_req, &close_server_probe);
        if (close_server_probe.errored) failures += 1;

        var connect_probe: RecvProbe = .{};
        var connect_req: Request = undefined;
        client_stream.fillConnect(&connect_req, endpoint, initContinuation(&connect_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &connect_req, &connect_probe);
        const refused_ok = connect_probe.error_value != null and connect_probe.error_value.? == error.ConnectionRefused;
        std.debug.print("refused-connect: map_ok={} error={?}\n", .{ refused_ok, connect_probe.error_value });
        if (!connect_probe.errored or !refused_ok) failures += 1;

        var close_client_probe: RecvProbe = .{};
        var close_client_req: Request = undefined;
        client_stream.fillClose(&close_client_req, initContinuation(&close_client_probe, RecvProbe.onComplete));
        awaitRequest(&workers[1], &close_client_req, &close_client_probe);
        if (close_client_probe.errored) failures += 1;
    }

    if (failures != 0) {
        std.debug.print("check-io: {d} checks failed\n", .{failures});
        return error.SmokeCheckFailed;
    }
    std.debug.print("check-io: all checks passed\n", .{});
}
