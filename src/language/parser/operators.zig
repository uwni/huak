//! User-defined operator syntax: precedence groups, mixfix templates, mixfix lookup and argument parsing.
const std = @import("std");
const Lexer = @import("../Lexer.zig");
const ast = @import("../ast.zig");
const units = @import("../../drawing/units.zig");
const Parser = @import("../Parser.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const MixfixLookup = Parser.MixfixLookup;
const ScopeId = Parser.ScopeId;
const callHead = calls.callHead;

pub fn mixfixBinding(self: *Parser) !*ast.Stmt {
    const start = self.current.span;
    try self.advance();
    _ = try self.expect(.lparen, "expected '(' before mixfix target");
    const target = try operatorName(self);
    _ = try self.expect(.rparen, "expected ')' after mixfix target");
    const leading = self.current.kind == .identifier and std.mem.eql(u8, self.text(self.current), "_");
    if (leading) try self.advance();
    const head = try templateToken(self);
    if (std.mem.eql(u8, self.text(head), "_")) return self.fail(head.span, "expected a mixfix word or symbol before the next argument", .{});
    var parts: std.ArrayList(?[]const u8) = .empty;
    while (self.current.kind != .kw_in) {
        while (self.current.kind == .newline) try self.advance();
        if (self.current.kind == .kw_in) break;
        if (parts.items.len == ast.MixfixForm.max_parts) return self.fail(self.current.span, "mixfix template exceeds {d} parts", .{ast.MixfixForm.max_parts});
        const token = try templateToken(self);
        const word = self.text(token);
        if (std.mem.eql(u8, word, "_")) {
            if (parts.items.len != 0 and parts.items[parts.items.len - 1] == null)
                return self.fail(token.span, "mixfix arguments must be preceded by a word", .{});
            try parts.append(self.allocator, null);
        } else {
            try parts.append(self.allocator, word);
        }
    }
    if (parts.items.len == 0 or parts.items[parts.items.len - 1] != null)
        return self.fail(self.current.span, "mixfix template must end with an '_' argument", .{});
    try self.advance();
    while (self.current.kind == .newline) try self.advance();
    const group = try operatorName(self);
    return self.createStmt(.join(start, group.span), .{ .mixfix_binding = .{ .target = target, .form = .{ .head = self.text(head), .parts = try parts.toOwnedSlice(self.allocator), .group = group, .leading = leading } } });
}

fn templateToken(self: *Parser) !Lexer.Token {
    const token = self.current;
    if (token.kind != .identifier and !Lexer.isOperator(token.kind))
        return self.fail(token.span, "expected a mixfix word, symbol or '_' argument", .{});
    if (units.unitNamed(self.text(token)) != null)
        return self.fail(token.span, "unit '{s}' cannot be a mixfix word", .{self.text(token)});
    try self.advance();
    return token;
}

/// The templates that can start a call at this head, or null if none can.
pub fn mixfixName(self: *Parser, current: Lexer.Token, name: ast.OperatorName, leading: bool, symbolic: bool) !?[]const MixfixLookup.Binding {
    if (!leading and (!startsOperand(current.kind) or (!symbolic and current.kind == .lparen and current.span.start == name.span.end))) return null;
    const found = if (self.options.mixfix) |lookup| try lookup.lookup(name, leading) else try declared(self, name, leading);
    var alternatives: std.ArrayList(MixfixLookup.Binding) = .empty;
    for (found) |binding| {
        const form = binding.form;
        if (form.leading != leading or form.parts.len == 0 or form.parts.len > ast.MixfixForm.max_parts or form.parts[form.parts.len - 1] != null)
            return self.fail(name.span, "invalid mixfix template", .{});
        for (form.parts, 0..) |part, index| {
            if (part == null and index != 0 and form.parts[index - 1] == null) return self.fail(name.span, "invalid mixfix template", .{});
        }
        // A head followed by a word is a call only when that word comes next.
        if (form.parts[0]) |word| {
            if (!leading and !std.mem.eql(u8, self.text(current), word)) continue;
        }
        try alternatives.append(self.allocator, binding);
    }
    if (alternatives.items.len == 0) return null;
    return alternatives.items;
}

/// Without a module graph: the declarations of the innermost scope that has
/// any for this head and role, as an inner scope's templates hide the outer.
fn declared(self: *Parser, name: ast.OperatorName, leading: bool) ![]const MixfixLookup.Binding {
    if (name.namespace != null) return &.{};
    const headers = self.headers orelse return &.{};
    var found: std.ArrayList(MixfixLookup.Binding) = .empty;
    var scope: ?ScopeId = headers.scopeAt(name.span.start);
    while (scope) |id| : (scope = headers.scopes[id].parent) {
        for (headers.operators) |declaration| {
            if (declaration.scope != id or declaration.statement.value != .mixfix_binding) continue;
            const binding = &declaration.statement.value.mixfix_binding;
            if (binding.form.leading == leading and std.mem.eql(u8, binding.form.head, name.name))
                try found.append(self.allocator, .{ .form = binding.form, .target = binding.target.name, .qualified = if (binding.target.namespace != null) binding else null });
        }
        if (found.items.len != 0) break;
    }
    return found.items;
}

/// Reads one call. Templates sharing the head read alike until they part at
/// a word, so each argument ends at the next word of any template still in
/// play, and the word found there decides between them.
pub fn mixfixCall(self: *Parser, head: ast.OperatorName, found: []const MixfixLookup.Binding, left: ?*ast.Expr) anyerror!*ast.Expr {
    var alive = try self.allocator.dupe(MixfixLookup.Binding, found);
    // The lexer has already entered a first operand's opening delimiter.
    // Clause words belong to the level before that token, not its group.
    const nesting = self.lexer.nesting - @as(usize, @intFromBool(switch (self.current.kind) {
        .lparen, .lbracket, .lbrace => true,
        else => false,
    }));
    const clauses = alive.len > 1 or alive[0].form.parts.len > 1;
    if (clauses and self.mixfix_argument_nesting == nesting)
        return self.fail(head.span, "nested mixfix arguments require parentheses", .{});
    var arguments: std.ArrayList(*ast.Expr) = .empty;
    if (left) |operand| try arguments.append(self.allocator, operand);
    var index: usize = 0;
    while (index < alive[0].form.parts.len) : (index += 1) {
        const part = alive[0].form.parts[index];
        for (alive[1..]) |other| {
            if (index >= other.form.parts.len or (other.form.parts[index] == null) != (part == null))
                return self.fail(head.span, "mixfix templates for '{s}' must part at a word", .{head.name});
        }
        if (part != null and arguments.items.len != 0) {
            // Trailing clauses can be omitted at a statement boundary;
            // the ordinary callable's defaults/arity remain authoritative.
            // Continue across a newline when the next clause is present.
            var look = self.lexer;
            var token = self.current;
            while (token.kind == .newline) token = try look.next();
            if (!hasWord(alive, index, self.text(token)) and switch (self.current.kind) {
                .newline, .semicolon, .eof, .kw_end, .kw_else, .kw_elseif, .kw_then, .kw_do, .comma, .rparen, .rbracket, .rbrace => true,
                else => false,
            }) {
                // Omitted clauses name no template when several are in play.
                if (alive.len > 1) return self.fail(self.current.span, "expected mixfix word {s}", .{try expectedWords(self, alive, index)});
                break;
            }
        }
        while (self.current.kind == .newline) try self.advance();
        if (part != null) {
            const word = self.text(self.current);
            var kept: usize = 0;
            for (alive) |binding| if (std.mem.eql(u8, binding.form.parts[index].?, word)) {
                alive[kept] = binding;
                kept += 1;
            };
            if (kept == 0) return self.fail(self.current.span, "expected mixfix word {s}", .{try expectedWords(self, alive, index)});
            alive = alive[0..kept];
            try self.advance();
        } else {
            const previous_boundary = self.mixfix_boundary;
            const previous_nesting = self.mixfix_argument_nesting;
            defer self.mixfix_boundary = previous_boundary;
            defer self.mixfix_argument_nesting = previous_nesting;
            if (clauses) self.mixfix_argument_nesting = nesting;
            const last = index + 1 == alive[0].form.parts.len;
            self.mixfix_boundary = if (last) previous_boundary else .{ .words = try wordsAt(self, alive, index + 1), .nesting = nesting };
            try arguments.append(self.allocator, try expressions.expression(self, if (last) 1 else 0));
        }
    }
    if (alive.len > 1) return self.fail(head.span, "mixfix templates for '{s}' must part at a word", .{head.name});
    const chosen = alive[0];
    var name = head;
    if (chosen.target) |target| name.name = target;
    const form = try self.allocator.create(ast.MixfixForm);
    form.* = chosen.form;
    return self.createExpr(.join(if (left) |operand| operand.span else name.span, arguments.items[arguments.items.len - 1].span), .{ .mixfix_call = .{ .operator = name, .args = try arguments.toOwnedSlice(self.allocator), .form = form, .leading = form.leading, .qualified = chosen.qualified } });
}

fn hasWord(alive: []const MixfixLookup.Binding, index: usize, word: []const u8) bool {
    for (alive) |binding| {
        if (std.mem.eql(u8, binding.form.parts[index] orelse continue, word)) return true;
    }
    return false;
}

/// The distinct words of the templates in play at one part.
fn wordsAt(self: *Parser, alive: []const MixfixLookup.Binding, index: usize) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    for (alive) |binding| {
        const word = binding.form.parts[index] orelse continue;
        for (words.items) |seen| {
            if (std.mem.eql(u8, seen, word)) break;
        } else try words.append(self.allocator, word);
    }
    return words.items;
}

