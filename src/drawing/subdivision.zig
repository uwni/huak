//! Parameter subdivision. Positions and the incidence of corners are
//! independent of field values, traversal order, storage and stopping rules.
const std = @import("std");

pub fn Axes(comptime dim: usize, comptime T: type) type {
    return switch (dim) {
        1 => T,
        2 => [2]T,
        else => @compileError("expected one or two parameter axes"),
    };
}

/// Finite ordered endpoints. The caller decides whether a rounded
/// endpoint means a failed proof, an exhausted axis or a precision error.
pub inline fn midpoint(lo: f64, hi: f64) f64 {
    return if (std.math.isFinite(hi - lo)) lo + (hi - lo) * 0.5 else (lo + hi) * 0.5;
}

/// Closed children share their cut exactly. An axis with no interior
/// binary64 value cannot be refined, including a collapsed axis.
pub inline fn bisect(comptime dim: usize, box: anytype, axis: u1) ?[2]@TypeOf(box) {
    const span = if (dim == 1) box else box[axis];
    const mid = midpoint(span.lo, span.hi);
    if (!(span.lo < mid and mid < span.hi)) return null;
    var parts = [2]@TypeOf(box){ box, box };
    if (dim == 1) {
        parts[0].hi = mid;
        parts[1].lo = mid;
    } else {
        parts[0][axis].hi = mid;
        parts[1][axis].lo = mid;
    }
    return parts;
}

/// Tensor corners in boundary order. A mesh with opposite winding can
/// transpose the axes. Child enumeration is a separate, row-major order.
pub const corners = [4][2]u1{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 } };
pub const quadrants = [4][2]u1{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } };

/// Endpoints of the two edges parallel to axis, ordered by the other
/// coordinate. The low child replaces the high end, and vice versa.
pub fn edges(comptime axis: u1) [2][2]u2 {
    var pairs: [2][2]u2 = undefined;
    for (corners, 0..) |c, i| pairs[c[1 - axis]][c[axis]] = @intCast(i);
    return pairs;
}

/// Enumerate the children of a rectangle in increasing v, then u.
/// The uncut direction keeps its whole interval.
pub const Split = struct {
    u: bool = false,
    v: bool = false,

    pub inline fn children(self: Split) []const [2]u1 {
        if (self.u and self.v) return &quadrants;
        if (self.u) return quadrants[0..2];
        if (self.v) return &.{ quadrants[0], quadrants[2] };
        return &.{};
    }
};

/// Per-axis grid lines. In an uncut direction only the first interval
/// is used. Neither grid coordinates nor corners depend on the field type.
pub const Grid = struct {
    u: [3]f64,
    v: [3]f64,

    pub inline fn lines(lo: f64, hi: f64, mid: f64, active: bool) [3]f64 {
        return .{ lo, if (active) mid else hi, hi };
    }

    pub inline fn child(grid: *const Grid, at: [2]u1) [2][2]f64 {
        const i: usize = at[0];
        const j: usize = at[1];
        return .{ grid.u[i..][0..2].*, grid.v[j..][0..2].* };
    }
};

test "parameter subdivision keeps exact shared endpoints and detects exhausted axes" {
    const R = struct { lo: f64, hi: f64 };
    const max = std.math.floatMax(f64);
    const span: R = .{ .lo = -max, .hi = max };
    const narrow: R = .{ .lo = 1, .hi = std.math.nextAfter(f64, 1, 2) };
    const line = bisect(1, span, 0).?;
    try std.testing.expectEqual(0, line[0].hi);
    try std.testing.expectEqual(line[0].hi, line[1].lo);
    inline for (0..2) |axis| {
        var box: Axes(2, R) = @splat(narrow);
        box[axis] = span;
        try std.testing.expectEqual(null, bisect(2, box, 1 - axis));
        const halves = bisect(2, box, axis).?;
        for (line, halves) |part, child| {
            try std.testing.expectEqualDeep(part, child[axis]);
            try std.testing.expectEqualDeep(narrow, child[1 - axis]);
        }
    }
}

test "child order and edges have distinct parameter conventions" {
    const t = std.testing;
    try t.expectEqualDeep([2][2]u2{ .{ 0, 3 }, .{ 1, 2 } }, edges(0));
    try t.expectEqualDeep([2][2]u2{ .{ 0, 1 }, .{ 3, 2 } }, edges(1));
    for ([_]bool{ false, true }) |u| for ([_]bool{ false, true }) |v| {
        const cells = (Split{ .u = u, .v = v }).children();
        if (!u and !v) {
            try t.expectEqual(0, cells.len);
            continue;
        }
        var count: usize = 0;
        for (0..if (v) @as(usize, 2) else 1) |j| for (0..if (u) @as(usize, 2) else 1) |i| {
            try t.expectEqual(i, cells[count][0]);
            try t.expectEqual(j, cells[count][1]);
            count += 1;
        };
        try t.expectEqual(count, cells.len);
    };
}
