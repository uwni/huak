//! Dimensioned scalar expressions. Builders append in evaluation order.
//! An Id names a node for the builder's lifetime, including across growth.
//! Neither nodes nor edges contain VM values, source locations or geometry.
const std = @import("std");
const algebra = @import("algebra.zig");
const units = @import("units.zig");
const Allocator = std.mem.Allocator;
const Dimension = units.Dimension;

pub const bernstein = @import("expr/bernstein.zig");
pub const partition = @import("expr/partition.zig");
pub const Solver = @import("expr/Solver.zig");
pub const roots = @import("expr/roots.zig");
pub const gradient = @import("expr/gradient.zig");
pub const memo = @import("expr/memo.zig");
pub const range = @import("expr/range.zig");
const evaluation = @import("expr/evaluation.zig");
pub const PointValues = evaluation.PointValues;
pub const Bounds = evaluation.Bounds;

pub const Id = struct { owner: u32, index: u32 };
pub const Comparison = enum {
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,

    pub fn matches(op: Comparison, order: std.math.Order) bool {
        return switch (op) {
            .equal => order == .eq,
            .not_equal => order != .eq,
            .less => order == .lt,
            .less_equal => order != .gt,
            .greater => order == .gt,
            .greater_equal => order != .lt,
        };
    }

    pub fn negate(op: Comparison) Comparison {
        return switch (op) {
            .equal => .not_equal,
            .not_equal => .equal,
            .less => .greater_equal,
            .less_equal => .greater,
            .greater => .less_equal,
            .greater_equal => .less,
        };
    }
};
pub const Relation = struct { op: Comparison, left: Id, right: Id };
pub const Extremum = enum {
    min,
    max,
    /// Equality selects the first operand, including its numeric type.
    pub fn first(kind: Extremum) Comparison {
        return if (kind == .min) .less_equal else .greater_equal;
    }

    pub fn apply(kind: Extremum, a: f64, b: f64) f64 {
        return if (kind.first().matches(std.math.order(a, b))) a else b;
    }
};

/// The builder retains literal integers exactly. Conversion to a floating
/// coefficient is a choice of the consumer.
pub const Operand = union(enum) {
    ref: Id,
    integer: i64,
    quantity: units.Quantity,

    /// A scalar copy for consumers that also accept inline literals.
    /// Resolving a literal does not insert it into the program.
    pub fn resolve(self: Operand, program: Program) !Node {
        return switch (self) {
            .ref => |id| (try program.scalar(id)).*,
            .integer => |i| .{ .op = .integer, .dimension = .scalar, .data = .{ .integer = i } },
            .quantity => |q| .{ .op = .quantity, .dimension = q.dimension, .data = .{ .number = (try q.checked()).value } },
        };
    }
};

/// Edges are local indices into the same immutable prefix. Only roots
/// crossing the API boundary need an owner. Depth counts edges, not nodes.
pub const Node = struct {
    op: union(enum) {
        symbol,
        integer,
        quantity,
        unary: units.Unary,
        arithmetic: units.Arithmetic,
        // First input is the active formula on this restricted domain.
        // Retain the other operand to evaluate a rounded, open boundary.
        extremum: Extremum,
        relation: Comparison,
    },
    dimension: Dimension,
    depth: u32 = 0,
    data: union {
        integer: i64,
        number: f64,
        inputs: [2]u32,
    },

    /// A comparison threshold must survive conversion to an interval end.
    pub fn comparisonLiteral(self: Node) error{Unsupported}!?f64 {
        if (!self.dimension.eql(.scalar)) return error.Unsupported;
        return switch (self.op) {
            .quantity => self.data.number,
            .integer => blk: {
                const n: f64 = @floatFromInt(self.data.integer);
                if (@as(i128, @intFromFloat(n)) != self.data.integer) return error.Unsupported;
                break :blk n;
            },
            else => null,
        };
    }
};

pub const LookupError = error{ ForeignExpression, InvalidExpression, ExpectedScalar, ExpectedRelation };

