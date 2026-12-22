//! Univariate, dimensionless partitions. A predicate splits only its incoming
//! interval, so later tests cannot reclaim an earlier branch's endpoints.
const std = @import("std");
const expr = @import("../expr.zig");
const algebra = @import("../algebra.zig");
const Arithmetic = @import("../units.zig").Arithmetic;

pub const Interval = struct {
    low: f64,
    high: f64,
    left_closed: bool = true,
    right_closed: bool = true,

    /// A nonempty real open interval need not contain any binary64 input.
    pub fn machineBounds(self: Interval) ?struct { low: u64, high: u64 } {
        const low = algebra.orderedBits(self.low) + @as(u64, @intFromBool(!self.left_closed));
        const high = algebra.orderedBits(self.high) - @as(u64, @intFromBool(!self.right_closed));
        return if (low <= high) .{ .low = low, .high = high } else null;
    }

    pub fn contains(self: Interval, x: f64) bool {
        return (x > self.low or (x == self.low and self.left_closed)) and
            (x < self.high or (x == self.high and self.right_closed));
    }

    pub fn joins(self: Interval, right: Interval) bool {
        return self.high == right.low and (self.right_closed or right.left_closed);
    }

    pub fn extend(self: *Interval, right: Interval) void {
        self.high = right.high;
        self.right_closed = right.right_closed;
    }

    pub fn split(self: Interval, test_: Predicate) Split {
        const c = test_.cut;
        var result: Split = .{};
        if (self.low < c) {
            var left = self;
            if (self.high >= c) {
                left.high = c;
                left.right_closed = false;
            }
            result.add(left, test_.matches(.lt));
        }
        if (self.contains(c)) result.add(.{ .low = c, .high = c }, test_.matches(.eq));
        if (self.high > c) {
            var right = self;
            if (self.low <= c) {
                right.low = c;
                right.left_closed = false;
            }
            result.add(right, test_.matches(.gt));
        }
        return result;
    }
};

pub const Split = struct {
    pub const Branch = struct { domain: Interval, matches: bool };
    branches: [3]Branch = undefined,
    len: usize = 0,

    fn add(self: *Split, domain: Interval, matches: bool) void {
        if (self.len > 0 and self.branches[self.len - 1].matches == matches) {
            const prev = &self.branches[self.len - 1].domain;
            prev.extend(domain);
            return;
        }
        self.branches[self.len] = .{ .domain = domain, .matches = matches };
        self.len += 1;
    }
};

pub const Predicate = struct {
    op: expr.Comparison,
    cut: f64,
    reversed: bool = false,

    /// No inversion of floating arithmetic. One side must be exactly x.
    pub fn direct(program: expr.Program, x: expr.Id, left: expr.Operand, op: expr.Comparison, right: expr.Operand) !Predicate {
        const reversed = right == .ref and std.meta.eql(right.ref, x);
        if (!reversed and (left != .ref or !std.meta.eql(left.ref, x))) return error.Unsupported;
        try program.checkVariable(x);
        const literal = try (if (reversed) left else right).resolve(program);
        const cut = try literal.comparisonLiteral() orelse return error.Unsupported;
        return .{ .op = op, .cut = cut, .reversed = reversed };
    }

    fn matches(self: Predicate, order: std.math.Order) bool {
        return self.op.matches(if (self.reversed) order.invert() else order);
    }
};

