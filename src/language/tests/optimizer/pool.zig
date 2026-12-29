//! Tests of the shared constant-pool index and pool compaction.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const Value = bc.Value;
const types = @import("../../types.zig");
const Instruction = bc.Instruction;
const Allocator = std.mem.Allocator;
const immutable = @import("../../optimizer/value.zig");
const keyOf = immutable.keyOf;
const scalarValid = immutable.scalarValid;
const optimizer = @import("../../optimizer.zig");
const optimize = @import("testing.zig").optimize;

test "constant pool compaction merges exact values and preserves signed zero and identities" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pool: std.ArrayList(Value) = .empty;
    const template = types.listView(&.{.{ .int = 1 }});
    try pool.appendSlice(a, &.{ .{ .int = 42 }, .{ .int = 42 }, .{ .number = 0 }, .{ .number = -0.0 }, .{ .string = "field" }, .{ .string = "field" }, template, template, .{ .int = 999 } });
    var code = [_]Instruction{
        .{ .op = .constant, .a = 0 }, .{ .op = .constant, .a = 1 }, .{ .op = .constant, .a = 2 }, .{ .op = .constant, .a = 3 },
        .{ .op = .field, .a = 4 },    .{ .op = .typst, .a = 5 },    .{ .op = .constant, .a = 6 }, .{ .op = .constant, .a = 7 },
        .{ .op = .halt },
    };
    try optimizer.compactConstants(a, &.{&code}, &pool);
    try std.testing.expectEqual(@as(usize, 6), pool.items.len);
    try std.testing.expectEqual(code[0].a, code[1].a);
    try std.testing.expect(code[2].a != code[3].a);
    try std.testing.expectEqual(code[4].a, code[5].a);
    try std.testing.expect(code[6].a != code[7].a);
}

fn allocationCase(allocator: Allocator) !void {
    var pool: std.ArrayList(Value) = .empty;
    defer pool.deinit(allocator);
    try pool.appendSlice(allocator, &.{ .{ .int = 2 }, .{ .int = 3 }, .{ .boolean = true } });
    var input = [_]Instruction{
        .{ .op = .constant, .a = 2 }, .{ .op = .jump_if_false, .a = 7 },
        .{ .op = .constant },         .{ .op = .constant, .a = 1 },
        .{ .op = .add },              .{ .op = .store_global },
        .{ .op = .jump, .a = 7 },     .{ .op = .halt },
    };
    const output = try optimizer.optimizeInPlace(allocator, &input, &pool, .{});
    try optimizer.compactConstants(allocator, &.{output}, &pool);
}

test "all optimizer and pool-compaction allocation failures release temporary storage" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

fn sharedCompaction(allocator: Allocator) !void {
    const t = std.testing;
    var pool: std.ArrayList(Value) = .empty;
    defer pool.deinit(allocator);
    var first = "field".*;
    var second = "field".*;
    const values = [_]Value{
        .{ .string = "field" }, .{ .int = 7 }, .{ .string = &first }, .{ .string = &second }, .{ .int = 8 },
    };
    try pool.appendSlice(allocator, &values);
    const left = [_]Instruction{ .{ .op = .field, .a = 3 }, .{ .op = .constant, .a = 4 } };
    const right = [_]Instruction{ .{ .op = .set_field, .a = 2 }, .{ .op = .constant, .a = 1 } };
    var a = left;
    var b = right;
    optimizer.compactConstants(allocator, &.{ &a, &b }, &pool) catch |err| {
        try t.expectEqualDeep(&values, pool.items);
        try t.expectEqualDeep(left, a);
        try t.expectEqualDeep(right, b);
        return err;
    };
    try t.expectEqual(3, pool.items.len);
    try t.expectEqual(7, pool.items[0].int);
    try t.expect(pool.items[1].string.ptr == &first);
    try t.expectEqual(8, pool.items[2].int);
    try t.expectEqual(1, a[0].a);
    try t.expectEqual(1, b[0].a);
    try t.expectEqual(2, a[1].a);
    try t.expectEqual(0, b[1].a);
}

