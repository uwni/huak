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
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Environment = symbols.Environment;
const namedConstant = expressions.namedConstant;
const DefaultReferences = evaluation.DefaultReferences;
const definitelyReturns = statements.definitelyReturns;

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

fn compileUnit(build: *Build, unit: *ModuleGraph.Unit, module_index: u32, diagnostic: *?Diagnostic) !void {
    const memory = build.allocator;
    var compiler = try Compiler.init(memory, diagnostic, unit, module_index, build);
    try compiler.declarations.append(build.syntax_allocator, null);
    try symbols.declareRecords(&compiler);
    try modules.collectImportedSymbols(&compiler);
    for (unit.script.statements) |statement| if (statement.value == .function) {
        const function = statement.value.function;
        if (unit.resolver().namespace(0, function.name) != null) return compiler.fail(statement.span, "function '{s}' conflicts with an import namespace", .{function.name});
        if (unit.resolver().callable(0, function.name).member != null) return compiler.fail(statement.span, "function '{s}' conflicts with an imported binding", .{function.name});
        if (compiler.environment.functions.contains(function.name) or compiler.environment.records.contains(function.name) or namedConstant(function.name) != null) return compiler.fail(statement.span, "duplicate function '{s}'", .{function.name});
        const index = try compiler.narrow(compiler.declarations.items.len + compiler.function_base, statement.span);
        try compiler.environment.functions.put(memory, function.name, index);
        try compiler.declarations.append(build.syntax_allocator, statement);
    };
    // Resolve every signature before compiling bodies, including forward calls.
    // Local and imported calls then share the same bytecode function metadata.
    try compiler.output.append(build.syntax_allocator, .{ .name = "<script>", .code = &.{}, .parameters = &.{}, .result = .unit, .local_types = &.{}, .module = module_index });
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
            const declared = try compiler.typeOf(parameter.annotation);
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
        try compiler.output.append(build.syntax_allocator, .{ .name = function.name, .code = &.{}, .parameters = parameters, .parameter_names = parameter_names, .positional_count = ast.positionalCount(function.params), .defaults = defaults, .variadic = variadic, .result = if (function.result) |annotation| try compiler.typeOf(annotation) else .unit, .local_types = &.{}, .span = statement.span, .module = module_index });
    }
    try symbols.declareExpressionDefaults(&compiler);
    const locations = try build.locations.addManyAsSlice(build.syntax_allocator, compiler.output.items.len);
    try groups.collectPrecedence(&compiler);
    try symbols.collectGlobals(&compiler, unit.script.statements);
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
    try entry.finish(&compiler.output.items[0], &locations[0]);
    for (compiler.declarations.items[1..], 1..) |declaration, index| {
        const statement = declaration.?;
        const function = statement.value.function;
        const result = compiler.output.items[index].result;
        var context = Context.init(&compiler, false, true, result);
        for (0..function.params.len) |slot| {
            const parameter = ast.parameterAtSlot(function.params, slot);
            try symbols.declareLocal(&compiler, &context, parameter.name, compiler.output.items[index].parameters[slot], false, parameter.span);
        }
        try symbols.collectLocals(&compiler, &context, function.body);
        if (result.is(.unit)) {
            try statements.compileStatements(&compiler, &context, function.body);
            try typst.checkTypstReads(&compiler, &context);
            if (!definitelyReturns(function.body)) {
                try context.constant(.unit, statement.span);
                _ = try context.emit(.return_value, 0, 0, statement.span);
            }
        } else if (definitelyReturns(function.body)) {
            try statements.compileStatements(&compiler, &context, function.body);
            try typst.checkTypstReads(&compiler, &context);
        } else if (function.body.len != 0 and statements.isValueStatement(function.body[function.body.len - 1])) {
            const last = function.body[function.body.len - 1];
            try statements.compileStatements(&compiler, &context, function.body[0 .. function.body.len - 1]);
            context.block_depth += 1;
            const actual = try expressions.compileExpression(&compiler, &context, last.value.expression);
            context.block_depth -= 1;
            try compiler.require(result, actual, last.span);
            _ = try context.emit(.return_value, 0, 0, last.span);
            try typst.checkTypstReads(&compiler, &context);
        } else {
            try statements.compileStatements(&compiler, &context, function.body);
            try typst.checkTypstReads(&compiler, &context);
            return compiler.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, compiler.fmtType(result) });
        }
        try context.finish(&compiler.output.items[index], &locations[index]);
    }
    for (compiler.expression_defaults.items) |default| {
        var context = Context.init(&compiler, false, false, default.kind);
        var declarations: symbols.Declarations = .{ .compiler = &compiler, .context = &context };
        try ast.walk(&declarations, .{ .expression = default.expression });
        const actual = try expressions.compileExpression(&compiler, &context, default.expression);
        try compiler.require(default.kind, actual, default.expression.span);
        try typst.checkTypstReads(&compiler, &context);
        _ = try context.emit(.return_value, 0, 0, default.span);
        const index = default.function - compiler.function_base;
        try context.finish(&compiler.output.items[index], &locations[index]);
    }

    for (compiler.global_names.items) |local_name| {
        try build.names.append(memory, if (module_index == 0) local_name else try memory.print("{s}::{s}", .{ unit.name, local_name }));
    }
    try build.types.appendSlice(memory, compiler.global_types.items);
    try build.readonly.appendSlice(memory, compiler.readonly_globals.items);
    try build.functions.appendSlice(build.syntax_allocator, compiler.output.items);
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
