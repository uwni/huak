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
const TypeQuery = @import("TypeQuery.zig");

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
                return probe.seen(compiler.forward.active, self.index) != null;
        }
        if (compiler.declaration_point) |point| {
            if (compiler.global_annotations.contains(self.index)) return true;
            if (compiler.forward == .active and compiler.forward.active.availableAfter(self.index) <= point) return true;
        }
        return !compiler.owner.globals.values()[self.index - compiler.global_base].inferable;
    }

    pub fn unknown(self: Dependency, compiler: *Compiler) error{LanguageError} {
        const name = compiler.owner.globals.keys()[self.index - compiler.global_base];
        const previous = compiler.enter(compiler.owner);
        defer compiler.environment = previous;
        return compiler.fail(self.span, "cannot take type(...) of '{s}' before its type is known; add an explicit type annotation", .{name});
    }
};

/// A forward query can already see a write that the real script has not
/// reached. Its type is final, but reusing it must respect the same scope.
/// First stores have a total order even inside a single statement. The
/// latest required store covers every earlier one in that order.
pub const Availability = struct {
    const Requirement = struct { use: Dependency, position: u32 };
    pub const Limit = ?*const Requirement;

    // Signatures are lexical requirements on every use. Ordinary loads can
    // use a later store's type, but type(expr) must know it at this point.
    signature: Limit = null,
    body: Limit = null,

    fn latest(a: Limit, b: Limit) Limit {
        const first = a orelse return b;
        const second = b orelse return first;
        return if (first.position >= second.position) first else second;
    }

    pub fn record(self: *Availability, allocator: std.mem.Allocator, use: Dependency, position: u32, mandatory: bool) !void {
        const slot = if (mandatory) &self.signature else &self.body;
        if (slot.*) |prior| if (prior.position >= position) return;
        const requirement = try allocator.create(Requirement);
        requirement.* = .{ .use = use, .position = position };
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
        if (scope.candidate and self.missing(compiler) != null) return error.DeferredDefault;
        scope.availability.merge(self);
    }
};

pub const TypeLimits = std.AutoHashMapUnmanaged(u32, Availability);

/// Nested calls, function values, and type queries share the same lexical
/// demand chain. An annotated default can wait independently of its owner.
pub const Inference = struct {
    parent: ?*Inference = null,
    candidate: bool = false,
    availability: Availability = .{},

    /// A binding can have a final representation before all the
    /// declarations which established its type are lexically available.
    pub fn constrain(self: Inference, context: *Context, binding: Binding) !void {
        const compiler = context.compiler;
        if (self.availability.missing(compiler) != null)
            try context.typeLimits(binding).put(context.localAllocator(), binding.symbol.index, self.availability);
    }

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

pub const Binding = struct {
    symbol: Symbol,
    local: bool,
    declaration: usize = 0,
    module: ?u32 = null,
    initializer: ?u32 = null,
};

pub const Environment = struct {
    globals: std.array_hash_map.String(Symbol) = .empty,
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
};

pub fn declareGlobal(self: *Compiler, name: []const u8, kind: Type, readonly: bool, inferable: bool, span: Span) !void {
    const globals = &self.environment.globals;
    const index = try self.narrow(globals.count() + self.global_base, span);
    const entry = try globals.getOrPutValue(self.build.syntax_allocator, name, .{ .index = index, .kind = kind, .readonly = readonly, .inferable = inferable });
    if (entry.found_existing) return self.fail(span, "duplicate declaration '{s}'", .{name});
}

pub fn collectGlobals(self: *Compiler, statements: []const *ast.Stmt) !void {
    // Only top-level statements can introduce globals. Reserve all their
    // slots before evaluating type(expr) in a parameter or a signature.
    try self.owner.globals.ensureTotalCapacity(self.build.syntax_allocator, self.owner.unit.headers.scopes[0].ordinary_names.count());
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
        _ = resolveGlobal(self, null, param.global, param.span) catch |err| {
            if (err == error.BlockedOutput) continue;
            return err;
        };
        param.kind = self.owner.globals.values()[param.global - self.global_base].kind;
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
}

/// Resolve an annotation once, in the assignment's flow environment. Forward
/// uses share the same result, including repeated edges in a dependency DAG.
pub fn resolveGlobal(self: *Compiler, context: ?*Context, index: u32, span: Span) anyerror!?Type {
    const pending = self.global_annotations.getPtr(index) orelse return null;
    const name = self.owner.globals.keys()[index - self.global_base];
    if (pending.resolving) return (TypeQuery.Cycle{ .span = span, .kind = .declaration, .name = name }).raise(self);
    pending.resolving = true;
    try TypeQuery.run(self, context, .{ .annotation = index });
    return self.owner.globals.values()[index - self.global_base].kind;
}

pub fn annotationType(self: *Compiler, context: ?*Context, index: u32) anyerror!void {
    const pending = self.global_annotations.getPtr(index).?;
    const name = self.owner.globals.keys()[index - self.global_base];
    const readonly = self.owner.globals.values()[index - self.global_base].readonly;
    const caller = self.enterDeclaration(if (readonly) 0 else pending.start);
    defer caller.restore(self);
    var site: Context = undefined;
    var scope = context;
    if ((context == null or self.forward == .active) and !readonly and self.first_flow < pending.start) {
        site = try @import("Forward.zig").before(self, pending);
        scope = &site;
    }
    const kind = try self.typeOfInContext(scope, pending.annotation);
    setGlobalType(self, name, kind);
    _ = self.global_annotations.remove(index);
}

pub fn collectLocals(self: *Compiler, context: *Context, statements: []const *ast.Stmt) !void {
    var visitor: Declarations = .init(self, context);
    try ast_walk.walkStatements(&visitor, statements);
}

pub const Declarations = struct {
    compiler: *Compiler,
    context: *Context,
    allocator: std.mem.Allocator,

    pub fn init(compiler: *Compiler, context: *Context) Declarations {
        return .{ .compiler = compiler, .context = context, .allocator = context.localAllocator() };
    }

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
