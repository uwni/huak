//! Real roots and machine predicate solutions have different contracts.
//! Here every literal is interpreted as its exact value after scalar binding.
//! Do not use the real roots to decide which bytecode branch is taken.
const std = @import("std");
const expr = @import("../expr.zig");
const algebra = @import("../algebra.zig");
const Q = algebra.Rational;
const Interval = expr.partition.Interval;
const Allocator = std.mem.Allocator;
const max_degree = 12;
const P = algebra.power.Polynomial(max_degree + 1);
const Error = Allocator.Error || error{ ExpressionLimit, Unsupported, DivisionByZero, NonFinite, CoefficientLimit, InvalidShape };
const Compiler = struct {
    arena: Allocator,
    program: expr.Program,
    x: u32,
    memo: @import("memo.zig").Local(P) = .{},
    work: *usize,

    fn visit(self: *Compiler, i: u32) Error!P {
        if (self.memo.get(i)) |p| return p;
        if (!algebra.takeWork(self.work, 1)) return error.ExpressionLimit;
        const node = try self.program.analysisNode(i);
        const a = self.arena;
        const p: P = switch (node.op) {
            .integer => try .scalar(try Q.fromInt(a, node.data.integer)),
            .quantity => try .constant(a, node.data.number),
            .symbol => blk: {
                if (i != self.x) return error.Unsupported;
                const t = try P.init(a, 2, 1);
                t.c[1] = try .from(a, 1);
                break :blk t;
            },
            .unary => |op| blk: {
                if (op != .negate) return error.Unsupported;
                const v = try self.visit(node.data.inputs[0]);
                break :blk try v.affine(try Q.from(a, -1), try Q.from(a, 0));
            },
            .arithmetic => |op| blk: {
                const l = try self.visit(node.data.inputs[0]);
                const r = try self.visit(node.data.inputs[1]);
                break :blk switch (op) {
                    .add => try l.add(r),
                    .subtract => try l.add(try r.affine(try Q.from(a, -1), try Q.from(a, 0))),
                    .multiply => try l.mul(r),
                    .divide => if (r.nx == 1) try l.affine(try (try Q.from(a, 1)).div(r.c[0]), try Q.from(a, 0)) else return error.Unsupported,
                    .power => try power(l, r),
                    .remainder => return error.Unsupported,
                };
            },
            .relation, .extremum => return error.Unsupported,
        };
        try self.memo.put(a, i, p);
        return p;
    }

    fn power(base: P, e: P) Error!P {
        if (e.nx != 1) return error.Unsupported;
        const n = e.c[0].float();
        if (n < 0 or @trunc(n) != n) return error.Unsupported;
        if (n > max_degree) return error.ExpressionLimit;
        if (!e.c[0].equal(try Q.from(base.arena(), n))) return error.Unsupported;
        var k: usize = @intFromFloat(n);
        var result = try P.constant(base.arena(), 1);
        var factor = base;
        while (k > 0) : (k >>= 1) {
            if (k & 1 != 0) result = try result.mul(factor);
            if (k > 1) factor = try factor.mul(factor);
        }
        return result;
    }
};

pub const Found = struct {
    roots: [max_degree]algebra.sturm.Root = undefined,
    len: usize = 0,
    all: bool = false,
};

/// A function includes eagerly evaluated locals, even when the returned
/// polynomial does not refer to them. A domain test only owns its own DAG.
pub const Scope = union(enum) {
    /// On an extraction error, identify the first failing node in program order.
    function: *?usize,
    formula: algebra.sturm.Detail,
};

pub fn isolate(gpa: Allocator, program: expr.Program, x: expr.Id, root: expr.Operand, domain: Interval, remaining: *usize, scope: Scope) !Found {
    if (scope == .function) scope.function.* = null;
    try program.checkVariable(x);
    var budget: algebra.Budget = .{ .child = gpa, .remaining = 8 * 1024 * 1024 };
    const allocator = budget.allocator();
    var pool = std.heap.ArenaAllocator.init(allocator);
    defer pool.deinit();
    var compiler: Compiler = .{ .arena = pool.allocator(), .program = program, .x = x.index, .work = remaining };
    return compute(&compiler, root, domain, allocator, scope) catch |err| switch (err) {
        error.OutOfMemory => if (budget.exhausted) error.ExpressionLimit else error.OutOfMemory,
        error.CoefficientLimit, error.WorkLimit, error.OutputTooSmall => error.ExpressionLimit,
        else => return err,
    };
}

fn compute(c: *Compiler, root: expr.Operand, d: Interval, gpa: Allocator, scope: Scope) !Found {
    if (scope == .function) {
        for (0..c.program.nodes.len) |i| {
            errdefer scope.function.* = i;
            _ = try c.visit(@intCast(i));
        }
    }
    const node = try root.resolve(c.program);
    if (!node.dimension.eql(.scalar)) return error.Unsupported;
    const p = switch (root) {
        .ref => |id| try c.visit(id.index),
        .integer => |k| try P.scalar(try Q.fromInt(c.arena, k)),
        .quantity => |v| try P.constant(c.arena, v.value),
    };
    if (p.nx == 1) return .{ .all = p.c[0].zero() };
    var result: Found = .{};
    const detail = if (scope == .function) .distinct else scope.formula;
    const roots = try algebra.sturm.isolate(c.arena, gpa, p.c, d.low, d.high, c.work, detail, &result.roots);
    for (roots) |r| {
        // A language bracket promises one real root between binary64
        // endpoints. Never collapse a cluster or export borrowed dyadics.
        if (r.local != null) return error.ExpressionLimit;
        if (r.exact() and !d.contains(r.low)) continue;
        result.roots[result.len] = r;
        result.len += 1;
    }
    return result;
}
