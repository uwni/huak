//! A header can request the type of a later script declaration. Advance an
//! isolated, type-only entry context to that declaration, keeping only the
//! flow facts needed to resolve annotations in the actual module.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const Type = @import("../bytecode.zig").Type;
const TypeEnv = @import("TypeEnv.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const declarations = @import("declarations.zig");
const lowering = @import("lowering.zig");
const symbols = @import("symbols.zig");
const statements = @import("statements.zig");
const Forward = @This();

pub const State = union(enum) { idle, scanning: *Forward, active: *Forward };

owner: *Compiler,
build: lowering.Build,
compiler: Compiler,
entry: Context,
next: usize = 0,
inferred: std.AutoHashMapUnmanaged(u32, *Write) = .{},
locals: std.AutoHashMapUnmanaged(usize, *Write) = .{},

/// Accumulate only the lexical bindings used by a pending expression.
/// A nested expression owns its declarations. Its enclosing writes only
/// need facts about names defined before their own source ranges.
pub const Capture = struct {
    parent: ?*Capture,
    position: usize,
    inputs: Inputs = .{},

    const Inputs = std.AutoHashMapUnmanaged(TypeEnv.Key, struct {
        declaration: usize,
        kind: Type,
        source: ?*Write,
        narrowing: ??*Proof,
    });

    pub fn bind(self: *Capture, context: *Context, binding: symbols.Binding) !void {
        const key = TypeEnv.keyOf(binding);
        const fact = context.type_env.narrowed.get(key);
        if (!binding.local and fact == null) return;
        const flow = context.compiler.forward.scanning;
        var current: ?*Capture = self;
        while (current) |scope| : (current = scope.parent) {
            if (binding.local and binding.declaration >= scope.position) continue;
            const slot = try scope.inputs.getOrPut(flow.build.syntax_allocator, key);
            if (!slot.found_existing) slot.value_ptr.* = .{
                .declaration = binding.declaration,
                .kind = binding.symbol.kind,
                .source = if (binding.local) flow.locals.get(binding.declaration) else null,
                .narrowing = fact,
            };
        }
    }
};

/// The query may reach a second, independent forward declaration. Keep
/// the defining expression and scope, never a provisional type or a
/// function signature index from the isolated compilation.
const Write = struct {
    value: *ast.Expr,
    annotation: ?ast.Annotation,
    after: usize,
    inputs: Capture.Inputs,
    state: union(enum) { pending, resolving, resolved: Type } = .pending,

    fn resolve(self: *Write, owner: *Compiler, expected: ?Type) anyerror!Type {
        switch (self.state) {
            .pending => self.state = .resolving,
            .resolving => return owner.fail(self.value.span, "cyclic type dependency in assignment", .{}),
            .resolved => |kind| return kind,
        }
        const caller = owner.enterDeclaration(self.value.span.start);
        defer caller.restore(owner);
        const scratch = owner.build.syntax_allocator;
        var context = Context.init(owner, true, false, .unit);
        var inputs = self.inputs.iterator();
        while (inputs.next()) |item| {
            var key = item.key_ptr.*;
            const input = item.value_ptr;
            if (key.local) {
                const kind = if (input.source) |write| try write.resolve(owner, null) else input.kind;
                key.index = try context.temporary(kind, self.value.span);
                try context.locals.put(scratch, input.declaration, .{ .kind = kind, .index = key.index });
            }
            if (input.narrowing) |proof| try context.type_env.narrowed.put(scratch, key, proof);
        }
        const kind = if (self.annotation) |annotation|
            try owner.typeOfInContext(&context, annotation)
        else
            try @import("specialize.zig").evalTypeOf(owner, &context, self.value, expected);
        self.state = .{ .resolved = kind };
        return kind;
    }
};

/// After a branch every surviving path must prove the value is present.
pub const Proof = union(enum) {
    write: *Write,
    both: struct { left: *Proof, right: *Proof },
    known: bool,

    pub fn resolve(self: *Proof, owner: *Compiler, target: Type) anyerror!bool {
        const present = switch (self.*) {
            .known => |ok| return ok,
            .write => |write| TypeEnv.present(try write.resolve(owner, target)),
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

/// Imported bytecode and the linked syntax are immutable. Local declaration
/// slots, signature interning and template caches belong to this query only.
fn start(owner: *Compiler) !*Forward {
    const scratch = owner.build.syntax_allocator;
    const flow = try scratch.create(Forward);
    flow.* = .{ .owner = owner, .build = owner.build.*, .compiler = undefined, .entry = undefined };
    const build = &flow.build;
    build.allocator = scratch;
    build.environments = try scratch.dupe(*symbols.Environment, build.environments);
    build.function_types = try build.function_types.clone(scratch);
    build.argument_names = .empty;
    build.argument_bindings = .empty;
    build.records = .empty;
    const records = owner.build.records.items;
    try build.records.appendSlice(scratch, records[0 .. records.len - owner.records.items.len]);
    build.templates = .empty;
    const templates = owner.build.templates.items;
    for (templates[0 .. templates.len - owner.owner.templates.count()]) |template| {
        try build.templates.append(scratch, .{ .module = template.module, .statement = template.statement });
    }
    const env = owner.owner;
    const compiler = &flow.compiler;
    compiler.* = try .init(scratch, owner.diagnostic, env.unit, env.module_index, build);
    compiler.forward = .{ .scanning = flow };
    compiler.owner.group_names = env.group_names;
    try declarations.collect(compiler);
    try symbols.collectGlobals(compiler, env.unit.script.statements);
    flow.entry = try symbols.entryContext(compiler);
    owner.forward = .{ .active = flow };
    return flow;
}

pub fn before(owner: *Compiler, pending: *symbols.GlobalAnnotation) anyerror!Context {
    const flow = switch (owner.forward) {
        .idle => try start(owner),
        .active => |flow| flow,
        .scanning => unreachable,
    };
    const script = owner.owner.unit.script.statements;
    while (pending.scope == null and flow.next < script.len and script[flow.next].span.start < pending.start) {
        const statement = script[flow.next];
        flow.next += 1;
        try statements.compileStatements(&flow.compiler, &flow.entry, &.{statement});
    }
    var context = Context.init(owner, true, false, .unit);
    context.type_env.restore(pending.scope orelse try flow.entry.type_env.globals(flow.build.syntax_allocator));
    return context;
}

pub fn remember(self: *Forward, capture: Capture, binding: symbols.Binding, value: *ast.Expr, annotation: ?ast.Annotation, after: usize, initial: bool, actual: Type) !?*Proof {
    if (!initial and (TypeEnv.present(actual) or actual.is(.none))) return null;
    const scratch = self.build.syntax_allocator;
    const write = try scratch.create(Write);
    write.* = .{ .value = value, .annotation = annotation, .after = after, .inputs = capture.inputs };
    if (initial) {
        if (binding.local)
            try self.locals.put(scratch, binding.declaration, write)
        else
            try self.inferred.put(scratch, binding.symbol.index, write);
        return null;
    }
    const proof = try scratch.create(Proof);
    proof.* = .{ .write = write };
    return proof;
}

pub fn availableAfter(self: *Forward, index: u32) usize {
    const init = self.inferred.get(index) orelse return std.math.maxInt(usize);
    return init.after;
}

pub fn inferredBefore(self: *Forward, use: symbols.Dependency, point: usize, mandatory: bool) anyerror!?Type {
    const init = self.inferred.get(use.index) orelse return null;
    if (init.after > point) return null;
    if (self.owner.dependency) |scope| try scope.availability.record(self.build.syntax_allocator, use, init.after, mandatory);
    return try init.resolve(self.owner, null);
}
