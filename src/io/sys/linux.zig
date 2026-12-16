//! Extra Linux syscall bits. The io_uring extended-enter helper is adapted from
//! zio (https://github.com/lalinsky/zio, commit
//! d5ca2591d751616b01e848f7fe336defd30ac78f), MIT. Modified for this tree.

const std = @import("std");
const linux = std.os.linux;

pub const fd_t = linux.fd_t;
pub const ns_per_s: u64 = std.time.ns_per_s;

pub const io_uring_getevents_arg = extern struct {
    sigmask: u64 = 0,
    sigmask_sz: u32 = 0,
    pad: u32 = 0,
    ts: u64 = 0,
};

pub fn io_uring_enter2(
    fd: i32,
    to_submit: u32,
    min_complete: u32,
    flags: u32,
    arg: ?*const io_uring_getevents_arg,
    arg_size: usize,
) !u32 {
    const sys_number: u32 = 426; // io_uring_enter2 on all Linux architectures
    const rc = linux.syscall6(
        @fromBackingInt(sys_number),
        @as(usize, @bitCast(@as(isize, fd))),
        to_submit,
        min_complete,
        flags,
        @intFromPtr(arg),
        arg_size,
    );

    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .TIME => 0, // wait timed out
        .AGAIN => error.WouldBlock,
        .BADF => error.FileDescriptorInvalid,
        .BUSY => error.DeviceBusy,
        .FAULT => error.InvalidAddress,
        .INTR => error.SignalInterrupt,
        .INVAL => error.SubmissionQueueEntryInvalid,
        .OPNOTSUPP => error.OpcodeNotSupported,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

pub fn eventfdCreate(flags: u32) !i32 {
    const rc = linux.eventfd(0, flags);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.EventFdFailed,
    };
}

pub fn eventfdWrite(fd: i32) void {
    var one: u64 = 1;
    _ = linux.write(fd, std.mem.asBytes(&one).ptr, 8);
}

pub fn eventfdRead(fd: i32) void {
    var value: u64 = 0;
    _ = linux.read(fd, std.mem.asBytes(&value).ptr, 8);
}

pub fn mapErr(err: linux.E) anyerror {
    return switch (err) {
        .CANCELED => error.Canceled,
        .CONNRESET, .CONNABORTED => error.ConnectionResetByPeer,
        .CONNREFUSED => error.ConnectionRefused,
        .NOTCONN => error.SocketNotConnected,
        .PIPE => error.BrokenPipe,
        .AGAIN => error.WouldBlock,
        .TIMEDOUT => error.Timeout,
        .INTR => error.Interrupted,
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressNotAvailable,
        .NETUNREACH => error.NetworkUnreachable,
        .NAMETOOLONG => error.NameTooLong,
        .NOENT => error.FileNotFound,
        .EXIST => error.PathAlreadyExists,
        .ACCES, .PERM => error.AccessDenied,
        .NOMEM, .NOBUFS => error.SystemResources,
        .MFILE, .NFILE => error.ProcessFdQuotaExceeded,
        .BADF => error.InvalidArgument,
        else => error.Unexpected,
    };
}

const request = @import("../request.zig");

pub fn openSocket(domain: request.Domain, kind: request.SocketKind) !i32 {
    const af: u32 = switch (domain) {
        .ipv4 => @intCast(linux.AF.INET),
        .ipv6 => @intCast(linux.AF.INET6),
    };
    const base: u32 = switch (kind) {
        .stream => @intCast(linux.SOCK.STREAM),
        .dgram => @intCast(linux.SOCK.DGRAM),
    };
    const flags: u32 = base | @as(u32, @intCast(linux.SOCK.NONBLOCK)) | @as(u32, @intCast(linux.SOCK.CLOEXEC));
    const rc = linux.socket(af, flags, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => |err| mapErr(err),
    };
}

