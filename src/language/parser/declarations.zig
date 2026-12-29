//! Declarations and type annotations: functions and block expansions, records, script parameters and exports.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const source = @import("../source.zig");
const Parser = @import("../Parser.zig");
const statements = @import("statements.zig");
const expressions = @import("expressions.zig");
const annotations = @import("annotations.zig");
const doc = @import("doc.zig");
const HeaderScanner = @import("HeaderScanner.zig");

pub const FunctionParams = struct { name: []const u8, params: []const ast.Parameter, span: source.Span };
const FunctionHeader = struct { name: []const u8, params: []const ast.Parameter, result: ?ast.Annotation, span: source.Span };

/// `fn` or `expand_block`: a header, a body and `end`.
pub fn functionDeclaration(self: *Parser) anyerror!*ast.Stmt {
    const start = self.current.span;
    const expanding = self.current.kind == .kw_expand_block;
    const header = try functionHeader(self, null);
    const prev_doc = self.doc_context;
    self.doc_context = if (expanding) .expand_block else .inner;
    defer self.doc_context = prev_doc;
    const body_ = try statements.body(self);
    const finish = try self.expect(.kw_end, "expected 'end' for function");
    if (expanding) {
        var insertions = struct {
            allocator: std.mem.Allocator,
            count: usize = 0,
            pub fn enter(visitor: *@This(), node: ast_walk.Node) !bool {
                if (node == .statement and node.statement.value == .insertion) visitor.count += 1;
                return true;
            }
        }{ .allocator = self.allocator };
        try ast_walk.walkStatements(&insertions, body_);
        if (insertions.count != 1) return self.fail(start, "expand_block requires exactly one '...' insertion", .{});
        const declaration = try self.createStmt(.join(start, finish.span), .{ .expand_block = .{ .name = header.name, .params = header.params, .result = header.result, .body = body_ } });
        if (self.headers) |headers| for (headers.expansions) |entry| if (entry.statement.span.start == start.start) {
            entry.statement.* = declaration.*;
            return entry.statement;
        };
        return declaration;
    }
    return self.createStmt(.join(start, finish.span), .{ .function = .{ .name = header.name, .params = header.params, .result = header.result, .body = body_ } });
}

/// `param name: Type = default`; either part may be left out, not both.
pub fn scriptParameter(self: *Parser) anyerror!*ast.Stmt {
    const start = self.current.span;
    try self.advance();
    const name = try self.expect(.identifier, "expected parameter name");
    const annotation = if (try self.accept(.colon)) try annotations.parseAnnotation(self, null) else null;
    const default = if (try self.accept(.assign)) try expressions.expression(self, 0) else null;
    if (annotation == null and default == null) return self.fail(name.span, "script parameters need a type annotation or constant default", .{});
    return self.createStmt(.join(start, if (default) |value| value.span else annotation.?.span), .{ .parameter = .{ .name = self.text(name), .annotation = annotation, .default = default } });
}

/// `export` of a declaration, or of names with an optional initializer.
pub fn exportStatement(self: *Parser) anyerror!*ast.Stmt {
    const start = self.current.span;
    try self.advance();
    if (self.current.kind == .kw_fn or self.current.kind == .kw_struct or self.current.kind == .kw_expand_block or self.current.kind == .kw_precedence or self.current.kind == .kw_import) {
        const declaration = try statements.statement(self);
        switch (declaration.value) {
            .function => |*value| value.exported = true,
            .structure => |*value| value.exported = true,
            .expand_block => |*value| value.exported = true,
            .precedence_group => |*value| value.exported = true,
            .imported => |*value| value.exported = true,
            else => unreachable,
        }
        declaration.span.start = start.start;
        return declaration;
    }
    var names: std.ArrayList(ast.ExportName) = .empty;
    const name = try self.expect(.identifier, "expected an exported name");
    try names.append(self.allocator, .{ .name = self.text(name), .span = name.span });
    while (try self.accept(.comma)) {
        while (self.current.kind == .newline) try self.advance();
        const next = try self.expect(.identifier, "expected an exported name after ','");
        try names.append(self.allocator, .{ .name = self.text(next), .span = next.span });
    }
    var annotation: ?ast.Annotation = null;
    var value: ?*ast.Expr = null;
    if (self.current.kind == .colon or self.current.kind == .declare) {
        if (names.items.len != 1) return self.fail(self.current.span, "an initialized export cannot contain multiple names", .{});
        if (try self.accept(.colon)) {
            annotation = try annotations.parseAnnotation(self, null);
            if (self.current.kind != .declare) return self.fail(self.current.span, "expected ':=' after variable annotation", .{});
        }
        try self.advance();
        value = try statements.initializer(self, name.span);
        if (self.current.kind == .comma) return self.fail(self.current.span, "an initialized export cannot contain multiple names", .{});
    }
    return self.createStmt(.join(start, if (value) |expression_| expression_.span else names.items[names.items.len - 1].span), .{ .exported = .{ .names = try names.toOwnedSlice(self.allocator), .annotation = annotation, .value = value } });
}

