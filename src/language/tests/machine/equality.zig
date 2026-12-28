//! Tests for on-demand structural equality: long homogeneous lists, O(1) stack
//! cross-representation comparisons, comparison order, budgets and cycles.
const std = @import("std");
const types = @import("../../types.zig");
const source = @import("../../source.zig");
const Machine = @import("../../Machine.zig");
const operators = @import("../../machine/operators.zig");
const lists = @import("../../machine/lists.zig");
const testing = @import("testing.zig");
const Value = types.Value;
const ins = testing.ins;
const testProgram = testing.testProgram;

fn makeNumericList(machine: *Machine, count: usize, as_float: bool) !Value {
    const arena = machine.arena.allocator();
    if (as_float) {
        const items = try arena.alloc(f64, count);
        for (items, 0..) |*slot, i| slot.* = @floatFromInt(i);
        const value = try types.ownedList(arena, .number, items);
        value.list.owned.owner = machine.identity;
        return value;
    }
    const items = try arena.alloc(i64, count);
    for (items, 0..) |*slot, i| slot.* = @intCast(i);
    const value = try types.ownedList(arena, .int, items);
    value.list.owned.owner = machine.identity;
    return value;
}

test "host equality validates both operands before length shortcuts even with matching owner" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    for ([_]bool{ false, true }) |swap| {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        const invalid = try makeNumericList(&machine, 2, true);
        invalid.list.owned.values.column.number.items[0] = std.math.nan(f64);
        const empty = types.listView(&.{});
        try std.testing.expectError(error.RuntimeFailed, machine.valuesEqual(if (swap) empty else invalid, if (swap) invalid else empty));
        try std.testing.expectEqualStrings("arithmetic produced a non-finite value", machine.failure.?.text());
        try std.testing.expectError(error.RuntimeFailed, machine.valuesEqual(.unit, .unit));
        try std.testing.expectEqual(0, machine.steps);
    }
}

test "script equality cannot assume ownership of preloaded graphs" {
    for ([_]@import("../../bytecode.zig").Op{ .equal, .not_equal }) |op| {
        var program = try testProgram(&.{.{
            .name = "script",
            .code = &.{ ins(.load_global, 0), ins(.load_global, 1), ins(op, 0), ins(.store_global, 2), ins(.halt, 0) },
            .parameters = &.{},
            .result = .unit,
            .local_types = &.{},
        }}, &.{}, &.{ "a", "b", "result" }, &.{ .list, .list, .boolean });
        defer program.deinit();
        for ([_]bool{ true, false }) |same| {
            var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer machine.deinit();
            const list = try makeNumericList(&machine, 2, true);
            list.list.owned.values.column.number.items[0] = std.math.nan(f64);
            machine.globals[0] = list;
            machine.globals[1] = if (same) list else try makeNumericList(&machine, 2, false);
            @memset(machine.initialized[0..2], true);
            try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
            try std.testing.expectEqualStrings("arithmetic produced a non-finite value", machine.failure.?.text());
            try std.testing.expect(machine.getGlobal("result") == null);
        }
    }
}

test "long homogeneous list equality uses zero temporary allocations and exact tick counts" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();

    const n: usize = 100_000;
    const left = try makeNumericList(&machine, n, true);
    const right = try makeNumericList(&machine, n, true);
    // Negative zero equals positive zero in IEEE 754 and scalar ordering.
    right.list.owned.values.column.number.items[0] = -0.0;

    var no_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const saved_gpa = machine.gpa;
    machine.gpa = no_alloc.allocator();
    defer machine.gpa = saved_gpa;

    machine.steps = 0;
    try std.testing.expect(try operators.valuesEqual(&machine, left, right));
    try std.testing.expectEqual(@as(u64, 1 + n), machine.steps);

    // Reverse comparison order: mismatch at last index stops after 1 element.
    right.list.owned.values.column.number.items[n - 1] = -1.0;
    machine.steps = 0;
    try std.testing.expect(!try operators.valuesEqual(&machine, left, right));
    try std.testing.expectEqual(@as(u64, 2), machine.steps);

    // Mismatch at middle stops after half.
    right.list.owned.values.column.number.items[n - 1] = @floatFromInt(n - 1);
    right.list.owned.values.column.number.items[50_000] = -1.0;
    machine.steps = 0;
    try std.testing.expect(!try operators.valuesEqual(&machine, left, right));
    try std.testing.expectEqual(@as(u64, 1 + (n - 50_000)), machine.steps);

    // Zero-sized unit lists also compare with zero allocations and exact ticks.
    const arena = machine.arena.allocator();
    const u_a = try arena.create(types.List.Owned);
    u_a.* = .{ .owner = machine.identity, .values = try .initCapacity(arena, .unit, 1) };
    const u_b = try arena.create(types.List.Owned);
    u_b.* = .{ .owner = machine.identity, .values = try .initCapacity(arena, .unit, 1) };
    for (0..5_000) |_| {
        try u_a.values.append(arena, .unit);
        try u_b.values.append(arena, .unit);
    }
    machine.steps = 0;
    try std.testing.expect(try operators.valuesEqual(&machine, .{ .list = .{ .owned = u_a } }, .{ .list = .{ .owned = u_b } }));
    try std.testing.expectEqual(@as(u64, 1 + 5_000), machine.steps);
    try std.testing.expectEqual(@as(usize, 0), no_alloc.allocations);
}

