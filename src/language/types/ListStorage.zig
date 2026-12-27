//! One typed column per mutable list. The column's discriminant belongs to
//! the list, never to its elements. Only a heterogeneous list needs Value[].
const std = @import("std");
const types = @import("../types.zig");
const Value = types.Value;
const List = types.List;
const Tag = std.meta.Tag(Value);
const Allocator = std.mem.Allocator;
const Storage = @This();

column: Column = .{ .mixed = .empty },

// Derive every payload type from Value. Even a foreign handle or an owned
// list keeps its exact native representation, with no numeric coercion.
const Column = blk: {
    const fields = @typeInfo(Value).@"union";
    const count = fields.field_names.len + 1;
    var names: [count][]const u8 = undefined;
    var columns: [count]type = undefined;
    for (fields.field_names, fields.field_types, 0..) |name, T, i| {
        names[i] = name;
        columns[i] = std.ArrayList(T);
    }
    names[count - 1] = "mixed";
    columns[count - 1] = std.ArrayList(Value);
    const Key = @Enum(u8, .exhaustive, &names, &std.simd.iota(u8, count));
    break :blk @Union(.auto, Key, &names, &columns, &@splat(.{}));
};
const Kind = std.meta.Tag(Column);

fn kindOf(value: Value) Kind {
    return @fromBackingInt(@intCast(@backingInt(value)));
}

fn inputKind(input: List) Kind {
    if (input.storage()) |stored| return stored.column;
    const items = input.view;
    const kind = kindOf(items[0]);
    for (items[1..]) |item| if (kindOf(item) != kind) return .mixed;
    return kind;
}

pub fn Payload(comptime tag: ?Tag) type {
    return if (tag) |t| @FieldType(Value, @tagName(t)) else Value;
}

/// Transfer a fresh host allocation directly to the VM.
pub fn fromOwnedSlice(comptime tag: ?Tag, items: []Payload(tag)) Storage {
    if (items.len == 0) return .{};
    const name = if (tag) |t| @tagName(t) else "mixed";
    return .{ .column = @unionInit(Column, name, .fromOwnedSlice(items)) };
}

pub fn initCapacity(a: Allocator, kind: Kind, capacity: usize) Allocator.Error!Storage {
    switch (kind) {
        inline else => |k| {
            const name = @tagName(k);
            const data = try @FieldType(Column, name).initCapacity(a, capacity);
            return .{ .column = @unionInit(Column, name, data) };
        },
    }
}

pub fn deinit(self: *Storage, a: Allocator) void {
    switch (self.column) {
        inline else => |*items| items.deinit(a),
    }
    self.* = undefined;
}

pub fn len(self: *const Storage) usize {
    return switch (self.column) {
        inline else => |items| items.items.len,
    };
}

pub fn get(self: *const Storage, i: usize) Value {
    return switch (self.column) {
        .mixed => |items| items.items[i],
        inline else => |items, kind| @unionInit(Value, @tagName(kind), items.items[i]),
    };
}

pub fn mayContainTemplate(self: *const Storage) bool {
    return switch (self.column) {
        .list, .dict, .record, .function, .mixed => true,
        else => false,
    };
}

/// A selection whose first and last indices have been checked against the
/// column. Only two or more in-bounds indices imply a usize-sized stride.
pub const Selection = struct {
    start: usize,
    count: usize,
    stride: usize,
    reverse: bool,

    pub fn init(start: usize, step: i64, count: usize) Selection {
        const used = if (count > 1) step else 1;
        return .{ .start = start, .count = count, .stride = @intCast(@abs(used)), .reverse = used < 0 };
    }

    pub fn contiguous(self: Selection) bool {
        return !self.reverse and self.stride == 1;
    }

    pub fn index(self: Selection, offset: usize) usize {
        const distance = offset * self.stride;
        return if (self.reverse) self.start - distance else self.start + distance;
    }
};

/// Keep the source payload type without materializing intermediate Values.
pub fn sliceCopy(self: *const Storage, a: Allocator, selection: Selection) Allocator.Error!Storage {
    if (selection.count == 0) return .{};
    switch (self.column) {
        inline else => |src, kind| {
            const name = @tagName(kind);
            var out = try @FieldType(Column, name).initCapacity(a, selection.count);
            if (selection.contiguous()) {
                out.appendSliceAssumeCapacity(src.items[selection.start..][0..selection.count]);
            } else {
                for (0..selection.count) |i| out.appendAssumeCapacity(src.items[selection.index(i)]);
            }
            return .{ .column = @unionInit(Column, name, out) };
        },
    }
}

/// Reserve the complete result before replacing the old column. Appending a
/// different tag or storing it by index can fail only before publication.
fn promote(self: *Storage, a: Allocator, extra: usize) Allocator.Error!void {
    const count = std.math.add(usize, self.len(), extra) catch return error.OutOfMemory;
    var values = try std.ArrayList(Value).initCapacity(a, count);
    switch (self.column) {
        .mixed => unreachable,
        inline else => |items, kind| for (items.items) |item| {
            values.appendAssumeCapacity(@unionInit(Value, @tagName(kind), item));
        },
    }
    self.deinit(a);
    self.* = .{ .column = .{ .mixed = values } };
}

