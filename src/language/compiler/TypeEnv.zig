//! Flow-sensitive type environment for optional narrowing within a compiled body.
//! Local bindings stay narrowed across calls (Huak has no mutable closures);
//! global narrowings are invalidated on calls/imports, and loop-modified bindings
//! are cleared before entering a loop.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const symbols = @import("symbols.zig");
const Binding = symbols.Binding;
const calls = @import("calls.zig");
const blocks = @import("blocks.zig");
const modules = @import("modules.zig");
const Context = @import("Context.zig");
const ungroup = ast.ungroup;

const TypeEnv = @This();

pub const Key = packed struct(u64) {
    index: u32,
    local: bool,
    _pad: u31 = 0,
};

const Proof = @import("Forward.zig").Proof;
/// Missing keys carry no narrowing. A present key either has an established
/// proof (null), or a deferred proof from a forward type query.
pub const Map = std.AutoHashMapUnmanaged(Key, ?*Proof);

/// A comparison proves presence on one boolean edge. Proofs on that
/// edge can subsequently be replaced or invalidated like any other fact.
pub const Facts = struct {
    const Item = struct { key: Key, proof: ?*Proof = null };

    when: bool,
    items: []const Item,

    fn create(allocator: std.mem.Allocator, when: bool, items: []const Item) !?*const Facts {
        if (items.len == 0) return null;
        const facts = try allocator.create(Facts);
        facts.* = .{ .when = when, .items = items };
        return facts;
    }

    fn on(facts: ?*const Facts, when: bool) []const Item {
        const f = facts orelse return &.{};
        return if (f.when == when) f.items else &.{};
    }

    pub fn invert(self: *const Facts, allocator: std.mem.Allocator) !?*const Facts {
        return create(allocator, !self.when, self.items);
    }
};

narrowed: Map = .{},
source: union(enum) {
    owned,
    shared,
    history: struct { flow: *const @import("Forward.zig"), point: usize },
} = .owned,

pub fn keyOf(binding: Binding) Key {
    return .{ .index = binding.symbol.index, .local = binding.local };
}

/// Effective type of a readable binding at the current control-flow point.
pub fn typeOf(self: *const TypeEnv, context: *const Context, binding: Binding) !Type {
    // Narrowing is a non-none proof. Take the actual type (including an
    // interned function signature) from the binding in this compilation.
    const kind = binding.symbol.kind;
    if (!kind.isOptional()) return kind;
    const proof = self.get(keyOf(binding)) orelse return kind;
    if (proof) |pending| {
        if (context.effectsOnly()) return Type.any;
        if (!try pending.resolve(context.compiler, kind)) return kind;
    }
    return kind.unwrap();
}

/// A type expression reads its caller's facts without changing them.
/// Materialize a private view only if it introduces a control-flow fork
/// or a write. A simple type(x) needs exactly one historical lookup.
pub fn borrow(self: TypeEnv) TypeEnv {
    return if (self.source == .owned) .{ .narrowed = self.narrowed, .source = .shared } else self;
}

fn get(self: *const TypeEnv, key: Key) ??*Proof {
    return switch (self.source) {
        .history => |at| at.flow.lookup(key, at.point),
        else => self.narrowed.get(key),
    };
}

pub fn snapshot(self: *const TypeEnv, allocator: std.mem.Allocator) !Map {
    if (self.source != .history) return self.narrowed.clone(allocator);
    var result: Map = .{};
    var keys = self.source.history.flow.history.keyIterator();
    while (keys.next()) |key| if (self.get(key.*)) |proof| try result.put(allocator, key.*, proof);
    return result;
}

fn writable(self: *TypeEnv, allocator: std.mem.Allocator) !void {
    if (self.source != .owned) self.restore(try self.snapshot(allocator));
}

pub fn restore(self: *TypeEnv, saved: Map) void {
    self.* = .{ .narrowed = saved };
}

