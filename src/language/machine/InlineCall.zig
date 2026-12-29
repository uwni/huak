//! A single bounded expansion per dispatch invocation. The key names
//! immutable code in this Program. Re-entry and workers have their own
//! scratch. Cache failed eligibility too, especially for recursive calls.
const std = @import("std");
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const Machine = @import("../Machine.zig");
const calls = @import("function_calls.zig");
const InlineCall = @This();
const I = bc.Instruction;

const max_body = 8;
const slots = 16;
const Operation = struct { kind: bc.types.units.Arithmetic, left: u8, right: u8, result: u8 };

target: ?u32 = null,
cost: u8 = 0,
arity: u8 = undefined,
result: u8 = undefined,
count: u8 = undefined,
operations: [max_body]Operation = undefined,
values: [slots]f64 = undefined,

/// True when the entire call completed without leaving the caller's frame.
pub fn direct(self: *InlineCall, vm: *Machine, ins: I, args: []const bc.Value, dst: usize, end: usize) Machine.Error!bool {
    if (self.target != ins.a) {
        self.target = ins.a;
        self.cost = self.expand(vm, ins.a) orelse 0;
    }
    if (self.cost != 0 and args.len == self.arity and vm.remaining() >= self.cost) {
        try calls.checkDepth(vm);
        if (self.evaluate(args)) |result| {
            if (@import("build_options").profile_vm) {
                var before = vm.steps;
                for (vm.program.functions[ins.a].code, 0..) |op, pc| {
                    @import("InstructionProbe.zig").absorbed(vm, ins.a, pc, before);
                    before += op.baseCost();
                }
            }
            vm.steps += self.cost;
            vm.cursor = .{ .instruction = .{ .function = ins.a, .ip = vm.program.functions[ins.a].code.len - 1 } };
            if (ins.address.transfer) vm.registers.restore(dst + 1, end);
            vm.registers.put(dst, .{ .number = result });
            return true;
        }
    }
    const destination: Machine.Return = if (ins.address.transfer) .{ .transfer = end } else .{ .register = dst };
    try calls.enter(vm, ins.a, .{ .window = .{ .base = dst, .count = args.len } }, destination);
    return false;
}

/// Only exact float payloads can bypass binding and result conversion.
/// No effects or VM writes precede success. A failing operation takes
/// the ordinary call path with its complete budget, cursor and trace.
fn evaluate(self: *InlineCall, args: []const bc.Value) ?f64 {
    for (args, 0..) |*arg, i| {
        if (arg.* != .number or !std.math.isFinite(arg.number)) return null;
        self.values[i] = arg.number;
    }
    for (self.operations[0..self.count]) |op| {
        self.values[op.result] = op.kind.applyFinite(self.values[op.left], self.values[op.right]) catch return null;
    }
    return self.values[self.result];
}

const Expansion = struct {
    plan: *InlineCall,
    constants: []const bc.Value,
    // A register references one immutable input, literal or earlier
    // operation. A missing definition includes uninitialized temporaries.
    refs: [slots]?u8 = @splat(null),
    next: u8,

    fn allocate(self: *Expansion) ?u8 {
        if (self.next == slots) return null;
        self.next += 1;
        return self.next - 1;
    }

    fn read(self: *Expansion, source: I.Source, index: u32) ?u8 {
        switch (source) {
            .register, .local => return self.refs[index],
            .global => return null,
            .constant => {
                const value = &self.constants[index];
                if (value.* != .number) return null;
                const slot = self.allocate() orelse return null;
                self.plan.values[slot] = value.number;
                return slot;
            },
        }
    }
};

/// Validate the physical reads and writes even for verified declarations.
/// The resulting expression uses only the common scalar arithmetic, with
/// the original operation order and a finite check after each operation.
fn expand(self: *InlineCall, vm: *const Machine, id: u32) ?u8 {
    const p = vm.program;
    if (vm.program_state != .verified or id >= p.functions.len) return null;
    const f = &p.functions[id];
    if (f.code.len < 2 or f.code.len > max_body + 1 or f.variadic != null or !f.result.is(.number)) return null;
    // Each eligible instruction defines at most one temporary before return.
    if (f.frame_len > slots or f.local_types.len != f.parameters.len or
        f.frame_len < f.local_types.len or f.frame_len - f.local_types.len >= f.code.len) return null;
    self.arity = @intCast(f.parameters.len);
    self.count = 0;
    var build: Expansion = .{ .plan = self, .constants = p.constants, .next = self.arity };
    for (f.parameters, f.local_types, 0..) |param, local, i| {
        if (!param.is(.number) or !local.is(.number)) return null;
        build.refs[i] = @intCast(i);
    }
    var cost: u8 = 0;
    for (f.code, 0..) |ins, pc| {
        if (ins.address.bind != .none) return null;
        _ = f.validateOperands(p, pc) catch return null;
        cost += @intCast(ins.baseCost());
        if (pc == f.code.len - 1) {
            if (ins.op != .return_value or ins.mode != .tagged) return null;
            self.result = build.refs[ins.b] orelse return null;
            return cost;
        }
        if (I.Source.fromOp(ins.op)) |source| {
            build.refs[ins.dst] = build.read(source, ins.a) orelse return null;
            continue;
        }
        const kind = numeric.arithmeticOp(ins.op) orelse return null;
        const tags = ins.mode.inputs() orelse return null;
        for (tags) |tag| if (tag != .number and tag != .float) return null;
        const left = build.read(ins.address.left, ins.a) orelse return null;
        const right = build.read(ins.address.right, ins.b) orelse return null;
        const result = build.allocate() orelse return null;
        self.operations[self.count] = .{ .kind = kind, .left = left, .right = right, .result = result };
        self.count += 1;
        build.refs[ins.dst] = result;
    }
    return null;
}

test {
    _ = @import("../tests/machine/inlining.zig");
}