pub fn set(self: *Storage, a: Allocator, i: usize, value: Value) Allocator.Error!void {
    if (self.column != .mixed and self.column != kindOf(value)) try self.promote(a, 0);
    switch (self.column) {
        .mixed => |items| items.items[i] = value,
        inline else => |items, kind| items.items[i] = @field(value, @tagName(kind)),
    }
}

pub fn append(self: *Storage, a: Allocator, value: Value) Allocator.Error!void {
    if (!self.appendAvailable(value)) try self.growAppend(a, value, null);
}

/// Keep iteration counts and allocation work off the common path.
pub fn appendAvailable(self: *Storage, value: Value) bool {
    if (self.column != .mixed and self.column != kindOf(value)) return false;
    switch (self.column) {
        inline else => |*items, kind| {
            if (items.items.len == items.capacity) return false;
            if (kind == .mixed and items.items.len == 0) return false;
            items.appendAssumeCapacity(if (kind == .mixed) value else @field(value, @tagName(kind)));
        },
    }
    return true;
}

/// An estimate only trims normal geometric growth. Never allocate more
/// than append itself, and keep at least half its growth on nonempty
/// columns so even repeated hostile hints cannot force quadratic copies.
fn capacityFor(comptime ColumnList: type, len_before: usize, remaining: ?usize) Allocator.Error!usize {
    const required = std.math.add(usize, len_before, 1) catch return error.OutOfMemory;
    const ordinary = ColumnList.growCapacity(required);
    const count = remaining orelse return ordinary;
    const floor = if (len_before == 0) required else len_before + (ordinary - len_before) / 2;
    return @min(ordinary, @max(required, floor, len_before +| count));
}

/// The first actual element determines the payload. A later mismatch
/// promotes the existing column before publishing the new element.
pub fn growAppend(self: *Storage, a: Allocator, value: Value, remaining: ?usize) Allocator.Error!void {
    const incoming = kindOf(value);
    if (self.column != incoming) {
        if (self.len() == 0) {
            switch (incoming) {
                .mixed => unreachable,
                inline else => |kind| {
                    const name = @tagName(kind);
                    const ColumnList = @FieldType(Column, name);
                    var items = try ColumnList.initCapacity(a, try capacityFor(ColumnList, 0, remaining));
                    items.appendAssumeCapacity(@field(value, name));
                    self.deinit(a);
                    self.* = .{ .column = @unionInit(Column, name, items) };
                    return;
                },
            }
        }
        if (self.column != .mixed) try self.promote(a, 1);
    }
    switch (self.column) {
        inline else => |*items, kind| {
            if (items.items.len == items.capacity)
                try items.ensureTotalCapacityPrecise(a, try capacityFor(@TypeOf(items.*), items.items.len, remaining));
            items.appendAssumeCapacity(if (kind == .mixed) value else @field(value, @tagName(kind)));
        },
    }
}

fn appendListAssumeCapacity(self: *Storage, input: List, incoming: Kind) void {
    switch (self.column) {
        inline else => |*items, kind| {
            if (input.storage()) |src| {
                if (incoming == kind) {
                    items.appendSliceAssumeCapacity(@field(src.column, @tagName(kind)).items);
                } else if (kind == .mixed) {
                    switch (src.column) {
                        .mixed => unreachable,
                        inline else => |src_items, src_kind| for (src_items.items) |item| {
                            items.appendAssumeCapacity(@unionInit(Value, @tagName(src_kind), item));
                        },
                    }
                } else unreachable;
            } else if (kind == .mixed) {
                items.appendSliceAssumeCapacity(input.view);
            } else {
                for (input.view) |value| items.appendAssumeCapacity(@field(value, @tagName(kind)));
            }
        },
    }
}

/// List inputs keep a reference to the shared header. Reacquire their
/// payload *after* reserving space so self-append survives relocation.
pub fn appendList(self: *Storage, a: Allocator, input: List) Allocator.Error!void {
    const n = input.len();
    if (n == 0) return;
    if (n == 1) {
        const item = input.get(0);
        // As with larger copies, build a fresh column at the known size.
        if (self.len() == 0) return self.growAppend(a, item, 1);
        return self.append(a, item);
    }
    const incoming = inputKind(input);
    if (self.len() == 0 and self.column != incoming) {
        var next = try initCapacity(a, incoming, n);
        next.appendListAssumeCapacity(input, incoming);
        self.deinit(a);
        self.* = next;
        return;
    }
    if (self.column != .mixed and self.column != incoming) try self.promote(a, n);
    switch (self.column) {
        inline else => |*items| try items.ensureUnusedCapacity(a, n),
    }
    self.appendListAssumeCapacity(input, incoming);
}

test {
    _ = @import("../tests/types/list_storage.zig");
}
