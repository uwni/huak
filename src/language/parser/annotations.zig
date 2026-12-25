//! Type annotation parsing: named types, `typ.module`, single-layer optionals,
//! function types `fn(...) -> R`, inferred `_`, and `type(expr)`.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const Parser = @import("../Parser.zig");
const expressions = @import("expressions.zig");
const typst = @import("typst.zig");
const HeaderScanner = @import("HeaderScanner.zig");

fn parseOptionalSuffix(self: *Parser, start: source.Span, finish: *source.Span, already_optional: bool) !bool {
    if (self.current.kind == .coalesce)
        return self.fail(.join(start, self.current.span), "nested optional type is not allowed", .{});
    if (self.current.kind != .question) return false;
    if (already_optional) return self.fail(.join(start, self.current.span), "nested optional type is not allowed", .{});
    finish.* = self.current.span;
    try self.advance();
    if (self.current.kind == .question or self.current.kind == .coalesce)
        return self.fail(.join(start, self.current.span), "nested optional type is not allowed", .{});
    return true;
}

fn parseFunctionType(self: *Parser, scanner: ?*HeaderScanner) anyerror!ast.Annotation {
    const start = self.current.span;
    try self.advance();
    _ = try self.expect(.lparen, "expected '(' after 'fn' in function type");
    var params: std.ArrayList(ast.FunctionTypeParam) = .empty;
    var optional = false;
    var named = false;
    var saw_variadic = false;
    if (self.current.kind != .rparen) while (true) {
        if (self.current.kind == .semicolon) {
            if (named) return self.fail(self.current.span, "only one ';' separator is allowed in a function type", .{});
            named = true;
            try self.advance();
            if (self.current.kind == .rparen) return self.fail(self.current.span, "expected named parameter after ';'", .{});
        }
        const param_start = self.current.span;
        if (saw_variadic and !named) return self.fail(param_start, "a variadic parameter must be the last positional parameter", .{});
        var param_name: ?[]const u8 = null;
        if (named) {
            const ident = try self.expect(.identifier, "expected named parameter name in function type");
            param_name = self.text(ident);
            for (params.items) |earlier| if (earlier.named) if (earlier.name) |en| if (std.mem.eql(u8, en, param_name.?))
                return self.fail(ident.span, "duplicate named parameter '{s}' in function type", .{param_name.?});
            _ = try self.expect(.colon, "expected ':' after named parameter name in function type");
        } else if (self.current.kind == .identifier and (try self.peek()).kind == .colon) {
            param_name = self.text(self.current);
            try self.advance();
            try self.advance();
        }
        const ann_ptr = try self.allocator.create(ast.Annotation);
        ann_ptr.* = try parseAnnotation(self, scanner);
        var finish = ann_ptr.span;
        const variadic = self.current.kind == .ellipsis;
        if (variadic) {
            if (named) return self.fail(self.current.span, "variadic parameter must appear before ';'", .{});
            finish = self.current.span;
            try self.advance();
            if (self.current.kind == .assign) return self.fail(param_start, "a variadic parameter cannot have a default", .{});
            saw_variadic = true;
        }
        var is_optional = false;
        if (try self.accept(.assign)) {
            const placeholder = try self.expect(.identifier, "expected '_' after '=' in function type");
            if (!std.mem.eql(u8, self.text(placeholder), "_"))
                return self.fail(placeholder.span, "expected '_' after '=' in function type", .{});
            finish = placeholder.span;
            is_optional = true;
            if (!named) optional = true;
        }
        if (!named and !variadic and optional and !is_optional)
            return self.fail(param_start, "required positional parameters cannot follow optional parameters in function type", .{});
        try params.append(self.allocator, .{
            .name = param_name,
            .annotation = ann_ptr,
            .span = .join(param_start, finish),
            .named = named,
            .optional = is_optional,
            .variadic = variadic,
        });
        if (try self.accept(.comma)) {
            if (self.current.kind == .rparen) break;
            continue;
        }
        if (self.current.kind == .semicolon) continue;
        break;
    };
    const closing = try self.expect(.rparen, "expected ')' after function type parameters");
    var finish = closing.span;
    var result_ptr: ?*const ast.Annotation = null;
    if (try self.accept(.arrow)) {
        const res = try self.allocator.create(ast.Annotation);
        res.* = try parseAnnotation(self, scanner);
        finish = res.span;
        result_ptr = res;
    }
    const is_opt = if (result_ptr == null) try parseOptionalSuffix(self, start, &finish, false) else false;
    return .{
        .span = .join(start, finish),
        .optional = is_opt,
        .value = .{ .function = .{ .params = try params.toOwnedSlice(self.allocator), .result = result_ptr } },
    };
}

