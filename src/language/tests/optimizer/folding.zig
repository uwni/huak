//! Tests of constant folding and static branch pruning.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const Value = bc.Value;
const types = @import("../../types.zig");
const units = types.units;
const Instruction = bc.Instruction;
const Allocator = std.mem.Allocator;
const immutable = @import("../../optimizer/value.zig");
const KeyContext = immutable.KeyContext;
const keyOf = immutable.keyOf;
const optimize = @import("testing.zig").optimize;

const TestResult = union(enum) { value: Value, failure: bc.source.Diagnostic };

fn runTest(code: []const Instruction, locations: []const bc.Location, constants: []const Value, execution_limits: @import("../../Machine.zig").Limits, host: @import("../../Machine.zig").Host) !TestResult {
    const Machine = @import("../../Machine.zig");
    var program: bc.Program = .{
        .arena = .init(std.testing.allocator),
        .source_text = "",
        .name = "optimizer-test.huak",
        .functions = &.{.{ .name = "<script>", .code = code, .locations = .{ .wide = locations }, .parameters = &.{}, .result = .unit, .local_types = &.{} }},
        .constants = constants,
        .parameters = &.{},
        .global_names = &.{"result"},
        .global_types = &.{.any},
        .readonly_globals = &.{false},
    };
    defer program.deinit();
    try @import("../machine/testing.zig").assign(&program, program.functions, std.testing.allocator);
    var machine = try Machine.init(std.testing.allocator, &program, host, execution_limits);
    defer machine.deinit();
    _ = machine.execute(&.{}) catch |err| {
        if (err == error.RuntimeFailed) return .{ .failure = machine.failure.?.diagnostic };
        return err;
    };
    return .{ .value = machine.getGlobal("result") orelse .unit };
}

fn expectSame(before: []const Instruction, after: []const Instruction, constants: []const Value) !void {
    try compareLocated(before, &.{}, after, &.{}, constants);
}

fn compareLocated(before: []const Instruction, prior: []const bc.Location, after: []const Instruction, current: []const bc.Location, constants: []const Value) !void {
    const original = try runTest(before, prior, constants, .{}, .{});
    const optimized = try runTest(after, current, constants, .{}, .{});
    try std.testing.expectEqual(std.meta.activeTag(original), std.meta.activeTag(optimized));
    switch (original) {
        .value => |value| try std.testing.expectEqualDeep(value, optimized.value),
        .failure => |failure| {
            try std.testing.expectEqualStrings(failure.text(), optimized.failure.text());
            try std.testing.expectEqualDeep(failure.span, optimized.failure.span);
        },
    }
}

test "constant folding keeps exact integers floats booleans and error behavior" {
    const cases = [_]struct { left: Value, right: Value, op: bc.Op, folds: bool }{
        .{ .left = .{ .int = 20 }, .right = .{ .int = 22 }, .op = .add, .folds = true },
        .{ .left = .{ .int = 3 }, .right = .{ .int = 7 }, .op = .multiply, .folds = true },
        .{ .left = .{ .int = 1 }, .right = .{ .int = 4 }, .op = .divide, .folds = true },
        .{ .left = .{ .number = -0.0 }, .right = .{ .number = 0.0 }, .op = .subtract, .folds = true },
        .{ .left = .{ .int = 9007199254740993 }, .right = .{ .number = 9007199254740992.0 }, .op = .greater, .folds = true },
        .{ .left = .{ .int = 9007199254740993 }, .right = .{ .number = 9007199254740992.0 }, .op = .equal, .folds = true },
        .{ .left = .{ .boolean = true }, .right = .{ .boolean = false }, .op = .not_equal, .folds = true },
        .{ .left = .{ .int = std.math.maxInt(i64) }, .right = .{ .int = 1 }, .op = .add, .folds = false },
        .{ .left = .{ .int = std.math.minInt(i64) }, .right = .{ .int = -1 }, .op = .remainder, .folds = true },
        .{ .left = .{ .int = 1 }, .right = .{ .int = 0 }, .op = .divide, .folds = false },
        .{ .left = .{ .number = 1e308 }, .right = .{ .number = 2 }, .op = .multiply, .folds = false },
        .{ .left = .{ .number = std.math.nan(f64) }, .right = .{ .int = 0 }, .op = .equal, .folds = false },
        .{ .left = .{ .int = 1 }, .right = .{ .number = std.math.inf(f64) }, .op = .less, .folds = false },
        .{ .left = .{ .number = std.math.inf(f64) }, .right = .{ .int = 1 }, .op = .make_vec2, .folds = false },
        .{ .left = .{ .vec2 = .{ .x = 1e308, .y = 1 } }, .right = .{ .int = 2 }, .op = .multiply, .folds = false },
        .{ .left = .{ .int = 0 }, .right = .{ .quantity = units.fromPoints(2) }, .op = .make_vec2, .folds = true },
        .{ .left = .{ .number = -1 }, .right = .{ .number = 0.5 }, .op = .power, .folds = false },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var pool: std.ArrayList(Value) = .empty;
        try pool.appendSlice(arena.allocator(), &.{ case.left, case.right });
        const code = [_]Instruction{
            .{ .op = .constant, .a = 0 },
            .{ .op = .constant, .a = 1 },
            .{ .op = case.op },
            .{ .op = .store_global, .a = 0 },
            .{ .op = .halt },
        };
        const prior = [_]bc.Location{
            .{ .span = .{ .start = 1, .end = 2 } },
            .{ .span = .{ .start = 3, .end = 4 } },
            .{ .span = .{ .start = 1, .end = 4 } },
            .{},
            .{},
        };
        var locations = prior;
        const result = try optimize(arena.allocator(), &code, &pool, .{ .locations = &locations });
        try std.testing.expectEqual(@as(usize, if (case.folds) 3 else 5), result.len);
        try compareLocated(&code, &prior, result, locations[0..result.len], pool.items);
        if (case.folds) try std.testing.expectEqualDeep(prior[2], locations[0]);
        if (case.folds and case.op == .subtract) {
            const bits: u64 = @bitCast((try runTest(result, &.{}, pool.items, .{}, .{})).value.number);
            try std.testing.expectEqual(@as(u64, 1) << 63, bits);
        }
    }
}

