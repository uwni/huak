//! Loop control and fused successors, including explicit register code.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;

fn compile(input: []const u8, optimize: bool) !bc.Program {
    var diagnostic: ?compiler.Diagnostic = null;
    return compiler.compile(t.allocator, input, "iteration.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
        if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
        return err;
    };
}

test "nested loops and comprehensions share the first binding and bypass the test on every back edge" {
    const source =
        \\param n:int=4
        \\values:=[0,1,2]
        \\result:=0
        \\for i in 1:n do
        \\  for v in values do
        \\    if v==1 then continue end
        \\    if i>2 then break end
        \\    values[2]=i+3
        \\    result=result+v
        \\    v=99
        \\  end
        \\  i=100
        \\end
        \\collected:=[x+y for x in 3:-1:1 for y in values if x!=y]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(source, optimize);
        defer program.deinit();
        const f = program.functions[program.entry];
        var entries: usize = 0;
        var edges: usize = 0;
        var branches: usize = 0;
        for (f.code, 0..) |ins, pc| switch (ins.op) {
            .iterate_test => {
                entries += 1;
                try t.expectEqual(.iterate_init, f.code[pc - 1].op);
                try t.expectEqual(.pop, f.code[ins.a].op);
                try t.expectEqual(.bind, ins.hints.follow);
                try t.expectEqual(.store_local, f.code[pc + 1].op);
                try t.expect(ins.iterator().fits(f.local_types.len));
                for (f.code) |other| if (other.op == .load_local or other.op == .store_local) {
                    try t.expect(other.a < ins.b or other.a >= ins.b + 3);
                };
            },
            .iterate_advance => {
                edges += 1;
                try t.expectEqual(.bind, ins.hints.follow);
                try t.expectEqual(.store_local, f.code[ins.a].op);
                const head = f.code[ins.a - 1];
                try t.expectEqual(.iterate_test, head.op);
                try t.expectEqual(head.b, ins.b);
                try t.expectEqual(head.dst, ins.dst);
                try t.expectEqual(head.a, pc + 1);
            },
            .jump_if_false => return error.UnmergedComparison,
            else => if (ins.address.bind == .branch) {
                try t.expectEqual(.jump_if_false, ins.event(ins.address.steps() - 1).?.op);
                try t.expectEqual(0, (try f.validateOperands(&program, pc)).writes.len);
                branches += 1;
            },
        };
        try t.expectEqual(4, entries);
        try t.expectEqual(entries, edges);
        try t.expectEqual(3, branches);
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(9, vm.getGlobal("result").?.int);
        const collected = vm.getGlobal("collected").?.list;
        const expected = [_]i64{ 3, 4, 8, 2, 3, 7, 1, 6 };
        try t.expectEqual(expected.len, collected.len());
        for (expected, 0..) |value, i| try t.expectEqual(value, collected.get(i).int);
    }
}

test "one dynamic range switches direction and representation across calls and defaults" {
    const source =
        \\fn collect(a:any,b:any,s:any)->list [x for x in a:s:b] end
        \\fn last(items:list=[i for i in 1:4])->any
        \\  for i in items do if i>2 then return i end end
        \\  return 0
        \\end
        \\a:=collect(9007199254740995,9007199254740993,-1)
        \\b:=collect(0,1,0.5)
        \\c:=collect(1rad,0rad,-0.5rad)
        \\d:=collect(0,2mm,1mm)
        \\e:=collect(1e308,1.7e308,1e308)
        \\f:=collect(-1e30,-1e30,-0.5)
        \\g:=collect(1.0,0.0,1)
        \\h:=last()
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(source, optimize);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g" }, [_]usize{ 3, 3, 3, 3, 1, 1, 0 }) |name, count|
            try t.expectEqual(count, vm.getGlobal(name).?.list.len());
        for (0..3) |i| {
            try t.expectEqual(9007199254740995 - @as(i64, @intCast(i)), vm.getGlobal("a").?.list.get(i).int);
            const x: f64 = @floatFromInt(i);
            try t.expectEqual(x * 0.5, vm.getGlobal("b").?.list.get(i).number);
            try t.expectEqual(try bc.types.units.applyUnit(1 - x * 0.5, .rad), vm.getGlobal("c").?.list.get(i).quantity);
            try t.expectEqual(try bc.types.units.applyUnit(x, .mm), vm.getGlobal("d").?.list.get(i).quantity);
        }
        try t.expectEqual(3, vm.getGlobal("h").?.int);
    }
}

