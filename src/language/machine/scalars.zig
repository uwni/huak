//! Numeric instructions consume validated scalar payloads directly.
//! Bytecode may be supplied by the host, so guard the actual tags and
//! the frame accesses before reading a payload or committing a result.
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const failures = @import("failures.zig");
const I = bc.Instruction;
const Value = bc.Value;
const Error = Machine.Error;

fn accepts(comptime input: I.Scalar, value: Value) bool {
    return switch (input) {
        .int => value == .int,
        .number => value == .number,
        .quantity => value == .quantity,
        .float => value == .number or (value == .quantity and value.quantity.dimension.eql(.scalar)),
    };
}

pub fn execute(frame: View, ins: I) Error!void {
    const vm = frame.machine;
    if (!ins.mode.accepts(ins.op)) return vm.fail("invalid bytecode instruction mode or operands", .{});
    const info = ins.op.info();
    const binary = info.inputs == .ab;
    const left: Value = if (binary) try frame.read(ins.a) else .unit;
    const right = try frame.read(ins.b);
    try frame.output(ins.dst, 1);
    const value = switch (ins.mode) {
        inline else => |mode| if (comptime mode.inputs()) |tags| result: {
            if ((binary and !accepts(tags[0], left)) or !accepts(tags[1], right))
                return vm.fail("invalid bytecode numeric input", .{});
            if (!binary) break :result try unary(vm, ins.op, right);
            if (info.extra == .equality) try vm.tick();
            // All unit combinations share the dimension and domain rules.
            // Unitless quantities can arrive through an ordinary float slot.
            if (left == .quantity or right == .quantity)
                break :result try evaluate(vm, ins.op, bc.types.asQuantity(left) catch unreachable, bc.types.asQuantity(right) catch unreachable);
            const a = if (tags[0] == .int) left.int else left.number;
            const b = if (tags[1] == .int) right.int else right.number;
            break :result try evaluate(vm, ins.op, a, b);
        } else return vm.fail("invalid bytecode instruction mode or operands", .{}),
    };
    frame.put(ins.dst, value);
}

fn unary(vm: *Machine, op: bc.Op, operand: Value) Error!Value {
    if (op == .positive) return operand;
    return switch (operand) {
        inline .int, .number, .quantity => |x| numeric.negateFinite(x) catch |err| failures.numericFailure(vm, err),
        else => unreachable,
    };
}

fn evaluate(vm: *Machine, op: bc.Op, a: anytype, b: anytype) Error!Value {
    if (numeric.comparisonOp(op)) |cmp| {
        const order = numeric.compareFinite(a, b) catch |err| return failures.numericFailure(vm, err);
        return .{ .boolean = cmp.matches(order) };
    }
    return numeric.arithmeticFinite(op, a, b) catch |err| failures.numericFailure(vm, err);
}