test "quantity folding preserves dimensions errors and constant identities" {
    const cases = [_]struct { left: Value, right: Value, op: bc.Op, folds: bool }{
        .{ .left = .{ .quantity = try units.applyUnit(1, .cm) }, .right = .{ .quantity = try units.applyUnit(10, .mm) }, .op = .equal, .folds = true },
        .{ .left = .{ .quantity = try units.applyUnit(2 * std.math.pi, .rad) }, .right = .{ .quantity = try units.applyUnit(360, .deg) }, .op = .equal, .folds = true },
        .{ .left = .{ .quantity = try units.applyUnit(2, .cm) }, .right = .{ .quantity = try units.applyUnit(2, .mm) }, .op = .divide, .folds = true },
        .{ .left = .{ .quantity = try units.applyUnit(2, .cm) }, .right = .{ .quantity = try units.applyUnit(2, .mm) }, .op = .multiply, .folds = true },
        .{ .left = .{ .int = 0 }, .right = .{ .quantity = try units.applyUnit(2, .cm) }, .op = .make_vec2, .folds = true },
        .{ .left = .{ .quantity = try units.applyUnit(1, .cm) }, .right = .{ .quantity = try units.applyUnit(1, .deg) }, .op = .add, .folds = false },
        .{ .left = .{ .quantity = try units.applyUnit(1, .cm) }, .right = .{ .int = 0 }, .op = .divide, .folds = false },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var pool: std.ArrayList(Value) = .empty;
        try pool.appendSlice(arena.allocator(), &.{ case.left, case.right });
        const code = [_]Instruction{
            .{ .op = .constant, .a = 0 }, .{ .op = .constant, .a = 1 },
            .{ .op = case.op },           .{ .op = .store_global },
            .{ .op = .halt },
        };
        const prior = [_]bc.Location{ .{}, .{}, .{ .span = .{ .start = 3, .end = 7 } }, .{}, .{} };
        var locations = prior;
        const optimized = try optimize(arena.allocator(), &code, &pool, .{ .locations = &locations });
        try std.testing.expectEqual(@as(usize, if (case.folds) 3 else 5), optimized.len);
        try compareLocated(&code, &prior, optimized, locations[0..optimized.len], pool.items);
    }
    const magnitude: f64 = 1;
    const distance = keyOf(.{ .quantity = .{ .value = magnitude, .dimension = .distance } }).?;
    const rotation = keyOf(.{ .quantity = .{ .value = magnitude, .dimension = .rotation } }).?;
    try std.testing.expect(!KeyContext.eql(.{}, distance, rotation));
    const positive_zero = keyOf(.{ .quantity = .{ .value = 0.0, .dimension = .distance } }).?;
    const negative_zero = keyOf(.{ .quantity = .{ .value = -0.0, .dimension = .distance } }).?;
    try std.testing.expect(!KeyContext.eql(.{}, positive_zero, negative_zero));
}

