//! Unit tests for homogeneous columnar list storage: layouts, promotion,
//! self-append, slicing and OOM preservation.
const std = @import("std");
const types = @import("../../types.zig");
const Storage = @import("../../types/ListStorage.zig");
const Value = types.Value;
const List = types.List;

test "list storage stores compact homogeneous element payloads" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(Value));
    try std.testing.expect(@sizeOf(List) <= @sizeOf(types.Vec2));
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(Storage.Payload(.unit)));
    try std.testing.expectEqual(@as(usize, 0), @sizeOf(Storage.Payload(.none)));
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(Storage.Payload(.boolean)));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Storage.Payload(.int)));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Storage.Payload(.number)));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Storage.Payload(.string)));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Storage.Payload(.vec2)));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(Storage.Payload(.vec3)));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(Storage.Payload(.list)));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Storage.Payload(.dict)));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Storage.Payload(.record)));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Storage.Payload(.handle)));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Storage.Payload(.function)));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(Storage.Payload(.object)));

    const a = std.testing.allocator;
    var ints: Storage = .{};
    defer ints.deinit(a);
    try ints.append(a, .{ .int = 10 });
    try ints.append(a, .{ .int = 20 });
    try std.testing.expectEqual(std.meta.Tag(@TypeOf(ints.column)).int, std.meta.activeTag(ints.column));
    try std.testing.expectEqual(@as(usize, 2), ints.len());
    try std.testing.expectEqual(@as(i64, 20), ints.get(1).int);

    var bools: Storage = .{};
    defer bools.deinit(a);
    try bools.append(a, .{ .boolean = true });
    try bools.append(a, .{ .boolean = false });
    try std.testing.expect(bools.column == .boolean);
    try std.testing.expect(bools.get(0).boolean and !bools.get(1).boolean);

    // Empty typed slice normalizes to canonical empty storage so the first
    // appended tag adopts its own homogeneous column instead of promoting.
    var empty_typed = Storage.fromOwnedSlice(.number, &.{});
    defer empty_typed.deinit(a);
    try empty_typed.append(a, .{ .int = 42 });
    try std.testing.expect(empty_typed.column == .int);
    try std.testing.expectEqual(@as(i64, 42), empty_typed.get(0).int);
}

test "list storage handles zero-sized unit and none columns through append self-append slice and promotion" {
    const a = std.testing.allocator;
    var owned: List.Owned = .{};
    defer owned.values.deinit(a);
    try owned.values.append(a, .none);
    try owned.values.append(a, .none);
    try std.testing.expect(owned.values.column == .none);
    try owned.values.appendList(a, .{ .owned = &owned });
    try std.testing.expect(owned.values.column == .none);
    try std.testing.expectEqual(@as(usize, 4), owned.values.len());
    for (0..4) |i| try std.testing.expect(owned.values.get(i) == .none);

    var sliced = try owned.values.sliceCopy(a, .init(1, 2, 2));
    defer sliced.deinit(a);
    try std.testing.expect(sliced.column == .none);
    try std.testing.expectEqual(@as(usize, 2), sliced.len());

    try owned.values.set(a, 2, .{ .int = 9 });
    try std.testing.expect(owned.values.column == .mixed);
    try std.testing.expect(owned.values.get(1) == .none);
    try std.testing.expectEqual(@as(i64, 9), owned.values.get(2).int);
    try std.testing.expect(owned.values.get(3) == .none);
}