/// Program.bind validates the owners once. Only local indices are needed
/// when a reachable symbol is read. The program is borrowed and immutable.
pub fn Bindings(comptime dim: usize) type {
    if (dim != 1 and dim != 2) @compileError("expected one or two scalar parameters");
    return struct {
        program: Program,
        indices: [dim]u32,
    };
}

/// Read-only program borrowed from a Builder. Readers can run concurrently
/// until the next builder mutation or deinit. Roots are passed separately.
pub const Program = struct {
    owner: u32,
    nodes: []const Node,

    pub fn get(self: Program, id: Id) LookupError!*const Node {
        if (id.owner != self.owner) return error.ForeignExpression;
        if (id.index >= self.nodes.len) return error.InvalidExpression;
        return &self.nodes[id.index];
    }

    pub fn scalar(self: Program, id: Id) LookupError!*const Node {
        const node = try self.get(id);
        if (node.op == .relation) return error.ExpectedScalar;
        return node;
    }

    pub fn relation(self: Program, id: Id) LookupError!Relation {
        const node = try self.get(id);
        if (node.op != .relation) return error.ExpectedRelation;
        return .{
            .op = node.op.relation,
            .left = .{ .owner = self.owner, .index = node.data.inputs[0] },
            .right = .{ .owner = self.owner, .index = node.data.inputs[1] },
        };
    }

    pub fn checkVariable(self: Program, x: Id) !void {
        const n = try self.scalar(x);
        if (n.op != .symbol or !n.dimension.eql(.scalar)) return error.Unsupported;
    }

    /// Bind axes in caller order, independently of node insertion order.
    pub fn bind(self: Program, comptime dim: usize, variables: [dim]Id) !Bindings(dim) {
        var result: Bindings(dim) = .{ .program = self, .indices = undefined };
        inline for (variables, 0..) |v, axis| {
            try self.checkVariable(v);
            inline for (0..axis) |previous| {
                if (result.indices[previous] == v.index) return error.DuplicateVariable;
            }
            result.indices[axis] = v.index;
        }
        return result;
    }

    /// Recursive scalar analyses share the same stack bound.
    /// Indices below a validated root belong to its immutable prefix.
    pub fn analysisNode(self: Program, i: u32) error{ ExpressionLimit, Unsupported }!*const Node {
        const n = &self.nodes[i];
        if (n.depth > 64) return error.ExpressionLimit;
        if (!n.dimension.eql(.scalar)) return error.Unsupported;
        return n;
    }

    /// Structural equality preserves operand order, literal type, signed
    /// zeros and symbol identity. No algebraic rewrites or persistent index.
    pub fn sameFormula(self: Program, a: u32, b: u32, remaining: *usize) error{ ExpressionLimit, Unsupported }!bool {
        if (a == b) return true;
        if (!algebra.takeWork(remaining, 1)) return error.ExpressionLimit;
        const l = try self.analysisNode(a);
        const r = try self.analysisNode(b);
        if (l.depth != r.depth or !std.meta.eql(l.op, r.op)) return false;
        return switch (l.op) {
            .symbol => false,
            .integer => l.data.integer == r.data.integer,
            .quantity => @as(u64, @bitCast(l.data.number)) == @as(u64, @bitCast(r.data.number)),
            .unary => self.sameFormula(l.data.inputs[0], r.data.inputs[0], remaining),
            .arithmetic, .extremum, .relation => try self.sameFormula(l.data.inputs[0], r.data.inputs[0], remaining) and try self.sameFormula(l.data.inputs[1], r.data.inputs[1], remaining),
        };
    }
};

// A builder may move, or a new runtime may occupy a previous one's address.
// Reserve zero for an empty builder. Never wrap and revive stale handles.
var last_owner = std.atomic.Value(u32).init(0);

fn nextOwner() error{ExpressionOwnerLimit}!u32 {
    var old = last_owner.load(.monotonic);
    while (old != std.math.maxInt(u32)) {
        old = last_owner.cmpxchgWeak(old, old + 1, .monotonic, .monotonic) orelse return old + 1;
    }
    return error.ExpressionOwnerLimit;
}

