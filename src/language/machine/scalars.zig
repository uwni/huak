//! Numeric instructions consume validated scalar payloads directly.
//! Bytecode may be supplied by the host, so guard the actual tags and
//! the frame accesses before reading a payload or committing a result.
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const failures = @import("failures.zig");
const validation = @import("validation.zig");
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

pub inline fn execute(frame: View, ins: I) Error!void {
    const vm = frame.machine;
    const info = ins.op.info();
    const binary = info.inputs == .ab;
    // All numeric instructions read b, optionally a, and write one slot.
    // Check their extent before reading any operand, in the same order
    // as Instruction.registers. No variadic window needs decoding here.
    const len = frame.values.len;
    if (!ins.mode.accepts(ins.op) or ins.dst >= len or ins.b >= len or (binary and ins.a >= len))
        return vm.fail("invalid bytecode instruction mode or operands", .{});
    const left: Value = if (binary) try frame.read(ins.a) else .unit;
    const value = switch (ins.mode) {
        inline else => |mode| if (comptime mode.inputs()) |tags| result: {
            if (binary and !accepts(tags[0], left)) return vm.fail("invalid bytecode numeric input", .{});
            const right = try frame.read(ins.b);
            if (!accepts(tags[1], right)) return vm.fail("invalid bytecode numeric input", .{});
            try frame.output(ins.dst, 1);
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
    try validation.checkScalar(vm, operand);
    if (op == .positive) return operand;
    return switch (operand) {
        inline .int, .number, .quantity => |x| numeric.negateFinite(x) catch |err| failures.numericFailure(vm, err),
        else => unreachable,
    };
}

fn evaluate(vm: *Machine, op: bc.Op, a: anytype, b: anytype) Error!Value {
    // A global may have been populated by a host. Check the payload in
    // its native representation before any float-to-int conversion.
    inline for (.{ a, b }) |x| switch (@TypeOf(x)) {
        i64 => {},
        f64 => try validation.checkScalar(vm, .{ .number = x }),
        bc.types.units.Quantity => try validation.checkScalar(vm, .{ .quantity = x }),
        else => @compileError("expected scalar"),
    };
    if (numeric.comparisonOp(op)) |cmp| {
        const order = numeric.compareFinite(a, b) catch |err| return failures.numericFailure(vm, err);
        return .{ .boolean = cmp.matches(order) };
    }
    return numeric.arithmeticFinite(op, a, b) catch |err| failures.numericFailure(vm, err);
}
