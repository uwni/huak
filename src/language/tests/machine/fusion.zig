//! Dispatch combinations are valid at every entry and budget prefix.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;

test "dimension hints address large functions and never borrow a different operation's plan" {
    const compiler = @import("../../compiler.zig");
    const count = I.Hints.overflow + 2;
    var source = std.Io.Writer.Allocating.init(t.allocator);
    defer source.deinit();
    try source.writer.writeAll("param x:length=2mm; y:=x*x; ");
    for (1..count) |_| try source.writer.writeAll("y=x*x; ");
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var p = try compiler.compile(t.allocator, source.written(), "units.huak", .{ .optimize = optimize }, &diagnostic);
        defer p.deinit();
        var f = p.functions[p.entry];
        try t.expectEqual(count, f.unit_plans.len);
        for (f.unit_plans, 1..) |plan, i| {
            try t.expectEqual(@min(i, I.Hints.overflow), f.code[plan.pc].hints.unit);
            try t.expectEqual(plan, f.unitPlan(plan.pc).?);
        }
        const code = try t.allocator.dupe(I, f.code);
        defer t.allocator.free(code);
        f.code = code;
        const pc = f.unit_plans[0].pc;
        code[pc].hints.unit = 2;
        try t.expect(f.unitPlan(pc) == null);
        f.unit_plans = f.unit_plans[0..1];
        try t.expect(f.unitPlan(pc) == null);
        try t.expect(f.unitPlan(code.len) == null);
        var vm = try Machine.init(t.allocator, &p, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(2, vm.getGlobal("y").?.quantity.dimension.length);
    }
}

fn script(code: []const I) bc.Function {
    return .{
        .name = "script",
        .parameters = &.{},
        .local_types = &.{ .int, .int },
        .frame_len = 4,
        .result = .unit,
        .code = code,
    };
}

const check: I = .{ .op = .load_local, .mode = .tagged };
const halt: I = .{ .op = .halt, .mode = .tagged };
const init_local = [_]I{
    .{ .op = .constant, .mode = .tagged, .dst = 2 },
    .{ .op = .store_local, .mode = .tagged, .b = 2 },
};

test "local read prefixes preserve every write and malformed operand at a branch target" {
    for ([_]struct { ins: I, message: []const u8 }{
        .{ .ins = .{ .op = .load_local, .mode = .tagged, .a = 1, .dst = 1 }, .message = "local variable is used before initialization" },
        .{ .ins = .{ .op = .load_local, .mode = .tagged, .a = 2, .dst = 2 }, .message = "invalid bytecode local index" },
        .{ .ins = .{ .op = .load_local, .mode = .tagged, .dst = 1 }, .message = "invalid bytecode register index" },
        .{ .ins = .{ .op = .load_local, .mode = .int }, .message = "invalid bytecode instruction mode or operands" },
        .{ .ins = .{ .op = .load_local, .mode = .dead }, .message = "invalid bytecode instruction mode or operands" },
    }) |case| {
        const code = init_local ++ [_]I{
            .{ .op = .jump, .mode = .tagged, .a = 4 },
            .{ .op = .load_local, .mode = .tagged, .a = 1, .dst = 1 },
            check,
            .{ .op = .load_local, .mode = .tagged, .dst = 3 },
            check,
            case.ins,
            halt,
        };
        var entry = script(&code);
        var sites: [code.len]bc.Location = undefined;
        for (&sites, 0..) |*site, pc| site.* = .{ .span = .{ .start = pc, .end = pc + 1 } };
        entry.locations = .{ .wide = &sites };
        var program = try testing.registerProgram(&.{entry}, &.{.{ .int = 7 }}, &.{}, &.{});
        defer program.deinit();
        for (3..9) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            const pc = @min(limit + 1, 7);
            try t.expectEqual(pc, vm.cursor.instruction.ip);
            try t.expectEqual(@min(7, limit), vm.steps);
            try t.expectEqual(@min(8, limit + 1), vm.frames.items[0].ip);
            try t.expectEqual(sites[pc].span, vm.failure.?.diagnostic.span);
            try t.expectEqual(limit >= 5, vm.registers.status.items[3] == .value);
            if (limit >= 5) try t.expectEqual(7, vm.registers.values.items[3].int);
            if (limit >= 7) try t.expectEqualStrings(case.message, vm.failure.?.text());
        }
    }
}

