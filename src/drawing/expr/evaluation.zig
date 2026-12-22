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
        const Error = Allocator.Error || if (point) error{ Unsupported, ExpressionLimit, NonFinite, DivisionByZero } else T.Error;

        bindings: expr.Bindings(dim),
        allocator: Allocator,
        remaining: *usize,
        // Axis symbols are ordinary memoized nodes. Keep only the raw
        // coordinates here, not a second copy of every coefficient net.
        inputs: [dim]Input = undefined,
        cache: @import("memo.zig").Local(T),
        estimated: if (point) void else bool = if (point) {} else false,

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
        }

        fn constant(x: f64) T {
            return if (point) x else .constant(x);
        }

        pub fn evaluate(self: *Self, root: expr.Operand) !T {
            switch (root) {
                .ref => |id| {
                    _ = try self.bindings.program.scalar(id);
                    return self.visit(id.index);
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
            if (self.cache.get(symbol.index) != null) return error.InvalidExpression;
            const value = try self.visit(source);
            if (self.remaining.* == 0) return error.ExpressionLimit;
            self.remaining.* -= 1;
            try self.cache.put(self.allocator, symbol.index, value);
        }

        /// A point has one truth value. A box returns null unless the
        /// predicate holds everywhere or nowhere. An invalid operation or
        /// a domain that needs subdivision still reports its own error.
        pub fn compare(self: *Self, id: expr.Id) !if (point) bool else ?bool {
            const p = self.bindings.program;
            const r = try p.relation(id);
            const a = try self.operand(r.left.index);
            const b = try self.operand(r.right.index);
            if (point) return r.op.matches(std.math.order(a, b));

            // Only the dependencies of this relation affect its proof.
            // Even identical formulas have to be defined on the box.
            if (a.estimated or b.estimated) return null;
            if (a.range.compare(r.op, b.range)) |decision| return decision.truth;
            if (a.isPoint() or b.isPoint()) return null;
            // Identical programs in this pass must have identical ranges.
            // Avoid walking either DAG when an endpoint rules that out.
            if (a.range.lo == b.range.lo and a.range.hi == b.range.hi and
                try p.sameFormula(r.left.index, r.right.index, self.remaining)) return r.op.matches(.eq);
            return a.compareModels(r.op, &b);
        }

        // Use the solver's exact threshold contract. Ordinary arithmetic
        // may convert an integer to f64 even when a comparison cannot.
        fn operand(self: *Self, index: u32) Error!T {
            if (try self.bindings.program.nodes[index].comparisonLiteral()) |x| return constant(x);
            return self.visit(index);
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
                            const x = self.inputs[axis];
                            break :blk if (point) x else .variable(axis, x.lo, x.hi);
                        }
                    }
                    return error.Unsupported;
                },
                .integer => constant(@floatFromInt(node.data.integer)),
                .quantity => constant(node.data.number),
                .unary => |op| blk: {
                    const a = try self.visit(node.data.inputs[0]);
                    break :blk if (point) try op.scalar(a) else try a.unary(op);
                },
                .arithmetic => |op| blk: {
                    const l, const r = node.data.inputs;
                    const a = try self.visit(l);
                    const b = try self.visit(r);
                    if (point) break :blk try op.scalar(a, b);
                    var value = try a.binary(op, b);
                    // Interval products treat factors as independent. Equal
                    // factors can cross zero without a negative product.
                    if (op == .multiply and value.range.lo < 0 and try self.bindings.program.sameFormula(l, r, self.remaining))
                        value.range.lo = 0;
                    break :blk value;
                },
                .extremum => |kind| blk: {
                    const a = try self.visit(node.data.inputs[0]);
                    const b = try self.visit(node.data.inputs[1]);
                    break :blk if (point) kind.apply(a, b) else a.extremum(kind, b);
                },
                .relation => return error.Unsupported,
            };
            if (!point) self.estimated = self.estimated or result.estimated;
            try self.cache.put(self.allocator, i, result);
            return result;
        }
    };
}