test "long cross-column and heterogeneous list equality uses bounded O(depth) stack memory" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();

    const n: usize = 20_000;
    const ints = try makeNumericList(&machine, n, false);
    const floats = try makeNumericList(&machine, n, true);

    var tracker = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const saved_gpa = machine.gpa;
    machine.gpa = tracker.allocator();
    defer machine.gpa = saved_gpa;

    machine.steps = 0;
    try std.testing.expect(try operators.valuesEqual(&machine, ints, floats));
    try std.testing.expectEqual(@as(u64, 1 + n), machine.steps);
    // Expanding 20,000 Value pairs would exceed 1.6 MB; on-demand frames stay tiny.
    try std.testing.expect(tracker.allocated_bytes < 4096);
}

test "valuesEqual enforces execution budgets on homogeneous unit and cross-column lists" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    const n: usize = 10_000;

    // 1. Homogeneous float list exceeds tight budget at exact limit.
    {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{ .instructions = 500 });
        defer machine.deinit();
        const a = try makeNumericList(&machine, n, true);
        const b = try makeNumericList(&machine, n, true);
        try std.testing.expectError(error.RuntimeFailed, operators.valuesEqual(&machine, a, b));
        try std.testing.expectEqual(@as(u64, 500), machine.steps);
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "instruction limit (500)") != null);
    }

    // 2. Last-element mismatch succeeds within budget of 2; second-to-last exceeds budget of 2.
    {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{ .instructions = 2 });
        defer machine.deinit();
        const a = try makeNumericList(&machine, n, true);
        const b = try makeNumericList(&machine, n, true);
        b.list.owned.values.column.number.items[n - 1] = -99.0;
        try std.testing.expect(!try operators.valuesEqual(&machine, a, b));
        try std.testing.expectEqual(@as(u64, 2), machine.steps);

        b.list.owned.values.column.number.items[n - 1] = @floatFromInt(n - 1);
        b.list.owned.values.column.number.items[n - 2] = -99.0;
        machine.steps = 0;
        try std.testing.expectError(error.RuntimeFailed, operators.valuesEqual(&machine, a, b));
        try std.testing.expectEqual(@as(u64, 2), machine.steps);
    }

    // 3. Cross-column list respects budget without expanding all elements.
    {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{ .instructions = 500 });
        defer machine.deinit();
        const a = try makeNumericList(&machine, n, false);
        const b = try makeNumericList(&machine, n, true);
        var tracker = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const saved = machine.gpa;
        machine.gpa = tracker.allocator();
        defer machine.gpa = saved;
        try std.testing.expectError(error.RuntimeFailed, operators.valuesEqual(&machine, a, b));
        try std.testing.expectEqual(@as(u64, 500), machine.steps);
        try std.testing.expect(tracker.allocated_bytes < 4096);
    }

    // 4. Unit list enforces budget too.
    {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{ .instructions = 250 });
        defer machine.deinit();
        const arena = machine.arena.allocator();
        const u_a = try arena.create(types.List.Owned);
        u_a.* = .{ .owner = machine.identity };
        const u_b = try arena.create(types.List.Owned);
        u_b.* = .{ .owner = machine.identity };
        for (0..n) |_| {
            try u_a.values.append(arena, .unit);
            try u_b.values.append(arena, .unit);
        }
        try std.testing.expectError(error.RuntimeFailed, operators.valuesEqual(&machine, .{ .list = .{ .owned = u_a } }, .{ .list = .{ .owned = u_b } }));
        try std.testing.expectEqual(@as(u64, 250), machine.steps);
    }
}

test "valuesEqual preserves comparison order dimension errors dict keys and DAG deduplication" {
    const compiler = @import("../../compiler.zig");
    var diagnostic: ?source.Diagnostic = null;

    // Reverse element order: mismatch at index 1 short-circuits before dimension error at index 0.
    {
        var program = try compiler.compile(std.testing.allocator,
            \\short_mixed:=[1cm,1]==[2,2]
            \\short_qty:=[1cm,1deg]==[1deg,2deg]
            \\dict_keys:={"x":1cm,"y":1}=={"x":2,"z":1}
        , "eq-order.huak", .{}, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expect(!machine.getGlobal("short_mixed").?.boolean);
        try std.testing.expect(!machine.getGlobal("short_qty").?.boolean);
        try std.testing.expect(!machine.getGlobal("dict_keys").?.boolean);
    }

    // Dimension error at index 1 triggers before index 0.
    for ([_][]const u8{
        "bad:=[1,1cm]==[2,2]",
        "bad:=[1deg,1cm]==[2deg,1deg]",
    }) |src| {
        var program = try compiler.compile(std.testing.allocator, src, "eq-dim.huak", .{}, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "incompatible quantity dimensions") != null);
    }

    // Shared DAG aliases deduplicate homogeneous sublists in seen.
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();
    const xs = try makeNumericList(&machine, 1_000, true);
    const ys = try makeNumericList(&machine, 1_000, true);
    const outer_a = try lists.makeList(&machine, &.{ xs, xs });
    const outer_b = try lists.makeList(&machine, &.{ ys, ys });
    machine.steps = 0;
    try std.testing.expect(try operators.valuesEqual(&machine, outer_a, outer_b));
    // 1 (outer) + 1 (index 1 list pair) + 1000 (elements) + 1 (index 0 deduplicated) = 1003.
    try std.testing.expectEqual(@as(u64, 1_003), machine.steps);
}
