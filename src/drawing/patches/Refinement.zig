//! Choose a split in the integer parameter lattice. The two triangle
//! planes are local to each trial cell, even where their samples coincide.
const std = @import("std");
const g = @import("../geometry.zig");
const patches = @import("../patches.zig");
const Refinement = @This();

points: *const [16]g.Point,
values: *const [16]f64,
free: ?*const patches.Outline,

/// Cells span powers of two and keep at least two lattice steps in
/// each direction, so their centers are also lattice points.
pub const lattice: u32 = 128;
pub const Cell = struct {
    patch: u32,
    i: u32 = 0,
    j: u32 = 0,
    wide: u32 = lattice,
    high: u32 = lattice,

    pub fn canSplit(cell: Cell) bool {
        return cell.wide > 2 or cell.high > 2;
    }

    fn half(cell: Cell, comptime axis: u1, k: u1) Cell {
        var part = cell;
        if (axis == 0) {
            part.wide /= 2;
            part.i += k * part.wide;
        } else {
            part.high /= 2;
            part.j += k * part.high;
        }
        return part;
    }
};

pub const Pending = struct { cell: Cell, err: f64 };

pub fn root(self: Refinement, patch: u32) Pending {
    const cell: Cell = .{ .patch = patch };
    return .{ .cell = cell, .err = self.cellError(cell, {}) };
}

pub fn split(self: Refinement, cell: Cell) [2]Pending {
    if (cell.high <= 2) return self.halves(cell, 0, {});
    if (cell.wide <= 2) return self.halves(cell, 1, {});
    return self.choose(cell);
}

/// Two trials cover a 9x5 and a 5x9 grid. Their intersection is the
/// parent's 5x5 grid, including both sibling seams. Only this comparison
/// owns the shared samples. No per-cell storage survives it.
noinline fn choose(self: Refinement, cell: Cell) [2]Pending {
    var shared: Shared = .{};
    const u = self.halves(cell, 0, &shared);
    const v = self.halves(cell, 1, &shared);
    return if (@max(v[0].err, v[1].err) < @max(u[0].err, u[1].err)) v else u;
}

fn halves(self: Refinement, cell: Cell, comptime axis: u1, shared: anytype) [2]Pending {
    var result: [2]Pending = undefined;
    for (&result, 0..) |*entry, k| {
        const part = cell.half(axis, @intCast(k));
        const trial = if (@TypeOf(shared) == void) {} else Trial{ .shared = shared, .axis = axis, .start = 2 * k };
        entry.* = .{ .cell = part, .err = self.cellError(part, trial) };
    }
    return result;
}

const Shared = struct {
    ready: u32 = 0,
    samples: [25]patches.Sample = undefined,
};

const Trial = struct {
    shared: *Shared,
    axis: u1,
    start: usize,

    inline fn index(self: Trial, m: usize, n: usize) ?usize {
        const k = if (self.axis == 0) m else n;
        if (k % 2 != 0) return null;
        const p = self.start + k / 2;
        return if (self.axis == 0) 5 * p + n else 5 * m + p;
    }
};

const Grid = struct {
    u: f64,
    v: f64,
    du: f64,
    dv: f64,

    inline fn sample(grid: Grid, field: Refinement, trial: anytype, m: usize, n: usize) patches.Sample {
        const i = if (@TypeOf(trial) != void) trial.index(m, n) else null;
        const u = grid.u + grid.du * @as(f64, @floatFromInt(m));
        const v = grid.v + grid.dv * @as(f64, @floatFromInt(n));
        if (i) |at| {
            const bit = @as(u32, 1) << @intCast(at);
            if (trial.shared.ready & bit == 0) {
                trial.shared.samples[at] = patches.evaluate(field.points, field.values, u, v);
                trial.shared.ready |= bit;
            }
            return trial.shared.samples[at];
        }
        return patches.evaluate(field.points, field.values, u, v);
    }
};

