//! Name tables and lexical bindings. Global annotations may depend on
//! signatures, but no initializer executes while resolving those types.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Span = source.Span;
const ModuleGraph = @import("../ModuleGraph.zig");
const evaluation = @import("evaluation.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");

pub const Symbol = struct { index: u32, kind: Type, readonly: bool = false, inferable: bool = false, header_visible: bool = true, available_after: usize = 0 };

/// One still-unresolved global suffices to invalidate an inferred body.
/// The next demand retries only after that declaration has a real type.
pub const Dependency = struct {
    index: u32,
    span: Span,

    pub fn ready(self: Dependency, compiler: *Compiler) bool {
        if (self.index < compiler.global_base or compiler.globals_ready) return true;
        const name = compiler.global_names.items[self.index - compiler.global_base];
        return !compiler.owner.globals.get(name).?.inferable;
    }

    pub fn observe(self: Dependency, compiler: *Compiler) void {
        const scope = compiler.dependency orelse return;
        if (scope.waiting == null) scope.waiting = self;
    }

    pub fn unknown(self: Dependency, compiler: *Compiler) error{LanguageError} {
        const name = compiler.global_names.items[self.index - compiler.global_base];
        const previous = compiler.enter(compiler.owner);
        defer compiler.environment = previous;
        return compiler.fail(self.span, "cannot take type(...) of '{s}' before its type is known; add an explicit type annotation", .{name});
    }
};

/// Nested calls, function values, and type queries share the same lexical
/// demand chain. An annotated default can wait independently of its owner.
pub const Inference = struct {
    parent: ?*Inference = null,
    waiting: ?Dependency = null,

    pub fn begin(self: *Inference, compiler: *Compiler) void {
        self.parent = compiler.dependency;
        compiler.dependency = self;
    }

    pub fn end(self: *Inference, compiler: *Compiler, result: enum { independent, dependent }) void {
        compiler.dependency = self.parent;
        if (result == .dependent) if (self.waiting) |dep| dep.observe(compiler);
    }
};

const Names = std.StringHashMapUnmanaged(Symbol);

pub const Binding = struct { symbol: Symbol, local: bool, declaration: usize = 0, module: ?u32 = null, initializer: ?u32 = null };

pub const Environment = struct {
    globals: Names = .{},
    functions: std.StringHashMapUnmanaged(u32) = .{},
    templates: std.StringHashMapUnmanaged(u32) = .{},
    records: std.StringHashMapUnmanaged(u32) = .{},
    group_names: std.StringHashMapUnmanaged(u32) = .{},
    unit: *ModuleGraph.Unit,
    module_index: u32,
};

pub const GlobalAnnotation = struct {
    annotation: ast.Annotation,
    start: usize,
    resolving: bool = false,
    scope: ?@import("TypeEnv.zig").Map = null,
};

pub fn declareGlobal(self: *Compiler, name: []const u8, kind: Type, readonly: bool, inferable: bool, span: Span) !void {
    if (self.environment.globals.contains(name)) return self.fail(span, "duplicate declaration '{s}'", .{name});
    const index = try self.narrow(self.global_names.items.len + self.global_base, span);
    const scratch = self.build.syntax_allocator;
    try self.environment.globals.put(scratch, name, .{ .index = index, .kind = kind, .readonly = readonly, .inferable = inferable });
    try self.global_names.append(scratch, name);
    try self.global_types.append(scratch, kind);
    try self.readonly_globals.append(scratch, readonly);
}

pub fn collectGlobals(self: *Compiler, statements: []const *ast.Stmt) !void {
    // Only top-level statements can introduce globals. Reserve all their
    // slots before evaluating type(expr) in a parameter or a signature.
    for (statements) |statement| switch (statement.value) {
        .assignment => |a| if (a.declaration) try global(self, a.name, a.annotation, false, statement.span),
        .exported => |e| if (e.value != null) try global(self, e.names[0].name, e.annotation, false, statement.span),
        .parameter => |p| {
            try global(self, p.name, p.annotation, true, statement.span);
            const index = self.environment.globals.get(p.name).?.index;
            // Only an inferred parameter needs its default during collection.
            // Keep an explicit parameter's diagnostics at its declaration.
            const default = if (p.annotation == null) try evaluation.constantValue(self, self.allocator, p.default.?, null) else null;
            if (p.annotation == null) setGlobalType(self, p.name, default.?.valueType());
            try self.parameters.append(self.build.syntax_allocator, .{
                .name = p.name,
                .global = index,
                .default = default,
                .kind = self.environment.globals.get(p.name).?.kind,
                .span = statement.span,
                .module = self.environment.module_index,
            });
        },
        else => {},
    };
}

pub fn entryContext(self: *Compiler) !Context {
    var entry = Context.init(self, true, false, .unit);
    entry.type_only = self.forward == .scanning;
    try collectLocals(self, &entry, self.owner.unit.script.statements);
    if (!entry.type_only) for (self.parameters.items) |*param| {
        _ = try resolveGlobal(self, null, param.global, param.span);
        param.kind = self.global_types.items[param.global - self.global_base];
    };
    return entry;
}

