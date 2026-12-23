//! Tests of literal-append elision.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const Value = bc.Value;
const Instruction = bc.Instruction;
const optimizer = @import("../../optimizer.zig");

test "literal append elision combines one operation with both spans and nested construction" {
    for ([_]u32{ 0, 1, 3 }) |count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var pool: std.ArrayList(Value) = .empty;
        try pool.append(a, .{ .int = 7 });
        var code: std.ArrayList(Instruction) = .empty;
        try code.append(a, .{ .op = .load_global });
        for (0..count) |_| try code.append(a, .{ .op = .constant });
        const prepare_span: bc.Span = .{ .start = 5, .end = 10 };
        const append_span: bc.Span = .{ .start = 1, .end = 10 };
        try code.appendSlice(a, &.{ .{ .op = .make_list, .a = count }, .{ .op = .list_append }, .{ .op = .halt } });
        const locations = try a.alloc(bc.Location, code.items.len);
        @memset(locations, .{});
        locations[code.items.len - 3].span = prepare_span;
        locations[code.items.len - 2].span = append_span;
        const result = try optimizer.optimize(a, code.items, &pool, .{ .global_types = &.{.list}, .locations = locations });
        try std.testing.expectEqual(code.items.len - 1, result.len);
        const append = result[result.len - 2];
        try std.testing.expectEqual(bc.Op.list_append_items, append.op);
        try std.testing.expectEqual(count, append.a);
        try std.testing.expectEqual(prepare_span.start, append.b);
        try std.testing.expectEqualDeep(append_span, locations[result.len - 2].span);
        try std.testing.expectEqualDeep(Instruction.StackEffect{ .consumed = @as(usize, count) + 1, .produced = 0 }, append.stackEffect());
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    try pool.append(arena.allocator(), .{ .int = 7 });
    const nested = [_]Instruction{ .{ .op = .load_global }, .{ .op = .constant }, .{ .op = .make_list, .a = 1 }, .{ .op = .make_list, .a = 1 }, .{ .op = .list_append }, .{ .op = .halt } };
    const result = try optimizer.optimize(arena.allocator(), &nested, &pool, .{ .global_types = &.{.list} });
    try std.testing.expectEqual(bc.Op.make_list, result[2].op);
    try std.testing.expectEqual(bc.Op.list_append_items, result[3].op);
}

test "literal append elision retains original code when both spans cannot be represented" {
    const wide = std.math.add(usize, std.math.maxInt(u32), 1) catch return;
    for ([_]bc.Span{ .{ .start = 5, .end = 9 }, .{ .start = wide, .end = wide + 5 } }) |rhs| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var pool: std.ArrayList(Value) = .empty;
        const code = [_]Instruction{ .{ .op = .load_global }, .{ .op = .make_list }, .{ .op = .list_append }, .{ .op = .halt } };
        var locations = [_]bc.Location{ .{}, .{ .span = rhs }, .{ .span = .{ .start = 1, .end = if (rhs.start == wide) rhs.end else 10 } }, .{} };
        const expected = locations;
        try std.testing.expectEqualDeep(&code, try optimizer.optimize(arena.allocator(), &code, &pool, .{ .global_types = &.{.list}, .locations = &locations }));
        try std.testing.expectEqualDeep(expected, locations);
    }
}

test "literal append elision remaps forward branches and loop back edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    const code = [_]Instruction{
        .{ .op = .load_global, .a = 1 }, .{ .op = .jump_if_false, .a = 6 },
        .{ .op = .load_global },         .{ .op = .make_list },
        .{ .op = .list_append },         .{ .op = .jump, .a = 0 },
        .{ .op = .halt },
    };
    const result = try optimizer.optimize(arena.allocator(), &code, &pool, .{ .global_types = &.{ .list, .boolean } });
    try std.testing.expectEqual(@as(usize, code.len - 1), result.len);
    try std.testing.expectEqual(@as(u32, 5), result[1].a);
    try std.testing.expectEqual(bc.Op.list_append_items, result[3].op);
    try std.testing.expectEqual(bc.Op.jump, result[4].op);
    try std.testing.expectEqual(@as(u32, 0), result[4].a);
}

test "literal append elision does not cross an incoming branch to append" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    const code = [_]Instruction{
        .{ .op = .load_global, .a = 0 },   .{ .op = .load_global, .a = 1 }, .{ .op = .load_global, .a = 2 },
        .{ .op = .jump_if_false, .a = 5 }, .{ .op = .make_list, .a = 1 },   .{ .op = .list_append },
        .{ .op = .halt },
    };
    const result = try optimizer.optimize(arena.allocator(), &code, &pool, .{ .global_types = &.{ .list, .any, .boolean } });
    try std.testing.expectEqual(bc.Op.make_list, result[4].op);
    try std.testing.expectEqual(bc.Op.list_append, result[5].op);
}

