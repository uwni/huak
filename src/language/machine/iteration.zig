//! The for loop over lists and numeric ranges.
const std = @import("std");
const bc = @import("../bytecode.zig");
const types = @import("../types.zig");
const source = @import("../source.zig");
const Value = types.Value;
const Machine = @import("../Machine.zig");
const templates = @import("templates.zig");
const failures = @import("failures.zig");
const validation = @import("validation.zig");
const RegisterFile = @import("RegisterFile.zig");
const Status = RegisterFile.Status;
const Iteration = bc.Instruction.Iteration;
const View = RegisterFile.View;
const Error = Machine.Error;

/// Starts a `for` loop over a numeric range or a list.
pub fn iterateInit(self: *Machine, args: []const Value) Error![3]Value {
    if (args.len == 3) return initializeRange(self, args[0], args[1], args[2]);
    const value = args[0];
    if (value != .list) return self.fail("for requires a list or numeric range", .{});
    return .{ .{ .int = 0 }, value, .{ .int = @bitCast(@as(u64, value.list.len())) } };
}

pub const Entry = enum { empty, ready, reduced };

/// Entry has already paid for the step store. Store step, stop and current,
/// including ownership conversion of a list, before checking emptiness.
pub fn enter(frame: View, ins: bc.Instruction, f: *const bc.Function, stop: usize) Error!Entry {
    const locals = f.local_types;
    const vm = frame.machine;
    if (!ins.iterator().fits(frame.locals)) return frame.invalid();
    try frame.output(ins.dst, 3);
    inline for (.{ 2, 1, 0 }) |offset| {
        if (offset != 2) try vm.charge(1);
        const slot = ins.b + offset;
        const arg = try frame.read(ins.dst + offset);
        frame.put(slot, try validation.assign(vm, .tagged, arg, locals[slot]));
    }
    try vm.charge(Iteration.decision - 1); // branch follows materialization
    const state = frame.values[ins.b..][0..3];
    const kind = try classify(vm, state);
    if (kind) |tag| {
        frame.status[ins.b..][0..3].* = .{ tag, .limit, .stride };
        frame.put(ins.dst, try item(vm, tag, state));
    } else {
        // No active cursor exists, and the three setup stores are private
        // on the exit edge just as they are on the edge into the body.
        @memset(frame.status[ins.b..][0..Iteration.slots], .empty);
        frame.put(ins.dst, .unit);
    }
    try vm.charge(1); // branch
    if (kind == null) return .empty;
    if ((kind == .int_up or kind == .int_down) and @import("Reduction.zig").run(frame, f, ins, stop)) return .reduced;
    return .ready;
}

/// Advance has already paid for the first read. A successful update
/// preserves the checked representation and reaches the binding directly.
pub fn advance(frame: View, ins: bc.Instruction) Error!bool {
    const vm = frame.machine;
    if (!ins.iterator().fits(frame.locals)) return frame.invalid();
    try frame.output(ins.dst, 1);
    const status = frame.status[ins.b..][0..3];
    // A damaged marker fails on its own logical read. In the common
    // case charge the two remaining reads and the advance together.
    const due: u64 = switch (status[0]) {
        .empty, .value, .limit, .stride => 0,
        else => if (status[1] != .limit) 1 else if (status[2] != .stride) 2 else Iteration.slots,
    };
    try vm.charge(due);
    if (due != Iteration.slots) return vm.fail("invalid iterator state", .{});
    const state = frame.values[ins.b..][0..3];
    const value = try next(vm, status[0], state) orelse {
        frame.put(ins.dst, .unit);
        try vm.charge(1); // exit branch
        return false;
    };
    // A numeric cursor is its own item. No work between the commit
    // and branch can fail once the remaining budget covers both.
    const tail = Iteration.commit + Iteration.decision + 1;
    if (status[0] != .list and vm.remaining() >= tail) {
        vm.steps += tail;
        state[0] = value;
        frame.put(ins.dst, value);
        return true;
    }
    try vm.charge(Iteration.commit); // continuing branch and cursor store
    state[0] = value;
    try vm.charge(Iteration.decision); // back jump, three reads and the test
    frame.put(ins.dst, try item(vm, status[0], state));
    try vm.charge(1); // enter the body
    return true;
}

fn item(vm: *Machine, kind: Status, state: *const [3]Value) Error!Value {
    if (kind != .list) return state[0];
    return templates.materialize(vm, state[1].list.get(@intCast(state[0].int)));
}