test "the next task is offered before reading its locals" {
    const Hook = struct {
        offered: bool = false,

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (region.start != 3 or vm.steps != 3 or vm.cursor.instruction.ip != 3 or vm.registers.status.items[3] != .empty)
                return error.RuntimeFailed;
            self.offered = true;
            return false;
        }
    };
    const code = init_local ++ [_]I{
        check,
        .{ .op = .load_local, .mode = .tagged, .dst = 3 },
        check,
        .{ .op = .add, .mode = .int, .a = 3, .b = 0, .dst = 2 },
        .{ .op = .store_global, .mode = .tagged, .b = 2 },
        halt,
    };
    var program = try testing.registerProgram(&.{script(&code)}, &.{.{ .int = 7 }}, &.{"sum"}, &.{.int});
    defer program.deinit();
    program.task_regions = &.{.{ .function = 0, .start = 3, .end = 7, .tasks = &.{} }};
    var hook: Hook = .{};
    var vm = try Machine.init(t.allocator, &program, .{ .tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } } }, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try t.expect(hook.offered);
    try t.expectEqual(8, vm.steps);
    try t.expectEqual(14, vm.getGlobalAt(0).?.int);
}

test "paired local, global and constant reads preserve the second operand failure" {
    for ([_]struct { ins: I, message: []const u8 }{
        .{ .ins = .{ .op = .constant, .mode = .tagged, .dst = 3, .a = 2 }, .message = "invalid bytecode constant index" },
        .{ .ins = .{ .op = .constant, .mode = .tagged, .dst = 3, .a = 1 }, .message = "arithmetic produced a non-finite value" },
        .{ .ins = .{ .op = .load_global, .mode = .tagged, .dst = 3 }, .message = "variable 'unset' is used before initialization" },
        .{ .ins = .{ .op = .load_global, .mode = .tagged, .a = 1, .dst = 3 }, .message = "invalid bytecode global index" },
    }) |case| {
        const code = init_local ++ [_]I{ check, case.ins, halt };
        var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 7 }, .{ .number = std.math.nan(f64) } }, &.{"unset"}, &.{.number});
        defer program.deinit();
        for (3..6) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(3, vm.cursor.instruction.ip);
            try t.expectEqual(@min(limit, 4), vm.steps);
            try t.expectEqual(@min(limit, 4), vm.frames.items[0].ip);
            try t.expectEqual(.empty, vm.registers.status.items[3]);
            try t.expectEqualStrings(if (limit == 3) "instruction limit (3) exceeded" else case.message, vm.failure.?.text());
        }
    }
}

test "scalar store fusion charges each PC, keeps paid writes and rechecks stale hints" {
    for ([_]struct { store: I, result: ?i64 = null, message: []const u8 }{
        .{ .store = .{ .op = .store_local, .mode = .tagged, .a = 1, .b = 3 }, .result = 14, .message = "invalid bytecode constant index" },
        .{ .store = .{ .op = .store_local, .mode = .tagged, .a = 1, .b = 2 }, .result = 7, .message = "invalid bytecode constant index" },
        .{ .store = .{ .op = .store_local, .mode = .tagged, .a = 2, .b = 3 }, .message = "invalid bytecode local index" },
        .{ .store = .{ .op = .store_local, .mode = .tagged, .a = 1, .b = 4 }, .message = "invalid bytecode register index" },
        .{ .store = .{ .op = .store_local, .mode = .to_number, .a = 1, .b = 3 }, .message = "invalid bytecode numeric conversion" },
        .{ .store = .{ .op = .store_local, .mode = .int, .a = 1, .b = 3 }, .message = "invalid bytecode instruction mode or operands" },
    }) |case| {
        for (std.enums.values(I.Follow)) |hint| {
            const code = init_local ++ [_]I{
                .{ .op = .add, .mode = .int, .a = 2, .b = 2, .dst = 3, .hints = .{ .follow = hint } },
                case.store,
                .{ .op = .constant, .mode = .tagged, .a = 5 },
            };
            var program = try testing.registerProgram(&.{script(&code)}, &.{.{ .int = 7 }}, &.{}, &.{});
            defer program.deinit();
            // The final budget covers the entire five-PC span.
            for ([_]usize{ 2, 3, 4, 5, 25 }) |limit| {
                var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
                defer vm.deinit();
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                const pc: usize = if (case.result != null) 4 else 3;
                try t.expectEqual(@min(limit, pc), vm.cursor.instruction.ip);
                try t.expectEqual(@min(limit, pc + 1), vm.steps);
                try t.expectEqual(vm.steps, vm.frames.items[0].ip);
                try t.expectEqual(limit >= 3, vm.registers.status.items[3] == .value);
                if (limit >= 3) try t.expectEqual(14, vm.registers.values.items[3].int);
                const written = limit >= 4 and case.result != null;
                try t.expectEqual(written, vm.registers.status.items[1] == .value);
                if (written) try t.expectEqual(case.result.?, vm.registers.values.items[1].int);
                if (limit > pc) try t.expectEqualStrings(case.message, vm.failure.?.text());
            }
        }
    }
}

