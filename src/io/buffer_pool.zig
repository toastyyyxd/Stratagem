//! Fixed-size buffer tiers shared by the io backends. Each tier owns its slab
//! memory and a lock-free free-ID queue, so slabs are interchangeable within
//! the tier.
//!
//! The backing store is `StaticSlabAllocator`. Its per-thread stacks stay off
//! here because the group and application paths share the MPMC queue, and
//! tiers do not depend on worker IDs.

const std = @import("std");
const StaticSlabAllocator = @import("StaticSlabAllocator.zig");

/// Largest tier count. io_uring uses the tier index as the pbuf group ID, and
/// send groups start at 256.
pub const max_tiers = 16;

pub const default_configs = [_]TierConfig{
    .{ .slab_size = 4 * 1024, .slab_count = 1024, .group_entries = 256 },
    .{ .slab_size = 16 * 1024, .slab_count = 256, .group_entries = 64 },
    .{ .slab_size = 64 * 1024, .slab_count = 64, .group_entries = 16 },
};

pub const TierConfig = struct {
    slab_size: u32,
    /// Power of two for the underlying allocator.
    slab_count: u32,
    /// Power of two between 1 and 32768.
    group_entries: u16 = 256,

    pub fn validate(self: TierConfig) void {
        std.debug.assert(self.slab_size > 0);
        std.debug.assert(self.slab_count > 0);
        std.debug.assert(std.math.isPowerOfTwo(self.slab_count));
        std.debug.assert(self.group_entries > 0);
        std.debug.assert(std.math.isPowerOfTwo(self.group_entries));
        std.debug.assert(self.group_entries <= 1 << 15);
    }
};

pub const Tier = struct {
    arena: *StaticSlabAllocator,
    slab_size: u32,
    slab_count: u32,
    group_entries: u16,

    pub fn takeOne(self: *Tier, id: *u32) bool {
        var ids = [1]u32{0};
        if (!self.arena.alloc(0, &ids)) return false;
        id.* = ids[0];
        return true;
    }

    pub fn give(self: *Tier, ids: []const u32) void {
        if (ids.len == 0) return;
        self.arena.dealloc(0, ids);
    }

    pub fn giveOne(self: *Tier, id: u32) void {
        var ids = [1]u32{id};
        self.arena.dealloc(0, &ids);
    }

    pub fn slice(self: *Tier, id: u32) []u8 {
        std.debug.assert(id < self.slab_count);
        return self.arena.slabPtr(id)[0..self.slab_size];
    }
};

pub const Pool = struct {
    allocator: std.mem.Allocator,
    tiers: []Tier,

    pub fn init(allocator: std.mem.Allocator, configs: []const TierConfig) !*Pool {
        std.debug.assert(configs.len > 0 and configs.len <= max_tiers);
        const self = try allocator.create(Pool);
        errdefer allocator.destroy(self);
        const tiers = try allocator.alloc(Tier, configs.len);
        errdefer allocator.free(tiers);

        var initialized: usize = 0;
        errdefer for (tiers[0..initialized]) |*t| {
            t.arena.deinit() catch {};
        };
        for (configs, 0..) |config, i| {
            config.validate();
            const arena = try StaticSlabAllocator.init(.{
                .slab_size = config.slab_size,
                .slab_count = config.slab_count,
                .thread_stack_size = 0,
                .thread_stack_count = 1,
                .spill_alloc_threshold = 0,
                .spill_eq_target = 0,
                .spill_dealloc_threshold = 0,
            });
            tiers[i] = .{
                .arena = arena,
                .slab_size = config.slab_size,
                .slab_count = config.slab_count,
                .group_entries = config.group_entries,
            };
            initialized += 1;
        }

        self.* = .{ .allocator = allocator, .tiers = tiers };
        return self;
    }

    pub fn deinit(self: *Pool) void {
        for (self.tiers) |*t| t.arena.deinit() catch {};
        self.allocator.free(self.tiers);
        self.allocator.destroy(self);
    }

    pub fn tierCount(self: *const Pool) usize {
        return self.tiers.len;
    }

    pub fn tier(self: *Pool, index: u8) *Tier {
        std.debug.assert(index < self.tiers.len);
        return &self.tiers[index];
    }

    pub fn takeOne(self: *Pool, index: u8, id: *u32) bool {
        return self.tier(index).takeOne(id);
    }

    pub fn giveOne(self: *Pool, index: u8, id: u32) void {
        self.tier(index).giveOne(id);
    }

    pub fn slice(self: *Pool, index: u8, id: u32) []u8 {
        return self.tier(index).slice(id);
    }
};

test "buffer pool tiers take and return slabs" {
    const configs = [_]TierConfig{
        .{ .slab_size = 64, .slab_count = 4, .group_entries = 4 },
        .{ .slab_size = 128, .slab_count = 2, .group_entries = 2 },
    };
    const pool = try Pool.init(std.testing.allocator, &configs);
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 2), pool.tierCount());
    try std.testing.expectEqual(@as(usize, 64), pool.slice(0, 0).len);
    try std.testing.expectEqual(@as(usize, 128), pool.slice(1, 1).len);

    var ids: [5]u32 = undefined;
    var got: usize = 0;
    while (got < ids.len and pool.takeOne(0, &ids[got])) : (got += 1) {}
    try std.testing.expectEqual(@as(usize, 4), got);
    try std.testing.expect(!pool.takeOne(0, &ids[0]));

    pool.tier(0).give(ids[0..4]);
    var again: [4]u32 = undefined;
    for (&again) |*id| try std.testing.expect(pool.takeOne(0, id));
    pool.tier(0).give(&again);
}
