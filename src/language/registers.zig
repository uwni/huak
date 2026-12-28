//! Every expression names a window of live values. A definition replaces
//! the window on its last use. Incoming edges agree on the entire prefix,
//! so a join requires neither moves nor per-edge register shuffles.
const std = @import("std");
const bc = @import("bytecode.zig");
const specialization = @import("specialization.zig");
const UnitPlan = @import("numeric.zig").UnitPlan;
const I = bc.Instruction;
const Allocator = std.mem.Allocator;
const Error = Allocator.Error || error{ InvalidBytecode, BytecodeCapacity };

/// A forwarded local retains the original initialization check. Its use
/// names the local, without reserving an intervening temporary. Direct
/// operands also retain their check, inside their consumer's physical PC.
const Use = packed struct {
    definition: enum(u2) { materialize, check, absorbed } = .materialize,
    left_local: bool = false,
    right_local: bool = false,
};

pub const Layout = struct {
    const Columns = std.MultiArrayList(struct {
        height: ?u32,
        start: bool,
        mode: I.Mode,
        address: I.Address,
        use: Use,
        position: u32,
    });
    columns: Columns,
    peak: u32,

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

    /// Prove edge heights before specialization or task analysis. The
    /// relocation column links pending PCs until physical sizes are known.
    pub fn init(function: *const bc.Function, scratch: Allocator) Error!Layout {
        const code = function.code;
        if (code.len == 0 or function.first_steps.len != 0 or function.unit_plans.len != 0) return error.InvalidBytecode;
        const end = std.math.maxInt(u32);
        if (code.len > end or function.local_types.len > end) return error.BytecodeCapacity;
        var columns = try Columns.initCapacity(scratch, code.len);
        errdefer columns.deinit(scratch);
        columns.len = code.len;
        for (code) |ins| {
            if (ins.mode != .unallocated or @as(u8, @bitCast(ins.hints)) != 0 or ins.address.transfer or ins.address.direct())
                return error.InvalidBytecode;
        }
        bc.markStarts(bool, columns.items(.start), code, true);
        const depth = columns.items(.height);
        const link = columns.items(.position);
        @memset(depth, null);
        depth[0] = 0;
        link[0] = end;
        var peak: u32 = 0;
        var pending: u32 = 0;
        while (pending != end) {
            const ip = pending;
            pending = link[ip];
            const ins = code[ip];
            const n = ins.arity() orelse return error.InvalidBytecode;
            const before = depth[ip].?;
            if (n.consumed > before) return error.InvalidBytecode;
            const after = std.math.add(u32, before - n.consumed, n.produced) catch return error.BytecodeCapacity;
            peak = @max(peak, after);
            for (ins.successors(ip)) |successor| {
                const to = successor orelse continue;
                if (to >= code.len) return error.InvalidBytecode;
                if (depth[to]) |existing| {
                    if (existing != after) return error.InvalidBytecode;
                } else {
                    depth[to] = after;
                    link[to] = pending;
                    pending = @intCast(to);
                }
            }
        }
        return .{ .columns = columns, .peak = peak };
    }

    /// Consume the transient layout once. Publish only the final code and
    /// location index. A failed allocation leaves the borrowed input intact.
    pub fn publish(self: Layout, function: *bc.Function, program: ?*const bc.Program, storage: Allocator, scratch: Allocator) Error!void {
        const locals: u32 = @intCast(function.local_types.len);
        const code = function.code;
        const uses = self.columns.items(.use);
        const addresses = self.columns.items(.address);
        const modes = self.columns.items(.mode);
        @memset(uses, .{});
        @memset(addresses, .{});
        // During analysis each slot names its producer. During emission
        // reuse that space for the indices of direct and forwarded reads.
        var small: [64]u32 = undefined;
        const refs = if (self.peak > small.len) try scratch.alloc(u32, self.peak) else &small;
        defer if (self.peak > small.len) scratch.free(refs);
        var plans: std.ArrayList(UnitPlan) = .empty;
        defer plans.deinit(scratch);
        const count = try self.analyze(function, program, refs, scratch, &plans);
        const output = try storage.alloc(I, count);
        errdefer storage.free(output);
        const positions = self.columns.items(.position);
        var frame_len = locals;
        var aliases: u32 = 0;
        var first_call: usize = output.len;
        for (code, uses, positions, 0..) |original, use, pc, ip| {
            if (use.definition != .materialize and I.Source.fromOp(original.op) != null) refs[original.dst] = original.a;
            if (use.definition == .absorbed) continue;
            const ins = &output[pc];
            ins.* = original;
            ins.address = addresses[ip];
            ins.mode = modes[ip];
            const start = ip - ins.address.operationOffset();
            if (ins.op.info().flow.hasTarget() and ins.a < code.len) ins.a = positions[ins.a];
            if (ins.mode == .dead) continue;
            if (self.starts()[start] and aliases != 0) return error.InvalidBytecode;
            const bind: ?u32 = switch (ins.address.bind) {
                .none => null,
                .branch => positions[code[ip + 1].a],
                else => code[ip + 1].a,
            };
            try assign(ins, use, bind, locals, &aliases, refs);
            const regs = ins.registers(std.math.maxInt(u32)) catch |err| switch (err) {
                error.InvalidRegister => return error.BytecodeCapacity,
                error.InvalidMode, error.DeadInstruction, error.Unallocated => return error.InvalidBytecode,
            };
            frame_len = @max(frame_len, regs.writes.base + regs.writes.len);
            switch (ins.op) {
                .call => first_call = @min(first_call, pc),
                .store_local => if (!self.starts()[start]) {
                    output[pc - 1].hints.follow = output[pc - 1].follower(ins.*);
                },
                else => {},
            }
        }
        // Both iterator edges use the same binding PC. Calls surrender the
        // suffix only when restoring it costs at most one flag per argument.
        for (output, 0..) |*ins, pc| {
            if (ins.mode == .dead) continue;
            switch (ins.op) {
                .iterate_test => ins.hints.follow = ins.follower(output[pc + 1]),
                .iterate_advance => ins.hints.follow = ins.follower(output[ins.a]),
                else => {},
            }
        }
        for (output[first_call..]) |*ins| {
            if (ins.op == .call and ins.mode != .dead)
                ins.address.transfer = frame_len - (ins.dst + 1) <= ins.b;
        }
        const units = try storage.dupe(UnitPlan, plans.items);
        errdefer storage.free(units);
        for (units, 1..) |*plan, id| {
            plan.pc = positions[plan.pc];
            output[plan.pc].hints.unit = @intCast(@min(id, I.Hints.overflow));
        }
        function.first_steps = try bc.Function.indexSteps(storage, output, code.len);
        function.unit_plans = units;
        function.code = output;
        function.frame_len = frame_len;
    }

    fn analyze(self: Layout, function: *const bc.Function, program: ?*const bc.Program, defs: []u32, scratch: Allocator, plans: *std.ArrayList(UnitPlan)) Error!u32 {
        var small_facts: [64]specialization.Fact = undefined;
        const spill = program != null and self.peak > small_facts.len;
        const facts = if (spill) try scratch.alloc(specialization.Fact, self.peak) else &small_facts;
        defer if (spill) scratch.free(facts);
        var bindings: [32]specialization.Local = undefined;
        const size = if (program != null) function.local_types.len else 0;
        const locals_facts = if (size <= bindings.len) bindings[0..size] else try scratch.alloc(specialization.Local, size);
        defer if (size > bindings.len) scratch.free(locals_facts);
        @memset(locals_facts, .{});
        var scalar: ?specialization.State = if (program) |p| .{ .program = p, .function = function, .facts = facts, .locals = locals_facts } else null;
        const code = function.code;
        const modes = self.columns.items(.mode);
        const addresses = self.columns.items(.address);
        const uses = self.columns.items(.use);
        const group = program != null and function.locations.len() == code.len;
        const locals = function.local_types.len;
        var first: u32 = 0;
        for (code, self.heights(), self.starts(), 0..) |original, height, boundary, index| {
            var ins = original;
            const before = height orelse {
                modes[index] = .dead;
                continue;
            };
            const n = ins.arity().?;
            const base = ins.dst;
            if (base != before - n.consumed) return error.InvalidBytecode;
            const info = ins.op.info();
            if ((info.effect == .read_local or info.effect == .write_local) and ins.a >= locals)
                return error.InvalidBytecode;
            if (info.effect == .iteration and !ins.iterator().fits(locals)) return error.InvalidBytecode;
            ins.mode = original.storeMode();
            const ip: u32 = @intCast(index);
            if (scalar) |*state| {
                if (state.select(&ins, ip, before, n, boundary)) |plan| try plans.append(scratch, plan);
            }
            modes[index] = ins.mode;
            if (boundary) first = before;
            const use = &uses[ip];
            const typed = ins.mode.inputs() != null;
            // A comparison defines exactly one value. Inside a block an
            // adjacent conditional consumes it on both outgoing edges.
            if (group and ins.op == .jump_if_false and !boundary and code[ip - 1].op.info().numeric == .boolean) {
                addresses[ip - 1].bind = .branch;
                use.definition = .absorbed;
            } else if (group and ins.op == .store_local and base >= first and defs[base] == ip - 1) {
                const prior = &code[ip - 1];
                if (I.Source.fromOp(prior.op) != null or (modes[ip - 1].inputs() != null and prior.op.info().binaryNumeric())) {
                    addresses[ip - 1].bind = I.Bind.fromMode(ins.mode) orelse return error.InvalidBytecode;
                    use.definition = .absorbed;
                }
            }
            if (info.inputs == .ab) {
                if (base + 1 >= first)
                    use.right_local = read(code, uses, defs[base + 1], if (group and typed) ip - 1 else null, &addresses[ip], .right);
                if (base >= first)
                    use.left_local = read(code, uses, defs[base], if (addresses[ip].right != .register) ip - 2 else null, &addresses[ip], .left);
            } else if (info.inputs == .b and info.inputs.b == .one and base >= first and use.definition != .absorbed) {
                use.right_local = read(code, uses, defs[base], null, &addresses[ip], .right);
            }
            // Only leaves and proven numeric operators preserve snapshots.
            // Invalidate the prefix in O(1) at effects and permutations.
            if (typed or I.Source.fromOp(ins.op) != null) {
                first = @min(first, base);
                defs[base] = ip;
            } else first = base + n.produced;
        }
        var count: u32 = 0;
        for (uses, self.columns.items(.position)) |use, *position| {
            position.* = count;
            if (use.definition != .absorbed) count += 1;
        }
        return count;
    }
};

