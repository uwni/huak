//! Bounded univariate comparisons on finite binary64 inputs. Both arms
//! consume the very same cuts. No algebraic rearrangement of a guard.
//! Results and temporary partitions live in the caller's analysis arena.
const std = @import("std");
const expr = @import("../expr.zig");
const search = @import("search.zig");
const units = @import("../units.zig");
const Interval = expr.partition.Interval;
const Operand = expr.Operand;
const Solver = @This();

arena: std.mem.Allocator,
scratch: std.mem.Allocator,
remaining: usize = 524288,
max_regions: usize = 1024,
estimated: bool = false,
inputs: enum { binary64, geometry } = .binary64,
radicals: expr.partition.Radicals = .{},

pub const Region = struct {
    domain: Interval,
    result: union(enum) { truth: bool, value: Operand },
};

/// An eagerly executed intermediate can overflow even if no comparison
/// ends up consuming it. Check the same enclosure without allocating cuts.
pub fn checkFinite(self: *Solver, p: expr.Program, x: expr.Id, v: Operand, d: Interval) !void {
    _ = try search.run(self, p, x, v, .finite, d);
}

pub fn solve(self: *Solver, p: expr.Program, x: expr.Id, left: Operand, op: expr.Comparison, right: Operand, d: Interval) ![]Region {
    return self.compare(p, x, left, op, right, d, .predicate);
}

fn compare(self: *Solver, p: expr.Program, x: expr.Id, left: Operand, op: expr.Comparison, right: Operand, d: Interval, mode: search.Mode) ![]Region {
    if (!std.math.isFinite(d.low) or !std.math.isFinite(d.high) or d.low > d.high) return error.InvalidDomain;
    if (expr.partition.Predicate.direct(p, x, left, op, right)) |pred| {
        const split = d.split(pred);
        if (split.len > self.max_regions) return error.ExpressionLimit;
        const parts = try self.arena.alloc(Region, split.len);
        var n: usize = 0;
        for (split.branches[0..split.len]) |branch| {
            // Geometric intervals need not contain a machine input.
            if (self.inputs == .binary64 and branch.domain.machineBounds() == null) continue;
            parts[n] = .{ .domain = branch.domain, .result = .{ .truth = branch.matches } };
            n += 1;
        }
        return parts[0..n];
    } else |err| if (err != error.Unsupported) return err;
    return search.run(self, p, x, left, .{ .comparison = .{ .op = op, .other = try .init(p, right), .mode = mode } }, d);
}

/// Restrict a formula before evaluating either endpoint. A missing part
/// of its domain is absent from both arms of every subsequent branch.
fn restrict(self: *Solver, p: expr.Program, x: expr.Id, formula: Operand, tested: Operand, op: expr.Comparison, threshold: f64, d: Interval, mode: search.Mode) ![]Region {
    const cuts = try self.compare(p, x, tested, op, .{ .quantity = .{ .value = threshold } }, d, mode);
    var n: usize = 0;
    for (cuts) |cut| if (cut.result.truth) {
        cuts[n] = .{ .domain = cut.domain, .result = .{ .value = formula } };
        n += 1;
    };
    return cuts[0..n];
}

/// Intersect the graph's ordinate with a finite closed window. Operate
/// on already defined branches; do not reinterpret a view edge as a pole.
pub fn clip(self: *Solver, p: expr.Program, x: expr.Id, v: Operand, d: Interval, window: Interval) ![]Region {
    const lower = try self.restrict(p, x, v, v, .greater_equal, window.low, d, .clip);
    var result: std.ArrayList(Region) = .empty;
    for (lower) |part| {
        const upper = try self.restrict(p, x, v, v, .less_equal, window.high, part.domain, .clip);
        if (lower.len == 1) return upper;
        if (result.items.len + upper.len > self.max_regions) return error.ExpressionLimit;
        try result.appendSlice(self.arena, upper);
    }
    return result.items;
}