pub const Piece = struct {
    domain: Interval,
    kind: enum { point, constant, linear, curve },
    // Values of this formula even at open ends, never the neighbouring formula.
    first: f64,
    last: f64,
    derivatives: [2][2]f64,
    uncertainty: f64 = 0,

    fn endpoint(self: Piece, side: u1) Jet {
        const ds = self.derivatives[side];
        return .{ .value = if (side == 0) self.first else self.last, .d1 = ds[0], .d2 = ds[1] };
    }

    pub fn vertical(self: Piece, side: u1) bool {
        return self.kind != .point and self.endpoint(side).edge() == .vertical;
    }

    /// An isolated value can override either one-sided limit. It cannot
    /// supply a slope. If it agrees with both, compare the neighbouring jets.
    pub fn boundary(pieces: []const Piece, i: usize, side: u1) Jet.Boundary {
        const p = pieces[i];
        const a = p.endpoint(side);
        if (!std.math.isFinite(a.value)) return .singular;
        if ((side == 0 and i == 0) or (side == 1 and i + 1 == pieces.len)) return if (p.kind == .point) .isolated else a.edge();
        const j = if (side == 0) i - 1 else i + 1;
        const q = pieces[j];
        const before = if (side == 0) q.domain else p.domain;
        const after = if (side == 0) p.domain else q.domain;
        if (!before.joins(after)) {
            if (before.right_closed and after.left_closed and before.high < after.low and std.math.nextAfter(f64, before.high, after.low) == after.low) return .singular;
            return .gap;
        }
        const b = q.endpoint(1 - side);
        if (p.kind == .point or q.kind == .point) {
            if (a.value != b.value) return .jump;
            const k = if (p.kind == .point) i else j;
            if (k == 0 or k + 1 == pieces.len) return .edge;
            const l = pieces[k - 1];
            const r = pieces[k + 1];
            if (!l.domain.joins(pieces[k].domain) or !pieces[k].domain.joins(r.domain)) return .edge;
            return l.endpoint(1).join(r.endpoint(0));
        }
        return a.join(b);
    }

    /// The partition keeps branch ownership even when adjacent segments
    /// form one straight line. Test the stored binary64 endpoints as exact
    /// rationals, without rounded differences, slopes or an angular tolerance.
    pub fn continues(self: Piece, gpa: std.mem.Allocator, previous: []const Piece) !bool {
        if (previous.len == 0 or self.kind == .curve or self.kind == .point) return false;
        var i = previous.len - 1;
        if (previous[i].kind == .point) {
            if (i == 0 or previous[i].first != self.first) return false;
            i -= 1;
        }
        const left = previous[i];
        if (!previous[previous.len - 1].domain.joins(self.domain) or left.domain.high != self.domain.low or left.last != self.first or left.kind != self.kind) return false;
        if (self.kind == .constant) return true;
        if ((left.first < left.last) != (self.first < self.last)) return false;
        const Q = @import("../algebra.zig").Rational;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const x = try Q.from(a, self.domain.low);
        const y = try Q.from(a, self.first);
        const dx = try x.sub(try Q.from(a, left.domain.low));
        const dy = try y.sub(try Q.from(a, left.first));
        const ex = try (try Q.from(a, self.domain.high)).sub(x);
        const ey = try (try Q.from(a, self.last)).sub(y);
        return (try dx.mul(ey)).equal(try dy.mul(ex));
    }
};

