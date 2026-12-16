const builtin = @import("builtin");

pub const sys = switch (builtin.os.tag) {
    .linux => @import("sys/linux.zig"),
    .freebsd, .netbsd, .openbsd, .dragonfly => @import("sys/bsd.zig"),
    .macos, .ios, .tvos, .watchos, .visionos, .maccatalyst, .driverkit => @import("sys/darwin.zig"),
    .windows => @import("sys/windows.zig"),
    else => @compileError("io: no sys shim for this target yet"),
};