/// Estimate the field error on two planes at a 5 by 5 grid of samples.
/// Each child may have different planes or be entirely degenerate.
fn cellError(self: Refinement, cell: Cell, trial: anytype) f64 {
    const scale = 1.0 / @as(f64, @floatFromInt(lattice));
    const grid: Grid = .{
        .u = @as(f64, @floatFromInt(cell.i)) * scale,
        .v = @as(f64, @floatFromInt(cell.j)) * scale,
        .du = @as(f64, @floatFromInt(cell.wide)) * (scale / 4),
        .dv = @as(f64, @floatFromInt(cell.high)) * (scale / 4),
    };
    const a = grid.sample(self, trial, 0, 0);
    const c = grid.sample(self, trial, 4, 4);
    const first = Plane.through(a, grid.sample(self, trial, 4, 0), c);
    const second = Plane.through(a, c, grid.sample(self, trial, 0, 4));
    if (first == null and second == null) return 0;
    var worst: f64 = 0;
    for (0..5) |m| for (0..5) |n| {
        if ((m == 0 or m == 4) and (n == 0 or n == 4)) continue;
        const sample = grid.sample(self, trial, m, n);
        if (self.free) |band| if (band.near(sample.point)) continue;
        // The triangle holding the sample in the plane, else the one
        // holding it in parameters.
        const plane = if (first != null and first.?.contains(sample.point))
            first.?
        else if (second != null and second.?.contains(sample.point))
            second.?
        else if (m >= n)
            first orelse second.?
        else
            second orelse first.?;
        worst = @max(worst, @abs(plane.at(sample.point) - sample.value));
    };
    return worst;
}

/// The affine function of the plane through three samples' values.
pub const Plane = struct {
    origin: g.Point,
    value: f64,
    gradient: g.Point,
    first: g.Point,
    second: g.Point,
    area: f64,

    /// Null for a triangle without area.
    pub fn through(a: patches.Sample, b: patches.Sample, c: patches.Sample) ?Plane {
        const first = b.point.sub(a.point);
        const second = c.point.sub(a.point);
        const area = first.cross(second);
        if (!(@abs(area) > 1e-12 * (first.dot(first) + second.dot(second)))) return null;
        const rise = [2]f64{ b.value - a.value, c.value - a.value };
        return .{
            .origin = a.point,
            .value = a.value,
            .gradient = .{ .x = (rise[0] * second.y - rise[1] * first.y) / area, .y = (rise[1] * first.x - rise[0] * second.x) / area },
            .first = first,
            .second = second,
            .area = area,
        };
    }

    pub fn at(self: Plane, point: g.Point) f64 {
        return self.value + self.gradient.dot(point.sub(self.origin));
    }

    pub fn contains(self: Plane, point: g.Point) bool {
        const offset = point.sub(self.origin);
        const b = offset.cross(self.second) / self.area;
        const c = self.first.cross(offset) / self.area;
        return b >= -1e-9 and c >= -1e-9 and b + c <= 1 + 1e-9;
    }
};

test "subdivision trials reuse only coincident samples on a rectangular subcell" {
    var points: [16]g.Point = undefined;
    var values: [16]f64 = undefined;
    for (&points, &values, 0..) |*p, *v, k| {
        const x: f64 = @floatFromInt(k / 4);
        const y: f64 = @floatFromInt(k % 4);
        p.* = .{ .x = x + y * 0.25, .y = y + x * y * 0.1 };
        v.* = x * x + 3 * x * y - y * y * y;
    }
    const field: Refinement = .{ .points = &points, .values = &values, .free = null };
    const cell: Cell = .{ .patch = 1, .i = 32, .j = 16, .wide = 32, .high = 8 };
    var shared: Shared = .{};
    inline for (0..2) |axis| {
        try std.testing.expectEqualDeep(field.halves(cell, axis, {}), field.halves(cell, axis, &shared));
        try std.testing.expectEqual((1 << 25) - 1, shared.ready);
    }
}
