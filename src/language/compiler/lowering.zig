//! Lowering a module graph in dependency order, and each unit through declarations, signatures, precedence, bodies and publication into the build.
const std = @import("std");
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
const declarations = @import("declarations.zig");
const groups = @import("groups.zig");
const statements = @import("statements.zig");
const typst = @import("typst.zig");
const specialize = @import("specialize.zig");
const function_types = @import("../function_types.zig");
const Compiler = @import("Compiler.zig");
const Environment = symbols.Environment;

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
    bindings: std.ArrayList(bc.Binding) = .empty,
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
    try modules.collectImportedSymbols(&compiler);
    try declarations.collect(&compiler);
    try groups.collectPrecedence(&compiler);
    try symbols.collectGlobals(&compiler, unit.script.statements);
    var entry = try symbols.entryContext(&compiler);
    if (unit.file_value) |value| {
        const span: Span = .{ .start = 0, .end = unit.source_text.len };
        const name = ModuleGraph.Unit.value_export;
        try symbols.declareGlobal(&compiler, name, value.valueType(), false, false, span);
        const result = switch (value) {
            .constant => |data| try entry.constant(data, span),
            // A standalone file has its own scope, independent of where it is imported.
            .typst_module => |code| try typst.compileTypstModule(&compiler, &entry, .{ .code = code }, span, std.Io.Dir.path.stem(unit.name)),
        };
        _ = try entry.effect(.{ .op = .store_global, .a = compiler.environment.globals.get(name).?.index }, result.window(), span);
        try modules.exportName(&compiler, name, span, span, .value);
    }
    try statements.compileStatements(&compiler, &entry, unit.script.statements);
    try typst.checkTypstReads(&compiler, &entry);
    const finish = Span{ .start = unit.source_text.len, .end = unit.source_text.len };
    if (module_index == 0) {
        _ = try entry.effect(.{ .op = .halt }, entry.window(), finish);
    } else {
        const result = try entry.constant(.unit, finish);
        _ = try entry.effect(.{ .op = .return_value }, result.window(), finish);
    }
    entry.finish().install(&compiler, 0);
    // Unused signatures must not force a script annotation to resolve
    // before the declaration sees preceding flow-sensitive assignments.
    compiler.globals_ready = true;
    try declarations.resolve(&compiler);
    try declarations.finish(&compiler);

    const globals = compiler.owner.globals;
    const published = try build.names.addManyAsSlice(build.syntax_allocator, globals.count());
    const types = try build.types.addManyAsSlice(build.syntax_allocator, globals.count());
    const flags = try build.readonly.addManyAsSlice(build.syntax_allocator, globals.count());
    for (globals.keys(), globals.values(), published, types, flags) |local_name, symbol, *name, *kind, *readonly| {
        name.* = if (module_index == 0) local_name else try memory.print("{s}::{s}", .{ unit.name, local_name });
        kind.* = symbol.kind;
        readonly.* = symbol.readonly;
    }
    try build.functions.appendSlice(build.syntax_allocator, compiler.output.items);
    try build.locations.appendSlice(build.syntax_allocator, compiler.output_locations.items);
    try build.constants.appendSlice(build.syntax_allocator, compiler.constants.items);
    try build.parameters.appendSlice(memory, compiler.parameters.items);
    if (module_index == 0) {
        var outputs: std.ArrayList(bc.Output) = .empty;
        const names = unit.headers.scopes[0].ordinary_names;
        for (names.keys(), names.values()) |name, local| {
            const symbol = compiler.environment.globals.get(name) orelse continue;
            try outputs.append(memory, .{ .name = name, .global = symbol.index, .span = local.span });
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
    var build: Build = .{ .allocator = memory, .syntax_allocator = syntax, .graph = graph, .modules = try memory.alloc(bc.Module, count), .environments = try syntax.alloc(*Environment, count), .precedence = precedence.Table.init(syntax) };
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
