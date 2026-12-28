//! A declaration owns its published index before any annotation can request
//! another declaration, a specialization or an expression default.
const std = @import("std");
const ast = @import("../ast.zig");
const bc = @import("../bytecode.zig");
const Span = @import("../source.zig").Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const TypeQuery = @import("TypeQuery.zig");
const Pool = @import("Pool.zig");
const symbols = @import("symbols.zig");
const evaluation = @import("evaluation.zig");
const specialize = @import("specialize.zig");

pub const Function = struct {
    statement: *ast.Stmt,
    availability: symbols.Availability = .{},
    state: enum { pending, resolving, declared, inferring, complete } = .pending,

    fn inferred(self: Function) bool {
        const annotation = self.statement.value.function.result orelse return false;
        return annotation.value == .inferred;
    }
};

pub const Record = struct {
    statement: *ast.Stmt,
    state: union(enum) { pending, resolving, complete: symbols.Availability } = .pending,
    scan_fields: ?[]const bc.RecordField = null,
};

/// Register a complete signature before following any body edges. Recursive
/// callers can then refer to every slot, including an expression default.
pub const PendingBody = struct {
    function: u32,
    source: union(enum) {
        expression: *ast.Expr,
        compiled: *@import("template_defaults.zig").Expression,
        instance: *specialize.Specialization,
    },
};

/// Only this pass assigns indices to non-template source functions. The
/// script occupies slot zero and all generated code follows the declarations.
pub fn collect(self: *Compiler) !void {
    const env = self.environment;
    const syntax = self.build.syntax_allocator;
    _ = try self.addFunction(.{ .name = "<script>", .module = env.module_index, .parameters = &.{}, .result = .unit, .code = &.{}, .local_types = &.{} });
    for (env.unit.script.statements) |statement| {
        if (statement.value != .structure) continue;
        const structure = statement.value.structure;
        const name = structure.name;
        if (env.records.contains(name) or bc.Type.parse(name) != null)
            return self.fail(statement.span, "duplicate or builtin type '{s}'", .{name});
        const index = try self.narrow(self.build.records.items.len, statement.span);
        try env.records.put(syntax, name, index);
        try self.records.append(syntax, .{ .statement = statement });
        try self.build.records.append(self.allocator, .{ .name = name, .module = env.module_index, .fields = &.{}, .positional_count = structure.positional_count });
    }
    for (env.unit.script.statements) |statement| {
        if (statement.value != .function) continue;
        const f = statement.value.function;
        const name = f.name;
        if (env.unit.resolver().namespace(0, name) != null) return self.fail(statement.span, "function '{s}' conflicts with an import namespace", .{name});
        if (env.unit.resolver().callable(0, name).member != null) return self.fail(statement.span, "function '{s}' conflicts with an imported binding", .{name});
        if (env.functions.contains(name) or env.templates.contains(name) or env.records.contains(name) or @import("expressions.zig").namedConstant(name) != null)
            return self.fail(statement.span, "duplicate function '{s}'", .{name});
        if (ast.isPolymorphic(f.params)) {
            const tid = try self.narrow(self.build.templates.items.len, statement.span);
            try self.build.templates.append(syntax, .{ .module = env.module_index, .statement = statement });
            try env.templates.put(syntax, name, tid);
        } else {
            const index = try self.addFunction(.{
                .module = env.module_index,
                .name = name,
                .span = statement.span,
                .parameters = &.{},
                .code = &.{},
                .local_types = &.{},
                .result = .unit,
            });
            try env.functions.put(syntax, name, index);
            try self.functions.append(syntax, .{ .statement = statement });
        }
    }
}

pub fn resolve(self: *Compiler) !void {
    const base = self.build.records.items.len - self.records.items.len;
    for (self.records.items, base..) |decl, index| _ = try record(self, @intCast(index), decl.statement.span, false);
    for (self.functions.items, 1..) |decl, slot| try signature(self, slot, decl.statement.span);
}