// Restrict the variable to this interval *before* compiling. Degree one
// Bernstein coefficients are the two endpoint values. In particular this
// does not reassociate the function into a*x+b and then evaluate that.
const Line = @import("../algebra.zig").bernstein.Polynomial(1, 1);
const Jet = @import("Jet.zig");
const Extent = struct {
    line: ?Line = null,
    ends: [2]Jet,

    fn constant(n: f64) !Extent {
        return .{ .line = try Line.constant(n), .ends = @splat(.{ .value = n }) };
    }

    // A crossing may fall between two adjacent binary64 inputs. The
    // envelope is continuous there even when the inactive formula rounds
    // to a different ordinate. Keep the active one-sided derivatives.
    fn extremum(kind: expr.Extremum, active: Extent, other: Extent) Extent {
        var out = active;
        for (&out.ends, other.ends) |*a, b| {
            if (!std.math.isFinite(a.value) or !std.math.isFinite(b.value)) continue;
            const y = kind.apply(a.value, b.value);
            if (y == a.value) continue;
            if (out.line) |line| {
                if (line.net.degree[0] == 0) out.line = null else out.line.?.uncertainty += @abs(y - a.value);
            }
            a.value = y;
        }
        return out;
    }

    fn unary(op: @import("../units.zig").Unary, a: Extent) !Extent {
        var result: Extent = .{ .ends = .{ a.ends[0].unary(op, .left), a.ends[1].unary(op, .right) } };
        if (op == .negate and a.line != null) {
            var p = a.line.?;
            for (p.net.coeff[0 .. p.net.degree[0] + 1]) |*v| v.* = -v.*;
            result.line = p;
        }
        return result;
    }

    fn binary(op: Arithmetic, a: Extent, b: Extent) !Extent {
        if (op == .remainder) return error.Unsupported;
        if (op == .power) {
            const p = b.line orelse return error.Unsupported;
            const k = p.net.coeff[0];
            if (p.net.degree[0] != 0 or @trunc(k) != k) return error.Unsupported;
        }
        var result: Extent = .{ .ends = .{ a.ends[0].binary(op, b.ends[0], .left), a.ends[1].binary(op, b.ends[1], .right) } };
        if (a.line != null and b.line != null and (op != .divide or b.line.?.net.degree[0] == 0)) {
            result.line = expr.bernstein.binary(Line, op, &a.line.?, &b.line.?) catch |err| switch (err) {
                error.DegreeLimit, error.NotPolynomial, error.PrecisionRange, error.NonConstantDivisor => null,
                error.NonFinite => return error.NonFinite,
                error.DivisionByZero => return error.DivisionByZero,
            };
        }
        return result;
    }
};
/// Sparse proof data only for zeros that a rounded endpoint cannot
/// express. The solver's arena owns the table for this analysis.
pub const Radicals = struct {
    const Key = struct { argument: expr.Id, coordinate: u64 };
    orders: std.AutoHashMapUnmanaged(Key, usize) = .empty,

    pub fn record(self: *Radicals, arena: std.mem.Allocator, arg: expr.Id, x: f64, order: usize) !void {
        try self.orders.put(arena, .{ .argument = arg, .coordinate = algebra.orderedBits(x) }, order);
    }

    fn adjust(self: *const Radicals, arg: expr.Id, x: f64, side: u1, input: Jet, result: *Jet) void {
        const order = self.orders.get(.{ .argument = arg, .coordinate = algebra.orderedBits(x) }) orelse return;
        // Use the algebraic zero for derivatives, and the VM's actual
        // ordinate at the chosen representable input for the value.
        var at = input;
        at.value = 0;
        if (order >= 2) at.d1 = 0;
        const tangent = at.unary(.sqrt, if (side == 0) .left else .right);
        result.d1 = if (order > 2) 0 else tangent.d1;
        result.d2 = std.math.nan(f64);
    }
};

/// One cache per interval. Only visit the return value's DAG, even when
/// earlier, disjoint branches share storage in the same expression program.
pub const Analysis = struct {
    const Key = struct { x: expr.Id, domain: Interval };
    allocator: std.mem.Allocator,
    remaining: usize,
    radicals: ?*const Radicals = null,
    key: ?Key = null,
    cache: @import("memo.zig").Local(Extent) = .{},

    pub fn deinit(self: *Analysis) void {
        self.cache.deinit(self.allocator);
    }

    pub fn describe(self: *Analysis, program: expr.Program, x: expr.Id, root: expr.Operand, domain: Interval) !Piece {
        try program.checkVariable(x);
        // The builder only appends. Locals and the return expression on
        // the same domain can therefore reuse their common prefix.
        const key: Key = .{ .x = x, .domain = domain };
        if (self.key == null or !std.meta.eql(self.key.?, key)) {
            self.cache.clearRetainingCapacity();
            self.key = key;
        }
        const val = switch (root) {
            .ref => |id| blk: {
                _ = try program.scalar(id);
                break :blk try self.visit(program, x.index, id.index, domain);
            },
            .integer => |i| try Extent.constant(@floatFromInt(i)),
            .quantity => |q| if (q.dimension.eql(.scalar)) try Extent.constant((try q.checked()).value) else return error.Unsupported,
        };
        const first = val.ends[0].value;
        const last = val.ends[1].value;
        if ((domain.left_closed and !std.math.isFinite(first)) or (domain.right_closed and !std.math.isFinite(last))) return error.NonFinite;
        const uncertainty = if (val.line) |line| line.uncertainty else 0;
        return .{
            .domain = domain,
            .kind = if (domain.low == domain.high) .point else if (val.line) |p| (if (p.net.degree[0] == 0) .constant else if (@abs(first / 2 - last / 2) > uncertainty) .linear else .curve) else .curve,
            .first = first,
            .last = last,
            .derivatives = .{ .{ val.ends[0].d1, val.ends[0].d2 }, .{ val.ends[1].d1, val.ends[1].d2 } },
            .uncertainty = uncertainty,
        };
    }

    const Error = error{ Unsupported, ExpressionLimit, OutOfMemory, NonFinite, DivisionByZero };
    fn visit(self: *Analysis, program: expr.Program, x: u32, i: u32, domain: Interval) Error!Extent {
        if (self.cache.get(i)) |cached| return cached;
        if (self.remaining == 0) return error.ExpressionLimit;
        self.remaining -= 1;
        const node = try program.analysisNode(i);
        const value: Extent = switch (node.op) {
            .symbol => if (i == x) .{ .line = Line.variable(0, domain.low, domain.high), .ends = .{ .{ .value = domain.low, .d1 = 1 }, .{ .value = domain.high, .d1 = 1 } } } else return error.Unsupported,
            .integer => try .constant(@floatFromInt(node.data.integer)),
            .quantity => try .constant(node.data.number),
            .unary => |op| blk: {
                const index = node.data.inputs[0];
                const arg = try self.visit(program, x, index, domain);
                var result = try Extent.unary(op, arg);
                if (op == .sqrt) if (self.radicals) |roots| {
                    const id: expr.Id = .{ .owner = program.owner, .index = index };
                    roots.adjust(id, domain.low, 0, arg.ends[0], &result.ends[0]);
                    roots.adjust(id, domain.high, 1, arg.ends[1], &result.ends[1]);
                };
                break :blk result;
            },
            .arithmetic => |op| try Extent.binary(op, try self.visit(program, x, node.data.inputs[0], domain), try self.visit(program, x, node.data.inputs[1], domain)),
            .extremum => |kind| Extent.extremum(kind, try self.visit(program, x, node.data.inputs[0], domain), try self.visit(program, x, node.data.inputs[1], domain)),
            .relation => return error.Unsupported,
        };
        try self.cache.put(self.allocator, i, value);
        return value;
    }
};