/// Parse `fn|expand_block name(params...)` through `)`. Callers that build
/// lexical scopes (HeaderScanner) open the function scope and register its
/// parameters before calling `functionResult` so `-> type(...)` sees them in
/// strict preorder.
pub fn functionParams(self: *Parser, scanner: ?*HeaderScanner) !FunctionParams {
    const start = self.current.span;
    const expanding = self.current.kind == .kw_expand_block;
    try self.advance();
    const name = try self.expect(.identifier, "expected function name");
    _ = try self.expect(.lparen, "expected '(' after function name");
    var params: std.ArrayList(ast.Parameter) = .empty;
    var optional = false;
    var named = false;
    var saw_variadic = false;
    if (self.current.kind != .rparen) while (true) {
        if (self.current.kind == .semicolon) {
            if (named) return self.fail(self.current.span, "only one ';' separator is allowed in a parameter list", .{});
            named = true;
            try self.advance();
            if (self.current.kind == .rparen) return self.fail(self.current.span, "expected named parameter after ';'", .{});
        }
        const param = try self.expect(.identifier, "expected parameter name");
        if (saw_variadic and !named) return self.fail(param.span, "a variadic parameter must be the last positional parameter", .{});
        const param_name = self.text(param);
        for (params.items) |earlier| if (std.mem.eql(u8, earlier.name, param_name))
            return self.fail(param.span, "duplicate parameter '{s}'", .{param_name});
        const annotation: ?ast.Annotation = if (try self.accept(.colon))
            try annotations.parseAnnotation(self, scanner)
        else if (self.current.kind == .ellipsis)
            .{ .span = param.span, .value = .{ .named = "any" } }
        else if (expanding)
            return self.fail(param.span, "fixed expand_block parameters need a type annotation", .{})
        else
            null;
        var finish = if (annotation) |ann| ann.span else param.span;
        const variadic = self.current.kind == .ellipsis;
        if (variadic) {
            if (named) return self.fail(self.current.span, "variadic parameter must appear before ';'", .{});
            finish = self.current.span;
            try self.advance();
            if (self.current.kind == .assign) return self.fail(param.span, "a variadic parameter cannot have a default", .{});
            if (self.current.kind != .rparen and self.current.kind != .semicolon and self.current.kind != .comma)
                return self.fail(self.current.span, "a variadic parameter must be the last positional parameter", .{});
            saw_variadic = true;
        }
        const default = if (try self.accept(.assign)) value: {
            if (!named) optional = true;
            const value = if (scanner) |headers| try headers.defaultExpression() else try expressions.expression(self, 0);
            finish = value.span;
            break :value value;
        } else null;
        if (!named and !variadic and optional and default == null)
            return self.fail(param.span, "required positional parameters cannot follow parameters with defaults", .{});
        try params.append(self.allocator, .{ .name = param_name, .annotation = annotation, .span = .join(param.span, finish), .variadic = variadic, .named = named, .default = default });
        if (try self.accept(.comma)) {
            if (self.current.kind == .rparen) break;
            continue;
        }
        if (self.current.kind == .semicolon) continue;
        break;
    };
    const closing = try self.expect(.rparen, "expected ')' after parameters");
    return .{ .name = self.text(name), .params = try params.toOwnedSlice(self.allocator), .span = .join(start, closing.span) };
}

pub fn functionResult(self: *Parser, scanner: ?*HeaderScanner) !?ast.Annotation {
    return if (try self.accept(.arrow)) try annotations.parseAnnotation(self, scanner) else null;
}

