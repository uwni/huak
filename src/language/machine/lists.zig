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
const Selection = types.List.Storage.Selection;
const RegisterFile = @import("RegisterFile.zig");
const View = RegisterFile.View;

/// Slices a list by a range, open-ended when the instruction says so.
pub fn slice(self: *Machine, instruction: bytecode.Instruction, frame: View) Error!void {
    const endpoint = instruction.sliceEndpoint() orelse return self.fail("invalid bytecode slice endpoint mode", .{});
    try frame.output(instruction.dst, 1);
    const args = (try frame.inputs(instruction.b, 4))[0..4];
    const object, const start, const stop, const step = args.*;
    if (endpoint == .open and stop != .unit) return self.fail("invalid bytecode open slice endpoint", .{});
    frame.put(instruction.dst, try sliceList(self, object, start, if (endpoint == .open) null else stop, step));
}

pub inline fn mutableList(self: *Machine, value: Value) Error!*types.List.Storage {
    if (value != .list) return self.fail("expected a list", .{});
    if (value.list != .owned) return self.fail("cannot modify a borrowed list view", .{});
    if (!self.identity.owns(value.list.owned.owner)) return self.fail("cannot modify a borrowed task list", .{});
    return &value.list.owned.values;
}

pub fn makeList(self: *Machine, items: []const Value) Error!Value {
    // Validate before assigning our owner. Internal copies can then rely
    // on this invariant; every mutation validates its new references.
    for (items) |item| try validation.checkInput(self, item);
    return fromValidated(self, items);
}

pub fn fromValidated(self: *Machine, items: []const Value) Error!Value {
    const value = try allocateList(self, .{ .view = items });
    value.list.owned.owner = self.identity;
    return value;
}

/// Materialization errors precede even earlier ordinary item errors.
/// The checked window contains only .value slots and cannot re-enter.
/// Borrow its status column to defer just the unverified ordinary items.
pub fn prepareListItems(self: *Machine, items: []Value, status: []RegisterFile.Status) Error!void {
    var first = items.len;
    defer @memset(status[first..], .value);
    for (items, status, 0..) |*item, *slot, i| {
        if (templates.isTemplate(item.*)) {
            item.* = try templates.materialize(self, item.*);
        } else if (!validation.verifiedInput(self, item.*)) {
            first = @min(first, i);
            slot.* = .empty;
        }
    }
    for (items[first..], status[first..]) |item, slot| {
        if (slot == .empty) try validation.checkFinite(self, item);
    }
}

/// A make_list source window need not alias its destination. Keep any
/// still-live template registers unchanged when building fresh elements.
pub fn literal(frame: View, ins: bytecode.Instruction) Error!Value {
    const self = frame.machine;
    const items = try frame.inputs(ins.b, ins.a);
    if (items.len == 1) return fromValidated(self, &.{try validation.element(self, items[0])});
    for (items) |item| if (templates.isTemplate(item)) {
        const copy = try self.gpa.dupe(Value, items);
        defer self.gpa.free(copy);
        try prepareListItems(self, copy, frame.status[ins.b..][0..items.len]);
        return fromValidated(self, copy);
    };
    return makeList(self, items);
}

/// Graph construction has no owner until every cyclic node has
/// been filled. No partially initialized node can take the fast path.
pub fn allocateList(self: *Machine, items: types.List) Error!Value {
    const list = try self.arena.allocator().create(types.List.Owned);
    list.* = .{};
    try list.values.appendList(self.arena.allocator(), items);
    return .{ .list = .{ .owned = list } };
}

pub inline fn listIndex(self: *Machine, index: i64, length: usize) Error!usize {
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
    var range = try iteration.initializeRange(self, start, end, step);
    if (try fastSlice(self, items, range[0].int, range[1].int, range[2].int)) |sliced| return sliced;
    const result = try allocateList(self, .{ .view = &.{} });
    // Import selected template elements together so repeated and cyclic
    // children retain their aliases without copying an unselected prefix.
    var seen: std.AutoHashMapUnmanaged(SequenceKey, Value) = .empty;
    defer seen.deinit(self.gpa);
    if (try iteration.classify(self, &range)) |kind| while (true) {
        // One instruction cannot bypass the execution budget by selecting
        // an arbitrarily large list. Charge each selected element.
        try self.charge(1);
        const item = items.get(try listIndex(self, range[0].int, items.len()));
        try validation.checkInput(self, item);
        const value = try templates.materializeGraph(self, item, &seen, 0);
        try result.list.owned.values.append(self.arena.allocator(), value);
        range[0] = try iteration.next(self, kind, &range) orelse break;
    };
    templates.finishGraph(self, &seen);
    result.list.owned.owner = self.identity;
    return result;
}