pub fn apply(self: *TypeEnv, allocator: std.mem.Allocator, facts: ?*const Facts, when: bool) !void {
    try self.writable(allocator);
    for (Facts.on(facts, when)) |fact| try self.narrowed.put(allocator, fact.key, fact.proof);
}

pub fn present(actual: Type) bool {
    return !actual.isOptional() and !actual.is(.none) and !actual.is(.any);
}

/// Declarations (`x: T? := v`) preserve the explicit optional annotation;
/// reassignments (`x = v`) narrow when given a non-optional non-none value
/// and widen back to `T?` otherwise.
pub fn onAssign(self: *TypeEnv, context: *Context, binding: Binding, actual: Type, may_narrow: bool, proof: ?*Proof) !void {
    const allocator = context.localAllocator();
    const key = keyOf(binding);
    const supply = may_narrow and (present(actual) or (proof != null and !actual.is(.none)));
    if (!supply and self.get(key) == null) return;
    try self.writable(allocator);
    if (supply) try self.narrowed.put(allocator, key, proof) else _ = self.narrowed.remove(key);
}

pub fn invalidateGlobals(self: *TypeEnv, context: *Context) !void {
    if (self.source == .history) return self.restore(.{});
    try self.writable(context.localAllocator());
    if (self.narrowed.count() == 0) return;
    var iterator = self.narrowed.iterator();
    while (iterator.next()) |entry| {
        if (entry.key_ptr.local) continue;
        if (context.entry and context.compiler.forward == .scanning)
            try context.compiler.forward.scanning.updates.put(context.localAllocator(), entry.key_ptr.*, {});
        self.narrowed.removeByPtr(entry.key_ptr);
    }
}

const Repeated = union(enum) {
    loop: struct { condition: ?*ast.Expr = null, body: []const *ast.Stmt },
    comprehension: struct { clauses: []const ast.ComprehensionClause, element: *ast.Expr },
};

/// Compute kills on the back edge, leaving diagnostics to source-order
/// lowering. No operation here is allowed to resolve a pending type.
pub fn invalidateRepeated(self: *TypeEnv, context: *Context, repeated: Repeated) !void {
    try self.writable(context.localAllocator());
    if (self.narrowed.count() == 0) return;
    var ignored: ?@import("../source.zig").Diagnostic = null;
    const previous = context.compiler.diagnostic;
    context.compiler.diagnostic = &ignored;
    defer context.compiler.diagnostic = previous;
    var visitor: InvalidationVisitor = .{ .env = self, .ctx = context };
    switch (repeated) {
        .loop => |loop| {
            if (loop.condition) |test_| try ast_walk.walk(&visitor, .{ .expression = test_ });
            try ast_walk.walkStatements(&visitor, loop.body);
        },
        .comprehension => |comp| {
            try ast_walk.walkComprehensionClauses(&visitor, comp.clauses);
            try ast_walk.walk(&visitor, .{ .expression = comp.element });
        },
    }
}

