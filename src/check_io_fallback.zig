//! Runs the io smoke check with io_uring blocked, so the process has to fall
//! back to epoll.

const std = @import("std");
const linux = std.os.linux;
const check = @import("io/check.zig");

const SockFilter = extern struct {
    code: u16,
    jt: u8,
    jf: u8,
    k: u32,
};

const SockFprog = extern struct {
    len: u16,
    filter: [*]const SockFilter,
};

const bpf_ld_w_abs: u16 = 0x20;
const bpf_jmp_jeq_k: u16 = 0x15;
const bpf_ret_k: u16 = 0x06;

const filter = [_]SockFilter{
    .{ .code = bpf_ld_w_abs, .jt = 0, .jf = 0, .k = 0 },
    .{ .code = bpf_jmp_jeq_k, .jt = 0, .jf = 1, .k = @intCast(@backingInt(linux.SYS.io_uring_setup)) },
    .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ERRNO | 1 },
    .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW },
};

pub fn main() !void {
    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) {
        return error.SeccompSetupFailed;
    }
    var program: SockFprog = .{ .len = filter.len, .filter = &filter };
    if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &program)) != .SUCCESS) {
        return error.SeccompSetupFailed;
    }
    try check.main();
}