fn fastSlice(self: *Machine, items: types.List, start_i: i64, end_i: i64, step_i: i64) Error!?Value {
    const src = items.storage() orelse return null;
    if (src.column == .omitted or src.mayContainTemplate()) return null;
    const count = iteration.integerCount(start_i, end_i, step_i) orelse return null;
    if (count == 0) {
        const result = try allocateList(self, .{ .view = &.{} });
        result.list.owned.owner = self.identity;
        return result;
    }
    if (count > self.remaining()) return null;
    const length = items.len();
    if (start_i < 0 or @as(u64, @intCast(start_i)) >= length) return null;
    const last_i = @as(i128, start_i) + @as(i128, @intCast(count - 1)) * @as(i128, step_i);
    if (last_i < 0 or last_i >= @as(i128, length)) return null;
    const selection = Selection.init(@intCast(start_i), step_i, count);
    if (!validation.ownsValidated(self, .{ .list = items }) and !sliceLeavesValid(src, selection)) return null;
    const list = try self.arena.allocator().create(types.List.Owned);
    list.* = .{
        .owner = self.identity,
        .values = try src.sliceCopy(self.arena.allocator(), selection),
    };
    self.steps += count;
    return .{ .list = .{ .owned = list } };
}

fn sliceLeavesValid(src: *const types.List.Storage, selection: Selection) bool {
    switch (src.column) {
        .unit, .none, .int, .boolean, .string, .object => return true,
        .number => |items| return sliceAll(f64, items.items, selection, struct {
            fn ok(v: f64) bool {
                return std.math.isFinite(v);
            }
        }.ok),
        .quantity => |items| return sliceAll(types.units.Quantity, items.items, selection, struct {
            fn ok(q: types.units.Quantity) bool {
                return std.math.isFinite(q.value);
            }
        }.ok),
        inline .vec2, .vec3 => |items| return sliceAll(@TypeOf(items.items[0]), items.items, selection, struct {
            fn ok(v: @TypeOf(items.items[0])) bool {
                return v.isFinite();
            }
        }.ok),
        .handle => |items| return sliceAll(types.Handle, items.items, selection, struct {
            fn ok(h: types.Handle) bool {
                return validation.isValidHandleKind(h.kind);
            }
        }.ok),
        else => return false,
    }
}

fn sliceAll(comptime T: type, items: []const T, selection: Selection, comptime predicate: fn (T) bool) bool {
    if (selection.contiguous()) {
        for (items[selection.start..][0..selection.count]) |item| if (!predicate(item)) return false;
        return true;
    }
    for (0..selection.count) |i| if (!predicate(items[selection.index(i)])) return false;
    return true;
}

pub fn appendList(self: *Machine, target: Value, input: Value) Error!void {
    const list = try mutableList(self, target);
    // Appending exposes nested elements through a mutable script list.
    // Import the complete graph once, retaining its internal aliases.
    const value = try validation.element(self, input);
    if (types.sequence(value)) |other|
        try list.appendList(self.arena.allocator(), other)
    else
        try list.append(self.arena.allocator(), value);
}

/// This is the element expression's own PC. No separate literal span or
/// writable input window is needed, and list-valued elements stay nested.
pub fn collect(self: *Machine, frame: View, ins: bytecode.Instruction) Error!void {
    const value = try validation.element(self, try frame.read(ins.b));
    const list = try mutableList(self, try frame.read(ins.a));
    if (list.appendAvailable(value)) return;
    try list.growAppend(self.arena.allocator(), value, iteration.remainingCount(frame, ins));
}

pub fn appendListItems(self: *Machine, frame: View, instruction: bytecode.Instruction) Error!void {
    const append = self.cursor;
    self.cursor = .{ .literal = append.instruction };
    const window = try frame.writableInputs(instruction);
    const items = window.values;
    if (items.len == 1) {
        items[0] = try validation.element(self, items[0]);
    } else try prepareListItems(self, items, window.status);
    self.cursor = append;
    const list = try mutableList(self, try frame.read(instruction.dst));
    if (items.len == 1) return list.append(self.arena.allocator(), items[0]);
    try list.appendList(self.arena.allocator(), .{ .view = items });
}
