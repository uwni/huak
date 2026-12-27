//! Each charged source, operation and local write retains its own site.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;

const halt: I = .{ .op = .halt, .mode = .tagged };

fn script(code: []const I, first: []const u8, comptime events: usize, locals: []const bc.Type, frame: u32) bc.Function {
    const sites = comptime blk: {
        var result: [events]bc.Location = undefined;
        for (&result, 0..) |*site, i| site.* = .{ .span = .{ .start = i * 2, .end = i * 2 + 1 } };
        const frozen = result;
        break :blk &frozen;
    };
    return .{
        .name = "script",
        .parameters = &.{},
        .local_types = locals,
        .frame_len = frame,
        .result = .unit,
        .code = code,
        .first_steps = first,
        .locations = .{ .wide = sites },
    };
}

test "two arithmetic PCs preserve all six sites of x * y + a and update x only at the last event" {
    const entry = script(&.{
        .{ .op = .constant, .mode = .tagged, .address = .{ .bind = .tagged } },
        .{ .op = .constant, .mode = .tagged, .a = 1, .dst = 1, .address = .{ .bind = .tagged } },
        .{ .op = .constant, .mode = .tagged, .a = 2, .dst = 2, .address = .{ .bind = .tagged } },
        .{ .op = .multiply, .mode = .number, .a = 0, .b = 1, .dst = 3, .address = .{ .left = .local, .right = .local } },
        .{ .op = .add, .mode = .number, .a = 3, .b = 2, .dst = 0, .address = .{ .right = .local, .bind = .tagged } },
        .{ .op = .store_global, .mode = .tagged },
        halt,
    }, &.{ 0, 2, 4, 6, 9, 12, 13 }, 14, &.{ .number, .number, .number }, 4);
    var program = try testing.registerProgram(&.{entry}, &.{ .{ .number = 1.5 }, .{ .number = 3 }, .{ .number = 2 } }, &.{"x"}, &.{.number});
    defer program.deinit();
    for (0..16) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        const result = vm.execute(&.{});
        try t.expectEqual(@min(limit, 14), vm.steps);
        if (limit < 14) {
            try t.expectError(error.RuntimeFailed, result);
            try t.expectEqual(2 * limit, vm.failure.?.diagnostic.span.start);
            try t.expectEqual(limit >= 2, vm.registers.status.items[0] == .value);
            if (limit >= 2) try t.expectEqual(@as(f64, if (limit >= 12) 6.5 else 1.5), vm.registers.values.items[0].number);
            try t.expectEqual(limit >= 9, vm.registers.status.items[3] == .value);
        } else _ = try result;
        try t.expectEqual(limit >= 13, vm.initialized[0]);
        if (limit >= 13) try t.expectEqual(6.5, vm.globals[0].number);
    }
}