const InvalidationVisitor = struct {
    env: *TypeEnv,
    ctx: *Context,

    pub fn enter(v: *@This(), node: ast_walk.Node) !bool {
        if (v.env.narrowed.count() == 0) return false;
        return v.visit(node) catch |err| {
            if (err != error.LanguageError) return err;
            // An unresolved callee can still mutate globals. Visit its
            // arguments for assignments to enclosing locals as usual.
            try v.env.invalidateGlobals(v.ctx);
            return true;
        };
    }

    fn visit(v: *@This(), node: ast_walk.Node) anyerror!bool {
        switch (node) {
            .statement => |stmt| switch (stmt.value) {
                .imported => if (modules.importInitializer(v.ctx.compiler, stmt.span) != null) try v.env.invalidateGlobals(v.ctx),
                .function, .structure, .expand_block => return false,
                .insertion => if (v.ctx.insertion) |insertion| {
                    const previous = insertion.enter(v.ctx);
                    defer previous.restore(v.ctx);
                    try ast_walk.walkStatements(v, insertion.body);
                },
                .assignment => |assignment| if (!assignment.declaration) {
                    if (v.ctx.lookup(assignment.name, stmt.span)) |binding| {
                        _ = v.env.narrowed.remove(keyOf(binding));
                    }
                },
                else => {},
            },
            .expression => |expr| switch (expr.value) {
                .call => |call| if (try calls.invalidatesGlobals(v.ctx, call, expr.span)) try v.env.invalidateGlobals(v.ctx),
                .mixfix_call => {
                    try ast_walk.walk(v, .{ .expression = try @import("expressions.zig").rebind(v.ctx.compiler, expr) });
                    return false;
                },
                .expansion => |invocation| {
                    for (invocation.args) |arg| try ast_walk.walk(v, .{ .expression = arg });
                    const state = blocks.Scope.save(v.ctx);
                    defer state.restore(v.ctx);
                    v.ctx.locals = .{};
                    v.ctx.compiler.environment = v.ctx.compiler.build.environments[invocation.module];
                    if (v.ctx.compiler.expression_depth >= ast.max_depth) return false;
                    v.ctx.compiler.expression_depth += 1;
                    defer v.ctx.compiler.expression_depth -= 1;
                    var expansion: blocks.Expansion = undefined;
                    expansion.open(v.ctx, state, invocation, expr.span);
                    try ast_walk.walkStatements(v, invocation.definition.value.expand_block.body);
                    return false;
                },
                else => {},
            },
        }
        return true;
    }
};

pub fn retain(allocator: std.mem.Allocator, result: *Map, other: Map) !void {
    var iterator = result.iterator();
    while (iterator.next()) |item| {
        const next = other.get(item.key_ptr.*) orelse {
            result.removeByPtr(item.key_ptr);
            continue;
        };
        const proof = item.value_ptr.*;
        if (next == null or next == proof) continue;
        if (proof) |left| {
            const both = try allocator.create(Proof);
            both.* = .{ .origin = .{ .both = .{ .left = left, .right = next.? } } };
            item.value_ptr.* = both;
        } else item.value_ptr.* = next;
    }
}

pub fn intersect(allocator: std.mem.Allocator, maps: []const Map) !Map {
    if (maps.len == 0) return .{};
    // The caller supplies private snapshots of all surviving edges.
    var result = maps[0];
    for (maps[1..]) |other| try retain(allocator, &result, other);
    return result;
}

pub fn comparison(context: *Context, op: bc.Op, left_: *ast.Expr, right_: *ast.Expr) !?*const Facts {
    if (op != .equal and op != .not_equal) return null;
    const left = ungroup(left_);
    const right = ungroup(right_);
    const name = if (left.value == .name and right.value == .none) left else if (right.value == .name and left.value == .none) right else return null;
    // The guard names a binding even when its static type is not yet
    // needed. typeOf interprets the evidence against the actual type.
    const binding = context.lookup(name.value.name, name.span) orelse return null;
    const alloc = context.localAllocator();
    const items = try alloc.dupe(Facts.Item, &.{.{ .key = keyOf(binding) }});
    return Facts.create(alloc, op == .not_equal, items);
}

/// In 'a and b' the true edge passed through b. In 'a or b' the false
/// edge did. Preserve only the evidence still present after evaluating b,
/// followed by any new evidence from its result.
pub fn afterRight(self: *const TypeEnv, allocator: std.mem.Allocator, left: ?*const Facts, right: ?*const Facts, when: bool) !?*const Facts {
    const before = Facts.on(left, when);
    const after = Facts.on(right, when);
    if (before.len == 0) return if (after.len == 0) null else right;
    const items = try allocator.alloc(Facts.Item, before.len + after.len);
    var next: usize = 0;
    for (before) |fact| {
        const proof = self.narrowed.get(fact.key) orelse continue;
        items[next] = .{ .key = fact.key, .proof = proof };
        next += 1;
    }
    @memcpy(items[next..][0..after.len], after);
    return Facts.create(allocator, when, items[0 .. next + after.len]);
}