pub fn functionHeader(self: *Parser, scanner: ?*HeaderScanner) !FunctionHeader {
    const head = try functionParams(self, scanner);
    const result = try functionResult(self, scanner);
    return .{ .name = head.name, .params = head.params, .result = result, .span = if (result) |ann| .join(head.span, ann.span) else head.span };
}

pub fn positionalStructFields(self: *Parser, scanner: ?*HeaderScanner, fields: *std.ArrayList(ast.RecordField)) !usize {
    if (!try self.accept(.lparen)) return 0;
    if (self.current.kind == .rparen)
        return self.fail(self.current.span, "expected at least one positional field inside '()'", .{});
    var optional = false;
    while (true) {
        if (self.current.kind == .module_doc_comment)
            return self.fail(self.current.span, "module doc comments ('//!') are only allowed at the top of a file", .{});
        const field_doc = try doc.parseDocComment(self, .field);
        if (self.current.kind == .semicolon)
            return self.fail(self.current.span, "named struct fields belong in the struct body, not after ';' in '()'", .{});
        const field = try self.expect(.identifier, "expected a typed struct field");
        const field_name = self.text(field);
        for (fields.items) |earlier| if (std.mem.eql(u8, earlier.name, field_name))
            return self.fail(field.span, "duplicate struct field '{s}'", .{earlier.name});
        _ = try self.expect(.colon, "struct fields need an explicit type annotation");
        const annotation = try annotations.parseAnnotation(self, scanner);
        var finish = annotation.span;
        const default = if (try self.accept(.assign)) value: {
            optional = true;
            const value = if (scanner) |headers| try headers.defaultExpression() else try expressions.expression(self, 0);
            finish = value.span;
            break :value value;
        } else null;
        if (optional and default == null)
            return self.fail(field.span, "required positional fields cannot follow fields with defaults", .{});
        try fields.append(self.allocator, .{ .name = field_name, .annotation = annotation, .default = default, .span = .join(field.span, finish), .doc = field_doc });
        if (try self.accept(.comma)) {
            if (self.current.kind == .rparen) break;
            continue;
        }
        if (self.current.kind == .semicolon)
            return self.fail(self.current.span, "named struct fields belong in the struct body, not after ';' in '()'", .{});
        break;
    }
    _ = try self.expect(.rparen, "expected ')' after positional struct fields");
    return fields.items.len;
}

pub fn structure(self: *Parser) !*ast.Stmt {
    const start = (try self.expect(.kw_struct, "expected 'struct'")).span;
    const name = try self.expect(.identifier, "expected struct name");
    var fields: std.ArrayList(ast.RecordField) = .empty;
    const positional_count = try positionalStructFields(self, null, &fields);
    try self.separators();
    while (self.current.kind != .kw_end) {
        if (self.current.kind == .eof) return self.fail(self.current.span, "expected 'end' for struct", .{});
        if (self.current.kind == .module_doc_comment)
            return self.fail(self.current.span, "module doc comments ('//!') are only allowed at the top of a file", .{});
        const field_doc = try doc.parseDocComment(self, .field);
        const field = try self.expect(.identifier, "expected a typed struct field");
        for (fields.items) |earlier| if (std.mem.eql(u8, earlier.name, self.text(field)))
            return self.fail(field.span, "duplicate struct field '{s}'", .{earlier.name});
        _ = try self.expect(.colon, "struct fields need an explicit type annotation");
        const annotation = try annotations.parseAnnotation(self, null);
        const default = if (try self.accept(.assign)) try expressions.expression(self, 0) else null;
        try fields.append(self.allocator, .{ .name = self.text(field), .annotation = annotation, .default = default, .span = .join(field.span, if (default) |value| value.span else annotation.span), .doc = field_doc });
        if (self.current.kind != .kw_end and self.current.kind != .newline and self.current.kind != .semicolon)
            return self.fail(self.current.span, "expected a newline or ';' between struct fields", .{});
        try self.separators();
    }
    const finish = try self.expect(.kw_end, "expected 'end' for struct");
    return self.createStmt(.join(start, finish.span), .{ .structure = .{ .name = self.text(name), .fields = try fields.toOwnedSlice(self.allocator), .positional_count = positional_count } });
}
