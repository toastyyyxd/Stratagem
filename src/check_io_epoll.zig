pub const io_backend = .epoll;

const check = @import("io/check.zig");
pub const main = check.main;