fn global(self: *Compiler, name: []const u8, annotation: ?ast.Annotation, readonly: bool, span: Span) !void {
    const deferred = if (annotation) |ann| hasTypeOfAnnotation(ann) else false;
    const kind = if (annotation != null and !deferred) try self.typeOf(annotation.?) else Type.any;
    try declareGlobal(self, name, kind, readonly, deferred or annotation == null, span);
    // Source headers can refer to CLI parameters and explicitly annotated
    // globals. Lazy resolution does not expand what was in scope there.
    if (!readonly and annotation == null) self.environment.globals.getPtr(name).?.header_visible = false;
    if (deferred) try self.global_annotations.put(self.build.syntax_allocator, self.environment.globals.get(name).?.index, .{ .annotation = annotation.?, .start = span.start });
}

pub fn setGlobalType(self: *Compiler, name: []const u8, kind: Type) void {
    const symbol = self.environment.globals.getPtr(name).?;
    symbol.kind = kind;
    symbol.inferable = false;
    self.global_types.items[symbol.index - self.global_base] = kind;
}

/// Resolve an annotation once, in the assignment's flow environment. Forward
/// uses share the same result, including repeated edges in a dependency DAG.
pub fn resolveGlobal(self: *Compiler, context: ?*Context, index: u32, span: Span) anyerror!?Type {
    const pending = self.global_annotations.getPtr(index) orelse return null;
    const name = self.global_names.items[index - self.global_base];
    if (pending.resolving) return self.fail(span, "cyclic type dependency in declaration of '{s}'", .{name});
    pending.resolving = true;
    const caller = self.enter(self.owner);
    defer self.environment = caller;
    var site: Context = undefined;
    var scope = context;
    if (!self.owner.globals.get(name).?.readonly and self.first_flow < pending.start) {
        if (self.forward == .scanning) {
            // An earlier call can ask for the very declaration we are
            // seeking. Its provisional signature stays inside the scan.
            const entry = context orelse {
                pending.resolving = false;
                return Type.any;
            };
            if (self.forward.scanning.owner.global_annotations.getPtr(index)) |real|
                real.scope = try entry.type_env.globals(self.build.syntax_allocator);
        } else if (context == null) {
            site = try @import("Forward.zig").before(self, pending);
            scope = &site;
        }
    }
    const header = self.header;
    self.header = false;
    defer self.header = header;
    const dependency = self.dependency;
    self.dependency = null;
    defer self.dependency = dependency;
    const kind = try self.typeOfInContext(scope, pending.annotation);
    setGlobalType(self, name, kind);
    _ = self.global_annotations.remove(index);
    return kind;
}

pub fn collectLocals(self: *Compiler, context: *Context, statements: []const *ast.Stmt) !void {
    var visitor: Declarations = .{ .compiler = self, .context = context };
    try ast_walk.walkStatements(&visitor, statements);
}

pub const Declarations = struct {
    compiler: *Compiler,
    context: *Context,

    fn declare(self: *Declarations, name: []const u8, annotation: ?ast.Annotation, span: Span) !void {
        if (self.context.entry and self.compiler.environment.unit.scopeAt(span.start) == 0) return;
        const deferred = annotation == null or hasTypeOfAnnotation(annotation.?);
        const kind = if (deferred) Type.any else try self.compiler.typeOf(annotation.?);
        try declareLocal(self.compiler, self.context, name, kind, deferred, span);
    }
    pub fn enter(self: *Declarations, node: ast_walk.Node) !bool {
        if (self.context.entry and self.compiler.global_annotations.count() != 0 and self.compiler.environment == self.compiler.owner) {
            @import("Forward.zig").observe(self.compiler, node);
        }
        switch (node) {
            .statement => |statement| switch (statement.value) {
                .function, .structure, .expand_block => return false,
                .assignment => |value| if (value.declaration) try self.declare(value.name, value.annotation, statement.span),
                .exported => |value| if (value.value != null) try self.declare(value.names[0].name, value.annotation, statement.span),
                .for_loop => |value| try declareLocal(self.compiler, self.context, value.name, .any, true, value.name_span),
                else => {},
            },
            .expression => |expression| switch (expression.value) {
                .comprehension => |comp| {
                    const context = self.context;
                    for (comp.clauses) |clause| if (clause == .for_clause) {
                        const item = clause.for_clause;
                        try declareLocal(self.compiler, context, item.name, .any, true, item.name_span);
                        // Comprehension variables are lexically excluded from their own iterable
                        // but are visible in the preceding element expression, so do not gate
                        // reads by source offset.
                        context.locals.getPtr(item.name_span.start).?.available_after = 0;
                    };
                },
                else => {},
            },
        }
        return true;
    }
};

pub fn declareLocal(self: *Compiler, context: *Context, name: []const u8, kind: Type, inferable: bool, span: Span) !void {
    if (context.locals.contains(span.start)) return self.fail(span, "duplicate declaration '{s}'", .{name});
    const index = try context.temporary(kind, span);
    try context.locals.put(self.build.syntax_allocator, span.start, .{ .index = index, .kind = kind, .inferable = inferable, .available_after = span.end });
}

pub fn hasTypeOfAnnotation(annotation: ast.Annotation) bool {
    return switch (annotation.value) {
        .type_of => true,
        .function => |sig| blk: {
            for (sig.params) |p| if (hasTypeOfAnnotation(p.annotation.*)) break :blk true;
            if (sig.result) |res| if (hasTypeOfAnnotation(res.*)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}