test "list storage preserves preallocated capacity and promotes across view template and owned inputs" {
    const a = std.testing.allocator;
    var counter = std.testing.FailingAllocator.init(a, .{});
    var prealloc = try Storage.initCapacity(counter.allocator(), .int, 8);
    defer prealloc.deinit(counter.allocator());
    const after_init = counter.allocations;
    try prealloc.append(counter.allocator(), .{ .int = 1 });
    try prealloc.appendList(counter.allocator(), .{ .view = &.{ .{ .int = 2 }, .{ .int = 3 } } });
    try std.testing.expectEqual(after_init, counter.allocations);
    try std.testing.expect(prealloc.column == .int);
    try std.testing.expectEqual(@as(usize, 3), prealloc.len());

    var template_floats: Storage = .{};
    defer template_floats.deinit(a);
    try template_floats.append(a, .{ .number = 4.5 });
    try template_floats.append(a, .{ .number = 5.5 });
    try std.testing.expect(template_floats.column == .number);

    // Appending a homogeneous template into an empty list copies as homogeneous.
    var cloned: Storage = .{};
    defer cloned.deinit(a);
    try cloned.appendList(a, .{ .template = &template_floats });
    try std.testing.expect(cloned.column == .number);
    try std.testing.expectEqual(@as(f64, 5.5), cloned.get(1).number);

    // Appending a different homogeneous template promotes to mixed.
    try prealloc.appendList(counter.allocator(), .{ .template = &template_floats });
    try std.testing.expect(prealloc.column == .mixed);
    try std.testing.expectEqual(@as(usize, 5), prealloc.len());
    try std.testing.expectEqual(@as(i64, 3), prealloc.get(2).int);
    try std.testing.expectEqual(@as(f64, 4.5), prealloc.get(3).number);
}

test "mixed batches keep room for appends and preserve tags across promotion and relocation" {
    const t = std.testing;
    var counter = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    const a = counter.allocator();
    const items = [_]Value{ .{ .int = std.math.maxInt(i64) }, .{ .number = -0.0 } };
    var owned: List.Owned = .{ .values = try Storage.initCapacity(a, .mixed, items.len) };
    defer owned.values.deinit(a);
    try owned.values.appendList(a, .{ .view = &items });
    try t.expectEqual(items.len, owned.values.column.mixed.capacity);

    var clone: Storage = .{};
    defer clone.deinit(a);
    const alias: List = .{ .owned = &owned };
    try clone.appendList(a, alias);
    const before = counter.allocations;
    try clone.append(a, .none);
    try t.expectEqual(before, counter.allocations);
    try owned.values.appendList(a, alias);
    try t.expectEqual(before + 1, counter.allocations);
    try t.expectEqual(4, alias.len());
    try t.expectEqual(std.math.maxInt(i64), alias.get(2).int);
    try t.expect(std.math.signbit(alias.get(3).number));
    try t.expectEqual(items.len + 1, clone.len());

    var typed: Storage = .{};
    defer typed.deinit(a);
    try typed.append(a, .{ .boolean = true });
    try typed.appendList(a, alias);
    try t.expectEqual(5, typed.column.mixed.capacity);
    try t.expect(typed.get(0).boolean);
    try t.expectEqual(items[0].int, typed.get(1).int);
    try t.expect(std.math.signbit(typed.get(4).number));
}

