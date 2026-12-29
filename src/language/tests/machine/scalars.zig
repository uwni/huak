//! Numeric representation proofs, checked kernels and register boundaries.
const std = @import("std");
const t = std.testing;
const compiler = @import("../../compiler.zig");
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const I = bc.Instruction;
const testing = @import("testing.zig");
const units = bc.types.units;

fn compile(source: []const u8, optimize: bool) !bc.Program {
    var diagnostic: ?compiler.Diagnostic = null;
    return compiler.compile(t.allocator, source, "scalars.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
        if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
        return err;
    };
}

fn has(program: *const bc.Program, op: bc.Op, mode: I.Mode) bool {
    for (program.functions) |f| for (f.code) |ins| {
        if (ins.op == op and ins.mode == mode) return true;
    };
    return false;
}

test "same-dimension arithmetic forwards the unit without persisting a runtime plan" {
    const source = "param a:length=3mm; param b:length=2mm; out:=((a+b-a)%b)*a";
    for ([_]bool{ false, true }) |optimize| {
        var p = try compile(source, optimize);
        defer p.deinit();
        const f = &p.functions[p.entry];
        for ([_]bc.Op{ .add, .subtract, .remainder }) |op|
            try t.expect(has(&p, op, .quantity));
        try t.expectEqual(1, f.unit_plans.len);
        const plan = f.unit_plans[0];
        try t.expectEqual(.multiply, f.code[plan.pc].op);
        try t.expectEqual(units.Dimension{ .length = 2 }, plan.result);
        var vm = try Machine.init(t.allocator, &p, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(units.Quantity{ .value = 0, .dimension = plan.result }, vm.getGlobal("out").?.quantity);
    }
}

test "register producers select scalar arithmetic, comparison, unit and conversion modes" {
    const source =
        \\param n:int=3
        \\param x:float=1.25
        \\param side:length=2mm
        \\fn widen(i:int)->float i end
        \\fn combine(a:float, b:float)->float (a+b)*b end
        \\val:=combine(x, widen(n))
        \\square:=n*n
        \\promoted:float:=n
        \\converted:length:=n
        \\theta:angle:=x
        \\ratio:=(side*side)/(side*side)
        \\mixed:=x<n
        \\forward:=n+x
        \\sum:=0
        \\for i in 1:n do sum=sum+i end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(source, optimize);
        defer program.deinit();
        try t.expect(has(&program, .multiply, .int));
        try t.expect(has(&program, .add, .float));
        try t.expect(has(&program, .add, .int_float));
        try t.expect(has(&program, .multiply, .number_float));
        try t.expect(has(&program, .less, .float_int));
        try t.expect(has(&program, .multiply, .quantity));
        try t.expect(has(&program, .divide, .quantity));
        const entry = &program.functions[program.entry];
        const area: units.Dimension = .{ .length = 2 };
        var ratios: usize = 0;
        for (entry.unit_plans) |plan| {
            if (entry.code[plan.pc].op == .divide) {
                try t.expectEqual(area, plan.left);
                try t.expectEqual(area, plan.right);
                try t.expect(plan.result.eql(.scalar));
                ratios += 1;
            }
        }
        try t.expectEqual(1, ratios);
        try t.expect(has(&program, .store_global, .to_number));
        try t.expect(has(&program, .store_global, .to_length));
        try t.expect(has(&program, .store_global, .to_angle));
        try t.expect(has(&program, .return_value, .to_number));
        try t.expect(has(&program, .add, .int));
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(12.75, vm.getGlobal("val").?.number);
        try t.expectEqual(9, vm.getGlobal("square").?.int);
        try t.expectEqual(3, vm.getGlobal("promoted").?.number);
        try t.expectEqual(units.fromPoints(3), vm.getGlobal("converted").?.quantity);
        try t.expectEqual(try units.applyUnit(1.25, .rad), vm.getGlobal("theta").?.quantity);
        try t.expectEqual(1, vm.getGlobal("ratio").?.number);
        try t.expect(vm.getGlobal("mixed").?.boolean);
        try t.expectEqual(4.25, vm.getGlobal("forward").?.number);
        try t.expectEqual(6, vm.getGlobal("sum").?.int);
    }
}