pub fn initializeRange(self: *Machine, start: Value, stop: Value, step: Value) Error![3]Value {
    if (start == .quantity or stop == .quantity or step == .quantity) {
        var values = [_]Value{ start, stop, step };
        const dimension = for (values) |v| {
            if (v.canonicalScalar() == .quantity) break v.quantity.dimension;
        } else types.units.Dimension.scalar;
        for (&values) |*value| {
            var quantity = types.asQuantity(value.*) catch return self.fail("range bounds and step must be numeric", .{});
            if (quantity.dimension.eql(.scalar) and quantity.value == 0) quantity.dimension = dimension;
            if (!quantity.dimension.eql(dimension)) return self.fail("range bounds and step require compatible dimensions", .{});
            if (self.inputs != .finite) _ = quantity.checked() catch |err| return failures.numericFailure(self, err);
            value.* = types.fromQuantity(quantity);
        }
        if ((types.asQuantity(values[2]) catch unreachable).value == 0) return self.fail("range step must not be zero", .{});
        return values;
    }
    // Validate even an empty range before its first comparison or body.
    if (start == .int and stop == .int and step == .int) {
        if (step.int == 0) return self.fail("range step must not be zero", .{});
        return .{ start, stop, step };
    }
    const low = try validation.number(self, start);
    const high = try validation.number(self, stop);
    const stride = try validation.number(self, step);
    if (stride == 0) return self.fail("range step must not be zero", .{});
    return .{ .{ .number = low }, .{ .number = high }, .{ .number = stride } };
}

/// A hint may ignore a changed length. Only entry and advance diagnose it.
fn unchangedLength(state: *const [3]Value) ?usize {
    const length = state[1].list.len();
    return if (length == @as(u64, @bitCast(state[2].int))) length else null;
}

fn listLength(vm: *Machine, state: *const [3]Value) Error!usize {
    return unchangedLength(state) orelse vm.fail("collection structure changed during iteration", .{});
}

/// The range was normalized by initializeRange or stored by enter. In
/// either case all values are finite. Check the actual shape once, including
/// hand-built entry instructions that did not follow iterate_init.
pub fn classify(vm: *Machine, state: *const [3]Value) Error!?Status {
    const current, const stop, const step = state.*;
    if (stop == .list) {
        if (current != .int or current.int < 0 or step != .int) return vm.fail("invalid iterator state", .{});
        return if (@as(u64, @intCast(current.int)) < try listLength(vm, state)) .list else null;
    }
    switch (current) {
        .int => if (stop == .int and step == .int)
            return direction(vm, current.int, stop.int, step.int, .int_up, .int_down),
        .number => if (stop == .number and step == .number)
            return direction(vm, current.number, stop.number, step.number, .number_up, .number_down),
        .quantity => if (stop == .quantity and step == .quantity and
            current.quantity.dimension.eql(stop.quantity.dimension) and current.quantity.dimension.eql(step.quantity.dimension))
            return direction(vm, current.quantity.value, stop.quantity.value, step.quantity.value, .quantity_up, .quantity_down),
        else => {},
    }
    return vm.fail("invalid iterator state", .{});
}

fn direction(vm: *Machine, first: anytype, stop: @TypeOf(first), step: @TypeOf(first), up: Status, down: Status) Error!?Status {
    if (step == 0) return vm.fail("range step must not be zero", .{});
    if (step > 0) return if (first <= stop) up else null;
    return if (first >= stop) down else null;
}

/// Inclusive integer traversal. A full i64 domain needs 2^64 elements.
/// A window that cannot fit usize has no usable storage count.
pub fn integerCount(first: i64, stop: i64, step: i64) ?usize {
    if (step == 0) return null;
    if ((step > 0 and first > stop) or (step < 0 and first < stop)) return 0;
    const distance: u64 = @intCast(@abs(@as(i128, stop) - first));
    const intervals = distance / @abs(step);
    if (intervals >= std.math.maxInt(usize)) return null;
    return @intCast(intervals + 1);
}

/// Advisory only. Never inspect a stale private slot, round floating
/// ranges, advance a loop early, or report an error on behalf of advance.
pub fn remainingCount(frame: View, ins: bc.Instruction) ?usize {
    const window = ins.collectionCursor() orelse return null;
    if (!window.fits(frame.locals)) return null;
    const cursor = window.base;
    const status = frame.status[cursor..][0..Iteration.slots];
    if (status[1] != .limit or status[2] != .stride) return null;
    const state = frame.values[cursor..][0..Iteration.slots];
    const count = switch (status[0]) {
        .int_up, .int_down => integerCount(state[0].int, state[1].int, state[2].int) orelse return null,
        .list => blk: {
            const length = unchangedLength(state) orelse return null;
            break :blk length - @as(usize, @intCast(state[0].int));
        },
        else => return null,
    };
    const available = frame.machine.remaining();
    const edge_cost = Iteration.cost(.iterate_advance) + Iteration.decision;
    return if (count -| 1 <= available / edge_cost) count else null;
}