test "static branch pruning retains host effects only on reachable paths" {
    const Log = struct {
        calls: usize = 0,
        fn call(context: ?*anyopaque, _: Allocator, _: @import("../../builtin.zig").Id, _: []const Value, _: ?*@import("../../Machine.zig")) !Value {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return .unit;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    try pool.appendSlice(arena.allocator(), &.{ .{ .boolean = false }, .{ .int = 10 }, .{ .int = 32 } });
    const code = [_]Instruction{
        .{ .op = .constant, .a = 0 },
        .{ .op = .jump_if_false, .a = 5 },
        .{ .op = .constant, .a = 1 },
        .{ .op = .call_builtin, .a = @backingInt(@import("../../builtin.zig").Id.print), .b = 1 },
        .{ .op = .pop },
        .{ .op = .constant, .a = 1 },
        .{ .op = .call_builtin, .a = @backingInt(@import("../../builtin.zig").Id.print), .b = 1 },
        .{ .op = .pop },
        .{ .op = .constant, .a = 1 },
        .{ .op = .constant, .a = 2 },
        .{ .op = .add },
        .{ .op = .store_global, .a = 0 },
        .{ .op = .halt },
    };
    const result = try optimize(arena.allocator(), &code, &pool, .{});
    try std.testing.expect(result.len < code.len);
    var before: Log = .{};
    var after: Log = .{};
    const original = try runTest(&code, &.{}, pool.items, .{}, .{ .ptr = &before, .vtable = &.{ .callBuiltin = Log.call } });
    const optimized = try runTest(result, &.{}, pool.items, .{}, .{ .ptr = &after, .vtable = &.{ .callBuiltin = Log.call } });
    try std.testing.expectEqual(@as(usize, 1), before.calls);
    try std.testing.expectEqual(before.calls, after.calls);
    try std.testing.expectEqualDeep(original.value, optimized.value);
}

test "jump targets form barriers and optimized back edges retain instruction limits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    try pool.append(arena.allocator(), .{ .int = 1 });
    // The jump enters at the second constant. Folding across that entry would
    // turn a missing input into a successful computation.
    const incoming = [_]Instruction{
        .{ .op = .jump, .a = 2 }, .{ .op = .constant },     .{ .op = .constant },
        .{ .op = .add },          .{ .op = .store_global }, .{ .op = .halt },
    };
    const prior = [_]bc.Location{ .{}, .{}, .{}, .{ .span = .{ .start = 8, .end = 9 } }, .{}, .{} };
    var locations = prior;
    const reachable = try optimize(arena.allocator(), &incoming, &pool, .{ .locations = &locations });
    for ([_][]const Instruction{ &incoming, reachable }, [_][]const bc.Location{ &prior, locations[0..reachable.len] }) |invalid, origins| {
        // Both expression flows must still be unassemblable. With explicit
        // register operands the missing input must fail at the same add.
        try std.testing.expectError(error.InvalidBytecode, runTest(invalid, origins, pool.items, .{}, .{}));
        const code = try arena.allocator().dupe(Instruction, invalid);
        for (code, 0..) |*ins, ip| {
            ins.mode = .tagged;
            if (ins.op == .constant and ip + 1 < code.len and code[ip + 1].op == .add) ins.dst = 1;
            if (ins.op == .add) ins.b = 1;
        }
        var program = try @import("../machine/testing.zig").registerProgram(&.{.{
            .name = "jump target",
            .frame_len = 2,
            .code = code,
            .locations = .{ .wide = origins },
            .parameters = &.{},
            .result = .unit,
            .local_types = &.{},
        }}, pool.items, &.{"result"}, &.{.any});
        defer program.deinit();
        var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        try std.testing.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try std.testing.expectEqualStrings("register is used before initialization", vm.failure.?.text());
        try std.testing.expectEqualDeep(prior[3].span, vm.failure.?.diagnostic.span);
    }
    const loop = [_]Instruction{
        .{ .op = .constant }, .{ .op = .pop }, .{ .op = .jump, .a = 0 },
    };
    const optimized = try optimize(arena.allocator(), &loop, &pool, .{});
    try std.testing.expectEqual(@as(usize, 1), optimized.len);
    try std.testing.expectEqual(bc.Op.jump, optimized[0].op);
    const stopped = try runTest(optimized, &.{}, pool.items, .{ .instructions = 10 }, .{});
    try std.testing.expect(stopped == .failure);
    try std.testing.expect(std.mem.find(u8, stopped.failure.text(), "instruction limit") != null);
}

test "unary errors and invalid constants remain runtime checks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    try pool.appendSlice(arena.allocator(), &.{ .{ .int = std.math.minInt(i64) }, .{ .number = std.math.inf(f64) }, .{ .boolean = false } });
    const overflow = [_]Instruction{ .{ .op = .constant }, .{ .op = .negate }, .{ .op = .store_global }, .{ .op = .halt } };
    try expectSame(&overflow, try optimize(arena.allocator(), &overflow, &pool, .{}), pool.items);
    const nonfinite = [_]Instruction{ .{ .op = .constant, .a = 1 }, .{ .op = .pop }, .{ .op = .halt } };
    try expectSame(&nonfinite, try optimize(arena.allocator(), &nonfinite, &pool, .{}), pool.items);
    const invalid = [_]Instruction{ .{ .op = .constant, .a = 2 }, .{ .op = .negate }, .{ .op = .pop }, .{ .op = .halt } };
    try expectSame(&invalid, try optimize(arena.allocator(), &invalid, &pool, .{}), pool.items);
}

