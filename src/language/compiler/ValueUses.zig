//! Each write carries the lexical inputs at its own entrance. A later
//! read asks for the definition's type, and separately for any surviving
//! presence proof. Neither query needs all the writes in a statement.
const std = @import("std");
const ValueUses = @This();
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const TypeEnv = @import("TypeEnv.zig");
const Proof = @import("Forward.zig").Proof;
const Context = @import("Context.zig");
const symbols = @import("symbols.zig");
const bc = @import("../bytecode.zig");

pub const Demand = union(enum) { value, effects, write: u32 };
pub const Origins = std.AutoHashMapUnmanaged(u32, u32);

/// These are the same sources that create a write during lowering.
pub const Source = union(enum) {
    assignment: struct { body: ?*ast.Stmt = null, proof: ?*Proof = null },
    parameter: *const ast.Parameter,
    argument: struct { expr: *ast.Expr, expected: bc.Type },
    iteration: *const @import("control.zig").IterationInput,
};

const Slot = struct {
    head: ?u32 = null,
    source: Source = .{ .assignment = .{} },
    position: u32 = 0,
    module: u32 = 0,

    pub fn detached(self: Slot) bool {
        return self.source != .assignment or self.source.assignment.body != null;
    }
};

const Edge = struct {
    next: ?u32,
    name: union(enum) { local: struct { declaration: usize, source: u32, narrowed: bool }, global: u32 },
    proof: ?*Proof,
};

const Region = struct {
    ordinal: u32,
    entry: TypeEnv.Map,
    held: bool,
};

allocator: std.mem.Allocator,
/// An initializer can reuse its scanned type only if its evaluation
/// observed neither external bindings nor an omitted type dependency.
deferred: usize = 0,
active: std.ArrayList(Region) = .empty,
origins: Origins = .{},
inputs: std.ArrayList(Slot) = .empty,
edges: std.ArrayList(Edge) = .empty,

pub fn reset(self: *ValueUses) void {
    self.active.clearRetainingCapacity();
    self.origins.clearRetainingCapacity();
    self.inputs.clearRetainingCapacity();
    self.edges.clearRetainingCapacity();
}

pub fn deferError(self: *ValueUses) void {
    self.deferred += 1;
    self.escape(0);
    self.active.clearRetainingCapacity();
}

/// Globals already have stable identities in Forward.inferred. A local
/// slot is private to one lowering, so map only those to their producers.
pub fn locals(ctx: *Context) ?*Origins {
    if (ctx.uses) |scan| return &scan.origins;
    if (ctx.compiler.projection) |p| return &p.origins;
    return null;
}

pub fn origin(ctx: *Context, binding: symbols.Binding) ?u32 {
    if (!binding.local or binding.symbol.index >= ctx.shared_locals) return null;
    return (locals(ctx) orelse return null).get(binding.symbol.index);
}

/// Record the number of completed stores before evaluating the initializer.
/// A nested store to the same global can finish before its enclosing one.
pub fn begin(self: *ValueUses, ctx: *Context, source: Source) !Demand {
    const ordinal: u32 = @intCast(self.inputs.items.len);
    try self.inputs.append(self.allocator, .{
        // IterationInput joins bounds with a use-site span on the stack.
        // Keep that pair as long as the AST pointers in other sources.
        .source = switch (source) {
            .iteration => |input| blk: {
                const saved = try self.allocator.create(@TypeOf(input.*));
                saved.* = input.*;
                break :blk .{ .iteration = saved };
            },
            else => source,
        },
        .position = ctx.compiler.forward.scanning.inferred.count(),
        .module = ctx.compiler.environment.module_index,
    });
    // A parameter's type comes entirely from its defining module.
    if (source != .parameter) try self.active.append(self.allocator, .{
        .ordinal = ordinal,
        .entry = if (ctx.type_env.narrowed.count() == 0) .{} else ctx.type_env.narrowed,
        .held = ctx.type_env.hold(),
    });
    return .{ .write = ordinal };
}

pub fn complete(self: *ValueUses, ctx: *Context, ordinal: u32) !void {
    const last = self.active.getLastOrNull() orelse return;
    if (last.ordinal != ordinal) return;
    _ = self.active.pop();
    if (last.held) try ctx.type_env.release(self.allocator, last.entry);
}

