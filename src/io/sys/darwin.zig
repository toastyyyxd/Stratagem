//! Darwin syscall shim. We call libSystem directly, with stable XNU ABI errno
//! and flag values so we do not depend on `std.c` struct layouts across Zig
//! versions.

const std = @import("std");
const c = std.c;
const request = @import("../request.zig");

pub const fd_t = c_int;

// Darwin errno values (sys/errno.h).
pub const e = struct {
    pub const PERM: i32 = 1;
    pub const NOENT: i32 = 2;
    pub const INTR: i32 = 4;
    pub const BADF: i32 = 9;
    pub const NOMEM: i32 = 12;
    pub const ACCES: i32 = 13;
    pub const EXIST: i32 = 17;
    pub const INVAL: i32 = 22;
    pub const NFILE: i32 = 23;
    pub const MFILE: i32 = 24;
    pub const PIPE: i32 = 32;
    pub const AGAIN: i32 = 35;
    pub const INPROGRESS: i32 = 36;
    pub const EPROTOTYPE: i32 = 41;
    pub const ADDRINUSE: i32 = 48;
    pub const ADDRNOTAVAIL: i32 = 49;
    pub const CONNRESET: i32 = 54;
    pub const NOTCONN: i32 = 57;
    pub const TIMEDOUT: i32 = 60;
    pub const CONNREFUSED: i32 = 61;
    pub const NAMETOOLONG: i32 = 63;
    pub const NOSYS: i32 = 78;
    pub const CANCELED: i32 = 89;
};

// Darwin open(2) / fcntl(2) flags (sys/fcntl.h).
pub const o = struct {
    pub const RDONLY: u32 = 0x0000;
    pub const WRONLY: u32 = 0x0001;
    pub const NONBLOCK: u32 = 0x0004;
    pub const CREAT: u32 = 0x0200;
    pub const TRUNC: u32 = 0x0400;
    pub const CLOEXEC: u32 = 0x01000000;

    pub const write_flags: u32 = WRONLY | CREAT | TRUNC;
    pub const read_flags: u32 = RDONLY;
};
pub const open_write_flags: u32 = o.write_flags;
pub const open_read_flags: u32 = o.read_flags;

const AT_FDCWD: c_int = -2;

const F_GETFD: c_int = 1;
const F_SETFD: c_int = 2;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
const FD_CLOEXEC: c_int = 1;

// Darwin socket constants (sys/socket.h, netinet/in.h, netinet/tcp.h).
pub const sock = struct {
    pub const STREAM: i32 = 1;
    pub const DGRAM: i32 = 2;
    // We emulate SOCK_NONBLOCK / SOCK_CLOEXEC via fcntl after creation because
    // Darwin lacks them.
    pub const NONBLOCK: i32 = 0x20000000;
    pub const CLOEXEC: i32 = 0x10000000;
    pub const AF_UNIX: i32 = 1;
    pub const AF_INET: c_int = 2;
    pub const AF_INET6: c_int = 30;
};

const SOL_SOCKET: c_int = 0xffff;
const SO_ERROR: c_int = 0x1007;
const SO_NOSIGPIPE: c_int = 0x1022;
const IPPROTO_TCP: c_int = 6;
const TCP_NODELAY: c_int = 1;

// Emulated eventfd flags (Darwin has no native eventfd).
pub const efd = struct {
    pub const SEMAPHORE: c_int = 0x1;
    pub const NONBLOCK: c_int = 0x4;
    pub const CLOEXEC: c_int = 0x01000000;
};

pub const CLOCK_MONOTONIC: c_int = 6;

pub const iovec = extern struct {
    base: ?*anyopaque,
    len: usize,
};

pub const iovec_const = extern struct {
    base: ?*const anyopaque,
    len: usize,
};

extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn socket(domain: c_int, socket_type: c_int, protocol: c_int) c_int;
extern "c" fn socketpair(domain: c_int, socket_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn preadv(fd: c_int, iov: [*]const iovec, iovcnt: c_int, offset: i64) isize;
extern "c" fn pwritev(fd: c_int, iov: [*]const iovec_const, iovcnt: c_int, offset: i64) isize;
extern "c" fn openat(fd: c_int, path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn unlinkat(fd: c_int, path: [*:0]const u8, flags: c_int) c_int;
extern "c" fn clock_gettime(clk_id: c_int, tp: *c.timespec) c_int;
extern "c" fn getpid() c_int;
extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*u32) c_int;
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

fn setCloexec(fd: c_int) i32 {
    const flags = fcntl(fd, F_GETFD);
    if (flags == -1) return c._errno().*;
    if (fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == -1) return c._errno().*;
    return 0;
}

fn setNonblock(fd: c_int) i32 {
    const flags = fcntl(fd, F_GETFL);
    if (flags == -1) return c._errno().*;
    if (fcntl(fd, F_SETFL, flags | @as(c_int, @intCast(o.NONBLOCK))) == -1) return c._errno().*;
    return 0;
}

fn configureSocket(fd: c_int, is_tcp_stream: bool) i32 {
    if (setCloexec(fd) != 0) return c._errno().*;
    if (setNonblock(fd) != 0) return c._errno().*;

    var one: c_int = 1;
    // We prevent SIGPIPE on peer close (Darwin has no MSG_NOSIGNAL).
    if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, @sizeOf(c_int)) == -1) {
        return c._errno().*;
    }
    // We disable Nagle so small request/response frames do not stall on Darwin
    // delayed ACKs.
    if (is_tcp_stream) {
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, @sizeOf(c_int));
    }
    return 0;
}

/// A wake handle, backed by a pipe on Darwin. Writing one byte to `write_fd`
/// wakes a read on `read_fd`.
pub const Wake = struct {
    read_fd: i32,
    write_fd: i32,
};