test "list mutation and stalled ranges fail on the fourth logical step of advance" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "xs:=[1]; alias:=xs; for x in xs do alias+=x end", .message = "collection structure changed during iteration" },
        .{ .input = "xs:=[1]; alias:=xs; ys:=[block alias+=x; x end for x in xs]", .message = "collection structure changed during iteration" },
        .{ .input = "xs:=[]; for x in 1e30:1.0:2e30 do xs+=x end", .message = "range step is too small to advance the current value" },
        .{ .input = "xs:=[]; for x in 2e30mm:-1mm:1e30mm do xs+=x end", .message = "range step is too small to advance the current value" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |optimize| {
        var program = try compile(case.input, optimize);
        defer program.deinit();
        const f = program.functions[program.entry];
        const advance = for (f.code, 0..) |ins, pc| {
            if (ins.op == .iterate_advance) break pc;
        } else return error.NoAdvance;
        // Entry charges eight logical PCs. All other preceding operations
        // in these straight-line prefixes cost one step.
        const failure = f.firstStep(advance) + 7 + 4;
        for (failure - 4..failure + 2) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(@min(failure, limit), vm.steps);
            try t.expectEqual(advance, vm.cursor.instruction.ip);
            if (limit < failure) {
                try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
            } else try t.expectEqualStrings(case.message, vm.failure.?.text());
            try t.expectEqual(@as(usize, if (vm.getGlobal("alias") != null) 2 else 1), vm.getGlobal("xs").?.list.len());
        }
    };
}

const one: I = .{ .op = .constant, .mode = .tagged, .dst = 4 };
const two: I = .{ .op = .constant, .mode = .tagged, .dst = 5, .a = 1 };
const stride: I = .{ .op = .constant, .mode = .tagged, .dst = 6 };
const entry: I = .{ .op = .iterate_test, .mode = .tagged, .dst = 4, .a = 6, .hints = .{ .follow = .bind } };
const bind: I = .{ .op = .store_local, .mode = .tagged, .a = 3, .b = 4 };
const back: I = .{ .op = .iterate_advance, .mode = .tagged, .a = 4, .dst = 4, .hints = .{ .follow = .bind } };
const discard: I = .{ .op = .pop, .mode = .tagged, .b = 4 };
const halt: I = .{ .op = .halt, .mode = .tagged };

fn script(code: []const I) bc.Function {
    return .{ .name = "script", .code = code, .parameters = &.{}, .local_types = &.{ .any, .any, .any, .any }, .result = .unit, .frame_len = 7 };
}

test "every iterator budget prefix commits exactly the paid private stores and user bindings" {
    const code = [_]I{ one, two, stride, entry, bind, back, discard, halt };
    var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{}, &.{});
    defer program.deinit();
    // Three producers, eight logical entry steps, first binding, twelve
    // continuing steps, second binding, five exit steps, pop and halt.
    const pcs = [_]u8{ 0, 1, 2 } ++ @as([8]u8, @splat(3)) ++ [_]u8{4} ++
        @as([12]u8, @splat(5)) ++ [_]u8{4} ++ @as([5]u8, @splat(5)) ++ [_]u8{ 6, 7 };
    for (pcs, 0..) |pc, limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(limit, vm.steps);
        try t.expectEqual(pc, vm.cursor.instruction.ip);
        const status = vm.registers.status.items;
        const slots = vm.registers.values.items;
        for ([_]usize{ 6, 5, 4, 12 }, 0..) |first, i| try t.expectEqual(limit < first, status[i] == .empty);
        if (limit >= 6) try t.expectEqual(@as(i64, if (limit < 18) 1 else 2), slots[0].int);
        if (limit >= 12) try t.expectEqual(@as(i64, if (limit < 25) 1 else 2), slots[3].int);
    }
    var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = pcs.len });
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try t.expectEqual(pcs.len, vm.steps);
}

