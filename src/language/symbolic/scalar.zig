//! Scalar values shared by the symbolic stack and the expression builder.
//! Fold literals with VM operations. Keep unknown operands in execution order
//! and delegate domain restrictions and formula selection to the analysis.
const std = @import("std");
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const expr = @import("drawing").expr;

/// Intervals and single formulas keep a native bool. Only conditional
/// execution has nonliteral booleans on its operand stack.
pub fn StackValue(comptime Boolean: type) type {
    return union(enum) {
        const Value = @This();
        unset,
        int: i64,
        number: f64,
        /// A dimensionless quantity still compares with integers in f64.
        quantity: f64,
        boolean: Boolean,
        scalar: expr.Id,

        pub fn literal(v: bc.Value) !Value {
            try numeric.checkScalar(v);
            return fromFinite(v);
        }

        fn fromFinite(v: bc.Value) !Value {
            return switch (v) {
                .quantity => |q| if (q.dimension.eql(.scalar)) .{ .quantity = q.value } else error.Unsupported,
                inline .int, .number, .boolean => |n, tag| if (Boolean != bool and tag == .boolean)
                    known(n)
                else
                    @unionInit(Value, @tagName(tag), n),
                else => error.Unsupported,
            };
        }

        pub inline fn known(flag: bool) Value {
            return .{ .boolean = if (Boolean == bool) flag else .{ .known = flag } };
        }

        inline fn isLiteral(v: Value) bool {
            if (Boolean != bool and v == .boolean) return v.boolean == .known;
            return v != .scalar;
        }

        fn concrete(self: Value) bc.Value {
            return switch (self) {
                inline .int, .number, .boolean => |n, tag| @unionInit(bc.Value, @tagName(tag), if (Boolean != bool and tag == .boolean) n.known else n),
                .quantity => |x| .{ .quantity = .{ .value = x } },
                .scalar, .unset => unreachable,
            };
        }

        pub fn operand(self: Value) !expr.Operand {
            return switch (self) {
                .int, .number, .quantity => self.concrete().expressionOperand(),
                .scalar => |id| .{ .ref = id },
                else => error.Unsupported,
            };
        }

        pub fn store(self: Value, expected: bc.Type) !Value {
            const actual: bc.Type = switch (self) {
                .int => .int,
                .number, .quantity, .scalar => .number,
                .boolean => .boolean,
                .unset => return error.Unsupported,
            };
            if (!expected.accepts(actual)) return error.Unsupported;
            if (!expected.convertsOnStore(actual)) return self;
            if (!expected.unwrap().is(.number)) return error.Unsupported;
            return .{ .number = @floatFromInt(self.int) };
        }

        pub fn predicate(self: Value) ?Boolean {
            return if (self == .boolean) self.boolean else null;
        }

        pub fn fromPredicate(p: Boolean) Value {
            return .{ .boolean = p };
        }

        pub fn identical(a: Value, b: Value) bool {
            return switch (a) {
                inline .number, .quantity => |x, tag| b == tag and @as(u64, @bitCast(x)) == @as(u64, @bitCast(@field(b, @tagName(tag)))),
                else => std.meta.eql(a, b),
            };
        }

        pub fn truth(self: Value) !Boolean {
            if (self != .boolean) return error.Unsupported;
            return self.boolean;
        }

        pub inline fn logicalNot(self: Value) !Value {
            const v = try self.truth();
            return .{ .boolean = if (Boolean == bool) !v else v.negate() };
        }
    };
}

const Checked = struct { id: expr.Id, value: bool };

/// A straight-line formula only needs the value. Other policies add
/// precisely the effects their consumers handle.
pub fn Outcome(comptime V: type, comptime Parts: type, comptime Boolean: type) type {
    if (Boolean != bool) return union(enum) {
        value: V,
        relation: expr.Id,
        select: @import("boolean.zig").Select,
        checked: Checked,
    };
    if (Parts == noreturn) return struct { value: V };
    return union(enum) { value: V, regions: Parts };
}

