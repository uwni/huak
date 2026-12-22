//! Execute a scalar DAG at a point or on a parameter box. The axes and
//! the numeric representation are fixed for the lifetime of a pass.
const std = @import("std");
const expr = @import("../expr.zig");
const Bound = @import("scalar_bound.zig").Bound;
const Allocator = std.mem.Allocator;

pub fn PointValues(comptime dim: usize) type {
    return Pass(dim, f64);
}

pub fn Bounds(comptime dim: usize) type {
    return Pass(dim, Bound(dim));
}

fn Pass(comptime dim: usize, comptime T: type) type {
    const point = T == f64;
    return struct {
        const Self = @This();
        pub const Value = T;
        pub const Input = if (point) f64 else T.Range;
        pub const GuardConstraint = if (!point and dim == 2) struct {
            le_left: ?u32 = null,
            le_right: ?u32 = null,
            le_left_const: ?f64 = null,
            le_right_const: ?f64 = null,
            guard: T.Guard,
        } else void;
        const Error = Allocator.Error || if (point) error{ Unsupported, ExpressionLimit, NonFinite, DivisionByZero } else T.Error;

        bindings: expr.Bindings(dim),
        allocator: Allocator,
        remaining: *usize,
        // Axis symbols are ordinary memoized nodes. Keep only the raw
        // coordinates here, not a second copy of every coefficient net.
        inputs: [dim]Input = undefined,
        cache: @import("memo.zig").Local(T),
        estimated: if (point) void else bool = if (point) {} else false,
        active_guards: if (!point and dim == 2) []const GuardConstraint else void = if (!point and dim == 2) &.{} else {},
        used_guards: if (!point and dim == 2) bool else void = if (!point and dim == 2) false else {},

        // A returned pass needs a direct result location. Embedded passes
        // can leave the entire memo uninitialized until it is in place.
        inline fn frame(allocator: Allocator, bindings: expr.Bindings(dim), remaining: *usize, comptime storage: enum { value, in_place }) Self {
            return .{
                .allocator = allocator,
                .bindings = bindings,
                .remaining = remaining,
                .cache = if (storage == .value) .{} else undefined,
            };
        }

        pub fn init(allocator: Allocator, bindings: expr.Bindings(dim), remaining: *usize) Self {
            return frame(allocator, bindings, remaining, .value);
        }

        /// The embedding graph already owns the final cache storage.
        /// Initialize its keys and spill table without staging node values.
        pub inline fn initInPlace(self: *Self, allocator: Allocator, bindings: expr.Bindings(dim), remaining: *usize) void {
            self.* = frame(allocator, bindings, remaining, .in_place);
            self.cache.init();
        }

        pub fn deinit(self: *Self) void {
            self.cache.deinit(self.allocator);
        }

        /// Start before evaluating any roots. A successful change invalidates
        /// all node values together, retaining spill capacity and the budget.
        /// Invalid coordinates leave the previous evaluation intact.
        pub fn start(self: *Self, coordinates: [dim]Input) !void {
            inline for (coordinates) |x| {
                if (point) {
                    if (!std.math.isFinite(x)) return error.NonFinite;
                } else {
                    if (!std.math.isFinite(x.lo) or !std.math.isFinite(x.hi)) return error.NonFinite;
                    if (x.lo > x.hi) return error.InvalidDomain;
                }
            }
            self.cache.clearRetainingCapacity();
            self.inputs = coordinates;
            if (!point) self.estimated = false;
            if (!point and dim == 2) {
                self.active_guards = &.{};
                self.used_guards = false;
            }
        }

        fn constant(x: f64) T {
            return if (point) x else .constant(x);
        }

        pub fn evaluate(self: *Self, root: expr.Operand) !T {
            switch (root) {
                .ref => |id| {
                    _ = try self.bindings.program.scalar(id);
                    if (point) return self.visit(id.index);
                    try self.ensure(id.index);
                    var out: T = undefined;
                    self.cache.getPtr(id.index).?.copyInto(&out);
                    return out;
                },
                .integer => |v| return constant(@floatFromInt(v)),
                .quantity => |q| return if (q.dimension.eql(.scalar)) constant((try q.checked()).value) else error.Unsupported,
            }
        }

        /// Bind a derived symbol to an earlier scalar for this domain.
        /// The axes cannot be rebound. Reading the source first preserves its
        /// complete polynomial, uncertainty and estimate status on a box.
        pub fn bindSymbol(self: *Self, symbol: expr.Id, source: u32) !void {
            try self.bindings.program.checkVariable(symbol);
            inline for (self.bindings.indices) |axis| if (axis == symbol.index) return error.Unsupported;
            if (source >= symbol.index) return error.InvalidExpression;
            if (self.cache.getPtr(symbol.index) != null) return error.InvalidExpression;
            if (point) {
                const value = try self.visit(source);
                if (self.remaining.* == 0) return error.ExpressionLimit;
                self.remaining.* -= 1;
                try self.cache.put(self.allocator, symbol.index, value);
                return;
            }
            try self.ensure(source);
            if (self.remaining.* == 0) return error.ExpressionLimit;
            self.remaining.* -= 1;
            var value: T = undefined;
            self.cache.getPtr(source).?.copyInto(&value);
            if (!point and dim == 2 and self.active_guards.len != 0) {
                if (try self.tightenBound(source, &value)) self.used_guards = true;
            }
            const slot = try self.cache.reserve(self.allocator, symbol.index);
            value.copyInto(slot);
        }

        /// A point has one truth value. A box returns null unless the
        /// predicate holds everywhere or nowhere. An invalid operation or
        /// a domain that needs subdivision still reports its own error.
        pub fn compare(self: *Self, id: expr.Id) !if (point) bool else ?bool {
            const p = self.bindings.program;
            const r = try p.relation(id);
            if (point) {
                const a = try self.operand(r.left.index);
                const b = try self.operand(r.right.index);
                return r.op.matches(std.math.order(a, b));
            }
            const left_lit = try p.nodes[r.left.index].comparisonLiteral();
            if (left_lit == null) try self.ensure(r.left.index);
            const right_lit = try p.nodes[r.right.index].comparisonLiteral();
            if (right_lit == null) try self.ensure(r.right.index);
            var lit_a: T = undefined;
            var lit_b: T = undefined;
            const a: *const T = if (left_lit) |x| blk: {
                lit_a.setConstant(x);
                break :blk &lit_a;
            } else self.cache.getPtr(r.left.index).?;
            const b: *const T = if (right_lit) |x| blk: {
                lit_b.setConstant(x);
                break :blk &lit_b;
            } else self.cache.getPtr(r.right.index).?;

            // Only the dependencies of this relation affect its proof.
            // Even identical formulas have to be defined on the box.
            if (a.estimated or b.estimated) return null;
            if (a.range.compare(r.op, b.range)) |decision| return decision.truth;
            if (a.isPoint() or b.isPoint()) return null;
            // Identical programs in this pass must have identical ranges.
            // Avoid walking either DAG when an endpoint rules that out.
            if (a.range.lo == b.range.lo and a.range.hi == b.range.hi and
                try p.sameFormula(r.left.index, r.right.index, self.remaining)) return r.op.matches(.eq);
            return a.compareModels(r.op, b);
        }

        // Use the solver's exact threshold contract. Ordinary arithmetic
        // may convert an integer to f64 even when a comparison cannot.
        /// Tighten a bound's range under active 2D path guards, combining
        /// IEEE 754 subtraction monotonicity (when the operand index is known)
        /// with constrained Bernstein bounds. Returns true if range tightened.
        pub fn tightenBound(self: *const Self, node_index: ?u32, bound: *T) !bool {
            if (point or dim != 2 or self.active_guards.len == 0) return false;
            var changed = false;
            if (node_index) |idx| {
                const p = self.bindings.program;
                const node = p.nodes[idx];
                if (node.op == .arithmetic and node.op.arithmetic == .subtract) {
                    const l, const r = node.data.inputs;
                    if (try self.applyGuardMonotonicity(l, r, bound)) changed = true;
                } else if (node.op == .arithmetic and node.op.arithmetic == .divide) {
                    const l, const r = node.data.inputs;
                    if (try self.applyGuardDivisionUnit(l, r, bound)) changed = true;
                } else if (node.op == .unary and node.op.unary == .negate) {
                    const inner = p.nodes[node.data.inputs[0]];
                    if (inner.op == .arithmetic and inner.op.arithmetic == .subtract) {
                        const l, const r = inner.data.inputs;
                        if (try self.applyGuardMonotonicity(r, l, bound)) changed = true;
                    }
                }
            }
            var polys: [@import("../algebra.zig").constrained.max_guards]T.Guard = undefined;
            const n = @min(self.active_guards.len, polys.len);
            for (0..n) |k| polys[k] = self.active_guards[k].guard;
            const tight = bound.constrainedRange(polys[0..n]) orelse return changed;
            if (tight.lo > bound.range.lo or tight.hi < bound.range.hi) {
                bound.range.lo = @max(bound.range.lo, tight.lo);
                bound.range.hi = @min(bound.range.hi, tight.hi);
                changed = true;
            }
            return changed;
        }

        fn applyGuardMonotonicity(self: *const Self, l: u32, r: u32, bound: *T) !bool {
            var changed = false;
            for (self.active_guards) |*gc| {
                const gl = gc.le_left orelse continue;
                const gr = gc.le_right orelse continue;
                if (bound.range.lo < 0 and
                    try self.bindings.program.sameFormula(gl, r, self.remaining) and
                    try self.bindings.program.sameFormula(gr, l, self.remaining))
                {
                    bound.range.lo = 0;
                    changed = true;
                } else if (bound.range.hi > 0 and
                    try self.bindings.program.sameFormula(gl, l, self.remaining) and
                    try self.bindings.program.sameFormula(gr, r, self.remaining))
                {
                    bound.range.hi = 0;
                    changed = true;
                }
            }
            return changed;
        }

        /// IEEE 754 division monotonicity: if 0 <= a <= b and b > 0 under an
        /// active guard, then fl(a / b) is strictly in [0, 1].
        fn applyGuardDivisionUnit(self: *const Self, num: u32, den: u32, bound: *T) !bool {
            const num_bound = self.cache.getPtr(num) orelse return false;
            if (!(num_bound.range.lo >= 0)) return false;
            var changed = false;
            for (self.active_guards) |*gc| {
                const match_num = if (gc.le_left) |gl|
                    try self.bindings.program.sameFormula(gl, num, self.remaining)
                else if (gc.le_left_const) |c|
                    (num_bound.range.lo == c and num_bound.range.hi == c)
                else
                    false;
                if (!match_num) continue;
                const match_den = if (gc.le_right) |gr|
                    try self.bindings.program.sameFormula(gr, den, self.remaining)
                else
                    false;
                if (!match_den) continue;
                if (bound.range.lo < 0) {
                    bound.range.lo = 0;
                    changed = true;
                }
                if (bound.range.hi > 1) {
                    bound.range.hi = 1;
                    changed = true;
                }
            }
            return changed;
        }

        fn operand(self: *Self, index: u32) Error!T {
            if (try self.bindings.program.nodes[index].comparisonLiteral()) |x| return constant(x);
            return self.visit(index);
        }

        fn ensure(self: *Self, i: u32) Error!void {
            if (self.cache.getPtr(i) != null) return;
            if (self.remaining.* == 0) return error.ExpressionLimit;
            self.remaining.* -= 1;
            const node = try self.bindings.program.analysisNode(i);
            switch (node.op) {
                .symbol => {
                    inline for (0..dim) |axis| {
                        if (i == self.bindings.indices[axis]) {
                            const x = self.inputs[axis];
                            const slot = try self.cache.reserve(self.allocator, i);
                            slot.setVariable(axis, x.lo, x.hi);
                            return;
                        }
                    }
                    return error.Unsupported;
                },
                .integer => {
                    const slot = try self.cache.reserve(self.allocator, i);
                    slot.setConstant(@floatFromInt(node.data.integer));
                },
                .quantity => {
                    const slot = try self.cache.reserve(self.allocator, i);
                    slot.setConstant(node.data.number);
                },
                .unary => |op| {
                    const arg = node.data.inputs[0];
                    try self.ensure(arg);
                    const value = self.cache.getPtr(arg).?.unary(op) catch |err| blk: {
                        if (!point and dim == 2 and err == error.Subdivide and self.active_guards.len != 0) {
                            var tightened: T = undefined;
                            self.cache.getPtr(arg).?.copyInto(&tightened);
                            if (try self.tightenBound(arg, &tightened)) {
                                self.used_guards = true;
                                break :blk try tightened.unary(op);
                            }
                        }
                        return err;
                    };
                    self.estimated = self.estimated or value.estimated;
                    const slot = try self.cache.reserve(self.allocator, i);
                    value.copyInto(slot);
                },
                .arithmetic => |op| {
                    const l, const r = node.data.inputs;
                    try self.ensure(l);
                    try self.ensure(r);
                    var value = self.cache.getPtr(l).?.binary(op, self.cache.getPtr(r).?) catch |err| blk: {
                        if (!point and dim == 2 and err == error.Subdivide and self.active_guards.len != 0) {
                            var lt: T = undefined;
                            var rt: T = undefined;
                            self.cache.getPtr(l).?.copyInto(&lt);
                            self.cache.getPtr(r).?.copyInto(&rt);
                            const changed_l = try self.tightenBound(l, &lt);
                            const changed_r = try self.tightenBound(r, &rt);
                            if (changed_l or changed_r) {
                                self.used_guards = true;
                                break :blk try lt.binary(op, &rt);
                            }
                        }
                        return err;
                    };
                    // Interval products treat factors as independent. Equal
                    // factors can cross zero without a negative product.
                    if (op == .multiply and value.range.lo < 0 and try self.bindings.program.sameFormula(l, r, self.remaining))
                        value.range.lo = 0;
                    // IEEE 754 subtraction monotonicity: if active guards
                    // certify r <= l then fl(l - r) >= 0 (and symmetrically).
                    if (!point and dim == 2 and op == .subtract and self.active_guards.len != 0) {
                        if (try self.applyGuardMonotonicity(l, r, &value)) self.used_guards = true;
                    }
                    self.estimated = self.estimated or value.estimated;
                    const slot = try self.cache.reserve(self.allocator, i);
                    value.copyInto(slot);
                },
                .extremum => |kind| {
                    const l, const r = node.data.inputs;
                    try self.ensure(l);
                    try self.ensure(r);
                    const value = self.cache.getPtr(l).?.extremum(kind, self.cache.getPtr(r).?);
                    self.estimated = self.estimated or value.estimated;
                    const slot = try self.cache.reserve(self.allocator, i);
                    value.copyInto(slot);
                },
                .relation => return error.Unsupported,
            }
        }

        fn visit(self: *Self, i: u32) Error!T {
            if (self.cache.get(i)) |hit| return hit;
            if (self.remaining.* == 0) return error.ExpressionLimit;
            self.remaining.* -= 1;
            const node = try self.bindings.program.analysisNode(i);
            const result: T = switch (node.op) {
                .symbol => blk: {
                    inline for (0..dim) |axis| {
                        if (i == self.bindings.indices[axis]) {
                            break :blk self.inputs[axis];
                        }
                    }
                    return error.Unsupported;
                },
                .integer => constant(@floatFromInt(node.data.integer)),
                .quantity => constant(node.data.number),
                .unary => |op| try op.scalar(try self.visit(node.data.inputs[0])),
                .arithmetic => |op| blk: {
                    const l, const r = node.data.inputs;
                    break :blk try op.scalar(try self.visit(l), try self.visit(r));
                },
                .extremum => |kind| kind.apply(try self.visit(node.data.inputs[0]), try self.visit(node.data.inputs[1])),
                .relation => return error.Unsupported,
            };
            try self.cache.put(self.allocator, i, result);
            return result;
        }
    };
}
