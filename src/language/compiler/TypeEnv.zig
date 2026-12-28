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

pub const Facts = struct {
    when_true: []const Key = &.{},
    when_false: []const Key = &.{},
};

narrowed: Map = .{},

pub fn keyOf(binding: Binding) Key {
    return .{ .index = binding.symbol.index, .local = binding.local };
}

/// Effective type of a readable binding at the current control-flow point.
pub fn typeOf(self: *const TypeEnv, compiler: *Compiler, binding: Binding) !Type {
    // Narrowing is a non-none proof. Take the actual type (including an
    // interned function signature) from the binding in this compilation.
    const kind = binding.symbol.kind;
    if (!kind.isOptional()) return kind;
    const proof = self.narrowed.get(keyOf(binding)) orelse return kind;
    if (proof) |pending| {
        if (compiler.forward == .scanning) return Type.any;
        if (!try pending.resolve(compiler, kind)) return kind;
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

pub fn apply(self: *TypeEnv, allocator: std.mem.Allocator, facts: []const Key) !void {
    for (facts) |key| try self.narrowed.put(allocator, key, null);
}

pub fn present(actual: Type) bool {
    return !actual.isOptional() and !actual.is(.none) and !actual.is(.any);
}

/// Declarations (`x: T? := v`) preserve the explicit optional annotation;
/// reassignments (`x = v`) narrow when given a non-optional non-none value
/// and widen back to `T?` otherwise.
pub fn onAssign(self: *TypeEnv, compiler: *Compiler, binding: Binding, actual: Type, is_declaration: bool, proof: ?*Proof) !void {
    if (is_declaration) return;
    const allocator = compiler.build.syntax_allocator;
    const key = keyOf(binding);
    if (!binding.mayNarrow(compiler)) {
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
                proof.?.* = .{ .both = .{ .left = left, .right = next.? } };
            } else proof = next;
        }
        try result.put(allocator, item.key_ptr.*, proof);
    }
    return result;
}

pub fn extractFacts(compiler: *Compiler, context: *Context, expression_: *ast.Expr) !Facts {
    const expr = ungroup(expression_);
    const alloc = compiler.build.syntax_allocator;
    switch (expr.value) {
        .unary => |unary| if (unary.op == .logical_not) {
            const inner = try extractFacts(compiler, context, unary.operand);
            return .{ .when_true = inner.when_false, .when_false = inner.when_true };
        },
        .binary => |binary_| switch (binary_.op) {
            .equal, .not_equal => {
                const left = ungroup(binary_.left);
                const right = ungroup(binary_.right);
                const candidate = if (left.value == .name and right.value == .none) left else if (right.value == .name and left.value == .none) right else return .{};
                const binding = try context.resolve(candidate.value.name, candidate.span) orelse return .{};
                if (binding.local and candidate.span.start < binding.symbol.available_after) return .{};
                if (!binding.mayNarrow(compiler)) return .{};
                const items = try alloc.dupe(Key, &.{keyOf(binding)});
                return if (binary_.op == .not_equal) .{ .when_true = items } else .{ .when_false = items };
            },
            .logical_and => {
                const left_facts = try extractFacts(compiler, context, binary_.left);
                const right_facts = try extractFacts(compiler, context, binary_.right);
                return .{ .when_true = try combineFacts(alloc, left_facts.when_true, right_facts.when_true, !exprMayMutateGlobals(binary_.right)) };
            },
            .logical_or => {
                const left_facts = try extractFacts(compiler, context, binary_.left);
                const right_facts = try extractFacts(compiler, context, binary_.right);
                return .{ .when_false = try combineFacts(alloc, left_facts.when_false, right_facts.when_false, !exprMayMutateGlobals(binary_.right)) };
            },
            else => {},
        },
        else => {},
    }
    return .{};
}

fn combineFacts(allocator: std.mem.Allocator, a: []const Key, b: []const Key, keep_globals_from_a: bool) ![]const Key {
    var list: std.ArrayList(Key) = .empty;
    for (a) |key| if (key.local or keep_globals_from_a) try list.append(allocator, key);
    try list.appendSlice(allocator, b);
    return list.items;
}

fn exprMayMutateGlobals(expression_: *const ast.Expr) bool {
    var visitor = struct {
        mutates: bool = false,
        pub fn enter(self: *@This(), node: ast_walk.Node) !bool {
            if (self.mutates) return false;
            switch (node) {
                .expression => |expr| switch (expr.value) {
                    .call, .mixfix_call, .expansion, .block, .conditional => {
                        self.mutates = true;
                        return false;
                    },
                    else => {},
                },
                .statement => {
                    self.mutates = true;
                    return false;
                },
            }
            return true;
        }
    }{};
    ast_walk.walk(&visitor, .{ .expression = @constCast(expression_) }) catch return true;
    return visitor.mutates;
}
