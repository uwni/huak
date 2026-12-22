//! Compile the reachable part of a scalar DAG to univariate Bernstein
//! coefficients. Each root has at most one dimensionless variable on [0, 1].
const std = @import("std");
const expr = @import("../expr.zig");
const algebra = @import("../algebra.zig");
const Dimension = @import("../units.zig").Dimension;
const Allocator = std.mem.Allocator;

/// Both motion compilation and affine graph recognition use this polynomial
/// arithmetic, including the same degree, division and uncertainty checks.
pub fn binary(comptime P: type, kind: @import("../units.zig").Arithmetic, a: *const P, b: *const P) !P {
    if (kind == .multiply) return a.mul(b);
    var result: P = undefined;
    a.copyInto(&result);
    switch (kind) {
        .add, .subtract => try result.combine(if (kind == .add) .add else .subtract, b),
        .divide => try result.divideByConstant(b),
        .power, .remainder => return error.NotPolynomial,
        .multiply => unreachable,
    }
    return result;
}

pub fn Compiler(comptime max_degree: usize, comptime max_depth: usize) type {
    const P = algebra.bernstein.Polynomial(1, max_degree);
    const slots = max_depth + 1;
    return struct {
        const Self = @This();
        pub const Compiled = struct { poly: P, dimension: Dimension };
        const Result = struct { poly: P, symbol: ?u32 = null };
        const Error = expr.LookupError || Allocator.Error || error{
            ExpressionLimit,
            MultipleSymbols,
            DimensionMismatch,
            NotPolynomial,
            NonConstantDivisor,
            DivisionByZero,
            PrecisionRange,
            DegreeLimit,
            NonFinite,
        };

        gpa: Allocator,
        program: expr.Program,
        remaining: usize,

        cache: @import("memo.zig").Memo(Result, slots),

        /// Use an allocator that can release old buffers during growth.
        /// The program must remain immutable for this compiler's lifetime.
        pub fn init(self: *Self, gpa: Allocator, program: expr.Program, work_limit: usize) void {
            // Initialize only the metadata in place. Returning an aggregate
            // here can copy the entire unused coefficient array.
            self.gpa = gpa;
            self.program = program;
            self.remaining = work_limit;
            self.cache.init();
        }

        pub fn deinit(self: *Self) void {
            self.cache.deinit(self.gpa);
            self.* = undefined;
        }

        /// Charge one unit per distinct reachable node or inline literal.
        /// The returned polynomial owns its coefficients.
        pub fn compile(self: *Self, root: expr.Operand) !Compiled {
            const node = try root.resolve(self.program);
            if (node.depth > max_depth) return error.ExpressionLimit;
            if (root != .ref) {
                if (!algebra.takeWork(&self.remaining, 1)) return error.ExpressionLimit;
                return .{ .poly = try constant(&node), .dimension = node.dimension };
            }
            return .{ .poly = (try self.visit(root.ref.index)).poly, .dimension = node.dimension };
        }

        fn constant(node: *const expr.Node) !P {
            return P.constant(switch (node.op) {
                .integer => @floatFromInt(node.data.integer),
                .quantity => node.data.number,
                else => unreachable,
            });
        }

        fn visit(self: *Self, index: u32) Error!Result {
            if (self.cache.get(index)) |p| return p;
            if (!algebra.takeWork(&self.remaining, 1)) return error.ExpressionLimit;
            const node = &self.program.nodes[index];
            const p: Result = switch (node.op) {
                .integer, .quantity => .{ .poly = try constant(node) },
                .symbol => blk: {
                    if (!node.dimension.eql(.scalar)) return error.DimensionMismatch;
                    break :blk .{ .poly = P.variable(0, 0, 1), .symbol = index };
                },
                .unary => |op| blk: {
                    if (op != .negate) return error.NotPolynomial;
                    const operand = try self.visit(node.data.inputs[0]);
                    // Preserve the uncertainty of multiplication by -1.
                    break :blk .{ .poly = try (try P.constant(-1)).mul(&operand.poly), .symbol = operand.symbol };
                },
                .arithmetic => |kind| blk: {
                    var left = try self.visit(node.data.inputs[0]);
                    const right = try self.visit(node.data.inputs[1]);
                    if (left.symbol != null and right.symbol != null and left.symbol != right.symbol) return error.MultipleSymbols;
                    if (left.symbol == null) left.symbol = right.symbol;
                    left.poly = try binary(P, kind, &left.poly, &right.poly);
                    break :blk left;
                },
                .extremum => return error.NotPolynomial,
                .relation => return error.ExpectedScalar,
            };
            try self.cache.put(self.gpa, index, p);
            return p;
        }
    };
}
