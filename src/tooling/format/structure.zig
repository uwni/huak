//! Lexing, AST-backed delimiter classification, and comma-list layout decisions
//! for the formatter.
const std = @import("std");
const Lexer = @import("../../language/Lexer.zig");
const ast = @import("../../language/ast.zig");
const ast_walk = @import("../../language/ast_walk.zig");
const source = @import("../../language/source.zig");
const format = @import("../format.zig");

pub const DelimiterRole = enum {
    none,
    other,
    param_list,
    arg_list,
    list,
    comprehension,
    dict,
    import_list,

    pub fn isCommaList(self: DelimiterRole) bool {
        return switch (self) {
            .arg_list, .dict, .import_list, .list, .param_list => true,
            .comprehension, .none, .other => false,
        };
    }

    fn matchesClose(self: DelimiterRole, kind: Lexer.Kind) bool {
        return switch (self) {
            .arg_list, .param_list => kind == .rparen,
            .dict, .import_list => kind == .rbrace,
            .list, .comprehension => kind == .rbracket,
            .none, .other => false,
        };
    }
};

pub const ListLayout = enum {
    compact,
    expanded,
};

pub const Token = struct {
    span: source.Span,
    /// Null for opaque embedded Typst blocks (`typ[...]`, `typ.module[...]`).
    kind: ?Lexer.Kind,
    /// Index of the matching opening or closing delimiter token.
    pair: ?usize = null,
    role: DelimiterRole = .none,
    layout: ListLayout = .compact,
    value_colon: bool = false,
    param_semicolon: bool = false,
    comprehension_clause: bool = false,
    function_type_kw: bool = false,
};

pub fn horizontal(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r';
}

pub fn opensDelimiter(kind: ?Lexer.Kind) bool {
    return switch (kind orelse return false) {
        .lbrace, .lbracket, .lparen => true,
        else => false,
    };
}

pub fn closesDelimiter(kind: ?Lexer.Kind) bool {
    return switch (kind orelse return false) {
        .rbrace, .rbracket, .rparen => true,
        else => false,
    };
}

pub fn isOpensBlock(kind: Lexer.Kind) bool {
    return std.mem.findScalar(Lexer.Kind, &format.opens_block, kind) != null;
}

pub fn isLeadsOut(kind: Lexer.Kind) bool {
    return std.mem.findScalar(Lexer.Kind, &format.leads_out, kind) != null;
}

/// Zero-allocation decomposition of raw inter-token bytes into horizontal
/// whitespace, optional `//` line comments, and preserved line endings.
pub const Trivia = struct {
    pub const Line = struct {
        leading_ws: []const u8,
        comment: ?[]const u8,
        eol: []const u8,
    };

    pub const LineIterator = struct {
        raw: []const u8,
        pos: usize = 0,
        done: bool = false,

        pub fn next(self: *LineIterator) ?Line {
            if (self.done) return null;
            const start = self.pos;
            const lf = std.mem.findScalarPos(u8, self.raw, start, '\n');
            const line_end = if (lf) |nl| (if (nl > start and self.raw[nl - 1] == '\r') nl - 1 else nl) else self.raw.len;
            const eol = if (lf) |nl| self.raw[line_end .. nl + 1] else "";
            if (lf) |nl| {
                self.pos = nl + 1;
            } else {
                self.done = true;
            }
            const slice = self.raw[start..line_end];
            var ws_end: usize = 0;
            while (ws_end < slice.len and horizontal(slice[ws_end])) ws_end += 1;
            return .{
                .leading_ws = slice[0..ws_end],
                .comment = if (ws_end < slice.len) slice[ws_end..] else null,
                .eol = eol,
            };
        }
    };

    pub fn lines(raw: []const u8) LineIterator {
        return .{ .raw = raw };
    }

    pub fn hasComment(raw: []const u8) bool {
        var iter = lines(raw);
        while (iter.next()) |item| {
            if (item.comment != null) return true;
        }
        return false;
    }

    pub fn hasNewline(raw: []const u8) bool {
        return std.mem.findScalar(u8, raw, '\n') != null;
    }

    pub fn defaultEol(input: []const u8) []const u8 {
        if (std.mem.findScalar(u8, input, '\n')) |nl| {
            if (nl > 0 and input[nl - 1] == '\r') return "\r\n";
        }
        return "\n";
    }
};

