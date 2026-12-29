//! Forward immutable-value facts over executable bytecode edges. Analysis
//! failure or a proof budget never changes the language's execution limits.
const std = @import("std");
const bc = @import("../bytecode.zig");
const values = @import("value.zig");
const Allocator = std.mem.Allocator;
const Value = bc.Value;
const Analysis = @import("propagation/Analysis.zig");
pub const Fact = struct {
    /// Only finite immutable literals, checked results and their copies.
    value: ?Value = null,
    // Unknown numeric values still cannot enter Host.binary. Keep that
    // distinction so ordinary arithmetic does not discard loop invariants.
    may_handle: bool = true,

    pub fn literal(value: Value) Fact {
        return .{ .value = if (values.scalarValid(value)) value else null, .may_handle = value == .handle };
    }
};
pub const Error = Allocator.Error || error{BytecodeCapacity};
pub const Bindings = struct {
    global_types: []const bc.Type = &.{},
    local_types: []const bc.Type = &.{},
    argument_bindings: []const bc.ArgumentBinding = &.{},
    declarations: []const bc.Binding = &.{},
};

/// These are optimizer proof limits, not script restrictions. Basic-block
/// states keep memory proportional to joins, and cells bounds the product of
/// those joins with bindings/stack values in unusually large functions.
pub const limits = struct {
    pub const instructions = 65_536;
    pub const bindings = 4_096;
    pub const stack = 4_096;
    pub const cells = 262_144;
    pub const work = 4_000_000;
};

/// Each instruction can start at most one block. Only the exclusive
/// end can equal the instruction budget.
pub const Index = u16;
comptime {
    if (limits.instructions - 1 > std.math.maxInt(Index)) @compileError("block index too small");
}

pub const Block = struct {
    start: Index,
    queued: bool = false,
    end: u32,
    input: ?[]Fact = null,
    loop: ?*Loop = null,
};

/// A compact loop still has two logical joins. The entry and back edge
/// meet at the header. Only continuing advances reach the cursor store.
pub const Loop = struct {
    header: ?[]Fact = null,
    commit: ?[]Fact = null,
};

/// Match VM storage only when no coercion changes the immutable value. The
/// VM remains the sole implementation of conversions and type diagnostics.
pub fn preservedStore(kind: bc.Type, fact: Fact) Fact {
    const unknown: Fact = .{ .may_handle = if (kind.is(.any)) fact.may_handle else mayHandle(kind) };
    const value = fact.value orelse return unknown;
    if (!bc.Type.accepts(kind, value.valueType())) return unknown;
    if (kind.convertsOnStore(value.valueType())) return unknown;
    return .{ .value = value, .may_handle = false };
}

pub fn join(current: *Fact, incoming: Fact) bool {
    var changed = false;
    if (current.value != null and (incoming.value == null or !values.exactSame(current.value.?, incoming.value.?))) {
        current.value = null;
        changed = true;
    }
    if (!current.may_handle and incoming.may_handle) {
        current.may_handle = true;
        changed = true;
    }
    return changed;
}

pub fn mayHandle(kind: bc.Type) bool {
    return switch (kind.unwrap()) {
        .builtin => |b| switch (b) {
            .unit, .none, .int, .number, .length, .angle, .quantity, .scalar, .boolean, .string, .vec2, .vec3, .list, .dict => false,
            else => true,
        },
        .function_signature => true,
        .nominal => false,
        .optional => unreachable,
    };
}

