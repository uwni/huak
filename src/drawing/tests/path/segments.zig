//! Storage invariants, borrowed ranges, failed growth and packed geometry.
const std = @import("std");
const t = std.testing;
const Path = @import("../../path/Path.zig");
const Segments = Path.Segments;
const View = Path.View;
const geometry = @import("../../geometry.zig");
const a = t.allocator;
const commands = [_]Path.Segment{
    .{ .move = .{ .x = -0.0, .y = 0 } },
    .{ .line = .{ .x = 2, .y = 1 } },
    .{ .cubic = .{ .c1 = .{ .x = 3, .y = 2 }, .c2 = .{ .x = 4, .y = 3 }, .end = .{ .x = 5, .y = 0 } } },
    .{ .arc = .{ .center = .zero, .u = .{ .x = 5, .y = 0 }, .v = .{ .x = 0, .y = 5 }, .start = .{ .x = 5, .y = 0 }, .end = .{ .x = 0, .y = -5 }, .circle_radius = 5, .sweep = -Path.Arc.quarter } },
    .close,
};
const literal = View.literal(&commands);

test "mixed commands preserve native values with one index word plus exact scalar widths" {
    try t.expectEqual(@as(usize, 4), @sizeOf(View.Command));
    try t.expectEqual(@as(usize, 22), literal.scalarCount());
    try t.expectEqual(@as(usize, 5 * 4 + 22 * 8), literal.byteSize());
    var bank: Segments = .empty;
    defer bank.deinit(a);
    try bank.reserveKinds(a, .{ .move = 1, .line = 1, .cubic = 1, .arc = 1, .close = 1 });
    for (commands) |command| bank.appendAssumeCapacity(command);
    try t.expectEqual(literal.byteSize(), bank.allocatedBytes());
    try t.expect(bank.eql(literal));
    try t.expect(std.math.signbit(bank.get(0).move.x));
    var it = bank.iterator();
    for (commands, 0..) |expected, i| {
        try t.expectEqual(@as(Path.Tag, expected), bank.tag(i));
        try t.expectEqualDeep(expected, bank.get(i));
        try t.expectEqualDeep(expected, it.next().?);
        try t.expectEqual(literal.endPoint(i), bank.endPoint(i));
    }
    try t.expect(it.next() == null and bank.endPoint(4) == null);
    try t.expectEqual(commands[3].arc, bank.view().payload(3, .arc));
    try t.expectEqual(@as(usize, 1), bank.count(.arc));
    try t.expect(!bank.slice(0, 3).contains(.arc));
    try t.expect(bank.sameStart(bank.slice(0, 2)));
    try t.expect(!bank.slice(0, 2).overlaps(bank.slice(2, 5)));
    try t.expect(bank.slice(1, 4).overlaps(bank.slice(3, 5)));
    const nested = bank.slice(1, 5).slice(1, 3);
    try t.expect(nested.eql(literal.slice(2, 4)));
    const copy = try nested.dupe(a);
    defer copy.free(a);
    try t.expect(!nested.overlaps(copy) and copy.eql(nested));
    try t.expectEqual(@as(usize, 18), copy.scalarCount());
    try t.expect(copy.slice(1, 1).eql(.empty));
    const empty = try View.empty.dupe(a);
    defer empty.free(a);
}

test "a borrowed subrange remains a compact editable copy after its owner is released" {
    var owner: Segments = .empty;
    try owner.appendSlice(a, &commands);
    var borrowed = Path.borrowed(a, owner.view());
    var copy = try borrowed.clone(a);
    defer copy.deinit();
    try t.expect(borrowed.segments.isBorrowed());
    try t.expectEqual(@as(usize, 0), borrowed.segments.allocatedBytes());
    borrowed.deinit();
    try t.expect(owner.eql(literal));
    owner.deinit(a);
    try t.expect(copy.segments.eql(literal));
    try t.expect(!copy.open and !copy.segments.isBorrowed());
    try copy.transform(.translation(7, 3));
    try t.expectEqual(geometry.Point{ .x = 7, .y = 3 }, copy.segments.get(0).move);
    var empty = Path.borrowed(a, .empty);
    try t.expect(empty.segments.isBorrowed());
    empty.deinit();
}

