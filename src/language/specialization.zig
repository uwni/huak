//! Select numeric modes on the final producers, after propagation and
//! folding. These facts describe the pending operands before a PC. Local
//! forwarding can change their register numbers but never their values.
const bc = @import("bytecode.zig");
const builtin = @import("builtin.zig");
const numeric = @import("numeric.zig");
const I = bc.Instruction;
const Dimension = bc.types.units.Dimension;

pub const Fact = struct {
    tag: ?I.Scalar = null,
    dimension: ?Dimension = .scalar,

    /// Only the result of a completed coercion has this contract. The
    /// static type of an arbitrary expression (e.g. a join) is insufficient.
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
            .int => .{ .tag = .int },
            .number => .{ .tag = .number },
            .quantity => |q| .{ .tag = .quantity, .dimension = q.dimension },
            else => .{},
        };
    }

    fn conversion(self: Fact, expected: bc.Type) I.Mode {
        const actual: bc.Type = switch (self.tag orelse return .tagged) {
            .int => .int,
            .number, .float => .number,
            .quantity => return .tagged,
        };
        return numeric.conversionMode(expected, actual);
    }

    fn binary(ins: *I, left: Fact, right: Fact) Fact {
        const a = left.tag orelse return .{};
        const b = right.tag orelse return .{};
        ins.mode = .binary(a, b);
        const result = ins.op.info().numeric;
        if (result == .boolean) return .{};
        if (a == .int and b == .int and result == .same) return .{ .tag = .int };
        if (a != .quantity and b != .quantity) return .{ .tag = .number };
        // A ratio can cancel all units. A power can depend on the actual
        // exponent. Leave errors and value-dependent dimensions to the VM.
        const op = numeric.arithmeticOp(ins.op).?;
        const d = (op.resultDimension(left.dimension orelse return .{}, right.dimension orelse return .{}) catch return .{}) orelse return .{};
        return if (d.eql(.scalar)) .{ .tag = .number } else .{ .tag = .quantity, .dimension = d };
    }
};

pub const State = struct {
    program: *const bc.Program,
    function: *const bc.Function,
    facts: []Fact,
    // An incoming prefix and arbitrary argument permutations may have
    // unknown producers. Discard the prefix in O(1), even at deep joins.
    first: u32 = 0,

    pub fn select(self: *State, ins: *I, before: u32, n: I.Arity, boundary: bool) void {
        const base = before - n.consumed;
        if (boundary) self.first = before;
        const known = base >= self.first;
        self.first = @min(self.first, base);
        if (n.produced > 1 or ins.op == .bind_arguments) {
            if (ins.op == .duplicate and known) {
                self.facts[base + 1] = self.facts[base];
            } else self.first = base + n.produced;
            return;
        }
        if (n.produced == 0) {
            if (known and n.consumed == 1) {
                const target = switch (ins.op) {
                    .store_local => self.function.local_types[ins.a],
                    .store_global => if (ins.a < self.program.global_types.len) self.program.global_types[ins.a] else return,
                    .return_value => self.function.result,
                    else => return,
                };
                ins.mode = self.facts[base].conversion(target);
            }
            return;
        }
        const info = ins.op.info();
        self.facts[base] = switch (ins.op) {
            .constant => if (ins.a < self.program.constants.len) Fact.literal(self.program.constants[ins.a]) else .{},
            .load_local => Fact.stored(self.function.local_types[ins.a]),
            .load_global => if (ins.a < self.program.global_types.len) Fact.stored(self.program.global_types[ins.a]) else .{},
            .call => if (ins.a < self.program.functions.len) Fact.stored(self.program.functions[ins.a].result) else .{},
            .call_builtin => if (builtin.idAt(ins.a)) |id| Fact.stored(builtin.signature(id).result) else .{},
            else => if (!known or info.numeric == .unsupported)
                .{}
            else if (info.inputs == .ab)
                Fact.binary(ins, self.facts[base], self.facts[base + 1])
            else unary: {
                const input = self.facts[base];
                if (input.tag) |tag| ins.mode = .binary(tag, tag);
                break :unary input;
            },
        };
    }
};
