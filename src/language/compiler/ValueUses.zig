//! Within a script statement, the type of a write depends on the values
//! used to construct it. A predicate or discarded value affects control
//! flow but contributes no type to the expression that follows it.
const std = @import("std");
const ValueUses = @This();
const Key = @import("TypeEnv.zig").Key;

pub const Demand = union(enum) { value, effects, binding: Key };

const Node = struct {
    inputs: ?u32 = null,
    used: bool = false,
};

allocator: std.mem.Allocator,
nodes: std.AutoHashMapUnmanaged(Key, Node) = .{},
edges: std.ArrayList(struct { key: Key, next: ?u32 }) = .empty,
roots: std.ArrayList(Key) = .empty,
writes: std.ArrayList(Key) = .empty,

pub fn reset(self: *ValueUses) void {
    self.nodes.clearRetainingCapacity();
    self.edges.clearRetainingCapacity();
    self.roots.clearRetainingCapacity();
    self.writes.clearRetainingCapacity();
}

pub fn define(self: *ValueUses, key: Key) !Demand {
    try self.writes.append(self.allocator, key);
    return .{ .binding = key };
}

fn node(self: *ValueUses, key: Key) !*Node {
    const item = try self.nodes.getOrPut(self.allocator, key);
    if (!item.found_existing) item.value_ptr.* = .{};
    return item.value_ptr;
}

fn mark(self: *ValueUses, key: Key) !void {
    const value = try self.node(key);
    if (value.used) return;
    value.used = true;
    try self.roots.append(self.allocator, key);
}

pub fn read(self: *ValueUses, consumer: Demand, key: Key) !void {
    switch (consumer) {
        .effects, .value => {},
        .binding => |destination| {
            const value = try self.node(destination);
            const edge: u32 = @intCast(self.edges.items.len);
            try self.edges.append(self.allocator, .{ .key = key, .next = value.inputs });
            value.inputs = edge;
        },
    }
}

/// A single write has no other definitions to demand. In a larger
/// statement keep the binding graph until all queried outputs are known.
pub fn finish(self: *ValueUses) !?*ValueUses {
    if (self.writes.items.len < 2) return null;
    const frozen = try self.allocator.create(ValueUses);
    frozen.* = self.*;
    self.* = .{ .allocator = self.allocator };
    return frozen;
}

pub fn request(self: *ValueUses, index: u32) !bool {
    try self.mark(.{ .local = false, .index = index });
    if (self.roots.items.len == 0) return false;
    while (self.roots.pop()) |key| {
        var cursor = self.nodes.get(key).?.inputs;
        while (cursor) |i| {
            const edge = self.edges.items[i];
            try self.mark(edge.key);
            cursor = edge.next;
        }
    }
    return true;
}

/// A probe can allocate different temporaries. The execution order of
/// the definitions themselves is lexical, including every expansion.
pub fn demand(self: *const ValueUses, ordinal: usize) Demand {
    const item = self.nodes.get(self.writes.items[ordinal]) orelse return .effects;
    return if (item.used) .value else .effects;
}