/// Tokenize `input` (collapsing native `source_blocks` into opaque tokens),
/// classify every delimiter pair using the parsed AST, mark syntactic colons,
/// parameter semicolons and comprehension clauses, and decide compact vs.
/// expanded layout for every trailing-comma-capable delimited list.
pub fn analyze(
    allocator: std.mem.Allocator,
    input: []const u8,
    script: ast.Script,
    source_blocks: []const source.Span,
    diagnostic: *?source.Diagnostic,
) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer tokens.deinit(allocator);
    try tokenize(allocator, input, source_blocks, diagnostic, &tokens);

    var ast_roles: std.AutoHashMapUnmanaged(usize, DelimiterRole) = .{};
    defer ast_roles.deinit(allocator);
    var conditional_starts: std.AutoHashMapUnmanaged(usize, void) = .{};
    defer conditional_starts.deinit(allocator);
    try collectAstRoles(allocator, script, &ast_roles, &conditional_starts);

    try pairAndClassify(allocator, tokens.items, &ast_roles);
    try markAndResolveLayouts(allocator, input, tokens.items, &conditional_starts);
    return tokens.toOwnedSlice(allocator);
}

fn tokenize(
    allocator: std.mem.Allocator,
    input: []const u8,
    source_blocks: []const source.Span,
    diagnostic: *?source.Diagnostic,
    tokens: *std.ArrayList(Token),
) !void {
    var scanner: Lexer = .{ .source = input, .diagnostic = diagnostic };
    var blocks = source_blocks;
    while (true) {
        const token = try scanner.next();
        if (token.kind == .eof) break;
        if (token.kind == .newline or token.kind == .doc_comment or token.kind == .module_doc_comment) continue;
        if (blocks.len > 0 and token.span.start == blocks[0].start) {
            try tokens.append(allocator, .{ .span = blocks[0], .kind = null });
            scanner.pos = blocks[0].end;
            blocks = blocks[1..];
        } else {
            try tokens.append(allocator, .{ .span = token.span, .kind = token.kind });
        }
    }
}

fn collectAstRoles(
    allocator: std.mem.Allocator,
    script: ast.Script,
    roles: *std.AutoHashMapUnmanaged(usize, DelimiterRole),
    conditional_starts: *std.AutoHashMapUnmanaged(usize, void),
) !void {
    const Collector = struct {
        pub const walk_annotations = true;
        allocator: std.mem.Allocator,
        roles: *std.AutoHashMapUnmanaged(usize, DelimiterRole),
        conditional_starts: *std.AutoHashMapUnmanaged(usize, void),

        pub fn enter(self: *@This(), node: ast_walk.Node) !bool {
            switch (node) {
                .expression => |expr| switch (expr.value) {
                    .call => try self.roles.put(self.allocator, expr.span.end, .arg_list),
                    .dict => try self.roles.put(self.allocator, expr.span.end, .dict),
                    .expansion => |exp| if (exp.args_span) |span| {
                        try self.roles.put(self.allocator, span.end, .arg_list);
                    },
                    .list => try self.roles.put(self.allocator, expr.span.end, .list),
                    .comprehension => try self.roles.put(self.allocator, expr.span.end, .comprehension),
                    .conditional => try self.conditional_starts.put(self.allocator, expr.span.start, {}),
                    else => {},
                },
                .statement => |stmt| switch (stmt.value) {
                    .imported => |imp| if (imp.form == .selected) {
                        try self.roles.put(self.allocator, stmt.span.end, .import_list);
                    },
                    else => {},
                },
            }
            return true;
        }
    };
    var collector: Collector = .{ .allocator = allocator, .roles = roles, .conditional_starts = conditional_starts };
    try ast_walk.walkStatements(&collector, script.statements);
}

fn pairAndClassify(
    allocator: std.mem.Allocator,
    tokens: []Token,
    ast_roles: *const std.AutoHashMapUnmanaged(usize, DelimiterRole),
) !void {
    var open_stack: std.ArrayList(usize) = .empty;
    defer open_stack.deinit(allocator);
    for (tokens, 0..) |*token, index| {
        const kind = token.kind orelse continue;
        if (opensDelimiter(kind)) {
            try open_stack.append(allocator, index);
        } else if (closesDelimiter(kind)) {
            const open_index = open_stack.pop() orelse continue;
            const role = classifyPair(tokens, open_index, index, kind, ast_roles);
            tokens[open_index].pair = index;
            tokens[open_index].role = role;
            token.pair = open_index;
            token.role = role;
        }
    }
}

