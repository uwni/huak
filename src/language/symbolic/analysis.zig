//! Interval solving and formula construction use the same scalar operands.
//! Only ordered intervals need a solver. Conditional execution suspends on relations.
const expr = @import("../../drawing/expr.zig");
const units = @import("../../drawing/units.zig");
const expressions = @import("scalar.zig");
const Operand = expr.Operand;

/// The output of symbolic execution, independent of the input dimension.
pub const Plan = enum { formula, intervals, blocks };

pub const Intervals = struct {
    pub const plan: Plan = .intervals;
    pub const dim = 1;
    pub const Boolean = bool;
    const Value = Terms.Value;
    pub const Domain = expr.partition.Interval;
    const Terms = expressions.Terms(Intervals);

    solver: *expr.Solver,

    /// Consume the solver's slice in place. The typed stack value exists
    /// only while executing that interval, even for a many-way split.
    pub const Parts = struct {
        items: []const expr.Solver.Region,

        pub fn len(self: Parts) usize {
            return self.items.len;
        }

        pub fn next(self: *Parts, domain: *Domain) Value {
            const part = self.items[0];
            self.items = self.items[1..];
            domain.* = part.domain;
            return switch (part.result) {
                .truth => |flag| .{ .boolean = flag },
                .value => |v| switch (v) {
                    .ref => |id| .{ .scalar = id },
                    .integer => |i| .{ .int = i },
                    .quantity => |q| .{ .number = q.value },
                },
            };
        }
    };

    fn split(items: []const expr.Solver.Region) Terms.Result {
        return .{ .regions = .{ .items = items } };
    }

    pub fn unary(self: Intervals, terms: *Terms, op: units.Unary, arg: expr.Id, d: Domain) !Terms.Result {
        return switch (op) {
            .sin, .cos => .{ .value = .{ .scalar = try terms.builder.unary(terms.arena, op, arg) } },
            else => split(try self.solver.unary(&terms.builder, terms.variables[0], op, arg, d)),
        };
    }

    pub fn extremum(self: Intervals, terms: *Terms, kind: expr.Extremum, a: Operand, b: Operand, d: Domain) !Terms.Result {
        return split(try self.solver.extremum(&terms.builder, terms.variables[0], kind, a, b, d));
    }

    pub fn arithmetic(self: Intervals, terms: *Terms, op: units.Arithmetic, a: Operand, b: Operand, d: Domain) !Terms.Result {
        return switch (try self.solver.arithmetic(&terms.builder, terms.variables[0], op, a, b, d)) {
            .scalar => |id| .{ .value = .{ .scalar = id } },
            .regions => |parts| split(parts),
        };
    }

    pub fn compare(self: Intervals, terms: *Terms, op: expr.Comparison, a: Operand, b: Operand, d: Domain) !Terms.Result {
        return split(try self.solver.solve(terms.builder.program(), terms.variables[0], a, op, b, d));
    }
};

/// Polynomial extraction defers exact arithmetic to the root isolator.
/// General scalar formulas defer real-domain checks to point/box evaluation.
/// Conditional formulas retain comparisons for the next consumer.
pub fn Formula(comptime dimensions: usize, comptime mode: enum { polynomial, scalar, conditional }) type {
    if (dimensions != 1 and dimensions != 2) @compileError("expected one or two independent variables");
    return struct {
        const Self = @This();
        pub const dim = dimensions;
        pub const plan: Plan = if (mode == .conditional) .blocks else .formula;
        pub const Domain = void;
        pub const Parts = noreturn;
        pub const keep_eager = mode != .polynomial;
        pub const Boolean = if (plan == .blocks) @import("boolean.zig").Predicate else bool;
        const Terms = expressions.Terms(Self);

        pub fn unary(_: Self, terms: *Terms, op: units.Unary, arg: expr.Id, _: void) !Terms.Result {
            if (mode == .polynomial) return error.Unsupported;
            return .{ .value = .{ .scalar = try terms.builder.unary(terms.arena, op, arg) } };
        }

        pub fn arithmetic(_: Self, terms: *Terms, op: units.Arithmetic, a: Operand, b: Operand, _: void) !Terms.Result {
            return .{ .value = .{ .scalar = try terms.builder.binary(terms.arena, op, a, b) } };
        }

        pub fn extremum(_: Self, terms: *Terms, op: expr.Extremum, a: Operand, b: Operand, _: void) !Terms.Result {
            // The VM can select a literal integer. Rounding it to f64 here
            // could change subsequent integer arithmetic.
            if (mode == .polynomial or a == .integer or b == .integer) return error.Unsupported;
            return .{ .value = .{ .scalar = try terms.builder.extremum(terms.arena, op, a, b) } };
        }

        pub fn compare(_: Self, terms: *Terms, op: expr.Comparison, a: Operand, b: Operand, _: void) !Terms.Result {
            if (plan == .blocks) return .{ .relation = try terms.builder.relate(terms.arena, op, a, b) };
            return error.Unsupported;
        }
    };
}