pub fn addDefault(self: *Compiler, owner: []const u8, name: []const u8, kind: bc.Type, span: Span) !u32 {
    return self.addFunction(.{
        .module = self.environment.module_index,
        .name = try self.allocator.print("<{s}.{s} default>", .{ owner, name }),
        .code = &.{},
        .parameters = &.{},
        .result = kind,
        .local_types = &.{},
        .span = span,
    });
}

pub fn declareDefault(self: *Compiler, owner: []const u8, param: anytype, kind: bc.Type) !u32 {
    const index = try addDefault(self, owner, param.name, kind, param.span);
    try self.pending_bodies.append(self.build.syntax_allocator, .{ .function = index, .source = .{ .expression = param.default.? } });
    return index;
}

/// Nominal type references need only the index. Construction and field
/// access need the actual fields and their default slots.
pub fn record(self: *Compiler, index: u32, span: Span, shape_only: bool) anyerror!bc.Record {
    const records = self.build.records.items;
    const base = records.len - self.records.items.len;
    if (index < base) return records[index];
    const decl = &self.records.items[index - base];
    const structure = decl.statement.value.structure;
    if (shape_only) {
        // The indexer only needs the field layout and which omissions
        // cause calls. No executable default slot exists at this point.
        if (decl.state == .complete) return records[index];
        var shape = records[index];
        shape.fields = decl.scan_fields orelse fields: {
            const layout = try self.build.syntax_allocator.alloc(bc.RecordField, structure.fields.len);
            for (structure.fields, layout) |field, *destination| destination.* = .{
                .name = field.name,
                .kind = .any,
                .span = field.span,
                .default_function = if (field.default != null) 0 else null,
            };
            decl.scan_fields = layout;
            break :fields layout;
        };
        return shape;
    }
    switch (decl.state) {
        .complete => |availability| {
            try availability.reuse(self);
            return records[index];
        },
        .resolving => return (TypeQuery.Cycle{ .span = span, .kind = .fields, .name = structure.name }).raise(self),
        .pending => {
            if (self.expression_depth != 0) {
                try TypeQuery.run(self, null, .{ .fields = .{ .index = index, .span = span } });
                return self.build.records.items[index];
            }
            decl.state = .resolving;
        },
    }
    const caller = self.enter(self.owner);
    defer self.environment = caller;
    const prior = self.visibility;
    self.visibility = .header;
    defer self.visibility = prior;
    var inference: symbols.Inference = .{};
    inference.begin(self);
    defer inference.end(self, .signature);
    try TypeQuery.enter(self, .{ .record = decl });
    defer _ = TypeQuery.leave(self);
    const memory = if (self.query) |frame| frame.arena.allocator() else self.allocator;
    const fields = try memory.alloc(bc.RecordField, structure.fields.len);
    for (structure.fields, fields, 0..) |field, *destination, i| {
        for (structure.fields[0..i]) |previous| if (std.mem.eql(u8, previous.name, field.name))
            return self.fail(field.span, "duplicate field '{s}'", .{field.name});
        const kind = try self.typeOf(field.annotation);
        destination.* = .{
            .name = field.name,
            .kind = kind,
            .span = field.span,
            .default_function = null,
        };
    }
    // No default slot escapes an interrupted declaration.
    for (structure.fields, fields) |field, *destination| if (field.default != null) {
        destination.default_function = try declareDefault(self, structure.name, field, destination.kind);
    };
    records[index].fields = if (self.query != null) try self.allocator.dupe(bc.RecordField, fields) else fields;
    decl.state = .{ .complete = inference.availability.asSignature() };
    return records[index];
}

pub fn declareParameters(self: *Compiler, context: *Context, layout: ast.ParameterLayout, parameters: []const bc.Type) !void {
    for (parameters, 0..) |kind, slot| {
        const param = layout.at(slot);
        try symbols.declareLocal(self, context, param.name, kind, false, param.span);
    }
}

