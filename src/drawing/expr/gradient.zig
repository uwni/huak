//! Forward-mode 2D interval AD over scalar DAGs with outward-rounded enclosures.
const std = @import("std");
const algebra = @import("../algebra.zig");
const expr = @import("../expr.zig");
const units = @import("../units.zig");
const memo = @import("memo.zig");
const Allocator = std.mem.Allocator;
const B = algebra.Bounds;
const inf = std.math.inf(f64);
const eps = std.math.floatEps(f64);

pub const Range = @import("range.zig").Range;
pub const Error = Allocator.Error || error{
    Unsupported,
    ExpressionLimit,
    NonFinite,
    InvalidDomain,
    ForeignExpression,
    InvalidExpression,
    ExpectedScalar,
    ExpectedRelation,
};

pub const Value = struct {
    v: Range,
    dx: Range,
    dy: Range,
    continuous: bool = true,
    estimated: bool = false,

    pub fn constant(x: f64) Value {
        return .{ .v = Range.point(x), .dx = Range.point(0), .dy = Range.point(0) };
    }
};

pub const Evaluator = struct {
    bindings: expr.Bindings(2),
    allocator: Allocator,
    remaining: *usize,
    inputs: [2]Range = undefined,
    cache: memo.Local(Value) = .{},

    pub fn init(allocator: Allocator, bindings: expr.Bindings(2), remaining: *usize) Evaluator {
        return .{ .bindings = bindings, .allocator = allocator, .remaining = remaining };
    }

    pub fn deinit(self: *Evaluator) void {
        self.cache.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn start(self: *Evaluator, box: [2]Range) error{ NonFinite, InvalidDomain }!void {
        inline for (box) |axis| {
            if (!std.math.isFinite(axis.lo) or !std.math.isFinite(axis.hi)) return error.NonFinite;
            if (axis.lo > axis.hi) return error.InvalidDomain;
        }
        self.cache.clearRetainingCapacity();
        self.inputs = box;
    }

    pub fn evaluate(self: *Evaluator, root: expr.Operand) Error!Value {
        return switch (root) {
            .ref => |id| blk: {
                _ = try self.bindings.program.scalar(id);
                break :blk self.visit(id.index);
            },
            .integer => |i| Value.constant(@floatFromInt(i)),
            .quantity => |q| if (q.dimension.eql(.scalar)) Value.constant((q.checked() catch return error.NonFinite).value) else error.Unsupported,
        };
    }

    /// Evaluate `left - right` for a relation, respecting comparisonLiteral() and sameFormula().
    pub fn difference(self: *Evaluator, relation_id: expr.Id) Error!Value {
        const p = self.bindings.program;
        const r = try p.relation(relation_id);
        const l_lit = try p.nodes[r.left.index].comparisonLiteral();
        const r_lit = try p.nodes[r.right.index].comparisonLiteral();
        if (try p.sameFormula(r.left.index, r.right.index, self.remaining)) return Value.constant(0);
        const a = if (l_lit) |x| Value.constant(x) else try self.visit(r.left.index);
        const b = if (r_lit) |x| Value.constant(x) else try self.visit(r.right.index);
        return linear(a, b, true);
    }

    fn visit(self: *Evaluator, i: u32) Error!Value {
        if (self.cache.get(i)) |hit| return hit;
        if (!algebra.takeWork(self.remaining, 1)) return error.ExpressionLimit;
        const node = try self.bindings.program.analysisNode(i);
        const res: Value = switch (node.op) {
            .symbol => if (i == self.bindings.indices[0])
                .{ .v = self.inputs[0], .dx = Range.point(1), .dy = Range.point(0) }
            else if (i == self.bindings.indices[1])
                .{ .v = self.inputs[1], .dx = Range.point(0), .dy = Range.point(1) }
            else
                return error.Unsupported,
            .integer => Value.constant(@floatFromInt(node.data.integer)),
            .quantity => Value.constant(node.data.number),
            .unary => |op| try applyUnary(op, try self.visit(node.data.inputs[0])),
            .arithmetic => |op| blk: {
                const l, const r = node.data.inputs;
                const a = try self.visit(l);
                if (op == .multiply and l == r) break :blk chain(a, sqRange(a.v), mulExt(Range.point(2), a.v), a.continuous, a.estimated);
                const b = try self.visit(r);
                var out = try applyBinary(op, a, b);
                if (op == .multiply and out.v.lo < 0 and try self.bindings.program.sameFormula(l, r, self.remaining)) out.v.lo = 0;
                break :blk out;
            },
            .extremum => |kind| applyExtremum(kind, try self.visit(node.data.inputs[0]), try self.visit(node.data.inputs[1])),
            .relation => return error.Unsupported,
        };
        try self.cache.put(self.allocator, i, res);
        return res;
    }
};

const all_reals: Range = .{ .lo = -inf, .hi = inf };

inline fn toB(r: Range) B {
    return .{ .low = r.lo, .high = r.hi };
}
inline fn fromB(b: B) Range {
    return .{ .lo = b.low, .hi = b.high };
}
inline fn isPt(r: Range) bool {
    return r.lo == r.hi;
}
inline fn isFin(r: Range) bool {
    return std.math.isFinite(r.lo) and std.math.isFinite(r.hi);
}
inline fn negR(a: Range) Range {
    return .{ .lo = -a.hi, .hi = -a.lo };
}
inline fn hullR(a: Range, b: Range) Range {
    return .{ .lo = @min(a.lo, b.lo), .hi = @max(a.hi, b.hi) };
}
inline fn isPow2(x: f64) bool {
    if (!std.math.isFinite(x) or x == 0) return false;
    const bits: u64 = @bitCast(@abs(x));
    return (bits & ((@as(u64, 1) << 52) - 1)) == 0 and (bits >> 52) > 0;
}

fn addExt(a: Range, b: Range) Range {
    if (isPt(a) and a.lo == 0) return b;
    if (isPt(b) and b.lo == 0) return a;
    var r = if (isFin(a) and isFin(b)) fromB(toB(a).add(toB(b))) else blk: {
        const lo = if (a.lo == -inf or b.lo == -inf) -inf else B.down(a.lo + b.lo);
        const hi = if (a.hi == inf or b.hi == inf) inf else B.up(a.hi + b.hi);
        break :blk if (std.math.isNan(lo) or std.math.isNan(hi)) all_reals else Range{ .lo = lo, .hi = hi };
    };
    if (a.lo >= 0 and b.lo >= 0) r.lo = @max(0.0, r.lo);
    if (a.hi <= 0 and b.hi <= 0) r.hi = @min(0.0, r.hi);
    return r;
}

fn subExt(a: Range, b: Range) Range {
    return addExt(a, negR(b));
}

fn scalePow2(s: f64, r: Range) ?Range {
    if (!isPow2(s) or !isFin(r)) return null;
    const x = s * r.lo;
    const y = s * r.hi;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const mn = std.math.floatMin(f64);
    if ((x != 0 and @abs(x) < mn) or (y != 0 and @abs(y) < mn)) return null;
    return Range.hull(x, y);
}

fn clampSign(r: *Range, a: Range, b: Range) void {
    if ((a.lo >= 0 and b.lo >= 0) or (a.hi <= 0 and b.hi <= 0)) r.lo = @max(0.0, r.lo);
    if ((a.lo >= 0 and b.hi <= 0) or (a.hi <= 0 and b.lo >= 0)) r.hi = @min(0.0, r.hi);
}

fn mulExt(a: Range, b: Range) Range {
    if ((a.lo == 0 and a.hi == 0) or (b.lo == 0 and b.hi == 0)) return Range.point(0);
    if (isPt(a)) if (scalePow2(a.lo, b)) |e| return e;
    if (isPt(b)) if (scalePow2(b.lo, a)) |e| return e;
    var r: Range = if (isFin(a) and isFin(b))
        fromB(toB(a).mul(toB(b)))
    else if ((a.lo < 0 and a.hi > 0) or (b.lo < 0 and b.hi > 0))
        all_reals
    else blk: {
        var lo: f64 = inf;
        var hi: f64 = -inf;
        for ([2]f64{ a.lo, a.hi }) |x| for ([2]f64{ b.lo, b.hi }) |y| {
            const c = if (x == 0 or y == 0) 0 else x * y;
            if (std.math.isNan(c)) break :blk all_reals;
            lo = @min(lo, c);
            hi = @max(hi, c);
        };
        break :blk .{ .lo = if (std.math.isFinite(lo)) B.down(lo) else lo, .hi = if (std.math.isFinite(hi)) B.up(hi) else hi };
    };
    clampSign(&r, a, b);
    return r;
}

fn divNonZero(a: Range, b: Range) Range {
    std.debug.assert(b.lo > 0 or b.hi < 0);
    if (a.lo == 0 and a.hi == 0) return Range.point(0);
    if (isFin(a) and isFin(b)) {
        var r = fromB(if (b.lo > 0) toB(a).divPositive(toB(b)) else toB(a).neg().divPositive(toB(b).neg()));
        clampSign(&r, a, b);
        return r;
    }
    const recip: Range = if (b.lo > 0)
        .{ .lo = if (b.hi == inf) 0 else B.down(1.0 / b.hi), .hi = B.up(1.0 / b.lo) }
    else
        .{ .lo = B.down(1.0 / b.hi), .hi = if (b.lo == -inf) 0 else B.up(1.0 / b.lo) };
    return mulExt(a, recip);
}

fn sqRange(r: Range) Range {
    if (isFin(r)) return fromB(toB(r).square());
    const p = mulExt(r, r);
    return .{ .lo = @max(0.0, p.lo), .hi = p.hi };
}

fn discont(v: Range, est: bool) Value {
    return .{ .v = v, .dx = all_reals, .dy = all_reals, .continuous = false, .estimated = est };
}

fn chain(a: Value, val: Range, slope: Range, cont: bool, est: bool) Value {
    return .{ .v = val, .dx = mulExt(slope, a.dx), .dy = mulExt(slope, a.dy), .continuous = cont, .estimated = est };
}

fn linear(a: Value, b: Value, sub: bool) Value {
    return .{
        .v = if (sub) subExt(a.v, b.v) else addExt(a.v, b.v),
        .dx = if (sub) subExt(a.dx, b.dx) else addExt(a.dx, b.dx),
        .dy = if (sub) subExt(a.dy, b.dy) else addExt(a.dy, b.dy),
        .continuous = a.continuous and b.continuous,
        .estimated = a.estimated or b.estimated,
    };
}

fn trigRange(op: units.Unary, a: Range) Range {
    if (!isFin(a) or !std.math.isFinite(a.hi - a.lo) or a.hi - a.lo >= std.math.tau) return .{ .lo = -1, .hi = 1 };
    const l = op.scalar(a.lo) catch return .{ .lo = -1, .hi = 1 };
    const h = op.scalar(a.hi) catch return .{ .lo = -1, .hi = 1 };
    const m = toB(a).midpoint();
    const fm = op.scalar(m) catch return .{ .lo = -1, .hi = 1 };
    const d = B.up(a.hi - a.lo);
    const hr = B.up(@max(m - a.lo, a.hi - m));
    const s = 8 * eps * @max(1.0, @abs(l), @abs(h), @abs(fm), d);
    const lo = @max(-1.0, @max(l, h) - d - s, fm - hr - s);
    const hi = @min(1.0, @min(l, h) + d + s, fm + hr + s);
    return .{ .lo = @min(lo, hi), .hi = @max(lo, hi) };
}

fn applyUnary(op: units.Unary, a: Value) Error!Value {
    const np = !isPt(a.v);
    switch (op) {
        .negate => return .{ .v = negR(a.v), .dx = negR(a.dx), .dy = negR(a.dy), .continuous = a.continuous, .estimated = a.estimated },
        .abs => {
            if (a.v.lo >= 0) return a;
            if (a.v.hi <= 0) return applyUnary(.negate, a);
            return chain(a, .{ .lo = 0, .hi = @max(-a.v.lo, a.v.hi) }, .{ .lo = -1, .hi = 1 }, a.continuous, a.estimated);
        },
        .sin => return chain(a, trigRange(.sin, a.v), trigRange(.cos, a.v), a.continuous, a.estimated or np),
        .cos => return chain(a, trigRange(.cos, a.v), negR(trigRange(.sin, a.v)), a.continuous, a.estimated or np),
        .sqrt => {
            if (a.v.hi < 0) return error.InvalidDomain;
            const vhi = if (std.math.isFinite(a.v.hi)) B.up(@sqrt(a.v.hi)) else inf;
            if (a.v.lo < 0) return discont(.{ .lo = 0, .hi = vhi }, a.estimated);
            const vlo = if (a.v.lo == 0) 0.0 else @max(0.0, B.down(@sqrt(a.v.lo)));
            const v: Range = .{ .lo = vlo, .hi = vhi };
            const slope: Range = if (vlo > 0) divNonZero(Range.point(1), mulExt(Range.point(2), v)) else .{ .lo = if (vhi > 0 and std.math.isFinite(vhi)) B.down(0.5 / vhi) else 0, .hi = inf };
            return chain(a, v, slope, a.continuous, a.estimated);
        },
        .log, .log10 => {
            if (a.v.hi <= 0) return error.InvalidDomain;
            const hi = if (std.math.isFinite(a.v.hi)) blk: {
                const y = op.scalar(a.v.hi) catch return error.NonFinite;
                break :blk B.up(y + 4 * eps * @max(1.0, @abs(y)));
            } else inf;
            if (a.v.lo <= 0) return discont(.{ .lo = -inf, .hi = hi }, true);
            const l = op.scalar(a.v.lo) catch return error.NonFinite;
            const k: Range = if (op == .log) Range.point(1) else .{ .lo = B.down(std.math.log10e), .hi = B.up(std.math.log10e) };
            return chain(a, .{ .lo = B.down(l - 4 * eps * @max(1.0, @abs(l))), .hi = hi }, divNonZero(k, a.v), a.continuous, a.estimated or np);
        },
        .floor, .ceil, .round => {
            if (!isFin(a.v)) return discont(all_reals, a.estimated);
            const v = Range.hull(op.scalar(a.v.lo) catch return error.NonFinite, op.scalar(a.v.hi) catch return error.NonFinite);
            if (v.lo == v.hi) return .{ .v = v, .dx = Range.point(0), .dy = Range.point(0), .continuous = a.continuous, .estimated = a.estimated };
            return discont(v, a.estimated);
        },
    }
}

fn powPos(a: Range, n: u64) Range {
    if (n == 0) return Range.point(1);
    if (n == 1) return a;
    if (n <= 8) {
        var res = Range.point(1);
        var base = a;
        var k = n;
        while (k > 0) : (k >>= 1) {
            if (k & 1 != 0) res = mulExt(res, base);
            if (k > 1) base = sqRange(base);
        }
        if (n % 2 == 0 and res.lo < 0) res.lo = 0;
        return res;
    }
    const nf: f64 = @floatFromInt(n);
    const l = std.math.pow(f64, a.lo, nf);
    const h = std.math.pow(f64, a.hi, nf);
    const lo = if (n % 2 == 0 and a.lo < 0 and a.hi > 0) 0.0 else @min(l, h);
    const hi = @max(l, h);
    return .{
        .lo = if (lo == 0 or !std.math.isFinite(lo)) lo else B.down(lo - 8 * eps * @abs(lo)),
        .hi = if (std.math.isFinite(hi)) B.up(hi + 8 * eps * @abs(hi)) else inf,
    };
}

fn applyBinary(op: units.Arithmetic, a: Value, b: Value) Error!Value {
    const c = a.continuous and b.continuous;
    const e = a.estimated or b.estimated;
    switch (op) {
        .remainder => return error.Unsupported,
        .add => return linear(a, b, false),
        .subtract => return linear(a, b, true),
        .multiply => return .{ .v = mulExt(a.v, b.v), .dx = addExt(mulExt(a.dx, b.v), mulExt(a.v, b.dx)), .dy = addExt(mulExt(a.dy, b.v), mulExt(a.v, b.dy)), .continuous = c, .estimated = e },
        .divide => {
            if (b.v.lo == 0 and b.v.hi == 0) return error.InvalidDomain;
            if (b.v.lo <= 0 and b.v.hi >= 0) return discont(all_reals, e);
            const q = divNonZero(a.v, b.v);
            if (!isFin(q)) return if (isPt(a.v) and isPt(b.v)) error.NonFinite else discont(q, e);
            return .{ .v = q, .dx = divNonZero(subExt(a.dx, mulExt(q, b.dx)), b.v), .dy = divNonZero(subExt(a.dy, mulExt(q, b.dy)), b.v), .continuous = c, .estimated = e };
        },
        .power => {
            if (!isPt(b.v) or @trunc(b.v.lo) != b.v.lo or b.dx.lo != 0 or b.dx.hi != 0 or b.dy.lo != 0 or b.dy.hi != 0 or @abs(b.v.lo) > 1e9) return error.Unsupported;
            const n: i64 = @intFromFloat(b.v.lo);
            if (n == 0) return .{ .v = Range.point(1), .dx = Range.point(0), .dy = Range.point(0), .continuous = c, .estimated = e };
            if (n == 1) return .{ .v = a.v, .dx = a.dx, .dy = a.dy, .continuous = c, .estimated = e };
            if (n > 0) {
                const k: u64 = @intCast(n);
                return chain(a, powPos(a.v, k), mulExt(Range.point(b.v.lo), powPos(a.v, k - 1)), c, e or (k > 8 and !isPt(a.v)));
            }
            if (a.v.lo == 0 and a.v.hi == 0) return error.InvalidDomain;
            if (a.v.lo <= 0 and a.v.hi >= 0) return discont(all_reals, true);
            const v = divNonZero(Range.point(1), powPos(a.v, @intCast(-n)));
            return chain(a, v, mulExt(Range.point(b.v.lo), divNonZero(v, a.v)), c and isFin(v), e or !isPt(a.v));
        },
    }
}

fn applyExtremum(kind: expr.Extremum, a: Value, b: Value) Value {
    const cont = a.continuous and b.continuous;
    const est = a.estimated or b.estimated;
    if (if (kind == .min) a.v.hi < b.v.lo else a.v.lo > b.v.hi) return .{ .v = a.v, .dx = a.dx, .dy = a.dy, .continuous = cont, .estimated = est };
    if (if (kind == .min) b.v.hi < a.v.lo else b.v.lo > a.v.hi) return .{ .v = b.v, .dx = b.dx, .dy = b.dy, .continuous = cont, .estimated = est };
    return .{ .v = .{ .lo = kind.apply(a.v.lo, b.v.lo), .hi = kind.apply(a.v.hi, b.v.hi) }, .dx = hullR(a.dx, b.dx), .dy = hullR(a.dy, b.dy), .continuous = cont, .estimated = est };
}

test {
    _ = @import("../tests/expr/gradient.zig");
}