pub fn parseAnnotation(self: *Parser, scanner: ?*HeaderScanner) anyerror!ast.Annotation {
    self.depth += 1;
    defer self.depth -= 1;
    if (self.depth > ast.max_depth) return self.fail(self.current.span, "type annotation nesting exceeds {d}", .{ast.max_depth});
    if (self.current.kind == .lparen) {
        const start = self.current.span;
        try self.advance();
        var inner = try parseAnnotation(self, scanner);
        var finish = (try self.expect(.rparen, "expected ')' after parenthesized type")).span;
        const outer_opt = try parseOptionalSuffix(self, start, &finish, inner.optional);
        inner.span = .join(start, finish);
        inner.optional = inner.optional or outer_opt;
        return inner;
    }
    if (self.current.kind == .kw_fn) return parseFunctionType(self, scanner);
    if (self.current.kind == .kw_none) {
        const keyword = self.current;
        try self.advance();
        if (self.current.kind == .question or self.current.kind == .coalesce)
            return self.fail(.join(keyword.span, self.current.span), "type 'none' cannot be optional", .{});
        return self.fail(keyword.span, "'none' is a value, not a type; use 'T?' for an optional type", .{});
    }
    if (self.current.kind == .identifier and std.mem.eql(u8, self.text(self.current), "_")) {
        const token = self.current;
        try self.advance();
        if (self.current.kind == .question or self.current.kind == .coalesce)
            return self.fail(.join(token.span, self.current.span), "inferred type '_' cannot be optional", .{});
        return .{ .span = token.span, .value = .inferred };
    }
    if (self.current.kind == .identifier and std.mem.eql(u8, self.text(self.current), "type") and (try self.peek()).kind == .lparen) {
        const start = self.current.span;
        try self.advance();
        var finish: source.Span = undefined;
        const expr = if (scanner) |headers| blk: {
            const placeholder = try headers.skipGroupedExpression();
            finish = placeholder.span;
            break :blk placeholder;
        } else blk: {
            try self.advance();
            const inner = try expressions.expression(self, 0);
            finish = (try self.expect(.rparen, "expected ')' after type(...) expression")).span;
            break :blk inner;
        };
        const is_opt = try parseOptionalSuffix(self, start, &finish, false);
        return .{ .span = .join(start, finish), .optional = is_opt, .value = .{ .type_of = expr } };
    }
    var name: []const u8 = undefined;
    var start: source.Span = undefined;
    var finish: source.Span = undefined;
    if (self.current.kind == .kw_typ) {
        const keyword = self.current;
        const member = try typst.acceptTypMember(self, "module") orelse return self.fail(keyword.span, "expected typ.module", .{});
        try self.advance();
        name = "typ.module";
        start = keyword.span;
        finish = member;
    } else {
        const first = try self.expect(.identifier, "expected a type name");
        name = self.text(first);
        start = first.span;
        finish = first.span;
        while (try self.accept(.dot)) {
            const part = try self.expect(.identifier, "expected a type name after '.'");
            name = try self.allocator.print("{s}.{s}", .{ name, self.text(part) });
            finish = part.span;
        }
    }
    const optional = try parseOptionalSuffix(self, start, &finish, false);
    return .{ .span = .join(start, finish), .optional = optional, .value = .{ .named = name } };
}