test "self append relocates an interior range then truncates without copying the suffix" {
    var moving = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const alloc = moving.allocator();
    var bank: Segments = .empty;
    defer bank.deinit(alloc);
    try bank.reserveFor(alloc, literal);
    bank.appendViewAssumeCapacity(literal);
    try bank.appendView(alloc, bank.slice(1, 5));
    try t.expect(bank.slice(0, 5).eql(literal));
    try t.expect(bank.slice(5, 9).eql(literal.slice(1, 5)));
    try t.expect(bank.pop().? == .close);
    bank.truncate(3);
    try t.expectEqual(@as(usize, 10), bank.scalarCount());
    bank.appendViewAssumeCapacity(literal.slice(3, 5));
    try t.expect(bank.eql(literal));
    try bank.appendView(alloc, bank.view());
    try t.expect(bank.slice(5, 10).eql(literal));
    bank.clearRetainingCapacity();
    try t.expect(bank.pop() == null);
    try t.expectEqual(@as(usize, 0), bank.scalarCount());
}

test "changes of command kind preserve the suffix across growth, shrink and equal widths" {
    var bank: Segments = .empty;
    defer bank.deinit(a);
    try bank.reserveFor(a, literal);
    bank.appendViewAssumeCapacity(literal);
    try bank.replace(a, 1, commands[3]);
    try t.expectEqual(@as(usize, 32), bank.scalarCount());
    try t.expect(bank.slice(2, 5).eql(literal.slice(2, 5)));
    try bank.replace(a, 1, .close);
    try t.expectEqual(@as(usize, 20), bank.scalarCount());
    try t.expect(bank.slice(2, 5).eql(literal.slice(2, 5)));
    try bank.replace(a, 1, commands[0]);
    try bank.replace(a, 1, commands[1]);
    try t.expect(bank.eql(literal));
    bank.set(1, .{ .line = .zero });
    try t.expectEqual(geometry.Point.zero, bank.get(1).line);
}

test "failed growth and exhausted budgets preserve both columns and existing borrows" {
    var tracker = t.FailingAllocator.init(a, .{ .fail_index = 1, .resize_fail_index = 0 });
    const alloc = tracker.allocator();
    var bank: Segments = .empty;
    defer bank.deinit(alloc);
    try bank.reserveFor(alloc, literal);
    bank.appendViewAssumeCapacity(literal);
    const old = bank.view();
    const live = bank.allocatedBytes();
    try t.expectError(error.OutOfMemory, bank.appendView(alloc, bank.slice(1, 4)));
    try t.expectError(error.OutOfMemory, bank.replace(alloc, 1, commands[3]));
    try t.expectError(error.OutOfMemory, bank.append(alloc, .close));
    try t.expectError(error.OutOfMemory, bank.reserveBounded(alloc, literal, bank.minimumGrowth(literal) - 1));
    try t.expect(bank.sameStart(old) and bank.eql(literal));
    try t.expectEqual(live, bank.allocatedBytes());
    try t.expectEqual(std.math.maxInt(usize), Segments.bytesFor(std.math.maxInt(usize), 1));
    try t.expectEqual(std.math.maxInt(usize), Segments.bytesFor(1, std.math.maxInt(usize)));
    try t.expectError(error.OutOfMemory, bank.reserve(alloc, std.math.maxInt(usize), 0));
    try t.expectError(error.OutOfMemory, bank.reserve(alloc, 0, std.math.maxInt(usize)));
    try t.expect(bank.sameStart(old) and bank.eql(literal));
}

test "exact size and bounded growth count the actual allocation on short and mixed paths" {
    var tracker = t.FailingAllocator.init(a, .{});
    const alloc = tracker.allocator();
    var rect = try Path.rectangle(alloc, .zero, 5, 3);
    defer rect.deinit();
    try t.expectEqual(@as(usize, 84), rect.segments.allocatedBytes());
    try t.expectEqual(@as(usize, 1), tracker.alloc_index);
    try t.expectEqual(tracker.allocated_bytes - tracker.freed_bytes, rect.segments.byteSize());
    const budget = rect.segments.minimumGrowth(literal);
    try rect.segments.reserveBounded(alloc, literal, budget);
    rect.segments.appendViewAssumeCapacity(literal);
    try t.expectEqual(tracker.allocated_bytes - tracker.freed_bytes, rect.segments.byteSize());
    try t.expectEqual(rect.segments.byteSize(), rect.segments.allocatedBytes());
    try t.expectEqual(@as(usize, 84) + budget, rect.segments.allocatedBytes());
    var circle = try Path.circle(a, .zero, 4);
    defer circle.deinit();
    var polynomial = try Path.cubicCircle(a, .zero, 4);
    defer polynomial.deinit();
    try t.expectEqual(@as(usize, 424), circle.segments.allocatedBytes());
    try t.expectEqual(@as(usize, 232), polynomial.segments.allocatedBytes());
}
