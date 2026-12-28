//! Leaf reads and local bindings have the same checks when encoded in a
//! numeric instruction and when dispatched on their own.
const bc = @import("../bytecode.zig");
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const validation = @import("validation.zig");
const Value = bc.Value;
const I = bc.Instruction;
const Error = Machine.Error;

/// Direct reads are covered up to the operation. At a window boundary
/// or after dynamic work, check the result event before exposing it.
pub inline fn next(vm: *Machine, check: bool) Error!void {
    vm.cursor.instruction.offset += 1;
    if (check) try vm.charge(1) else vm.steps += 1;
}

pub inline fn borrow(frame: View, source: I.Source, index: u32) Error!*const Value {
    const vm = frame.machine;
    switch (source) {
        .register => return frame.borrow(index),
        .local => {
            if (index >= frame.locals) return vm.fail("invalid bytecode local index", .{});
            return frame.borrow(index);
        },
        .global => {
            if (index >= vm.globals.len) return vm.fail("invalid bytecode global index", .{});
            if (!vm.initialized[index]) return vm.fail("variable '{s}' is used before initialization", .{vm.program.global_names[index]});
            return &vm.globals[index];
        },
        .constant => {
            if (index >= vm.program.constants.len) return vm.fail("invalid bytecode constant index", .{});
            const value = &vm.program.constants[index];
            if (value.* != .omitted) try checkConstant(vm, value);
            return value;
        },
    }
}

/// Loads and constant defaults share the program's proof for immutable
/// leaves. Template graphs still need external validation on every use.
pub inline fn checkConstant(vm: *Machine, value: *const Value) Error!void {
    switch (value.*) {
        .int, .boolean, .none, .unit, .string => {},
        .number, .quantity, .vec2, .vec3 => if (vm.program_state != .verified) try validation.checkFiniteLeaf(vm, value.*),
        else => try validation.checkFiniteExternal(vm, value.*),
    }
}

pub inline fn bind(frame: View, function: *const bc.Function, ins: I, value: Value, last: bool) Error!void {
    try next(frame.machine, last);
    if (ins.dst >= frame.locals) return frame.machine.fail("invalid bytecode local index", .{});
    try assign(frame, function, ins.dst, ins.address.bind.mode().?, value);
}

pub inline fn store(frame: View, function: *const bc.Function, ins: I) Error!void {
    if (ins.a >= frame.locals) return frame.machine.fail("invalid bytecode local index", .{});
    try assign(frame, function, ins.a, ins.mode, try frame.read(ins.b));
}

inline fn assign(frame: View, function: *const bc.Function, dst: u32, mode: I.Mode, value: Value) Error!void {
    const slot = function.local_types[dst];
    frame.put(dst, if (mode.narrowsLocal(slot))
        try validation.bind(frame.machine, value, .number)
    else
        try @call(.always_inline, validation.assign, .{ frame.machine, mode, value, slot }));
}
