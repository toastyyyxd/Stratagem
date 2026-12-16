const std = @import("std");
const hwloc = @import("hwloc");
const Self = @This();

pub const Topology = Self;

pub const nominal_capacity: u16 = 1024;

/// Ranks deeper than this round capacity down to zero.
const max_capacity_shift: u32 = 10;

pub const PhysThreadId = extern struct {
    os_index: u32,
    /// Package index, stored as `numa` because the pool sorts on it.
    numa: u16,
    die: u16,
    cluster: u16,
    core: u16,
    /// PU index inside its core. 0 is primary.
    thread: u16,
    /// cpukind rank. 0 is efficiency, higher is faster.
    efficiency_class: u8,
    capacity: u16 = nominal_capacity,

    pub fn format(self: PhysThreadId, comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
        try writer.print(
            "PhysThreadId{{ .cpu={d}, .numa={d}, .die={d}, .cl={d}, .core={d}, .thr={d}, .eff={d}, .cap={d} }}",
            .{ self.os_index, self.numa, self.die, self.cluster, self.core, self.thread, self.efficiency_class, self.capacity },
        );
    }
};

allocator: std.mem.Allocator,
io: std.Io,
topology: *hwloc.struct_hwloc_topology,
/// The caller may reorder this in place.
threads: []PhysThreadId,

fn do(r: c_int) !void {
    if (r >= 0) return;
    // we read libc errno because hwloc sets it, and the accessor name differs on macOS
    const errno = std.c._errno().*;
    if (errno == hwloc.ENOSYS) return error.UnsupportedSystem;
    if (errno == hwloc.ENOMEM) return error.OutOfMemory;
    if (errno == hwloc.EINVAL) return error.BadHwlocAbi;
    std.log.err("Other HWLOC error with return value {}: {s}", .{ r, hwloc.strerror(errno) });
    return error.AnyHwlocError;
}

pub fn init(allocator: std.mem.Allocator, io: std.Io) !Self {
    var self: Self = .{
        .allocator = allocator,
        .io = io,
        .topology = undefined,
        .threads = &.{},
    };
    try do(hwloc.hwloc_topology_init(@ptrCast(&self.topology)));
    return self;
}

pub fn load(self: *Self) !void {
    try do(hwloc.hwloc_topology_load(self.topology));
    try do(hwloc.hwloc_topology_abi_check(self.topology));
    self.threads = try self.buildThreads();
}

pub fn count(self: *const Self) usize {
    return self.threads.len;
}

pub fn pin(self: *const Self, thread: PhysThreadId) !void {
    const cpuset = hwloc.hwloc_bitmap_alloc() orelse return error.OutOfMemory;
    defer hwloc.hwloc_bitmap_free(cpuset);
    try do(hwloc.hwloc_bitmap_set(cpuset, @intCast(thread.os_index)));
    try do(hwloc.hwloc_set_cpubind(self.topology, cpuset, @intCast(hwloc.HWLOC_CPUBIND_THREAD)));
}

const Kind = struct {
    cpuset: *hwloc.struct_hwloc_bitmap_s,
    /// -1 when hwloc could not rank the kinds.
    efficiency: i32,
};

fn loadKinds(self: *const Self) ![]Kind {
    const nr = hwloc.hwloc_cpukinds_get_nr(self.topology, 0);
    const kind_count: usize = if (nr > 0) @intCast(nr) else 0;
    const kinds = try self.allocator.alloc(Kind, kind_count);
    errdefer self.allocator.free(kinds);

    var built: usize = 0;
    errdefer for (kinds[0..built]) |kind| hwloc.hwloc_bitmap_free(kind.cpuset);

    for (kinds, 0..) |*kind, i| {
        const cpuset = hwloc.hwloc_bitmap_alloc() orelse return error.OutOfMemory;
        errdefer hwloc.hwloc_bitmap_free(cpuset);
        var efficiency: c_int = -1;
        try do(hwloc.hwloc_cpukinds_get_info(self.topology, @intCast(i), cpuset, &efficiency, null, null, 0));
        kind.* = .{ .cpuset = cpuset, .efficiency = efficiency };
        built += 1;
    }
    return kinds;
}

fn freeKinds(self: *const Self, kinds: []Kind) void {
    for (kinds) |kind| hwloc.hwloc_bitmap_free(kind.cpuset);
    self.allocator.free(kinds);
}

fn kindOf(kinds: []const Kind, os_index: u32) ?usize {
    for (kinds, 0..) |kind, i| {
        if (hwloc.hwloc_bitmap_isset(kind.cpuset, @intCast(os_index)) != 0) return i;
    }
    return null;
}