pub fn Terms(comptime Analysis: type) type {
    return struct {
        const Self = @This();
        pub const Value = StackValue(Analysis.Boolean);
        pub const Result = Outcome(Value, Analysis.Parts, Analysis.Boolean);

        arena: std.mem.Allocator,
        builder: expr.Builder,
        variables: [Analysis.dim]expr.Id,
        analysis: Analysis,

        pub fn init(arena: std.mem.Allocator, max_nodes: u32, analysis: Analysis) !Self {
            var self: Self = .{ .arena = arena, .builder = .{ .max_nodes = max_nodes }, .variables = undefined, .analysis = analysis };
            inline for (&self.variables) |*variable| variable.* = try self.builder.symbol(arena, .scalar);
            return self;
        }

        pub fn reserve(self: *Self, additional: usize) !void {
            const nodes = &self.builder.nodes;
            try nodes.ensureTotalCapacityPrecise(self.arena, @min(self.builder.max_nodes, nodes.items.len + additional));
        }

        fn literal(v: bc.Value) !Result {
            return .{ .value = try Value.fromFinite(v) };
        }

        pub fn unary(self: *Self, op: bc.types.units.Unary, arg: Value, d: Analysis.Domain) !Result {
            if (arg != .scalar) {
                _ = try arg.operand();
                if (op == .negate) return literal(try numeric.negateValidated(arg.concrete()));
                return .{ .value = .{ .number = try op.applyFinite(try bc.types.asNumber(arg.concrete())) } };
            }
            if (op == .negate) return .{ .value = .{ .scalar = try self.builder.unary(self.arena, op, arg.scalar) } };
            return self.analysis.unary(self, op, arg.scalar, d);
        }

        pub fn extremum(self: *Self, kind: expr.Extremum, lhs: Value, rhs: Value, d: Analysis.Domain) !Result {
            if (lhs.isLiteral() and rhs.isLiteral()) return literal(try numeric.extremum(kind, lhs.concrete(), rhs.concrete(), .finite));
            return self.analysis.extremum(self, kind, try lhs.operand(), try rhs.operand(), d);
        }

        pub fn binary(self: *Self, op: bc.Op, lhs: Value, rhs: Value, d: Analysis.Domain) !Result {
            const known = lhs.isLiteral() and rhs.isLiteral();
            if (numeric.arithmeticOp(op)) |arithmetic| {
                if (known) return literal(try numeric.arithmetic(op, lhs.concrete(), rhs.concrete(), .finite));
                return self.analysis.arithmetic(self, arithmetic, try lhs.operand(), try rhs.operand(), d);
            }
            const comparison = numeric.comparisonOp(op) orelse return error.Unsupported;
            if (known) {
                const result = if (op == .equal or op == .not_equal)
                    (try numeric.primitiveEqualValidated(lhs.concrete(), rhs.concrete()) orelse return error.Unsupported) == (op == .equal)
                else
                    comparison.matches(try numeric.compareValidated(lhs.concrete(), rhs.concrete()));
                return .{ .value = .known(result) };
            }
            if (Analysis.plan == .blocks and (op == .equal or op == .not_equal)) {
                if (lhs == .boolean and rhs == .boolean) {
                    return switch (lhs.boolean.equality(rhs.boolean, op == .equal)) {
                        .value => |p| .{ .value = .{ .boolean = p } },
                        .select => |choice| .{ .select = choice },
                    };
                }
                // A boolean and a number have distinct primitive types.
                // The number still has to execute even if its value is immaterial.
                if (lhs == .boolean or rhs == .boolean) {
                    const other = if (lhs == .boolean) rhs else lhs;
                    const result = op == .not_equal;
                    return if (other == .scalar)
                        .{ .checked = .{ .id = other.scalar, .value = result } }
                    else
                        .{ .value = .known(result) };
                }
            }
            return self.analysis.compare(self, comparison, try lhs.operand(), try rhs.operand(), d);
        }
    };
}
