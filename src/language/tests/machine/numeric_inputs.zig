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
    {
        var skip = try Machine.init(t.allocator, &program, .{}, .{});
        defer skip.deinit();
        _ = try skip.execute(&.{});
    }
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

test "host writes to globals invalidate scalar proofs in script and nested callbacks" {
    const compiler = @import("../../compiler.zig");
    const builtin = @import("../../builtin.zig");
    const Host = struct {
        nested: bool,

        fn call(ptr: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, _: []const Value, vm: ?*Machine) !Value {
            const self: *const @This() = @ptrCast(@alignCast(ptr.?));
            if (id != .print) return error.UnexpectedBuiltin;
            const machine = vm.?;
            machine.globals[0] = bad;
            if (self.nested) {
                const read: Value = .{ .function = .{ .bytecode = 1 } };
                _ = machine.invokeFunction(read, &.{}) catch return .unit;
            }
            return .unit;
        }
    };
    const source = "value:=2.0; fn read()->float -value end; print(\"change\"); result:=-value";
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, source, "globals.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        for ([_]bool{ false, true }) |nested| {
            var host: Host = .{ .nested = nested };
            var vm = try Machine.init(t.allocator, &program, .{ .ptr = &host, .vtable = &.{ .callBuiltin = Host.call } }, .{});
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
            const span = vm.failure.?.diagnostic.span;
            try t.expectEqualStrings("-value", source[span.start..span.end]);
            try t.expectEqual(nested, span.start < std.mem.find(u8, source, "print").?);
            try t.expect(vm.getGlobal("result") == null);
        }
    }
}

test "all ordered numeric modes read both payloads before overwriting the right register" {
    const Form = struct {
        kind: I.Scalar,
        unit: ?units.Dimension = null,

        fn value(form: @This(), n: i64) Value {
            if (form.kind == .int) return .{ .int = n };
            const x: f64 = @floatFromInt(n);
            return if (form.unit) |dim| .{ .quantity = .{ .value = x, .dimension = dim } } else .{ .number = x };
        }
    };
    const forms = [_]Form{
        .{ .kind = .int },
        .{ .kind = .number },
        .{ .kind = .quantity, .unit = .scalar },
        .{ .kind = .float },
        .{ .kind = .float, .unit = .scalar },
        .{ .kind = .length, .unit = .distance },
        .{ .kind = .angle, .unit = .rotation },
    };
    for (forms) |a| for (forms) |b| {
        const left = a.value(7);
        const right = b.value(2);
        const x = a.unit orelse units.Dimension.scalar;
        const y = b.unit orelse units.Dimension.scalar;
        const op: bc.Op = if (x.eql(y)) .subtract else .multiply;
        const code = [_]I{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .constant, .mode = .tagged, .a = 1, .dst = 1 },
            .{ .op = op, .mode = .binary(a.kind, b.kind), .b = 1, .dst = 1 },
            .{ .op = .store_global, .mode = .tagged, .b = 1 },
            halt,
        };
        var program = try testing.registerProgram(&.{entry(&code)}, &.{ left, right }, &.{"out"}, &.{.any});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const expected: Value = if (op == .multiply)
            .{ .quantity = .{ .value = 14, .dimension = .{ .length = x.length + y.length, .angle = x.angle + y.angle } } }
        else if (a.kind == .int and b.kind == .int)
            .{ .int = 5 }
        else if (x.eql(.scalar))
            .{ .number = 5 }
        else
            .{ .quantity = .{ .value = 5, .dimension = x } };
        try t.expectEqualDeep(expected, vm.getGlobal("out").?);
    };
}

test "unit specialization checks stale hints and matches dynamic arithmetic" {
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
