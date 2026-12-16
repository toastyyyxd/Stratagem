const std = @import("std");
const builtin = @import("builtin");
const serializer = @import("../utils/zig_serializer.zig");
const diffz = @import("diffz");

// x86_64_win is only available on x86_64, so the test reflects it as .winapi there.
const has_x86_64_win = builtin.cpu.arch == .x86_64;
const VariadicFn = if (has_x86_64_win)
    *const fn (u32, ...) callconv(.{ .x86_64_win = .{} }) void
else
    *const fn (u32, ...) callconv(.c) void;

const TestItems = struct {
    pub fn GenericType(comptime T: type, comptime value: T) type {
        return struct {
            data: T = value,
            id: u32,
        };
    }
    pub fn uselessFunction() void {}
    pub const Status = enum { ok, err };
    pub const Hammer = struct {
        a: u32,
        b: f64,
        c: bool,
        d: void,
        e: type,
        f: comptime_int = 42,
        g: *const [5:0]u8,
        h: []align(16) const i32,
        i: [4]GenericType(bool, false),
        j: error{ AccessDenied, OutOfMemory }!f32,
        k: anyerror!void,
        l: enum { red, blue, green },
        m: enum(u16) { start = 0, stop = 100, _ },
        n: union(enum) {
            val: i32,
            name: []const u8,
        },
        o: union(Status) {
            ok: u32,
            err: []const u8,
        },
        p: @Vector(4, f32),
        q: @TypeOf(.this_should_be_an_enum_literal),
        r: bitpack struct(u32) {
            tag: u8,
            data: u24,
        },
        s: struct { u32, f32, bool },
        t: struct {
            inner: struct {
                val: i8,
            },
        },
        u: *const fn () void,
        v: *const fn (u32, f32) bool,
        w: *const fn (noalias *u32) void,
        x: *const fn (anytype) void,
        y: VariadicFn,
        z: *const fn () callconv(.c) void,
        aa: [*:0]allowzero align(64) const volatile u8,
        bb: *const fn () void = &uselessFunction,
        cc: struct { foo: u32, bar: []const u8 } = .{ .foo = 123, .bar = "stratageming it" },
        dd: [3]enum { one, two, three } = .{ .one, .two, .three },
        ee: ?f64 = 3.14159,
        ff: ?f64 = null,
        gg: union(enum) { a: i32, b: bool } = .{ .b = true },
    };
};

test "try to generate declaration from some vomit of a type - should match expected" {
    const expected_y = if (has_x86_64_win)
        "\n    y: *const fn (u32, ...) callconv(.winapi) void,\n"
    else
        "\n    y: *const fn (u32, ...) callconv(.c) void,\n";

    const expected =
        \\pub const Hammer = struct {
        \\    a: u32,
        \\    b: f64,
        \\    c: bool,
        \\    d: void,
        \\    e: type,
        \\    f: comptime_int = 42,
        \\    g: *const [5:0]u8,
        \\    h: []align(16) const i32,
        \\    i: [4]GenericType(bool,false),
        \\    j: error{AccessDenied,OutOfMemory}!f32,
        \\    k: anyerror!void,
        \\    l: enum {
        \\        red,
        \\        blue,
        \\        green,
        \\    },
        \\    m: enum(u16) {
        \\        start,
        \\        stop = 100,
        \\        _,
        \\    },
        \\    n: union(enum) {
        \\        val: i32,
        \\        name: []const u8,
        \\    },
        \\    o: union(Status) {
        \\        ok: u32,
        \\        err: []const u8,
        \\    },
        \\    p: @Vector(4, f32),
        \\    q: @TypeOf(.enum_literal),
        \\    r: bitpack struct(u32) {
        \\        tag: u8,
        \\        data: u24,
        \\    },
        \\    s: struct { u32, f32, bool },
        \\    t: struct {
        \\        inner: struct {
        \\            val: i8,
        \\        },
        \\    },
        \\    u: *const fn () void,
        \\    v: *const fn (u32, f32) bool,
        \\    w: *const fn (noalias *u32) void,
        \\    x: *const fn(anytype) void,
    ++ expected_y ++
        \\    z: *const fn () callconv(.c) void,
        \\    aa: [*:0]allowzero volatile align(64) const u8,
        \\    bb: *const fn () void = <function>,
        \\    cc: struct {
        \\        foo: u32,
        \\        bar: []const u8,
        \\    } = .{
        \\        .foo = 123,
        \\        .bar = "stratageming it",
        \\    },
        \\    dd: [3]enum {
        \\        one,
        \\        two,
        \\        three,
        \\    } = .{ .one, .two, .three },
        \\    ee: ?f64 = 3.14159,
        \\    ff: ?f64 = null,
        \\    gg: union(enum) {
        \\        a: i32,
        \\        b: bool,
        \\    } = .{ .b = true },
        \\};
    ;

    const answer = comptime serializer.generateDecl("Hammer", TestItems.Hammer, .{});
    if (!std.mem.eql(u8, expected, answer)) {
        const differ = diffz.initDefault(std.testing.io, std.testing.allocator);
        var res = try differ.diff(expected, answer, false, .none);
        defer diffz.deinitDiffList(std.testing.allocator, &res);
        for (res.items) |diff| {
            const sign: u8 = switch (diff.operation) {
                .delete => '-',
                .equal => '=',
                .insert => '+',
            };
            var it = std.mem.splitAny(u8, diff.text, "\n");
            while (it.peek() != null) {
                std.debug.print("{c} {s}\n", .{ sign, it.next().? });
            }
        }
        @panic("Does not match expected string.");
    }
}
