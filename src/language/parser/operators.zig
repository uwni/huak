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
    forms: []const MixfixLookup.Binding,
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

const OperatorRun = struct {
    start: usize,
    lexer: Lexer,
    token: Lexer.Token,
    done: bool,

    const Step = struct {
        span: ast.Span,
        lexer: Lexer,
        next: Lexer.Token,
    };

    fn init(lexer: Lexer, current: Lexer.Token) OperatorRun {
        return .{
            .start = current.span.start,
            .lexer = lexer,
            .token = current,
            .done = !Lexer.isOperator(current.kind),
        };
    }

    fn nextStep(self: *OperatorRun) !?Step {
        if (self.done) return null;
        const end = self.token.span.end;
        const next_tok = try self.lexer.next();
        const step: Step = .{ .span = .{ .start = self.start, .end = end }, .lexer = self.lexer, .next = next_tok };
        if (!Lexer.isOperator(next_tok.kind) or next_tok.span.start != end) {
            self.done = true;
        } else {
            self.token = next_tok;
        }
        return step;
    }
};

fn canExtendOperator(lexer: Lexer, end: usize) bool {
    return end < lexer.source.len and Lexer.isOperatorStart(lexer.source[end]);
}

fn containsWord(candidates: []const []const u8, word: []const u8) bool {
    for (candidates) |candidate| {
        if (std.mem.eql(u8, word, candidate)) return true;
    }
    return false;
}

/// Longest-match a contiguous sequence of operator tokens at `self.current`
/// against visible `mixfix` declarations in the current scope.
pub fn matchSymbolicMixfix(self: *Parser, leading: bool) !?SymbolicMatch {
    if (!Lexer.isOperator(self.current.kind)) return null;
    // Applicability: when the byte after `self.current` cannot start an operator,
    // no multi-token symbolic operator can begin here, so checking `lookupForms`
    // before `look.next()` avoids speculative lexing on ordinary operators while
    // preserving the exact single-token result (falling through to `canStartCall`
    // and `filterForms` when a declaration exists).
    if (!canExtendOperator(self.lexer, self.current.span.end)) {
        const name: ast.OperatorName = .{ .name = self.text(self.current), .span = self.current.span };
        const found = try lookupForms(self, name, leading);
        if (found.len == 0) return null;
        var look = self.lexer;
        const next_tok = try look.next();
        const after: ?AfterToken = if (leading) null else .{ .lexer = look, .current = next_tok };
        if (!canStartCall(after, name, leading, true)) return null;
        const forms = try filterForms(self, after, name, leading, found) orelse return null;
        return .{ .name = name, .forms = forms, .lexer = look, .next = next_tok };
    }
    var best: ?SymbolicMatch = null;
    var run = OperatorRun.init(self.lexer, self.current);
    while (try run.nextStep()) |step| {
        const name: ast.OperatorName = .{
            .name = self.lexer.source[step.span.start..step.span.end],
            .span = step.span,
        };
        const after: ?AfterToken = if (leading) null else .{ .lexer = step.lexer, .current = step.next };
        if (try mixfixName(self, after, name, leading, true)) |forms| {
            best = .{ .name = name, .forms = forms, .lexer = step.lexer, .next = step.next };
        }
    }
    return best;
}

/// Matches either an identifier or the longest contiguous symbolic operator
/// sequence at `(lexer, current)` against `candidates`, refusing to split a
/// strictly longer declared symbolic operator at the same position.
fn matchWordAt(self: *Parser, lexer: Lexer, current: Lexer.Token, candidates: []const []const u8) !?WordMatch {
    if (Lexer.isOperator(current.kind) and canExtendOperator(lexer, current.span.end)) {
        var best: ?WordMatch = null;
        var longest_declared: usize = 0;
        var run = OperatorRun.init(lexer, current);
        while (try run.nextStep()) |step| {
            const word = self.lexer.source[step.span.start..step.span.end];
            if (containsWord(candidates, word)) {
                best = .{ .word = word, .end = step.span.end, .lexer = step.lexer, .next = step.next };
            } else if (best != null) {
                const name: ast.OperatorName = .{ .name = word, .span = step.span };
                if ((try lookupForms(self, name, true)).len != 0 or (try lookupForms(self, name, false)).len != 0) {
                    longest_declared = step.span.end;
                }
            }
        }
        const matched = best orelse return null;
        if (longest_declared > matched.end) return null;
        return matched;
    }
    const word = self.text(current);
    if (containsWord(candidates, word)) {
        var look = lexer;
        const next_tok = try look.next();
        return .{ .word = word, .end = current.span.end, .lexer = look, .next = next_tok };
    }
    return null;
}

pub fn atBoundary(self: *Parser, candidates: []const []const u8) !bool {
    if (Lexer.isOperator(self.current.kind) and canExtendOperator(self.lexer, self.current.span.end)) {
        return (try matchWordAt(self, self.lexer, self.current, candidates)) != null;
    }
    return containsWord(candidates, self.text(self.current));
}

fn canStartCall(after: ?AfterToken, name: ast.OperatorName, leading: bool, symbolic: bool) bool {
    if (leading) return true;
    const next = after.?;
    return startsOperand(next.current.kind) and (symbolic or next.current.kind != .lparen or next.current.span.start != name.span.end);
}

fn lookupForms(self: *Parser, name: ast.OperatorName, leading: bool) ![]const MixfixLookup.Binding {
    return if (self.options.mixfix) |lookup| try lookup.lookup(name, leading) else try declared(self, name, leading);
}

fn filterForms(self: *Parser, after: ?AfterToken, name: ast.OperatorName, leading: bool, found: []const MixfixLookup.Binding) !?[]const MixfixLookup.Binding {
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
            if (!leading) {
                const next = after.?;
                const single = [_][]const u8{word};
                if ((try matchWordAt(self, next.lexer, next.current, &single)) == null) continue;
            }
        }
        try alternatives.append(self.allocator, binding);
    }
    if (alternatives.items.len == 0) return null;
    return alternatives.items;
}

/// The templates that can start a call at this head, or null if none can.
/// Pass `after` when `leading == false`; ignored when `leading == true`.
pub fn mixfixName(self: *Parser, after: ?AfterToken, name: ast.OperatorName, leading: bool, symbolic: bool) !?[]const MixfixLookup.Binding {
    if (!canStartCall(after, name, leading, symbolic)) return null;
    const found = try lookupForms(self, name, leading);
    if (found.len == 0) return null;
    return filterForms(self, after, name, leading, found);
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
        if (part != null) {
            const expected = try wordsAt(self, alive, index);
            var look = self.lexer;
            var token = self.current;
            while (token.kind == .newline) token = try look.next();
            const matched = try matchWordAt(self, look, token, expected);
            if (matched == null) {
                if (arguments.items.len != 0 and switch (self.current.kind) {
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