test "partition assigns each cut exactly once for every comparison and orientation" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const interval: Interval = .{ .low = -1, .high = 1, .right_closed = false };
    for (std.enums.values(expr.Comparison)) |op| for ([_]bool{ true, false }) |reverse| {
        for ([_]i64{ -2, -1, 0, 1, 2 }) |n| {
            const v: expr.Operand = .{ .ref = x };
            const c: expr.Operand = .{ .integer = n };
            const split = interval.split(try .direct(b.program(), x, if (reverse) c else v, op, if (reverse) v else c));
            for ([_]f64{ -1, -0.5, 0, 0.5, 1 }) |p| {
                var hits: usize = 0;
                for (split.branches[0..split.len]) |branch| if (branch.domain.contains(p)) {
                    hits += 1;
                    const cut: f64 = @floatFromInt(n);
                    try t.expectEqual(op.matches(if (reverse) std.math.order(cut, p) else std.math.order(p, cut)), branch.matches);
                };
                try t.expectEqual(@as(usize, @intFromBool(p < 1)), hits);
            }
        }
    };
    try t.expectError(error.Unsupported, Predicate.direct(b.program(), x, .{ .ref = x }, .less, .{ .integer = 9007199254740993 }));
}

test "partition visits shared nodes once per domain, rejects foreign variables and bounds work" {
    const t = std.testing;
    const a = t.allocator;
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    var root = x;
    for (0..40) |_| root = try b.binary(a, .add, .{ .ref = root }, .{ .ref = root });
    const y = try b.symbol(a, .scalar);
    var analysis: Analysis = .{ .allocator = a, .remaining = 42 };
    defer analysis.deinit();
    const interval: Interval = .{ .low = 0, .high = 1 };
    const piece = try analysis.describe(b.program(), x, .{ .ref = root }, interval);
    try t.expectEqual(0x1p40, piece.last);
    try t.expectEqual(1, analysis.remaining);
    try t.expectError(error.Unsupported, analysis.describe(b.program(), x, .{ .ref = y }, interval));
    try t.expectEqual(piece, try analysis.describe(b.program(), x, .{ .ref = root }, interval));
    try t.expectError(error.ExpressionLimit, analysis.describe(b.program(), x, .{ .ref = x }, .{ .low = 1, .high = 2 }));
}
