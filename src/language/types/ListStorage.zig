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

/// Copy `count` in-bounds elements starting at `start` with stride `step`,
/// preserving homogeneous storage without materializing intermediate Values.
pub fn sliceCopy(self: *const Storage, a: Allocator, start: usize, step: i64, count: usize) Allocator.Error!Storage {
    if (count == 0) return .{};
    switch (self.column) {
        inline else => |src, kind| {
            const name = @tagName(kind);
            var out = try @FieldType(Column, name).initCapacity(a, count);
            if (step == 1) {
                out.appendSliceAssumeCapacity(src.items[start..][0..count]);
            } else {
                var index = start;
                if (step > 0) {
                    const delta: usize = @intCast(step);
                    for (0..count) |i| {
                        out.appendAssumeCapacity(src.items[index]);
                        if (i + 1 < count) index += delta;
                    }
                } else {
                    const delta: usize = @intCast(-@as(i128, step));
                    for (0..count) |i| {
                        out.appendAssumeCapacity(src.items[index]);
                        if (i + 1 < count) index -= delta;
                    }
                }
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
    const incoming = kindOf(value);
    if (self.column != .mixed and self.column == incoming) {
        switch (self.column) {
            .mixed => unreachable,
            inline else => |*items, kind| return items.append(a, @field(value, @tagName(kind))),
        }
    }
    if (self.len() == 0) {
        switch (incoming) {
            .mixed => unreachable,
            inline else => |k| {
                const name = @tagName(k);
                var list: @FieldType(Column, name) = .empty;
                try list.append(a, @field(value, name));
                self.deinit(a);
                self.* = .{ .column = @unionInit(Column, name, list) };
                return;
            },
        }
    }
    if (self.column != .mixed) try self.promote(a, 1);
    try self.column.mixed.append(a, value);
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
    if (n == 1) return self.append(a, input.get(0));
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
