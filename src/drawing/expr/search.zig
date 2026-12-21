const std = @import("std");
const expr = @import("../expr.zig");
const algebra = @import("../algebra.zig");
const units = @import("../units.zig");
const ranges = @import("range.zig");
const Interval = expr.partition.Interval;
const Operand = expr.Operand;
const Solver = expr.Solver;
const Region = Solver.Region;

/// Only a restriction excluding zero must leave a hole between adjacent
/// floats. A square root keeps the cut and its one-sided differential data.
pub const Mode = enum { predicate, selection, clip, exclude_zero, radicand };

const Input = union(enum) {
    node: u32,
    literal: f64,

    pub fn init(p: expr.Program, v: Operand) !Input {
        const node = try v.resolve(p);
        if (try node.comparisonLiteral()) |n| return .{ .literal = n };
        return .{ .node = v.ref.index };
    }

    fn range(self: Input, ev: *ranges.Evaluator) !ranges.Range {
        return switch (self) {
            .node => |i| ev.visit(i),
            .literal => |n| ranges.Range.point(n),
        };
    }
};

pub const Test = union(enum) {
    finite,
    comparison: struct { op: expr.Comparison, other: Input, mode: Mode },
    level: units.Unary,
};

const Label = union(enum) { finite, order: ?std.math.Order, level: f64 };

