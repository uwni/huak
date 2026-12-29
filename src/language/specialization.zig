//! Select physical scalar modes and unit plans after propagation and
//! folding. A block has the producer facts of its pending operands and
//! the last completed store to each local. Forwarding preserves both.
const std = @import("std");
const bc = @import("bytecode.zig");
const numeric = @import("numeric.zig");
const I = bc.Instruction;
const Dimension = bc.types.units.Dimension;

pub const Fact = struct {
    tag: ?I.Scalar = null,
    dimension: ?Dimension = .scalar,
    exponent: ?i16 = null,

    /// Only a completed coercion has this contract. The static type of an
    /// arbitrary expression (e.g. a join) is insufficient.
    fn stored(kind: bc.Type) Fact {
        return switch (kind.builtinKind() orelse return .{}) {
            .int => .{ .tag = .int },
            .number => .{ .tag = .float },
            .length, .angle, .quantity => .{ .tag = .quantity, .dimension = kind.scalarDimension() },
            else => .{},
        };
    }

    fn literal(value: bc.Value) Fact {
        return switch (value) {
            .int => |n| .{ .tag = .int, .exponent = std.math.cast(i16, n) },
            .number => |x| .{ .tag = .number, .exponent = exactExponent(x) },
            .quantity => |q| .{ .tag = .quantity, .dimension = q.dimension, .exponent = if (q.dimension.eql(.scalar)) exactExponent(q.value) else null },
            else => .{},
        };
    }

    fn exactExponent(x: f64) ?i16 {
        if (!(x >= std.math.minInt(i16) and x <= std.math.maxInt(i16)) or @trunc(x) != x) return null;
        return @intFromFloat(x);
    }

    fn conversion(self: Fact, expected: bc.Type) I.Mode {
        const actual: bc.Type = switch (self.tag orelse return .tagged) {
            .int => .int,
            .number, .float => .number,
            .quantity => return .tagged,
        };
        return numeric.conversionMode(expected, actual);
    }

    fn assigned(self: Fact, target: bc.Type) Fact {
        if (self.tag != null and (target.is(.quantity) or target.is(.scalar))) return self;
        var result = stored(target);
        if (target.is(.int) or target.is(.number)) result.exponent = self.exponent;
        return result;
    }

    fn binary(ins: *I, left: Fact, right: Fact, ip: u32, plan: *?numeric.UnitPlan) Fact {
        const a = left.tag orelse return .{};
        const b = right.tag orelse return .{};
        ins.mode = .binary(a, b);
        const result = ins.op.info().numeric;
        if (result == .boolean) return .{};
        if (a == .int and b == .int and result == .same) return .{ .tag = .int };
        if (a != .quantity and b != .quantity) return .{ .tag = .number };
        const op = numeric.arithmeticOp(ins.op).?;
        const known = numeric.UnitPlan.init(ip, op, left.dimension orelse return .{}, right.dimension orelse return .{}, right.exponent) orelse return .{};
        if (numeric.UnitPlan.useful(ins.op)) plan.* = known;
        return if (known.result.eql(.scalar)) .{ .tag = .number } else .{ .tag = .quantity, .dimension = known.result };
    }
};

pub const Local = struct {
    written: u32 = 0,
    value: Fact = .{},
};

pub const State = struct {
    program: *const bc.Program,
    function: *const bc.Function,
    facts: []Fact,
    locals: []Local,
    // Incoming edges invalidate both the pending prefix and the last
    // writes in O(1). Iterators also write their own local slots.
    first: u32 = 0,
    start: u32 = 0,

    pub fn select(self: *State, ins: *I, ip: u32, before: u32, n: I.Arity, boundary: bool) ?numeric.UnitPlan {
        const base = ins.dst;
        if (boundary) self.first = before;
        if (boundary or ins.op.info().effect == .iteration or ins.op == .bind_parameters) self.start = ip;
        const known = base >= self.first;
        self.first = @min(self.first, base);
        const contract = ins.op.contract();
        if (n.produced > 1 or contract.outputs == .permutation) {
            if (contract.outputs == .copy and known) {
                self.facts[base + 1] = self.facts[base];
            } else self.first = base + n.produced;
            return null;
        }
        if (n.produced == 0) {
            if (n.consumed == 1 and contract.inputs == .declared and ins.op != .bind_parameters) {
                const target = contract.inputs.declared.resolve(self.program, self.function, ins.*, 0) orelse return null;
                const input: Fact = if (known) self.facts[base] else .{};
                if (ins.mode == .tagged) ins.mode = input.conversion(target);
                if (ins.op == .store_local) self.locals[ins.a] = .{ .written = ip + 1, .value = input.assigned(target) };
            }
            return null;
        }
        const info = ins.op.info();
        var plan: ?numeric.UnitPlan = null;
        self.facts[base] = switch (contract.outputs) {
            .literal => if (ins.a < self.program.constants.len) Fact.literal(self.program.constants[ins.a]) else .{},
            .declared => |source| result: {
                if (ins.op == .load_local and self.locals[ins.a].written > self.start) break :result self.locals[ins.a].value;
                const kind = source.resolve(self.program, self.function, ins.*, 0) orelse break :result .{};
                break :result Fact.stored(kind);
            },
            else => if (!known or info.numeric == .unsupported)
                .{}
            else if (info.inputs == .ab)
                Fact.binary(ins, self.facts[base], self.facts[base + 1], ip, &plan)
            else unary: {
                var input = self.facts[base];
                if (input.tag) |tag| ins.mode = .binary(tag, tag);
                if (ins.op == .negate) {
                    if (input.exponent) |exp| input.exponent = std.math.negate(exp) catch null;
                }
                break :unary input;
            },
        };
        return plan;
    }
};