pub fn fillSockaddr(address: request.Address, storage: *linux.sockaddr.storage) linux.socklen_t {
    switch (address) {
        .ipv4 => |a| {
            const sa: linux.sockaddr.in = .{
                .family = linux.AF.INET,
                .port = std.mem.nativeToBig(u16, a.port),
                .addr = @bitCast(a.bytes),
            };
            const bytes = std.mem.asBytes(&sa);
            @memcpy(std.mem.asBytes(storage)[0..bytes.len], bytes);
            return @intCast(@sizeOf(linux.sockaddr.in));
        },
        .ipv6 => |a| {
            const sa: linux.sockaddr.in6 = .{
                .family = linux.AF.INET6,
                .port = std.mem.nativeToBig(u16, a.port),
                .flowinfo = 0,
                .addr = a.bytes,
                .scope_id = 0,
            };
            const bytes = std.mem.asBytes(&sa);
            @memcpy(std.mem.asBytes(storage)[0..bytes.len], bytes);
            return @intCast(@sizeOf(linux.sockaddr.in6));
        },
    }
}

pub fn createSemaphoreEventFd() !i32 {
    const rc = linux.eventfd(0, linux.EFD.SEMAPHORE | linux.EFD.CLOEXEC);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.EventFdFailed,
    };
}

pub fn eventfdWait(fd: i32) bool {
    var value: u64 = 0;
    while (true) {
        const rc = linux.read(fd, std.mem.asBytes(&value).ptr, 8);
        switch (linux.errno(rc)) {
            .SUCCESS => return true,
            .INTR => continue,
            else => return false,
        }
    }
}

pub fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

pub const open_write_flags: u32 = @bitCast(linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true });
pub const open_read_flags: u32 = @bitCast(linux.O{ .ACCMODE = .RDONLY });

pub fn makeSocketPair() ![2]i32 {
    var fds: [2]i32 = undefined;
    const rc = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |err| return mapErr(err),
    }
    for (fds) |fd| {
        const flags_rc = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags_rc) != .SUCCESS) return error.FcntlFailed;
        var flags: linux.O = @bitCast(@as(u32, @intCast(flags_rc)));
        flags.NONBLOCK = true;
        const set_rc = linux.fcntl(fd, linux.F.SETFL, @intCast(@as(u32, @bitCast(flags))));
        if (linux.errno(set_rc) != .SUCCESS) return error.FcntlFailed;
    }
    return fds;
}

pub fn setSendBufferSize(fd: i32, size: u32) !void {
    const value: i32 = @intCast(size);
    const rc = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDBUF, @ptrCast(&value), @sizeOf(i32));
    if (linux.errno(rc) != .SUCCESS) return error.SetsockoptFailed;
}

pub fn unlinkPath(path: [:0]const u8) void {
    _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
}

pub fn processId() u32 {
    return @intCast(linux.getpid());
}

pub fn writeFd(fd: i32, buffer: []const u8) struct { rc: isize, err: i32 } {
    // MSG_NOSIGNAL keeps a closed peer from raising SIGPIPE, so the send
    // reports EPIPE instead. We use this shim for sockets only.
    const rc = linux.sendto(fd, buffer.ptr, buffer.len, linux.MSG.NOSIGNAL, null, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => .{ .rc = @intCast(rc), .err = 0 },
        else => |err| .{ .rc = -1, .err = @backingInt(err) },
    };
}

pub fn readFd(fd: i32, buffer: []u8) struct { rc: isize, err: i32 } {
    const rc = linux.read(fd, buffer.ptr, buffer.len);
    return switch (linux.errno(rc)) {
        .SUCCESS => .{ .rc = @intCast(rc), .err = 0 },
        else => |err| .{ .rc = -1, .err = @backingInt(err) },
    };
}

/// A wake handle. Both fds are the same eventfd descriptor.
pub const Wake = struct {
    read_fd: i32,
    write_fd: i32,
};

pub fn wakeCreate() !Wake {
    const fd = try eventfdCreate(linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    return .{ .read_fd = fd, .write_fd = fd };
}

pub fn wakeWrite(wake: Wake) void {
    eventfdWrite(wake.write_fd);
}

pub fn wakeRead(wake: Wake) void {
    eventfdRead(wake.read_fd);
}

pub fn wakeClose(wake: Wake) void {
    closeFd(wake.read_fd);
}

pub fn semCreate() !Wake {
    const fd = try createSemaphoreEventFd();
    return .{ .read_fd = fd, .write_fd = fd };
}

pub fn semWait(wake: Wake) bool {
    return eventfdWait(wake.read_fd);
}