/// A non-blocking wake handle. Draining reads until EAGAIN. A write never
/// blocks, even when the pipe is already full of pending wakeups.
pub fn wakeCreate() !Wake {
    return createPipe(true);
}

/// A blocking semaphore handle for the sidecar pool. Each one-byte write adds
/// one permit, and each one-byte read takes one.
pub fn semCreate() !Wake {
    return createPipe(false);
}

pub fn wakeWrite(wake: Wake) void {
    const one = [1]u8{1};
    while (true) {
        const rc = write(wake.write_fd, &one, 1);
        if (rc == 1) return;
        if (rc == -1 and c._errno().* == e.INTR) continue;
        return;
    }
}

pub fn wakeRead(wake: Wake) void {
    var buf: [64]u8 = undefined;
    while (true) {
        const rc = read(wake.read_fd, &buf, buf.len);
        if (rc > 0) continue;
        if (rc == -1 and c._errno().* == e.INTR) continue;
        return;
    }
}

pub fn semWait(wake: Wake) bool {
    var byte: u8 = 0;
    while (true) {
        const rc = read(wake.read_fd, std.mem.asBytes(&byte).ptr, 1);
        if (rc == 1) return true;
        if (rc == 0) return false;
        if (c._errno().* != e.INTR) return false;
    }
}

pub fn wakeClose(wake: Wake) void {
    _ = close(wake.write_fd);
    _ = close(wake.read_fd);
}

fn createPipe(nonblocking: bool) !Wake {
    var fds: [2]c_int = undefined;
    if (pipe(&fds) == -1) return error.EventFdFailed;

    if (setCloexec(fds[0]) != 0 or setCloexec(fds[1]) != 0) {
        _ = close(fds[0]);
        _ = close(fds[1]);
        return error.EventFdFailed;
    }
    if (nonblocking) {
        if (setNonblock(fds[0]) != 0 or setNonblock(fds[1]) != 0) {
            _ = close(fds[0]);
            _ = close(fds[1]);
            return error.EventFdFailed;
        }
    }
    return .{ .read_fd = fds[0], .write_fd = fds[1] };
}

pub fn closeFd(fd: i32) void {
    _ = close(fd);
}

pub fn openSocket(domain: request.Domain, kind: request.SocketKind) !i32 {
    const af: c_int = switch (domain) {
        .ipv4 => sock.AF_INET,
        .ipv6 => sock.AF_INET6,
    };
    const base: c_int = switch (kind) {
        .stream => sock.STREAM,
        .dgram => sock.DGRAM,
    };
    const rc = socket(af, base, 0);
    if (rc == -1) return mapErr(c._errno().*);

    const err = configureSocket(rc, kind == .stream);
    if (err != 0) {
        _ = close(rc);
        return mapErr(err);
    }
    return @intCast(rc);
}

pub fn makeSocketPair() ![2]i32 {
    var fds: [2]c_int = undefined;
    const rc = socketpair(sock.AF_UNIX, sock.STREAM, 0, &fds);
    if (rc == -1) return mapErr(c._errno().*);

    const err0 = configureSocket(fds[0], false);
    const err1 = if (err0 == 0) configureSocket(fds[1], false) else err0;
    if (err1 != 0) {
        _ = close(fds[0]);
        _ = close(fds[1]);
        return mapErr(err1);
    }
    return .{ fds[0], fds[1] };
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
    const rc = accept(listener, null, null);
    if (rc == -1) return -c._errno().*;

    const err = configureSocket(rc, true);
    if (err != 0) {
        _ = close(rc);
        return -err;
    }
    return @intCast(rc);
}

pub fn connectFd(fd: i32, address: request.Address) i32 {
    var storage: [128]u8 = undefined;
    const len = fillSockaddr(address, &storage);
    return errnoOf(connect(fd, &storage, len));
}

pub fn socketError(fd: i32) i32 {
    var so_error: i32 = 0;
    var len: u32 = @sizeOf(i32);
    const rc = getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_error, &len);
    if (errnoOf(rc) != 0) return e.INVAL;
    return so_error;
}

pub fn readFd(fd: i32, buffer: []u8) struct { rc: isize, err: i32 } {
    const rc = read(fd, buffer.ptr, buffer.len);
    return .{ .rc = rc, .err = errnoOf(rc) };
}

pub fn writeFd(fd: i32, buffer: []const u8) struct { rc: isize, err: i32 } {
    const rc = write(fd, buffer.ptr, buffer.len);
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
    const rc = openat(AT_FDCWD, path.ptr, @intCast(flags), @as(c_uint, mode));
    return switch (errnoOf(rc)) {
        0 => @intCast(rc),
        else => |code| -code,
    };
}

pub fn unlinkPath(path: [:0]const u8) void {
    _ = unlinkat(AT_FDCWD, path.ptr, 0);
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

// Darwin sockaddr layout (4.4BSD style with leading length byte).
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
                .family = @intCast(sock.AF_INET),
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
                .family = @intCast(sock.AF_INET6),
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
    if (fd == -1) return error.KqueueFailed;
    if (setCloexec(fd) != 0) {
        _ = close(fd);
        return error.KqueueFailed;
    }
    return @intCast(fd);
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

/// kevent change batch with per-change receipts (EV_RECEIPT). Callers set
/// EV_RECEIPT in each change's flags. Returns the receipt count, or -errno.
pub fn keventChangeReceipts(kq: i32, changes: []const Kevent, receipts: []Kevent) i32 {
    const rc = c.kevent(kq, changes.ptr, @intCast(changes.len), receipts.ptr, @intCast(receipts.len), null);
    if (rc < 0) return -errnoOf(rc);
    return @intCast(rc);
}
