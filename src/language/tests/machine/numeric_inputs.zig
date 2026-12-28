//! Numeric proofs across register moves and physical quantity modes.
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

test "constant defaults share the program check and fail only on a paid call" {
    const ins = testing.ins;
    for ([_]Value{ bad, .{ .vec2 = .{ .x = 1, .y = std.math.inf(f64) } } }) |value| {
        for ([_]bool{ false, true }) |call| {
            const kind = value.valueType();
            var p = try testing.testProgram(&.{
                .{ .name = "script", .parameters = &.{}, .local_types = &.{}, .result = .unit, .code = if (call) &.{ ins(.call, 1), ins(.halt, 0) } else &.{ins(.halt, 0)} },
                .{ .name = "f", .parameters = &.{kind}, .local_types = &.{kind}, .defaults = &.{value}, .result = kind, .code = &.{ ins(.load_local, 0), ins(.return_value, 0) } },
            }, &.{}, &.{}, &.{});
            defer p.deinit();
            var vm = try Machine.init(t.allocator, &p, .{}, .{});
            defer vm.deinit();
            if (call) {
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                try t.expect(std.mem.find(u8, vm.failure.?.text(), "non-finite") != null);
            } else _ = try vm.execute(&.{});
            try t.expect(vm.program_state == .check_on_use);
            try t.expectEqual(1, vm.steps);
        }
    }
}

test "vector constants and borrowed vectors fail at the charged consumer" {
    const constant: I = .{ .op = .constant, .mode = .tagged };
    const load: I = .{ .op = .load_global, .mode = .tagged };
    const store: I = .{ .op = .store_global, .mode = .tagged, .a = 1 };
    for ([_]Value{
        .{ .vec2 = .{ .x = 0, .y = std.math.inf(f64) } },
        .{ .vec3 = .{ .x = 0, .y = 1, .z = std.math.nan(f64) } },
    }) |invalid| {
        const kind = invalid.valueType();
        var program = try testing.registerProgram(&.{entry(&.{ halt, constant })}, &.{invalid}, &.{ "input", "copy" }, &.{ kind, kind });
        defer program.deinit();
        {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            _ = try vm.execute(&.{});
        }
        for ([_]I{ constant, load }, 1..) |read, step| {
            program.functions = &.{entry(&.{ read, store, halt })};
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            if (read.op == .load_global) {
                vm.globals[0] = invalid;
                vm.initialized[0] = true;
            }
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(step, vm.steps);
            try t.expectEqualStrings("arithmetic produced a non-finite vector", vm.failure.?.text());
        }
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

test "a direct callback can replace a global with a graph carrying the current identity" {
    const compiler = @import("../../compiler.zig");
    const builtin = @import("../../builtin.zig");
    const Host = struct {
        fn replace(_: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, _: []const Value, vm: ?*Machine) !Value {
            if (id != .print) return error.UnexpectedBuiltin;
            const machine = vm.?;
            const arena = machine.arena.allocator();
            const values = try arena.dupe(f64, &.{std.math.nan(f64)});
            const column = try bc.types.ownedList(arena, .number, values);
            column.list.owned.owner = machine.identity;
            machine.globals[0] = column;
            return .unit;
        }
    };
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        const source = "xs:=[1.0]; print(\"change\"); size:=len(xs)";
        var program = try compiler.compile(t.allocator, source, "replace.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .callBuiltin = Host.replace } }, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
        try t.expect(vm.getGlobal("size") == null);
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
        .{ .kind = .quantity, .unit = .distance },
        .{ .kind = .quantity, .unit = .rotation },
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

test "composite dimensions follow local stores within a block and expire at joins" {
    const compiler = @import("../../compiler.zig");
    const source =
        \\param side:length=2mm
        \\param turn:angle=3rad
        \\param change:bool=true
        \\fn shape(a:length,b:angle,c:bool)->list
        \\    item:=a*a
        \\    edge:=item/a
        \\    item=b*b
        \\    angle:=item/b
        \\    if c then item=a*b end
        \\    return [edge,angle,item/b,a^(-2),a^2.0]
        \\end
        \\result:=shape(side,turn,change)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = compiler.compile(t.allocator, source, "dimensions.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        const f = &program.functions[1];
        var divides: usize = 0;
        var powers: usize = 0;
        for (f.code, 0..) |ins, pc| {
            const plan = f.unitPlan(pc);
            switch (ins.op) {
                .divide => {
                    switch (divides) {
                        0 => try t.expect(plan.?.result.eql(.distance)),
                        1 => try t.expect(plan.?.result.eql(.rotation)),
                        2 => try t.expect(plan == null),
                        else => return error.UnexpectedDivision,
                    }
                    divides += 1;
                },
                .power => {
                    try t.expectEqual(@as(i16, if (powers == 0) -2 else 2), plan.?.exponent);
                    powers += 1;
                },
                else => {},
            }
        }
        try t.expectEqual(3, divides);
        try t.expectEqual(2, powers);
        for ([_]bool{ true, false }) |change| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            _ = try vm.execute(&.{.{ .name = "change", .value = if (change) "true" else "false" }});
            const values = vm.getGlobal("result").?.list;
            const dimensions = [_]units.Dimension{
                .distance,         .rotation,        if (change) .distance else .rotation,
                .{ .length = -2 }, .{ .length = 2 },
            };
            for (dimensions, [_]f64{ 2, 3, if (change) 2 else 3, 0.25, 4 }, 0..) |d, x, i|
                try t.expectEqual(units.Quantity{ .value = x, .dimension = d }, values.get(i).quantity);
        }
    }
}

test "a fabricated unit result cannot change arithmetic in supplied bytecode" {
    const side: Value = .{ .quantity = try units.applyUnit(4, .mm) };
    const code = [_]I{
        .{ .op = .multiply, .mode = .quantity, .hints = .{ .unit = 1 }, .address = .{ .left = .constant, .right = .constant } },
        .{ .op = .store_global, .mode = .tagged },
        halt,
    };
    var f = addressed(&code, &.{ 0, 3, 4 }, 5);
    var hint = numeric.UnitPlan.init(0, .multiply, .distance, .distance, null).?;
    hint.result = .scalar;
    f.unit_plans = &.{hint};
    var program = try testing.registerProgram(&.{f}, &.{side}, &.{"out"}, &.{.any});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try t.expectEqual(units.Quantity{ .value = 16, .dimension = .{ .length = 2 } }, vm.getGlobal("out").?.quantity);
}

test "integer conversion accepts both float representations through a native call" {
    const compiler = @import("../../compiler.zig");
    const Runtime = @import("../../Runtime.zig");
    const formatting = @import("../../runtime/formatting.zig");
    var unused_library: @import("libtypst").Library = undefined;
    var runtime = try Runtime.init(t.allocator, t.allocator, &unused_library, .{});
    defer runtime.deinit();
    const source = "fn narrow(x:float)->int; int(x); end; probe:=narrow";
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, source, "convert.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, runtime.host(), .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const probe = vm.getGlobal("probe").?;
        for ([_]f64{ 2.5, -2.5, -0.0, -0x1p63, 0x1.fffffffffffffp62 }) |x| {
            const expected: i64 = @intFromFloat(x);
            for ([_]Value{ .{ .number = x }, .{ .quantity = .{ .value = x } } }) |input| {
                try t.expectEqual(expected, (try vm.invokeFunction(probe, &.{input})).int);
            }
        }
    }
    for ([_]f64{ 0x1p63, -0x1.0000000000001p63, std.math.nan(f64) }) |x| {
        try t.expectError(error.IntegerOverflow, formatting.invoke(&runtime, t.allocator, .to_int, .{ .value = .{ .quantity = .{ .value = x } } }));
    }
    const length: Value = .{ .quantity = try units.applyUnit(4, .mm) };
    try t.expectError(error.TypeMismatch, formatting.invoke(&runtime, t.allocator, .to_int, .{ .value = length }));
}

test "symbolic queries accept dimensionless quantities without changing the caller's tag" {
    const compiler = @import("../../compiler.zig");
    const source =
        \\import expr
        \\fn f(x:float)->float x end
        \\fn positive(x:float)->bool x > 0 end
        \\fn aboveBound(lo:float,x:float)->bool x > lo end
        \\fn sample(lo:float, hi:float)->list
        \\    roots:=expr.roots(f,lo,hi)["intervals"]
        \\    above:=expr.solve(positive,lo,hi)["intervals"]
        \\    bound:=expr.solve(aboveBound.with(lo),lo,hi)["intervals"]
        \\    pieces:=expr.partition(f,lo,hi,ymin:lo,ymax:hi)["pieces"]
        \\    return [roots[0]["low"],above[0]["high"],pieces[0]["low"],-lo,bound[0]["high"]]
        \\end
        \\probe:=sample
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = compiler.compile(t.allocator, source, "bounds.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const samples = (try vm.invokeFunction(vm.getGlobal("probe").?, &.{
            .{ .quantity = .{ .value = -1 } }, .{ .quantity = .{ .value = 1 } },
        })).list;
        try t.expectEqual(0, samples.get(0).number);
        try t.expectEqual(1, samples.get(1).number);
        try t.expectEqual(-1, samples.get(2).number);
        try t.expectEqual(units.Quantity{ .value = 1 }, samples.get(3).quantity);
        try t.expectEqual(1, samples.get(4).number);
    }
}