/// The result of an arithmetic operation may remove a set from its
/// incoming domain. Ordinary operations do not allocate a region list.
pub fn arithmetic(self: *Solver, builder: *expr.Builder, x: expr.Id, op: units.Arithmetic, a: Operand, b: Operand, d: Interval) !union(enum) { scalar: expr.Id, regions: []Region } {
    if (op == .remainder) return error.Unsupported;
    var divisor: ?Operand = null;
    if (op == .power or op == .divide) {
        if (b == .ref) {
            if (op == .power) return error.Unsupported;
            divisor = b;
        } else {
            const k = (try (try b.resolve(builder.program())).comparisonLiteral()) orelse return error.Unsupported;
            if (op == .divide and k == 0) return error.DivisionByZero;
            if (op == .power) {
                if (@trunc(k) != k) return error.Unsupported;
                if (k < 0) divisor = a;
            }
        }
    }
    const id = try builder.binary(self.arena, op, a, b);
    if (divisor) |v| return .{ .regions = try self.restrict(builder.program(), x, .{ .ref = id }, v, .not_equal, 0, d, .exclude_zero) };
    return .{ .scalar = id };
}

/// Select a formula on each side, preserving which operand wins ties.
/// At a terminal singleton both continuous formulas have the same value.
pub fn extremum(self: *Solver, builder: *expr.Builder, x: expr.Id, kind: expr.Extremum, a: Operand, b: Operand, d: Interval) ![]Region {
    return self.select(builder, x, kind, a, b, b, d);
}

fn select(self: *Solver, builder: *expr.Builder, x: expr.Id, kind: expr.Extremum, a: Operand, b: Operand, threshold: Operand, d: Interval) ![]Region {
    const p = builder.program();
    var parts = try self.compare(p, x, a, kind.first(), threshold, d, .selection);
    const same_type = (a == .integer) == (b == .integer);
    if (same_type and parts.len > 1 and parts[0].domain.low == parts[0].domain.high and parts[0].domain.low == parts[1].domain.low and parts[0].domain.low == d.low) {
        // Only fold an equality tie, never a one-ULP nonzero interval.
        if (try self.tie(p, x, a, threshold, d.low)) {
            parts = parts[1..];
            parts[0].domain.left_closed = true;
        }
    }
    if (same_type and parts.len > 1 and parts[parts.len - 1].domain.low == d.high and try self.tie(p, x, a, threshold, d.high)) {
        parts = parts[0 .. parts.len - 1];
        parts[parts.len - 1].domain.right_closed = true;
    }
    var arms: [2]?expr.Id = .{ null, null };
    for (parts) |*part| {
        const first = part.result.truth;
        const chosen = if (first) a else b;
        // Later integer arithmetic must see the selected integer itself.
        if (chosen == .integer) {
            part.result = .{ .value = chosen };
            continue;
        }
        const arm = &arms[@intFromBool(first)];
        if (arm.* == null) arm.* = try builder.extremum(self.arena, kind, chosen, if (first) b else a);
        part.result = .{ .value = .{ .ref = arm.*.? } };
    }
    return parts;
}

fn tie(self: *Solver, p: expr.Program, x: expr.Id, a: Operand, b: Operand, v: f64) !bool {
    const parts = try self.solve(p, x, a, .equal, b, .{ .low = v, .high = v });
    return parts.len == 1 and parts[0].result.truth;
}

pub fn unary(self: *Solver, builder: *expr.Builder, x: expr.Id, op: units.Unary, argument: expr.Id, d: Interval) ![]Region {
    const arg: Operand = .{ .ref = argument };
    switch (op) {
        .floor, .ceil, .round => {
            const parts = try search.run(self, builder.program(), x, arg, .{ .level = op }, d);
            // A constant plateau is still input-dependent. A zero
            // denominator here removes this plateau, not the whole graph.
            for (parts) |*part| {
                const id = try builder.scalar(self.arena, part.result.value);
                part.result = .{ .value = .{ .ref = id } };
            }
            return parts;
        },
        .abs => {
            const neg = try builder.unary(self.arena, .negate, argument);
            return self.select(builder, x, .max, arg, .{ .ref = neg }, .{ .integer = 0 }, d);
        },
        .sqrt, .log, .log10 => {
            const v = try builder.unary(self.arena, op, argument);
            return self.restrict(builder.program(), x, .{ .ref = v }, arg, if (op == .sqrt) .greater_equal else .greater, 0, d, if (op == .sqrt) .radicand else .exclude_zero);
        },
        else => return error.Unsupported,
    }
}

