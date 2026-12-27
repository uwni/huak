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
fn depths(code: []Instruction, heights: []?u32) Error!u32 {
    // Each PC enters the worklist once. Until register assignment, dst
    // has no meaning in the *private* copy and can link the pending PCs.
    const end = std.math.maxInt(u32);
    var peak: u32 = 0;
    @memset(heights, null);
    heights[0] = 0;
    code[0].dst = end;
    var pending: u32 = 0;
    while (pending != end) {
        const ip = pending;
        const ins = code[ip];
        pending = ins.dst;
        const n = ins.arity() orelse return error.InvalidBytecode;
        const before = heights[ip].?;
        if (n.consumed > before) return error.InvalidBytecode;
        const after = std.math.add(u32, before - n.consumed, n.produced) catch return error.BytecodeCapacity;
        peak = @max(peak, after);
        for (ins.successors(ip)) |successor| {
            const to = successor orelse continue;
            if (to >= code.len) return error.InvalidBytecode;
            if (heights[to]) |existing| {
                if (existing != after) return error.InvalidBytecode;
            } else {
                heights[to] = after;
                code[to].dst = pending;
                pending = @intCast(to);
            }
        }
    }
    return peak;
}

/// Per-function proof shared with the task planner. Free it after consuming
/// this function, independently of the published code and its source map.
pub const Layout = struct {
    const Columns = std.MultiArrayList(struct { height: ?u32, start: bool });
    columns: Columns,

    pub fn heights(self: Layout) []const ?u32 {
        return self.columns.items(.height);
    }

    pub fn starts(self: Layout) []const bool {
        return self.columns.items(.start);
    }

    pub fn deinit(self: Layout, scratch: Allocator) void {
        var columns = self.columns;
        columns.deinit(scratch);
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
    if (function.code.len == 0 or function.first_steps.len != 0) return error.InvalidBytecode;
    if (function.code.len > std.math.maxInt(u32)) return error.BytecodeCapacity;
    const code = try storage.dupe(Instruction, function.code);
    errdefer storage.free(code);
    var columns = try Layout.Columns.initCapacity(scratch, code.len);
    errdefer columns.deinit(scratch);
    columns.len = code.len;
    const heights = columns.items(.height);
    const starts = columns.items(.start);
    const peak = try depths(code, heights);
    bc.markStarts(bool, starts, code, true);
    var small: [64]specialization.Fact = undefined;
    const spill = program != null and peak > small.len;
    const facts = if (spill) try scratch.alloc(specialization.Fact, peak) else &small;
    defer if (spill) scratch.free(facts);
    var scalar: ?specialization.State = if (program) |p| .{ .program = p, .function = function, .facts = facts } else null;
    var forwarding: Forwarding = .{};
    for (code, heights, starts, 0..) |*ins, height, boundary, ip| {
        if (ins.mode != .unallocated or ins.follow != .none or ins.address.transfer or ins.address.direct()) return error.InvalidBytecode;
        if (boundary) forwarding = .{};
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
            },
            .b => ins.b = base,
        }
        forwarding.apply(code, ip, base);
    }
    // Coalescing can remove the last use of a slot. Every non-local input
    // comes from an earlier write on its path, so writes determine the peak.
    var frame_len = locals;
    var first_call = code.len;
    for (code, starts, 0..) |*ins, boundary, ip| {
        if (ins.mode == .dead) continue;
        if (ins.op == .load_local) ins.b = function.code[ip].b;
        const regs = ins.registers(std.math.maxInt(u32)) catch return error.BytecodeCapacity;
        frame_len = @max(frame_len, regs.writes.base + regs.writes.len);
        // Fuse a scalar with its store or branch only within one block.
        // Both iterator edges deliberately share the binding PC.
        // Keep the PC intact for other incoming edges and exact charging.
        switch (ins.op) {
            .call => first_call = @min(first_call, ip),
            .jump_if_false, .store_local => if (!boundary) {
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
            ins.address.transfer = frame_len - (ins.dst + 1) <= ins.b;
    }
    function.code = code;
    function.frame_len = frame_len;
    return .{ .columns = columns };
}

/// Pending local reads are nested in expression order. Link their PCs in
/// the unused b field of the private copy, restored before publication.
/// Each read is pushed once and popped at most once, even for a deep RHS.
const Forwarding = struct {
    const end = std.math.maxInt(u32);
    top: u32 = end,

    fn apply(self: *Forwarding, code: []Instruction, ip: usize, base: u32) void {
        const ins = &code[ip];
        if (ins.op == .load_local) {
            ins.b = self.top;
            self.top = @intCast(ip);
            return;
        }
        const inputs = ins.op.info().inputs;
        while (self.top != end) {
            const pc = self.top;
            const load = &code[pc];
            if (load.dst < base) break;
            self.top = load.b;
            // Only individual operands can name a local. Even one-element
            // argument windows require a private consecutive temporary.
            if (inputs == .ab and load.dst == base) {
                ins.a = load.a;
                if (ip - pc == 2) {
                    const right = &code[ip - 1];
                    if (right.op == .constant or right.op == .load_global) {
                        right.dst = base;
                        ins.b = base;
                    }
                }
            } else if (inputs == .ab or (inputs == .b and inputs.b == .one)) {
                ins.b = load.a;
            } else continue;
            load.dst = load.a;
        }
        // Only validated numeric modes exclude host operators. Keep the
        // original snapshot across all other effects, stores and calls.
        if (ins.op != .constant and ins.op != .load_global and ins.mode.inputs() == null) self.top = end;
    }
};

test {
    _ = @import("tests/registers.zig");
}
