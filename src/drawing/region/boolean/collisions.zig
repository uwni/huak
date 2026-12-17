// Ported from Paper.js v0.16.0 src/util/CollisionDetection.js.
// Copyright (c) 2011–2020 Jürg Lehni & Jonathan Puckey. MIT license.
const std = @import("std");
const types = @import("types.zig");
const geometry = @import("../../geometry.zig");
const Allocator = types.Allocator;
const Bounds = geometry.BBox;

/// Bounds in sweep order. Store coordinates with the source index so
/// scanning neighbors never follows a permutation back into the input.
const Interval = struct {
    low: f64,
    high: f64,
    min: f64,
    max: f64,
    index: usize,

    fn init(box: Bounds, index: usize, axis: usize) Interval {
        return .{ .low = box.low(axis), .high = box.high(axis), .min = box.low(1 - axis), .max = box.high(1 - axis), .index = index };
    }

    fn less(_: void, a: Interval, b: Interval) bool {
        return a.low < b.low;
    }
};

/// The two consumers walk the same immutable, source-ordered adjacency
/// rows. One offset per row and one index per actual candidate.
pub const Candidates = struct {
    offsets: []const usize,
    indices: []const usize,

    pub fn len(self: Candidates) usize {
        return self.offsets.len - 1;
    }

    pub fn row(self: Candidates, i: usize) []const usize {
        return self.indices[self.offsets[i]..self.offsets[i + 1]];
    }

    fn deinit(self: Candidates, allocator: Allocator) void {
        allocator.free(self.indices);
        allocator.free(self.offsets);
    }
};

const Writer = struct {
    ends: []usize,
    indices: ?[]usize = null,

    inline fn put(self: Writer, i: usize, j: usize) void {
        if (self.indices) |indices| {
            self.ends[i] -= 1;
            indices[self.ends[i]] = j;
        } else self.ends[i] += 1;
    }
};

/// For an earlier interval i, the original active set contains i at j
/// exactly while j.low - epsilon <= i.high. In increasing low order this
/// is one contiguous range. Keep the subtraction on the same operand
/// even for rounded ties. Check the transverse axis in the original order.
fn visit(order: []const Interval, first_len: usize, self: bool, epsilon: f64, writer: Writer) void {
    for (order, 0..) |a, i| {
        if (self) writer.put(a.index, a.index);
        const min = a.min - epsilon;
        const max = a.max + epsilon;
        for (order[i + 1 ..]) |b| {
            if (b.low - epsilon > a.high) break;
            if (b.max < min or b.min > max) continue;
            if (self) {
                writer.put(a.index, b.index);
                writer.put(b.index, a.index);
            } else if (a.index < first_len and b.index >= first_len) {
                writer.put(a.index, b.index - first_len);
            } else if (b.index < first_len and a.index >= first_len) {
                writer.put(b.index, a.index - first_len);
            }
        }
    }
}

fn sweep(allocator: Allocator, order: []Interval, first_len: usize, self: bool, epsilon: f64) !Candidates {
    // Stable sorting preserves source-index order at a tied lower bound.
    std.mem.sort(Interval, order, {}, Interval.less);
    const offsets = try allocator.alloc(usize, first_len + 1);
    errdefer allocator.free(offsets);
    @memset(offsets, 0);
    visit(order, first_len, self, epsilon, .{ .ends = offsets });
    var total: usize = 0;
    for (offsets) |*count| {
        total = std.math.add(usize, total, count.*) catch return error.OutOfMemory;
        count.* = total;
    }
    const indices = try allocator.alloc(usize, total);
    // Fill backwards so each cursor finishes at the start of its row.
    visit(order, first_len, self, epsilon, .{ .ends = offsets, .indices = indices });
    for (0..first_len) |i| std.mem.sort(usize, indices[offsets[i]..offsets[i + 1]], {}, std.sort.asc(usize));
    return .{ .offsets = offsets, .indices = indices };
}

/// Equal input slices enable symmetric self collisions. Otherwise each
/// row indexes the second input. All rows are sorted in source order.
pub fn boundsCandidates(allocator: Allocator, first: []const Bounds, second: []const Bounds, epsilon: f64, sweep_vertical: bool) !Candidates {
    if (!std.math.isFinite(epsilon) or epsilon < 0) return error.InvalidTolerance;
    const self = first.ptr == second.ptr and first.len == second.len;
    const count = if (self) first.len else std.math.add(usize, first.len, second.len) catch return error.GeometryWorkLimit;
    const order = try allocator.alloc(Interval, count);
    defer allocator.free(order);
    for (order, 0..) |*entry, index| {
        const box = if (index < first.len) first[index] else second[index - first.len];
        if (std.math.isNan(box.min.x) or std.math.isNan(box.min.y) or std.math.isNan(box.max.x) or std.math.isNan(box.max.y)) return error.NonFinite;
        if (box.min.x > box.max.x or box.min.y > box.max.y) return error.InvalidBounds;
        entry.* = .init(box, index, @intFromBool(sweep_vertical));
    }
    return sweep(allocator, order, first.len, self, epsilon);
}

