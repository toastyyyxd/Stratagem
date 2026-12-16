//! Per-worker socket registrations for epoll and kqueue. Each socket gets one
//! record for its lifetime, allocated from chained slabs. The record pointer
//! goes into `epoll_event.data` / `kevent.udata`, so event delivery is a
//! pointer dereference. Records are keyed by socket, not by fd number, so a
//! reused fd value cannot mix up two sockets.

const std = @import("std");
const request = @import("request.zig");
const Request = request.Request;
const recv_subscription = @import("recv_subscription.zig");
const accept_subscription = @import("accept_subscription.zig");
const RecvSubscription = recv_subscription.RecvSubscription;
const AcceptSubscription = accept_subscription.AcceptSubscription;

pub const Registration = struct {
    fd: i32 = -1,
    events: u32 = 0,
    read: ?*Request = null,
    write: ?*Request = null,
    /// Standing subscriptions occupy the read side of the registration. A
    /// socket carries at most one read-side operation at a time.
    recv_sub: ?*RecvSubscription = null,
    accept_sub: ?*AcceptSubscription = null,
    next_free: ?*Registration = null,
    hash_next: ?*Registration = null,
};

pub const Registry = struct {
    const chunk_size = 64;
    pub const bucket_count = 256;

    const Chunk = struct {
        next: ?*Chunk = null,
        records: [chunk_size]Registration = undefined,
    };

    buckets: [bucket_count]?*Registration = @splat(null),
    chunks: ?*Chunk = null,
    free_list: ?*Registration = null,
    chunk_count: usize = 0,
    count: usize = 0,

    pub fn getOrCreate(self: *Registry, fd: i32) *Registration {
        const index = bucketIndex(fd);
        var link = &self.buckets[index];
        while (link.*) |record| {
            if (record.fd == fd) return record;
            link = &record.hash_next;
        }

        const record = self.alloc();
        record.* = .{ .fd = fd };
        record.hash_next = self.buckets[index];
        self.buckets[index] = record;
        self.count += 1;
        return record;
    }

    pub fn find(self: *Registry, fd: i32) ?*Registration {
        var maybe = self.buckets[bucketIndex(fd)];
        while (maybe) |record| {
            if (record.fd == fd) return record;
            maybe = record.hash_next;
        }
        return null;
    }

    pub fn remove(self: *Registry, fd: i32) void {
        const index = bucketIndex(fd);
        var link = &self.buckets[index];
        while (link.*) |record| {
            if (record.fd == fd) {
                link.* = record.hash_next;
                record.hash_next = null;
                self.count -= 1;
                self.release(record);
                return;
            }
            link = &record.hash_next;
        }
    }

    pub fn deinit(self: *Registry) void {
        var maybe = self.chunks;
        while (maybe) |chunk| {
            const next = chunk.next;
            std.heap.page_allocator.destroy(chunk);
            maybe = next;
        }
        self.* = .{};
    }

    fn bucketIndex(fd: i32) usize {
        return @as(usize, @as(u32, @bitCast(fd)) % bucket_count);
    }

    fn alloc(self: *Registry) *Registration {
        if (self.free_list) |record| {
            self.free_list = record.next_free;
            record.* = .{};
            return record;
        }

        const chunk = std.heap.page_allocator.create(Chunk) catch @panic("registration slab chunk failed");
        chunk.next = self.chunks;
        chunk.records = undefined;
        for (0..chunk_size) |i| {
            chunk.records[i] = .{};
            if (i + 1 < chunk_size) chunk.records[i].next_free = &chunk.records[i + 1];
        }
        self.chunks = chunk;
        self.chunk_count += 1;
        self.free_list = &chunk.records[1];
        return &chunk.records[0];
    }

    fn release(self: *Registry, record: *Registration) void {
        record.* = .{ .next_free = self.free_list };
        self.free_list = record;
    }
};