test "an unterminated function reports its last completed event" {
    const entry = script(&.{
        .{ .op = .constant, .mode = .tagged, .address = .{ .bind = .tagged } },
    }, &.{0}, 2, &.{.int}, 1);
    var program = try testing.registerProgram(&.{entry}, &.{.{ .int = 1 }}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqualStrings("function 'script' has no return instruction", vm.failure.?.text());
    try t.expectEqual(2, vm.steps);
    try t.expectEqual(2, vm.failure.?.diagnostic.span.start);
}

test "direct sources and local writes report their own failures in source order" {
    const read: I.Address = .{ .left = .constant, .right = .constant, .bind = .tagged };
    const cases = [_]struct { a: u32 = 0, b: u32 = 0, dst: u32 = 0, addr: I.Address = read, steps: u32, msg: []const u8 }{
        .{ .a = 10, .b = 10, .steps = 1, .msg = "invalid bytecode constant index" },
        .{ .addr = .{ .left = .local, .right = .global }, .steps = 1, .msg = "local variable is used before initialization" },
        .{ .addr = .{ .left = .global, .right = .constant }, .a = 1, .steps = 1, .msg = "invalid bytecode global index" },
        .{ .addr = .{ .right = .global }, .a = 10, .steps = 1, .msg = "variable 'x' is used before initialization" },
        .{ .addr = .{ .left = .constant, .right = .local }, .b = 1, .steps = 2, .msg = "invalid bytecode local index" },
        .{ .a = 1, .b = 10, .steps = 2, .msg = "invalid bytecode constant index" },
        .{ .a = 1, .steps = 3, .msg = "invalid bytecode numeric input" },
        .{ .b = 2, .steps = 3, .msg = "integer overflow" },
        .{ .dst = 1, .steps = 4, .msg = "invalid bytecode local index" },
        .{ .addr = .{ .left = .constant, .right = .constant, .bind = .to_number }, .steps = 4, .msg = "invalid bytecode numeric conversion" },
    };
    inline for (cases) |case| {
        const ins: I = .{ .op = .add, .mode = .int, .a = case.a, .b = case.b, .dst = case.dst, .address = case.addr };
        const entry = script(&.{ins}, &.{0}, comptime case.addr.steps(), &.{.int}, 1);
        var program = try testing.registerProgram(&.{entry}, &.{ .{ .int = 1 }, .{ .boolean = true }, .{ .int = std.math.maxInt(i64) } }, &.{"x"}, &.{.int});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings(case.msg, vm.failure.?.text());
        try t.expectEqual(case.steps, vm.steps);
        try t.expectEqual(2 * (case.steps - 1), vm.failure.?.diagnostic.span.start);
        try t.expectEqual(.empty, vm.registers.status.items[0]);
    }
}

test "a scalar binding converts independently of the arithmetic input mode" {
    const entry = script(&.{
        .{ .op = .load_global, .mode = .tagged, .dst = 0, .address = .{ .bind = .to_number } },
        .{ .op = .add, .mode = .number_int, .dst = 1, .address = .{ .left = .local, .right = .constant, .bind = .to_length } },
        .{ .op = .load_local, .mode = .tagged, .dst = 2, .address = .{ .bind = .to_angle } },
        .{ .op = .store_global, .mode = .tagged, .a = 1, .b = 1 },
        .{ .op = .store_global, .mode = .tagged, .a = 2, .b = 2 },
        halt,
    }, &.{ 0, 2, 6, 8, 9, 10 }, 11, &.{ .number, .length, .angle }, 3);
    var program = try testing.registerProgram(&.{entry}, &.{.{ .int = 2 }}, &.{ "n", "d", "theta" }, &.{ .int, .length, .angle });
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    vm.globals[0] = .{ .int = 5 };
    vm.initialized[0] = true;
    _ = try vm.execute(&.{});
    try t.expectEqual(11, vm.steps);
    try t.expectEqual(bc.types.units.fromPoints(7), vm.globals[1].quantity);
    try t.expectEqual(5, vm.globals[2].quantity.value);
    try t.expect(vm.globals[2].quantity.dimension.eql(.rotation));
}

test "subtraction reads a direct left source before overwriting the right register" {
    const entry = script(&.{
        .{ .op = .constant, .mode = .tagged },
        .{ .op = .subtract, .mode = .int, .a = 1, .address = .{ .left = .constant } },
        .{ .op = .store_global, .mode = .tagged },
        halt,
    }, &.{ 0, 1, 3, 4 }, 5, &.{}, 1);
    var program = try testing.registerProgram(&.{entry}, &.{ .{ .int = 3 }, .{ .int = 10 } }, &.{"x"}, &.{.int});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try t.expectEqual(7, vm.globals[0].int);
}

test "coincident advance targets can correspond to different successful charges" {
    const entry = script(&.{
        .{ .op = .constant, .mode = .tagged, .dst = 3 },
        .{ .op = .constant, .mode = .tagged, .dst = 4, .a = 1 },
        .{ .op = .constant, .mode = .tagged, .dst = 5 },
        .{ .op = .iterate_test, .mode = .tagged, .dst = 3, .a = 5 },
        .{ .op = .iterate_advance, .mode = .tagged, .dst = 3, .a = 5 },
        halt,
    }, &.{}, 6, &.{ .int, .int, .int }, 6);
    const cost = entry.code[4].cost(4, 5).?;
    for (1..14) |steps| try t.expectEqual(steps == 5 or steps == 12, cost.accepts(steps));
    for ([_]i64{ 1, 2 }, [_]u64{ 5, 12 }) |stop, charge| {
        var program = try testing.registerProgram(&.{entry}, &.{ .{ .int = 1 }, .{ .int = stop } }, &.{}, &.{});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(3 + 8 + charge + 1, vm.steps);
    }
}

test "writable input checks reject local staging even when the result window is empty" {
    for ([_]I{
        .{ .op = .list_append_items, .mode = .tagged, .a = 1, .b = 7 },
        .{ .op = .bind_arguments, .mode = .tagged },
    }) |ins| {
        var entry = script(&.{ ins, halt }, &.{}, 2, &.{ .list, .int }, 2);
        entry.locations = .{ .wide = &.{ .{ .span = .{ .start = 4, .end = 10 } }, .{} } };
        var program = try testing.registerProgram(&.{entry}, &.{}, &.{}, &.{});
        defer program.deinit();
        try t.expectError(error.InvalidRegister, entry.validateOperands(&program, 0));
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("invalid bytecode register index", vm.failure.?.text());
        try t.expectEqual(@as(usize, if (ins.op == .list_append_items) 7 else 4), vm.failure.?.diagnostic.span.start);
        try t.expectEqual(1, vm.steps);
    }
}

test "equality charges its pair at the comparison before a followed branch" {
    const entry = script(&.{
        .{ .op = .equal, .mode = .int, .b = 1, .address = .{ .left = .constant, .right = .constant }, .follow = .branch },
        .{ .op = .jump_if_false, .mode = .tagged, .a = 3 },
        .{ .op = .constant, .mode = .tagged, .a = 10 },
        halt,
    }, &.{ 0, 3, 4, 5 }, 6, &.{}, 1);
    var program = try testing.registerProgram(&.{entry}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{}, &.{});
    defer program.deinit();
    for ([_]usize{ 0, 1, 2, 2, 3, 5 }, 0..) |site, limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(2 * site, vm.failure.?.diagnostic.span.start);
        try t.expectEqual(limit, vm.steps);
    }
}