pub const Builder = struct {
    const Nodes = std.ArrayList(Node);
    nodes: Nodes = .empty,
    owner: u32 = 0,
    max_nodes: u32 = std.math.maxInt(u32),

    pub fn deinit(self: *Builder, a: Allocator) void {
        self.nodes.deinit(a);
        self.* = undefined;
    }

    pub fn program(self: *const Builder) Program {
        return .{ .owner = self.owner, .nodes = self.nodes.items };
    }

    fn reserve(self: *Builder, a: Allocator, count: usize) !void {
        const len = self.nodes.items.len;
        if (count > self.max_nodes -| len) return error.ExpressionLimit;
        const needed = len + count;
        if (needed > self.nodes.capacity) {
            try self.nodes.ensureTotalCapacityPrecise(a, @min(self.max_nodes, Nodes.growCapacity(needed)));
        }
        if (self.owner == 0) self.owner = try nextOwner();
    }

    fn appendReserved(self: *Builder, node: Node) Id {
        const i = self.nodes.items.len;
        self.nodes.appendAssumeCapacity(node);
        return .{ .owner = self.owner, .index = @intCast(i) };
    }

    /// Each call introduces a distinct independent variable.
    pub fn symbol(self: *Builder, a: Allocator, dimension: Dimension) !Id {
        try self.reserve(a, 1);
        return self.appendReserved(.{ .op = .symbol, .dimension = dimension, .data = .{ .inputs = .{ 0, 0 } } });
    }

    pub fn scalar(self: *Builder, a: Allocator, input: Operand) !Id {
        const node = try input.resolve(self.program());
        if (input == .ref) return input.ref;
        try self.reserve(a, 1);
        return self.appendReserved(node);
    }

    pub fn unary(self: *Builder, a: Allocator, op: units.Unary, id: Id) !Id {
        const n = (try self.program().scalar(id)).*;
        const dimension = try op.resultDimension(n.dimension);
        try self.reserve(a, 1);
        return self.appendReserved(.{ .op = .{ .unary = op }, .dimension = dimension, .depth = n.depth + 1, .data = .{ .inputs = .{ id.index, id.index } } });
    }

    pub fn binary(self: *Builder, a: Allocator, op: units.Arithmetic, left: Operand, right: Operand) !Id {
        return self.pair(a, .{ .arithmetic = op }, left, right);
    }

    pub fn relate(self: *Builder, a: Allocator, op: Comparison, left: Operand, right: Operand) !Id {
        return self.pair(a, .{ .relation = op }, left, right);
    }

    pub fn extremum(self: *Builder, a: Allocator, kind: Extremum, active: Operand, other: Operand) !Id {
        return self.pair(a, .{ .extremum = kind }, active, other);
    }

    /// Inserting an operator and any literal operands is one transaction.
    fn pair(self: *Builder, a: Allocator, op: @FieldType(Node, "op"), left: Operand, right: Operand) !Id {
        // Resolve both inputs against the same prefix before inserting
        // literals or growing the buffer.
        const l = try left.resolve(self.program());
        const r = try right.resolve(self.program());
        const dimension = switch (op) {
            .arithmetic => |kind| try kind.resultDimension(l.dimension, r.dimension) orelse switch (r.op) {
                .integer => try l.dimension.powered(r.data.integer),
                .quantity => try l.dimension.poweredByNumber(r.data.number),
                else => return error.InvalidPower,
            },
            .relation, .extremum => if (l.dimension.eql(r.dimension)) l.dimension else return error.DimensionMismatch,
            else => unreachable,
        };
        try self.reserve(a, @as(usize, 1) + @intFromBool(left != .ref) + @intFromBool(right != .ref));
        const x = if (left == .ref) left.ref else self.appendReserved(l);
        const y = if (right == .ref) right.ref else self.appendReserved(r);
        return self.appendReserved(.{
            .op = op,
            .dimension = dimension,
            .depth = @max(l.depth, r.depth) + 1,
            .data = .{ .inputs = .{ x.index, y.index } },
        });
    }
};

test {
    _ = @import("tests/expr/evaluation.zig");
    _ = @import("tests/expr/comparison.zig");
    _ = @import("tests/expr/scalar_bound.zig");
    _ = partition;
    _ = Solver;
    _ = @import("tests/expr.zig");
}