test "direct stores and branches match every expanded prefix and preserve short circuit joins" {
    const source =
        \\fn check_sum(a:int, b:int) -> int
        \\    sum := a + b
        \\    same := sum == a
        \\    if same and sum / 0 > 1 then return b end
        \\    if sum < a then return a end
        \\    if [sum] != [a] then return sum end
        \\    return b
        \\end
        \\result := check_sum(3,4)
    ;
    const compiler = @import("../../compiler.zig");
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, source, "sum.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        const functions = try t.allocator.dupe(bc.Function, program.functions);
        defer t.allocator.free(functions);
        const f = &functions[1];
        var pairs: usize = 0;
        var branches: usize = 0;
        for (f.code, 0..) |ins, pc| {
            if (ins.address.bind == .branch) {
                try t.expectEqual(if (ins.op == .less) I.Mode.int else I.Mode.tagged, ins.mode);
                try t.expectEqual(ins.dst, ins.event(ins.address.steps() - 1).?.a);
                branches += 1;
            } else if (ins.op == .greater) {
                try t.expectEqual(.jump_if_false, f.code[pc + 1].op);
            } else if (ins.address.bind.mode() != null) {
                try t.expect(ins.op == .add or ins.op == .equal);
                try t.expectEqual(.tagged, ins.address.bind);
                try t.expectEqual(2 + pairs, ins.dst);
                pairs += 1;
            }
        }
        try t.expectEqual(2, pairs);
        try t.expectEqual(2, branches);
        f.* = try testing.taggedReference(f);
        defer t.allocator.free(f.code);
        var plain = program;
        plain.functions = functions;
        for (0..64) |limit| {
            var a = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer a.deinit();
            var b = try Machine.init(t.allocator, &plain, .{}, .{ .instructions = limit });
            defer b.deinit();
            if (a.execute(&.{})) |_| {
                _ = try b.execute(&.{});
                try t.expectEqual(7, a.getGlobal("result").?.int);
                try t.expectEqualDeep(b.globals, a.globals);
                try t.expectEqual(b.steps, a.steps);
                break;
            } else |err| try t.expectEqual(error.RuntimeFailed, err);
            try t.expectError(error.RuntimeFailed, b.execute(&.{}));
            try t.expectEqualDeep(b.cursor.location(&plain), a.cursor.location(&program));
            try t.expectEqualDeep(b.failure.?.trace, a.failure.?.trace);
            try t.expectEqualStrings(b.failure.?.text(), a.failure.?.text());
            for (a.frames.items, b.frames.items) |af, bf| {
                const n = program.functions[af.function].local_types.len;
                try t.expectEqualDeep(b.registers.status.items[bf.base..][0..n], a.registers.status.items[af.base..][0..n]);
            }
            try t.expectEqual(b.steps, a.steps);
        } else return error.NoSuccessfulPrefix;
    }
}

