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

pub const Map = std.AutoHashMapUnmanaged(Key, Type);

pub const Fact = struct { key: Key, kind: Type };

pub const Facts = struct {
    when_true: []const Fact = &.{},
    when_false: []const Fact = &.{},
};

narrowed: Map = .{},

pub fn keyOf(binding: Binding) Key {
    return .{ .index = binding.symbol.index, .local = binding.local };
}

/// Effective type of a readable binding at the current control-flow point.
pub fn typeOf(self: *const TypeEnv, binding: Binding) Type {
    return self.narrowed.get(keyOf(binding)) orelse binding.symbol.kind;
}

pub fn snapshot(self: *const TypeEnv, allocator: std.mem.Allocator) !Map {
    return self.narrowed.clone(allocator);
}

pub fn restore(self: *TypeEnv, saved: Map) void {
    self.narrowed = saved;
}

pub fn apply(self: *TypeEnv, allocator: std.mem.Allocator, facts: []const Fact) !void {
    for (facts) |fact| try self.narrowed.put(allocator, fact.key, fact.kind);
}

/// Declarations (`x: T? := v`) preserve the explicit optional annotation;
/// reassignments (`x = v`) narrow when given a non-optional non-none value
/// and widen back to `T?` otherwise.
pub fn onAssign(self: *TypeEnv, allocator: std.mem.Allocator, binding: Binding, actual: Type, is_declaration: bool) !void {
    if (is_declaration) return;
    const key = keyOf(binding);
    if (!binding.symbol.kind.isOptional()) {
        _ = self.narrowed.remove(key);
        return;
    }
    if (!actual.isOptional() and !actual.is(.none) and !actual.is(.any)) {
        try self.narrowed.put(allocator, key, binding.symbol.kind.unwrap());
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
                    if (v.ctx.resolve(assignment.name, stmt.span)) |binding| {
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
    outer: while (iterator.next()) |entry| {
        for (maps[1..]) |other| {
            const match = other.get(entry.key_ptr.*) orelse continue :outer;
            if (!match.eql(entry.value_ptr.*)) continue :outer;
        }
        try result.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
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
                const binding = context.resolve(candidate.value.name, candidate.span) orelse return .{};
                if (binding.local and candidate.span.start < binding.symbol.available_after) return .{};
                if (!binding.symbol.kind.isOptional()) return .{};
                const items = try alloc.dupe(Fact, &.{.{ .key = keyOf(binding), .kind = binding.symbol.kind.unwrap() }});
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

fn combineFacts(allocator: std.mem.Allocator, a: []const Fact, b: []const Fact, keep_globals_from_a: bool) ![]const Fact {
    var list: std.ArrayList(Fact) = .empty;
    for (a) |fact| if (fact.key.local or keep_globals_from_a) try list.append(allocator, fact);
    for (b) |fact| try list.append(allocator, fact);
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
