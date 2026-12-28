//! Constant folding, literal-append elision, static branch pruning and unreachable-code removal within one function.
const std = @import("std");
const bc = @import("../bytecode.zig");
const Value = bc.Value;
const Instruction = bc.Instruction;
const Allocator = std.mem.Allocator;
const immutable = @import("value.zig");
const keyOf = immutable.keyOf;
const scalarValid = immutable.scalarValid;
const optimizer = @import("../optimizer.zig");

/// Rewrites only contract a block. The output column cannot overtake the
/// corresponding input, so origins can follow survivors in their own buffer.
const Output = struct {
    items: []Instruction,
    locations: []bc.Location,

    fn location(self: Output, index: usize) bc.Location {
        return if (self.locations.len == 0) .{} else self.locations[index];
    }

    fn append(self: *Output, instruction: Instruction, origin: bc.Location) void {
        const i = self.items.len;
        self.items.len += 1;
        self.items[i] = instruction;
        if (self.locations.len != 0) self.locations[i] = origin;
    }

    fn drop(self: *Output, n: usize) void {
        self.items.len -= n;
    }
};

/// Fold only immutable operations whose exact VM result is known. A failed
/// operation remains in place so execution reports its original error/span.
pub fn fold(allocator: Allocator, code: []const Instruction, locations: []bc.Location, bindings: []const bc.Binding, pool_allocator: Allocator, constants: *std.ArrayList(Value), pool_index: *optimizer.PoolIndex) optimizer.Error![]const Instruction {
    if (code.len == 0) return allocator.dupe(Instruction, code);
    // Malformed bytecode remains the VM's responsibility. Avoid changing its
    // error merely because this pass also serves low-level embedding callers.
    for (code) |instruction| {
        if ((instruction.op.info().flow.hasTarget() and instruction.a >= code.len) or
            (instruction.op == .constant and instruction.a >= constants.items.len) or
            (instruction.op.immediate() == .binding and instruction.a >= bindings.len))
            return allocator.dupe(Instruction, code);
    }
    var temporary: std.heap.ArenaAllocator = .init(allocator);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    try pool_index.sync(constants.items);
    const boundary = try bc.blockStarts(scratch, code);
    const buffer = try scratch.alloc(Instruction, code.len);
    var rewritten: Output = .{ .items = buffer[0..0], .locations = locations };
    const old_to_new = try scratch.alloc(usize, code.len + 1);
    var block_start: usize = 0;
    for (code, 0..) |original, index| {
        if (boundary[index]) block_start = rewritten.items.len;
        old_to_new[index] = rewritten.items.len;
        var instruction = original;
        const origin = rewritten.location(index);
        if (instruction.op == .constant) {
            if (keyOf(constants.items[instruction.a])) |key| instruction.a = pool_index.map.get(key).?;
            rewritten.append(instruction, origin);
            continue;
        }
        const available = rewritten.items.len - block_start;
        if (instruction.op == .list_append and available != 0) {
            const previous = rewritten.items[rewritten.items.len - 1];
            const prior = rewritten.location(rewritten.items.len - 1);
            if (previous.op == .make_list and prior.module == origin.module and prior.span.end == origin.span.end) {
                if (std.math.cast(u32, prior.span.start)) |start| {
                    // Both spans share their end. A block boundary excludes
                    // incoming jumps to append, so only one operation remains.
                    rewritten.drop(1);
                    rewritten.append(.{ .op = .list_append_items, .dst = original.dst, .a = previous.a, .b = start }, origin);
                    continue;
                }
            }
        }
        if (available >= 1 and rewritten.items[rewritten.items.len - 1].op == .constant) fold: {
            const previous = rewritten.items[rewritten.items.len - 1];
            const value = constants.items[previous.a];
            if (!scalarValid(value)) break :fold;
            if (instruction.op == .finish_result) {
                if (@import("propagation.zig").preservedStore(bindings[instruction.a].kind, .{ .value = value }).value != null) continue;
                break :fold;
            }
            if (instruction.op == .pop) {
                rewritten.drop(1);
                continue;
            }
            if (instruction.op == .duplicate) {
                rewritten.append(.{ .op = .constant, .dst = std.math.add(u32, original.dst, 1) catch return error.BytecodeCapacity, .a = previous.a }, origin);
                continue;
            }
            if (instruction.op == .jump_if_false and value == .boolean) {
                rewritten.drop(1);
                if (!value.boolean) rewritten.append(.{ .op = .jump, .dst = original.dst, .a = original.a }, origin);
                continue;
            }
            const pair = instruction.op.info().inputs == .ab;
            const result = if (pair) binary: {
                if (available < 2) break :fold;
                const left = rewritten.items[rewritten.items.len - 2];
                if (left.op != .constant or !scalarValid(constants.items[left.a])) break :fold;
                break :binary immutable.binaryValidated(instruction.op, constants.items[left.a], value);
            } else immutable.unaryValidated(instruction.op, value);
            const constant = try pool_index.intern(pool_allocator, constants, result orelse break :fold);
            rewritten.drop(if (pair) 2 else 1);
            rewritten.append(.{ .op = .constant, .dst = original.dst, .a = constant }, origin);
            continue;
        }
        if (instruction.op == .jump and instruction.a == index + 1) continue;
        rewritten.append(instruction, origin);
    }
    old_to_new[code.len] = rewritten.items.len;
    for (rewritten.items) |*instruction| if (instruction.op.info().flow.hasTarget()) {
        instruction.a = std.math.cast(u32, old_to_new[instruction.a]) orelse return error.BytecodeCapacity;
    };
    // The contracted graph no longer needs the input block markers or
    // target map. Reuse both for reachability and the final renumbering.
    return removeUnreachable(allocator, rewritten.items, locations, boundary[0..rewritten.items.len], old_to_new);
}