test "literal append elision does not fuse across different source modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    const code = [_]Instruction{ .{ .op = .load_global }, .{ .op = .make_list }, .{ .op = .list_append }, .{ .op = .halt } };
    var locations = [_]bc.Location{
        .{ .module = 0, .span = .{ .start = 1, .end = 4 } },
        .{ .module = 1, .span = .{ .start = 5, .end = 10 } },
        .{ .module = 0, .span = .{ .start = 1, .end = 10 } },
        .{ .module = 0, .span = .{ .start = 11, .end = 11 } },
    };
    const expected = locations;
    try std.testing.expectEqualDeep(&code, try optimizer.optimize(arena.allocator(), &code, &pool, .{ .global_types = &.{.list}, .locations = &locations }));
    try std.testing.expectEqualDeep(expected, locations);
}

test "multi-round propagation folding and dead-code pruning preserve exact module and span locations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pool: std.ArrayList(Value) = .empty;
    // 0: 1 (int), 1: 0 (int), 2: true (bool)
    try pool.appendSlice(arena.allocator(), &.{ .{ .int = 1 }, .{ .int = 0 }, .{ .boolean = true } });
    // Round 1: store g0 = true; load g0 -> propagated to true -> jump_if_false pruned,
    // dead branch (store g1 = 0) removed.
    // Round 2: store g1 = 1; load g1 -> propagated to 1; divide by 0 stays in place
    // with its exact module and span!
    const code = [_]Instruction{
        .{ .op = .constant, .a = 2 }, // 0: true
        .{ .op = .store_global, .a = 0 }, // 1: g0 = true
        .{ .op = .load_global, .a = 0 }, // 2: g0
        .{ .op = .jump_if_false, .a = 7 }, // 3: dead branch at 7
        .{ .op = .constant, .a = 0 }, // 4: 1
        .{ .op = .store_global, .a = 1 }, // 5: g1 = 1
        .{ .op = .jump, .a = 9 }, // 6: skip else
        .{ .op = .constant, .a = 1 }, // 7: dead 0
        .{ .op = .store_global, .a = 1 }, // 8: dead g1 = 0
        .{ .op = .load_global, .a = 1 }, // 9: g1 (propagated in round 2 after else pruned!)
        .{ .op = .constant, .a = 1 }, // 10: 0
        .{ .op = .divide }, // 11: 1 / 0 (cannot fold; must retain module 2 & span 110..115)
        .{ .op = .store_global, .a = 2 }, // 12: g2
        .{ .op = .halt }, // 13
    };
    var locations = [_]bc.Location{
        .{ .module = 1, .span = .{ .start = 10, .end = 14 } },
        .{ .module = 1, .span = .{ .start = 20, .end = 24 } },
        .{ .module = 1, .span = .{ .start = 30, .end = 34 } },
        .{ .module = 1, .span = .{ .start = 40, .end = 44 } },
        .{ .module = 2, .span = .{ .start = 50, .end = 54 } },
        .{ .module = 2, .span = .{ .start = 60, .end = 64 } },
        .{ .module = 2, .span = .{ .start = 70, .end = 74 } },
        .{ .module = 3, .span = .{ .start = 80, .end = 84 } },
        .{ .module = 3, .span = .{ .start = 90, .end = 94 } },
        .{ .module = 2, .span = .{ .start = 100, .end = 104 } },
        .{ .module = 2, .span = .{ .start = 105, .end = 109 } },
        .{ .module = 2, .span = .{ .start = 110, .end = 115 } },
        .{ .module = 0, .span = .{ .start = 120, .end = 124 } },
        .{ .module = 0, .span = .{ .start = 130, .end = 130 } },
    };
    const original = locations;
    const result = try optimizer.optimize(arena.allocator(), &code, &pool, .{
        .global_types = &.{ .boolean, .int, .int },
        .locations = &locations,
    });
    const expected_ops = [_]bc.Op{ .constant, .store_global, .constant, .store_global, .constant, .constant, .divide, .store_global, .halt };
    const expected_indices = [_]usize{ 0, 1, 4, 5, 9, 10, 11, 12, 13 };
    try std.testing.expectEqual(expected_ops.len, result.len);
    for (result, expected_ops, expected_indices, 0..) |instruction, op, source_index, index| {
        try std.testing.expectEqual(op, instruction.op);
        try std.testing.expectEqualDeep(original[source_index], locations[index]);
    }
}