/// The sort buffer dies after the sweep. Keep it outside the construction
/// arena so only the candidate rows survive into graph construction.
pub fn curveCandidates(allocator: Allocator, temporary: Allocator, sources: []const types.Source, epsilon: f64) !Candidates {
    if (!std.math.isFinite(epsilon) or epsilon < 0) return error.InvalidTolerance;
    const order = try temporary.alloc(Interval, sources.len);
    defer temporary.free(order);
    for (sources, order, 0..) |*source, *entry, index| {
        if (!source.cubic.isFinite()) return error.NonFinite;
        entry.* = .init(source.cubic.controlBounds(), index, 0);
    }
    return sweep(allocator, order, sources.len, true, epsilon);
}

test "control-bound sweep keeps touching, contained, and separated candidates" {
    const t = std.testing;
    const sources = [_]types.Source{
        .{ .cubic = .{ .p0 = .{ .x = 0, .y = 0 }, .p1 = .{ .x = 0, .y = 0 }, .p2 = .{ .x = 2, .y = 2 }, .p3 = .{ .x = 2, .y = 2 } }, .next = 0, .contour = 0, .operand = 0 },
        .{ .cubic = .{ .p0 = .{ .x = 2, .y = 1 }, .p1 = .{ .x = 2, .y = 1 }, .p2 = .{ .x = 3, .y = 3 }, .p3 = .{ .x = 3, .y = 3 } }, .next = 1, .contour = 1, .operand = 0 },
        .{ .cubic = .{ .p0 = .{ .x = 0.5, .y = 0.5 }, .p1 = .{ .x = 0.5, .y = 0.5 }, .p2 = .{ .x = 1, .y = 1 }, .p3 = .{ .x = 1, .y = 1 } }, .next = 2, .contour = 2, .operand = 1 },
        .{ .cubic = .{ .p0 = .{ .x = 5, .y = 0 }, .p1 = .{ .x = 5, .y = 0 }, .p2 = .{ .x = 6, .y = 1 }, .p3 = .{ .x = 6, .y = 1 } }, .next = 3, .contour = 3, .operand = 1 },
    };
    const actual = try curveCandidates(t.allocator, t.allocator, &sources, 0);
    defer actual.deinit(t.allocator);
    try t.expectEqualSlices(usize, &.{ 0, 1, 2 }, actual.row(0));
    try t.expectEqualSlices(usize, &.{ 0, 1 }, actual.row(1));
    try t.expectEqualSlices(usize, &.{ 0, 2 }, actual.row(2));
    try t.expectEqualSlices(usize, &.{3}, actual.row(3));
}

test "large separated control bounds retain every self candidate" {
    const t = std.testing;
    const sources = try t.allocator.alloc(types.Source, 4096);
    defer t.allocator.free(sources);
    for (sources, 0..) |*source, index| {
        const x: f64 = @floatFromInt(index * 2);
        source.* = .{ .cubic = .{ .p0 = .{ .x = x, .y = 0 }, .p1 = .{ .x = x, .y = 0 }, .p2 = .{ .x = x + 1, .y = 1 }, .p3 = .{ .x = x + 1, .y = 1 } }, .next = index, .contour = index, .operand = 0 };
    }
    const actual = try curveCandidates(t.allocator, t.allocator, sources, 0);
    defer actual.deinit(t.allocator);
    for (0..actual.len()) |index| try t.expectEqualSlices(usize, &.{index}, actual.row(index));
}

test "vertical sweep returns ray to component candidates without matching within operands" {
    const t = std.testing;
    const rays = [_]Bounds{ .{ .min = .{ .x = 1, .y = 2 }, .max = .{ .x = std.math.inf(f64), .y = 2 } }, .{ .min = .{ .x = 8, .y = 8 }, .max = .{ .x = std.math.inf(f64), .y = 8 } }, .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = std.math.inf(f64), .y = 0 } } };
    const regions = [_]Bounds{ .{ .min = .{ .x = 3, .y = 1 }, .max = .{ .x = 6, .y = 3 } }, .{ .min = .{ .x = 2, .y = 7 }, .max = .{ .x = 7, .y = 9 } }, .{ .min = .{ .x = -1, .y = -1 }, .max = .{ .x = 1, .y = 1 } } };
    const actual = try boundsCandidates(t.allocator, &rays, &regions, 0, true);
    defer actual.deinit(t.allocator);
    try t.expectEqualSlices(usize, &.{0}, actual.row(0));
    try t.expectEqualSlices(usize, &.{}, actual.row(1));
    try t.expectEqualSlices(usize, &.{2}, actual.row(2));
}

