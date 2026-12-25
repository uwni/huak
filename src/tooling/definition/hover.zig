//! Hover text, and the symbol summaries completion items reuse as detail.
const std = @import("std");
const ast = @import("../../language/ast.zig");
const parser_doc = @import("../../language/parser/doc.zig");
const ModuleGraph = @import("../../language/ModuleGraph.zig");
const Frontend = @import("../Frontend.zig");
const builtins = @import("../../language/builtin.zig");
const definition = @import("../definition.zig");
const doc_signature = @import("../doc/signature.zig");
const doc_markdown = @import("../doc/markdown.zig");
const Query = @import("Query.zig");
const under_cursor = @import("cursor.zig");
const lookup = definition.lookup;
const Target = definition.Target;
const NativeConstant = definition.NativeConstant;
const SyntaxAt = under_cursor.SyntaxAt;

pub const Info = struct {
    signature: []const u8,
    /// Raw Typst doc markup stripped of `///` / `//!`, or null when undocumented.
    doc: ?[]const u8 = null,
};

pub fn inspect(frontend: *const Frontend, arena: std.mem.Allocator, text: []const u8, path: []const u8, byte_offset: usize) !?Info {
    const symbol = try lookup(frontend, arena, text, path, byte_offset);
    const graph_ptr: ?*const ModuleGraph = if (symbol.graph) |*g| g else null;
    if (symbol.target) |target| if (try inspectTarget(arena, graph_ptr, target)) |info| return info;
    const name = symbol.identifier orelse return null;
    const signature = builtins.implicit(name) orelse return null;
    return .{
        .signature = try builtinText(arena, signature),
        .doc = if (signature.doc.len != 0) signature.doc else null,
    };
}

pub fn describe(frontend: *const Frontend, arena: std.mem.Allocator, text: []const u8, path: []const u8, byte_offset: usize) !?[]const u8 {
    const info = try inspect(frontend, arena, text, path, byte_offset) orelse return null;
    if (info.doc) |raw_doc| {
        const md = try doc_markdown.fromTypst(arena, raw_doc);
        return try arena.print("{s}\n\n{s}", .{ info.signature, md });
    }
    return info.signature;
}

fn inspectTarget(arena: std.mem.Allocator, graph: ?*const ModuleGraph, target: Target) !?Info {
    if (target.native) |native| return switch (native) {
        .namespace => |namespace| .{ .signature = try arena.print("{s} — native functions and constants", .{namespace.name()}) },
        .function => |id| blk: {
            const sig = builtins.signature(id);
            break :blk .{ .signature = try nativeFunctionText(arena, sig), .doc = if (sig.doc.len != 0) sig.doc else null };
        },
        .constant => |constant| .{ .signature = try nativeConstantText(arena, constant) },
    };
    if (target.unit.file_value) |value| return .{ .signature = try arena.print("{s}: {s}", .{ target.unit.name, value.valueType().name() }) };
    if (target.module_start) {
        const mod_doc = if (target.unit.script.doc) |span| try parser_doc.extractText(arena, target.unit.source_text, span) else null;
        return .{ .signature = try arena.print("module {s}", .{target.unit.name}), .doc = mod_doc };
    }
    const hide_underscore = if (graph) |g| target.unit != g.units.items[0] else false;
    if (try inspectStatements(arena, graph, target.unit, target.unit.script.statements, target.span, hide_underscore)) |info| return info;
    if (builtins.lookup(target.unit.source_text[target.span.start..target.span.end])) |signature| return .{
        .signature = try builtinText(arena, signature),
        .doc = if (signature.doc.len != 0) signature.doc else null,
    };
    return null;
}

pub fn builtinText(arena: std.mem.Allocator, signature: builtins.Signature) ![]u8 {
    return builtinNamedText(arena, signature, signature.name);
}

fn builtinNamedText(arena: std.mem.Allocator, signature: builtins.Signature, name: []const u8) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    errdefer text.deinit();
    try text.writer.print("fn {s}(", .{name});
    const positional = signature.positional_count;
    for (signature.args[0..positional], 0..) |argument, index| {
        if (index != 0) try text.writer.writeAll(", ");
        if (index < signature.parameter_names.len) try text.writer.print("{s}: ", .{signature.parameter_names[index]});
        try text.writer.print("{s}{s}", .{ argument.name(), if (index >= signature.minimum) "?" else "" });
    }
    if (signature.variadic) |element| {
        if (positional != 0) try text.writer.writeAll(", ");
        try text.writer.print("{s}...", .{element.name()});
    }
    if (positional < signature.args.len) {
        try text.writer.writeAll("; ");
        for (signature.args[positional..], positional..) |argument, index| {
            if (index != positional) try text.writer.writeAll(", ");
            if (index < signature.parameter_names.len) try text.writer.print("{s}: ", .{signature.parameter_names[index]});
            try text.writer.print("{s}?", .{argument.name()});
        }
    }
    try text.writer.print(") -> {s}", .{signature.result.name()});
    return text.toOwnedSlice();
}

pub fn nativeFunctionText(arena: std.mem.Allocator, signature: builtins.Signature) ![]u8 {
    const name = if (signature.namespace) |namespace|
        try arena.print("{s}.{s}", .{ namespace.name(), signature.name })
    else
        signature.name;
    return builtinNamedText(arena, signature, name);
}

