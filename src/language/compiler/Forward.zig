//! A declaration can depend on the script state before a later statement.
//! Index writes by their owning script statement. Type that statement in
//! the real compiler, so bindings, expansions, loops and signatures use the
//! same lexical and type identities as ordinary lowering.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const Type = @import("../bytecode.zig").Type;
const TypeEnv = @import("TypeEnv.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const symbols = @import("symbols.zig");
const statements = @import("statements.zig");
const ValueUses = @import("ValueUses.zig");
const Forward = @This();

pub const State = union(enum) { idle, scanning: *Forward, active: *Forward };

owner: *Compiler,
entry: Context,
next: usize = 0,
inferred: std.AutoHashMapUnmanaged(u32, *Statement) = .{},
current: ?*Statement = null,
source: *ast.Stmt = undefined,
prior: TypeEnv.Map = .{},
reads: TypeEnv.Map = .{},
updates: std.AutoHashMapUnmanaged(TypeEnv.Key, void) = .{},
invalidated: bool = false,
uses: ValueUses,

pub const Pending = struct {
    after: usize,
    dependency: symbols.Dependency,
};

/// A probe is an entry body. All of its locals, nested expansion frames
/// and first writes are private. Resolved results use the owner's types.
pub const Statement = struct {
    source: *ast.Stmt,
    incoming: TypeEnv.Map,
    state: enum { pending, resolving, complete } = .pending,
    definitions: std.AutoHashMapUnmanaged(u32, Type) = .{},
    outgoing: TypeEnv = .{},
    waiting: ?symbols.Dependency = null,
    availability: symbols.Availability = .{},
    uses: ?*ValueUses = null,

    fn resolve(self: *Statement, owner: *Compiler, index: u32) anyerror!void {
        if (self.state == .resolving) return owner.fail(self.source.span, "cyclic type dependency in assignment", .{});
        const additional = if (self.uses) |uses| try uses.request(index) else false;
        if (self.state == .complete) {
            if (!additional) {
                const dep = self.waiting orelse return;
                if (!dep.ready(owner)) return;
            }
            self.definitions.clearRetainingCapacity();
        }
        self.state = .resolving;
        const caller = owner.enterDeclaration(owner.declaration_point orelse self.source.span.start);
        defer caller.restore(owner);
        var inference: symbols.Inference = .{};
        inference.begin(owner);
        defer inference.end(owner, .independent);
        var context = Context.init(owner, true, false, .unit);
        context.type_only = true;
        context.probe = self;
        context.type_env.restore(try self.incoming.clone(owner.build.syntax_allocator));
        const body = &[_]*ast.Stmt{self.source};
        try symbols.collectLocals(owner, &context, body);
        try statements.compileStatements(owner, &context, body);
        self.outgoing = context.type_env;
        self.waiting = inference.waiting;
        self.availability = inference.availability;
        self.state = .complete;
    }

    fn definition(self: *Statement, owner: *Compiler, index: u32, mandatory: bool) anyerror!Type {
        try self.resolve(owner, index);
        if (self.waiting) |dep| {
            if (mandatory) return dep.unknown(owner);
            dep.observe(owner);
        }
        try self.availability.reuse(owner);
        return self.definitions.get(index) orelse return owner.fail(self.source.span, "unresolved assignment", .{});
    }
};

/// Every surviving path must establish presence. A deferred proof names
/// the binding at the exit of its statement, independent of its syntax.
pub const Proof = union(enum) {
    write: struct { statement: *Statement, index: u32 },
    both: struct { left: *Proof, right: *Proof },
    known: bool,

    pub fn resolve(self: *Proof, owner: *Compiler, target: Type) anyerror!bool {
        const present = switch (self.*) {
            .known => |ok| return ok,
            .write => |write| blk: {
                try write.statement.resolve(owner, write.index);
                if (write.statement.waiting) |dep| return dep.unknown(owner);
                const binding: symbols.Binding = .{ .local = false, .symbol = .{ .kind = target, .index = write.index } };
                break :blk TypeEnv.present(try write.statement.outgoing.typeOf(owner, binding));
            },
            .both => |pair| try pair.left.resolve(owner, target) and try pair.right.resolve(owner, target),
        };
        self.* = .{ .known = present };
        return present;
    }
};

/// During local collection, record the earliest point at which a script
/// could add a flow fact or infer a global. Plain chains of annotations
/// have no such point and use the ordinary declaration resolver directly.
pub fn observe(compiler: *Compiler, node: ast_walk.Node) void {
    const position = switch (node) {
        .statement => |stmt| switch (stmt.value) {
            .assignment => |a| if (!a.declaration or a.annotation == null) stmt.span.start else return,
            .exported => |e| if (e.value != null and e.annotation == null) stmt.span.start else return,
            .while_loop => stmt.span.start,
            else => return,
        },
        .expression => |expr| if (expr.value == .expansion) expr.span.start else return,
    };
    compiler.first_flow = @min(compiler.first_flow, position);
}

/// The indexer borrows the module's declarations. Its entry context has a
/// private flow environment and never publishes types, exports or code.
fn start(owner: *Compiler) !*Forward {
    const scratch = owner.build.syntax_allocator;
    const flow = try scratch.create(Forward);
    flow.* = .{ .owner = owner, .entry = undefined, .uses = .{ .allocator = scratch } };
    owner.forward = .{ .active = flow };
    return flow;
}

fn ensure(owner: *Compiler) !*Forward {
    return switch (owner.forward) {
        .idle => try start(owner),
        .active => |flow| flow,
        .scanning => unreachable,
    };
}

/// A statement needs only incoming facts for globals it actually uses.
/// Preserve the preceding state separately until all branches have joined.
pub fn use(self: *Forward, binding: symbols.Binding) !void {
    const key = TypeEnv.keyOf(binding);
    const scratch = self.owner.build.syntax_allocator;
    try self.updates.put(scratch, key, {});
    if (self.prior.get(key)) |proof| try self.reads.put(scratch, key, proof);
}

fn advance(self: *Forward, point: usize) anyerror!void {
    const owner = self.owner;
    const scratch = owner.build.syntax_allocator;
    const script = owner.owner.unit.script.statements;
    const caller = owner.enterDeclaration(point);
    defer caller.restore(owner);
    owner.forward = .{ .scanning = self };
    defer owner.forward = .{ .active = self };
    if (self.next == 0) {
        self.entry = try symbols.entryContext(owner);
        self.entry.uses = &self.uses;
    }
    while (self.next < script.len and script[self.next].span.start < point) {
        self.source = script[self.next];
        self.next += 1;
        self.current = null;
        self.uses.reset();
        self.invalidated = false;
        self.updates.clearRetainingCapacity();
        self.reads.clearRetainingCapacity();
        try statements.compileStatements(owner, &self.entry, &.{self.source});
        if (self.current) |stmt| {
            stmt.uses = try self.uses.finish();
            stmt.incoming = self.reads;
            self.reads = .{};
        }
        if (self.invalidated) {
            self.prior = try self.entry.type_env.globals(scratch);
        } else {
            var changes = self.updates.keyIterator();
            while (changes.next()) |key| {
                if (self.entry.type_env.narrowed.get(key.*)) |proof|
                    try self.prior.put(scratch, key.*, proof)
                else
                    _ = self.prior.remove(key.*);
            }
        }
    }
}

pub fn before(owner: *Compiler, pending: *symbols.GlobalAnnotation) anyerror!Context {
    const flow = try ensure(owner);
    if (pending.scope == null) try flow.advance(pending.start);
    var context = Context.init(owner, true, false, .unit);
    context.type_env.restore(pending.scope orelse try flow.entry.type_env.globals(owner.build.syntax_allocator));
    return context;
}

pub fn remember(self: *Forward, binding: symbols.Binding, initial: bool, actual: Type) !?*Proof {
    if (!initial and (TypeEnv.present(actual) or actual.is(.none))) return null;
    const scratch = self.owner.build.syntax_allocator;
    if (self.current == null) {
        const item = try scratch.create(Statement);
        item.* = .{ .source = self.source, .incoming = .{} };
        self.current = item;
    }
    if (initial) {
        try self.inferred.put(scratch, binding.symbol.index, self.current.?);
        return null;
    }
    const proof = try scratch.create(Proof);
    proof.* = .{ .write = .{ .statement = self.current.?, .index = binding.symbol.index } };
    return proof;
}

pub fn availableAfter(self: *Forward, index: u32) usize {
    const init = self.inferred.get(index) orelse return std.math.maxInt(usize);
    return init.source.span.end;
}

pub fn inferredBefore(self: *Forward, ref: symbols.Dependency, point: usize, mandatory: bool) anyerror!?Type {
    const init = self.inferred.get(ref.index) orelse return null;
    if (init.source.span.end > point) return null;
    if (self.owner.dependency) |scope| try scope.availability.record(self.owner.build.syntax_allocator, ref, init.source.span.end, mandatory);
    return try init.definition(self.owner, ref.index, mandatory);
}

pub fn revisit(owner: *Compiler, pending: Pending, index: u32, mandatory: bool) anyerror!Type {
    const flow = try ensure(owner);
    try flow.advance(pending.after);
    const init = flow.inferred.get(index) orelse return pending.dependency.unknown(owner);
    const kind = try init.definition(owner, index, mandatory);
    if (init.waiting) |dep| {
        owner.unfinished.getPtr(index).?.dependency = dep;
    } else if (owner.declaration_point == null) {
        // A future query can use the result before real lowering reaches
        // its final dependency. Keep the original constraint until then.
        const caller = owner.enter(owner.owner);
        defer owner.environment = caller;
        symbols.setGlobalType(owner, owner.global_names.items[index - owner.global_base], kind);
        _ = owner.unfinished.remove(index);
    }
    return kind;
}

pub fn finish(owner: *Compiler) !void {
    if (owner.unfinished.count() == 0) return;
    for (0..owner.global_names.items.len) |i| {
        const index = owner.global_base + @as(u32, @intCast(i));
        const pending = owner.unfinished.get(index) orelse continue;
        _ = try revisit(owner, pending, index, true);
    }
}
