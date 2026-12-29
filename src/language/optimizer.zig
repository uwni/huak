//! Conservative optimization of already checked, linked bytecode. This pass
//! never evaluates host operations or changes a reachable arithmetic failure.
const std = @import("std");
const bc = @import("bytecode.zig");
const Value = bc.Value;
const Instruction = bc.Instruction;
const Allocator = std.mem.Allocator;
const folding = @import("optimizer/folding.zig");
pub const Error = Allocator.Error || error{BytecodeCapacity};

const immutable = @import("optimizer/value.zig");
const propagation = @import("optimizer/propagation.zig");
const Key = immutable.Key;
const KeyContext = immutable.KeyContext;
const keyOf = immutable.keyOf;
const Intern = std.HashMapUnmanaged(Key, u32, KeyContext, 80);

/// An immutable-value index for one append-only constant pool. Share it across
/// functions and rounds, then release it before compacting or replacing the
/// pool. Keys borrow the pool's immutable values; no Program storage is owned.
pub const PoolIndex = struct {
    allocator: Allocator,
    map: Intern = .{},
    indexed_count: usize = 0,

    pub fn init(allocator: Allocator) PoolIndex {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PoolIndex) void {
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn sync(self: *PoolIndex, values: []const Value) Error!void {
        std.debug.assert(self.indexed_count <= values.len);
        while (self.indexed_count < values.len) : (self.indexed_count += 1) {
            const key = keyOf(values[self.indexed_count]) orelse continue;
            const index = std.math.cast(u32, self.indexed_count) orelse return error.BytecodeCapacity;
            const entry = try self.map.getOrPut(self.allocator, key);
            if (!entry.found_existing) entry.value_ptr.* = index;
        }
    }

    pub fn intern(self: *PoolIndex, pool_allocator: Allocator, pool: *std.ArrayList(Value), value: Value) Error!u32 {
        // Ordinary literals are renumbered once by compactConstants.
        // Only a new folded result needs a lookup during optimization.
        try self.sync(pool.items);
        const key = keyOf(value).?;
        if (self.map.get(key)) |index| return index;
        const index = std.math.cast(u32, pool.items.len) orelse return error.BytecodeCapacity;
        try self.map.ensureUnusedCapacity(self.allocator, 1);
        try pool.append(pool_allocator, value);
        self.map.putAssumeCapacityNoClobber(key, index);
        self.indexed_count = pool.items.len;
        return index;
    }
};

pub const Context = struct {
    /// Optional writable lowering column, consumed along with the code.
    /// Its prefix follows the surviving instructions through each round.
    locations: []bc.Location = &.{},
    global_types: []const bc.Type = &.{},
    local_types: []const bc.Type = &.{},
    argument_bindings: []const bc.ArgumentBinding = &.{},
    bindings: []const bc.Binding = &.{},
    /// Backing allocator for per-round temporaries, separate from Program.
    scratch_allocator: ?Allocator = null,
    /// Optional index shared across functions using the same append-only pool.
    pool_index: ?*PoolIndex = null,
};
pub const limits = struct {
    pub const rounds = 32;
};

/// Consume private lowering columns. Neither pass grows the instruction
/// stream. The returned prefix and its locations still belong to the caller.
/// Pruning can remove a conflicting incoming value, so repeat within bounds.
pub fn optimizeInPlace(allocator: Allocator, code: []Instruction, constants: *std.ArrayList(Value), context: Context) Error![]Instruction {
    std.debug.assert(context.locations.len == 0 or context.locations.len == code.len);
    const backing = context.scratch_allocator orelse allocator;
    var local_index: PoolIndex = .init(backing);
    defer local_index.deinit();
    const pool_index = context.pool_index orelse &local_index;
    var current = code;
    for (0..limits.rounds) |_| {
        const propagated = try propagation.rewriteInPlace(backing, current, allocator, constants, .{
            .global_types = context.global_types,
            .local_types = context.local_types,
            .argument_bindings = context.argument_bindings,
            .declarations = context.bindings,
        });
        const len = try folding.fold(backing, current, context.locations, context.bindings, allocator, constants, pool_index);
        if (!propagated and len == current.len) break;
        current.len = len;
    }
    return current;
}

/// Finalize all linked functions together: intern immutable scalar/string
/// values and remove unused constants. Lists and native handles retain their
/// identities; floating keys preserve their exact bits, including signed zero.
pub fn compactConstants(allocator: Allocator, columns: []const []Instruction, constants: *std.ArrayList(Value)) Error!void {
    var temporary: std.heap.ArenaAllocator = .init(allocator);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    var used = try scratch.alloc(bool, constants.items.len);
    @memset(used, false);
    for (columns) |code| for (code) |instruction| if (instruction.op.info().pool != .none) {
        if (instruction.a >= constants.items.len) return;
        used[instruction.a] = true;
    };
    var count: usize = 0;
    var map: Intern = .{};
    const indices = try scratch.alloc(u32, constants.items.len);
    for (constants.items, used, indices) |value, *keep, *index| {
        if (!keep.*) continue;
        if (keyOf(value)) |key| {
            const entry = try map.getOrPut(scratch, key);
            if (entry.found_existing) {
                keep.* = false;
                index.* = entry.value_ptr.*;
                continue;
            }
            entry.value_ptr.* = std.math.cast(u32, count) orelse return error.BytecodeCapacity;
        }
        index.* = std.math.cast(u32, count) orelse return error.BytecodeCapacity;
        count += 1;
    }
    if (count == constants.items.len) return;
    // All fallible work is complete. Each column is still private to
    // lowering. A retained value moves only to an earlier pool position.
    for (columns) |code| for (code) |*instruction| if (instruction.op.info().pool != .none) {
        instruction.a = indices[instruction.a];
    };
    for (constants.items, used, 0..) |value, keep, i| {
        if (keep) constants.items[indices[i]] = value;
    }
    constants.items.len = count;
}

test {
    _ = @import("tests/optimizer/folding.zig");
    _ = @import("tests/optimizer/elision.zig");
    _ = @import("tests/optimizer/pool.zig");
    _ = @import("tests/optimizer/pipeline.zig");
}