test "short circuit branch patterns and forward jump chains preserve boolean values" {
    for ([_]bool{ false, true }) |initial| {
        for ([_]bool{ false, true }) |is_or| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var pool: std.ArrayList(Value) = .empty;
            try pool.appendSlice(a, &.{ .{ .boolean = initial }, .{ .boolean = true } });
            var code: std.ArrayList(Instruction) = .empty;
            try code.appendSlice(a, &.{ .{ .op = .constant }, .{ .op = .duplicate } });
            if (is_or) try code.append(a, .{ .op = .logical_not });
            const branch = code.items.len;
            try code.appendSlice(a, &.{ .{ .op = .jump_if_false }, .{ .op = .pop }, .{ .op = .constant, .a = 1 } });
            code.items[branch].a = @intCast(code.items.len);
            const jump = code.items.len;
            try code.append(a, .{ .op = .jump, .a = @intCast(jump + 1) });
            try code.append(a, .{ .op = .jump, .a = @intCast(jump + 2) });
            try code.appendSlice(a, &.{ .{ .op = .store_global }, .{ .op = .halt } });
            try expectSame(code.items, try optimize(a, code.items, &pool, .{}), pool.items);
        }
    }
}

test "deterministic finite expression samples execute identically after folding" {
    var generator = std.Random.DefaultPrng.init(0x4855414b);
    const random = generator.random();
    for (0..64) |_| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var pool: std.ArrayList(Value) = .empty;
        for (0..3) |_| try pool.append(arena.allocator(), .{ .int = random.intRangeAtMost(i64, -100, 100) });
        const code = [_]Instruction{
            .{ .op = .constant },         .{ .op = .constant, .a = 1 }, .{ .op = .subtract },
            .{ .op = .constant, .a = 2 }, .{ .op = .multiply },         .{ .op = .negate },
            .{ .op = .store_global },     .{ .op = .halt },
        };
        const result = try optimize(arena.allocator(), &code, &pool, .{});
        try std.testing.expectEqual(@as(usize, 3), result.len);
        try expectSame(&code, result, pool.items);
    }
}

test "pruning exposes another folding round before pipeline convergence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    try pool.appendSlice(arena.allocator(), &.{ .{ .int = 2 }, .{ .int = 3 }, .{ .int = 999 } });
    const input = [_]Instruction{
        .{ .op = .constant, .a = 0 },
        .{ .op = .jump, .a = 3 },
        .{ .op = .constant, .a = 2 },
        .{ .op = .constant, .a = 1 },
        .{ .op = .add },
        .{ .op = .store_global },
        .{ .op = .halt },
    };
    const output = try optimize(arena.allocator(), &input, &pool, .{ .global_types = &.{.any} });
    try expectSame(&input, output, pool.items);
    for (output) |instruction| if (instruction.op == .add or instruction.op == .jump) return error.UnstableOptimizationPipeline;
    const again = try optimize(arena.allocator(), output, &pool, .{ .global_types = &.{.any} });
    try std.testing.expectEqualDeep(output, again);
}

test "a duplicated literal keeps its original slot for both writes without indexing the pool" {
    const t = std.testing;
    var pool = try @import("testing.zig").pool(t.allocator, &.{ .{ .int = 5 }, .{ .int = 5 } });
    defer pool.deinit(t.allocator);
    var index = @import("../../optimizer.zig").PoolIndex.init(t.allocator);
    defer index.deinit();
    const code = [_]Instruction{
        .{ .op = .constant, .a = 1 },       .{ .op = .duplicate },
        .{ .op = .store_global, .dst = 1 }, .{ .op = .store_global, .a = 1 },
        .{ .op = .halt },
    };
    const result = try optimize(t.allocator, &code, &pool, .{ .global_types = &.{ .int, .int }, .pool_index = &index });
    defer t.allocator.free(result);
    var expected = code;
    expected[1] = .{ .op = .constant, .dst = 1, .a = 1 };
    try t.expectEqualDeep(expected[0..], result);
    try t.expectEqual(2, pool.items.len);
    try t.expectEqual(0, index.indexed_count);
}