fn signature(self: *Compiler, slot: usize, span: Span) anyerror!void {
    const decl = &self.functions.items[slot - 1];
    const f = decl.statement.value.function;
    switch (decl.state) {
        .pending => decl.state = .resolving,
        .resolving => return (TypeQuery.Cycle{ .span = span, .kind = .signature, .name = f.name }).raise(self),
        .declared, .complete, .inferring => return decl.availability.reuse(self),
    }
    const caller = self.enter(self.owner);
    defer self.environment = caller;
    const prior = self.visibility;
    self.visibility = .header;
    defer self.visibility = prior;
    var inference: symbols.Inference = .{};
    inference.begin(self);
    defer inference.end(self, .signature);
    try TypeQuery.enter(self, .{ .function = decl });
    defer _ = TypeQuery.leave(self);
    // Never hold a pointer into output while resolving a nested declaration.
    var callee = self.output.items[slot];
    const layout = ast.ParameterLayout.init(f.params);
    const memory = if (self.query) |frame| frame.arena.allocator() else self.allocator;
    const parameters = try memory.alloc(bc.Type, f.params.len);
    const names = try memory.alloc([]const u8, f.params.len);
    var values: []?bc.Value = &.{};
    var needs_functions = false;
    for (f.params, 0..) |param, i| {
        const dest = layout.slot(i);
        names[dest] = param.name;
        const kind = try self.typeOf(param.annotation.?);
        parameters[dest] = if (param.variadic) .list else kind;
        if (param.variadic) callee.variadic = kind;
        const expression = param.default orelse continue;
        if (try evaluation.defaultLiteral(self, memory, expression, f.params)) |value| {
            try self.require(kind, value.valueType(), expression.span);
            if (values.len == 0) values = try defaultSlots(memory, bc.Value, f.params.len);
            values[dest] = value;
        } else needs_functions = true;
    }
    if (f.result) |annotation| {
        if (symbols.hasTypeOfAnnotation(annotation)) {
            var context = Context.init(self, false, false, .unit);
            try declareParameters(self, &context, layout, parameters);
            callee.result = try self.typeOfInContext(&context, annotation);
        } else if (!decl.inferred()) callee.result = try self.typeOf(annotation);
    }
    // Types, including the result, are now final. Move only the
    // completed descriptor and its defaults into program storage.
    callee.parameters = if (self.query != null) try self.allocator.dupe(bc.Type, parameters) else parameters;
    callee.parameter_names = if (self.query != null) try self.allocator.dupe([]const u8, names) else names;
    callee.positional_count = layout.positional;
    if (self.query != null and values.len != 0) {
        values = try self.allocator.dupe(?bc.Value, values);
        for (values) |*literal| if (literal.*) |value| {
            literal.* = try Pool.retain(self.allocator, value);
        };
    }
    callee.defaults = values;
    if (needs_functions) {
        const functions = try defaultSlots(self.allocator, u32, f.params.len);
        for (f.params, 0..) |param, i| {
            const dest = layout.slot(i);
            if (param.default == null or (values.len != 0 and values[dest] != null)) continue;
            functions[dest] = try declareDefault(self, f.name, param, parameters[dest]);
        }
        callee.default_functions = functions;
    }
    self.output.items[slot] = callee;
    decl.availability = inference.availability.asSignature();
    decl.state = .declared;
}

pub fn defaultSlots(memory: std.mem.Allocator, comptime T: type, n: usize) ![]?T {
    const slots = try memory.alloc(?T, n);
    @memset(slots, null);
    return slots;
}

/// Already resolved metadata. Copy the descriptor because resolving a
/// dependent argument can reallocate this module's output table.
pub fn descriptor(self: *Compiler, index: u32) bc.Function {
    return if (index < self.function_base) self.build.functions.items[index] else self.output.items[index - self.function_base];
}