test "empty loops leave no readable private locals on the exit edge" {
    for ([_]bool{ false, true }) |list| for (0..3) |slot| {
        var code = [_]I{ one, two, stride, entry, bind, back, discard, halt };
        if (list) {
            code[1] = .{ .op = .make_list, .mode = .tagged, .dst = 4, .b = 4 };
            code[2] = .{ .op = .iterate_init, .mode = .tagged, .dst = 4, .a = 1, .b = 4 };
        }
        code[6] = .{ .op = .load_local, .mode = .tagged, .a = @intCast(slot), .dst = 4 };
        var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 2 }, .{ .int = 1 } }, &.{}, &.{});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(6, vm.cursor.instruction.ip);
        try t.expectEqualStrings("local variable is used before initialization", vm.failure.?.text());
    };
}

test "entry does not inspect an uninitialized operand before its store is charged" {
    for (0..3) |missing| {
        var code = [_]I{ one, two, stride, entry, halt };
        code[missing] = code[(missing + 1) % 3];
        var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{}, &.{});
        defer program.deinit();
        // Three producers, then the step, stop and current stores, in that order.
        const failure = 6 - missing;
        for (3..failure + 1) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(limit, vm.steps);
            try t.expectEqual(3, vm.cursor.instruction.ip);
            if (limit < failure) {
                try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
            } else try t.expectEqualStrings("register is used before initialization", vm.failure.?.text());
            for (vm.registers.status.items[0..3], 0..) |state, i|
                try t.expectEqual(i > missing and limit >= 6 - i, state == .value);
        }
    }
}

test "overwriting an iterator slot fails at that slot's next logical read" {
    for (0..3) |slot| {
        var code = [_]I{ one, two, stride, entry, bind, back, discard, halt };
        code[4].a = @intCast(slot); // Even a same-tag store invalidates the shape.
        var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{}, &.{});
        defer program.deinit();
        const failure = 13 + slot;
        for (12..failure + 1) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(limit, vm.steps);
            try t.expectEqual(5, vm.cursor.instruction.ip);
            if (limit < failure) {
                try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
            } else try t.expectEqualStrings("invalid iterator state", vm.failure.?.text());
        }
    }
}

test "overlapping states and jumps around setup cannot forge a typed iterator" {
    for (0..4) |change| {
        var code = [_]I{ one, two, stride, entry, bind, back, discard, halt };
        switch (change) {
            0 => code[4] = .{ .op = .iterate_test, .mode = .tagged, .b = 1, .dst = 4, .a = 6 },
            1 => code[3] = .{ .op = .jump, .mode = .tagged, .a = 5 },
            2 => code[5].b = std.math.maxInt(u32),
            3 => code[5].dst = 1,
            else => unreachable,
        }
        var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{}, &.{});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = 100 });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(5, vm.cursor.instruction.ip);
        try t.expectEqualStrings(if (change >= 2) "invalid bytecode register index" else "invalid iterator state", vm.failure.?.text());
    }
    // A host can bypass normalization. A mismatched triple must never
    // install typed state from the first value alone.
    var program = try testing.registerProgram(&.{script(&.{ one, two, stride, entry, halt })}, &.{ .{ .int = 1 }, .{ .number = 2 } }, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqualStrings("invalid iterator state", vm.failure.?.text());
    try t.expectEqual(3, vm.cursor.instruction.ip);
}