test "binary64 predicates preserve both ends of equality plateaus" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var b: expr.Builder = .{};
    const x = try b.symbol(a, .scalar);
    const twice = try b.binary(a, .multiply, .{ .integer = 2 }, .{ .ref = x });
    const y = try b.binary(a, .add, .{ .ref = twice }, .{ .integer = 1 });
    var s: Solver = .{ .arena = a, .scratch = t.allocator };
    const d: Interval = .{ .low = -1, .high = 1 };
    const p = try s.solve(b.program(), x, .{ .ref = y }, .equal, .{ .integer = 1 }, d);
    try t.expectEqual(3, p.len);
    try t.expect(p[1].result.truth and p[1].domain.left_closed and p[1].domain.right_closed);
    try t.expectEqual(-0x1p-55, p[1].domain.low);
    try t.expectEqual(0x1p-54, p[1].domain.high);
    const q = try s.solve(b.program(), x, .{ .ref = y }, .less, .{ .integer = 1 }, d);
    try t.expectEqual(2, q.len);
    try t.expect(!q[0].domain.contains(-1e-20));
    const root = try b.binary(a, .multiply, .{ .ref = x }, .{ .ref = x });
    for (std.enums.values(expr.Comparison)) |op| {
        const pieces = try s.solve(b.program(), x, .{ .ref = root }, op, .{ .quantity = .{ .value = 0.25 } }, d);
        for (0..257) |i| {
            const f = @as(f64, @floatFromInt(i)) / 128 - 1;
            var hits: usize = 0;
            for (pieces) |part| if (part.domain.contains(f)) {
                hits += 1;
                try t.expectEqual(op.matches(std.math.order(f * f, 0.25)), part.result.truth);
            };
            try t.expectEqual(1, hits);
        }
    }
    const abs = try s.unary(&b, x, .abs, x, d);
    try t.expectEqual(2, abs.len);
    const steps = try s.unary(&b, x, .floor, x, d);
    try t.expectEqual(3, steps.len);
    const positive = try s.unary(&b, x, .log, x, d);
    try t.expectEqual(1, positive.len);
    try t.expect(!positive[0].domain.left_closed);
    try t.expectEqual(0, positive[0].domain.low);
    s.remaining = 1;
    try t.expectError(error.ExpressionLimit, s.solve(b.program(), x, .{ .ref = root }, .less, .{ .integer = 1 }, d));
}

test "expr identical arms and one-sided bounds decide the whole interval in one visit" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var b: expr.Builder = .{};
    const x = try b.symbol(a, .scalar);
    const v: Operand = .{ .ref = x };
    const one: Operand = .{ .integer = 1 };
    const l = try b.binary(a, .add, v, one);
    const r = try b.binary(a, .add, v, one);
    const swapped = try b.binary(a, .add, one, v);
    const mixed = try b.binary(a, .add, v, .{ .quantity = .{ .value = 1 } });
    const trig = try b.unary(a, .sin, x);
    const d: Interval = .{ .low = -2, .high = 2 };
    const p = b.program();
    var work: usize = 16;
    try t.expect(!try p.sameFormula(l.index, swapped.index, &work));
    try t.expect(!try p.sameFormula(l.index, mixed.index, &work));
    // Two structural checks plus one box and its three nodes. No
    // bisection, persistent interning or auxiliary root index is needed.
    var s: Solver = .{ .arena = a, .scratch = t.allocator, .remaining = 6 };
    const same = try s.solve(p, x, .{ .ref = l }, .less_equal, .{ .ref = r }, d);
    try t.expect(same.len == 1 and same[0].result.truth);
    try t.expectEqual(0, s.remaining);
    s.remaining = 3;
    const bounded = try s.solve(p, x, .{ .ref = trig }, .greater, one, d);
    try t.expect(bounded.len == 1 and !bounded[0].result.truth);
    try t.expectEqual(0, s.remaining);
    try t.expectEqual(0, s.radicals.orders.capacity());
}