/// A control transfer or a cross-scope name requires the region that
/// introduced its target. Earlier roots already contain that region.
pub fn boundary(ctx: *Context) u32 {
    const uses = ctx.uses orelse return 0;
    return @intCast(uses.inputs.items.len);
}

pub fn escape(self: *ValueUses, first: u32) void {
    for (self.active.items) |item| {
        if (item.ordinal >= first) self.inputs.items[item.ordinal].source = .{ .assignment = .{} };
    }
}

pub fn read(self: *ValueUses, binding: symbols.Binding) !void {
    self.deferred += 1;
    const key = TypeEnv.keyOf(binding);
    const source = if (binding.local) self.origins.get(key.index) orelse return self.escape(0) else 0;
    var i = self.active.items.len;
    while (i != 0) {
        i -= 1;
        const scope = self.active.items[i];
        // Declarations inside a replay get their own local slots.
        if (binding.local and source >= scope.ordinal) break;
        const slot = &self.inputs.items[scope.ordinal];
        if (!slot.detached() or (!binding.local and scope.entry.count() == 0)) continue;
        const head = &slot.head;
        if (head.*) |prior| if (switch (self.edges.items[prior].name) {
            .local => |item| binding.local and item.source == source,
            .global => |index| !binding.local and key.index == index,
        }) continue;
        const entry: TypeEnv = .{ .narrowed = scope.entry };
        const proof = try entry.evidence(self.allocator, key);
        if (!binding.local and proof == null) continue;
        const next: u32 = @intCast(self.edges.items.len);
        try self.edges.append(self.allocator, .{
            .next = head.*,
            .name = if (binding.local) .{ .local = .{ .declaration = binding.declaration, .source = source, .narrowed = proof != null } } else .{ .global = key.index },
            .proof = proof orelse null,
        });
        head.* = next;
    }
}

/// Keep the scanner's working tables for the next statement.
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

    fn prepare(self: *const Graph, ctx: *Context, first: u32, span: bc.Span) !void {
        const memory = ctx.localAllocator();
        const origins = &ctx.compiler.projection.?.origins;
        var cursor: ?u32 = first;
        while (cursor) |index| {
            const edge = self.edges[index];
            cursor = edge.next;
            const key: TypeEnv.Key = switch (edge.name) {
                .global => |id| .{ .index = id, .local = false },
                .local => |local| blk: {
                    const entry = try ctx.locals.getOrPut(memory, local.declaration);
                    if (!entry.found_existing) {
                        const id = try ctx.temporary(.any, span);
                        entry.value_ptr.* = .{ .index = id, .kind = .any };
                        try origins.put(memory, id, local.source);
                    }
                    if (!local.narrowed) continue;
                    break :blk .{ .index = entry.value_ptr.index, .local = true };
                },
            };
            try ctx.type_env.narrowed.put(memory, key, edge.proof);
        }
    }

    pub fn replay(ctx: *Context) anyerror!void {
        const owner = ctx.compiler;
        const p = owner.projection.?;
        const stmt = p.statement;
        const slot = if (stmt.uses) |graph| graph.inputs[p.requested_write] else Slot{};
        if (slot.detached()) {
            owner.environment = &owner.build.environments[slot.module];
            p.before = slot.position;
            p.next_write = p.requested_write;
            if (slot.head) |first| try stmt.uses.?.prepare(ctx, first, stmt.source.span);
        } else ctx.type_env.narrowed = try stmt.incoming.clone(ctx.localAllocator());
        var decls: symbols.Declarations = .{ .compiler = owner, .context = ctx };
        if (slot.source != .assignment) ctx.demand = p.demand();
        p.write_type = switch (slot.source) {
            .assignment => |a| {
                const body = &[_]*ast.Stmt{a.body orelse stmt.source};
                try symbols.collectLocals(owner, ctx, body);
                return @import("statements.zig").compileStatements(owner, ctx, body);
            },
            .parameter => |param| if (param.variadic) .list else try owner.typeOf(param.annotation.?),
            .argument => |arg| blk: {
                try ast_walk.walk(&decls, .{ .expression = arg.expr });
                const actual = try @import("inference.zig").argument(ctx, arg.expr, arg.expected, 0, null);
                break :blk actual.kind;
            },
            .iteration => |input| blk: {
                try ast_walk.walkIterable(&decls, input.iterable);
                break :blk (try input.compile(ctx)).kind;
            },
        };
    }
};