test "candidate sweep releases partially built storage on allocation failure" {
    const Exercise = struct {
        fn run(allocator: Allocator) !void {
            const boxes = [_]Bounds{ .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 3, .y = 3 } }, .{ .min = .{ .x = 1, .y = 1 }, .max = .{ .x = 4, .y = 4 } }, .{ .min = .{ .x = 2, .y = 2 }, .max = .{ .x = 5, .y = 5 } }, .{ .min = .{ .x = 8, .y = 8 }, .max = .{ .x = 9, .y = 9 } } };
            const result = try boundsCandidates(allocator, &boxes, &boxes, 1e-12, false);
            defer result.deinit(allocator);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Exercise.run, .{});
}

test "both sweep axes preserve ordered self and cross rows against all pairs" {
    const t = std.testing;
    // Dyadic grid and margin make the direct overlap oracle exact. The
    // repeated coordinates exercise ties, point boxes and nested spans.
    var boxes: [64]Bounds = undefined;
    for (&boxes, 0..) |*box, i| {
        const x = @as(f64, @floatFromInt((i * 7) % 13)) / 4;
        const y = @as(f64, @floatFromInt((i * 3) % 9)) / 4;
        box.* = .{ .min = .{ .x = x, .y = y }, .max = .{
            .x = x + @as(f64, @floatFromInt(i % 4)) / 2,
            .y = y + @as(f64, @floatFromInt(i % 5)) / 2,
        } };
    }
    const Input = struct { a: []const Bounds, b: []const Bounds };
    for ([_]Input{
        .{ .a = &boxes, .b = &boxes },
        .{ .a = boxes[0..25], .b = boxes[25..] },
        .{ .a = boxes[0..17], .b = &boxes },
        .{ .a = &.{}, .b = &boxes },
        .{ .a = &boxes, .b = &.{} },
        .{ .a = &.{}, .b = &.{} },
    }) |input| {
        for ([_]bool{ false, true }) |vertical| {
            for ([_]f64{ 0, 0.25 }) |epsilon| {
                const actual = try boundsCandidates(t.allocator, input.a, input.b, epsilon, vertical);
                defer actual.deinit(t.allocator);
                try t.expectEqual(input.a.len, actual.len());
                for (input.a, 0..) |a, i| {
                    var expected: [boxes.len]usize = undefined;
                    var n: usize = 0;
                    for (input.b, 0..) |b, j| {
                        if (!a.overlaps(b, epsilon)) continue;
                        expected[n] = j;
                        n += 1;
                    }
                    try t.expectEqualSlices(usize, expected[0..n], actual.row(i));
                }
            }
        }
    }
}

test "sweep keeps the original side of a half-ulp comparison" {
    const t = std.testing;
    // At a tie, b.low - epsilon and a.high + epsilon round to the
    // even neighbor. Moving the margin to the other side flips the test.
    const boxes = [_]Bounds{
        Bounds.fromPoint(.{ .x = 1, .y = 0 }),
        Bounds.fromPoint(.{ .x = 0x1.0000000000001p0, .y = 0 }),
        Bounds.fromPoint(.{ .x = 0x1.0000000000002p0, .y = 0 }),
    };
    const horizontal = try boundsCandidates(t.allocator, &boxes, &boxes, 0x1p-53, false);
    defer horizontal.deinit(t.allocator);
    try t.expectEqualSlices(usize, &.{ 0, 1 }, horizontal.row(1));
    // All primary coordinates now tie. The transverse comparison
    // expands the earlier box in the original source order.
    const vertical = try boundsCandidates(t.allocator, &boxes, &boxes, 0x1p-53, true);
    defer vertical.deinit(t.allocator);
    try t.expectEqualSlices(usize, &.{ 1, 2 }, vertical.row(1));
}

test "invalid sweep input is rejected before building rows" {
    const t = std.testing;
    const bad = [_]Bounds{.{ .min = .{ .x = 1, .y = 0 }, .max = .zero }};
    const nan = [_]Bounds{Bounds.fromPoint(.{ .x = 1, .y = std.math.nan(f64) })};
    try t.expectError(error.InvalidBounds, boundsCandidates(t.allocator, &bad, &.{}, 0, true));
    try t.expectError(error.NonFinite, boundsCandidates(t.allocator, &.{}, &nan, 0, false));
    for ([_]f64{ -1, std.math.inf(f64), std.math.nan(f64) }) |epsilon|
        try t.expectError(error.InvalidTolerance, boundsCandidates(t.allocator, &.{}, &.{}, epsilon, false));
}