test "a task offer between scalar and store precedes that store and its budget check" {
    const Hook = struct {
        offered: bool = false,

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (region.start != 3 or vm.steps != 3 or vm.cursor.instruction.ip != 3 or
                vm.registers.status.items[1] != .empty or vm.registers.status.items[3] != .value or
                vm.registers.values.items[3].int != 14) return error.RuntimeFailed;
            self.offered = true;
            return false;
        }
    };
    const code = init_local ++ [_]I{
        .{ .op = .add, .mode = .int, .a = 2, .b = 2, .dst = 3, .hints = .{ .follow = .bind } },
        .{ .op = .store_local, .mode = .tagged, .a = 1, .b = 3 },
        halt,
    };
    var program = try testing.registerProgram(&.{script(&code)}, &.{.{ .int = 7 }}, &.{}, &.{});
    defer program.deinit();
    program.task_regions = &.{.{ .function = 0, .start = 3, .end = 4, .tasks = &.{} }};
    for (3..5) |limit| {
        var hook: Hook = .{};
        var vm = try Machine.init(t.allocator, &program, .{ .tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } } }, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expect(hook.offered);
        try t.expectEqual(limit, vm.cursor.instruction.ip);
        try t.expectEqual(limit, vm.steps);
        try t.expectEqual(limit == 4, vm.registers.status.items[1] == .value);
    }
}

test "a direct false target is checked only after the jump event and only if taken" {
    const bad = std.math.maxInt(u32);
    for ([_]I.Mode{ .tagged, .int }) |mode| for ([_]I.Op{ .equal, .not_equal }) |op| {
        const code = init_local ++ [_]I{
            .{ .op = op, .mode = mode, .dst = bad, .a = 2, .b = 0, .address = .{ .bind = .branch } },
            halt,
        };
        var entry = script(&code);
        entry.extra_pcs = &.{2};
        entry.locations = .{ .wide = &.{ .{}, .{}, .{ .module = 2 }, .{ .module = 3 }, .{} } };
        var program = try testing.registerProgram(&.{entry}, &.{.{ .int = 7 }}, &.{}, &.{});
        defer program.deinit();
        try t.expectError(error.InvalidTarget, entry.validateOperands(&program, 2));
        for (3..7) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            if (op == .equal and limit == 6) {
                _ = try vm.execute(&.{});
                try t.expectEqual(limit, vm.steps);
                continue;
            }
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(@min(limit, 5), vm.steps);
            try t.expectEqual(7, vm.registers.values.items[0].int);
            try t.expectEqual(7, vm.registers.values.items[2].int);
            if (op == .not_equal and limit >= 5) {
                try t.expectEqualStrings("invalid bytecode jump destination", vm.failure.?.text());
            } else try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
            if (op == .not_equal or limit < 5) try t.expectEqual(if (limit < 4) @as(u32, 2) else 3, vm.failure.?.trace[0].module);
        }
    };
}

test "repeated powers preserve input bits, output registers, changed exponents and arithmetic failures" {
    const power: I = .{ .op = .power, .mode = .number, .a = 2, .b = 3, .dst = 4 };
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 2 },
        .{ .op = .constant, .mode = .tagged, .dst = 3, .a = 1 },
        power,
        .{ .op = .store_global, .mode = .tagged, .b = 4 },
        .{ .op = .power, .mode = .number, .a = 2, .b = 3, .dst = 5 },
        .{ .op = .constant, .mode = .tagged, .dst = 2, .a = 2 },
        power,
        .{ .op = .store_global, .mode = .tagged, .b = 4, .a = 1 },
        .{ .op = .constant, .mode = .tagged, .dst = 3, .a = 3 },
        power,
        .{ .op = .constant, .mode = .tagged, .dst = 3, .a = 4 },
        power,
        halt,
    };
    var entry = script(&code);
    entry.frame_len = 6;
    var program = try testing.registerProgram(&.{entry}, &.{
        .{ .number = 0.0 }, .{ .number = 3.0 }, .{ .number = -0.0 }, .{ .number = 0.0 }, .{ .number = -1.0 },
    }, &.{ "a", "b" }, &.{ .number, .number });
    defer program.deinit();
    for (2..14) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(@min(limit, 11), vm.cursor.instruction.ip);
        try t.expectEqual(@min(limit, 12), vm.steps);
        try t.expectEqual(limit >= 5, vm.registers.status.items[5] == .value);
        if (limit >= 4) try t.expect(!std.math.signbit(vm.getGlobalAt(0).?.number));
        if (limit >= 5) try t.expect(!std.math.signbit(vm.registers.values.items[5].number));
        if (limit >= 8) try t.expect(std.math.signbit(vm.getGlobalAt(1).?.number));
        if (limit >= 10) try t.expectEqual(1.0, vm.registers.values.items[4].number);
        if (limit >= 12) try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
    }
}
