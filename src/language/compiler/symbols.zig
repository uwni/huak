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

/// A template parameter list can be requested from a script or a header.
/// Keep the first dependency that rules out header use, including a cached
/// nested template. The parameter types themselves are independent of it.
pub const Visibility = union(enum) {
    script,
    header,
    template: *?Dependency,

    pub fn check(self: Visibility, compiler: *Compiler, use: Dependency) !void {
        if (use.index < compiler.global_base) return;
        switch (self) {
            .script => {},
            .header => return use.unknown(compiler),
            .template => |first| if (first.* == null) {
                first.* = use;
            },
        }
    }
};

/// A reference keeps its own source location even if a cached signature
/// carries the visibility condition into a later query.
pub const Dependency = struct {
    index: u32,
    span: Span,

    pub fn ready(self: Dependency, compiler: *Compiler) bool {
        if (self.index < compiler.global_base or compiler.globals_ready) return true;
        if (compiler.projection) |probe| {
            if (compiler.forward.active.initializer(self.index) == probe.statement)
                return probe.definitions.contains(self.index);
        }
        if (compiler.declaration_point) |point| {
            if (compiler.global_annotations.contains(self.index)) return true;
            if (compiler.forward == .active and compiler.forward.active.availableAfter(self.index) <= point) return true;
        }
        const name = compiler.global_names.items[self.index - compiler.global_base];
        return !compiler.owner.globals.get(name).?.inferable;
    }

    pub fn unknown(self: Dependency, compiler: *Compiler) error{LanguageError} {
        const name = compiler.global_names.items[self.index - compiler.global_base];
        const previous = compiler.enter(compiler.owner);
        defer compiler.environment = previous;
        return compiler.fail(self.span, "cannot take type(...) of '{s}' before its type is known; add an explicit type annotation", .{name});
    }
};

/// A forward query can already see a write that the real script has not
/// reached. Its type is final, but reusing it must respect the same scope.
/// Script prefixes are ordered, so the last required write covers all
/// earlier ones. Only forward dependencies need storage for the source.
pub const Availability = struct {
    const Requirement = struct { use: Dependency, after: usize };
    pub const Limit = ?*const Requirement;

    // Signatures are lexical requirements on every use. Ordinary loads can
    // use a later store's type, but type(expr) must know it at this point.
    signature: Limit = null,
    body: Limit = null,

    fn latest(a: Limit, b: Limit) Limit {
        const first = a orelse return b;
        const second = b orelse return first;
        return if (first.after >= second.after) first else second;
    }

    pub fn record(self: *Availability, allocator: std.mem.Allocator, use: Dependency, after: usize, mandatory: bool) !void {
        const slot = if (mandatory) &self.signature else &self.body;
        if (slot.*) |prior| if (prior.after >= after) return;
        const requirement = try allocator.create(Requirement);
        requirement.* = .{ .use = use, .after = after };
        slot.* = requirement;
    }

    pub fn asSignature(self: Availability) Availability {
        return .{ .signature = latest(self.signature, self.body) };
    }

    pub fn merge(self: *Availability, other: Availability) void {
        self.signature = latest(self.signature, other.signature);
        self.body = latest(self.body, other.body);
    }

    pub fn missing(self: Availability, compiler: *Compiler) ?Dependency {
        const req = latest(self.signature, self.body) orelse return null;
        return if (req.use.ready(compiler)) null else req.use;
    }

    pub fn check(self: Availability, compiler: *Compiler) !void {
        const req = self.signature orelse return;
        // A typed default may never be selected. Carry the requirement to
        // its owner, including through a cached, fully inferred signature.
        if (compiler.dependency) |scope| if (scope.candidate) return;
        if (!req.use.ready(compiler)) return req.use.unknown(compiler);
    }

    pub fn reuse(self: Availability, compiler: *Compiler) !void {
        const limit = self.signature orelse self.body orelse return;
        if (limit.use.index < compiler.global_base or compiler.globals_ready) return;
        try self.check(compiler);
        const scope = compiler.dependency orelse return;
        scope.availability.merge(self);
    }
};

/// Nested calls, function values, and type queries share the same lexical
/// demand chain. An annotated default can wait independently of its owner.
pub const Inference = struct {
    parent: ?*Inference = null,
    candidate: bool = false,
    availability: Availability = .{},

    pub fn begin(self: *Inference, compiler: *Compiler) void {
        self.parent = compiler.dependency;
        if (self.parent) |caller| self.candidate = caller.candidate and compiler.visibility != .header;
        compiler.dependency = self;
    }

    pub fn end(self: *Inference, compiler: *Compiler, result: enum { independent, dependent, signature }) void {
        compiler.dependency = self.parent;
        if (result == .independent) return;
        const parent = self.parent orelse return;
        parent.availability.merge(if (result == .signature) self.availability.asSignature() else self.availability);
    }
};

const Names = std.StringHashMapUnmanaged(Symbol);

pub const Binding = struct {
    symbol: Symbol,
    local: bool,
    declaration: usize = 0,
    module: ?u32 = null,
    initializer: ?u32 = null,

    /// During a scan we record evidence of presence even if the target's
    /// declaration is still pending. Only an actual optional type can use it.
    pub fn mayNarrow(self: Binding, compiler: *Compiler) bool {
        const kind = self.symbol.kind;
        if (kind.isOptional()) return true;
        if (compiler.forward != .scanning or !kind.is(.any)) return false;
        if (self.symbol.inferable or self.local) return true;
        const flow = compiler.forward.scanning;
        return flow.inferred.contains(self.symbol.index);
    }
};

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
    if (!readonly and annotation == null) {
        const symbol = self.environment.globals.getPtr(name).?;
        symbol.header_visible = false;
        // The script indexer never needs to search for the first store
        // beyond the declaration itself.
        symbol.available_after = span.end;
    }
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
    if (self.forward == .scanning) {
        // Capture the declaration environment once. Even at the declaration
        // the annotation can refer to another, independent later signature.
        if (context) |entry| pending.scope = try entry.type_env.globals(self.build.syntax_allocator);
        return null;
    }
    const name = self.global_names.items[index - self.global_base];
    if (pending.resolving) return self.fail(span, "cyclic type dependency in declaration of '{s}'", .{name});
    pending.resolving = true;
    const readonly = self.owner.globals.get(name).?.readonly;
    const caller = self.enterDeclaration(if (readonly) 0 else pending.start);
    defer caller.restore(self);
    var site: Context = undefined;
    var scope = context;
    if (context == null and !readonly and self.first_flow < pending.start) {
        site = try @import("Forward.zig").before(self, pending);
        scope = &site;
    }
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
    try context.locals.put(context.localAllocator(), span.start, .{ .index = index, .kind = kind, .inferable = inferable, .available_after = span.end });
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
