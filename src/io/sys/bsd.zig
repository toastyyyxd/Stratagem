//! FreeBSD syscall shim. kqueue, eventfd, and the socket calls are libc calls
//! here.
//!
//! The errno numbers are stable FreeBSD ABI values. We hardcode them so we do
//! not depend on the shape of `std.c.E` across std versions.

const std = @import("std");
const c = std.c;
const request = @import("../request.zig");

pub const fd_t = c_int;

// FreeBSD errno values (sys/errno.h).
pub const e = struct {
    pub const PERM: i32 = 1;
    pub const NOENT: i32 = 2;
    pub const INTR: i32 = 4;
    pub const AGAIN: i32 = 35;
    pub const INPROGRESS: i32 = 36;
    pub const BADF: i32 = 9;
    pub const NOMEM: i32 = 12;
    pub const ACCES: i32 = 13;
    pub const EXIST: i32 = 17;
    pub const INVAL: i32 = 22;
    pub const NFILE: i32 = 23;
    pub const MFILE: i32 = 24;
    pub const PIPE: i32 = 32;
    pub const ADDRINUSE: i32 = 48;
    pub const ADDRNOTAVAIL: i32 = 49;
    pub const CONNRESET: i32 = 54;
    pub const NOTCONN: i32 = 57;
    pub const TIMEDOUT: i32 = 60;
    pub const CONNREFUSED: i32 = 61;
    pub const NAMETOOLONG: i32 = 63;
    pub const NOSYS: i32 = 78;
    pub const CANCELED: i32 = 85;
};

// FreeBSD open(2) flags.
pub const o = struct {
    pub const RDONLY: u32 = 0;
    pub const WRONLY: u32 = 1;
    pub const CREAT: u32 = 0x0200;
    pub const TRUNC: u32 = 0x0400;
    pub const NONBLOCK: u32 = 0x0004;
    pub const CLOEXEC: u32 = 0x00100000;

    pub const write_flags: u32 = WRONLY | CREAT | TRUNC;
    pub const read_flags: u32 = RDONLY;
};
pub const open_write_flags: u32 = o.write_flags;
pub const open_read_flags: u32 = o.read_flags;

// FreeBSD socket constants.
pub const sock = struct {
    pub const STREAM: i32 = 1;
    pub const DGRAM: i32 = 2;
    pub const NONBLOCK: i32 = 0x20000000;
    pub const CLOEXEC: i32 = 0x10000000;
    pub const AF_UNIX: i32 = 1;
};

// FreeBSD eventfd flags.
pub const efd = struct {
    pub const SEMAPHORE: c_int = 0x1;
    pub const NONBLOCK: c_int = 0x4;
    pub const CLOEXEC: c_int = 0x100000;
};

pub const CLOCK_MONOTONIC: c_int = 4;

pub const iovec = extern struct {
    base: ?*anyopaque,
    len: usize,
};

pub const iovec_const = extern struct {
    base: ?*const anyopaque,
    len: usize,
};

