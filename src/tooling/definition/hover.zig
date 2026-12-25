//! Hover text, and the symbol summaries completion items reuse as detail.
const std = @import("std");
const ast = @import("../../language/ast.zig");
const ModuleGraph = @import("../../language/ModuleGraph.zig");
const Frontend = @import("../Frontend.zig");
const builtins = @import("../../language/builtin.zig");
const definition = @import("../definition.zig");
const Query = @import("Query.zig");
const under_cursor = @import("cursor.zig");
const lookup = definition.lookup;
const Target = definition.Target;
const NativeConstant = definition.NativeConstant;
const SyntaxAt = under_cursor.SyntaxAt;

pub fn describe(frontend: *const Frontend, arena: std.mem.Allocator, text: []const u8, path: []const u8, byte_offset: usize) !?[]const u8 {
    const symbol = try lookup(frontend, arena, text, path, byte_offset);
    if (symbol.target) |target| if (try describeTarget(arena, target)) |detail| return detail;
    const name = symbol.identifier orelse return null;
    const signature = builtins.implicit(name) orelse return null;
    return try builtinText(arena, signature);
}

fn describeTarget(arena: std.mem.Allocator, target: Target) !?[]const u8 {
    if (target.native) |native| return switch (native) {
        .namespace => |namespace| try arena.print("{s} — native functions and constants", .{namespace.name()}),
        .function => |id| try nativeFunctionText(arena, builtins.signature(id)),
        .constant => |constant| try nativeConstantText(arena, constant),
    };
    if (target.unit.file_value) |value| return try arena.print("{s}: {s}", .{ target.unit.name, value.valueType().name() });
    if (target.module_start) return try arena.print("module {s}", .{target.unit.name});
    if (try describeStatements(arena, target.unit.script.statements, target.span)) |detail| return detail;
    if (builtins.lookup(target.unit.source_text[target.span.start..target.span.end])) |signature| return try builtinText(arena, signature);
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

pub fn nativeFunctionText(arena: std.mem.Allocator, signature: builtins.Signature) ![]const u8 {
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
        if (try describeStatements(arena, target.unit.script.statements, target.span)) |detail| return detail;
    }
    return "Huak symbol";
}

fn describeStatements(arena: std.mem.Allocator, body: []const *ast.Stmt, span: ast.Span) anyerror!?[]const u8 {
    const found = SyntaxAt.find(body, span);
    if (found.node) |node| if (node == .expression and node.expression.value == .comprehension) {
        for (node.expression.value.comprehension.clauses) |clause| if (clause == .for_clause) {
            if (clause.for_clause.name_span.start == span.start)
                return try arena.print("for {s}", .{clause.for_clause.name});
        };
    };
    if (found.statement) |statement| {
        switch (statement.value) {
            .structure => |structure| {
                for (structure.fields) |field| if (field.span.start == span.start)
                    return try arena.print("{s}.{s}: {f}", .{ structure.name, field.name, field.annotation });
                var text: std.Io.Writer.Allocating = .init(arena);
                try text.writer.print("struct {s}", .{structure.name});
                if (structure.positional_count != 0) {
                    try text.writer.writeByte('(');
                    for (structure.fields[0..structure.positional_count], 0..) |field, index| {
                        if (index != 0) try text.writer.writeAll(", ");
                        try text.writer.print("{s}: {f}{s}", .{ field.name, field.annotation, if (field.default != null) " = …" else "" });
                    }
                    try text.writer.writeByte(')');
                }
                for (structure.fields[structure.positional_count..]) |field|
                    try text.writer.print("\n    {s}: {f}{s}", .{ field.name, field.annotation, if (field.default != null) " = …" else "" });
                try text.writer.writeAll("\nend");
                return try text.toOwnedSlice();
            },
            inline .function, .expand_block => |function| {
                for (function.params) |parameter| if (parameter.span.start == span.start) {
                    return if (parameter.annotation) |ann|
                        try arena.print("parameter {s}: {f}", .{ parameter.name, ann })
                    else
                        try arena.print("parameter {s}", .{parameter.name});
                };
                return try functionText(arena, statement);
            },
            .assignment => |assignment| return if (assignment.annotation) |annotation_|
                try arena.print("{s}: {f}", .{ assignment.name, annotation_ })
            else
                try arena.dupe(u8, assignment.name),
            .parameter => |parameter| return if (parameter.annotation) |annotation_|
                try arena.print("param {s}: {f}", .{ parameter.name, annotation_ })
            else
                try arena.print("param {s}", .{parameter.name}),
            .for_loop => |loop| if (loop.name_span.start == span.start) return try arena.print("for {s}", .{loop.name}),
            else => {},
        }
    }
    return null;
}

pub fn functionText(arena: std.mem.Allocator, statement: *const ast.Stmt) ![]const u8 {
    const function = switch (statement.value) {
        inline .function, .expand_block => |value| .{ .name = value.name, .params = value.params, .result = value.result },
        else => unreachable,
    };
    var text: std.Io.Writer.Allocating = .init(arena);
    try text.writer.print("{s} {s}(", .{ if (statement.value == .expand_block) "expand_block" else "fn", function.name });
    var in_named = false;
    for (function.params, 0..) |parameter, index| {
        if (parameter.named and !in_named) {
            in_named = true;
            try text.writer.writeAll("; ");
        } else if (index != 0) {
            try text.writer.writeAll(", ");
        }
        if (parameter.annotation) |ann| {
            try text.writer.print("{s}: {f}{s}{s}", .{ parameter.name, ann, if (parameter.variadic) "..." else "", if (parameter.default != null) " = …" else "" });
        } else {
            try text.writer.print("{s}{s}{s}", .{ parameter.name, if (parameter.variadic) "..." else "", if (parameter.default != null) " = …" else "" });
        }
    }
    if (function.result) |annotation_| try text.writer.print(") -> {f}", .{annotation_}) else try text.writer.writeAll(") -> unit");
    return text.toOwnedSlice();
}
