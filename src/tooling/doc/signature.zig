//! Shared signature formatting, default-value source slicing, hidden-field
//! convention, and static `.with(...)` partial-application resolution used by
//! both `huak-lsp` hover and `huak doc`.
const std = @import("std");
const ast = @import("../../language/ast.zig");
const source = @import("../../language/source.zig");
const builtins = @import("../../language/builtin.zig");
const ModuleGraph = @import("../../language/ModuleGraph.zig");
const Query = @import("../definition/Query.zig");
const definition = @import("../definition.zig");
const ungroup = ast.ungroup;

const max_partial_depth = 16;

/// Struct body named fields prefixed with `_` (excluding bare `_`) are hidden
/// from public documentation and default editor completions.
pub fn isHiddenField(name: []const u8) bool {
    return name.len > 1 and name[0] == '_';
}

pub fn writeDefault(writer: *std.Io.Writer, source_text: []const u8, span: source.Span) !void {
    try ast.writeCompactSnippet(writer, source_text, span, ast.max_compact_snippet_bytes);
}

pub fn builtinText(arena: std.mem.Allocator, signature: builtins.Signature) ![]u8 {
    return formatPartialBuiltin(arena, signature.name, signature, 0, &.{});
}

pub fn nativeFunctionText(arena: std.mem.Allocator, signature: builtins.Signature) ![]u8 {
    const name = if (signature.namespace) |namespace|
        try arena.print("{s}.{s}", .{ namespace.name(), signature.name })
    else
        signature.name;
    return formatPartialBuiltin(arena, name, signature, 0, &.{});
}

pub fn nativeConstantText(arena: std.mem.Allocator, constant: definition.NativeConstant) ![]const u8 {
    const value = builtins.namespaceConstant(constant.namespace, constant.name) orelse return "unknown native constant";
    return switch (value) {
        .number => |number| arena.print("{s}.{s}: number = {d}", .{ constant.namespace.name(), constant.name, number }),
        else => arena.print("{s}.{s}: {s}", .{ constant.namespace.name(), constant.name, value.valueType().name() }),
    };
}

pub fn formatFunction(arena: std.mem.Allocator, source_text: []const u8, statement: *const ast.Stmt) ![]u8 {
    const keyword = if (statement.value == .expand_block) "expand_block" else "fn";
    const info = switch (statement.value) {
        inline .function, .expand_block => |value| .{ .name = value.name, .params = value.params, .result = value.result },
        else => unreachable,
    };
    return formatAstCallable(arena, source_text, keyword, info.name, info.params, info.result, 0, &.{});
}

pub fn formatStruct(arena: std.mem.Allocator, source_text: []const u8, statement: *const ast.Stmt, hide_underscore: bool) ![]u8 {
    const structure = statement.value.structure;
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("struct {s}", .{structure.name});
    if (structure.positional_count != 0) {
        try text.writer.writeByte('(');
        for (structure.fields[0..structure.positional_count], 0..) |field, index| {
            if (index != 0) try text.writer.writeAll(", ");
            try writeFieldDecl(&text.writer, source_text, field);
        }
        try text.writer.writeByte(')');
    }
    for (structure.fields[structure.positional_count..]) |field| {
        if (hide_underscore and isHiddenField(field.name)) continue;
        try text.writer.writeAll("\n    ");
        try writeFieldDecl(&text.writer, source_text, field);
    }
    try text.writer.writeAll("\nend");
    return text.toOwnedSlice();
}

pub fn formatField(arena: std.mem.Allocator, source_text: []const u8, struct_name: []const u8, field: ast.RecordField) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("{s}.{s}: ", .{ struct_name, field.name });
    try field.annotation.writeSource(&text.writer, source_text);
    return text.toOwnedSlice();
}

/// Statically resolve chained `callee.with(...)` partial applications (including
/// through intermediate bindings) and format the remaining signature with original
/// parameter names and default expressions intact.
pub fn formatPartialCall(arena: std.mem.Allocator, query: Query, alias_name: []const u8, expr: *const ast.Expr) !?[]u8 {
    const partial = try resolvePartial(arena, query, expr) orelse return null;
    const target = partial.target;
    const bound = partial.positional;
    const names = partial.named;
    if (target.native) |native| if (native == .function) {
        return try formatPartialBuiltin(arena, alias_name, builtins.signature(native.function), bound, names);
    };
    const stmt = Query.statementForTarget(target) orelse return null;
    return switch (stmt.value) {
        .function => |func| try formatAstCallable(arena, target.unit.source_text, "fn", alias_name, func.params, func.result, bound, names),
        .structure => |structure| try formatPartialStruct(arena, target.unit.source_text, alias_name, structure, bound, names),
        else => null,
    };
}

pub const Partial = struct {
    target: definition.Target,
    positional: usize,
    named: []const []const u8,
};

