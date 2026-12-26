//! Lists: construction, appends and slices.
const std = @import("std");
const bytecode = @import("../bytecode.zig");
const types = @import("../types.zig");
const Value = types.Value;
const Machine = @import("../Machine.zig");
const templates = @import("templates.zig");
const validation = @import("validation.zig");
const iteration = @import("iteration.zig");
const Error = Machine.Error;
const SequenceKey = templates.SequenceKey;

/// Slices a list by a range, open-ended when the instruction says so.
pub fn slice(self: *Machine, instruction: bytecode.Instruction, frame: @import("RegisterFile.zig").View) Error!void {
    if (instruction.a > 1) return self.fail("invalid bytecode slice endpoint mode", .{});
    try frame.output(instruction.dst, 1);
    const args = (try frame.inputs(instruction.b, 4))[0..4];
    const object, const start, const stop, const step = args.*;
    if (instruction.a == 1 and stop != .unit) return self.fail("invalid bytecode open slice endpoint", .{});
    frame.put(instruction.dst, try sliceList(self, object, start, if (instruction.a == 1) null else stop, step));
}

pub fn mutableList(self: *Machine, value: Value) Error!*types.List.Storage {
    if (value != .list) return self.fail("expected a list", .{});
    if (value.list != .owned) return self.fail("cannot modify a borrowed list view", .{});
    if (value.list.owned.owner != self.identity) return self.fail("cannot modify a borrowed task list", .{});
    return &value.list.owned.values;
}

pub fn makeList(self: *Machine, items: []const Value) Error!Value {
    // Validate before assigning our owner. Internal copies can then rely
    // on this invariant; every mutation validates its new references.
    try checkFiniteItems(self, items);
    const value = try allocateList(self, .{ .view = items });
    value.list.owned.owner = self.identity;
    return value;
}

pub fn prepareListItems(self: *Machine, items: []Value) Error!void {
    // A later materialization failure must still precede validation of an
    // earlier item. Shallow copies use checkFiniteItems without this step.
    for (items) |*item| item.* = try templates.materialize(self, item.*);
    try checkFiniteItems(self, items);
}

/// A make_list source window need not alias its destination. Keep any
/// still-live template registers unchanged when building fresh elements.
pub fn literal(self: *Machine, items: []const Value) Error!Value {
    for (items) |item| if (templates.isTemplate(item)) {
        const copy = try self.gpa.dupe(Value, items);
        defer self.gpa.free(copy);
        try prepareListItems(self, copy);
        const result = try allocateList(self, .{ .view = copy });
        result.list.owned.owner = self.identity;
        return result;
    };
    return makeList(self, items);
}

fn checkFiniteItems(self: *Machine, items: []const Value) Error!void {
    for (items) |item| try validation.checkFinite(self, item);
}

/// Graph construction has no owner until every cyclic node has
/// been filled. No partially initialized node can take the fast path.
pub fn allocateList(self: *Machine, items: types.List) Error!Value {
    const list = try self.arena.allocator().create(types.List.Owned);
    list.* = .{};
    try list.values.appendList(self.arena.allocator(), items);
    return .{ .list = .{ .owned = list } };
}

pub fn listIndex(self: *Machine, index: i64, length: usize) Error!usize {
    if (index < 0 or @as(u64, @intCast(index)) >= length)
        return self.fail("list index {d} is outside length {d}", .{ index, length });
    return @intCast(index);
}

pub fn sliceList(self: *Machine, object: Value, start: Value, stop: ?Value, step: Value) Error!Value {
    const items = types.sequence(object) orelse return self.fail("slicing requires a list", .{});
    if (start != .int or step != .int or (stop != null and stop.? != .int))
        return self.fail("list slice bounds and step must be int", .{});
    const end = stop orelse blk: {
        const length = std.math.cast(i64, items.len()) orelse return self.fail("list length exceeds the index range", .{});
        if (start.int < 0 or start.int > length)
            return self.fail("list slice start {d} is outside length {d}", .{ start.int, items.len() });
        break :blk Value{ .int = length - 1 };
    };
    const range = try iteration.initializeRange(self, start, end, step);
    if (try fastSlice(self, items, range[0].int, range[1].int, range[2].int)) |sliced| return sliced;
    const result = try allocateList(self, .{ .view = &.{} });
    // Import selected template elements together so repeated and cyclic
    // children retain their aliases without copying an unselected prefix.
    var seen: std.AutoHashMapUnmanaged(SequenceKey, Value) = .empty;
    defer seen.deinit(self.gpa);
    var current = range[0];
    while (try iteration.rangeTest(self, current, range[1], range[2])) {
        // One instruction cannot bypass the execution budget by selecting
        // an arbitrarily large list. Charge each selected element.
        try self.tick();
        const item = items.get(try listIndex(self, current.int, items.len()));
        try validation.checkFinite(self, item);
        const value = try templates.materializeGraph(self, item, &seen, 0);
        try result.list.owned.values.append(self.arena.allocator(), value);
        const next = try iteration.rangeAdvance(self, current, range[1], range[2]);
        if (!next.more) break;
        current = next.value;
    }
    templates.finishGraph(self, &seen);
    result.list.owned.owner = self.identity;
    return result;
}

