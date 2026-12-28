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
const Compiler = @import("Compiler.zig");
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

pub fn keyOf(binding: Binding) Key {
    return .{ .index = binding.symbol.index, .local = binding.local };
}

/// Effective type of a readable binding at the current control-flow point.
pub fn typeOf(self: *const TypeEnv, context: *const Context, binding: Binding) !Type {
    // Narrowing is a non-none proof. Take the actual type (including an
    // interned function signature) from the binding in this compilation.
    const kind = binding.symbol.kind;
    if (!kind.isOptional()) return kind;
    const proof = self.narrowed.get(keyOf(binding)) orelse return kind;
    if (proof) |pending| {
        if (context.effectsOnly()) return Type.any;
        if (!try pending.resolve(context.compiler, kind)) return kind;
    }
    return kind.unwrap();
}

pub fn snapshot(self: *const TypeEnv, allocator: std.mem.Allocator) !Map {
    return self.narrowed.clone(allocator);
}

/// Only globals keep their identity across separately lowered contexts.
pub fn globals(self: *const TypeEnv, allocator: std.mem.Allocator) !Map {
    var result: Map = .{};
    var iterator = self.narrowed.iterator();
    while (iterator.next()) |item| {
        if (!item.key_ptr.local) try result.put(allocator, item.key_ptr.*, item.value_ptr.*);
    }
    return result;
}

pub fn restore(self: *TypeEnv, saved: Map) void {
    self.narrowed = saved;
}

pub fn apply(self: *TypeEnv, allocator: std.mem.Allocator, facts: ?*const Facts, when: bool) !void {
    for (Facts.on(facts, when)) |fact| try self.narrowed.put(allocator, fact.key, fact.proof);
}

pub fn present(actual: Type) bool {
    return !actual.isOptional() and !actual.is(.none) and !actual.is(.any);
}

/// Declarations (`x: T? := v`) preserve the explicit optional annotation;
/// reassignments (`x = v`) narrow when given a non-optional non-none value
/// and widen back to `T?` otherwise.
pub fn onAssign(self: *TypeEnv, context: *Context, binding: Binding, actual: Type, is_declaration: bool, proof: ?*Proof) !void {
    const allocator = context.localAllocator();
    const key = keyOf(binding);
    if (is_declaration or !binding.mayNarrow(context.compiler)) {
        _ = self.narrowed.remove(key);
        return;
    }
    if (present(actual)) {
        try self.narrowed.put(allocator, key, null);
    } else if (proof != null and !actual.is(.none)) {
        try self.narrowed.put(allocator, key, proof);
    } else {
        _ = self.narrowed.remove(key);
    }
}

pub fn invalidateGlobals(self: *TypeEnv) void {
    if (self.narrowed.count() == 0) return;
    var iterator = self.narrowed.iterator();
    while (iterator.next()) |entry| {
        if (!entry.key_ptr.local) self.narrowed.removeByPtr(entry.key_ptr);
    }
}

/// Drop narrowings for bindings assigned inside a loop body (and globals if the
/// body performs calls) so loop back-edges cannot observe stale narrowings.
pub fn invalidateLoop(self: *TypeEnv, context: *Context, body: []const *ast.Stmt) !void {
    if (self.narrowed.count() == 0) return;
    var visitor: InvalidationVisitor = .{ .env = self, .ctx = context };
    try ast_walk.walkStatements(&visitor, body);
}

/// Drop narrowings for bindings mutated by the remaining clauses or element
/// expression of a list comprehension loop.
pub fn invalidateComprehensionBody(self: *TypeEnv, context: *Context, clauses: []const ast.ComprehensionClause, element: *ast.Expr) !void {
    if (self.narrowed.count() == 0) return;
    var visitor: InvalidationVisitor = .{ .env = self, .ctx = context };
    try ast_walk.walkComprehensionClauses(&visitor, clauses);
    try ast_walk.walk(&visitor, .{ .expression = element });
}

const InvalidationVisitor = struct {
    env: *TypeEnv,
    ctx: *Context,

    pub fn enter(v: *@This(), node: ast_walk.Node) !bool {
        switch (node) {
            .statement => |stmt| switch (stmt.value) {
                .assignment => |assignment| if (!assignment.declaration) {
                    if (v.ctx.lookup(assignment.name, stmt.span)) |binding| {
                        _ = v.env.narrowed.remove(keyOf(binding));
                    }
                },
                else => {},
            },
            .expression => |expr| switch (expr.value) {
                .call, .mixfix_call, .expansion => v.env.invalidateGlobals(),
                else => {},
            },
        }
        return true;
    }
};

pub fn intersect(allocator: std.mem.Allocator, maps: []const Map) !Map {
    var result: Map = .{};
    if (maps.len == 0) return result;
    var iterator = maps[0].iterator();
    outer: while (iterator.next()) |item| {
        var proof = item.value_ptr.*;
        for (maps[1..]) |other| {
            const next = other.get(item.key_ptr.*) orelse continue :outer;
            if (next == null or next == proof) continue;
            if (proof) |left| {
                proof = try allocator.create(Proof);
                proof.?.* = .{ .origin = .{ .both = .{ .left = left, .right = next.? } } };
            } else proof = next;
        }
        try result.put(allocator, item.key_ptr.*, proof);
    }
    return result;
}

pub fn comparison(compiler: *Compiler, context: *Context, op: bc.Op, left_: *ast.Expr, right_: *ast.Expr) !?*const Facts {
    if (op != .equal and op != .not_equal) return null;
    const left = ungroup(left_);
    const right = ungroup(right_);
    const name = if (left.value == .name and right.value == .none) left else if (right.value == .name and left.value == .none) right else return null;
    const binding = try context.resolve(name.value.name, name.span) orelse return null;
    if (!binding.mayNarrow(compiler)) return null;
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