pub fn resolvePartial(arena: std.mem.Allocator, query: Query, expr: *const ast.Expr) !?Partial {
    var bound_named: std.ArrayList([]const u8) = .empty;
    return resolvePartialInner(arena, query, expr, 0, &bound_named, 0);
}

fn resolvePartialInner(
    arena: std.mem.Allocator,
    query: Query,
    expr: *const ast.Expr,
    initial_positional: usize,
    bound_named: *std.ArrayList([]const u8),
    depth: usize,
) anyerror!?Partial {
    if (depth >= max_partial_depth) return null;
    var bound_positional = initial_positional;
    var current = ungroup(expr);
    var saw_with = depth > 0;
    while (current.value == .call) {
        const call = current.value.call;
        if (!call.dot or !std.mem.eql(u8, call.name, "with") or call.args.len == 0) break;
        saw_with = true;
        for (call.args[1..], 1..) |_, i| {
            const label = if (i < call.argument_names.len) call.argument_names[i] else null;
            if (label) |name| {
                try bound_named.append(arena, name);
            } else {
                bound_positional += 1;
            }
        }
        current = ungroup(call.args[0]);
    }
    if (!saw_with) return null;

    const target = resolveCalleeExpr(query, current) orelse return null;
    const result: Partial = .{ .target = target, .positional = bound_positional, .named = bound_named.items };
    if (target.native) |native| return if (native == .function) result else null;
    const stmt = Query.statementForTarget(target) orelse return null;
    return switch (stmt.value) {
        .function, .structure => result,
        .exported => |exp| if (exp.value) |inner|
            try resolvePartialInner(arena, query.inUnit(target.unit), inner, bound_positional, bound_named, depth + 1)
        else
            null,
        .assignment => |assign| try resolvePartialInner(arena, query.inUnit(target.unit), assign.value, bound_positional, bound_named, depth + 1),
        else => null,
    };
}

pub fn resolveCalleeExpr(query: Query, expr: *const ast.Expr) ?definition.Target {
    return switch (expr.value) {
        .name => |name| {
            if (query.named(name, expr.span.start, .callable) orelse query.named(name, expr.span.start, .value)) |target| return target;
            const sig = builtins.implicit(name) orelse return null;
            return .{ .unit = query.unit, .span = expr.span, .native = .{ .function = sig.id } };
        },
        .member => |member| {
            const object = ungroup(member.object);
            if (query.namespaceReceiver(object)) |id| return query.public(id, member.name);
            if (query.defaultNamespaceReceiver(object)) |ns| {
                if (builtins.namespaceLookup(ns, member.name)) |sig|
                    return .{ .unit = query.unit, .span = expr.span, .native = .{ .function = sig.id } };
            }
            return null;
        },
        else => null,
    };
}

fn isBound(names: []const []const u8, name: []const u8) bool {
    for (names) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn writeFieldDecl(writer: *std.Io.Writer, source_text: []const u8, field: ast.RecordField) !void {
    try writer.print("{s}: ", .{field.name});
    try field.annotation.writeSource(writer, source_text);
    if (field.default) |def| {
        try writer.writeAll(" = ");
        try writeDefault(writer, source_text, def.span);
    }
}

fn formatAstCallable(
    arena: std.mem.Allocator,
    source_text: []const u8,
    keyword: []const u8,
    name: []const u8,
    params: []const ast.Parameter,
    result: ?ast.Annotation,
    bound_positional: usize,
    bound_named: []const []const u8,
) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("{s} {s}(", .{ keyword, name });
    var pos_index: usize = 0;
    var emitted_any = false;
    var emitted_semi = false;
    for (params) |parameter| {
        if (!parameter.named and !parameter.variadic) {
            const skip = pos_index < bound_positional;
            pos_index += 1;
            if (skip) continue;
        }
        if (parameter.named) {
            if (isBound(bound_named, parameter.name)) continue;
            if (!emitted_semi) {
                emitted_semi = true;
                try text.writer.writeAll("; ");
            } else {
                try text.writer.writeAll(", ");
            }
        } else if (emitted_any) {
            try text.writer.writeAll(", ");
        }
        emitted_any = true;
        try text.writer.writeAll(parameter.name);
        if (parameter.annotation) |ann| {
            try text.writer.writeAll(": ");
            try ann.writeSource(&text.writer, source_text);
        }
        if (parameter.variadic) try text.writer.writeAll("...");
        if (parameter.default) |def| {
            try text.writer.writeAll(" = ");
            try writeDefault(&text.writer, source_text, def.span);
        }
    }
    try text.writer.writeByte(')');
    if (result) |ann| {
        try text.writer.writeAll(" -> ");
        try ann.writeSource(&text.writer, source_text);
    } else if (std.mem.eql(u8, keyword, "fn")) {
        try text.writer.writeAll(" -> unit");
    }
    return text.toOwnedSlice();
}

