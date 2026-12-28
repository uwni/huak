//! Bound a straight-line run without precharging a failing instruction.
const bc = @import("../bytecode.zig");
const Machine = @import("../Machine.zig");
const Error = Machine.Error;
const View = @import("RegisterFile.zig").View;
const operands = @import("operands.zig");

/// Two input reads, operation, scalar equality root and delivery. Dynamic
/// charges check their own work and force a new proof on return.
const maximum = (bc.Instruction.Address{ .left = .local, .right = .local, .bind = .branch }).steps() + 1;

pub inline fn limit(vm: *const Machine, ip: usize, end: usize) usize {
    // Prove the entire span first. A nearly spent budget gets one
    // complete PC or falls through to the partial-event path.
    const left = vm.remaining();
    if (left >= @as(u64, end - ip) *| maximum) return end;
    return ip + @as(usize, @intFromBool(left >= maximum));
}

/// The budget ends before the operation. Execute just the paid reads.
pub noinline fn interrupt(frame: View, ins: bc.Instruction) Error {
    const vm = frame.machine;
    const remaining = vm.remaining();
    vm.observeInstruction(.dispatch, vm.steps);
    while (vm.cursor.instruction.offset < remaining) {
        const read = ins.event(vm.cursor.instruction.offset).?;
        vm.steps += 1;
        _ = operands.borrow(frame, bc.Instruction.Source.fromOp(read.op).?, read.a) catch |err| return err;
        vm.cursor.instruction.offset += 1;
    }
    return vm.exhausted();
}
