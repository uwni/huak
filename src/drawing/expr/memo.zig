//! Node values for one immutable expression prefix and evaluation domain.
//! IDs are dense locally, even late in a program. Collisions spill into
//! dense value columns without evicting a previously charged result.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Memo(comptime Value: type, comptime slots: usize) type {
    return struct {
        const Self = @This();
        const vacant = std.math.maxInt(u32);
        ids: [slots]u32 = @splat(vacant),
        values: [slots]Value = undefined,
        spill: std.array_hash_map.Auto(u32, Value) = .empty,

        pub fn init(self: *Self) void {
            @memset(&self.ids, vacant);
            self.spill = .empty;
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.spill.deinit(allocator);
            self.* = undefined;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            @memset(&self.ids, vacant);
            self.spill.clearRetainingCapacity();
        }

        // Keep large polynomial and endpoint values in the visitor's own
        // result slots instead of copying them across a second call frame.
        pub inline fn get(self: *const Self, id: u32) ?Value {
            const i = id % slots;
            if (self.ids[i] == id) return self.values[i];
            if (self.ids[i] == vacant) return null;
            return self.spill.get(id);
        }

        pub inline fn put(self: *Self, allocator: Allocator, id: u32, value: Value) !void {
            const i = id % slots;
            if (self.ids[i] != vacant) return self.spill.putNoClobber(allocator, id, value);
            self.ids[i] = id;
            self.values[i] = value;
        }
    };
}

/// Keep the stack cost of each univariate pass within two KiB of
/// inline values. Larger or sparse subgraphs use the same spill path.
pub fn Univariate(comptime T: type) type {
    return Memo(T, 2048 / @sizeOf(T));
}