const Search = struct {
    solver: *Solver,
    ev: ranges.Evaluator,
    subject: Input,
    test_: Test,
    domain: Interval,
    identical: bool = false,
    zero_start: ?f64 = null,
    regions: std.ArrayList(Region) = .empty,
    previous: ?Label = null,

    fn classify(self: *Search, a: f64, b: f64) !?Label {
        self.ev.start(.{ .lo = a, .hi = b });
        const u = try self.subject.range(&self.ev);
        switch (self.test_) {
            .finite => return .finite,
            .comparison => |test_| {
                if (self.identical) return .{ .order = .eq };
                const v = try test_.other.range(&self.ev);
                if (u.hi < v.lo) return .{ .order = .lt };
                if (u.lo > v.hi) return .{ .order = .gt };
                if (u.lo == u.hi and v.lo == v.hi) return .{ .order = .eq };
                if (test_.mode == .radicand or test_.mode == .exclude_zero) return null;
                // The predicate can be decided without proving trichotomy.
                // Keep the equality question open until a change of truth.
                const eq = test_.op.matches(.eq);
                if ((u.hi == v.lo and test_.op.matches(.lt) == eq) or
                    (u.lo == v.hi and test_.op.matches(.gt) == eq)) return .{ .order = null };
            },
            .level => |op| {
                const l = op.scalar(u.lo) catch return error.Subdivide;
                const h = op.scalar(u.hi) catch return error.Subdivide;
                if (l == h) return .{ .level = l };
            },
        }
        return null;
    }

    // A rounded equality matters for cut ownership, but only at an
    // actual transition. Resolve a weak enclosure at that input alone.
    fn equalAt(self: *Search, label: Label, point: f64) !bool {
        if (label.order) |order| return order == .eq;
        const exact = try self.classify(point, point) orelse return error.Unsupported;
        return exact.order == .eq;
    }

    // Inspect the small interval where an enclosure could not exclude
    // zero. A successful proof never changes a machine predicate.
    fn zero(self: *Search, a: f64, b: f64) (ranges.Error || std.mem.Allocator.Error)!?algebra.sturm.Root {
        if (self.subject == .literal) return null;
        self.ev.start(.{ .lo = a, .hi = b });
        if (self.subject.range(&self.ev)) |bounds| {
            if (bounds.lo > 0 or bounds.hi < 0) return null;
        } else |err| if (err != error.Subdivide) return err;
        const p = self.ev.program;
        const x: expr.Id = .{ .owner = p.owner, .index = self.ev.variable };
        const v: Operand = .{ .ref = .{ .owner = p.owner, .index = self.subject.node } };
        const detail: algebra.sturm.Detail = if (self.test_.comparison.mode == .radicand) .multiplicities else .distinct;
        const found = expr.roots.isolate(self.solver.scratch, p, x, v, .{ .low = a, .high = b }, &self.solver.remaining, .{ .formula = detail }) catch |err| switch (err) {
            error.Unsupported => return null,
            error.ExpressionLimit, error.OutOfMemory => |failure| return failure,
            else => return error.Unsupported,
        };
        if (found.len > 1) return error.ExpressionLimit;
        return if (found.len == 1) found.roots[0] else null;
    }

    fn remember(self: *Search, at: f64, root: algebra.sturm.Root) !void {
        try self.solver.radicals.record(self.solver.arena, .{ .owner = self.ev.program.owner, .index = self.subject.node }, at, root.multiplicity.?);
    }

    fn radical(self: *Search, prior: Label, label: Label, last: *Region, part: *Region) !bool {
        const a = last.domain.high;
        const b = part.domain.low;
        if (label.order == .eq) {
            if (prior.order == .gt) self.zero_start = b;
            return false;
        }
        defer self.zero_start = null;
        const root: algebra.sturm.Root = if (prior.order == .eq) blk: {
            // Underflow can widen a zero to a whole plateau. Split only
            // inside a valid branch, at the proven root of that plateau.
            const start = self.zero_start orelse return false;
            if (label.order != .gt) return false;
            if (start == a) break :blk .{ .low = a, .high = a };
            break :blk try self.zero(start, a) orelse return error.Unsupported;
        } else blk: {
            if (prior.order == .lt and label.order == .lt) return false;
            break :blk try self.zero(a, b) orelse return false;
        };
        if (last.result.truth != part.result.truth) {
            try self.remember(if (last.result.truth) a else b, root);
            return false;
        }
        const cut = if (root.high == self.domain.high) root.low else root.high;
        if (cut <= last.domain.low or cut >= self.domain.high) return false;
        if (!root.exact()) try self.remember(cut, root);
        last.domain.high = cut;
        last.domain.right_closed = false;
        part.domain.low = cut;
        return true;
    }

    fn append(self: *Search, part: Region) !void {
        if (self.regions.items.len == self.solver.max_regions) return error.ExpressionLimit;
        try self.regions.append(self.solver.arena, part);
    }

    fn emit(self: *Search, a: f64, b: f64, label: Label) !void {
        var part: Region = .{
            .domain = .{ .low = a, .high = b },
            .result = switch (label) {
                .finite => return,
                .order => |order| .{ .truth = self.test_.comparison.op.matches(order orelse .eq) },
                .level => |n| .{ .value = .{ .quantity = .{ .value = n } } },
            },
        };
        const prev = self.previous;
        self.previous = label;
        if (prev) |prior| {
            const last = &self.regions.items[self.regions.items.len - 1];
            if (self.test_ == .comparison and self.test_.comparison.mode == .radicand and
                try self.radical(prior, label, last, &part)) return self.append(part);
            if (std.meta.eql(last.result, part.result)) {
                if (self.test_ == .comparison and self.test_.comparison.mode == .exclude_zero and part.result.truth and
                    (prior.order != label.order or (try self.zero(last.domain.high, a)) != null))
                {
                    // There is no representable zero to own the missing interval.
                    return self.append(part);
                }
                last.domain.high = b;
                return;
            }
            // Keep equality at the actual cut, including when a whole
            // plateau of neighbouring floats compares equal.
            const closed_left = switch (prior) {
                .finite => unreachable,
                .order => try self.equalAt(prior, last.domain.high) or (last.result.truth and !try self.equalAt(label, a)),
                .level => |n| switch (self.test_.level) {
                    .floor => n > label.level,
                    .ceil => n < label.level,
                    .round => @abs(n) > @abs(label.level),
                    else => unreachable,
                },
            };
            if (closed_left) {
                part.domain.low = last.domain.high;
                part.domain.left_closed = false;
            } else {
                last.domain.high = a;
                last.domain.right_closed = false;
            }
        }
        try self.append(part);
    }

    fn isolate(self: *Search, low: u64, high: u64) (ranges.Error || std.mem.Allocator.Error)!void {
        const a = algebra.fromOrderedBits(low);
        const b = algebra.fromOrderedBits(high);
        if (self.solver.remaining == 0) return error.ExpressionLimit;
        self.solver.remaining -= 1;
        const known = self.classify(a, b) catch |err| switch (err) {
            error.Subdivide => null,
            else => return err,
        };
        if (known) |label| return self.emit(a, b, label);
        if (low == high) return error.Unsupported;
        const mid = low + (high - low) / 2;
        try self.isolate(low, mid);
        try self.isolate(mid + 1, high);
    }
};

pub fn run(self: *Solver, p: expr.Program, x: expr.Id, subject: Operand, test_: Test, d: Interval) ![]Region {
    try p.checkVariable(x);
    var s: Search = .{
        .solver = self,
        .ev = .{ .program = p, .variable = x.index, .remaining = &self.remaining, .estimated = &self.estimated },
        .subject = try .init(p, subject),
        .test_ = test_,
        .domain = d,
    };
    const bounds = d.machineBounds() orelse return &.{};
    if (test_ == .comparison) {
        const cmp = test_.comparison;
        s.ev.extended = cmp.mode == .clip or (self.inputs == .geometry and cmp.mode != .predicate and (!d.left_closed or !d.right_closed));
        if (s.subject == .node and cmp.other == .node)
            s.identical = try p.sameFormula(s.subject.node, cmp.other.node, &self.remaining);
    }
    try s.isolate(bounds.low, bounds.high);
    const parts = s.regions.items;
    if (parts.len == 0) return parts;
    parts[0].domain.low = d.low;
    parts[0].domain.left_closed = d.left_closed;
    parts[parts.len - 1].domain.high = d.high;
    parts[parts.len - 1].domain.right_closed = d.right_closed;
    return parts;
}
