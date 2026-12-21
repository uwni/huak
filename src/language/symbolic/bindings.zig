//! Immutable, single-assignment environments. An outgoing edge carries
//! just the index of its last write. The dense lookup table belongs to
//! the interpreter, never to a saved edge.
const std = @import("std");
const Allocator = std.mem.Allocator;

// One-based write and change indices. The frame checks both budgets.
pub const Head = u16;
pub const empty: Head = 0;

pub const Budget = struct {
    remaining: usize,

    pub fn charge(self: *Budget, n: usize) !void {
        if (n > self.remaining) return error.ExpressionLimit;
        self.remaining -= n;
    }
};

/// Keys are local slots or boolean definition indices. Each key occurs
/// at most once along a chain, so restoring its tail needs no undo stack.
pub fn Bindings(comptime T: type) type {
    return struct {
        const Self = @This();
        const Write = struct { parent: Head, key: u16, value: T };
        const Slot = struct { active: Head = empty, changes: Head = empty };
        const Change = struct { next: Head, write: Head, ordinal: u16 };

        arena: Allocator,
        head: Head = empty,
        writes: std.ArrayList(Write),
        slots: std.ArrayList(Slot) = .empty,
        changes: std.ArrayList(Change) = .empty,
        touched: std.ArrayList(u16) = .empty,

        /// Size the log by writes, independently of the active slot table.
        /// Further definitions at joins use the same append-only storage.
        pub fn init(arena: Allocator, n: usize) !Self {
            return .{ .arena = arena, .writes = try .initCapacity(arena, n) };
        }

        pub fn get(self: *const Self, key: u32) ?T {
            if (key >= self.slots.items.len) return null;
            const i = self.slots.items[key].active;
            return if (i == empty) null else self.at(i).value;
        }

        fn at(self: *const Self, i: Head) Write {
            return self.writes.items[i - 1];
        }

        /// Branch assumptions are recorded on the edge. Only activate an
        /// assumption when its successor starts interpreting instructions.
        pub fn extend(self: *Self, key: u16, value: T) !Head {
            if (key >= self.slots.items.len) {
                const old = self.slots.items.len;
                try self.slots.resize(self.arena, @as(usize, key) + 1);
                @memset(self.slots.items[old..], .{});
            }
            if (self.get(key) != null) return error.Unsupported;
            try self.writes.append(self.arena, .{ .parent = self.head, .key = key, .value = value });
            return @intCast(self.writes.items.len);
        }

        pub fn put(self: *Self, key: u16, value: T) !void {
            self.head = try self.extend(key, value);
            self.slots.items[key].active = self.head;
        }

        /// Parent indices strictly decrease. The first matching index is
        /// the entire shared prefix, regardless of the two suffix lengths.
        fn common(self: *const Self, a: Head, b: Head, budget: *Budget) !Head {
            var i = a;
            var j = b;
            while (i != j) {
                try budget.charge(1);
                if (i > j) i = self.at(i).parent else j = self.at(j).parent;
            }
            return i;
        }

        fn restore(self: *Self, target: Head, budget: *Budget) !void {
            if (target == self.head) return;
            const prefix = try self.common(self.head, target, budget);
            while (self.head != prefix) {
                const w = self.at(self.head);
                self.slots.items[w.key].active = empty;
                self.head = w.parent;
            }
            var i = target;
            while (i != prefix) {
                const w = self.at(i);
                self.slots.items[w.key].active = i;
                i = w.parent;
            }
            self.head = target;
        }

        /// Only differences since the common ancestor are grouped. A row
        /// contains one item per defining edge, not an edge × slot matrix.
        pub const Row = struct {
            owner: *const Self,
            next: Head,
            pub const Item = struct { ordinal: u32, value: T };

            pub fn pop(row: *Row) ?Item {
                if (row.next == empty) return null;
                const change = row.owner.changes.items[row.next - 1];
                row.next = change.next;
                return .{ .ordinal = change.ordinal, .value = row.owner.at(change.write).value };
            }
        };

        pub fn join(self: *Self, incoming: anytype, comptime field: []const u8, budget: *Budget, context: anytype, comptime merge: anytype) !void {
            var prefix = @field(incoming[0], field);
            for (incoming[1..]) |edge| prefix = try self.common(prefix, @field(edge, field), budget);
            try self.restore(prefix, budget);
            if (incoming.len == 1) return;

            self.changes.clearRetainingCapacity();
            self.touched.clearRetainingCapacity();
            for (incoming, 0..) |edge, ordinal| {
                var h = @field(edge, field);
                while (h != prefix) {
                    try budget.charge(1);
                    const w = self.at(h);
                    const slot = &self.slots.items[w.key];
                    if (slot.changes == empty) try self.touched.append(self.arena, w.key);
                    try self.changes.append(self.arena, .{ .next = slot.changes, .ordinal = @intCast(ordinal), .write = h });
                    slot.changes = @intCast(self.changes.items.len);
                    h = w.parent;
                }
            }
            for (self.touched.items) |key| {
                const row = Row{ .owner = self, .next = self.slots.items[key].changes };
                self.slots.items[key].changes = empty;
                if (try merge(context, key, row, incoming.len)) |v| try self.put(key, v);
            }
        }
    };
}