test "mixed joins do not round integers until a store and any operands keep their tags" {
    const source =
        \\param flag:bool=true
        \\param n:int=9007199254740993
        \\param x:float=9007199254740992.0
        \\direct:=(if flag then n else x end)==x
        \\stored:=if flag then n else x end
        \\rounded:=stored==x
        \\exact:=n>x and x<n and n!=x
        \\fn dynamic(v:any)->any v+1 end
        \\result:=dynamic(if flag then n else x end)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(source, optimize);
        defer program.deinit();
        try t.expect(has(&program, .equal, .tagged));
        try t.expect(has(&program, .add, .tagged));
        for ([_]bool{ false, true }) |flag| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            _ = try vm.execute(&.{.{ .name = "flag", .value = if (flag) "true" else "false" }});
            try t.expectEqual(!flag, vm.getGlobal("direct").?.boolean);
            try t.expect(vm.getGlobal("rounded").?.boolean);
            try t.expect(vm.getGlobal("exact").?.boolean);
            if (flag) try t.expectEqual(9007199254740994, vm.getGlobal("result").?.int) else try t.expectEqual(9007199254740992.0, vm.getGlobal("result").?.number);
        }
    }
}

test "float parameters retain a host's dimensionless quantity for unary and mixed comparisons" {
    const source =
        \\fn inspect(x:float)->list [x==9007199254740993,9007199254740993>x,-x,x+0] end
        \\probe:=inspect
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(source, optimize);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const x: f64 = 9007199254740992;
        for ([_]bc.Value{ .{ .number = x }, .{ .quantity = .{ .value = x } } }) |input| {
            const result = (try vm.invokeFunction(vm.getGlobal("probe").?, &.{input})).list;
            try t.expectEqual(input == .quantity, result.get(0).boolean);
            try t.expectEqual(input == .number, result.get(1).boolean);
            try t.expectEqual(std.meta.activeTag(input), std.meta.activeTag(result.get(2)));
            try t.expectEqual(-x, (try bc.types.asQuantity(result.get(2))).value);
            try t.expectEqual(x, result.get(3).number);
        }
    }
}

test "conversion of a dimensionless host quantity uses the established points and radians rules" {
    const validation = @import("../../machine/validation.zig");
    var program = try compile("x:=1", true);
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    const q: bc.Value = .{ .quantity = .{ .value = 4.5 } };
    for ([_]bool{ false, true }) |typed| {
        const length = try validation.assign(&vm, if (typed) .to_length else .tagged, q, .length);
        const angle = try validation.assign(&vm, if (typed) .to_angle else .tagged, q, .angle);
        try t.expectEqual(units.fromPoints(4.5), length.quantity);
        try t.expectEqual(try units.applyUnit(4.5, .rad), angle.quantity);
    }
}

test "typed instructions and tagged equivalents fail at the same event for every budget prefix" {
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        .{ .source = "param n:int=9223372036854775807; if n>0 then x:=n; y:=x-1; z:=y+2 end", .message = "integer overflow" },
        .{ .source = "param v:float=0.5; if v>0.0 then x:=v; y:=x-x; z:=x/y end", .message = "division by zero" },
        .{ .source = "param n:int=9223372036854775807; a:=n==1; b:float:=n; broken:=n+1", .message = "integer overflow" },
        .{ .source = "param n:int=-9223372036854775808; a:=n%(-1); broken:=-n", .message = "integer overflow" },
        .{ .source = "param x:float=1e308; a:=x!=0.0; broken:=2*x", .message = "arithmetic produced a non-finite value" },
        .{ .source = "param x:float=-0.0; a:=1mm*x; broken:=1mm/a", .message = "division by zero" },
        .{ .source = "param n:int=128; broken:=1mm^n", .message = "quantity dimension exponent overflow" },
        .{ .source = "param side:length=2mm; broken:=(side*side)+side", .message = "incompatible quantity dimensions" },
        .{ .source = "param side:length=2mm; broken:=side^128", .message = "quantity dimension exponent overflow" },
        .{ .source = "param side:length=2mm; broken:=side^0.5", .message = "quantity power requires compatible integer dimensions" },
        // Equal scalar payloads must not let a cached real power bypass dimension checks.
        .{ .source = "param n:int=128; x:=1.0^n; broken:=1pt^n", .message = "quantity dimension exponent overflow" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |optimize| {
        var program = try compile(case.source, optimize);
        defer program.deinit();
        const original = &program.functions[program.entry];
        const entry = try testing.taggedReference(original);
        defer t.allocator.free(entry.code);
        for (original.code) |instruction| {
            if (instruction.mode.inputs() != null) break;
        } else return error.MissingSpecialization;
        var reference = program;
        reference.functions = &.{entry};
        try t.expectEqual(0, reference.entry);
        for (0..entry.code.len * 2 + 1) |limit| {
            var fast = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer fast.deinit();
            var generic = try Machine.init(t.allocator, &reference, .{}, .{ .instructions = limit });
            defer generic.deinit();
            try t.expectError(error.RuntimeFailed, fast.execute(&.{}));
            try t.expectError(error.RuntimeFailed, generic.execute(&.{}));
            try t.expectEqual(generic.steps, fast.steps);
            try t.expectEqualDeep(generic.failure.?.trace, fast.failure.?.trace);
            try t.expectEqualStrings(generic.failure.?.text(), fast.failure.?.text());
            try t.expectEqualDeep(generic.initialized, fast.initialized);
            try t.expectEqualDeep(generic.globals, fast.globals);
            if (std.mem.eql(u8, fast.failure.?.text(), case.message)) break;
        } else return error.MissingArithmeticFailure;
    };
}

test "typed arithmetic checks the window, then the left operand before the right" {
    const cases = [_]struct { right: u32, message: []const u8 }{
        .{ .right = 2, .message = "invalid bytecode instruction mode or operands" },
        .{ .right = 1, .message = "invalid bytecode numeric input" },
    };
    for (cases) |case| {
        const code = [_]I{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .add, .mode = .int, .b = case.right },
            .{ .op = .halt, .mode = .tagged },
        };
        const function: bc.Function = .{ .name = "script", .parameters = &.{}, .result = .unit, .local_types = &.{}, .code = &code, .frame_len = 2 };
        var program = try testing.registerProgram(&.{function}, &.{.{ .number = 3 }}, &.{}, &.{});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings(case.message, vm.failure.?.text());
        try t.expectEqual(2, vm.steps);
    }
}