/// Only an in-range current can reach this operation. The next candidate
/// needs one bound check. Integer overflow and a floating infinity both
/// overshoot a finite stop in the direction of the step.
pub inline fn next(vm: *Machine, kind: Status, state: *const [3]Value) Error!?Value {
    switch (kind) {
        inline .int_up, .int_down => |tag| {
            const sum = @addWithOverflow(state[0].int, state[2].int);
            if (sum[1] != 0 or beyond(tag == .int_up, sum[0], state[1].int)) return null;
            return .{ .int = sum[0] };
        },
        else => return nextOther(vm, kind, state),
    }
}

fn nextOther(vm: *Machine, kind: Status, state: *const [3]Value) Error!?Value {
    switch (kind) {
        inline .number_up, .number_down => |tag| {
            const x = try increment(vm, tag == .number_up, state[0].number, state[1].number, state[2].number) orelse return null;
            return .{ .number = x };
        },
        inline .quantity_up, .quantity_down => |tag| {
            var q = state[0].quantity;
            q.value = try increment(vm, tag == .quantity_up, q.value, state[1].quantity.value, state[2].quantity.value) orelse return null;
            return .{ .quantity = q };
        },
        .list => {
            const length = try listLength(vm, state);
            if (state[0].int == std.math.maxInt(i64)) return vm.fail("invalid iterator state", .{});
            const index = state[0].int + 1;
            return if (@as(u64, @intCast(index)) < length) .{ .int = index } else null;
        },
        else => return vm.fail("invalid iterator state", .{}),
    }
}

inline fn beyond(comptime up: bool, value: anytype, stop: @TypeOf(value)) bool {
    return if (up) value > stop else value < stop;
}

fn increment(vm: *Machine, comptime up: bool, current: f64, stop: f64, step: f64) Error!?f64 {
    const sum = current + step;
    if (beyond(up, sum, stop)) return null;
    if (sum != current) return sum;
    if (current == stop) return null;
    return vm.fail("range step is too small to advance the current value", .{});
}

test "list iteration and dictionary key snapshots share loop control and evaluate once" {
    const compiler = @import("../compiler.zig");
    const input =
        \\calls:=[]
        \\fn items()->list calls+=1; return [1,2,3,4] end
        \\sum:=0
        \\for item in items() do
        \\    if item==2 then continue end
        \\    if item==4 then break end
        \\    sum=sum+item
        \\    item=100
        \\end
        \\empty:=0
        \\for unused in [] do empty=empty+1 end
        \\dict:={"first": 1,"second": 2}
        \\seen:=[]
        \\for key in dict.keys() do
        \\    seen+=[key]
        \\    dict_remove(dict,key)
        \\    dict["added"]=3
        \\end
        \\values:=[1,2,3]
        \\updated:=0
        \\for item in values do
        \\    values[2]=10
        \\    updated=updated+item
        \\end
        \\nested:=0
        \\for row in [[1,2],[3,4]] do
        \\    for value in row do nested=nested+value end
        \\end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?source.Diagnostic = null;
        var program = try compiler.compile(std.testing.allocator, input, "iterables.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(usize, 1), machine.getGlobal("calls").?.list.len());
        try std.testing.expectEqual(@as(i64, 4), machine.getGlobal("sum").?.int);
        try std.testing.expectEqual(@as(i64, 0), machine.getGlobal("empty").?.int);
        try std.testing.expectEqual(@as(i64, 13), machine.getGlobal("updated").?.int);
        try std.testing.expectEqual(@as(i64, 10), machine.getGlobal("nested").?.int);
        const seen = machine.getGlobal("seen").?.list;
        try std.testing.expectEqual(@as(usize, 2), seen.len());
        try std.testing.expectEqualStrings("first", seen.get(0).string);
        try std.testing.expectEqualStrings("second", seen.get(1).string);
        try std.testing.expectEqual(@as(usize, 1), machine.getGlobal("dict").?.dict.entries.count());
    }
    for ([_][]const u8{ "items:=[1];for x in items do items+=2 end", "values:=[{}];for x in values[0] do end" }) |invalid| {
        var diagnostic: ?source.Diagnostic = null;
        var program = try compiler.compile(std.testing.allocator, invalid, "invalid-iterable.huak", .{}, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
    }
    var diagnostic: ?source.Diagnostic = null;
    try std.testing.expectError(error.LanguageError, compiler.compile(std.testing.allocator, "for key in {} do end", "dictionary.huak", .{}, &diagnostic));
    try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), "for requires a list or numeric range") != null);
}
