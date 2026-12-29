//! The fixed-point abstract interpretation over one function's blocks: stack and binding facts per block, merged until they are stable.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const values = @import("../value.zig");
const Allocator = std.mem.Allocator;
const Value = bc.Value;
const propagation = @import("../propagation.zig");
const Iteration = bc.Instruction.Iteration;
const Analysis = @This();

allocator: Allocator,
code: []const bc.Instruction,
constants: []const Value,
bindings: propagation.Bindings,
blocks: []propagation.Block,
owners: []const propagation.Index,
replacements: []?Value,
pending: std.ArrayList(propagation.Index) = .empty,
stack: std.ArrayList(propagation.Fact) = .empty,
// Local slots precede the prefix of globals this function can write.
current: []propagation.Fact,
// Read-only trailing globals have no mutable facts. They still count
// toward the original proof limits so the optimization decision is stable.
untracked: usize,
remaining: usize = propagation.limits.work,
cells: usize = 0,
invalid: bool = false,

fn charge(self: *Analysis, amount: usize) bool {
    if (amount > self.remaining) {
        self.invalid = true;
        return false;
    }
    self.remaining -= amount;
    return true;
}

fn push(self: *Analysis, fact: propagation.Fact) Allocator.Error!void {
    if (self.stack.items.len == propagation.limits.stack) {
        self.invalid = true;
        return;
    }
    try self.stack.append(self.allocator, fact);
}

fn pop(self: *Analysis) propagation.Fact {
    return self.stack.pop() orelse blk: {
        self.invalid = true;
        break :blk .{};
    };
}

fn unknownResult(self: *Analysis, instruction: bc.Instruction, result: propagation.Fact) Allocator.Error!void {
    const effect = instruction.arity() orelse {
        self.invalid = true;
        return;
    };
    if (effect.consumed > self.stack.items.len) {
        self.invalid = true;
        return;
    }
    self.stack.items.len -= effect.consumed;
    for (0..effect.produced) |_| try self.push(result);
}

fn forgetBindings(self: *Analysis) void {
    const locals = self.bindings.local_types.len;
    for (self.bindings.local_types, self.current[0..locals]) |kind, *fact|
        fact.* = .{ .may_handle = propagation.mayHandle(kind) };
    const globals = self.current[locals..];
    for (self.bindings.global_types[0..globals.len], globals) |kind, *fact|
        fact.* = .{ .may_handle = propagation.mayHandle(kind) };
}

fn load(self: *Analysis, ip: usize, slot: usize) Allocator.Error!void {
    const fact = self.current[slot];
    // This is overwritten on every visit: a later loop/back-edge merge
    // which loses a fact must also revoke an earlier replacement.
    self.replacements[ip] = fact.value;
    try self.push(fact);
}

fn store(self: *Analysis, slot: usize, kind: bc.Type) void {
    self.current[slot] = propagation.preservedStore(kind, self.pop());
}