test "preloaded nonfinite values fail before a store, conversion or mixed comparison" {
    const cases = [_]struct { ins: I, expected: bc.Type }{
        .{ .ins = .{ .op = .store_global, .a = 1, .mode = .tagged }, .expected = .number },
        .{ .ins = .{ .op = .store_global, .a = 1, .mode = .to_length }, .expected = .length },
        .{ .ins = .{ .op = .less, .b = 1, .mode = .float_int }, .expected = .boolean },
        .{ .ins = .{ .op = .equal, .b = 1, .mode = .number_int }, .expected = .boolean },
    };
    for (cases) |case| {
        const code = [_]I{
            .{ .op = .load_global, .mode = .tagged },
            .{ .op = .constant, .mode = .tagged, .dst = 1 },
            case.ins,
            .{ .op = .halt, .mode = .tagged },
        };
        const function: bc.Function = .{ .name = "script", .parameters = &.{}, .result = .unit, .local_types = &.{}, .code = &code, .frame_len = 2 };
        var program = try testing.registerProgram(&.{function}, &.{.{ .int = 4 }}, &.{ "x", "y" }, &.{ .number, case.expected });
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = .{ .number = std.math.nan(f64) };
        vm.initialized[0] = true;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
        try t.expectEqual(3, vm.steps);
        try t.expect(vm.getGlobal("y") == null);
    }
}

test "nonfinite scalar diagnostics precede equality cost, promotion and incompatible ordering" {
    const nan: bc.Value = .{ .number = std.math.nan(f64) };
    const length: bc.Value = .{ .quantity = units.fromPoints(1) };
    const bad_length: bc.Value = .{ .quantity = units.fromPoints(std.math.inf(f64)) };
    const integer: bc.Value = .{ .int = 1 };
    const value_error = "arithmetic produced a non-finite value";
    const quantity_error = "arithmetic produced a non-finite quantity";
    const Case = struct { bc.Op, I.Mode, bc.Value, bc.Value, []const u8 };
    const cases = [_]Case{
        .{ .equal, .number_int, nan, integer, value_error },
        .{ .not_equal, .int_number, integer, nan, value_error },
        .{ .equal, .quantity_int, bad_length, integer, quantity_error },
        .{ .less, .quantity, bad_length, length, quantity_error },
        .{ .less, .quantity_number, length, nan, value_error },
        .{ .less, .tagged, .{ .string = "s" }, nan, value_error },
        .{ .less, .tagged, nan, .omitted, value_error },
        .{ .multiply, .number_quantity, nan, length, value_error },
        .{ .multiply, .quantity_int, bad_length, integer, value_error },
        .{ .positive, .quantity, integer, bad_length, quantity_error },
        .{ .negate, .quantity, integer, bad_length, value_error },
    };
    for (cases) |case| {
        const op, const mode, const left, const right, const message = case;
        const fault: bc.Span = .{ .start = 17, .end = 29 };
        for ([_]I.Mode{ mode, .tagged }) |selected| {
            const code = [_]I{
                .{ .op = .load_global, .mode = .tagged },
                .{ .op = .load_global, .mode = .tagged, .a = 1, .dst = 1 },
                .{ .op = op, .mode = selected, .b = 1 },
                .{ .op = .halt, .mode = .tagged },
            };
            const f: bc.Function = .{
                .name = "script",
                .parameters = &.{},
                .result = .unit,
                .local_types = &.{},
                .code = &code,
                .frame_len = 2,
                .locations = .{ .wide = &.{ .{}, .{}, .{ .span = fault }, .{} } },
            };
            var program = try testing.registerProgram(&.{f}, &.{}, &.{ "x", "y" }, &.{ .any, .any });
            defer program.deinit();
            for ([_]u64{ 2, 3, 4 }) |limit| {
                var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
                defer vm.deinit();
                vm.globals[0] = left;
                vm.globals[1] = right;
                @memset(vm.initialized, true);
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                try t.expectEqual(@min(limit, 3), vm.steps);
                try t.expectEqualDeep(fault, vm.failure.?.diagnostic.span);
                try t.expectEqualStrings(if (limit == 2) "instruction limit (2) exceeded" else message, vm.failure.?.text());
            }
            if (mode == .tagged) break;
        }
    }
}