extern "c" fn eventfd(initval: c_uint, flags: c_int) c_int;
extern "c" fn eventfd_read(fd: c_int, value: *u64) c_int;
extern "c" fn eventfd_write(fd: c_int, value: u64) c_int;
extern "c" fn socket(domain: c_int, socket_type: c_int, protocol: c_int) c_int;
extern "c" fn socketpair(domain: c_int, socket_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn send(fd: c_int, buf: [*]const u8, count: usize, flags: c_int) isize;
extern "c" fn preadv(fd: c_int, iov: [*]const iovec, iovcnt: c_int, offset: i64) isize;
extern "c" fn pwritev(fd: c_int, iov: [*]const iovec_const, iovcnt: c_int, offset: i64) isize;
extern "c" fn openat(fd: c_int, path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn unlinkat(fd: c_int, path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn clock_gettime(clk_id: c_int, tp: *c.timespec) c_int;
extern "c" fn getpid() c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn accept4(fd: c_int, addr: ?*anyopaque, len: ?*u32, flags: c_int) c_int;
extern "c" fn getsockopt(fd: c_int, level: c_int, optname: c_int, optval: *anyopaque, optlen: *u32) c_int;
extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;

pub fn errnoOf(rc: anytype) i32 {
    return if (rc == -1) c._errno().* else 0;
}

pub fn mapErr(code: i32) anyerror {
    return switch (code) {
        e.CANCELED => error.Canceled,
        e.CONNRESET => error.ConnectionResetByPeer,
        e.CONNREFUSED => error.ConnectionRefused,
        e.NOTCONN => error.SocketNotConnected,
        e.PIPE => error.BrokenPipe,
        e.AGAIN => error.WouldBlock,
        e.TIMEDOUT => error.Timeout,
        e.INTR => error.Interrupted,
        e.ADDRINUSE => error.AddressInUse,
        e.ADDRNOTAVAIL => error.AddressNotAvailable,
        e.NAMETOOLONG => error.NameTooLong,
        e.NOENT => error.FileNotFound,
        e.EXIST => error.PathAlreadyExists,
        else => error.Unexpected,
    };
}

pub fn closeFd(fd: i32) void {
    _ = close(fd);
}

pub fn eventfdCreate(flags: u32) !i32 {
    const rc = eventfd(0, @intCast(flags));
    return switch (errnoOf(rc)) {
        0 => @intCast(rc),
        else => error.EventFdFailed,
    };
}

pub fn eventfdWrite(fd: i32) void {
    _ = eventfd_write(fd, 1);
}

pub fn eventfdRead(fd: i32) void {
    var value: u64 = 0;
    _ = eventfd_read(fd, &value);
}

pub fn wakeFd() !i32 {
    return eventfdCreate(@intCast(efd.NONBLOCK | efd.CLOEXEC));
}

pub fn createSemaphoreEventFd() !i32 {
    return eventfdCreate(@intCast(efd.SEMAPHORE | efd.CLOEXEC));
}

pub fn eventfdWait(fd: i32) bool {
    var value: u64 = 0;
    return switch (errnoOf(eventfd_read(fd, &value))) {
        0 => true,
        e.INTR => eventfdWait(fd),
        else => false,
    };
}

pub fn openSocket(domain: request.Domain, kind: request.SocketKind) !i32 {
    const af: c_int = switch (domain) {
        .ipv4 => 2, // AF_INET
        .ipv6 => 28, // AF_INET6
    };
    const base: c_int = switch (kind) {
        .stream => sock.STREAM,
        .dgram => sock.DGRAM,
    };
    const rc = socket(af, base | sock.NONBLOCK | sock.CLOEXEC, 0);
    return switch (errnoOf(rc)) {
        0 => @intCast(rc),
        else => |code| mapErr(code),
    };
}

pub fn makeSocketPair() ![2]i32 {
    var fds: [2]c_int = undefined;
    const rc = socketpair(sock.AF_UNIX, sock.STREAM | sock.NONBLOCK | sock.CLOEXEC, 0, &fds);
    return switch (errnoOf(rc)) {
        0 => .{ fds[0], fds[1] },
        else => |code| mapErr(code),
    };
}

pub fn bindFd(fd: i32, address: request.Address) i32 {
    var storage: [128]u8 = undefined;
    const len = fillSockaddr(address, &storage);
    return errnoOf(bind(fd, &storage, len));
}

pub fn listenFd(fd: i32, backlog: u16) i32 {
    return errnoOf(listen(fd, backlog));
}

pub fn acceptFd(listener: i32) i32 {
    const rc = accept4(listener, null, null, sock.NONBLOCK | sock.CLOEXEC);
    return switch (errnoOf(rc)) {
        0 => @intCast(rc),
        else => |code| -code,
    };
}

pub fn connectFd(fd: i32, address: request.Address) i32 {
    var storage: [128]u8 = undefined;
    const len = fillSockaddr(address, &storage);
    return errnoOf(connect(fd, &storage, len));
}

pub fn socketError(fd: i32) i32 {
    var so_error: i32 = 0;
    var len: u32 = @sizeOf(i32);
    const rc = getsockopt(fd, 0xffff, 0x1007, &so_error, &len); // SOL_SOCKET, SO_ERROR
    if (errnoOf(rc) != 0) return e.INVAL;
    return so_error;
}

pub fn setSendBufferSize(fd: i32, size: u32) !void {
    const value: i32 = @intCast(size);
    const rc = setsockopt(fd, 0xffff, 0x1001, &value, @sizeOf(i32)); // SOL_SOCKET, SO_SNDBUF
    if (errnoOf(rc) != 0) return error.SetsockoptFailed;
}

pub fn readFd(fd: i32, buffer: []u8) struct { rc: isize, err: i32 } {
    const rc = read(fd, buffer.ptr, buffer.len);
    return .{ .rc = rc, .err = errnoOf(rc) };
}

pub fn writeFd(fd: i32, buffer: []const u8) struct { rc: isize, err: i32 } {
    // MSG_NOSIGNAL turns a closed peer into EPIPE instead of SIGPIPE. We use
    // this shim for sockets only.
    const msg_nosignal: c_int = 0x20000;
    const rc = send(fd, buffer.ptr, buffer.len, msg_nosignal);
    return .{ .rc = rc, .err = errnoOf(rc) };
}

pub fn preadvFd(fd: i32, buffer: []u8, offset: u64) struct { rc: isize, err: i32 } {
    var iov = [1]iovec{.{ .base = buffer.ptr, .len = buffer.len }};
    const rc = preadv(fd, &iov, 1, @intCast(offset));
    return .{ .rc = rc, .err = errnoOf(rc) };
}

pub fn pwritevFd(fd: i32, buffer: []const u8, offset: u64) struct { rc: isize, err: i32 } {
    var iov = [1]iovec_const{.{ .base = buffer.ptr, .len = buffer.len }};
    const rc = pwritev(fd, &iov, 1, @intCast(offset));
    return .{ .rc = rc, .err = errnoOf(rc) };
}

pub fn openFile(path: [:0]const u8, flags: u32, mode: u32) i32 {
    const rc = openat(-100, path.ptr, @intCast(flags), mode); // AT_FDCWD
    return switch (errnoOf(rc)) {
        0 => @intCast(rc),
        else => |code| -code,
    };
}

pub fn unlinkPath(path: [:0]const u8) void {
    _ = unlinkat(-100, path.ptr, 0);
}

pub fn nowNs() u64 {
    var ts: c.timespec = undefined;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    const sec: u64 = if (ts.sec < 0) 0 else @intCast(ts.sec);
    const nsec: u64 = if (ts.nsec < 0) 0 else @intCast(ts.nsec);
    return sec * std.time.ns_per_s + nsec;
}

pub fn processId() u32 {
    return @intCast(getpid());
}

// FreeBSD sockaddr layout.
const sockaddr_in = extern struct {
    len: u8,
    family: u8,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

const sockaddr_in6 = extern struct {
    len: u8,
    family: u8,
    port: u16,
    flowinfo: u32,
    addr: [16]u8,
    scope_id: u32,
};

pub fn fillSockaddr(address: request.Address, storage: *[128]u8) u32 {
    switch (address) {
        .ipv4 => |a| {
            const sa: sockaddr_in = .{
                .len = @sizeOf(sockaddr_in),
                .family = 2,
                .port = std.mem.nativeToBig(u16, a.port),
                .addr = @bitCast(a.bytes),
                .zero = @splat(0),
            };
            const bytes = std.mem.asBytes(&sa);
            @memcpy(storage[0..bytes.len], bytes);
            return @sizeOf(sockaddr_in);
        },
        .ipv6 => |a| {
            const sa: sockaddr_in6 = .{
                .len = @sizeOf(sockaddr_in6),
                .family = 28,
                .port = std.mem.nativeToBig(u16, a.port),
                .flowinfo = 0,
                .addr = a.bytes,
                .scope_id = 0,
            };
            const bytes = std.mem.asBytes(&sa);
            @memcpy(storage[0..bytes.len], bytes);
            return @sizeOf(sockaddr_in6);
        },
    }
}

pub const Kevent = c.Kevent;

pub fn kqueueFd() !i32 {
    const fd = c.kqueue();
    return switch (errnoOf(fd)) {
        0 => @intCast(fd),
        else => error.KqueueFailed,
    };
}

pub fn keventChange(kq: i32, changes: []const Kevent) i32 {
    var dummy: [1]Kevent = undefined;
    const rc = c.kevent(kq, changes.ptr, @intCast(changes.len), &dummy, 0, null);
    return errnoOf(rc);
}

pub fn keventWait(kq: i32, events: []Kevent, timeout: ?*const c.timespec) i32 {
    var dummy: [1]Kevent = undefined;
    const rc = c.kevent(kq, &dummy, 0, events.ptr, @intCast(events.len), timeout);
    if (rc < 0) return -errnoOf(rc);
    return @intCast(rc);
}

/// A wake handle. Both fds are the same native eventfd on FreeBSD.
pub const Wake = struct {
    read_fd: i32,
    write_fd: i32,
};

pub fn wakeCreate() !Wake {
    const fd = try eventfdCreate(@intCast(efd.NONBLOCK | efd.CLOEXEC));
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
    const fd = try eventfdCreate(@intCast(efd.SEMAPHORE | efd.CLOEXEC));
    return .{ .read_fd = fd, .write_fd = fd };
}

pub fn semWait(wake: Wake) bool {
    return eventfdWait(wake.read_fd);
}

/// kevent change batch with per-change receipts (EV_RECEIPT). Callers set
/// EV_RECEIPT in each change's flags. Returns the receipt count, or -errno.
pub fn keventChangeReceipts(kq: i32, changes: []const Kevent, receipts: []Kevent) i32 {
    const rc = c.kevent(kq, changes.ptr, @intCast(changes.len), receipts.ptr, @intCast(receipts.len), null);
    if (rc < 0) return -errnoOf(rc);
    return @intCast(rc);
}
