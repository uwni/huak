//! Lowering a module graph in dependency order, and each unit through declarations, signatures, precedence, bodies and publication into the build.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Value = bc.Value;
const Span = source.Span;
const ModuleGraph = @import("../ModuleGraph.zig");
const precedence = @import("../precedence.zig");
const Diagnostic = source.Diagnostic;
const symbols = @import("symbols.zig");
const modules = @import("modules.zig");
const evaluation = @import("evaluation.zig");
const groups = @import("groups.zig");
const statements = @import("statements.zig");
const typst = @import("typst.zig");
const expressions = @import("expressions.zig");
const specialize = @import("specialize.zig");
const function_types = @import("../function_types.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Environment = symbols.Environment;
const namedConstant = expressions.namedConstant;
const DefaultReferences = evaluation.DefaultReferences;

pub const Build = struct {
    allocator: std.mem.Allocator,
    syntax_allocator: std.mem.Allocator,
    graph: *const ModuleGraph,
    functions: std.ArrayList(bc.Function) = .empty,
    /// Writable source columns survive until the optimizer has finished
    /// moving instructions. Both columns belong to the syntax arena.
    locations: std.ArrayList([]bc.Location) = .empty,
    constants: std.ArrayList(Value) = .empty,
    records: std.ArrayList(bc.Record) = .empty,
    function_types: std.ArrayList(function_types.FunctionType) = .empty,
    templates: std.ArrayList(specialize.Template) = .empty,
    argument_bindings: std.ArrayList(bc.ArgumentBinding) = .empty,
    argument_names: std.ArrayList([]const ?[]const u8) = .empty,
    parameters: std.ArrayList(bc.Parameter) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    types: std.ArrayList(Type) = .empty,
    readonly: std.ArrayList(bool) = .empty,
    modules: []bc.Module,
    environments: []*Environment,
    outputs: []const bc.Output = &.{},
    precedence: precedence.Table,
};

/// Compile a concrete declared function (index in `1..compiler.declarations.len`)
/// on demand so forward calls to `-> _` functions resolve their inferred return type.
pub fn ensureConcreteFunctionCompiled(self: *Compiler, local_index: usize, call_span: Span) anyerror!void {
    if (local_index == 0 or local_index >= self.inferred_state.items.len) return;
    switch (self.inferred_state.items[local_index]) {
        .ready => return,
        .compiling => {
            const function = self.declarations.items[local_index].?.value.function;
            return self.fail(call_span, "recursive function '{s}' with inferred return type '_' requires an explicit return type", .{function.name});
        },
        .pending => {
            try compileDeclaredFunction(self, local_index);
        },
    }
}

fn compileDeclaredFunction(self: *Compiler, local_index: usize) anyerror!void {
    const statement = self.declarations.items[local_index].?;
    const function = statement.value.function;
    const is_inferred = function.result != null and function.result.?.value == .inferred;
    if (is_inferred) self.inferred_state.items[local_index] = .compiling;

    const saved_env = self.environment;
    const owner_module = self.output.items[local_index].module;
    self.environment = self.build.environments[owner_module];
    defer self.environment = saved_env;

    var context = Context.init(self, false, true, .unit);
    for (0..function.params.len) |slot| {
        const parameter = ast.parameterAtSlot(function.params, slot);
        try symbols.declareLocal(self, &context, parameter.name, self.output.items[local_index].parameters[slot], false, parameter.span);
    }
    const known_result: ?Type = if (is_inferred) null else self.output.items[local_index].result;
    const final_result = try specialize.compileFunctionBody(self, &context, statement, function.result, known_result);
    self.output.items[local_index].result = final_result;
    try context.finish(&self.output.items[local_index], &self.output_locations.items[local_index]);
    self.inferred_state.items[local_index] = .ready;
}

fn compileUnit(build: *Build, unit: *ModuleGraph.Unit, module_index: u32, diagnostic: *?Diagnostic) !void {
    const memory = build.allocator;
    var compiler = try Compiler.init(memory, diagnostic, unit, module_index, build);
    try compiler.declarations.append(build.syntax_allocator, null);
    try compiler.inferred_state.append(build.syntax_allocator, .ready);
    try symbols.declareRecords(&compiler);
    try modules.collectImportedSymbols(&compiler);
    for (unit.script.statements) |statement| if (statement.value == .function) {
        const function = statement.value.function;
        if (unit.resolver().namespace(0, function.name) != null) return compiler.fail(statement.span, "function '{s}' conflicts with an import namespace", .{function.name});
        if (unit.resolver().callable(0, function.name).member != null) return compiler.fail(statement.span, "function '{s}' conflicts with an imported binding", .{function.name});
        if (compiler.environment.functions.contains(function.name) or compiler.environment.templates.contains(function.name) or compiler.environment.records.contains(function.name) or namedConstant(function.name) != null) return compiler.fail(statement.span, "duplicate function '{s}'", .{function.name});
        if (ast.isPolymorphic(function.params)) {
            const tid = try compiler.narrow(build.templates.items.len, statement.span);
            try build.templates.append(build.syntax_allocator, .{ .module = module_index, .statement = statement });
            try compiler.environment.templates.put(memory, function.name, tid);
        } else {
            const index = try compiler.narrow(compiler.declarations.items.len + compiler.function_base, statement.span);
            try compiler.environment.functions.put(memory, function.name, index);
            try compiler.declarations.append(build.syntax_allocator, statement);
            const is_inferred = function.result != null and function.result.?.value == .inferred;
            try compiler.inferred_state.append(build.syntax_allocator, if (is_inferred) .pending else .ready);
        }
    };
    // Resolve every signature before compiling bodies, including forward calls.
    // Local and imported calls then share the same bytecode function metadata.
    try compiler.output.append(build.syntax_allocator, .{ .name = "<script>", .code = &.{}, .parameters = &.{}, .result = .unit, .local_types = &.{}, .module = module_index });
    try compiler.output_locations.append(build.syntax_allocator, &.{});
    for (compiler.declarations.items[1..]) |declaration| {
        const statement = declaration.?;
        const function = statement.value.function;
        const parameters = try memory.alloc(Type, function.params.len);
        const parameter_names = try memory.alloc([]const u8, function.params.len);
        var defaults: []?Value = &.{};
        for (function.params) |parameter| if (parameter.default != null) {
            defaults = try memory.alloc(?Value, function.params.len);
            @memset(defaults, null);
            break;
        };
        var variadic: ?Type = null;
        for (function.params, 0..) |parameter, ast_index| {
            const slot = ast.parameterSlot(function.params, ast_index);
            parameter_names[slot] = parameter.name;
            const declared = try compiler.typeOf(parameter.annotation.?);
            parameters[slot] = if (parameter.variadic) .list else declared;
            if (parameter.variadic) variadic = declared;
            if (parameter.default) |expression| {
                var references: DefaultReferences = .{ .compiler = &compiler, .parameters = function.params };
                try ast.walk(&references, .{ .expression = expression });
                if (!references.dynamic) {
                    const value = try evaluation.constantValue(&compiler, expression, function.params);
                    try compiler.require(declared, value.valueType(), expression.span);
                    defaults[slot] = value;
                }
            }
        }
        const resolved_result: Type = if (function.result) |annotation| blk: {
            if (annotation.value == .inferred) break :blk .any;
            if (symbols.hasTypeOfAnnotation(annotation)) {
                // Defer `type(expr)` resolution until globals are collected below.
                break :blk .any;
            }
            break :blk try compiler.typeOf(annotation);
        } else .unit;
        try compiler.output.append(build.syntax_allocator, .{ .name = function.name, .code = &.{}, .parameters = parameters, .parameter_names = parameter_names, .positional_count = ast.positionalCount(function.params), .defaults = defaults, .variadic = variadic, .result = resolved_result, .local_types = &.{}, .span = statement.span, .module = module_index });
        try compiler.output_locations.append(build.syntax_allocator, &.{});
    }
    try symbols.declareExpressionDefaults(&compiler);
    try groups.collectPrecedence(&compiler);
    try symbols.collectGlobals(&compiler, unit.script.statements);
    // Resolve concrete `-> type(expr)` return annotations now that parameters and globals exist.
    for (compiler.declarations.items[1..], 1..) |declaration, index| {
        const function = declaration.?.value.function;
        const annotation = function.result orelse continue;
        if (annotation.value == .inferred or !symbols.hasTypeOfAnnotation(annotation)) continue;
        var param_ctx = Context.init(&compiler, false, false, .unit);
        for (0..function.params.len) |slot| {
            const parameter = ast.parameterAtSlot(function.params, slot);
            try symbols.declareLocal(&compiler, &param_ctx, parameter.name, compiler.output.items[index].parameters[slot], false, parameter.span);
        }
        compiler.output.items[index].result = try compiler.typeOfInContext(&param_ctx, annotation);
    }
    var entry = Context.init(&compiler, true, false, .unit);
    if (unit.file_value) |value| {
        const span: Span = .{ .start = 0, .end = unit.source_text.len };
        const name = ModuleGraph.Unit.value_export;
        try symbols.declareGlobal(&compiler, name, value.valueType(), false, false, span);
        switch (value) {
            .constant => |data| try entry.constant(data, span),
            // A standalone file has its own scope, independent of where it is imported.
            .typst_module => |code| _ = try typst.compileTypstModule(&compiler, &entry, .{ .code = code }, span, std.Io.Dir.path.stem(unit.name)),
        }
        _ = try entry.emit(.store_global, compiler.environment.globals.get(name).?.index, 0, span);
        try modules.exportName(&compiler, name, span, span, .value);
    }
    try symbols.collectLocals(&compiler, &entry, unit.script.statements);
    try statements.compileStatements(&compiler, &entry, unit.script.statements);
    try typst.checkTypstReads(&compiler, &entry);
    const finish = Span{ .start = unit.source_text.len, .end = unit.source_text.len };
    if (module_index == 0) {
        _ = try entry.emit(.halt, 0, 0, finish);
    } else {
        try entry.constant(.unit, finish);
        _ = try entry.emit(.return_value, 0, 0, finish);
    }
    try entry.finish(&compiler.output.items[0], &compiler.output_locations.items[0]);
    for (compiler.declarations.items[1..], 1..) |_, index| {
        if (compiler.output.items[index].code.len != 0 or compiler.inferred_state.items[index] == .compiling) continue;
        try compileDeclaredFunction(&compiler, index);
    }
    for (compiler.expression_defaults.items) |default| {
        var context = Context.init(&compiler, false, false, default.kind);
        var declarations: symbols.Declarations = .{ .compiler = &compiler, .context = &context };
        try ast.walk(&declarations, .{ .expression = default.expression });
        const actual = try expressions.compileExpressionWithExpected(&compiler, &context, default.expression, default.kind);
        try compiler.require(default.kind, actual, default.expression.span);
        try typst.checkTypstReads(&compiler, &context);
        _ = try context.emit(.return_value, 0, 0, default.span);
        const index = default.function - compiler.function_base;
        try context.finish(&compiler.output.items[index], &compiler.output_locations.items[index]);
    }

    for (compiler.global_names.items) |local_name| {
        try build.names.append(memory, if (module_index == 0) local_name else try memory.print("{s}::{s}", .{ unit.name, local_name }));
    }
    try build.types.appendSlice(memory, compiler.global_types.items);
    try build.readonly.appendSlice(memory, compiler.readonly_globals.items);
    try build.functions.appendSlice(build.syntax_allocator, compiler.output.items);
    try build.locations.appendSlice(build.syntax_allocator, compiler.output_locations.items);
    try build.constants.appendSlice(build.syntax_allocator, compiler.constants.items);
    try build.parameters.appendSlice(memory, compiler.parameters.items);
    if (module_index == 0) {
        var outputs: std.ArrayList(bc.Output) = .empty;
        for (unit.headers.scopes[0].ordinary_names) |name| {
            const symbol = compiler.environment.globals.get(name.name) orelse continue;
            var duplicate = false;
            for (outputs.items) |output| if (std.mem.eql(u8, output.name, name.name)) {
                duplicate = true;
                break;
            };
            if (!duplicate) try outputs.append(memory, .{ .name = name.name, .global = symbol.index, .span = name.span });
        }
        var imported = unit.scopes[0].iterator();
        while (imported.next()) |symbol| {
            if (compiler.environment.globals.contains(symbol.key_ptr.*)) continue;
            const value = symbol.value_ptr.*.value orelse continue;
            if (value != .member) continue;
            const exposed = modules.memberExport(&compiler, value.member);
            if (exposed.target != .global) continue;
            const position = symbol.value_ptr.*.value_since;
            try outputs.append(memory, .{ .name = symbol.key_ptr.*, .global = exposed.target.global, .span = .{ .start = position, .end = position } });
        }
        std.mem.sort(bc.Output, outputs.items, {}, struct {
            fn lessThan(_: void, a: bc.Output, b: bc.Output) bool {
                return if (a.span.start != b.span.start) a.span.start < b.span.start else std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.lessThan);
        if (compiler.default_output) |output| try outputs.append(memory, output);
        build.outputs = try outputs.toOwnedSlice(memory);
    }
    build.modules[module_index] = .{ .name = unit.name, .source_text = unit.source_text, .entry = compiler.function_base, .exports = try compiler.exports.toOwnedSlice(memory) };
}

pub fn lowerGraph(graph: *const ModuleGraph, memory: std.mem.Allocator, syntax: std.mem.Allocator) !Build {
    const count = graph.units.items.len;
    var build: Build = .{ .allocator = memory, .syntax_allocator = syntax, .graph = graph, .modules = try memory.alloc(bc.Module, count), .environments = try syntax.alloc(*Environment, count), .precedence = try precedence.Table.init(syntax) };
    for (graph.order.items) |index| {
        const unit = graph.units.items[index];
        compileUnit(&build, unit, index, graph.diagnostic) catch |err| {
            if (index != 0) if (unit.root_import) |root_span| if (graph.diagnostic.*) |*detail| if (detail.root_span == null) {
                detail.root_span = root_span;
            };
            return err;
        };
    }
    return build;
}