fn formatPartialStruct(
    arena: std.mem.Allocator,
    source_text: []const u8,
    alias_name: []const u8,
    structure: @FieldType(@FieldType(ast.Stmt, "value"), "structure"),
    bound_positional: usize,
    bound_named: []const []const u8,
) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("fn {s}(", .{alias_name});
    var emitted_any = false;
    const pos_fields = structure.fields[0..structure.positional_count];
    const start_pos = @min(bound_positional, pos_fields.len);
    for (pos_fields[start_pos..]) |field| {
        if (emitted_any) try text.writer.writeAll(", ");
        emitted_any = true;
        try writeFieldDecl(&text.writer, source_text, field);
    }
    var emitted_semi = false;
    for (structure.fields[structure.positional_count..]) |field| {
        if (isHiddenField(field.name) or isBound(bound_named, field.name)) continue;
        if (!emitted_semi) {
            emitted_semi = true;
            try text.writer.writeAll("; ");
        } else {
            try text.writer.writeAll(", ");
        }
        try writeFieldDecl(&text.writer, source_text, field);
    }
    try text.writer.print(") -> {s}", .{structure.name});
    return text.toOwnedSlice();
}

pub fn formatPartialBuiltin(
    arena: std.mem.Allocator,
    alias_name: []const u8,
    sig: builtins.Signature,
    bound_positional: usize,
    bound_named: []const []const u8,
) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("fn {s}(", .{alias_name});
    var emitted_any = false;
    const start_pos = @min(bound_positional, sig.positional_count);
    for (sig.args[start_pos..sig.positional_count], start_pos..) |arg, idx| {
        if (emitted_any) try text.writer.writeAll(", ");
        emitted_any = true;
        if (idx < sig.parameter_names.len) try text.writer.print("{s}: ", .{sig.parameter_names[idx]});
        try text.writer.print("{s}{s}", .{ arg.name(), if (idx >= sig.minimum) " = _" else "" });
    }
    if (sig.variadic) |elem| {
        if (emitted_any) try text.writer.writeAll(", ");
        try text.writer.print("{s}...", .{elem.name()});
    }
    var emitted_semi = false;
    for (sig.args[sig.positional_count..], sig.positional_count..) |arg, idx| {
        const param_name = if (idx < sig.parameter_names.len) sig.parameter_names[idx] else null;
        if (param_name) |n| if (isBound(bound_named, n)) continue;
        if (!emitted_semi) {
            emitted_semi = true;
            try text.writer.writeAll("; ");
        } else {
            try text.writer.writeAll(", ");
        }
        if (param_name) |n| try text.writer.print("{s}: ", .{n});
        try text.writer.print("{s} = _", .{arg.name()});
    }
    try text.writer.print(") -> {s}", .{sig.result.name()});
    return text.toOwnedSlice();
}

pub fn formatPrecedence(arena: std.mem.Allocator, group: @FieldType(@FieldType(ast.Stmt, "value"), "precedence_group")) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("precedence {s}", .{group.name});
    for (group.relations) |rel| {
        try out.writer.print("\n    {s} ", .{@tagName(rel.direction)});
        if (rel.target.namespace) |ns| try out.writer.print("{s}.", .{ns});
        try out.writer.writeAll(rel.target.name);
    }
    try out.writer.print("\n    associativity {s}\nend", .{@tagName(group.associativity)});
    return out.toOwnedSlice();
}

pub fn formatParam(arena: std.mem.Allocator, source_text: []const u8, param: @FieldType(@FieldType(ast.Stmt, "value"), "parameter")) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("param {s}", .{param.name});
    if (param.annotation) |ann| {
        try out.writer.writeAll(": ");
        try ann.writeSource(&out.writer, source_text);
    }
    if (param.default) |def| {
        try out.writer.writeAll(" = ");
        try writeDefault(&out.writer, source_text, def.span);
    }
    return out.toOwnedSlice();
}

pub fn formatMixfixForms(arena: std.mem.Allocator, forms: ModuleGraph.lexical.Forms, param_names: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (forms) |role| for (role) |form| {
        try list.append(arena, try formatOneMixfix(arena, form.*, param_names));
    };
    return list.toOwnedSlice(arena);
}

pub fn formatOneMixfix(arena: std.mem.Allocator, form: ast.MixfixForm, param_names: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var slot: usize = 0;
    if (form.leading) {
        if (slot < param_names.len) try out.writer.print("<{s}> ", .{param_names[slot]}) else try out.writer.writeAll("_ ");
        slot += 1;
    }
    try out.writer.writeAll(form.head);
    for (form.parts) |part| {
        try out.writer.writeByte(' ');
        if (part) |word| {
            try out.writer.writeAll(word);
        } else {
            if (slot < param_names.len) try out.writer.print("<{s}>", .{param_names[slot]}) else try out.writer.writeByte('_');
            slot += 1;
        }
    }
    return out.toOwnedSlice();
}
