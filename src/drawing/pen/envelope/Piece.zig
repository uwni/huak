//! One envelope work item. Ordinary lines and cubics carry just their
//! control polygon and flags. Arcs share a dense table per trace, addressed
//! by index so splits can grow the table without invalidating copied pieces.
const std = @import("std");
const g = @import("../../geometry.zig");
const Arc = @import("../../path/Path.zig").Arc;
const Piece = @This();

pub const Arcs = std.ArrayList(Arc);
const none = std.math.maxInt(u32);

curve: g.Cubic,
cubic: bool,
arc_index: u32 = none,

pub fn fromArc(allocator: std.mem.Allocator, arcs: *Arcs, a: Arc) std.mem.Allocator.Error!Piece {
    if (arcs.items.len >= none) return error.OutOfMemory;
    const index: u32 = @intCast(arcs.items.len);
    try arcs.append(allocator, a);
    return .{ .curve = a.cubic(), .cubic = true, .arc_index = index };
}

pub fn arc(self: Piece, arcs: []const Arc) ?Arc {
    return if (self.arc_index == none) null else arcs[self.arc_index];
}

test "the arc index fits with the cubic flag and survives dense table growth" {
    const t = std.testing;
    try t.expect(@sizeOf(Piece) <= @sizeOf(g.Cubic) + @sizeOf(u64));
    var arcs: Arcs = .empty;
    defer arcs.deinit(t.allocator);
    const line: Piece = .{ .curve = .line(.zero, .{ .x = 2, .y = 3 }), .cubic = false };
    try t.expect(line.arc(arcs.items) == null);
    try t.expectEqual(@as(usize, 0), arcs.capacity);
    const unit: Arc = .{
        .center = .zero,
        .start = .{ .x = 1, .y = 0 },
        .end = .{ .x = 0, .y = 1 },
        .u = .{ .x = 1, .y = 0 },
        .v = .{ .x = 0, .y = 1 },
        .sweep = Arc.quarter,
    };
    const first = try fromArc(t.allocator, &arcs, unit);
    const capacity = arcs.capacity;
    for (0..capacity) |_| _ = try fromArc(t.allocator, &arcs, unit.reversed());
    try t.expect(arcs.capacity > capacity);
    try t.expectEqual(unit, first.arc(arcs.items).?);
    try t.expect(line.arc(arcs.items) == null);
}
