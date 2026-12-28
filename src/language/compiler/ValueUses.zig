//! A read takes its representation from the first definition. Conditional
//! evidence for later narrowing stays on its write and is resolved on use.
const std = @import("std");
const ValueUses = @This();
const TypeEnv = @import("TypeEnv.zig");
const Key = TypeEnv.Key;
const Proof = @import("Forward.zig").Proof;
const Context = @import("Context.zig");
const Binding = @import("symbols.zig").Binding;
const Stmt = @import("../ast.zig").Stmt;

pub const Demand = union(enum) { value, effects, write: u32 };
const Slot = struct {
    head: ?u32 = null,
    detached: ?*Stmt = null,
    position: u32 = 0,
    proof: ?*Proof = null,
    effects: ?*Proof = null,
};

const Edge = struct {
    source: ?u32,
    next: ?u32,
    name: union(enum) { local: usize, global: u32 },
    evidence: ??*Proof,
};

allocator: std.mem.Allocator,
/// An initializer can reuse its scanned type only if its evaluation
/// observed neither external bindings nor an omitted type dependency.
deferred: usize = 0,
active: ?u32 = null,
incoming: TypeEnv.Map = .{},
types: std.AutoHashMapUnmanaged(Key, u32) = .{},
inputs: std.ArrayList(Slot) = .empty,
edges: std.ArrayList(Edge) = .empty,

pub fn reset(self: *ValueUses) void {
    self.types.clearRetainingCapacity();
    self.inputs.clearRetainingCapacity();
    self.edges.clearRetainingCapacity();
}

pub fn begin(self: *ValueUses) !Demand {
    // A nested write needs its enclosing control flow for replay.
    self.active = null;
    const ordinal: u32 = @intCast(self.inputs.items.len);
    try self.inputs.append(self.allocator, .{});
    return .{ .write = ordinal };
}

/// Register the type after its initializer. A nested store to the same
/// global can complete before the enclosing assignment.
pub fn establish(self: *ValueUses, key: Key, ordinal: u32) !void {
    try self.types.put(self.allocator, key, ordinal);
}

/// Keep only the entrance facts for bindings actually read. Replaying
/// the RHS will apply its own branches and invalidations in source order.
pub fn open(self: *ValueUses, ctx: *Context, ordinal: u32) ?TypeEnv.Map {
    if (ctx.loops.items.len != 0 or ctx.expansion != null or ctx.insertion != null) return null;
    self.active = ordinal;
    self.incoming = if (ctx.type_env.narrowed.count() == 0) .{} else ctx.type_env.narrowed;
    return ctx.type_env.hold();
}

pub fn close(self: *ValueUses, ctx: *Context, ordinal: u32, source: *Stmt, held: ?TypeEnv.Map) !void {
    if (self.active == ordinal) {
        const slot = &self.inputs.items[ordinal];
        slot.detached = source;
        slot.position = ctx.compiler.forward.scanning.inferred.count();
        slot.effects = self.incoming.get(TypeEnv.effects) orelse null;
        self.active = null;
    }
    try ctx.type_env.release(self.allocator, held);
}

pub fn read(self: *ValueUses, consumer: Demand, binding: Binding) !void {
    self.deferred += 1;
    const ordinal = if (consumer == .write) consumer.write else self.active orelse return;
    const key = TypeEnv.keyOf(binding);
    const source = if (consumer == .write) self.types.get(key) else null;
    const evidence = if (self.active == ordinal) self.incoming.get(key) else null;
    if (source == null and evidence == null and !binding.local) return;
    const head = &self.inputs.items[ordinal].head;
    const next: u32 = @intCast(self.edges.items.len);
    try self.edges.append(self.allocator, .{
        .source = source,
        .next = head.*,
        .name = if (binding.local) .{ .local = binding.declaration } else .{ .global = key.index },
        .evidence = evidence,
    });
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

    /// Give referenced locals a private dense prefix before allocating
    /// temporaries. Only an actual type read asks for the defining write.
    pub fn prepare(self: *const Graph, ctx: *Context, ordinal: u32) !void {
        const slot = self.inputs[ordinal];
        const memory = ctx.localAllocator();
        const origins = &ctx.compiler.projection.?.origins;
        const facts = &ctx.type_env.narrowed;
        if (slot.effects) |head| try facts.put(memory, TypeEnv.effects, head);
        var cursor = slot.head;
        while (cursor) |index| {
            const edge = self.edges[index];
            cursor = edge.next;
            const key: Key = switch (edge.name) {
                .global => |id| .{ .index = id, .local = false },
                .local => |decl| blk: {
                    const entry = try ctx.locals.getOrPut(memory, decl);
                    if (!entry.found_existing) {
                        const id = try ctx.temporary(.any, slot.detached.?.span);
                        entry.value_ptr.* = .{ .index = id, .kind = .any };
                        try origins.append(memory, null);
                    }
                    const id = entry.value_ptr.index;
                    if (edge.source) |source| origins.items[id] = source;
                    break :blk .{ .index = id, .local = true };
                },
            };
            if (edge.evidence) |proof| try facts.put(memory, key, proof);
        }
        ctx.shared_locals = origins.items.len;
    }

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
                if (edge.source) |source| try work.append(scratch, source);
                cursor = edge.next;
            }
        }
        return needed;
    }
};