/// A direct operand must be adjacent in evaluation order. An earlier
/// local may still be read without copying, after its original check.
fn read(code: []const I, uses: []Use, producer: u32, adjacent: ?u32, address: *I.Address, comptime side: enum { left, right }) bool {
    const load = code[producer];
    if (producer == adjacent) {
        if (I.Source.fromOp(load.op)) |kind| {
            if (side == .left) address.left = kind else address.right = kind;
            uses[producer].definition = .absorbed;
            return false;
        }
    }
    if (load.op != .load_local) return false;
    uses[producer].definition = .check;
    return true;
}

/// Materialized live values occupy a dense prefix in virtual order. Release
/// aliases on last use before placing the result. Contiguous argument windows
/// cannot contain aliases, even when they contain only one element.
fn assign(ins: *I, use: Use, bind: ?u32, locals: u32, aliases: *u32, refs: []const u32) Error!void {
    const info = ins.op.info();
    const n = ins.arity().?;
    aliases.* -= @intFromBool(use.left_local);
    aliases.* -= @intFromBool(use.right_local);
    const slot = ins.dst;
    const base = std.math.add(u32, locals, slot - aliases.*) catch return error.BytecodeCapacity;
    ins.dst = if (bind) |dest| dest else if (use.definition == .check) check: {
        aliases.* += 1;
        break :check ins.a;
    } else if (ins.op == .list_collect) ins.a else if (n.produced != 0 or info.inputs == .dst) base else 0;
    switch (info.inputs) {
        .none, .dst => {},
        .ab => {
            const left = !use.left_local and ins.address.left == .register;
            ins.a = if (left) base else refs[slot];
            ins.b = if (use.right_local or ins.address.right != .register)
                refs[slot + 1]
            else
                std.math.add(u32, base, @intFromBool(left)) catch return error.BytecodeCapacity;
        },
        .b => ins.b = if (use.right_local) refs[slot] else base,
    }
}

test {
    _ = @import("tests/registers.zig");
}
