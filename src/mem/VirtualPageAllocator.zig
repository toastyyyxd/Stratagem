const std = @import("std");
const builtin = @import("builtin");

/// Minimal kernel32 declarations for the Windows virtual memory calls. We do
/// not depend on a generated Win32 binding package.
const win32 = struct {
    const MEM_COMMIT: u32 = 0x1000;
    const MEM_RESERVE: u32 = 0x2000;
    const MEM_DECOMMIT: u32 = 0x4000;
    const MEM_RELEASE: u32 = 0x8000;
    const PAGE_READWRITE: u32 = 0x04;

    const ERROR_OUTOFMEMORY: u32 = 14;
    const ERROR_COMMITMENT_LIMIT: u32 = 1455;

    extern "kernel32" fn VirtualAlloc(
        address: ?*anyopaque,
        size: usize,
        allocation_type: u32,
        protect: u32,
    ) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(address: ?*anyopaque, size: usize, free_type: u32) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};

fn checkAlign(n: usize) error{OffsetUnaligned}!void {
    const alignment = if (@inComptime()) std.heap.page_size_min else std.heap.pageSize();
    if (std.mem.isAligned(n, alignment)) return;
    return error.OffsetUnaligned;
}

pub fn reserveVirtualRegion(size: usize) !usize {
    try checkAlign(size);
    switch (builtin.target.os.tag) {
        .linux, .macos, .freebsd => {
            const prot = std.posix.PROT{};
            const map_flags = std.posix.MAP{
                .TYPE = .PRIVATE,
                .ANONYMOUS = true,
            };
            const slice = std.posix.mmap(null, size, prot, map_flags, -1, 0) catch |err| switch (err) {
                error.OutOfMemory, error.LockedMemoryLimitExceeded => return error.OutOfMemory,
                else => return error.VirtualMemoryReserveFailed,
            };
            return @intFromPtr(slice.ptr);
        },
        .windows => {
            const maybe_ptr = win32.VirtualAlloc(null, size, win32.MEM_RESERVE, win32.PAGE_READWRITE);
            if (maybe_ptr) |p| {
                return @intFromPtr(p);
            }
            const err = win32.GetLastError();
            switch (err) {
                win32.ERROR_OUTOFMEMORY, win32.ERROR_COMMITMENT_LIMIT => return error.OutOfMemory,
                else => return error.VirtualMemoryReserveFailed,
            }
        },
        else => @compileError("Unsupported OS for virtual memory reservation"),
    }
}

pub fn releaseVirtualRegion(ptr: usize, size: usize) !void {
    try checkAlign(ptr);
    try checkAlign(size);
    switch (builtin.target.os.tag) {
        .linux, .macos, .freebsd => {
            const addr: [*]align(std.heap.page_size_min) const u8 = @ptrCast(@alignCast(@as(*const anyopaque, @ptrFromInt(ptr))));
            std.posix.munmap(addr[0..size]);
        },
        .windows => {
            const res = win32.VirtualFree(@ptrFromInt(ptr), 0, win32.MEM_RELEASE);
            if (res == 0) return error.VirtualMemoryReleaseFailed;
        },
        else => @compileError("Unsupported OS for virtual memory release"),
    }
}

pub fn commitVirtualPages(ptr: usize, size: usize) !void {
    try checkAlign(ptr);
    try checkAlign(size);
    switch (builtin.target.os.tag) {
        .linux, .macos, .freebsd => {
            const addr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(@as(*anyopaque, @ptrFromInt(ptr))));
            const result = std.posix.system.mprotect(addr, size, .{ .READ = true, .WRITE = true });
            if (result == 0) return;
            const err: std.posix.E = @fromBackingInt(@intCast(-result));
            switch (err) {
                std.posix.E.NOMEM => return error.OutOfMemory,
                else => return error.VirtualMemoryReserveFailed,
            }
        },
        .windows => {
            const maybe_ptr = win32.VirtualAlloc(@ptrFromInt(ptr), size, win32.MEM_COMMIT, win32.PAGE_READWRITE);
            if (maybe_ptr) |p| {
                if (@intFromPtr(p) == ptr) return else return error.VirtualMemoryCommitUnaligned;
            }
            const err = win32.GetLastError();
            switch (err) {
                win32.ERROR_OUTOFMEMORY, win32.ERROR_COMMITMENT_LIMIT => return error.OutOfMemory,
                else => return error.VirtualMemoryReserveFailed,
            }
        },
        else => @compileError("Unsupported OS for virtual memory commit"),
    }
}

pub fn decommitVirtualPages(ptr: usize, size: usize) !void {
    try checkAlign(ptr);
    try checkAlign(size);
    switch (builtin.target.os.tag) {
        .linux, .macos, .freebsd => {
            const addr: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(@as(*anyopaque, @ptrFromInt(ptr))));
            try std.posix.madvise(addr, size, std.posix.MADV.DONTNEED);
            const guard = std.posix.system.mprotect(addr, size, .{});
            if (guard != 0) return error.VirtualMemoryDecommitUnsafe;
        },
        .windows => {
            const res = win32.VirtualFree(@ptrFromInt(ptr), size, win32.MEM_DECOMMIT);
            if (res == 0) return error.VirtualMemoryDecommitFailed;
        },
        else => @compileError("Unsupported OS for virtual memory decommit"),
    }
}
