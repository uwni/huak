//! Dense frame storage. Only indices survive calls. A View borrows the
//! active frame until the next reservation (including a host callback).
const std = @import("std");
const bc = @import("../bytecode.zig");
const Value = bc.Value;
const Machine = @import("../Machine.zig");
const Error = Machine.Error;
const RegisterFile = @This();

/// A private iterator occupies three consecutive locals. Only its entry
/// can install the three roles. A store to any member or an overlapping
/// entry destroys the pattern, so an advance can rely on its checked tags
/// and direction even in hand-built code. Ordinary operands require value.
pub const Status = enum(u8) {
    empty,
    value,
    int_up,
    int_down,
    number_up,
    number_down,
    quantity_up,
    quantity_down,
    list,
    limit,
    stride,
};

values: std.ArrayList(Value) = .empty,
status: std.ArrayList(Status) = .empty,

pub fn deinit(self: *RegisterFile, allocator: std.mem.Allocator) void {
    self.values.deinit(allocator);
    self.status.deinit(allocator);
}

/// Start at the caller's end, or at the first argument for a transferred
/// suffix. Only the latter has already initialized its supplied slots.
pub fn reserve(self: *RegisterFile, machine: *Machine, function: *const bc.Function, supplied: usize, transfer: ?usize) Error!usize {
    const locals = function.local_types.len;
    // Bound allocation by the supplied metadata and code, not an untrusted
    // length. A simple path to the peak crosses each PC at most once.
    if (function.frame_len < locals or function.frame_len - locals > function.code.len *| bc.Instruction.max_growth)
        return machine.fail("invalid bytecode register frame size", .{});
    const base = transfer orelse self.values.items.len;
    const first = if (transfer != null) base + supplied else base;
    // Pending calls may also hold explicit variadic arguments until the
    // defaults finish. This count comes from the actual argument buffer.
    const end = std.math.add(usize, base, @max(function.frame_len, supplied)) catch return error.OutOfMemory;
    if (end > @min(self.values.capacity, self.status.capacity)) try self.grow(machine.gpa, end);
    self.values.items.len = end;
    self.status.items.len = end;
    // Undefined slots can never be read, even on a reused frame.
    @memset(self.status.items[first..], .empty);
    return base;
}

// The two lists grow independently. If the second allocation fails, both
// lengths still describe the caller and the next reservation can retry.
fn grow(self: *RegisterFile, allocator: std.mem.Allocator, end: usize) Error!void {
    @branchHint(.cold);
    if (end > std.math.maxInt(usize) / @sizeOf(Value)) return error.OutOfMemory;
    try self.values.ensureTotalCapacity(allocator, end);
    try self.status.ensureTotalCapacity(allocator, end);
}

pub inline fn release(self: *RegisterFile, base: usize) void {
    self.values.items.len = base;
    self.status.items.len = base;
}

/// A short callee or its descendants may have reused any part of the
/// surrendered suffix. Both arrays still have the old capacity.
pub inline fn restore(self: *RegisterFile, base: usize, end: usize) void {
    self.release(end);
    @memset(self.status.items[base..end], .empty);
}

pub inline fn put(self: *RegisterFile, index: usize, value: Value) void {
    self.values.items[index] = value;
    self.status.items[index] = .value;
}

pub const View = struct {
    machine: *Machine,
    values: []Value,
    status: []Status,
    locals: usize,

    pub fn init(machine: *Machine, base: usize, function: *const bc.Function) View {
        return .{
            .machine = machine,
            .values = machine.registers.values.items[base..][0..function.frame_len],
            .status = machine.registers.status.items[base..][0..function.frame_len],
            .locals = function.local_types.len,
        };
    }

    pub inline fn read(self: View, index: u32) Error!Value {
        return (try self.borrow(index)).*;
    }

    /// A checked operand remains borrowed until the next write or re-entry.
    pub inline fn borrow(self: View, index: u32) Error!*const Value {
        if (index >= self.values.len) return self.invalid();
        if (self.status[index] != .value) return self.uninitialized(index);
        return &self.values[index];
    }

    pub inline fn inputs(self: View, first: u32, count: u32) Error![]const Value {
        const window: bc.Instruction.Window = .{ .base = first, .len = count };
        if (!window.fits(self.values.len)) return self.invalid();
        return self.initialized(first, count);
    }

    pub inline fn writableInputs(self: View, ins: bc.Instruction) Error!struct { values: []Value, status: []Status } {
        const window = (ins.writableInputs() catch return self.invalid()) orelse return self.invalid();
        try self.output(window.base, window.len);
        return .{
            .values = try self.initialized(window.base, window.len),
            .status = self.status[window.base..][0..window.len],
        };
    }

    inline fn initialized(self: View, first: u32, count: u32) Error![]Value {
        for (self.status[first..][0..count], first..) |state, i| if (state != .value) return self.uninitialized(i);
        return self.values[first..][0..count];
    }

    /// Writable expression windows exclude the binding prefix. Parameters,
    /// checked local stores and the private iterator have separate writes.
    pub inline fn output(self: View, first: u32, count: u32) Error!void {
        const window: bc.Instruction.Window = .{ .base = first, .len = count };
        if (first < self.locals or !window.fits(self.values.len)) return self.invalid();
    }

    pub inline fn write(self: View, index: u32, value: Value) Error!void {
        try self.output(index, 1);
        self.put(index, value);
    }

    pub inline fn put(self: View, index: u32, value: Value) void {
        self.values[index] = value;
        self.status[index] = .value;
    }

    pub inline fn writeMany(self: View, first: u32, values: []const Value) Error!void {
        try self.output(first, @intCast(values.len));
        @memcpy(self.values[first..][0..values.len], values);
        @memset(self.status[first..][0..values.len], .value);
    }

    pub fn invalid(self: View) Error {
        return self.machine.fail("invalid bytecode register index", .{});
    }

    fn uninitialized(self: View, index: usize) Error {
        if (index < self.locals) return self.machine.fail("local variable is used before initialization", .{});
        return self.machine.fail("register is used before initialization", .{});
    }
};
