//! Forced-epoll test entry. Runs the normal test suite with the Linux runtime
//! backend pinned to epoll, so subscription migration and threadpool event
//! handling run on the readiness backend.

pub const io_backend = .epoll;

const std = @import("std");

test "forced epoll root selects epoll" {
    const io_driver = @import("io/driver.zig");
    try std.testing.expectEqual(io_driver.BackendKind.epoll, io_driver.backend_kind);
}

comptime {
    _ = @import("io/StaticSlabAllocator.zig");
    _ = @import("io/buffer_pool.zig");
    _ = @import("orca/ThreadPool.zig");
    _ = @import("tests/thread_pool.zig");
    _ = @import("tests/zig_serializer.zig");
    _ = @import("utils/cpu.zig");
}
