//! Leaf reads and local bindings have the same checks when encoded in a
//! numeric instruction and when dispatched on their own.
const bc = @import("../bytecode.zig");
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const validation = @import("validation.zig");
const Value = bc.Value;
const I = bc.Instruction;
const Error = Machine.Error;

pub inline fn read(frame: View, source: I.Source, index: u32) Error!Value {
    const vm = frame.machine;
    switch (source) {
        .register => return frame.read(index),
        .local => {
            if (index >= frame.locals) return vm.fail("invalid bytecode local index", .{});
            return frame.read(index);
        },
        .global => {
            if (index >= vm.globals.len) return vm.fail("invalid bytecode global index", .{});
            if (!vm.initialized[index]) return vm.fail("variable '{s}' is used before initialization", .{vm.program.global_names[index]});
            return vm.globals[index];
        },
        .constant => {
            if (index >= vm.program.constants.len) return vm.fail("invalid bytecode constant index", .{});
            const value = vm.program.constants[index];
            switch (value) {
                .omitted, .int, .boolean, .none, .unit, .string => {},
                .number, .quantity, .vec2, .vec3 => try validation.checkFiniteLeaf(vm, value),
                else => try validation.checkFiniteExternal(vm, value),
            }
            return value;
        },
    }
}

pub inline fn load(frame: View, function: *const bc.Function, ins: I, comptime source: I.Source) Error!void {
    const value = try read(frame, source, ins.a);
    if (ins.address.bind != .none) return bind(frame, function, ins, value);
    if (source != .local or !ins.checksLocal()) try frame.write(ins.dst, value);
}

pub inline fn bind(frame: View, function: *const bc.Function, ins: I, value: Value) Error!void {
    try frame.machine.nextEvent();
    if (ins.dst >= frame.locals) return frame.machine.fail("invalid bytecode local index", .{});
    try assign(frame, function, ins.dst, ins.address.bind.mode().?, value);
}

pub inline fn store(frame: View, function: *const bc.Function, ins: I) Error!void {
    if (ins.a >= frame.locals) return frame.machine.fail("invalid bytecode local index", .{});
    try assign(frame, function, ins.a, ins.mode, try frame.read(ins.b));
}

inline fn assign(frame: View, function: *const bc.Function, dst: u32, mode: I.Mode, value: Value) Error!void {
    frame.put(dst, try validation.assign(frame.machine, mode, value, function.local_types[dst]));
}