test "invalid addresses and incomplete logical maps cannot execute" {
    const ins: I = .{ .op = .constant, .mode = .tagged, .address = .{ .bind = .tagged } };
    for ([_]bc.Function{
        script(&.{ ins, halt }, &.{}, 3, &.{.int}, 1),
        script(&.{ ins, halt }, &.{ 0, 1 }, 3, &.{.int}, 1),
        script(&.{ ins, halt }, &.{ 0, 2 }, 2, &.{.int}, 1),
        script(&.{.{ .op = .halt, .mode = .tagged, .address = .{ .left = .local } }}, &.{0}, 2, &.{}, 0),
        script(&.{.{ .op = .halt, .mode = .tagged, .address = .{ .transfer = true } }}, &.{}, 1, &.{}, 0),
    }) |entry| {
        var program = try testing.registerProgram(&.{entry}, &.{.{ .int = 1 }}, &.{}, &.{});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("invalid bytecode instruction addressing", vm.failure.?.text());
        try t.expectEqual(0, vm.steps);
    }
}

test "callee failure reports the exact event and the caller's physical continuation" {
    const caller = script(&.{
        .{ .op = .constant, .mode = .tagged, .address = .{ .bind = .tagged } },
        .{ .op = .call, .mode = .tagged, .a = 1, .dst = 1 },
        halt,
    }, &.{ 0, 2, 3 }, 4, &.{.int}, 2);
    var callee = script(&.{
        .{ .op = .add, .mode = .int, .b = 1, .address = .{ .left = .constant, .right = .constant, .bind = .tagged } },
        .{ .op = .return_value, .mode = .tagged },
    }, &.{ 0, 4 }, 5, &.{.int}, 1);
    callee.name = "inner";
    callee.result = .int;
    var program = try testing.registerProgram(&.{ caller, callee }, &.{ .{ .int = 1 }, .{ .int = std.math.maxInt(i64) } }, &.{}, &.{});
    defer program.deinit();
    for (3..8) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(@min(6, limit), vm.steps);
        const trace = vm.failure.?.trace;
        try t.expectEqual(2, trace.len);
        try t.expectEqualStrings("inner", trace[0].function);
        const event: usize = @min(2, limit - 3);
        try t.expectEqual(2 * event, trace[0].span.start);
        try t.expectEqualStrings("script", trace[1].function);
        try t.expectEqual(4, trace[1].span.start);
        if (limit >= 6) try t.expectEqualStrings("integer overflow", vm.failure.?.text());
    }
}

test "task entry on direct operands cannot pay only for physical instructions" {
    const Hook = struct {
        charge: u64,

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            vm.steps += self.charge;
            vm.frames.items[0].ip = region.end;
            return true;
        }
    };
    const entry = script(&.{
        .{ .op = .subtract, .mode = .int, .address = .{ .left = .constant, .right = .constant } },
        .{ .op = .store_global, .mode = .tagged },
        halt,
    }, &.{ 0, 3, 4 }, 5, &.{}, 1);
    var program = try testing.registerProgram(&.{entry}, &.{.{ .int = 1 }}, &.{"x"}, &.{.int});
    defer program.deinit();
    program.task_regions = &.{.{ .function = 0, .start = 0, .end = 2, .tasks = &.{} }};
    for (2..5) |paid| {
        var hook: Hook = .{ .charge = paid };
        var vm = try Machine.init(t.allocator, &program, .{ .tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } } }, .{});
        defer vm.deinit();
        if (paid == 4) {
            _ = try vm.execute(&.{});
            try t.expectEqual(5, vm.steps);
            try t.expect(!vm.initialized[0]);
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqualStrings("invalid task continuation", vm.failure.?.text());
            try t.expectEqual(0, vm.steps);
        }
    }
}