test "unit specialization checks stale hints and matches dynamic arithmetic" {
    const length: Value = .{ .quantity = try units.applyUnit(4, .mm) };
    const angle: Value = .{ .quantity = try units.applyUnit(2, .rad) };
    const area: Value = .{ .quantity = .{ .value = 5, .dimension = .{ .length = 2 } } };
    const Form = struct { I.Mode, bc.Op, Value, Value };
    for ([_]Form{
        .{ .quantity, .multiply, length, angle },
        .{ .quantity, .divide, angle, length },
        .{ .quantity, .divide, length, length },
        .{ .quantity, .add, angle, angle },
        .{ .quantity_int, .power, length, .{ .int = -2 } },
        .{ .number_quantity, .divide, .{ .number = 8 }, angle },
        .{ .quantity, .multiply, area, angle },
        .{ .quantity, .divide, angle, area },
    }) |form| {
        const mode, const op, const a, const b = form;
        const ins: I = .{ .op = op, .mode = mode, .hints = .{ .unit = 1 }, .address = .{ .left = .constant, .right = .constant }, .b = 1 };
        const store: I = .{ .op = .store_global, .mode = .tagged };
        var f = addressed(&.{ ins, store, halt }, &.{ 0, 3, 4 }, 5);
        const hint = numeric.UnitPlan.init(0, numeric.arithmeticOp(op).?, if (a == .number) .scalar else .distance, if (b == .int) .scalar else .distance, 2).?;
        f.unit_plans = &.{hint};
        var program = try testing.registerProgram(&.{f}, &.{ a, b }, &.{"out"}, &.{.any});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqualDeep(try numeric.valueArithmetic(op, a, b), vm.getGlobal("out").?);
    }
}
