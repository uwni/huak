//! User-defined operator syntax: precedence groups, mixfix templates, mixfix lookup and argument parsing.
const std = @import("std");
const Lexer = @import("../Lexer.zig");
const ast = @import("../ast.zig");
const units = @import("drawing").units;
const Parser = @import("../Parser.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const MixfixLookup = Parser.MixfixLookup;
const ScopeId = Parser.ScopeId;
const callHead = calls.callHead;

const TemplateWord = struct {
    text: []const u8,
    span: ast.Span,
};

const AfterToken = struct {
    lexer: Lexer,
    current: Lexer.Token,
};

pub const SymbolicMatch = struct {
    name: ast.OperatorName,
    forms: []MixfixLookup.Binding,
    lexer: Lexer,
    next: Lexer.Token,
};

const WordMatch = struct {
    word: []const u8,
    end: usize,
    lexer: Lexer,
    next: Lexer.Token,
};

pub fn mixfixBinding(self: *Parser) !*ast.Stmt {
    const start = self.current.span;
    try self.advance();
    _ = try self.expect(.lparen, "expected '(' before mixfix target");
    const target = try operatorName(self);
    _ = try self.expect(.rparen, "expected ')' after mixfix target");
    const leading = self.current.kind == .identifier and std.mem.eql(u8, self.text(self.current), "_");
    if (leading) try self.advance();
    const head = try templateWord(self);
    if (std.mem.eql(u8, head.text, "_")) return self.fail(head.span, "expected a mixfix word or symbol before the next argument", .{});
    var parts: std.ArrayList(?[]const u8) = .empty;
    while (self.current.kind != .kw_in) {
        while (self.current.kind == .newline) try self.advance();
        if (self.current.kind == .kw_in) break;
        if (parts.items.len == ast.MixfixForm.max_parts) return self.fail(self.current.span, "mixfix template exceeds {d} parts", .{ast.MixfixForm.max_parts});
        const word = try templateWord(self);
        if (std.mem.eql(u8, word.text, "_")) {
            if (parts.items.len != 0 and parts.items[parts.items.len - 1] == null)
                return self.fail(word.span, "mixfix arguments must be preceded by a word", .{});
            try parts.append(self.allocator, null);
        } else {
            try parts.append(self.allocator, word.text);
        }
    }
    if (parts.items.len == 0 or parts.items[parts.items.len - 1] != null)
        return self.fail(self.current.span, "mixfix template must end with an '_' argument", .{});
    try self.advance();
    while (self.current.kind == .newline) try self.advance();
    const group = try operatorName(self);
    return self.createStmt(.join(start, group.span), .{ .mixfix_binding = .{ .target = target, .form = .{ .head = head.text, .parts = try parts.toOwnedSlice(self.allocator), .group = group, .leading = leading } } });
}

fn templateWord(self: *Parser) !TemplateWord {
    const token = self.current;
    if (token.kind == .identifier) {
        const word = self.text(token);
        if (units.unitNamed(word) != null)
            return self.fail(token.span, "unit '{s}' cannot be a mixfix word", .{word});
        try self.advance();
        return .{ .text = word, .span = token.span };
    }
    if (!Lexer.isOperator(token.kind))
        return self.fail(token.span, "expected a mixfix word, symbol or '_' argument", .{});
    const start = token.span.start;
    var end = token.span.end;
    try self.advance();
    while (Lexer.isOperator(self.current.kind) and self.current.span.start == end) {
        end = self.current.span.end;
        try self.advance();
    }
    return .{ .text = self.lexer.source[start..end], .span = .{ .start = start, .end = end } };
}

// Match an entire spelling on token boundaries. A prefix ending inside a lexer
// token (for example the '<' of '<=') may not consume part of that token.
fn matchSpelling(lexer: Lexer, first: Lexer.Token, word: []const u8) !?WordMatch {
    const start = first.span.start;
    if (!std.mem.startsWith(u8, lexer.source[start..], word)) return null;
    const end = start + word.len;
    var look = lexer;
    var token = first;
    while (token.span.end < end) {
        const previous = token.span.end;
        token = try look.next();
        if (token.span.start != previous or !Lexer.isOperator(token.kind)) return null;
    }
    if (token.span.end != end) return null;
    return .{ .word = lexer.source[start..end], .end = end, .next = try look.next(), .lexer = look };
}

fn canExtend(lexer: Lexer, token: Lexer.Token) bool {
    const end = token.span.end;
    return Lexer.isOperator(token.kind) and end < lexer.source.len and Lexer.isOperatorStart(lexer.source[end]);
}

fn longerSymbol(self: *Parser, lexer: Lexer, token: Lexer.Token, end: usize, leading: bool) anyerror!?SymbolicMatch {
    if (!canExtend(lexer, token)) return null;
    var best: ?SymbolicMatch = null;
    for (self.compound_heads) |head| {
        const min_end = if (best) |m| m.name.span.end else end;
        if (head.len <= min_end - token.span.start) continue;
        const match = try matchSpelling(lexer, token, head) orelse continue;
        const name: ast.OperatorName = .{ .name = match.word, .span = .{ .start = token.span.start, .end = match.end } };
        const after: AfterToken = .{ .lexer = match.lexer, .current = match.next };
        const forms = try mixfixName(self, after, name, leading, true) orelse continue;
        best = .{ .name = name, .forms = forms, .lexer = match.lexer, .next = match.next };
    }
    return best;
}

pub fn matchSymbolicMixfix(self: *Parser, leading: bool) !?SymbolicMatch {
    const token = self.current;
    if (try longerSymbol(self, self.lexer, token, token.span.end, leading)) |match| return match;
    const name: ast.OperatorName = .{ .name = self.text(token), .span = token.span };
    const found = try lookupForms(self, name, leading);
    if (found.len == 0) return null;
    var look = self.lexer;
    const next = try look.next();
    const after: AfterToken = .{ .lexer = look, .current = next };
    if (!canStartCall(after, name, leading, true)) return null;
    const forms = try filterForms(self, after, name, leading, true, found) orelse return null;
    return .{ .name = name, .forms = forms, .lexer = look, .next = next };
}

// Before a fixed word, a line break either rules out the call, continues
// an incomplete clause, or permits a new statement. On the same line only
// an operand (including a bare name) can compete for an infix operator.
const WordContext = struct {
    line_break: enum { stop, required, optional } = .stop,
    after_operand: bool = false,
};

fn matchWordAt(self: *Parser, start: Lexer, first: Lexer.Token, candidates: []const []const u8, context: WordContext) !?WordMatch {
    const newline = first.kind == .newline;
    if (newline and context.line_break == .stop) return null;
    var lexer = start;
    var token = first;
    while (token.kind == .newline) token = try lexer.next();
    var best: ?WordMatch = null;
    for (candidates) |word| {
        if (best) |match| if (word.len <= match.word.len) continue;
        if (try matchSpelling(lexer, token, word)) |match| best = match;
    }
    const matched = best orelse return null;
    const competes = if (newline) context.line_break == .optional else context.after_operand;
    if (competes and try longerSymbol(self, lexer, token, matched.end, !newline) != null) return null;
    return matched;
}

pub fn atBoundary(self: *Parser, candidates: []const []const u8) !bool {
    if (canExtend(self.lexer, self.current)) return try matchWordAt(self, self.lexer, self.current, candidates, .{ .after_operand = true }) != null;
    for (candidates) |word| if (std.mem.eql(u8, word, self.text(self.current))) return true;
    return false;
}

fn canStartCall(after: ?AfterToken, name: ast.OperatorName, leading: bool, symbolic: bool) bool {
    if (leading) return true;
    const next = after.?.current;
    if (symbolic) return next.kind == .newline or startsOperand(next.kind);
    return startsOperand(next.kind) and (next.kind != .lparen or next.span.start != name.span.end);
}

fn lookupForms(self: *Parser, name: ast.OperatorName, leading: bool) ![]const MixfixLookup.Binding {
    return if (self.options.mixfix) |lookup| try lookup.lookup(name, leading) else try declared(self, name, leading);
}

fn filterForms(self: *Parser, after: ?AfterToken, name: ast.OperatorName, leading: bool, symbolic: bool, found: []const MixfixLookup.Binding) !?[]MixfixLookup.Binding {
    // Lookahead may query the same provider, invalidating its last result.
    const alternatives = try self.allocator.dupe(MixfixLookup.Binding, found);
    for (alternatives) |*binding| {
        const form = binding.form;
        if (form.leading != leading or form.parts.len == 0 or form.parts.len > ast.MixfixForm.max_parts or form.parts[form.parts.len - 1] != null)
            return self.fail(name.span, "invalid mixfix template", .{});
        for (form.parts, 0..) |part, index| {
            if (part == null and index != 0 and form.parts[index - 1] == null) return self.fail(name.span, "invalid mixfix template", .{});
        }
        binding.form.parts = try self.allocator.dupe(?[]const u8, form.parts);
    }
    if (leading and !symbolic) return alternatives;
    var kept: usize = 0;
    // The first word commits the call. Subsequent words belong to mixfixCall,
    // which can diagnose a missing label instead of reinterpreting the head.
    const next = after.?;
    for (alternatives) |binding| {
        if (binding.form.parts[0]) |word| {
            const matched = try matchWordAt(self, next.lexer, next.current, &.{word}, .{
                .line_break = if (leading) .required else .stop,
                .after_operand = !symbolic,
            });
            if (matched == null) continue;
        }
        alternatives[kept] = binding;
        kept += 1;
    }
    return if (kept == 0) null else alternatives[0..kept];
}

pub fn mixfixName(self: *Parser, after: ?AfterToken, name: ast.OperatorName, leading: bool, symbolic: bool) !?[]MixfixLookup.Binding {
    if (!canStartCall(after, name, leading, symbolic)) return null;
    const found = try lookupForms(self, name, leading);
    if (found.len == 0) return null;
    return filterForms(self, after, name, leading, symbolic, found);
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
pub fn mixfixCall(self: *Parser, head: ast.OperatorName, found: []MixfixLookup.Binding, left: ?*ast.Expr) anyerror!*ast.Expr {
    var alive = found;
    var span = if (left) |operand| ast.Span.join(operand.span, head.span) else head.span;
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
        if (part != null) {
            const expected = try wordsAt(self, alive, index);
            const has_argument = arguments.items.len > @intFromBool(left != null);
            const matched = try matchWordAt(self, self.lexer, self.current, expected, .{
                .line_break = if (has_argument and alive.len == 1) .optional else .required,
                .after_operand = index != 0 and alive[0].form.parts[index - 1] == null,
            });
            if (matched == null) {
                if (has_argument and switch (self.current.kind) {
                    .newline, .semicolon, .eof, .kw_end, .kw_else, .kw_elseif, .kw_then, .kw_do, .kw_for, .kw_if, .comma, .rparen, .rbracket, .rbrace => true,
                    else => false,
                }) {
                    // Omitted clauses name no template when several are in play.
                    if (alive.len > 1) return self.fail(self.current.span, "expected mixfix word {s}", .{try expectedWords(self, alive, index)});
                    break;
                }
                while (self.current.kind == .newline) try self.advance();
                return self.fail(self.current.span, "expected mixfix word {s}", .{try expectedWords(self, alive, index)});
            }
            var kept: usize = 0;
            for (alive) |binding| if (std.mem.eql(u8, binding.form.parts[index].?, matched.?.word)) {
                alive[kept] = binding;
                kept += 1;
            };
            alive = alive[0..kept];
            span.end = matched.?.end;
            self.lexer = matched.?.lexer;
            self.current = matched.?.next;
        } else {
            while (self.current.kind == .newline) try self.advance();
            const previous_boundary = self.mixfix_boundary;
            const previous_nesting = self.mixfix_argument_nesting;
            defer self.mixfix_boundary = previous_boundary;
            defer self.mixfix_argument_nesting = previous_nesting;
            if (clauses) self.mixfix_argument_nesting = nesting;
            const last = index + 1 == alive[0].form.parts.len;
            self.mixfix_boundary = if (last) previous_boundary else .{ .words = try wordsAt(self, alive, index + 1), .nesting = nesting };
            const argument = try expressions.expression(self, if (last) 1 else 0);
            try arguments.append(self.allocator, argument);
            span.end = argument.span.end;
        }
    }
    if (alive.len > 1) return self.fail(head.span, "mixfix templates for '{s}' must part at a word", .{head.name});
    const chosen = &alive[0];
    var name = head;
    if (chosen.target) |target| name.name = target;
    const form = &chosen.form;
    return self.createExpr(span, .{ .mixfix_call = .{ .operator = name, .args = try arguments.toOwnedSlice(self.allocator), .form = form, .leading = form.leading, .qualified = chosen.qualified } });
}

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
        .identifier, .integer, .float, .string, .kw_true, .kw_false, .kw_none, .kw_cycle, .kw_not, .lparen, .lbracket, .lbrace, .kw_typ, .kw_block, .kw_if => true,
        else => false,
    };
}

fn sameOperatorName(a: ast.OperatorName, b: ast.OperatorName) bool {
    if (!std.mem.eql(u8, a.name, b.name)) return false;
    if (a.namespace) |left| return if (b.namespace) |right| std.mem.eql(u8, left, right) else false;
    return b.namespace == null;
}