fn classifyPair(
    tokens: []const Token,
    open_index: usize,
    close_index: usize,
    close_kind: Lexer.Kind,
    ast_roles: *const std.AutoHashMapUnmanaged(usize, DelimiterRole),
) DelimiterRole {
    if (close_kind == .rparen and open_index >= 1 and tokens[open_index - 1].kind == .kw_fn) return .param_list;
    if (close_kind == .rparen and open_index >= 2 and tokens[open_index - 1].kind == .identifier) {
        if (tokens[open_index - 2].kind) |keyword| switch (keyword) {
            .kw_expand_block, .kw_fn, .kw_struct => return .param_list,
            else => {},
        };
    }
    if (ast_roles.get(tokens[close_index].span.end)) |role| {
        if (role.matchesClose(close_kind)) return role;
    }
    return .other;
}

pub const Scope = union(enum) {
    block,
    delim: struct {
        open: usize,
        has_top_comment: bool = false,
    },
};

/// Advances a block/delimiter scope stack for `token` at `index`.
/// Returns the popped `.delim` scope when `token` closes a matching delimiter.
pub fn stepScope(allocator: std.mem.Allocator, scopes: *std.ArrayList(Scope), token: Token, index: usize) !?Scope {
    const kind = token.kind orelse return null;
    if (token.comprehension_clause or token.function_type_kw) return null;
    if (opensDelimiter(kind)) {
        try scopes.append(allocator, .{ .delim = .{ .open = index } });
    } else if (closesDelimiter(kind)) {
        if (scopes.items.len != 0 and scopes.items[scopes.items.len - 1] == .delim) {
            return scopes.pop();
        }
    } else if (isOpensBlock(kind)) {
        try scopes.append(allocator, .block);
    } else if (kind == format.closes_block) {
        if (scopes.items.len != 0 and scopes.items[scopes.items.len - 1] == .block) {
            _ = scopes.pop();
        }
    }
    return null;
}

/// Whether the gap between `tokens[left_index]` and `tokens[left_index + 1]`
/// is a top-level structural boundary of the comma-list opened at `open_index`.
pub fn isCommaListBoundary(tokens: []const Token, open_index: usize, left_index: usize) bool {
    const open_tok = tokens[open_index];
    if (!open_tok.role.isCommaList()) return false;
    const left = tokens[left_index];
    const right_index = left_index + 1;
    const right = tokens[right_index];
    const is_right_param_semi = right.param_semicolon or (right.kind == .semicolon and open_tok.role == .param_list);
    return left_index == open_index or
        (open_tok.pair != null and right_index == open_tok.pair.?) or
        left.kind == .comma or
        right.kind == .comma or
        left.param_semicolon or
        is_right_param_semi;
}

fn markAndResolveLayouts(
    allocator: std.mem.Allocator,
    input: []const u8,
    tokens: []Token,
    conditional_starts: *const std.AutoHashMapUnmanaged(usize, void),
) !void {
    var scopes: std.ArrayList(Scope) = .empty;
    defer scopes.deinit(allocator);

    for (tokens, 0..) |*token, index| {
        if (index != 0 and scopes.items.len != 0) {
            switch (scopes.items[scopes.items.len - 1]) {
                .delim => |*active| {
                    if (isCommaListBoundary(tokens, active.open, index - 1) and
                        Trivia.hasComment(input[tokens[index - 1].span.end..token.span.start]))
                    {
                        active.has_top_comment = true;
                    }
                },
                .block => {},
            }
        }

        const unwrapped = token.kind orelse continue;
        if (unwrapped == .kw_fn and index + 1 < tokens.len and tokens[index + 1].kind == .lparen) {
            token.function_type_kw = true;
            continue;
        }
        if (scopes.items.len != 0 and scopes.items[scopes.items.len - 1] == .delim) {
            const role = tokens[scopes.items[scopes.items.len - 1].delim.open].role;
            if (role == .comprehension and (unwrapped == .kw_for or (unwrapped == .kw_if and !conditional_starts.contains(token.span.start)))) {
                token.comprehension_clause = true;
                continue;
            }
        }
        if (try stepScope(allocator, &scopes, token.*, index)) |closed| {
            const active = closed.delim;
            const open_tok = &tokens[active.open];
            if (open_tok.role.isCommaList()) {
                const has_trailing_comma = index > active.open + 1 and tokens[index - 1].kind == .comma;
                const layout: ListLayout = if (has_trailing_comma or active.has_top_comment) .expanded else .compact;
                open_tok.layout = layout;
                token.layout = layout;
            }
            continue;
        }
        if (scopes.items.len != 0 and scopes.items[scopes.items.len - 1] == .delim) {
            const role = tokens[scopes.items[scopes.items.len - 1].delim.open].role;
            if (unwrapped == .colon and (role == .arg_list or role == .dict)) {
                token.value_colon = true;
            } else if (unwrapped == .semicolon and role == .param_list) {
                token.param_semicolon = true;
            }
        }
    }
}
