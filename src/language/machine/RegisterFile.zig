//! Dense frame storage. Only indices survive calls. A View borrows the
//! active frame until the next reservation (including a host callback).
const std = @import("std");
const bc = @import("../bytecode.zig");
const Value = bc.Value;
const Machine = @import("../Machine.zig");
const Error = Machine.Error;
const RegisterFile = @This();

values: std.ArrayList(Value) = .empty,
defined: std.ArrayList(bool) = .empty,

pub fn deinit(self: *RegisterFile, allocator: std.mem.Allocator) void {
    self.values.deinit(allocator);
    self.defined.deinit(allocator);
}

pub fn reserve(self: *RegisterFile, machine: *Machine, function: *const bc.Function, supplied: usize) Error!usize {
    const locals = function.local_types.len;
    // Bound allocation by the supplied metadata and code, not an untrusted
    // length. A simple path to the peak crosses each PC at most once.
    if (function.frame_len < locals or function.frame_len - locals > function.code.len *| bc.Instruction.max_growth)
        return machine.fail("invalid bytecode register frame size", .{});
    const base = self.values.items.len;
    // Pending calls may also hold explicit variadic arguments until the
    // defaults finish. This count comes from the actual argument buffer.
    const end = std.math.add(usize, base, @max(function.frame_len, supplied)) catch return error.OutOfMemory;
    if (end > std.math.maxInt(usize) / @sizeOf(Value)) return error.OutOfMemory;
    try self.values.ensureTotalCapacity(machine.gpa, end);
    try self.defined.ensureTotalCapacity(machine.gpa, end);
    self.values.items.len = end;
    self.defined.items.len = end;
    // Undefined slots can never be read, even on a reused frame.
    @memset(self.defined.items[base..], false);
    return base;
}

pub inline fn release(self: *RegisterFile, base: usize) void {
    self.values.items.len = base;
    self.defined.items.len = base;
}

pub inline fn put(self: *RegisterFile, index: usize, value: Value) void {
    self.values.items[index] = value;
    self.defined.items[index] = true;
}

pub const View = struct {
    machine: *Machine,
    values: []Value,
    defined: []bool,
    locals: usize,

    pub fn init(machine: *Machine, base: usize, function: *const bc.Function) View {
        return .{
            .machine = machine,
            .values = machine.registers.values.items[base..][0..function.frame_len],
            .defined = machine.registers.defined.items[base..][0..function.frame_len],
            .locals = function.local_types.len,
        };
    }

    pub inline fn read(self: View, index: u32) Error!Value {
        if (index >= self.values.len) return self.invalid();
        if (!self.defined[index]) return self.uninitialized(index);
        return self.values[index];
    }

    pub inline fn inputs(self: View, first: u32, count: u32) Error![]Value {
        if (first > self.values.len or count > self.values.len - first) return self.invalid();
        for (self.defined[first..][0..count], first..) |defined, i| if (!defined) return self.uninitialized(i);
        return self.values[first..][0..count];
    }

    /// Writable expression windows exclude the binding prefix. Only a
    /// checked store_local (or function argument binding) sets a local.
    pub inline fn output(self: View, first: u32, count: u32) Error!void {
        if (first < self.locals or first > self.values.len or count > self.values.len - first) return self.invalid();
    }

    pub inline fn write(self: View, index: u32, value: Value) Error!void {
        try self.output(index, 1);
        self.put(index, value);
    }

    pub inline fn put(self: View, index: u32, value: Value) void {
        self.values[index] = value;
        self.defined[index] = true;
    }

    pub inline fn writeMany(self: View, first: u32, values: []const Value) Error!void {
        try self.output(first, @intCast(values.len));
        @memcpy(self.values[first..][0..values.len], values);
        @memset(self.defined[first..][0..values.len], true);
    }

    pub fn invalid(self: View) Error {
        return self.machine.fail("invalid bytecode register index", .{});
    }

    fn uninitialized(self: View, index: usize) Error {
        if (index < self.locals) return self.machine.fail("local variable is used before initialization", .{});
        return self.machine.fail("register is used before initialization", .{});
    }
};
