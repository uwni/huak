//! Enclosures for the executed scalar DAG. Follow the original operation
//! order, including rounding at each node. A box spanning a forbidden
//! input is bisected by the caller, never interpreted as evidence of a root.
const std = @import("std");
const algebra = @import("../algebra.zig");
const expr = @import("../expr.zig");
const units = @import("../units.zig");
const inf = std.math.inf(f64);
pub const Error = error{ Unsupported, ExpressionLimit, Subdivide, NonFinite };

/// The truth can be forced even when equality is possible but not certain.
/// Cuts that need the exact order must refine a decision with a null order.
pub const Decision = struct {
    truth: bool,
    order: ?std.math.Order,

    pub fn exact(op: expr.Comparison, order: std.math.Order) Decision {
        return .{ .truth = op.matches(order), .order = order };
    }
};

pub const Range = struct {
    lo: f64,
    hi: f64,

    /// Compare the original values, never a rounded subtraction. At a
    /// shared endpoint the two possible orders must agree on the truth.
    pub inline fn compare(a: Range, op: expr.Comparison, b: Range) ?Decision {
        if (a.hi < b.lo) return .exact(op, .lt);
        if (a.lo > b.hi) return .exact(op, .gt);
        if (a.lo == a.hi and b.lo == b.hi) return .exact(op, .eq);
        const eq = op.matches(.eq);
        if ((a.hi == b.lo and op.matches(.lt) == eq) or
            (a.lo == b.hi and op.matches(.gt) == eq)) return .{ .truth = eq, .order = null };
        return null;
    }

    pub fn point(x: f64) Range {
        return .{ .lo = x, .hi = x };
    }

    pub fn hull(a: f64, b: f64) Range {
        return .{ .lo = @min(a, b), .hi = @max(a, b) };
    }

    pub fn unary(op: units.Unary, a: Range) Error!Range {
        if (a.lo == a.hi) return point(op.scalar(a.lo) catch return error.Subdivide);
        switch (op) {
            .sin, .cos => {
                // |f'| <= 1. Enclose from both ends, with rounding slack
                // for libm and the interval operations. Leaves use the VM.
                if (a.hi - a.lo >= 2) return .{ .lo = -1, .hi = 1 };
                const l = op.scalar(a.lo) catch return error.Subdivide;
                const h = op.scalar(a.hi) catch return error.Subdivide;
                const d = std.math.nextAfter(f64, a.hi - a.lo, inf);
                const slack = 8 * std.math.floatEps(f64) * @max(@abs(l), @abs(h), d);
                return .{ .lo = @max(-1, @max(l, h) - d - slack), .hi = @min(1, @min(l, h) + d + slack) };
            },
            .abs => if (a.lo <= 0 and a.hi >= 0) return .{ .lo = 0, .hi = @max(-a.lo, a.hi) },
            else => {},
        }
        return hull(op.scalar(a.lo) catch return error.Subdivide, op.scalar(a.hi) catch return error.Subdivide);
    }

    pub fn binary(op: units.Arithmetic, a: Range, b: Range) Error!Range {
        if (op == .remainder) return error.Unsupported;
        if (op == .power and (b.lo != b.hi or @trunc(b.lo) != b.lo)) return error.Unsupported;
        if (op == .power and b.lo < 0) {
            if (a.lo <= 0 and a.hi >= 0) return error.Subdivide;
            return hull(std.math.pow(f64, a.lo, b.lo), std.math.pow(f64, a.hi, b.lo));
        }
        if (op == .divide and b.lo <= 0 and b.hi >= 0) return error.Subdivide;
        // On a sign-stable denominator the extrema occur at corners.
        // Intermediate overflow may occur next to an open pole. Retain
        // signed infinity as a bound, never as an ordinary scalar value.
        if (op == .divide) {
            const x = hull(a.lo / b.lo, a.lo / b.hi);
            const y = hull(a.hi / b.lo, a.hi / b.hi);
            if (!std.math.isFinite(a.lo) or !std.math.isFinite(a.hi) or !std.math.isFinite(b.lo) or !std.math.isFinite(b.hi)) return error.Subdivide;
            return .{ .lo = @min(x.lo, y.lo), .hi = @max(x.hi, y.hi) };
        }
        const l = op.scalar(a.lo, b.lo) catch return error.Subdivide;
        if (a.lo == a.hi and b.lo == b.hi) return point(l);
        const h = op.scalar(a.hi, b.hi) catch return error.Subdivide;
        if (op == .add) return hull(l, h);
        if (op == .power) {
            if (a.lo < 0 and a.hi > 0 and b.lo > 0 and @mod(b.lo, 2) == 0) return .{ .lo = 0, .hi = @max(l, h) };
            return hull(l, h);
        }
        const m = op.scalar(a.lo, b.hi) catch return error.Subdivide;
        const n = op.scalar(a.hi, b.lo) catch return error.Subdivide;
        if (op == .subtract) return hull(m, n);
        return .{ .lo = @min(l, h, m, n), .hi = @max(l, h, m, n) };
    }
};

/// A small direct-mapped memo table is reused across every bisection.
/// Collision only causes another charged visit, never a stale result.
pub const Evaluator = struct {
    program: expr.Program,
    variable: u32,
    remaining: *usize,
    estimated: *bool,
    /// Domain subdivision and visibility clipping can use extended bounds
    /// at an open pole. A bytecode comparison requires finite intermediates.
    extended: bool = false,
    input: Range = undefined,
    epoch: u32 = 0,
    epochs: [32]u32 = @splat(0),
    ids: [32]u32 = undefined,
    ranges: [32]Range = undefined,

    pub fn start(self: *Evaluator, box: Range) void {
        self.epoch += 1;
        self.input = box;
    }

    pub fn visit(self: *Evaluator, i: u32) Error!Range {
        const slot = i % self.ids.len;
        if (self.epochs[slot] == self.epoch and self.ids[slot] == i) return self.ranges[slot];
        if (!algebra.takeWork(self.remaining, 1)) return error.ExpressionLimit;
        const node = try self.program.analysisNode(i);
        const result: Range = switch (node.op) {
            .symbol => if (i == self.variable) self.input else return error.Unsupported,
            .integer => Range.point(@floatFromInt(node.data.integer)),
            .quantity => Range.point(node.data.number),
            .unary => |op| blk: {
                const input = try self.visit(node.data.inputs[0]);
                if (input.lo != input.hi and (op == .sin or op == .cos or op == .log or op == .log10)) self.estimated.* = true;
                break :blk try Range.unary(op, input);
            },
            .arithmetic => |op| blk: {
                if (op == .power) self.estimated.* = true;
                break :blk try Range.binary(op, try self.visit(node.data.inputs[0]), try self.visit(node.data.inputs[1]));
            },
            .extremum => |kind| blk: {
                const a = try self.visit(node.data.inputs[0]);
                const b = try self.visit(node.data.inputs[1]);
                break :blk .{ .lo = kind.apply(a.lo, b.lo), .hi = kind.apply(a.hi, b.hi) };
            },
            .relation => return error.Unsupported,
        };
        if (!self.extended and (!std.math.isFinite(result.lo) or !std.math.isFinite(result.hi))) {
            if (result.lo == result.hi) return error.NonFinite;
            return error.Subdivide;
        }
        self.ids[slot] = i;
        self.epochs[slot] = self.epoch;
        self.ranges[slot] = result;
        return result;
    }
};
