//! Scalar proofs across register moves and physical quantity modes.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;
const Value = bc.Value;
const units = bc.types.units;
const numeric = @import("../../numeric.zig");

fn entry(code: []const I) bc.Function {
    return .{ .name = "script", .parameters = &.{}, .local_types = &.{}, .result = .unit, .code = code, .frame_len = 3 };
}

fn addressed(code: []const I, first: []const u8, comptime count: usize) bc.Function {
    var function = entry(code);
    function.first_steps = first;
    function.locations = .{ .wide = &@as([count]bc.Location, @splat(.{})) };
    return function;
}

const halt: I = .{ .op = .halt, .mode = .tagged };
const bad: Value = .{ .number = std.math.nan(f64) };

test "unused malformed constants do not fail until the addressed load is paid" {
    const sum: I = .{ .op = .add, .mode = .number, .address = .{ .left = .constant, .right = .constant }, .a = 0, .b = 1 };
    var program = try testing.registerProgram(&.{addressed(&.{ halt, sum }, &.{ 0, 1 }, 4)}, &.{ .{ .number = 1 }, bad }, &.{}, &.{});
    defer program.deinit();
    var skip = try Machine.init(t.allocator, &program, .{}, .{});
    defer skip.deinit();
    _ = try skip.execute(&.{});
    program.functions = &.{addressed(&.{ sum, halt }, &.{ 0, 3 }, 4)};
    for ([_]u64{ 1, 2, 3 }) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(@min(limit, 2), vm.steps);
        try t.expectEqualStrings(if (limit < 2) "instruction limit (1) exceeded" else "arithmetic produced a non-finite value", vm.failure.?.text());
    }
}

test "borrowed projections remain unvalidated across duplication and argument reordering" {
    const load: I = .{ .op = .load_global, .mode = .tagged };
    const key: I = .{ .op = .constant, .mode = .tagged, .dst = 1 };
    const read: I = .{ .op = .index, .mode = .tagged, .b = 1 };
    const duplicate: I = .{ .op = .duplicate, .mode = .tagged };
    const swap: I = .{ .op = .bind_arguments, .mode = .tagged, .b = 2 };
    for ([_]I.Mode{ .float_int, .tagged }) |mode| {
        const compare: I = .{ .op = .less, .mode = mode, .a = 1, .dst = 2 };
        const code = [_]I{ load, key, read, duplicate, key, swap, compare, halt };
        var program = try testing.registerProgram(&.{entry(&code)}, &.{.{ .int = 0 }}, &.{"input"}, &.{.list});
        defer program.deinit();
        program.argument_bindings = &.{.{ .slots = &.{ 1, 0 }, .parameter_count = 2 }};
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = bc.types.listView(&.{bad});
        vm.initialized[0] = true;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(7, vm.steps);
        try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
    }
}

test "unit specialization checks stale hints and shares dynamic dimension errors" {
    const length: Value = .{ .quantity = try units.applyUnit(4, .mm) };
    const angle: Value = .{ .quantity = try units.applyUnit(2, .rad) };
    const area: Value = .{ .quantity = .{ .value = 5, .dimension = .{ .length = 2 } } };
    const Form = struct { I.Mode, bc.Op, Value, Value };
    for ([_]Form{
        .{ .length_angle, .multiply, length, angle },
        .{ .angle_length, .divide, angle, length },
        .{ .length, .divide, length, length },
        .{ .angle, .add, angle, angle },
        .{ .length_int, .power, length, .{ .int = -2 } },
        .{ .number_angle, .divide, .{ .number = 8 }, angle },
        .{ .length, .multiply, area, angle },
        .{ .angle, .divide, angle, area },
    }) |form| {
        const mode, const op, const a, const b = form;
        const ins: I = .{ .op = op, .mode = mode, .address = .{ .left = .constant, .right = .constant }, .b = 1 };
        const store: I = .{ .op = .store_global, .mode = .tagged };
        var program = try testing.registerProgram(&.{addressed(&.{ ins, store, halt }, &.{ 0, 3, 4 }, 5)}, &.{ a, b }, &.{"out"}, &.{.any});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqualDeep(try numeric.valueArithmetic(op, a, b), vm.getGlobal("out").?);
    }
}