pub fn recursiveInference(self: *Compiler, span: Span, name: []const u8) error{ LanguageError, TypeCycle } {
    return (TypeQuery.Cycle{ .span = span, .kind = .inferred, .name = name }).raise(self);
}

/// A call needs a complete signature. Its body is a type dependency only
/// when the result is inferred. Explicitly typed mutual recursion is legal.
pub fn function(context: *Context, index: u32, span: Span) anyerror!bc.Function {
    const self = context.compiler;
    if (index < self.function_base) return descriptor(self, index);
    const slot = index - self.function_base;
    if (slot > 0 and slot <= self.functions.items.len) {
        resolveFunction(self, slot, span) catch |err| {
            // Parameter types are declared independently of body inference.
            // Preserve them for checking both direct and indirect calls.
            try context.deferDefault(err);
            var pending = self.output.items[slot];
            pending.result = .any;
            return pending;
        };
    }
    return self.output.items[slot];
}

pub fn resolveFunction(self: *Compiler, slot: usize, span: Span) anyerror!void {
    const decl = &self.functions.items[slot - 1];
    if (self.expression_depth != 0 and (decl.state == .pending or (decl.state == .declared and decl.inferred()))) {
        try TypeQuery.run(self, null, .{ .function = .{ .slot = slot, .span = span } });
        return;
    }
    try signature(self, slot, span);
    switch (decl.state) {
        .inferring => return recursiveInference(self, span, decl.statement.value.function.name),
        .declared => if (decl.inferred()) try compileBody(self, slot, decl.statement, decl),
        else => {},
    }
}

pub fn compileBody(self: *Compiler, slot: usize, statement: *ast.Stmt, decl: ?*Function) anyerror!void {
    const callee = self.output.items[slot];
    const caller = self.enter(self.build.environments[callee.module]);
    defer self.environment = caller;
    const inferred = decl != null and decl.?.inferred();
    if (inferred) {
        decl.?.state = .inferring;
        try TypeQuery.enter(self, .{ .function = decl.? });
    }
    defer if (inferred and TypeQuery.leave(self) and decl.?.state == .inferring) {
        decl.?.state = .declared;
    };
    const visibility = self.visibility;
    self.visibility = .script;
    defer self.visibility = visibility;
    var inference: symbols.Inference = .{};
    inference.begin(self);
    defer inference.end(self, .dependent);
    var pool: Pool = .{};
    var context = Context.init(self, false, true, .unit);
    if (inference.candidate or self.query != null) context.pending = &pool;
    try declareParameters(self, &context, .init(statement.value.function.params), callee.parameters);
    const result = try specialize.compileFunctionBody(self, &context, statement, if (inferred) null else callee.result);
    self.output.items[slot].result = result;
    const body = context.finish();
    try pool.publish(self, body.code, body.locations);
    body.install(self, slot);
    if (decl) |source| {
        source.availability.merge(inference.availability);
        source.state = .complete;
    }
}

pub fn finish(self: *Compiler) !void {
    for (self.functions.items, 1..) |*decl, slot| {
        if (decl.state == .declared) try compileBody(self, slot, decl.statement, decl);
    }
    // A body can register another one. Drain in registration order and
    // never borrow the array across a reentrant compilation.
    var next: usize = 0;
    while (next < self.pending_bodies.items.len) : (next += 1) {
        const item = self.pending_bodies.items[next];
        const slot = item.function - self.function_base;
        const callee = self.output.items[slot];
        const caller = self.enter(self.build.environments[callee.module]);
        defer self.environment = caller;
        switch (item.source) {
            .expression => |expr| {
                const compiled = try specialize.compileDefaultBody(self, expr, callee.result, callee.span, null);
                compiled.body.install(self, slot);
            },
            .compiled => |expr| try expr.install(self, item.function),
            .instance => |instance| try instance.install(self),
        }
    }
}
