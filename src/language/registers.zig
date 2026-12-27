//! Assign the lowered expression operands directly in the final code column.
//! Every incoming edge supplies the same number of pending values in the same
//! slots. Expression lifetimes nest, so consuming a suffix frees precisely the
//! window needed by the result, including at joins and across loop back edges.
const std = @import("std");
const bc = @import("bytecode.zig");
const specialization = @import("specialization.zig");
const Instruction = bc.Instruction;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error || error{ InvalidBytecode, BytecodeCapacity };

/// Heights before each reachable PC. The task planner also needs this proof
/// to start an isolated RHS without depending on any pending operands.
fn depths(allocator: Allocator, code: []const Instruction, peak: *u32) Error![]const ?u32 {
    if (code.len == 0) return error.InvalidBytecode;
    if (code.len > std.math.maxInt(u32)) return error.BytecodeCapacity;
    const heights = try allocator.alloc(?u32, code.len);
    errdefer allocator.free(heights);
    @memset(heights, null);
    var pending: std.ArrayList(u32) = .empty;
    defer pending.deinit(allocator);
    heights[0] = 0;
    try pending.append(allocator, 0);
    while (pending.pop()) |ip| {
        const ins = code[ip];
        const n = ins.arity() orelse return error.InvalidBytecode;
        const before = heights[ip].?;
        if (n.consumed > before) return error.InvalidBytecode;
        const after = std.math.add(u32, before - n.consumed, n.produced) catch return error.BytecodeCapacity;
        peak.* = @max(peak.*, after);
        for (ins.successors(ip)) |successor| {
            const to = successor orelse continue;
            if (to >= code.len) return error.InvalidBytecode;
            if (heights[to]) |existing| {
                if (existing != after) return error.InvalidBytecode;
            } else {
                heights[to] = after;
                try pending.append(allocator, @intCast(to));
            }
        }
    }
    return heights;
}

/// Per-function proof shared with the task planner. Free it after consuming
/// this function, independently of the published code and its source map.
pub const Layout = struct {
    heights: []const ?u32,
    starts: []const bool,

    pub fn deinit(self: Layout, scratch: Allocator) void {
        scratch.free(self.starts);
        scratch.free(self.heights);
    }
};

/// Read borrowed unallocated code, publish one new slice in storage and
/// return its temporary layout in scratch. The input stays borrowed. No mutation
/// of the function on failure. This is a strict assembler, never a preflight
/// for executing arbitrary register code. Descriptor, binding and data checks
/// stay at the instruction that observes them. Only linked compiler output
/// supplies the program descriptors needed to specialize numeric producers.
pub fn allocate(function: *bc.Function, program: ?*const bc.Program, storage: Allocator, scratch: Allocator) Error!Layout {
    const locals = std.math.cast(u32, function.local_types.len) orelse return error.BytecodeCapacity;
    var peak: u32 = 0;
    const heights = try depths(scratch, function.code, &peak);
    errdefer scratch.free(heights);
    const starts = try bc.blockStarts(scratch, function.code);
    errdefer scratch.free(starts);
    const code = try storage.dupe(Instruction, function.code);
    errdefer storage.free(code);
    var small: [64]specialization.Fact = undefined;
    const spill = program != null and peak > small.len;
    const facts = if (spill) try scratch.alloc(specialization.Fact, peak) else &small;
    defer if (spill) scratch.free(facts);
    var scalar: ?specialization.State = if (program) |p| .{ .program = p, .function = function, .facts = facts } else null;
    var start: usize = 0;
    for (code, heights, starts, 0..) |*ins, height, boundary, ip| {
        if (ins.mode != .unallocated or ins.follow != .none or ins.transfer) return error.InvalidBytecode;
        if (boundary) start = ip;
        const before = height orelse {
            ins.mode = .dead;
            continue;
        };
        const info = ins.op.info();
        if ((info.effect == .read_local or info.effect == .write_local) and ins.a >= locals)
            return error.InvalidBytecode;
        if (info.effect == .iteration and !ins.iterator().fits(locals)) return error.InvalidBytecode;
        const n = ins.arity().?;
        const base = std.math.add(u32, locals, before - n.consumed) catch return error.BytecodeCapacity;
        ins.mode = .tagged;
        if (scalar) |*state| state.select(ins, before, n, boundary);
        ins.dst = if (ins.op == .list_collect) ins.a else if (n.produced != 0 or info.inputs == .dst) base else 0;
        switch (info.inputs) {
            // Windows with two immediates start at dst. The lower prefix is
            // still live and the entire argument window is private to this PC.
            .none, .dst => {},
            .ab => {
                ins.a = base;
                ins.b = std.math.add(u32, base, 1) catch return error.BytecodeCapacity;
                forwardLocals(ins, code[start..ip]);
            },
            .b => |count| {
                ins.b = base;
                if (count == .one) forwardLocals(ins, code[start..ip]);
            },
        }
    }
    // Coalescing can remove the last use of a slot. Every non-local input
    // comes from an earlier write on its path, so writes determine the peak.
    var frame_len = locals;
    var first_call = code.len;
    for (code, starts, 0..) |*ins, boundary, ip| {
        if (ins.mode == .dead) continue;
        const regs = ins.registers(std.math.maxInt(u32)) catch return error.BytecodeCapacity;
        frame_len = @max(frame_len, regs.writes.base + regs.writes.len);
        // A comparison can consume its own fallthrough branch only within
        // one block. Both iterator edges deliberately share the binding PC.
        // Keep the PC intact for other incoming edges and exact charging.
        switch (ins.op) {
            .call => first_call = @min(first_call, ip),
            .jump_if_false => if (!boundary) {
                code[ip - 1].follow = code[ip - 1].follower(ins.*);
            },
            .iterate_test => ins.follow = ins.follower(code[ip + 1]),
            .iterate_advance => ins.follow = ins.follower(code[ins.a]),
            else => {},
        }
    }
    // All incoming edges keep live values below dst. Transfer only if
    // restoring the final frame clears at most one flag per argument.
    // Otherwise an unrelated wide expression would tax every return.
    for (code[first_call..]) |*ins| {
        if (ins.op == .call and ins.mode != .dead)
            ins.transfer = frame_len - (ins.dst + 1) <= ins.b;
    }
    function.code = code;
    function.frame_len = frame_len;
    return .{ .heights = heights, .starts = starts };
}

/// A local immediately consumed by a scalar operand needs only its original
/// initialization check. For the left operand the intervening producer must
/// itself be a simple read. Never cross a block boundary, store or call, and
/// never forward into a contiguous window (even one of runtime length one).
fn forwardLocals(ins: *Instruction, block: []Instruction) void {
    if (block.len == 0) return;
    const right = &block[block.len - 1];
    if (right.op == .load_local) {
        right.dst = right.a;
        ins.b = right.a;
    }
    if (ins.op.info().inputs != .ab or block.len < 2) return;
    const left = &block[block.len - 2];
    if (left.op != .load_local) return;
    switch (right.op) {
        .load_local => {},
        .constant, .load_global => {
            // The right producer can reuse the released temporary.
            right.dst = left.dst;
            ins.b = left.dst;
        },
        else => return,
    }
    left.dst = left.a;
    ins.a = left.a;
}

test {
    _ = @import("tests/registers.zig");
}
