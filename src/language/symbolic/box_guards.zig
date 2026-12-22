//! Active comparison guards carried along BoxCover control-flow edges.
//! Guards stay symbolic until an unconstrained check fails, then materialize
//! into Bernstein polynomials for Lagrangian proofs or guarded domain checks.
const logic = @import("boolean.zig");
const expr = @import("../../drawing/expr.zig");
const constrained = @import("../../drawing/algebra.zig").constrained;
const Scalar = expr.Bounds(2).Value;
const GuardConstraint = expr.Bounds(2).GuardConstraint;
const Guard = Scalar.Guard;
const Constrained = Scalar.Constrained;
const Pass = @import("color_graph.zig").Conditional(2).Bounds;

pub const Fact = packed struct(u16) {
    id: u15,
    truth: bool,

    pub inline fn init(id: logic.Id, truth: bool) ?Fact {
        if (id > std.math.maxInt(u15)) return null;
        return .{ .id = @intCast(id), .truth = truth };
    }
};

const std = @import("std");

pub const GuardSet = struct {
    items: [constrained.max_guards]Fact = undefined,
    len: u8 = 0,

    /// Returns null iff the new fact contradicts an already active fact.
    pub fn with(self: GuardSet, id: logic.Id, truth: bool) ?GuardSet {
        const fact = Fact.init(id, truth) orelse return self;
        for (self.items[0..self.len]) |existing| {
            if (existing.id == fact.id) return if (existing.truth == fact.truth) self else null;
        }
        var updated = self;
        if (updated.len < constrained.max_guards) {
            updated.items[updated.len] = fact;
            updated.len += 1;
        }
        return updated;
    }

    /// Keep only facts shared with identical polarity by both incoming edges.
    pub fn intersect(self: *GuardSet, other: GuardSet) void {
        var keep: u8 = 0;
        for (self.items[0..self.len]) |a| {
            for (other.items[0..other.len]) |b| {
                if (a.id == b.id and a.truth == b.truth) {
                    self.items[keep] = a;
                    keep += 1;
                    break;
                }
            }
        }
        self.len = keep;
    }
};

pub const Materialized = struct {
    constraints: [constrained.max_guards]GuardConstraint = undefined,
    polys: [constrained.max_guards]Guard = undefined,
    len: usize = 0,
    empty: bool = false,

    pub fn slice(self: *const Materialized) []const GuardConstraint {
        return self.constraints[0..self.len];
    }

    pub fn guards(self: *const Materialized) []const Guard {
        return self.polys[0..self.len];
    }
};

pub const LazyGuards = struct {
    relations: []const ?expr.Id,
    set: GuardSet,
    pass: *const Pass,
    cached: ?*const Materialized = null,

    pub fn materializeInto(self: *const LazyGuards, out: *Materialized) *const Materialized {
        if (self.cached) |ptr| return ptr;
        out.* = materialize(self.relations, self.set, self.pass);
        return out;
    }
};

pub fn materialize(relations: []const ?expr.Id, set: GuardSet, pass: *const Pass) Materialized {
    var out: Materialized = .{};
    if (set.len == 0) return out;
    const p = pass.scalars.bindings.program;
    for (set.items[0..set.len]) |fact| {
        const rel_id = relations[fact.id] orelse continue;
        const r = p.relation(rel_id) catch continue;
        const op: expr.Comparison = if (fact.truth) r.op else switch (r.op) {
            .equal => .not_equal,
            .not_equal => .equal,
            .less => .greater_equal,
            .less_equal => .greater,
            .greater => .less_equal,
            .greater_equal => .less,
        };
        if (op == .not_equal) continue;

        const left_lit = p.nodes[r.left.index].comparisonLiteral() catch continue;
        const right_lit = p.nodes[r.right.index].comparisonLiteral() catch continue;
        var lit_a: Scalar = undefined;
        var lit_b: Scalar = undefined;
        const a: *const Scalar = if (left_lit) |x| blk: {
            lit_a.setConstant(x);
            break :blk &lit_a;
        } else pass.scalars.cache.getPtr(r.left.index) orelse continue;
        const b: *const Scalar = if (right_lit) |x| blk: {
            lit_b.setConstant(x);
            break :blk &lit_b;
        } else pass.scalars.cache.getPtr(r.right.index) orelse continue;
        if (a.estimated or b.estimated) continue;

        const left_idx: ?u32 = if (left_lit == null) r.left.index else null;
        const right_idx: ?u32 = if (right_lit == null) r.right.index else null;
        switch (op) {
            .less, .less_equal => appendGuard(&out, a, b, left_idx, right_idx, left_lit, right_lit, op == .less),
            .greater, .greater_equal => appendGuard(&out, b, a, right_idx, left_idx, right_lit, left_lit, op == .greater),
            .equal => {
                appendGuard(&out, a, b, left_idx, right_idx, left_lit, right_lit, false);
                appendGuard(&out, b, a, right_idx, left_idx, right_lit, left_lit, false);
            },
            .not_equal => unreachable,
        }
        if (out.empty) return out;
    }
    if (out.len > 1 and Constrained.isEmpty(out.guards())) out.empty = true;
    return out;
}

fn appendGuard(out: *Materialized, low: *const Scalar, high: *const Scalar, low_idx: ?u32, high_idx: ?u32, low_const: ?f64, high_const: ?f64, strict: bool) void {
    var diff: @TypeOf(low.poly) = undefined;
    low.poly.copyInto(&diff);
    diff.combine(.subtract, &high.poly) catch return;
    const g: Guard = .{ .poly = diff, .strict = strict };
    if (g.impossible()) {
        out.empty = true;
        return;
    }
    if (g.redundant() or out.len >= constrained.max_guards) return;
    out.polys[out.len] = g;
    out.constraints[out.len] = .{
        .le_left = low_idx,
        .le_right = high_idx,
        .le_left_const = low_const,
        .le_right_const = high_const,
        .guard = g,
    };
    out.len += 1;
}