test "numeric output conflicts respect the original order of operand errors and effects" {
    for ([_]bc.Op{ .positive, .less, .negate, .equal }) |op| for ([_]I.Mode{ .number, .tagged }) |mode| {
        const code = [_]I{
            .{ .op = .load_global, .mode = .tagged, .dst = 1 },
            .{ .op = op, .mode = mode, .a = 1, .b = 1, .dst = 0 },
            .{ .op = .halt, .mode = .tagged },
        };
        const f: bc.Function = .{
            .name = "script",
            .parameters = &.{},
            .result = .unit,
            .local_types = &.{.number},
            .code = &code,
            .frame_len = 2,
        };
        var program = try testing.registerProgram(&.{f}, &.{}, &.{"x"}, &.{.number});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = .{ .number = std.math.nan(f64) };
        vm.initialized[0] = true;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(2, vm.steps);
        const message = if (op == .positive or op == .less) "arithmetic produced a non-finite value" else "invalid bytecode register index";
        try t.expectEqualStrings(message, vm.failure.?.text());
    };
}

test "typed register bytecode validates input representations, conversions, units and output windows" {
    const input: bc.Value = .{ .number = 2 };
    const quantity: bc.Value = .{ .quantity = try units.applyUnit(1, .mm) };
    const cases = [_]struct { instruction: I, value: bc.Value, target: bc.Type = .number }{
        .{ .instruction = .{ .op = .add, .mode = .int_number }, .value = input },
        .{ .instruction = .{ .op = .subtract, .mode = .number }, .value = .{ .quantity = .{ .value = 2 } } },
        .{ .instruction = .{ .op = .multiply, .mode = .float }, .value = quantity },
        .{ .instruction = .{ .op = .divide, .mode = .quantity }, .value = input },
        .{ .instruction = .{ .op = .negate, .mode = .int_number }, .value = input },
        .{ .instruction = .{ .op = .equal, .mode = .number, .dst = 1 }, .value = input },
        .{ .instruction = .{ .op = .store_global, .mode = .to_number }, .value = input },
        .{ .instruction = .{ .op = .store_global, .mode = .to_number }, .value = input, .target = .scalar },
        .{ .instruction = .{ .op = .return_value, .mode = .to_number }, .value = input, .target = .scalar },
        .{ .instruction = .{ .op = .store_global, .mode = .to_angle }, .value = .{ .int = 2 } },
        .{ .instruction = .{ .op = .call, .mode = .to_number }, .value = input },
    };
    for (cases) |case| {
        const code = [_]I{ .{ .op = .constant, .mode = .tagged }, case.instruction, .{ .op = .halt, .mode = .tagged } };
        const function: bc.Function = .{ .name = "script", .parameters = &.{}, .result = if (case.instruction.op == .return_value) case.target else .unit, .local_types = &.{}, .code = &code, .frame_len = 1 };
        var program = try testing.registerProgram(&.{function}, &.{case.value}, &.{"out"}, &.{case.target});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(2, vm.steps);
        try t.expect(vm.getGlobal("out") == null);
    }
}