test "compaction keeps the first live spelling and publishes all functions together" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sharedCompaction, .{});
}

test "pool compaction remaps field writes and never interns mutable aggregate or omitted constants" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dictionary: types.Dict = .{};
    var fields = [_]Value{.{ .int = 1 }};
    var record: types.Record = .{ .kind = bc.Type.record(0), .fields = &fields };
    var pool: std.ArrayList(Value) = .empty;
    try pool.appendSlice(a, &.{
        .{ .int = 999 },          .{ .string = "count" },   .{ .string = "count" },
        .{ .dict = &dictionary }, .{ .dict = &dictionary }, .{ .record = &record },
        .{ .record = &record },   .omitted,                 .omitted,
    });
    var code = [_]Instruction{
        .{ .op = .field, .a = 1, .b = 1 }, .{ .op = .set_field, .a = 2, .b = 1 },
        .{ .op = .constant, .a = 3 },      .{ .op = .constant, .a = 4 },
        .{ .op = .constant, .a = 5 },      .{ .op = .constant, .a = 6 },
        .{ .op = .constant, .a = 7 },      .{ .op = .constant, .a = 8 },
        .{ .op = .halt },
    };
    try optimizer.compactConstants(a, &.{&code}, &pool);
    try std.testing.expectEqual(@as(usize, 7), pool.items.len);
    try std.testing.expectEqual(@as(u32, 0), code[1].a);
    try std.testing.expectEqual(code[0].a, code[1].a);
    try std.testing.expectEqual(@as(u32, 1), code[1].b);
    for ([_]usize{ 2, 4, 6 }) |index| try std.testing.expect(code[index].a != code[index + 1].a);
    try std.testing.expect(keyOf(.{ .dict = &dictionary }) == null);
    try std.testing.expect(keyOf(.{ .record = &record }) == null);
    try std.testing.expect(!scalarValid(.omitted));
}

test "shared pool index preserves standalone folding through append growth and propagation" {
    const t = std.testing;
    var actual: std.ArrayList(Value) = .empty;
    defer actual.deinit(t.allocator);
    var expected: std.ArrayList(Value) = .empty;
    defer expected.deinit(t.allocator);
    const template = types.listView(&.{.{ .int = 7 }});
    const initial = [_]Value{
        .{ .int = 2 },      .{ .int = 3 },      .{ .int = 2 }, .{ .number = 0 }, .{ .number = -0.0 },
        .{ .string = "x" }, .{ .string = "x" }, template,      template,         .omitted,
    };
    try actual.appendSlice(t.allocator, &initial);
    try expected.appendSlice(t.allocator, &initial);
    var index = optimizer.PoolIndex.init(t.allocator);
    defer index.deinit();
    const cases = [_][]const Instruction{
        &.{ .{ .op = .constant, .a = 2 }, .{ .op = .constant, .a = 1 }, .{ .op = .add }, .{ .op = .store_global }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .a = 1 }, .{ .op = .store_global }, .{ .op = .load_global }, .{ .op = .store_global }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .a = 3 }, .{ .op = .constant, .a = 4 }, .{ .op = .subtract }, .{ .op = .store_global }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .a = 6 }, .{ .op = .store_global }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .a = 7 }, .{ .op = .constant, .a = 8 }, .{ .op = .constant, .a = 9 }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .a = 0 }, .{ .op = .constant, .a = 3 }, .{ .op = .divide }, .{ .op = .store_global }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .a = 999 }, .{ .op = .halt } },
    };
    for (cases, 0..) |code, round| {
        const standalone = try optimize(t.allocator, code, &expected, .{ .global_types = &.{.int} });
        defer t.allocator.free(standalone);
        const shared = try optimize(t.allocator, code, &actual, .{ .global_types = &.{.int}, .pool_index = &index });
        defer t.allocator.free(shared);
        try t.expectEqualDeep(standalone, shared);
        try t.expectEqualDeep(expected.items, actual.items);
        // Force append/reallocation independently of the optimizer. Duplicate
        // values must keep their earliest index across function boundaries.
        const extra: Value = .{ .int = @intCast(round) };
        try actual.appendSlice(t.allocator, &.{ extra, extra });
        try expected.appendSlice(t.allocator, &.{ extra, extra });
    }
    try index.sync(actual.items);
    try t.expectEqual(@as(u32, 0), index.map.get(keyOf(.{ .int = 2 }).?).?);
    try t.expect(index.map.get(keyOf(.{ .number = 0 }).?).? != index.map.get(keyOf(.{ .number = -0.0 }).?).?);
    try t.expectEqual(@as(u32, 5), index.map.get(keyOf(.{ .string = "x" }).?).?);
}

