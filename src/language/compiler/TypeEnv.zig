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
    callback: bool = false,
    _pad: u30 = 0,
};

const Proof = @import("Forward.zig").Proof;
pub const effects: Key = .{ .index = 0, .local = false, .callback = true };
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
/// Private edge tables live only until a join. Reuse their capacity in
/// the same context and arena instead of retaining every branch snapshot.
spare: std.ArrayList(Map) = .empty,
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
    const proof = try self.evidence(context.localAllocator(), keyOf(binding)) orelse return kind;
    if (proof) |pending| {
        if (context.effectsOnly()) return Type.any;
        if (!try pending.resolve(context.compiler)) return kind;
    }
    return kind.unwrap();
}

/// A type expression reads its caller's facts without changing them.
/// Materialize a private view only if it introduces a control-flow fork
/// or a write. A simple type(x) needs exactly one historical lookup.
pub fn borrow(self: TypeEnv) TypeEnv {
    return if (self.source == .history) self else .{ .narrowed = self.narrowed, .source = .shared };
}

/// Retain the entrance to an expression while the indexer discovers its
/// inputs. A nested loan shares the outer one until an actual flow change.
pub fn hold(self: *TypeEnv) bool {
    if (self.source != .owned or self.narrowed.count() == 0) return false;
    self.source = .shared;
    return true;
}

pub fn release(self: *TypeEnv, allocator: std.mem.Allocator, original: Map) !void {
    if (self.source == .shared) self.source = .owned else try self.recycle(allocator, original);
}

pub fn get(self: *const TypeEnv, key: Key) ??*Proof {
    return switch (self.source) {
        .history => |at| at.flow.lookup(key, at.point),
        else => self.narrowed.get(key),
    };
}

pub fn snapshot(self: *TypeEnv, allocator: std.mem.Allocator) !Map {
    var result = self.spare.pop() orelse Map{};
    if (self.source == .history) {
        var keys = self.source.history.flow.history.keyIterator();
        while (keys.next()) |key| if (self.get(key.*)) |proof| try result.put(allocator, key.*, proof);
    } else {
        try result.ensureTotalCapacity(allocator, self.narrowed.count());
        var it = self.narrowed.iterator();
        while (it.next()) |e| result.putAssumeCapacityNoClobber(e.key_ptr.*, e.value_ptr.*);
    }
    return result;
}

pub fn recycle(self: *TypeEnv, allocator: std.mem.Allocator, saved: Map) !void {
    if (saved.capacity() == 0) return;
    var table = saved;
    table.clearRetainingCapacity();
    try self.spare.append(allocator, table);
}

pub fn restore(self: *TypeEnv, allocator: std.mem.Allocator, saved: Map) !void {
    if (self.source == .owned) try self.recycle(allocator, self.narrowed);
    self.narrowed = saved;
    self.source = .owned;
}

fn writable(self: *TypeEnv, allocator: std.mem.Allocator) !void {
    if (self.source != .owned) try self.restore(allocator, try self.snapshot(allocator));
}

pub fn apply(self: *TypeEnv, allocator: std.mem.Allocator, facts: ?*const Facts, when: bool) !void {
    try self.writable(allocator);
    for (Facts.on(facts, when)) |fact| try self.record(allocator, fact.key, fact.proof);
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
    if (supply) try self.record(allocator, key, proof) else _ = self.narrowed.remove(key);
}

// Conditional native effects are common to every global. Store a single
// chain in the flow map and its history. A fresh narrowing starts at the
// current head, so an earlier callback cannot erase a later assignment.
fn depth(head: ?*Proof) usize {
    return if (head) |p| p.origin.effect.depth else 0;
}

fn push(allocator: std.mem.Allocator, head: ?*Proof, condition: *Proof) !*Proof {
    return Proof.create(allocator, .{ .effect = .{ .previous = head, .condition = condition, .depth = depth(head) + 1 } });
}

fn since(allocator: std.mem.Allocator, head: ?*Proof, proof: ?*Proof) !?*Proof {
    const start = head orelse return proof;
    return try Proof.create(allocator, .{ .since = .{ .start = start, .value = proof } });
}

fn record(self: *TypeEnv, allocator: std.mem.Allocator, key: Key, proof: ?*Proof) !void {
    const stored = if (key.local) proof else try since(allocator, self.get(effects) orelse null, proof);
    try self.narrowed.put(allocator, key, stored);
}