test "successor fusion has the same cursor, equality work, writes and branch failures as individual dispatch" {
    const source =
        \\param n:int=4
        \\sum:=0
        \\for i in 1:n do
        \\    if i==2 then continue end
        \\    sum=sum+i
        \\end
        \\while sum<n*3 do sum=sum+1 end
        \\for j in [1,2] do if j!=1 then sum=sum+j end end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(source, optimize);
        defer program.deinit();
        var plain = program.functions[program.entry];
        const code = try t.allocator.dupe(I, plain.code);
        defer t.allocator.free(code);
        var fused: usize = 0;
        for (code) |*ins| {
            fused += @intFromBool(ins.hints.follow != .none);
            ins.hints.follow = .none;
        }
        try t.expectEqual(4, fused);
        plain.code = code;
        var reference = program;
        reference.functions = &.{plain};
        for (0..300) |limit| {
            var a = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer a.deinit();
            var b = try Machine.init(t.allocator, &reference, .{}, .{ .instructions = limit });
            defer b.deinit();
            if (a.execute(&.{})) |_| {
                _ = try b.execute(&.{});
                try t.expectEqual(14, a.getGlobal("sum").?.int);
                try t.expectEqualDeep(b.globals, a.globals);
                try t.expectEqual(b.steps, a.steps);
                break;
            } else |err| try t.expectEqual(error.RuntimeFailed, err);
            try t.expectError(error.RuntimeFailed, b.execute(&.{}));
            try t.expectEqualDeep(b.cursor, a.cursor);
            try t.expectEqualDeep(b.failure.?.trace, a.failure.?.trace);
            try t.expectEqualStrings(b.failure.?.text(), a.failure.?.text());
            try t.expectEqualDeep(b.registers.status.items, a.registers.status.items);
            try t.expectEqualDeep(b.initialized, a.initialized);
            try t.expectEqualDeep(b.globals, a.globals);
            try t.expectEqual(b.steps, a.steps);
        } else return error.NoSuccessfulPrefix;
    }
}

test "a stale store hint cannot suppress the real condition or fail before the charged jump" {
    const bad = std.math.maxInt(u32);
    const compare: I = .{ .op = .equal, .mode = .int, .a = 4, .b = 5, .dst = 4, .hints = .{ .follow = .bind } };
    for ([_]u32{ 4, 5 }) |condition| {
        const jump: I = .{ .op = .jump_if_false, .mode = .tagged, .a = bad, .b = condition };
        var program = try testing.registerProgram(&.{script(&.{ one, two, compare, jump, halt })}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{}, &.{});
        defer program.deinit();
        for ([_]u64{ 3, 4, 5 }) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(limit, vm.steps);
            try t.expectEqual(@as(usize, if (limit == 3) 2 else 3), vm.cursor.instruction.ip);
            if (limit < 5) {
                try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
            } else try t.expectEqualStrings(if (condition == 4) "invalid bytecode jump destination" else "condition must be bool", vm.failure.?.text());
        }
    }
}

test "reentrant callbacks grow the register file without losing pending expressions or live iterators" {
    const Probe = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, id: @import("../../builtin.zig").Id, args: []const bc.Value, machine: ?*Machine) !bc.Value {
            if (id != .print) return error.UnexpectedBuiltin;
            const vm = machine.?;
            const depth = args[0].int;
            const result = try vm.invokeFunction(vm.getGlobal("callback").?, args);
            try t.expectEqual(3 * depth, result.int);
            return .unit;
        }
    };
    const input =
        \\fn inner(n:int)->int
        \\  if n==0 then return 0 end
        \\  v:=0
        \\  for j in 1:2 do
        \\    if j==1 then v=inner(n-1) end
        \\    v=v+j
        \\  end
        \\  return v
        \\end
        \\callback:=inner
        \\items:=[1,2,3]
        \\total:=0
        \\for i in items do
        \\  total=total+block
        \\    s:=0
        \\    for k in 2:-1:1 do print(i+20); s=s+k end
        \\    s*i
        \\  end
        \\end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(input, optimize);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .callBuiltin = Probe.call } }, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(18, vm.getGlobal("total").?.int);
    }
}