fn removeUnreachable(allocator: Allocator, code: []const Instruction, locations: []bc.Location, reachable: []bool, positions: []usize) optimizer.Error![]const Instruction {
    if (code.len == 0) return allocator.dupe(Instruction, code);
    @memset(reachable, false);
    // Entry plus at most one branch target per visited instruction.
    var pending = std.ArrayList(usize).initBuffer(positions);
    pending.appendAssumeCapacity(0);
    while (pending.pop()) |start| {
        var current = start;
        while (current < code.len and !reachable[current]) : (current += 1) {
            reachable[current] = true;
            const instruction = code[current];
            const flow = instruction.op.info().flow;
            if (flow.hasTarget()) pending.appendAssumeCapacity(instruction.a);
            if (flow == .jump or flow == .stop) break;
        }
    }
    // A jump into the next surviving instruction has the same effect as
    // fallthrough. Back edges and self-jumps remain budgeted instructions.
    var next: usize = code.len;
    var reverse = code.len;
    while (reverse != 0) {
        reverse -= 1;
        if (!reachable[reverse]) continue;
        if (code[reverse].op == .jump and code[reverse].a == next) {
            reachable[reverse] = false;
        } else next = reverse;
    }
    var count: usize = 0;
    for (reachable, 0..) |keep, index| {
        positions[index] = std.math.cast(u32, count) orelse return error.BytecodeCapacity;
        if (keep) count += 1;
    }
    positions[code.len] = std.math.cast(u32, count) orelse return error.BytecodeCapacity;
    const result = try allocator.alloc(Instruction, count);
    var destination: usize = 0;
    for (code, reachable, 0..) |instruction, keep, index| {
        if (!keep) continue;
        result[destination] = instruction;
        if (locations.len != 0) locations[destination] = locations[index];
        if (instruction.op.info().flow.hasTarget()) result[destination].a = @intCast(positions[instruction.a]);
        destination += 1;
    }
    return result;
}