fn fastSlice(self: *Machine, items: types.List, start_i: i64, end_i: i64, step_i: i64) Error!?Value {
    const src = items.storage() orelse return null;
    if (src.column == .omitted or src.mayContainTemplate()) return null;
    const count: usize = if (step_i > 0) blk: {
        if (start_i > end_i) break :blk 0;
        const diff: u128 = @intCast(@as(i128, end_i) - @as(i128, start_i));
        const step_u: u128 = @intCast(step_i);
        break :blk std.math.cast(usize, diff / step_u + 1) orelse return null;
    } else blk: {
        if (start_i < end_i) break :blk 0;
        const diff: u128 = @intCast(@as(i128, start_i) - @as(i128, end_i));
        const step_u: u128 = @intCast(-@as(i128, step_i));
        break :blk std.math.cast(usize, diff / step_u + 1) orelse return null;
    };
    if (count == 0) {
        const result = try allocateList(self, .{ .view = &.{} });
        result.list.owned.owner = self.identity;
        return result;
    }
    if (count > self.limits.instructions -| self.steps) return null;
    const length = items.len();
    if (start_i < 0 or @as(u64, @intCast(start_i)) >= length) return null;
    const last_i = @as(i128, start_i) + @as(i128, @intCast(count - 1)) * @as(i128, step_i);
    if (last_i < 0 or last_i >= @as(i128, length)) return null;
    const start_idx: usize = @intCast(start_i);
    const owned_here = items == .owned and items.owned.owner == self.identity;
    if (!owned_here and !sliceLeavesValid(src, start_idx, step_i, count)) return null;
    const list = try self.arena.allocator().create(types.List.Owned);
    list.* = .{
        .owner = self.identity,
        .values = try src.sliceCopy(self.arena.allocator(), start_idx, step_i, count),
    };
    self.steps += count;
    return .{ .list = .{ .owned = list } };
}

fn sliceLeavesValid(src: *const types.List.Storage, start: usize, step: i64, count: usize) bool {
    switch (src.column) {
        .unit, .none, .int, .boolean, .string, .object => return true,
        .number => |items| return sliceAll(f64, items.items, start, step, count, struct {
            fn ok(v: f64) bool {
                return std.math.isFinite(v);
            }
        }.ok),
        .quantity => |items| return sliceAll(types.units.Quantity, items.items, start, step, count, struct {
            fn ok(q: types.units.Quantity) bool {
                return std.math.isFinite(q.value);
            }
        }.ok),
        inline .vec2, .vec3 => |items| return sliceAll(@TypeOf(items.items[0]), items.items, start, step, count, struct {
            fn ok(v: @TypeOf(items.items[0])) bool {
                return v.isFinite();
            }
        }.ok),
        .handle => |items| return sliceAll(types.Handle, items.items, start, step, count, struct {
            fn ok(h: types.Handle) bool {
                return validation.isValidHandleKind(h.kind);
            }
        }.ok),
        else => return false,
    }
}

fn sliceAll(comptime T: type, items: []const T, start: usize, step: i64, count: usize, comptime predicate: fn (T) bool) bool {
    if (step == 1) {
        for (items[start..][0..count]) |item| if (!predicate(item)) return false;
        return true;
    }
    var index = start;
    if (step > 0) {
        const delta: usize = @intCast(step);
        for (0..count) |i| {
            if (!predicate(items[index])) return false;
            if (i + 1 < count) index += delta;
        }
    } else {
        const delta: usize = @intCast(-@as(i128, step));
        for (0..count) |i| {
            if (!predicate(items[index])) return false;
            if (i + 1 < count) index -= delta;
        }
    }
    return true;
}

pub fn appendList(self: *Machine, target: Value, input: Value) Error!void {
    const list = try mutableList(self, target);
    // Appending exposes nested elements through a mutable script list.
    // Import the complete graph once, retaining its internal aliases.
    const value = try templates.materialize(self, input);
    try validation.checkFinite(self, value);
    if (types.sequence(value)) |other|
        try list.appendList(self.arena.allocator(), other)
    else
        try list.append(self.arena.allocator(), value);
}

pub fn appendListItems(self: *Machine, frame: @import("RegisterFile.zig").View, instruction: bytecode.Instruction) Error!void {
    const append = self.cursor;
    self.cursor = .{ .literal = append.instruction };
    const first = std.math.add(u32, instruction.dst, 1) catch return frame.invalid();
    try frame.output(first, instruction.a);
    const items = try frame.inputs(first, instruction.a);
    try prepareListItems(self, items);
    self.cursor = append;
    const list = try mutableList(self, try frame.read(instruction.dst));
    try list.appendList(self.arena.allocator(), .{ .view = items });
}