fn bindArguments(self: *Analysis, instruction: bc.Instruction) Allocator.Error!void {
    const count = instruction.b;
    if (instruction.a >= self.bindings.argument_bindings.len or count > self.stack.items.len or !self.charge(count)) {
        self.invalid = true;
        return;
    }
    const offset = self.stack.items.len - count;
    self.bindings.argument_bindings[instruction.a].apply(propagation.Fact, self.allocator, self.stack.items[offset..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBindingCount, error.InvalidBindingSlot => self.invalid = true,
    };
}

fn transfer(self: *Analysis, ip: usize) Allocator.Error!?bool {
    const instruction = self.code[ip];
    switch (instruction.op) {
        .constant => {
            const value = self.constants[instruction.a];
            try self.push(propagation.Fact.literal(value));
        },
        .load_global => {
            const slot = self.bindings.local_types.len + instruction.a;
            if (slot < self.current.len) try self.load(ip, slot) else try self.push(.{
                .may_handle = propagation.mayHandle(self.bindings.global_types[instruction.a]),
            });
        },
        .store_global => self.store(self.bindings.local_types.len + instruction.a, self.bindings.global_types[instruction.a]),
        .load_local => try self.load(ip, instruction.a),
        .store_local => self.store(instruction.a, instruction.localType(self.bindings.local_types[instruction.a])),
        .pop => _ = self.pop(),
        .duplicate => {
            const fact = self.pop();
            try self.push(fact);
            try self.push(fact);
        },
        .bind_arguments => try self.bindArguments(instruction),
        .bind_parameters => {
            const decl = self.bindings.declarations[instruction.a];
            if (instruction.b > self.stack.items.len or !self.charge(@intCast(decl.extraSteps()))) {
                self.invalid = true;
                return null;
            }
            const fixed = decl.fixed;
            self.stack.items.len -= instruction.b - fixed.len;

            self.current[fixed.base + fixed.len] = .{ .may_handle = false };
            for (0..fixed.len) |i| {
                const dst = fixed.base + fixed.len - i - 1;
                self.store(dst, self.bindings.local_types[dst]);
            }
        },
        .finish_result => try self.push(propagation.preservedStore(self.bindings.declarations[instruction.a].kind, self.pop())),
        .positive, .negate, .logical_not => {
            const operand = self.pop();
            if (instruction.op.info().effect == .operator and operand.may_handle) self.forgetBindings();
            try self.push(.{
                .value = if (operand.value) |value| values.unaryValidated(instruction.op, value) else null,
                .may_handle = instruction.op != .logical_not and operand.may_handle,
            });
        },
        .add,
        .subtract,
        .multiply,
        .divide,
        .remainder,
        .power,
        .equal,
        .not_equal,
        .less,
        .less_equal,
        .greater,
        .greater_equal,
        .make_vec2,
        => {
            const right = self.pop();
            const left = self.pop();
            const native = instruction.op.info().effect == .operator and (left.may_handle or right.may_handle);
            if (native) self.forgetBindings();
            const result = if (left.value != null and right.value != null) values.binaryValidated(instruction.op, left.value.?, right.value.?) else null;
            try self.push(.{ .value = result, .may_handle = native });
        },
        .make_vec3 => {
            const z = self.pop();
            const y = self.pop();
            const x = self.pop();
            const value = if (x.value != null and y.value != null and z.value != null)
                @import("../../numeric.zig").makeVector(3, .{ x.value.?, y.value.?, z.value.? }, .finite) catch null
            else
                null;
            try self.push(.{ .value = value });
        },
        .jump_if_false => {
            const condition = self.pop();
            return if (condition.value != null and condition.value.? == .boolean) condition.value.?.boolean else null;
        },
        .field => {
            const object = self.pop();
            const name = self.constants[instruction.a].string;
            if (if (object.value) |v| v.vectorField(name) else null) |component| {
                try self.push(.{ .value = component, .may_handle = false });
            } else {
                // Unknown fields can enter a host callback. Source
                // constants already on the operand stack remain values.
                self.forgetBindings();
                try self.push(.{});
            }
        },
        .call, .call_value, .call_builtin, .typst, .typst_module, .typst_metrics, .import_module => {
            self.forgetBindings();
            try self.unknownResult(instruction, .{});
        },
        .iterate_test, .iterate_advance => unreachable, // loop terminators have distinct edge transfers
        .iterate_init,
        .make_list,
        .make_dict,
        .make_record,
        .bind_function,
        .slice,
        => try self.unknownResult(instruction, .{ .may_handle = false }),
        .set_index, .set_field => {
            self.forgetBindings();
            try self.unknownResult(instruction, .{});
        },
        .list_append, .list_append_items, .list_collect, .index, .return_value => try self.unknownResult(instruction, .{}),
        .jump, .check_module, .halt => {},
    }
    return null;
}

fn merge(self: *Analysis, ip: usize) Allocator.Error!void {
    if (ip >= self.owners.len) {
        self.invalid = true;
        return;
    }
    const index = self.owners[ip];
    const block = &self.blocks[index];
    if (try self.join(&block.input) and !block.queued) {
        try self.pending.append(self.allocator, index);
        block.queued = true;
    }
}

fn join(self: *Analysis, saved: *?[]propagation.Fact) Allocator.Error!bool {
    const count = self.current.len + self.stack.items.len;
    const width = count + self.untracked;
    if (!self.charge(width)) return false;
    var changed = false;
    if (saved.*) |input| {
        if (input.len != count) {
            self.invalid = true;
            return false;
        }
        for (input[0..self.current.len], self.current) |*fact, incoming| changed = propagation.join(fact, incoming) or changed;
        for (input[self.current.len..], self.stack.items) |*fact, incoming| changed = propagation.join(fact, incoming) or changed;
    } else {
        if (width > propagation.limits.cells - self.cells) {
            self.invalid = true;
            return false;
        }
        const input = try self.allocator.alloc(propagation.Fact, count);
        self.cells += width;
        @memcpy(input[0..self.current.len], self.current);
        @memcpy(input[self.current.len..], self.stack.items);
        saved.* = input;
        changed = true;
    }
    return changed;
}

fn visit(self: *Analysis, input: []const propagation.Fact, work: usize) Allocator.Error!bool {
    if (!self.charge(input.len + self.untracked + work)) return false;
    @memcpy(self.current, input[0..self.current.len]);
    try self.stack.resize(self.allocator, input.len - self.current.len);
    @memcpy(self.stack.items, input[self.current.len..]);
    return true;
}

/// The continuing edge and then the header are next in the LIFO work
/// list. Visit them inline, with the same limits and joins as explicit
/// blocks. A changed header must update both the body and the exit.
fn iterate(self: *Analysis, block: propagation.Block) Allocator.Error!void {
    const ins = self.code[block.end - 1];

    const window = ins.iterator();
    const body = if (ins.op == .iterate_test) block.end else ins.a;
    if (ins.op == .iterate_test) {
        if (!self.charge(Iteration.slots)) return;
        // Successful entry makes these slots private. Even literal
        // operands cannot justify replacing a later ordinary local read.
        for (0..window.len) |_| _ = self.pop();
        @memset(self.current[window.base..][0..window.len], .{ .may_handle = false });
    } else {
        if (!self.charge(Iteration.decision)) return;
        if (self.stack.items.len > propagation.limits.stack - Iteration.slots) {
            self.invalid = true;
            return;
        }
        // On exhaustion there is a discard, but no cursor store.
        try self.push(.{ .may_handle = false });
        try self.merge(block.end);
        const loop = block.loop.?;
        if (!try self.join(&loop.commit) or !try self.visit(loop.commit.?, Iteration.commit)) return;
        self.store(window.base, self.bindings.local_types[window.base]);
    }
    if (self.invalid) return;
    if (block.loop) |loop| {
        if (!try self.join(&loop.header) or !try self.visit(loop.header.?, Iteration.decision)) return;
    } else if (!self.charge(Iteration.decision)) return;
    // A list can yield any element, including a handle.
    try self.push(.{});
    try self.merge(self.code[body - 1].a);
    try self.merge(body);
}

/// A loop whose body always exits can lose its back edge in a previous
/// round. Its single-entry header then needs no separate join state.
fn linkLoops(self: *Analysis) Allocator.Error!bool {
    for (self.blocks) |*block| {
        const advance = self.code[block.end - 1];
        if (advance.op != .iterate_advance) continue;
        if (advance.a == 0) return false;
        const test_pc = advance.a - 1;
        const entry = self.code[test_pc];
        const setup = &self.blocks[self.owners[test_pc]];
        if (entry.op != .iterate_test or entry.b != advance.b or setup.loop != null) return false;
        const loop = try self.allocator.create(propagation.Loop);
        loop.* = .{};
        setup.loop = loop;
        block.loop = loop;
    }
    return true;
}

pub fn run(self: *Analysis) Allocator.Error!bool {
    if (!try self.linkLoops()) return false;
    self.forgetBindings();
    try self.merge(0);
    while (self.pending.pop()) |index| {
        self.blocks[index].queued = false;
        const block = self.blocks[index];
        const final = block.end - 1;
        const instruction = self.code[final];
        const iteration = instruction.op.info().effect == .iteration;
        const end = if (iteration) final else block.end;
        if (!try self.visit(block.input.?, end - block.start)) return false;
        var condition: ?bool = null;
        for (block.start..end) |ip| {
            condition = try self.transfer(ip);
            if (self.invalid) return false;
        }
        if (iteration) {
            try self.iterate(block);
            if (self.invalid) return false;
            continue;
        }
        for (instruction.successors(final), 0..) |successor, edge| if (successor) |destination| {
            if (instruction.op == .jump_if_false and condition != null and edge != @intFromBool(condition.?)) continue;
            try self.merge(destination);
            if (self.invalid) return false;
        };
    }
    return !self.invalid;
}