/// Capacity by kind rank. The top kind gets nominal, each lower rank halves it,
/// and unranked stays nominal.
fn capacityFor(kinds: []const Kind, kind_index: usize) struct { efficiency_class: u8, capacity: u16 } {
    if (kinds.len < 2) return .{ .efficiency_class = 0, .capacity = nominal_capacity };
    const rank = kinds[kind_index].efficiency;
    if (rank < 0) return .{ .efficiency_class = 0, .capacity = nominal_capacity };

    const efficiency_class = std.math.cast(u8, rank) orelse 0;
    const top_rank: u32 = @intCast(kinds.len - 1);
    const shift: u4 = @intCast(@min(top_rank -| @as(u32, @intCast(rank)), max_capacity_shift));
    return .{ .efficiency_class = efficiency_class, .capacity = nominal_capacity >> shift };
}

fn buildThreads(self: *Self) ![]PhysThreadId {
    const nr_pus = hwloc.hwloc_get_nbobjs_by_type(self.topology, hwloc.HWLOC_OBJ_PU);
    if (nr_pus <= 0) return error.MisconfiguredHwloc;
    const pu_count: usize = @intCast(nr_pus);
    if (pu_count > std.math.maxInt(u16)) return error.TooManyCpus;

    const kinds = try self.loadKinds();
    defer self.freeKinds(kinds);

    const threads = try self.allocator.alloc(PhysThreadId, pu_count);
    errdefer self.allocator.free(threads);

    for (threads, 0..) |*thread, i| {
        const pu = hwloc.hwloc_get_obj_by_type(self.topology, hwloc.HWLOC_OBJ_PU, @intCast(i)) orelse
            return error.MisconfiguredHwloc;
        thread.* = describePu(pu, kinds);
    }
    return threads;
}

fn describePu(pu: *hwloc.struct_hwloc_obj, kinds: []const Kind) PhysThreadId {
    const os_index: u32 = @intCast(pu.os_index);
    const core = ancestorOfType(pu, hwloc.HWLOC_OBJ_CORE);

    var identity: PhysThreadId = .{
        .os_index = os_index,
        .numa = logicalIndex(ancestorOfType(pu, hwloc.HWLOC_OBJ_PACKAGE)),
        .die = logicalIndex(ancestorOfType(pu, hwloc.HWLOC_OBJ_DIE)),
        .cluster = clusterOf(pu),
        .core = logicalIndex(core),
        .thread = 0,
        .efficiency_class = 0,
        .capacity = nominal_capacity,
    };

    if (core) |core_obj| identity.thread = threadInside(core_obj, os_index);
    if (kindOf(kinds, os_index)) |kind_index| {
        const ranking = capacityFor(kinds, kind_index);
        identity.efficiency_class = ranking.efficiency_class;
        identity.capacity = ranking.capacity;
    }
    return identity;
}

fn ancestorOfType(obj: *hwloc.struct_hwloc_obj, ty: c_uint) ?*hwloc.struct_hwloc_obj {
    var current: ?*hwloc.struct_hwloc_obj = obj.parent;
    while (current) |candidate| : (current = candidate.parent) {
        if (candidate.type == ty) return candidate;
    }
    return null;
}

fn logicalIndex(obj: ?*hwloc.struct_hwloc_obj) u16 {
    const present = obj orelse return 0;
    return std.math.cast(u16, present.logical_index) orelse 0;
}

/// Shared L3/L2/die/package index, in that order.
fn clusterOf(pu: *hwloc.struct_hwloc_obj) u16 {
    if (ancestorOfType(pu, hwloc.HWLOC_OBJ_L3CACHE)) |l3| return logicalIndex(l3);
    if (ancestorOfType(pu, hwloc.HWLOC_OBJ_L2CACHE)) |l2| return logicalIndex(l2);
    if (ancestorOfType(pu, hwloc.HWLOC_OBJ_DIE)) |die| return logicalIndex(die);
    return logicalIndex(ancestorOfType(pu, hwloc.HWLOC_OBJ_PACKAGE));
}

fn threadInside(core: *hwloc.struct_hwloc_obj, os_index: u32) u16 {
    const cpuset = core.cpuset orelse return 0;
    const target: c_int = @intCast(os_index);
    var thread: u16 = 0;
    var bit = hwloc.hwloc_bitmap_first(cpuset);
    while (bit >= 0) : (bit = hwloc.hwloc_bitmap_next(cpuset, bit)) {
        if (bit >= target) break;
        thread += 1;
    }
    return thread;
}

