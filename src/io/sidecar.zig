//! Blocking file io for epoll and kqueue. Sidecar threads only run syscalls,
//! never state-machine code, so file tasks cannot starve the job pool.
//!
//! A wake semaphore holds one permit per pending task. Each write wakes one
//! worker and each read takes one permit. That is an eventfd on Linux and a
//! pipe on Darwin. Tasks sit on a lock-free stack because only the workers
//! consume them.

const std = @import("std");
const sys = @import("sys.zig").sys;

pub const Task = struct {
    ctx: ?*anyopaque = null,
    run: *const fn (ctx: ?*anyopaque, task: *Task) void = undefined,
    next: ?*Task = null,
};

pub const Sidecar = struct {
    allocator: std.mem.Allocator,
    threads: []std.Thread,
    wake: sys.Wake = undefined,
    queue: std.atomic.Value(?*Task) = .init(null),
    stop: std.atomic.Value(bool) = .init(false),

    pub fn init(allocator: std.mem.Allocator, thread_count: usize) !*Sidecar {
        const self = try allocator.create(Sidecar);
        errdefer allocator.destroy(self);

        const count = @max(thread_count, 1);
        const wake = try sys.semCreate();
        errdefer sys.wakeClose(wake);

        self.* = .{
            .allocator = allocator,
            .threads = try allocator.alloc(std.Thread, count),
            .wake = wake,
        };
        errdefer allocator.free(self.threads);

        var spawned: usize = 0;
        errdefer {
            self.stop.store(true, .release);
            for (0..spawned) |_| self.wakeOne();
            for (self.threads[0..spawned]) |thread| thread.join();
        }

        for (self.threads) |*thread| {
            thread.* = try std.Thread.spawn(.{}, worker, .{self});
            spawned += 1;
        }
        return self;
    }

    pub fn deinit(self: *Sidecar) void {
        self.stop.store(true, .release);
        for (self.threads) |_| self.wakeOne();
        for (self.threads) |thread| thread.join();

        const allocator = self.allocator;
        sys.wakeClose(self.wake);
        allocator.free(self.threads);
        allocator.destroy(self);
    }

    pub fn submit(self: *Sidecar, task: *Task) void {
        var head = self.queue.load(.acquire);
        while (true) {
            task.next = head;
            head = self.queue.cmpxchgWeak(head, task, .acq_rel, .acquire) orelse break;
        }
        self.wakeOne();
    }

    fn wakeOne(self: *Sidecar) void {
        sys.wakeWrite(self.wake);
    }

    fn worker(self: *Sidecar) void {
        while (true) {
            if (!sys.semWait(self.wake)) return;

            if (self.stop.load(.acquire)) return;

            var maybe = self.queue.swap(null, .acq_rel);
            while (maybe) |task| {
                const next = task.next;
                task.next = null;
                task.run(task.ctx, task);
                maybe = next;
            }
        }
    }
};