/// Only explicit stores can establish a known binding. A function
/// without a matching class of reads and writes has nothing to propagate.
fn globalPrefix(code: []const bc.Instruction, constants: []const Value, bindings: Bindings) ?usize {
    var end: usize = 0;
    var size = code.len;
    var remaining: usize = limits.work - size;
    var effects: std.EnumSet(bc.Instruction.Effect) = .empty;
    var has_literal = false;
    for (code) |instruction| {
        const info = instruction.op.info();
        if (info.flow.hasTarget() and instruction.a >= code.len) return null;
        if (info.pool != .none and instruction.a >= constants.len) return null;
        if (info.pool == .string and constants[instruction.a] != .string) return null;
        has_literal = has_literal or instruction.op == .constant;
        effects.insert(info.effect);
        if (instruction.op.immediate() == .binding and instruction.a >= bindings.declarations.len) return null;
        switch (info.effect) {
            .read_global, .write_global => {
                if (instruction.a >= bindings.global_types.len) return null;
                if (info.effect == .write_global) end = @max(end, instruction.a + 1);
            },
            .read_local, .write_local => if (instruction.a >= bindings.local_types.len) return null,
            .iteration, .parameters => {
                const extra = if (info.effect == .parameters) group: {
                    const decl = bindings.declarations[instruction.a];
                    if (!decl.valid(bindings.local_types, instruction.b)) return null;
                    effects.insert(.write_local);
                    break :group @as(usize, @intCast(decl.extraSteps()));
                } else loop: {
                    if (!instruction.iterator().fits(bindings.local_types.len)) return null;
                    break :loop bc.Instruction.Iteration.cost(instruction.op) - 1;
                };
                if (extra > limits.instructions - size or extra > remaining) return null;
                size += extra;
                remaining -= extra;
            },
            else => {},
        }
        if (instruction.op == .bind_arguments) {
            if (instruction.a >= bindings.argument_bindings.len) return null;
            const binding = bindings.argument_bindings[instruction.a];
            if (binding.slots.len != instruction.b or binding.parameter_count != instruction.b or instruction.b > limits.stack) return null;
            if (binding.slots.len > remaining) return null;
            remaining -= binding.slots.len;
            var supplied: std.bit_set.Static(limits.stack) = .empty;
            for (binding.slots) |slot| {
                if (slot >= instruction.b or supplied.isSet(slot)) return null;
                supplied.set(slot);
            }
        }
    }
    const globals = effects.contains(.read_global) and effects.contains(.write_global);
    const locals = effects.contains(.read_local) and effects.contains(.write_local);
    return if (has_literal and (globals or locals)) end else null;
}

/// Reserve the entire output before replacing any loads. Failed analysis
/// or allocation leaves both the instruction column and constant pool intact.
pub fn rewriteInPlace(allocator: Allocator, code: []bc.Instruction, pool_allocator: Allocator, constants: *std.ArrayList(Value), bindings: Bindings) Error!bool {
    const slots = std.math.add(usize, bindings.global_types.len, bindings.local_types.len) catch return false;
    if (code.len == 0 or code.len > limits.instructions or slots > limits.bindings) return false;
    const globals = globalPrefix(code, constants.items, bindings) orelse return false;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const owners = try scratch.alloc(Index, code.len);
    const blocks = try bc.blockLayout(Block, scratch, code, owners);
    const replacements = try scratch.alloc(?Value, code.len);
    @memset(replacements, null);
    var analysis: Analysis = .{
        .allocator = scratch,
        .code = code,
        .constants = constants.items,
        .bindings = bindings,
        .blocks = blocks,
        .owners = owners,
        .replacements = replacements,
        .current = try scratch.alloc(Fact, bindings.local_types.len + globals),
        .untracked = bindings.global_types.len - globals,
    };
    if (!try analysis.run()) return false;
    var changes: usize = 0;
    for (replacements) |fact| if (fact != null) {
        changes += 1;
    };
    if (changes == 0) return false;
    if (constants.items.len > std.math.maxInt(u32) - (changes - 1)) return error.BytecodeCapacity;
    try constants.ensureUnusedCapacity(pool_allocator, changes);
    for (code, replacements) |*instruction, fact| if (fact) |value| {
        const constant: u32 = @intCast(constants.items.len);
        constants.appendAssumeCapacity(value);
        instruction.* = .{ .op = .constant, .dst = instruction.dst, .a = constant };
    };
    return true;
}

test {
    _ = @import("../tests/optimizer/propagation.zig");
    _ = @import("../tests/optimizer/propagation_limits.zig");
}
