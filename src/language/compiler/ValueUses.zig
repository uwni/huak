//! A read takes its representation from the first definition. Conditional
//! evidence for later narrowing stays on its write and is resolved on use.
const std = @import("std");
const ValueUses = @This();
const TypeEnv = @import("TypeEnv.zig");
const Key = TypeEnv.Key;
const Proof = @import("Forward.zig").Proof;

pub const Demand = union(enum) { value, effects, write: u32 };
const Slot = struct {
    head: ?u32 = null,
    detached: ?*@import("../ast.zig").Stmt = null,
    position: u32 = 0,
    proof: ?*Proof = null,
};

const Edge = struct { source: u32, next: ?u32 };

allocator: std.mem.Allocator,
/// An initializer can reuse its scanned type only if its evaluation
/// observed neither external bindings nor an omitted type dependency.
deferred: usize = 0,
contextual: usize = 0,
types: std.AutoHashMapUnmanaged(Key, u32) = .{},
inputs: std.ArrayList(Slot) = .empty,
edges: std.ArrayList(Edge) = .empty,

pub fn reset(self: *ValueUses) void {
    self.types.clearRetainingCapacity();
    self.inputs.clearRetainingCapacity();
    self.edges.clearRetainingCapacity();
}

pub fn begin(self: *ValueUses) !Demand {
    const ordinal: u32 = @intCast(self.inputs.items.len);
    try self.inputs.append(self.allocator, .{});
    return .{ .write = ordinal };
}

/// Register the type after its initializer. A nested store to the same
/// global can complete before the enclosing assignment.
pub fn establish(self: *ValueUses, key: Key, ordinal: u32) !void {
    try self.types.put(self.allocator, key, ordinal);
}

pub fn read(self: *ValueUses, consumer: Demand, key: Key, env: *const TypeEnv) !void {
    self.deferred += 1;
    if (key.local or env.get(key) != null) self.contextual += 1;
    if (consumer != .write) return;
    const source = self.types.get(key) orelse return;
    const head = &self.inputs.items[consumer.write].head;
    const next: u32 = @intCast(self.edges.items.len);
    try self.edges.append(self.allocator, .{ .source = source, .next = head.* });
    head.* = next;
}

/// Keep the scanner's definition index for the next statement. Only the
/// write slots and their dependencies survive to answer later queries.
pub fn finish(self: *ValueUses) !?*const Graph {
    if (self.inputs.items.len < 2) return null;
    const graph = try self.allocator.create(Graph);
    graph.* = .{ .inputs = self.inputs.items, .edges = self.edges.items };
    self.inputs = .empty;
    self.edges = .empty;
    return graph;
}

pub const Graph = struct {
    inputs: []const Slot,
    edges: []const Edge,

    /// Find the definitions feeding one output. Use a private mask because a
    /// nested inferred body can ask for another output of this very statement.
    pub fn request(self: *const Graph, output: u32, scratch: std.mem.Allocator) ![]const bool {
        const needed = try scratch.alloc(bool, self.inputs.len);
        @memset(needed, false);
        var work: std.ArrayList(u32) = .empty;
        try work.append(scratch, output);
        while (work.pop()) |ordinal| {
            if (needed[ordinal]) continue;
            needed[ordinal] = true;
            var cursor = self.inputs[ordinal].head;
            while (cursor) |index| {
                const edge = self.edges[index];
                try work.append(scratch, edge.source);
                cursor = edge.next;
            }
        }
        return needed;
    }
};
