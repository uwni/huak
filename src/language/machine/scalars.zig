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

inline fn accepts(input: I.Scalar, value: *const Value) bool {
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
        const value = numeric.arithmeticFinite(.power, null, x, y) catch |err| return failures.numericFailure(vm, err);
        self.* = .{ .base = base, .exponent = exponent, .result = value.number };
        return value;
    }
};

/// No host call can invalidate a borrow before the scalar write.
inline fn resident(frame: View, source: I.Source, index: u32) ?*const Value {
    const vm = frame.machine;
    const end = switch (source) {
        .constant => return if (index < vm.program.constants.len) &vm.program.constants[index] else null,
        .global => return if (index < vm.globals.len and vm.initialized[index]) &vm.globals[index] else null,
        .register => frame.values.len,
        .local => frame.locals,
    };
    if (index >= end or frame.status[index] != .value) return null;
    return &frame.values[index];
}

/// Within a funded window, commit pure arithmetic as a single write.
/// A failed check leaves all events for ordinary dispatch, including diagnostics.
inline fn tryArithmetic(frame: View, function: *const bc.Function, ins: I) bool {
    switch (ins.op) {
        .add, .subtract, .multiply, .divide => {},
        else => return false,
    }
    const addr = ins.address;
    if (addr.bind != .none and addr.bind != .tagged) return false;
    const x = resident(frame, addr.left, ins.a) orelse return false;
    const y = resident(frame, addr.right, ins.b) orelse return false;
    const value = switch (ins.mode) {
        .int => if (x.* == .int and y.* == .int)
            numeric.arithmeticFinite(ins.op, null, x.int, y.int) catch return false
        else
            return false,
        .float, .number, .float_number, .number_float => if (x.* == .number and y.* == .number)
            numeric.arithmeticFinite(ins.op, null, x.number, y.number) catch return false
        else
            return false,
        .quantity => if (x.* == .quantity and y.* == .quantity)
            arithmetic(frame.machine, function, ins, x.quantity, y.quantity) catch return false
        else
            return false,
        else => mixed: {
            const tags = ins.mode.inputs() orelse return false;
            if (!accepts(tags[0], x) or !accepts(tags[1], y)) return false;
            const a = bc.types.asQuantity(x.*) catch unreachable;
            const b = bc.types.asQuantity(y.*) catch unreachable;
            if (x.* == .quantity or y.* == .quantity) break :mixed arithmetic(frame.machine, function, ins, a, b) catch return false;
            break :mixed numeric.arithmeticFinite(ins.op, null, a.value, b.value) catch return false;
        },
    };
    if (addr.bind == .tagged) {
        if (ins.dst >= frame.locals or !(validation.exactPrimitive(frame.machine, &value, function.local_types[ins.dst], .finite) catch unreachable)) return false;
    } else if (ins.dst < frame.locals or ins.dst >= frame.values.len) return false;
    frame.machine.steps += addr.steps() - 1;
    frame.put(ins.dst, value);
    return true;
}

/// True only for a taken comparison branch. Its result has no frame slot.
pub inline fn execute(frame: View, function: *const bc.Function, ins: I, power: *Power, last: bool) Error!bool {
    @setEvalBranchQuota(4000);
    const vm = frame.machine;
    if (!last and vm.inputs == .finite and vm.program_state == .verified and tryArithmetic(frame, function, ins)) return false;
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
    const Payloads = enum { integers, reals, int_real, real_int, quantities };
    var right: *const Value = undefined;
    const pair: Payloads = switch (ins.mode) {
        inline else => |mode| if (comptime mode.inputs()) |tags| check: {
            if (binary and !accepts(tags[0], left)) return vm.fail("invalid bytecode numeric input", .{});
            right = rhs orelse try frame.borrow(ins.b);
            if (!accepts(tags[1], right)) return vm.fail("invalid bytecode numeric input", .{});
            if (left.* == .quantity or right.* == .quantity) break :check .quantities;
            if (tags[0] == .int) break :check if (tags[1] == .int) .integers else .int_real;
            break :check if (tags[1] == .int) .real_int else .reals;
        } else return vm.fail("invalid bytecode instruction mode or operands", .{}),
    };
    if (addr.bind == .none and info.effect != .value) try frame.output(ins.dst, 1);
    if (pair != .integers and vm.inputs != .finite) {
        if (binary) try validateInput(vm, ins.op, left.*);
        try validateInput(vm, ins.op, right.*);
    }
    if (info.extra == .equality) try vm.charge(1);
    const value = if (!binary)
        try unary(vm, ins.op, right.*)
    else switch (pair) {
        .integers => try evaluate(vm, function, ins, left.int, right.int, power),
        .reals => try evaluate(vm, function, ins, left.number, right.number, power),
        .int_real => try evaluate(vm, function, ins, left.int, right.number, power),
        .real_int => try evaluate(vm, function, ins, left.number, right.int, power),
        .quantities => try evaluate(vm, function, ins, bc.types.asQuantity(left.*) catch unreachable, bc.types.asQuantity(right.*) catch unreachable, power),
    };
    switch (addr.bind) {
        .branch => {
            try operands.next(vm, last);
            return !value.boolean;
        },
        .none => {
            if (info.effect == .value) try frame.output(ins.dst, 1);
            frame.put(ins.dst, value);
        },
        else => try operands.bind(frame, function, ins, value, last),
    }
    return false;
}

inline fn direct(frame: View, source: I.Source, index: u32) Error!*const Value {
    const value = try operands.borrow(frame, source, index);
    try operands.next(frame.machine, false);
    return value;
}

fn validateInput(vm: *Machine, op: bc.Op, value: Value) Error!void {
    if (op == .positive or op.info().numeric == .boolean) return validation.checkScalar(vm, value);
    numeric.checkScalar(value) catch |err| return failures.numericFailure(vm, err);
}

fn unary(vm: *Machine, op: bc.Op, operand: Value) Error!Value {
    if (op == .positive) return operand;
    return numeric.negateValidated(operand) catch |err| failures.numericFailure(vm, err);
}

fn evaluate(vm: *Machine, function: *const bc.Function, ins: I, a: anytype, b: anytype, power: *Power) Error!Value {
    const op = ins.op;
    if (numeric.comparisonOp(op)) |cmp| {
        const order = numeric.compareFinite(a, b) catch |err| return failures.numericFailure(vm, err);
        return .{ .boolean = cmp.matches(order) };
    }
    if (@TypeOf(a) != bc.types.units.Quantity and op == .power)
        return power.compute(vm, bc.types.scalarQuantity(a).value, bc.types.scalarQuantity(b).value);
    return arithmetic(vm, function, ins, a, b) catch |err| failures.numericFailure(vm, err);
}

inline fn arithmetic(vm: *Machine, function: *const bc.Function, ins: I, a: anytype, b: anytype) !Value {
    const op = ins.op;
    const known = if (@TypeOf(a) == bc.types.units.Quantity and vm.program_state == .verified) unit: {
        const plan = function.unitPlan(vm.cursor.instruction.ip) orelse break :unit null;
        break :unit plan.match(op, a, b);
    } else null;
    return numeric.arithmeticFinite(op, known, a, b);
}