fn expectedWords(self: *Parser, alive: []const MixfixLookup.Binding, index: usize) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (try wordsAt(self, alive, index), 0..) |word, position| {
        if (position != 0) try text.appendSlice(self.allocator, " or ");
        try text.append(self.allocator, '\'');
        try text.appendSlice(self.allocator, word);
        try text.append(self.allocator, '\'');
    }
    return text.items;
}

pub fn precedenceGroup(self: *Parser) !*ast.Stmt {
    const start = self.current.span;
    try self.advance();
    const name = try self.expect(.identifier, "expected a precedence group name");
    try self.separators();
    var relations: std.ArrayList(ast.Relation) = .empty;
    var associativity: ast.Associativity = .none;
    var association_seen = false;
    while (self.current.kind != .kw_end) {
        if (self.current.kind == .eof) return self.fail(start, "unterminated precedence group; expected 'end'", .{});
        const attribute = try self.expect(.identifier, "expected 'above', 'below', or 'associativity' in precedence group");
        const word = self.text(attribute);
        if (std.mem.eql(u8, word, "associativity")) {
            if (association_seen) return self.fail(attribute.span, "duplicate associativity declaration", .{});
            const value = self.current;
            if (value.kind != .identifier and value.kind != .kw_none)
                return self.fail(value.span, "expected left, right, or none after associativity", .{});
            try self.advance();
            associativity = std.meta.stringToEnum(ast.Associativity, self.text(value)) orelse
                return self.fail(value.span, "associativity must be left, right, or none", .{});
            association_seen = true;
        } else if (std.mem.eql(u8, word, "above") or std.mem.eql(u8, word, "below")) {
            const target = try operatorName(self);
            const direction: @FieldType(ast.Relation, "direction") = if (std.mem.eql(u8, word, "above")) .above else .below;
            for (relations.items) |earlier| {
                if (earlier.direction == direction and sameOperatorName(earlier.target, target))
                    return self.fail(attribute.span, "duplicate '{s}' relation for precedence group '{s}'", .{ word, target.name });
            }
            try relations.append(self.allocator, .{ .direction = direction, .target = target, .span = .join(attribute.span, target.span) });
        } else return self.fail(attribute.span, "unknown precedence attribute '{s}'", .{word});
        if (self.current.kind != .newline and self.current.kind != .semicolon and self.current.kind != .kw_end)
            return self.fail(self.current.span, "expected a newline or ';' between precedence attributes", .{});
        try self.separators();
    }
    const finish = try self.expect(.kw_end, "expected 'end' for precedence group");
    return self.createStmt(.join(start, finish.span), .{ .precedence_group = .{ .name = self.text(name), .relations = try relations.toOwnedSlice(self.allocator), .associativity = associativity } });
}

pub fn operatorName(self: *Parser) !ast.OperatorName {
    if (self.current.kind != .identifier) return self.fail(self.current.span, "expected an operator or precedence group name", .{});
    return try callHead(self.allocator, &self.lexer, &self.current) orelse self.fail(self.current.span, "expected a name after namespace '.'", .{});
}

fn startsOperand(kind: Lexer.Kind) bool {
    return Lexer.isOperator(kind) or switch (kind) {
        .identifier, .integer, .float, .string, .kw_true, .kw_false, .kw_none, .kw_cycle, .minus, .plus, .kw_not, .lparen, .lbracket, .lbrace, .kw_typ, .kw_block => true,
        else => false,
    };
}

fn sameOperatorName(a: ast.OperatorName, b: ast.OperatorName) bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    if (a.namespace) |left| return if (b.namespace) |right| std.mem.eql(u8, left, right) else false;
    return b.namespace == null;
}
