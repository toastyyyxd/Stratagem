//! Windows syscall shim. The stdlib ships Winsock and kernel32 constants but
//! no declarations, so we declare the entry points the io layer uses here.
//! Constants and struct layouts come from the bundled mingw-w64 headers. The
//! extension GUIDs are the documented WSAID values.

const std = @import("std");
const builtin = @import("builtin");
const request = @import("../request.zig");

pub const Handle = request.Handle;

fn toSocket(h: Handle) usize {
    return @intFromPtr(h);
}

fn fromSocket(s: usize) Handle {
    return @ptrFromInt(s);
}

pub const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

/// OVERLAPPED. Layout matches minwinbase.h on x86 and x86_64.
pub const Overlapped = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?*anyopaque = null,
};

/// OVERLAPPED_ENTRY, returned by GetQueuedCompletionStatusEx.
pub const Completion = extern struct {
    key: usize,
    overlapped: ?*Overlapped,
    internal: usize,
    bytes: u32,
};

/// WSABUF. The length comes before the pointer in Winsock.
pub const WsaBuf = extern struct {
    len: u32,
    buf: [*]u8,
};

/// sockaddr_storage. The driver keeps connect and AcceptEx addresses here until
/// the kernel reports completion.
pub const SockaddrStorage = extern struct {
    family: u16 align(8),
    padding: [126]u8 = undefined,
};

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
};

const SockaddrIn6 = extern struct {
    family: u16,
    port: u16,
    flowinfo: u32,
    addr: [16]u8,
    scope_id: u32,
};

const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,
};

comptime {
    std.debug.assert(@sizeOf(Overlapped) == if (@sizeOf(usize) == 8) 32 else 20);
    std.debug.assert(@sizeOf(Completion) == if (@sizeOf(usize) == 8) 32 else 20);
    std.debug.assert(@sizeOf(SockaddrStorage) == 128);
    std.debug.assert(@sizeOf(SockaddrIn) == 16);
    std.debug.assert(@sizeOf(SockaddrIn6) == 28);
}

const af_inet: i32 = 2;
const af_inet6: i32 = 23;
const sock_stream: i32 = 1;
const sock_dgram: i32 = 2;

const wsa_flag_overlapped: u32 = 0x01;
const wsa_flag_no_handle_inherit: u32 = 0x80;

const wsa_io_pending: i32 = 997;
const wsa_einval: i32 = 10022;

const sol_socket: i32 = 0xffff;
const so_sndbuf: i32 = 0x1001;
const so_update_accept_context: i32 = 0x700b;
const so_update_connect_context: i32 = 0x7010;
const sio_get_extension_function_pointer: u32 = 0xc8000006;

pub const status_cancelled: usize = 0xc0000120;
const wait_timeout: u32 = 258;

const generic_read: u32 = 0x80000000;
const generic_write: u32 = 0x40000000;
const file_share_all: u32 = 0x00000007;
const create_always: u32 = 2;
const open_existing: u32 = 3;
const file_attribute_normal: u32 = 0x80;
const file_flag_overlapped: u32 = 0x40000000;

pub const open_write_flags: u32 = generic_write;
pub const open_read_flags: u32 = generic_read;

/// Completion key for wake packets posted by `wake`.
pub const wake_key: usize = 0;
/// Completion key for handles associated with a driver port.
pub const handle_key: usize = 1;

/// FILE_COMPLETION_INFORMATION, used with FileReplaceCompletionInformation to
/// move a handle to another completion port.
const FileCompletionInformation = extern struct {
    port: ?Handle,
    key: ?*anyopaque,
};

// The extension GUIDs from mswsock.h.
const guid_acceptex: Guid = .{
    .data1 = 0xb5367df1,
    .data2 = 0xcbac,
    .data3 = 0x11cf,
    .data4 = .{ 0x95, 0xca, 0x00, 0x80, 0x5f, 0x48, 0xa1, 0x92 },
};
const guid_connectex: Guid = .{
    .data1 = 0x25a207b9,
    .data2 = 0xddf3,
    .data3 = 0x4660,
    .data4 = .{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e },
};