test "list storage OOM leaves original homogeneous and mixed contents intact" {
    const a = std.testing.allocator;

    // 1. Failing append on empty list keeps empty state.
    var fail_now = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var empty: Storage = .{};
    defer empty.deinit(fail_now.allocator());
    try std.testing.expectError(error.OutOfMemory, empty.append(fail_now.allocator(), .{ .int = 1 }));
    try std.testing.expect(empty.column == .mixed and empty.len() == 0);

    // 2. Failing promotion on append, set, and appendList keeps original column intact.
    var stable = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    var owned: List.Owned = .{};
    defer owned.values.deinit(stable.allocator());
    try owned.values.appendList(stable.allocator(), .{ .view = &.{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } } });
    try std.testing.expect(owned.values.column == .int);

    var floats: Storage = .{};
    defer floats.deinit(a);
    try floats.append(a, .{ .number = 1.5 });
    try floats.append(a, .{ .number = 2.5 });

    // Force the next allocation to fail for every mutating operation.
    stable.fail_index = stable.allocations;
    try std.testing.expectError(error.OutOfMemory, owned.values.append(stable.allocator(), .{ .string = "boom" }));
    try std.testing.expect(owned.values.column == .int and owned.values.len() == 3);
    for (0..3) |i| try std.testing.expectEqual(@as(i64, @intCast(i + 1)), owned.values.get(i).int);

    stable.fail_index = stable.allocations;
    try std.testing.expectError(error.OutOfMemory, owned.values.set(stable.allocator(), 1, .{ .string = "boom" }));
    try std.testing.expect(owned.values.column == .int and owned.values.len() == 3);
    try std.testing.expectEqual(@as(i64, 2), owned.values.get(1).int);

    stable.fail_index = stable.allocations;
    try std.testing.expectError(error.OutOfMemory, owned.values.appendList(stable.allocator(), .{ .template = &floats }));
    try std.testing.expect(owned.values.column == .int and owned.values.len() == 3);

    // Force self-append relocation to fail cleanly leaving original intact.
    stable.fail_index = stable.allocations;
    try std.testing.expectError(error.OutOfMemory, owned.values.appendList(stable.allocator(), .{ .owned = &owned }));
    try std.testing.expect(owned.values.column == .int and owned.values.len() == 3);
    for (0..3) |i| try std.testing.expectEqual(@as(i64, @intCast(i + 1)), owned.values.get(i).int);

    // Re-enable allocations: self-append with forced relocation succeeds.
    stable.fail_index = std.math.maxInt(usize);
    try owned.values.appendList(stable.allocator(), .{ .owned = &owned });
    try std.testing.expect(owned.values.column == .int and owned.values.len() == 6);
    for (0..3) |i| try std.testing.expectEqual(owned.values.get(i).int, owned.values.get(i + 3).int);
}

test "list storage sliceCopy handles contiguous strided reverse and extreme step bounds" {
    const a = std.testing.allocator;
    var nums: Storage = .{};
    defer nums.deinit(a);
    for (0..6) |i| try nums.append(a, .{ .number = @floatFromInt(i * 10) });

    var contiguous = try nums.sliceCopy(a, .init(1, 1, 3));
    defer contiguous.deinit(a);
    try std.testing.expect(contiguous.column == .number and contiguous.len() == 3);
    try std.testing.expectEqualSlices(f64, &.{ 10, 20, 30 }, contiguous.column.number.items);

    var reverse = try nums.sliceCopy(a, .init(5, -2, 3));
    defer reverse.deinit(a);
    try std.testing.expect(reverse.column == .number and reverse.len() == 3);
    try std.testing.expectEqualSlices(f64, &.{ 50, 30, 10 }, reverse.column.number.items);

    // Extreme steps with count == 1 must never overflow index arithmetic.
    for ([_]i64{ std.math.maxInt(i64), std.math.minInt(i64) }) |extreme| {
        var one = try nums.sliceCopy(a, .init(2, extreme, 1));
        defer one.deinit(a);
        try std.testing.expectEqualSlices(f64, &.{20}, one.column.number.items);
    }

    var empty = try nums.sliceCopy(a, .init(0, 1, 0));
    defer empty.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), empty.len());
}

test "list storage uses exact singleton capacity and bounded growth even for hostile estimates" {
    const t = std.testing;
    var result: Storage = .{};
    defer result.deinit(t.allocator);
    try result.appendList(t.allocator, .{ .view = &.{.{ .int = 4 }} });
    try t.expectEqual(1, result.column.int.capacity);
    for (1..4096) |i| {
        const value: Value = .{ .int = @intCast(i) };
        if (result.appendAvailable(value)) continue;
        const ordinary = std.ArrayList(i64).growCapacity(i + 1);
        try result.growAppend(t.allocator, value, if (i % 2 == 0) 1 else std.math.maxInt(usize));
        try t.expect(result.column.int.capacity >= i + (ordinary - i) / 2);
        try t.expect(result.column.int.capacity <= ordinary);
    }
    try result.growAppend(t.allocator, .{ .number = -0.0 }, std.math.maxInt(usize));
    try t.expectEqual(4097, result.len());
    try t.expectEqual(4, result.get(0).int);
    try t.expectEqual(4095, result.get(4095).int);
    try t.expect(std.math.signbit(result.get(4096).number));
}
