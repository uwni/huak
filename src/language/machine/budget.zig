//! Straight-line dispatch credit. Only the last, incomplete instruction
//! needs to enumerate a paid prefix. No speculative charges or writes.
const bc = @import("../bytecode.zig");
const Error = @import("../Machine.zig").Error;
const View = @import("RegisterFile.zig").View;
const operands = @import("operands.zig");
const scalars = @import("scalars.zig");

/// Two input reads, operation, scalar equality root and delivery. Dynamic
/// charges check their own work and force a new proof on return.
const maximum = (bc.Instruction.Address{ .left = .local, .right = .local, .bind = .branch }).steps() + 1;

pub inline fn limit(frame: View, function: *const bc.Function, ip: *usize, end: usize, power: *scalars.Power) Error!usize {
    const remaining = frame.machine.remaining();
    if (remaining >= maximum) return ip.* + @min(end - ip.*, remaining / maximum);
    return tail(frame, function, ip, power);
}

/// Admit one affordable instruction, including a zero-cost completion.
/// Tagged comparisons charge their branch after the dynamic comparison.
noinline fn tail(frame: View, function: *const bc.Function, ip: *usize, power: *scalars.Power) Error!usize {
    const vm = frame.machine;
    const ins = function.code[ip.*];
    const remaining = vm.remaining();
    if (remaining < ins.fetchCost()) {
        vm.selectInstruction(ip.*);
        return vm.exhausted();
    }
    const scalar = ins.mode.inputs() != null;
    if (!scalar and ins.address.bind.mode() == null) return ip.* + 1;
    const due = ins.baseCost() + @intFromBool(ins.op.info().extra == .equality);
    if (remaining >= due) return ip.* + 1;

    vm.selectInstruction(ip.*);
    ip.* += 1;
    vm.observeInstruction(.dispatch, vm.steps);
    if (scalar and remaining > ins.address.operationOffset()) {
        vm.steps += 1;
        _ = try scalars.compute(frame, function, ins, power);
        // Only an unpaid binding or branch can follow a successful result.
        vm.cursor.instruction.offset += 1;
    } else {
        // All paid events are reads. Address validation guarantees leaf
        // opcodes, including the load of a directly bound constant.
        while (vm.cursor.instruction.offset < remaining) {
            const read = ins.event(vm.cursor.instruction.offset).?;
            vm.steps += 1;
            _ = try operands.borrow(frame, bc.Instruction.Source.fromOp(read.op).?, read.a);
            vm.cursor.instruction.offset += 1;
        }
    }
    return vm.exhausted();
}
