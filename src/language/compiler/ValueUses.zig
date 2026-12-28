//! A statement assigns a stable ordinal to each write, including writes
//! in expansions. A read needs the write establishing the binding's type
//! and any reaching non-none proof. Only the latter changes on reassignment.
const std = @import("std");
const ValueUses = @This();
const TypeEnv = @import("TypeEnv.zig");
const Key = TypeEnv.Key;
const Proof = @import("Forward.zig").Proof;

pub const Demand = union(enum) { value, effects, write: u32 };
pub const Output = struct { index: u32, question: enum { type, presence, write_type } };

const Input = union(enum) { write: u32, proof: *const Proof };
const Edge = struct { input: Input, next: ?u32 };

allocator: std.mem.Allocator,
prior_effects: ?*Proof = null,
/// An initializer can reuse its scanned type only if its evaluation
/// observed neither external bindings nor an omitted type dependency.
deferred: usize = 0,
types: std.AutoHashMapUnmanaged(Key, u32) = .{},
exits: std.AutoHashMapUnmanaged(u32, *const Proof) = .{},
inputs: std.ArrayList(?u32) = .empty,
edges: std.ArrayList(Edge) = .empty,

pub fn reset(self: *ValueUses) void {
    self.types.clearRetainingCapacity();
    self.exits.clearRetainingCapacity();
    self.inputs.clearRetainingCapacity();
    self.edges.clearRetainingCapacity();
}

pub fn begin(self: *ValueUses) !Demand {
    const ordinal: u32 = @intCast(self.inputs.items.len);
    try self.inputs.append(self.allocator, null);
    return .{ .write = ordinal };
}

/// Register the type after its initializer. A nested store to the same
/// global can complete before the enclosing assignment.
pub fn establish(self: *ValueUses, key: Key, ordinal: u32) !void {
    try self.types.put(self.allocator, key, ordinal);
}

fn link(self: *ValueUses, ordinal: u32, input: Input) !void {
    const head = &self.inputs.items[ordinal];
    const next: u32 = @intCast(self.edges.items.len);
    try self.edges.append(self.allocator, .{ .input = input, .next = head.* });
    head.* = next;
}

pub fn read(self: *ValueUses, consumer: Demand, key: Key, scope: *const TypeEnv) !void {
    self.deferred += 1;
    if (consumer != .write) return;
    if (self.types.get(key)) |source| try self.link(consumer.write, .{ .write = source });
    const proof = try scope.evidence(self.allocator, key) orelse return;
    if (proof) |p| try self.link(consumer.write, .{ .proof = p });
}

/// Single-write statements need no graph. Keep only the exit proofs of
/// globals written here, sharing the joins already built by TypeEnv.
pub fn finish(self: *ValueUses, scope: *const TypeEnv, touched: *const std.AutoHashMapUnmanaged(Key, void)) !?*ValueUses {
    if (self.inputs.items.len < 2) return null;
    var keys = touched.keyIterator();
    while (keys.next()) |key| {
        if (key.callback) continue;
        const proof = try scope.evidence(self.allocator, key.*) orelse continue;
        if (proof) |p| try self.exits.put(self.allocator, key.index, p);
    }
    const frozen = try self.allocator.create(ValueUses);
    frozen.* = self.*;
    self.* = .{ .allocator = self.allocator };
    return frozen;
}

/// Find the definitions feeding one output. Use a private mask because a
/// nested inferred body can ask for another output of this very statement.
pub fn request(self: *const ValueUses, compiler: *@import("Compiler.zig"), output: Output, scratch: std.mem.Allocator) ![]const bool {
    const needed = try scratch.alloc(bool, self.inputs.items.len);
    @memset(needed, false);
    var work: std.ArrayList(Input) = .empty;
    var joins: std.AutoHashMapUnmanaged(*const Proof, void) = .{};
    const key: Key = .{ .index = output.index, .local = false };
    if (output.question == .write_type) {
        try work.append(scratch, .{ .write = output.index });
    } else if (self.types.get(key)) |ordinal| try work.append(scratch, .{ .write = ordinal });
    if (output.question == .presence) {
        if (self.exits.get(output.index)) |proof| try work.append(scratch, .{ .proof = proof });
    }
    while (work.pop()) |input| switch (input) {
        .write => |ordinal| {
            if (needed[ordinal]) continue;
            needed[ordinal] = true;
            var cursor = self.inputs.items[ordinal];
            while (cursor) |index| {
                const edge = self.edges.items[index];
                try work.append(scratch, edge.input);
                cursor = edge.next;
            }
        },
        .proof => |proof| switch (proof.origin) {
            .established => {},
            .since => unreachable,
            .effect, .range => {
                if ((try joins.getOrPut(scratch, proof)).found_existing) continue;
                var conditions = proof.range();
                while (conditions.head != self.prior_effects) {
                    const guard = conditions.next() orelse break;
                    try work.append(scratch, .{ .proof = guard });
                }
            },
            .callback => |arg| if (arg.statement.uses == self and arg.source == .write)
                try work.append(scratch, .{ .write = arg.source.write }),
            .write => |write| if (write.statement.uses == self and try write.canNarrow(compiler)) {
                try work.append(scratch, .{ .write = write.ordinal });
            },
            .both => |pair| {
                if ((try joins.getOrPut(scratch, proof)).found_existing) continue;
                try work.appendSlice(scratch, &.{ .{ .proof = pair.left }, .{ .proof = pair.right } });
            },
        },
    };
    return needed;
}