pub fn nativeConstantText(arena: std.mem.Allocator, constant: NativeConstant) ![]const u8 {
    const value = builtins.namespaceConstant(constant.namespace, constant.name) orelse return "unknown native constant";
    return switch (value) {
        .number => |number| arena.print("{s}.{s}: number = {d}", .{ constant.namespace.name(), constant.name, number }),
        else => arena.print("{s}.{s}: {s}", .{ constant.namespace.name(), constant.name, value.valueType().name() }),
    };
}

pub fn symbolDetail(arena: std.mem.Allocator, query: Query, identity: ModuleGraph.lexical.Identity) ![]const u8 {
    if (identity.kind == .namespace)
        return arena.print("module {s}", .{query.graph.units.items[identity.module].name});
    if (identity.kind == .builtin) if (builtins.identity(identity.name)) |signature| return nativeFunctionText(arena, signature);
    if (query.targetIdentity(identity)) |target| {
        if (target.native) |native| if (native == .constant) return nativeConstantText(arena, native.constant);
        if (try inspectStatements(arena, query.graph, target.unit, target.unit.script.statements, target.span, true)) |info| return info.signature;
    }
    return "Huak symbol";
}

fn inspectStatements(
    arena: std.mem.Allocator,
    graph: ?*const ModuleGraph,
    unit: *const ModuleGraph.Unit,
    body: []const *ast.Stmt,
    span: ast.Span,
    hide_underscore: bool,
) anyerror!?Info {
    const found = SyntaxAt.find(body, span);
    if (found.node) |node| if (node == .expression and node.expression.value == .comprehension) {
        for (node.expression.value.comprehension.clauses) |clause| if (clause == .for_clause) {
            if (clause.for_clause.name_span.start == span.start)
                return .{ .signature = try arena.print("for {s}", .{clause.for_clause.name}) };
        };
    };
    if (found.statement) |statement| {
        const stmt_doc = if (statement.doc) |doc_span| try parser_doc.extractText(arena, unit.source_text, doc_span) else null;
        switch (statement.value) {
            .structure => |structure| {
                for (structure.fields) |field| if (field.span.start == span.start) {
                    const field_doc = if (field.doc) |d| try parser_doc.extractText(arena, unit.source_text, d) else null;
                    return .{
                        .signature = try doc_signature.formatField(arena, unit.source_text, structure.name, field),
                        .doc = field_doc,
                    };
                };
                return .{
                    .signature = try doc_signature.formatStruct(arena, unit.source_text, statement, hide_underscore),
                    .doc = stmt_doc,
                };
            },
            inline .function, .expand_block => |function| {
                for (function.params) |parameter| if (parameter.span.start == span.start) {
                    return .{ .signature = try formatTypedBinding(arena, unit.source_text, "parameter ", parameter.name, parameter.annotation) };
                };
                return .{ .signature = try doc_signature.formatFunction(arena, unit.source_text, statement), .doc = stmt_doc };
            },
            .assignment => |assignment| return try inspectBinding(arena, graph, unit, span, assignment.name, assignment.annotation, assignment.value, stmt_doc),
            .exported => |exported| if (exported.names.len == 1) {
                return try inspectBinding(arena, graph, unit, span, exported.names[0].name, exported.annotation, exported.value, stmt_doc);
            },
            .parameter => |parameter| return .{
                .signature = try formatTypedBinding(arena, unit.source_text, "param ", parameter.name, parameter.annotation),
                .doc = stmt_doc,
            },
            .precedence_group => |group| return .{
                .signature = try arena.print("precedence {s}", .{group.name}),
                .doc = stmt_doc,
            },
            .for_loop => |loop| if (loop.name_span.start == span.start) return .{ .signature = try arena.print("for {s}", .{loop.name}) },
            else => {},
        }
    }
    return null;
}

fn formatTypedBinding(arena: std.mem.Allocator, source_text: []const u8, prefix: []const u8, name: []const u8, annotation: ?ast.Annotation) ![]u8 {
    if (annotation) |ann| {
        var text: std.Io.Writer.Allocating = .init(arena);
        try text.writer.print("{s}{s}: ", .{ prefix, name });
        try doc_signature.writeAnnotation(&text.writer, source_text, ann);
        return text.toOwnedSlice();
    }
    return arena.print("{s}{s}", .{ prefix, name });
}

fn inspectBinding(
    arena: std.mem.Allocator,
    graph: ?*const ModuleGraph,
    unit: *const ModuleGraph.Unit,
    span: ast.Span,
    name: []const u8,
    annotation: ?ast.Annotation,
    value: ?*const ast.Expr,
    stmt_doc: ?[]const u8,
) !Info {
    if (value) |expr| if (graph) |g| {
        const q: Query = .{ .graph = g, .unit = unit, .token = .{ .kind = .identifier, .span = span }, .name = name };
        if (try doc_signature.formatPartialCall(arena, q, name, expr)) |sig|
            return .{ .signature = sig, .doc = stmt_doc };
    };
    return .{ .signature = try formatTypedBinding(arena, unit.source_text, "", name, annotation), .doc = stmt_doc };
}
