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

        /// Append-only scope. Existing entries must not be replaced inside
        /// the scope. A spill can reallocate but retains insertion order.
        const Mark = struct { ids: [slots]u32, count: usize };

        pub fn mark(self: *const Self) Mark {
            return .{ .ids = self.ids, .count = self.spill.count() };
        }

        pub fn rewind(self: *Self, saved: Mark) void {
            self.ids = saved.ids;
            while (self.spill.count() > saved.count) _ = self.spill.pop();
        }

        // Keep large polynomial and endpoint values in the visitor's own
        // result slots instead of copying them across a second call frame.
        pub inline fn get(self: *const Self, id: u32) ?Value {
            return (self.getPtr(id) orelse return null).*;
        }

        /// Borrow until the next cache mutation. This lets a join read
        /// full coefficient nets without materializing one copy per edge.
        pub inline fn getPtr(self: *const Self, id: u32) ?*const Value {
            const i = id % slots;
            if (self.ids[i] == id) return &self.values[i];
            if (self.ids[i] == vacant) return null;
            return self.spill.getPtr(id);
        }

        /// Update a known entry in place without changing occupancy or
        /// invalidating other nodes. Ordinary reads still return values.
        pub inline fn replace(self: *Self, id: u32, value: Value) void {
            const i = id % slots;
            if (self.ids[i] == id) {
                self.values[i] = value;
            } else {
                self.spill.getPtr(id).?.* = value;
            }
        }

        /// Reserve an uninitialized slot for a new key. Existing pointers into
        /// spill expire if the spill table grows.
        pub inline fn reserve(self: *Self, allocator: Allocator, id: u32) !*Value {
            const i = id % slots;
            if (self.ids[i] != vacant) {
                const entry = try self.spill.getOrPut(allocator, id);
                std.debug.assert(!entry.found_existing);
                return entry.value_ptr;
            }
            self.ids[i] = id;
            return &self.values[i];
        }

        pub inline fn put(self: *Self, allocator: Allocator, id: u32, value: Value) !void {
            const i = id % slots;
            if (self.ids[i] != vacant) return self.spill.putNoClobber(allocator, id, value);
            self.ids[i] = id;
            self.values[i] = value;
        }
    };
}

/// Only the keys are cleared on every domain change. Budget them separately
/// so small scalar values do not require clearing a large mostly empty table.
/// Larger or sparse subgraphs spill without losing previously charged work.
pub fn Local(comptime T: type) type {
    const keys = 256 / @sizeOf(u32);
    const values = 2048 / @sizeOf(T);
    return Memo(T, @min(keys, values));
}