fn suffix(allocator: std.mem.Allocator, head: *Proof, stop: ?*Proof) !*Proof {
    if (stop == null) return head;
    return Proof.create(allocator, .{ .range = .{ .head = head, .stop = stop } });
}

fn applyEffects(allocator: std.mem.Allocator, proof: ?*Proof, guards: ?*Proof) !?*Proof {
    const head = guards orelse return proof;
    if (proof) |p| if (p.origin == .since) {
        const start = p.origin.since;
        if (head == start.start) return start.value;
        return try combine(allocator, start.value, try suffix(allocator, head, start.start));
    };
    return try combine(allocator, proof, head);
}

pub fn evidence(self: *const TypeEnv, allocator: std.mem.Allocator, key: Key) !??*Proof {
    const raw = self.get(key) orelse return null;
    if (key.local) return raw;
    return try applyEffects(allocator, raw, self.get(effects) orelse null);
}

pub fn invalidateGlobals(self: *TypeEnv, context: *Context) !void {
    return self.invalidateUnless(context, null);
}

pub fn combine(allocator: std.mem.Allocator, current: ?*Proof, required: *Proof) !*Proof {
    const left = current orelse return required;
    if (left == required) return left;
    return Proof.create(allocator, .{ .both = .{ .left = left, .right = required } });
}

pub fn invalidateUnless(self: *TypeEnv, context: *Context, guard: ?*Proof) !void {
    if (guard == null and self.source == .history) return self.restore(context.localAllocator(), .{});
    try self.writable(context.localAllocator());
    if (self.narrowed.count() == 0) return;
    if (guard) |proof| {
        const allocator = context.localAllocator();
        const node = try push(allocator, self.get(effects) orelse null, proof);
        try self.narrowed.put(allocator, effects, node);
        if (context.entry and context.compiler.forward == .scanning)
            try context.compiler.forward.scanning.updates.put(allocator, effects, {});
        return;
    }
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
    var visitor: InvalidationVisitor = .{ .env = self, .ctx = context, .allocator = context.localAllocator() };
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
    allocator: std.mem.Allocator,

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
                    v.ctx.compiler.environment = &v.ctx.compiler.build.environments[invocation.module];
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

/// Merge only the two branch suffixes. Shared prefixes remain shared even
/// across diamonds, and unchanged bindings require no per-branch records.
fn joinEffects(allocator: std.mem.Allocator, a: ?*Proof, b: ?*Proof) !?*Proof {
    if (a == null) return b;
    if (b == null or a == b) return a;
    var x = a;
    var y = b;
    while (x != y) {
        if (depth(x) >= depth(y)) x = x.?.origin.effect.previous else y = y.?.origin.effect.previous;
    }
    if (x == a) return b;
    if (x == b) return a;
    return try push(allocator, a, try suffix(allocator, b.?, x));
}

pub fn retain(allocator: std.mem.Allocator, result: *Map, other: Map) !void {
    const lhs = result.get(effects) orelse null;
    const rhs = other.get(effects) orelse null;
    const joined = try joinEffects(allocator, lhs, rhs);
    var iterator = result.iterator();
    while (iterator.next()) |item| {
        const key = item.key_ptr.*;
        if (key.callback) continue;
        const next = other.get(key) orelse {
            result.removeByPtr(item.key_ptr);
            continue;
        };
        if (next == item.value_ptr.*) continue;
        const left = if (key.local) item.value_ptr.* else try applyEffects(allocator, item.value_ptr.*, lhs);
        const right = if (key.local) next else try applyEffects(allocator, next, rhs);
        const proof = if (right) |p| try combine(allocator, left, p) else left;
        item.value_ptr.* = if (key.local) proof else try since(allocator, joined, proof);
    }
    if (joined) |p| try result.put(allocator, effects, p);
}

/// The first live edge transfers its table. Intersect subsequent edges
/// immediately, so a chain of alternatives needs only one result map.
pub fn join(self: *TypeEnv, allocator: std.mem.Allocator, result: *?Map) !void {
    try self.writable(allocator);
    if (result.*) |*map| return retain(allocator, map, self.narrowed);
    result.* = self.narrowed;
    self.narrowed = .{};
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
        const proof = try self.evidence(allocator, fact.key) orelse continue;
        items[next] = .{ .key = fact.key, .proof = proof };
        next += 1;
    }
    @memcpy(items[next..][0..after.len], after);
    return Facts.create(allocator, when, items[0 .. next + after.len]);
}
