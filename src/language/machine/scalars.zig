//! Numeric instructions consume validated scalar payloads directly.
//! Bytecode may be supplied by the host, so guard the actual tags and
//! the frame accesses before reading a payload or committing a result.
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const failures = @import("failures.zig");
const validation = @import("validation.zig");
const operands = @import("operands.zig");
const I = bc.Instruction;
const Value = bc.Value;
const Error = Machine.Error;

fn accepts(comptime input: I.Scalar, value: *const Value) bool {
    return switch (input) {
        .int => value.* == .int,
        .number => value.* == .number,
        .quantity => value.* == .quantity,
        .float => value.* == .number or (value.* == .quantity and value.quantity.dimension.eql(.scalar)),
    };
}

/// One successful real power per invocation of the dispatch loop.
/// Compare both scalar payloads after the same conversion as arithmetic.
/// No identities, PCs, references into frames or failed results survive.
pub const Power = struct {
    base: u64 = undefined,
    exponent: u64 = undefined,
    result: ?f64 = null,

    fn compute(self: *Power, vm: *Machine, x: f64, y: f64) Error!Value {
        const base: u64 = @bitCast(x);
        const exponent: u64 = @bitCast(y);
        if (self.result) |n| {
            if (base == self.base and exponent == self.exponent) return .{ .number = n };
        }
        const value = numeric.scalarArithmetic(.power, x, y) catch |err| return failures.numericFailure(vm, err);
        self.* = .{ .base = base, .exponent = exponent, .result = value.number };
        return value;
    }
};

pub inline fn execute(frame: View, function: *const bc.Function, ins: I, power: *Power) Error!void {
    const vm = frame.machine;
    const info = ins.op.info();
    const binary = info.inputs == .ab;
    // Direct leaf events precede the operation, including its register and
    // tag checks. A local binding follows the successful operation.
    const addr = ins.address;
    const lhs = if (addr.left != .register) try direct(frame, addr.left, ins.a) else null;
    const rhs = if (addr.right != .register) try direct(frame, addr.right, ins.b) else null;
    const len = frame.values.len;
    if (!ins.mode.accepts(ins.op) or (addr.bind == .none and ins.dst >= len) or
        (addr.right == .register and ins.b >= len) or (binary and addr.left == .register and ins.a >= len))
        return vm.fail("invalid bytecode instruction mode or operands", .{});
    // Scalar evaluation never calls the host. Both borrows expire before
    // the only write, even when dst aliases either input.
    const left = if (binary) lhs orelse try frame.borrow(ins.a) else &@as(Value, .unit);
    const value = switch (ins.mode) {
        inline else => |mode| if (comptime mode.inputs()) |tags| result: {
            if (binary and !accepts(tags[0], left)) return vm.fail("invalid bytecode numeric input", .{});
            const right = rhs orelse try frame.borrow(ins.b);
            if (!accepts(tags[1], right)) return vm.fail("invalid bytecode numeric input", .{});
            // As in the general path, preflight a write before a possible
            // host effect or equality charge. Pure operators evaluate first.
            if (addr.bind == .none and info.effect != .value) try frame.output(ins.dst, 1);
            if (!binary) break :result try unary(vm, ins.op, right.*);
            if (info.numeric == .boolean) {
                // Validate the original tags in source order. Equality
                // charges the root pair only after both checks pass.
                try validation.checkScalar(vm, left.*);
                try validation.checkScalar(vm, right.*);
                if (info.extra == .equality) try vm.charge(1);
            }
            // All unit combinations share the dimension and domain rules.
            // Unitless quantities can arrive through an ordinary float slot.
            if (left.* == .quantity or right.* == .quantity)
                break :result try evaluate(vm, ins.op, bc.types.asQuantity(left.*) catch unreachable, bc.types.asQuantity(right.*) catch unreachable, power);
            const a = if (tags[0] == .int) left.int else left.number;
            const b = if (tags[1] == .int) right.int else right.number;
            break :result try evaluate(vm, ins.op, a, b, power);
        } else return vm.fail("invalid bytecode instruction mode or operands", .{}),
    };
    if (addr.bind != .none) return operands.bind(frame, function, ins, value);
    if (info.effect == .value) try frame.output(ins.dst, 1);
    frame.put(ins.dst, value);
}

inline fn direct(frame: View, source: I.Source, index: u32) Error!*const Value {
    const value = try operands.borrow(frame, source, index);
    try frame.machine.nextEvent();
    return value;
}

fn unary(vm: *Machine, op: bc.Op, operand: Value) Error!Value {
    if (op == .positive) {
        try validation.checkScalar(vm, operand);
        return operand;
    }
    return numeric.negate(operand) catch |err| failures.numericFailure(vm, err);
}

fn evaluate(vm: *Machine, op: bc.Op, a: anytype, b: anytype, power: *Power) Error!Value {
    if (numeric.comparisonOp(op)) |cmp| {
        const order = numeric.compareFinite(a, b) catch |err| return failures.numericFailure(vm, err);
        return .{ .boolean = cmp.matches(order) };
    }
    if (@TypeOf(a) != bc.types.units.Quantity and @TypeOf(b) != bc.types.units.Quantity and op == .power)
        return power.compute(vm, bc.types.scalarQuantity(a).value, bc.types.scalarQuantity(b).value);
    return numeric.scalarArithmetic(op, a, b) catch |err| failures.numericFailure(vm, err);
}