pub fn getSharedDomain(self: *Self, pu: *hwloc.struct_hwloc_obj) *hwloc.struct_hwloc_obj {
    _ = self;
    std.debug.assert(pu.type == hwloc.HWLOC_OBJ_PU);
    var obj_maybe: ?*hwloc.struct_hwloc_obj = pu.parent.?;
    while (obj_maybe) |obj| : (obj_maybe = obj.parent) {
        if (std.mem.indexOfScalar(c_uint, &.{
            hwloc.HWLOC_OBJ_MACHINE,
            hwloc.HWLOC_OBJ_PACKAGE,
            hwloc.HWLOC_OBJ_NUMANODE,
            hwloc.HWLOC_OBJ_DIE,
            hwloc.HWLOC_OBJ_GROUP,
            hwloc.HWLOC_OBJ_L3CACHE,
        }, obj.type)) |_| break;
    }
    return obj_maybe.?;
}

pub const SchedulingDomain = struct {
    cpus: *hwloc.struct_hwloc_bitmap_s,
    avg_eff: u64,
};

pub fn buildSchedulingDomains(self: *Self, gpa: std.mem.Allocator) ![]SchedulingDomain {
    const kinds_c_int = hwloc.hwloc_cpukinds_get_nr(self.topology, 0);
    const kinds = if (kinds_c_int >= 0) @as(usize, @intCast(kinds_c_int)) else 0;
    const is_asymmetric = kinds > 1;

    const all_cpuset = hwloc.hwloc_topology_get_topology_cpuset(self.topology);
    const remaining_cpuset = hwloc.hwloc_bitmap_dup(all_cpuset) orelse return error.OutOfMemory;
    defer hwloc.hwloc_bitmap_free(remaining_cpuset);

    const kind_cpusets: []?*hwloc.struct_hwloc_bitmap_s = if (is_asymmetric) try gpa.alloc(?*hwloc.struct_hwloc_bitmap_s, kinds) else undefined;
    defer if (is_asymmetric) gpa.free(kind_cpusets);
    if (is_asymmetric) @memset(kind_cpusets, null);
    const kind_effs: []u64 = if (is_asymmetric) try gpa.alloc(u64, kinds) else undefined;
    defer if (is_asymmetric) gpa.free(kind_effs);

    defer if (is_asymmetric) for (kind_cpusets) |cpuset_maybe| if (cpuset_maybe) |cpuset| hwloc.hwloc_bitmap_free(cpuset);
    if (is_asymmetric) for (kind_cpusets, kind_effs, 0..) |*cpuset, *eff, i| {
        cpuset.* = hwloc.hwloc_bitmap_alloc() orelse return error.OutOfMemory;
        var eff_tmp: c_int = 0;
        try do(hwloc.hwloc_cpukinds_get_info(self.topology, @intCast(i), @ptrCast(cpuset), &eff_tmp, null, null, 0));
        eff.* = if (eff_tmp >= 0) @intCast(eff_tmp) else 1000;
    };

    var list = std.array_list.Aligned(SchedulingDomain, null).empty;
    defer list.deinit(gpa);

    var pu_maybe: ?*hwloc.struct_hwloc_obj = hwloc.hwloc_get_next_obj_by_type(self.topology, hwloc.HWLOC_OBJ_PU, null) orelse return error.MisconfiguredHwloc;
    const scratch_cpuset = hwloc.hwloc_bitmap_alloc() orelse return error.OutOfMemory;
    defer hwloc.hwloc_bitmap_free(scratch_cpuset);
    while (pu_maybe) |pu| : (pu_maybe = hwloc.hwloc_get_next_obj_inside_cpuset_by_type(self.topology, remaining_cpuset, hwloc.HWLOC_OBJ_PU, pu)) {
        const domain = self.getSharedDomain(pu);
        try do(hwloc.hwloc_bitmap_andnot(remaining_cpuset, remaining_cpuset, domain.cpuset));
        var pu_count: u64 = 0;
        var acc: u64 = 0;
        if (is_asymmetric) for (kind_cpusets, kind_effs) |cpuset, eff| {
            try do(hwloc.hwloc_bitmap_and(scratch_cpuset, cpuset, domain.cpuset));
            const cpuset_weight: u64 = @intCast(hwloc.hwloc_bitmap_weight(scratch_cpuset));
            pu_count += cpuset_weight;
            acc += eff * cpuset_weight;
        };
        try list.append(gpa, .{
            .avg_eff = if (is_asymmetric) acc / pu_count else 1000,
            .cpus = domain.cpuset.?,
        });
    }

    return list.toOwnedSlice(gpa);
}

pub fn deinit(self: *Self) void {
    if (self.threads.len != 0) self.allocator.free(self.threads);
    hwloc.hwloc_topology_destroy(self.topology);
    self.* = undefined;
}

test {
    var topology = try Self.init(std.testing.allocator, std.testing.io);
    defer topology.deinit();
    try topology.load();
    try std.testing.expect(topology.count() > 0);
    const domains = try topology.buildSchedulingDomains(std.testing.allocator);
    defer std.testing.allocator.free(domains);
}