fn sharedAllocationCase(allocator: Allocator) !void {
    var constants: std.ArrayList(Value) = .empty;
    defer constants.deinit(allocator);
    try constants.appendSlice(allocator, &.{ .{ .int = 2 }, .{ .int = 3 } });
    var index = optimizer.PoolIndex.init(allocator);
    defer index.deinit();
    const code = [_]Instruction{
        .{ .op = .constant },     .{ .op = .constant, .a = 1 }, .{ .op = .add },
        .{ .op = .store_global }, .{ .op = .load_global },      .{ .op = .store_global },
        .{ .op = .halt },
    };
    for (0..3) |_| {
        const output = try optimize(allocator, &code, &constants, .{ .global_types = &.{.int}, .pool_index = &index });
        defer allocator.free(output);
        try std.testing.expectEqual(@as(i64, 5), constants.items[output[0].a].int);
        try constants.append(allocator, .{ .int = 5 });
    }
}

test "shared pool index releases all partial allocations" {
    try sharedAllocationCase(std.testing.allocator);
    // Force growth to allocate consistently instead of depending on whether
    // the backing allocator can extend a particular block in place.
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), sharedAllocationCase, .{});
}

test "pool index can retry after partial synchronization or failed insertion" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    var index = optimizer.PoolIndex.init(failing.allocator());
    defer index.deinit();
    var pool: std.ArrayList(Value) = .empty;
    defer pool.deinit(t.allocator);
    for (0..100) |value| try pool.append(t.allocator, .{ .int = @intCast(value) });
    try t.expectError(error.OutOfMemory, index.sync(pool.items));
    try t.expect(index.indexed_count > 0 and index.indexed_count < pool.items.len);
    failing.fail_index = std.math.maxInt(usize);
    try index.sync(pool.items);
    try t.expectEqual(pool.items.len, index.indexed_count);
    for (pool.items, 0..) |value, expected| try t.expectEqual(@as(u32, @intCast(expected)), index.map.get(keyOf(value).?).?);

    var failed_pool: std.ArrayList(Value) = .empty;
    defer failed_pool.deinit(failing.allocator());
    var empty_index = optimizer.PoolIndex.init(t.allocator);
    defer empty_index.deinit();
    failing.fail_index = failing.alloc_index;
    try t.expectError(error.OutOfMemory, empty_index.intern(failing.allocator(), &failed_pool, .{ .int = 9 }));
    try t.expectEqual(@as(usize, 0), failed_pool.items.len);
    try t.expectEqual(@as(usize, 0), empty_index.indexed_count);
    try t.expectEqual(@as(u32, 0), empty_index.map.count());
    failing.fail_index = std.math.maxInt(usize);
    try t.expectEqual(@as(u32, 0), try empty_index.intern(failing.allocator(), &failed_pool, .{ .int = 9 }));
    try t.expectEqual(@as(usize, 1), empty_index.indexed_count);
}