extern "kernel32" fn CloseHandle(hObject: Handle) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CreateIoCompletionPort(
    file_handle: Handle,
    existing_completion_port: ?Handle,
    completion_key: usize,
    concurrent_threads: u32,
) callconv(.winapi) ?Handle;
extern "kernel32" fn GetQueuedCompletionStatusEx(
    port: Handle,
    entries: [*]Completion,
    count: u32,
    removed: *u32,
    timeout_ms: u32,
    alertable: i32,
) callconv(.winapi) i32;
extern "kernel32" fn PostQueuedCompletionStatus(
    port: Handle,
    bytes: u32,
    completion_key: usize,
    overlapped: ?*Overlapped,
) callconv(.winapi) i32;
extern "kernel32" fn CancelIoEx(hFile: Handle, overlapped: ?*Overlapped) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW(
    name: [*:0]const u16,
    access: u32,
    share: u32,
    security: ?*anyopaque,
    disposition: u32,
    flags: u32,
    template: ?Handle,
) callconv(.winapi) Handle;
extern "kernel32" fn ReadFile(
    hFile: Handle,
    buffer: ?*anyopaque,
    bytes: u32,
    transferred: *u32,
    overlapped: ?*Overlapped,
) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(
    hFile: Handle,
    buffer: ?*const anyopaque,
    bytes: u32,
    transferred: *u32,
    overlapped: ?*Overlapped,
) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(
    hFile: Handle,
    overlapped: *Overlapped,
    transferred: *u32,
    wait: i32,
) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(
    attributes: ?*anyopaque,
    manual_reset: i32,
    initial_state: i32,
    name: ?*const u16,
) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(event: Handle) callconv(.winapi) i32;
extern "kernel32" fn CreateSemaphoreW(
    attributes: ?*anyopaque,
    initial_count: i32,
    maximum_count: i32,
    name: ?*const u16,
) callconv(.winapi) ?Handle;
extern "kernel32" fn ReleaseSemaphore(semaphore: Handle, release_count: i32, previous: ?*i32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(handle: Handle, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn QueryPerformanceCounter(counter: *i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(frequency: *i64) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) i32;

extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) i32;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
extern "ws2_32" fn WSASocketW(
    af: i32,
    socket_type: i32,
    protocol: i32,
    protocol_info: ?*anyopaque,
    group: u32,
    flags: u32,
) callconv(.winapi) usize;
extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
extern "ws2_32" fn bind(s: usize, name: *const anyopaque, namelen: i32) callconv(.winapi) i32;
extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
extern "ws2_32" fn getsockname(s: usize, name: *anyopaque, namelen: *i32) callconv(.winapi) i32;
extern "ws2_32" fn connect(s: usize, name: *const anyopaque, namelen: i32) callconv(.winapi) i32;
extern "ws2_32" fn send(s: usize, buffer: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
extern "ws2_32" fn recv(s: usize, buffer: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
extern "ws2_32" fn setsockopt(
    s: usize,
    level: i32,
    optname: i32,
    optval: ?*const anyopaque,
    optlen: i32,
) callconv(.winapi) i32;
extern "ws2_32" fn WSAIoctl(
    s: usize,
    code: u32,
    in_buffer: *const anyopaque,
    in_length: u32,
    out_buffer: *anyopaque,
    out_length: u32,
    returned: *u32,
    overlapped: ?*Overlapped,
    routine: ?*anyopaque,
) callconv(.winapi) i32;
extern "ws2_32" fn WSARecv(
    s: usize,
    buffers: [*]WsaBuf,
    count: u32,
    bytes: *u32,
    flags: *u32,
    overlapped: *Overlapped,
    routine: ?*anyopaque,
) callconv(.winapi) i32;
extern "ws2_32" fn WSASend(
    s: usize,
    buffers: [*]WsaBuf,
    count: u32,
    bytes: *u32,
    flags: u32,
    overlapped: *Overlapped,
    routine: ?*anyopaque,
) callconv(.winapi) i32;
extern "ws2_32" fn WSAGetOverlappedResult(
    s: usize,
    overlapped: *Overlapped,
    bytes: *u32,
    wait: i32,
    flags: *u32,
) callconv(.winapi) i32;

const AcceptExFn = *const fn (
    listener: usize,
    accept_socket: usize,
    out_buffer: *anyopaque,
    receive_len: u32,
    local_len: u32,
    remote_len: u32,
    bytes: *u32,
    overlapped: *Overlapped,
) callconv(.winapi) i32;

const ConnectExFn = *const fn (
    s: usize,
    name: *const anyopaque,
    namelen: i32,
    send_buffer: ?*const anyopaque,
    send_len: u32,
    bytes_sent: *u32,
    overlapped: *Overlapped,
) callconv(.winapi) i32;

var wsa_state = std.atomic.Value(u8).init(0);
var wsa_failed = false;

/// Initialise Winsock once per process. We never clean it up, because the
/// process lifetime is the intended scope.
pub fn wsaStartup() !void {
    while (true) {
        const state = wsa_state.load(.acquire);
        if (state == 2) {
            if (wsa_failed) return error.WsaStartupFailed;
            return;
        }
        if (state == 0) {
            if (wsa_state.cmpxchgWeak(0, 1, .acq_rel, .acquire) == null) {
                var data: [1024]u8 align(8) = undefined;
                const rc = WSAStartup(0x0202, &data);
                if (rc != 0) {
                    wsa_failed = true;
                    wsa_state.store(2, .release);
                    return error.WsaStartupFailed;
                }
                wsa_state.store(2, .release);
                return;
            }
        } else {
            std.Thread.yield() catch {};
        }
    }
}

pub fn mapErr(code: i32) anyerror {
    return switch (code) {
        2, 3 => error.FileNotFound,
        5, 10013 => error.AccessDenied,
        80, 183 => error.PathAlreadyExists,
        87, 10022 => error.InvalidArgument,
        206 => error.NameTooLong,
        258 => error.Timeout,
        995 => error.Canceled,
        10004 => error.Interrupted,
        10024 => error.ProcessFdQuotaExceeded,
        10035 => error.WouldBlock,
        10048 => error.AddressInUse,
        10049 => error.AddressNotAvailable,
        10053, 10054, 10058 => error.ConnectionResetByPeer,
        10055 => error.SystemResources,
        10057 => error.SocketNotConnected,
        10060 => error.Timeout,
        10061 => error.ConnectionRefused,
        10065 => error.NetworkUnreachable,
        else => error.Unexpected,
    };
}

pub fn openSocket(domain: request.Domain, kind: request.SocketKind) !Handle {
    try wsaStartup();
    const af: i32 = switch (domain) {
        .ipv4 => af_inet,
        .ipv6 => af_inet6,
    };
    const st: i32 = switch (kind) {
        .stream => sock_stream,
        .dgram => sock_dgram,
    };
    const s = WSASocketW(af, st, 0, null, 0, wsa_flag_overlapped | wsa_flag_no_handle_inherit);
    if (s == std.math.maxInt(usize)) return mapErr(WSAGetLastError());
    return fromSocket(s);
}

pub fn fillSockaddr(address: request.Address, storage: *SockaddrStorage) i32 {
    switch (address) {
        .ipv4 => |a| {
            const sa: SockaddrIn = .{
                .family = @intCast(af_inet),
                .port = std.mem.nativeToBig(u16, a.port),
                .addr = @bitCast(a.bytes),
            };
            const bytes = std.mem.asBytes(&sa);
            @memcpy(std.mem.asBytes(storage)[0..bytes.len], bytes);
            return @intCast(@sizeOf(SockaddrIn));
        },
        .ipv6 => |a| {
            const sa: SockaddrIn6 = .{
                .family = @intCast(af_inet6),
                .port = std.mem.nativeToBig(u16, a.port),
                .flowinfo = 0,
                .addr = a.bytes,
                .scope_id = 0,
            };
            const bytes = std.mem.asBytes(&sa);
            @memcpy(std.mem.asBytes(storage)[0..bytes.len], bytes);
            return @intCast(@sizeOf(SockaddrIn6));
        },
    }
}

pub fn socketFamily(fd: Handle) !u16 {
    var storage = std.mem.zeroes(SockaddrStorage);
    var len: i32 = @sizeOf(SockaddrStorage);
    if (getsockname(toSocket(fd), &storage, &len) != 0) return mapErr(WSAGetLastError());
    return storage.family;
}

pub fn acceptSocket(family: u16) !Handle {
    try wsaStartup();
    const s = WSASocketW(@intCast(family), sock_stream, 0, null, 0, wsa_flag_overlapped | wsa_flag_no_handle_inherit);
    if (s == std.math.maxInt(usize)) return mapErr(WSAGetLastError());
    return fromSocket(s);
}

pub fn bindFd(fd: Handle, address: request.Address) i32 {
    var storage = std.mem.zeroes(SockaddrStorage);
    const len = fillSockaddr(address, &storage);
    if (bind(toSocket(fd), &storage, len) != 0) return WSAGetLastError();
    return 0;
}

pub fn listenFd(fd: Handle, backlog: u16) i32 {
    if (listen(toSocket(fd), @intCast(backlog)) != 0) return WSAGetLastError();
    return 0;
}

pub fn closeFd(fd: Handle) void {
    forgetHandle(fd);
    _ = closesocket(toSocket(fd));
}

pub fn closeFile(fd: Handle) void {
    forgetHandle(fd);
    _ = CloseHandle(fd);
}

pub fn setSendBufferSize(fd: Handle, size: u32) !void {
    const value: i32 = @intCast(size);
    if (setsockopt(toSocket(fd), sol_socket, so_sndbuf, @ptrCast(&value), @sizeOf(i32)) != 0) {
        return error.SetsockoptFailed;
    }
}

pub fn writeFd(fd: Handle, buffer: []const u8) struct { rc: isize, err: i32 } {
    const rc = send(toSocket(fd), buffer.ptr, @intCast(buffer.len), 0);
    if (rc < 0) return .{ .rc = -1, .err = WSAGetLastError() };
    return .{ .rc = rc, .err = 0 };
}

pub fn readFd(fd: Handle, buffer: []u8) struct { rc: isize, err: i32 } {
    const rc = recv(toSocket(fd), buffer.ptr, @intCast(buffer.len), 0);
    if (rc < 0) return .{ .rc = -1, .err = WSAGetLastError() };
    return .{ .rc = rc, .err = 0 };
}

pub fn processId() u32 {
    return GetCurrentProcessId();
}

fn utf16Path(path: []const u8, out: []u16) ![:0]const u16 {
    // A UTF-8 byte encodes at most one UTF-16 code unit, so this bound keeps
    // the conversion inside `out`.
    if (path.len >= out.len) return error.NameTooLong;
    const len = std.unicode.utf8ToUtf16Le(out, path) catch return error.InvalidUtf8;
    out[len] = 0;
    return out[0..len :0];
}

pub fn unlinkPath(path: [:0]const u8) void {
    var buf: [512]u16 = undefined;
    const wpath = utf16Path(path, &buf) catch return;
    _ = DeleteFileW(wpath.ptr);
}

/// Blocking loopback socket pair for the smoke check. The returned handles are
/// overlapped-capable, so the driver can use them directly.
pub fn makeSocketPair() ![2]Handle {
    try wsaStartup();

    const listener = try openSocket(.ipv4, .stream);
    defer closeFd(listener);

    const any_addr: request.Address = .{ .ipv4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
    if (bindFd(listener, any_addr) != 0) return error.BindFailed;
    if (listenFd(listener, 1) != 0) return error.ListenFailed;

    var sa = std.mem.zeroes(SockaddrStorage);
    var sa_len: i32 = @sizeOf(SockaddrStorage);
    if (getsockname(toSocket(listener), &sa, &sa_len) != 0) return error.GetsocknameFailed;
    const bound = @as(*const SockaddrIn, @ptrCast(&sa));
    const port = std.mem.bigToNative(u16, bound.port);

    const client = try openSocket(.ipv4, .stream);
    errdefer closeFd(client);
    const accepted = try acceptSocket(@intCast(af_inet));
    errdefer closeFd(accepted);

    const accept_ex = try loadExtension(AcceptExFn, toSocket(listener), &guid_acceptex);
    const event: ?Handle = CreateEventW(null, 1, 0, null);
    if (event == null) return error.EventCreateFailed;
    defer _ = CloseHandle(event.?);

    var overlapped: Overlapped = .{ .hEvent = event };
    var accept_buf: [96]u8 align(8) = undefined;
    var bytes: u32 = 0;
    const addr_len: u32 = @sizeOf(SockaddrIn) + 16;

    const started = accept_ex(
        toSocket(listener),
        toSocket(accepted),
        &accept_buf,
        0,
        addr_len,
        addr_len,
        &bytes,
        &overlapped,
    );
    var pending = false;
    if (started == 0) {
        const err = WSAGetLastError();
        if (err != wsa_io_pending) return mapErr(err);
        pending = true;
    }

    const loopback: request.Address = .{ .ipv4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = port } };
    if (connectFd(client, loopback) != 0) return error.ConnectFailed;

    if (pending) {
        if (WaitForSingleObject(event.?, 0xffffffff) != 0) return error.AcceptFailed;
    }

    var flags: u32 = 0;
    if (WSAGetOverlappedResult(toSocket(listener), &overlapped, &bytes, 0, &flags) == 0) {
        return mapErr(WSAGetLastError());
    }
    if (updateAcceptContext(listener, accepted) != 0) return error.UpdateAcceptContextFailed;

    return .{ accepted, client };
}

pub fn connectFd(fd: Handle, address: request.Address) i32 {
    var storage = std.mem.zeroes(SockaddrStorage);
    const len = fillSockaddr(address, &storage);
    if (connect(toSocket(fd), &storage, len) != 0) return WSAGetLastError();
    return 0;
}

/// Open a file for overlapped io. `flags` carries `open_read_flags` and/or
/// `open_write_flags`. A write open creates or truncates, and a read open has
/// to exist already.
pub fn openFile(path: [:0]const u8, flags: u32) !Handle {
    var buf: [512]u16 = undefined;
    const wpath = try utf16Path(path, &buf);

    const want_read = flags & open_read_flags != 0;
    const want_write = flags & open_write_flags != 0;
    if (!want_read and !want_write) return error.InvalidArgument;
    const access: u32 = (if (want_read) generic_read else 0) | (if (want_write) generic_write else 0);
    const disposition: u32 = if (want_write) create_always else open_existing;

    const h = CreateFileW(
        wpath.ptr,
        access,
        file_share_all,
        null,
        disposition,
        file_attribute_normal | file_flag_overlapped,
        null,
    );
    if (h == invalid_handle) return mapErr(@intCast(GetLastError()));
    return h;
}

// Win32 rejects CreateIoCompletionPort on a handle that is already associated
// (ERROR_INVALID_PARAMETER), so we remember which port owns each handle. We
// drop entries when a handle closes, which also keeps reused handle values
// correct.
var assoc_lock = std.atomic.Value(u8).init(0);
var assoc_map: std.AutoHashMapUnmanaged(usize, usize) = .{};

fn lockAssoc() void {
    while (assoc_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        while (assoc_lock.load(.monotonic) != 0) std.Thread.yield() catch {};
    }
}

fn unlockAssoc() void {
    assoc_lock.store(0, .release);
}

fn forgetHandle(handle: Handle) void {
    lockAssoc();
    defer unlockAssoc();
    _ = assoc_map.remove(@intFromPtr(handle));
}

fn forgetPort(port: Handle) void {
    lockAssoc();
    defer unlockAssoc();
    const pkey = @intFromPtr(port);
    while (true) {
        var found: ?usize = null;
        var it = assoc_map.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == pkey) {
                found = entry.key_ptr.*;
                break;
            }
        }
        const key = found orelse break;
        _ = assoc_map.remove(key);
    }
}

pub fn createCompletionPort() !Handle {
    const port = CreateIoCompletionPort(invalid_handle, null, 0, 0);
    if (port == null) return mapErr(@intCast(GetLastError()));
    return port.?;
}

pub fn closeCompletionPort(port: Handle) void {
    forgetPort(port);
    _ = CloseHandle(port);
}

/// Completion port for an associated handle, or null if this layer has not
/// associated it. Used to route ops to the handle's current owner after a
/// migration changes its port.
pub fn completionPortOf(handle: Handle) ?Handle {
    lockAssoc();
    defer unlockAssoc();
    const pkey = assoc_map.get(@intFromPtr(handle)) orelse return null;
    return @ptrFromInt(pkey);
}

/// Associate a handle with `port`. The first call binds the handle, and later
/// calls for the same port do nothing. A call for a different port reassociates
/// an idle handle with FileReplaceCompletionInformation. The kernel rejects
/// that while an overlapped op is pending on the handle. We update the map only
/// after the kernel accepts the replacement.
pub fn associate(port: Handle, handle: Handle, key: usize) !void {
    const hkey = @intFromPtr(handle);
    const pkey = @intFromPtr(port);

    lockAssoc();
    defer unlockAssoc();

    if (assoc_map.getPtr(hkey)) |existing| {
        if (existing.* == pkey) return;
        try replaceCompletionPort(handle, port, key);
        existing.* = pkey;
        return;
    }

    const rc = CreateIoCompletionPort(handle, port, key, 0);
    if (rc == null) return mapErr(@intCast(GetLastError()));
    if (rc.? != port) return error.CompletionPortMismatch;
    assoc_map.put(std.heap.page_allocator, hkey, pkey) catch return error.OutOfMemory;
}

/// NtSetInformationFile(FileReplaceCompletionInformation), supported from
/// Windows 8.1. It cannot move a handle with pending I/O, which the kernel
/// reports as STATUS_UNSUCCESSFUL.
fn replaceCompletionPort(handle: Handle, port: Handle, key: usize) !void {
    var iosb: std.os.windows.IO_STATUS_BLOCK = undefined;
    var info = FileCompletionInformation{
        .port = port,
        .key = @ptrFromInt(key),
    };
    const status = std.os.windows.ntdll.NtSetInformationFile(
        handle,
        &iosb,
        @ptrCast(&info),
        @sizeOf(FileCompletionInformation),
        .ReplaceCompletion,
    );
    switch (@backingInt(status)) {
        0x00000000 => return,
        // STATUS_UNSUCCESSFUL means pending I/O on the handle prevents the move.
        0xc0000001 => return error.CompletionPortBusy,
        // STATUS_NOT_IMPLEMENTED, STATUS_INVALID_INFO_CLASS, STATUS_NOT_SUPPORTED.
        0xc0000002, 0xc0000003, 0xc00000bb => return error.Unsupported,
        // STATUS_INVALID_PARAMETER, STATUS_INVALID_HANDLE.
        0xc000000d => return error.InvalidArgument,
        0xc0000008 => return error.InvalidHandle,
        else => return error.Unexpected,
    }
}

pub fn postWake(port: Handle) void {
    _ = PostQueuedCompletionStatus(port, 0, wake_key, null);
}

/// Dequeue completions. A timeout returns zero entries without logging.
pub fn waitCompletions(port: Handle, entries: []Completion, timeout_ms: u32) usize {
    var removed: u32 = 0;
    if (GetQueuedCompletionStatusEx(port, entries.ptr, @intCast(entries.len), &removed, timeout_ms, 0) == 0) {
        const err = GetLastError();
        if (err != wait_timeout) {
            std.log.err("GetQueuedCompletionStatusEx failed: {d}", .{err});
        }
        return 0;
    }
    return @intCast(removed);
}

/// Ask the kernel to cancel one overlapped operation. Returns 0 on success or
/// the Win32 error code. ERROR_NOT_FOUND means the op already completed and its
/// packet is on the queue.
pub fn cancelOverlapped(handle: Handle, overlapped: *Overlapped) i32 {
    if (CancelIoEx(handle, overlapped) != 0) return 0;
    return @intCast(GetLastError());
}

pub fn overlappedSocketError(handle: Handle, overlapped: *Overlapped) i32 {
    var bytes: u32 = 0;
    var flags: u32 = 0;
    if (WSAGetOverlappedResult(toSocket(handle), overlapped, &bytes, 0, &flags) != 0) return 0;
    return WSAGetLastError();
}

pub fn overlappedFileError(handle: Handle, overlapped: *Overlapped) i32 {
    var bytes: u32 = 0;
    if (GetOverlappedResult(handle, overlapped, &bytes, 0) != 0) return 0;
    return @intCast(GetLastError());
}

fn loadExtension(comptime Fn: type, s: usize, guid: *const Guid) !Fn {
    var fn_ptr: Fn = undefined;
    var returned: u32 = 0;
    const rc = WSAIoctl(
        s,
        sio_get_extension_function_pointer,
        guid,
        @sizeOf(Guid),
        @ptrCast(&fn_ptr),
        @sizeOf(Fn),
        &returned,
        null,
        null,
    );
    if (rc != 0) return mapErr(WSAGetLastError());
    return fn_ptr;
}

pub fn startAccept(
    listener: Handle,
    accept_socket: Handle,
    out_buffer: []u8,
    family: u16,
    overlapped: *Overlapped,
) !void {
    const accept_ex = try loadExtension(AcceptExFn, toSocket(listener), &guid_acceptex);
    const addr_len: u32 = if (family == af_inet6) @sizeOf(SockaddrIn6) else @sizeOf(SockaddrIn);
    const local_len = addr_len + 16;
    const remote_len = addr_len + 16;
    if (out_buffer.len < local_len + remote_len) return error.InvalidArgument;

    var bytes: u32 = 0;
    if (accept_ex(
        toSocket(listener),
        toSocket(accept_socket),
        out_buffer.ptr,
        0,
        local_len,
        remote_len,
        &bytes,
        overlapped,
    ) == 0) {
        const err = WSAGetLastError();
        if (err != wsa_io_pending) return mapErr(err);
    }
}

pub fn startConnect(fd: Handle, address: *const SockaddrStorage, length: i32, overlapped: *Overlapped) !void {
    const s = toSocket(fd);

    // ConnectEx requires a bound socket. A wildcard bind is harmless when the
    // socket is already bound, and Winsock reports WSAEINVAL then.
    var wild = std.mem.zeroes(SockaddrStorage);
    wild.family = address.family;
    const wild_len: i32 = if (address.family == af_inet6) @sizeOf(SockaddrIn6) else @sizeOf(SockaddrIn);
    if (bind(s, &wild, wild_len) != 0) {
        const err = WSAGetLastError();
        if (err != wsa_einval) return mapErr(err);
    }

    const connect_ex = try loadExtension(ConnectExFn, s, &guid_connectex);
    var bytes: u32 = 0;
    if (connect_ex(s, address, length, null, 0, &bytes, overlapped) == 0) {
        const err = WSAGetLastError();
        if (err != wsa_io_pending) return mapErr(err);
    }
}

pub fn updateAcceptContext(listener: Handle, accepted: Handle) i32 {
    var s = toSocket(listener);
    if (setsockopt(toSocket(accepted), sol_socket, so_update_accept_context, @ptrCast(&s), @sizeOf(usize)) != 0) {
        return WSAGetLastError();
    }
    return 0;
}

pub fn updateConnectContext(fd: Handle) i32 {
    if (setsockopt(toSocket(fd), sol_socket, so_update_connect_context, null, 0) != 0) {
        return WSAGetLastError();
    }
    return 0;
}

pub fn startRecv(fd: Handle, wsabuf: *WsaBuf, bytes: *u32, flags: *u32, overlapped: *Overlapped) !void {
    bytes.* = 0;
    flags.* = 0;
    if (WSARecv(toSocket(fd), @ptrCast(wsabuf), 1, bytes, flags, overlapped, null) == 0) return;
    const err = WSAGetLastError();
    if (err != wsa_io_pending) return mapErr(err);
}

pub fn startSend(fd: Handle, wsabuf: *WsaBuf, bytes: *u32, overlapped: *Overlapped) !void {
    bytes.* = 0;
    if (WSASend(toSocket(fd), @ptrCast(wsabuf), 1, bytes, 0, overlapped, null) == 0) return;
    const err = WSAGetLastError();
    if (err != wsa_io_pending) return mapErr(err);
}

pub fn startReadFile(fd: Handle, buffer: []u8, offset: u64, bytes: *u32, overlapped: *Overlapped) !void {
    overlapped.Offset = @truncate(offset);
    overlapped.OffsetHigh = @truncate(offset >> 32);
    bytes.* = 0;
    if (ReadFile(fd, buffer.ptr, @intCast(buffer.len), bytes, overlapped) != 0) return;
    const err = GetLastError();
    if (err != 997) return mapErr(@intCast(err));
}

pub fn startWriteFile(fd: Handle, buffer: []const u8, offset: u64, bytes: *u32, overlapped: *Overlapped) !void {
    overlapped.Offset = @truncate(offset);
    overlapped.OffsetHigh = @truncate(offset >> 32);
    bytes.* = 0;
    if (WriteFile(fd, buffer.ptr, @intCast(buffer.len), bytes, overlapped) != 0) return;
    const err = GetLastError();
    if (err != 997) return mapErr(@intCast(err));
}

pub fn nowNs() u64 {
    var counter: i64 = 0;
    var frequency: i64 = 0;
    if (QueryPerformanceCounter(&counter) == 0) return 0;
    if (QueryPerformanceFrequency(&frequency) == 0) return 0;
    if (counter < 0 or frequency <= 0) return 0;

    const counts: u64 = @intCast(counter);
    const freq: u64 = @intCast(frequency);
    const seconds = counts / freq;
    const remainder = counts % freq;
    return seconds * std.time.ns_per_s + (remainder * std.time.ns_per_s) / freq;
}

/// Wake handle. On Windows this is an auto-reset event, or a semaphore when the
/// sidecar needs one permit per wake. The IOCP driver does not use it, because
/// it posts completion packets to its port.
pub const Wake = struct {
    handle: Handle,
    semaphore: bool = false,
};

pub fn wakeCreate() !Wake {
    const h = CreateEventW(null, 0, 0, null);
    if (h == null) return error.EventCreateFailed;
    return .{ .handle = h.? };
}

pub fn wakeWrite(w: Wake) void {
    if (w.semaphore) {
        _ = ReleaseSemaphore(w.handle, 1, null);
    } else {
        _ = SetEvent(w.handle);
    }
}

pub fn wakeRead(w: Wake) void {
    _ = WaitForSingleObject(w.handle, 0);
}

pub fn wakeClose(w: Wake) void {
    _ = CloseHandle(w.handle);
}

pub fn semCreate() !Wake {
    const h = CreateSemaphoreW(null, 0, std.math.maxInt(i32), null);
    if (h == null) return error.SemaphoreCreateFailed;
    return .{ .handle = h.?, .semaphore = true };
}

pub fn semWait(w: Wake) bool {
    return WaitForSingleObject(w.handle, 0xffffffff) == 0;
}