test "compiled direct globals keep subtraction order and non-finite diagnostics" {
    const compiler = @import("../../compiler.zig");
    const source = "param x: float = 11.0\nparam y: float = 3.0\nresult := x - y";
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, source, "diff.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        const f = &program.functions[program.entry];
        const ins = f.code[0];
        try t.expectEqual(.subtract, ins.op);
        try t.expectEqual(.global, ins.address.left);
        try t.expectEqual(.global, ins.address.right);
        for ([_]f64{ 3, std.math.inf(f64), std.math.nan(f64) }) |y| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            try vm.prepareParameters(&.{});
            vm.globals[ins.b] = .{ .number = y };
            if (std.math.isFinite(y)) {
                _ = try vm.execute(&.{});
                try t.expectEqual(8.0, vm.getGlobal("result").?.number);
            } else {
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                const span = vm.failure.?.diagnostic.span;
                try t.expectEqualStrings("x - y", source[span.start..span.end]);
                try t.expectEqual(3, vm.steps);
            }
        }
    }
}

test "compiled affine and Horner assignments reuse one slot and preserve every paid site" {
    const compiler = @import("../../compiler.zig");
    const affine =
        \\param n: float = 1.5
        \\fn affine(x: float, y: float, a: float) -> float
        \\    z := 0.0
        \\    z = x * y + a
        \\    return z
        \\end
        \\result := affine(n, n, n)
    ;
    const horner =
        \\param n: float = 1.5
        \\fn horner(x: float) -> float
        \\    y := 0.0
        \\    y = ((2.0 * x - 3.0) * x + 4.0) * x - 1.0
        \\    return y
        \\end
        \\result := horner(n)
    ;
    const Case = struct { source: []const u8, ops: []const bc.Op, sites: []const [2]usize, first: usize, steps: u64, result: f64 };
    for ([_]Case{
        .{
            .source = affine,
            .ops = &.{ .multiply, .add },
            .first = 6,
            .steps = 16,
            .result = 3.75,
            .sites = &.{ .{ 91, 92 }, .{ 95, 96 }, .{ 91, 96 }, .{ 99, 100 }, .{ 91, 100 }, .{ 87, 100 } },
        },
        .{
            .source = horner,
            .ops = &.{ .multiply, .subtract, .multiply, .add, .multiply, .subtract },
            .first = 4,
            .steps = 22,
            .result = 5,
            .sites = &.{
                .{ 73, 76 },  .{ 79, 80 },   .{ 73, 80 },  .{ 83, 86 },  .{ 73, 86 },
                .{ 90, 91 },  .{ 72, 91 },   .{ 94, 97 },  .{ 72, 97 },  .{ 101, 102 },
                .{ 71, 102 }, .{ 105, 108 }, .{ 71, 108 }, .{ 67, 108 },
            },
        },
    }) |case| for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, case.source, "shape.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        const f = &program.functions[1];
        const tmp = f.local_types.len;
        try t.expectEqual(tmp + 1, f.frame_len);
        var emitted: usize = 0;
        var events: u32 = 0;
        for (f.code, 0..) |ins, pc| {
            const site = f.location(pc);
            if (std.mem.countScalar(u8, case.source[0..site.span.start], '\n') != 3) continue;
            try t.expect(emitted < case.ops.len);
            try t.expectEqual(case.ops[emitted], ins.op);
            try t.expect(ins.mode.inputs() != null);
            if (emitted != 0) try t.expect(ins.address.left == .register and ins.a == tmp);
            const last = emitted + 1 == case.ops.len;
            try t.expectEqual(if (last) tmp - 1 else tmp, ins.dst);
            try t.expectEqual(if (last) I.Bind.tagged else I.Bind.none, ins.address.bind);
            events += ins.address.steps();
            emitted += 1;
        }
        try t.expectEqual(case.ops.len, emitted);
        try t.expectEqual(case.sites.len, events);
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(case.steps, vm.steps);
        try t.expectEqual(case.result, vm.getGlobal("result").?.number);
        for (case.sites, case.first..) |span, limit| {
            var short = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer short.deinit();
            try t.expectError(error.RuntimeFailed, short.execute(&.{}));
            try t.expectEqual(limit, short.steps);
            try t.expectEqualDeep(bc.Span{ .start = span[0], .end = span[1] }, short.failure.?.diagnostic.span);
        }
    };
}
