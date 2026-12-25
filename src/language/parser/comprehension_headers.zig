//! Header pre-pass lookahead and scope construction for list comprehensions.
//! The element expression precedes its `for` clauses in source order, so the
//! pre-pass plans clause boundaries up front and builds strictly nested scopes
//! in preorder (`element` scope first, then each clause tail scope).
const std = @import("std");
const source = @import("../source.zig");
const Parser = @import("../Parser.zig");
const HeaderScanner = @import("HeaderScanner.zig");
const typst = @import("typst.zig");
const ScopeId = Parser.ScopeId;

pub const ClausePlan = struct {
    name: []const u8,
    name_span: source.Span,
    tail_start: usize,
};

pub const Plan = struct {
    first_for_start: usize,
    rbracket_start: usize,
    clauses: []ClausePlan,
};

const BlockEntry = struct { kind: enum { loop_pending, block }, nesting: usize };

/// Whether the current `.kw_if` token opens a conditional expression (`if ... then ... end`)
/// rather than a comprehension filter clause (`if <cond>`).
fn isConditionalIf(allocator: std.mem.Allocator, parser_ptr: *const Parser, depth: usize) !bool {
    if (depth > 64) return false;
    var scratch_diag: ?source.Diagnostic = null;
    var copy = parser_ptr.*;
    copy.source_block_sink = null;
    copy.diagnostic = &scratch_diag;
    const base_nesting = copy.lexer.nesting;
    copy.advance() catch |err| return if (err == error.OutOfMemory) err else false;
    var blocks: std.ArrayList(BlockEntry) = .empty;
    defer blocks.deinit(allocator);
    while (copy.current.kind != .eof) {
        const token = copy.current;
        if (token.kind == .kw_typ) {
            if (copy.lexer.startsMember("show")) {
                copy.advance() catch |err| return if (err == error.OutOfMemory) err else false;
            } else {
                typst.skipTypstExpression(&copy) catch |err| return if (err == error.OutOfMemory) err else false;
            }
            continue;
        }
        if (copy.lexer.nesting < base_nesting) return false;
        if (blocks.items.len == 0 and copy.lexer.nesting == base_nesting) {
            switch (token.kind) {
                .kw_then => return true,
                .kw_for, .kw_end, .kw_else, .kw_elseif, .comma, .semicolon => return false,
                .kw_if => {
                    if (try isConditionalIf(allocator, &copy, depth + 1)) {
                        try blocks.append(allocator, .{ .kind = .block, .nesting = copy.lexer.nesting });
                    } else return false;
                },
                .kw_block, .kw_do => try blocks.append(allocator, .{ .kind = .block, .nesting = copy.lexer.nesting }),
                else => {},
            }
        } else if (blocks.items.len != 0) {
            const at_stmt = copy.lexer.nesting == blocks.items[blocks.items.len - 1].nesting;
            if (at_stmt) {
                switch (token.kind) {
                    .kw_for, .kw_while => try blocks.append(allocator, .{ .kind = .loop_pending, .nesting = copy.lexer.nesting }),
                    .kw_do => {
                        if (blocks.items[blocks.items.len - 1].kind == .loop_pending) {
                            blocks.items[blocks.items.len - 1].kind = .block;
                        } else {
                            try blocks.append(allocator, .{ .kind = .block, .nesting = copy.lexer.nesting });
                        }
                    },
                    .kw_block, .kw_if, .kw_fn, .kw_expand_block, .kw_struct, .kw_precedence => try blocks.append(allocator, .{ .kind = .block, .nesting = copy.lexer.nesting }),
                    .kw_end => _ = blocks.pop(),
                    else => {},
                }
            } else {
                switch (token.kind) {
                    .kw_block, .kw_do => try blocks.append(allocator, .{ .kind = .block, .nesting = copy.lexer.nesting }),
                    .kw_if => if (try isConditionalIf(allocator, &copy, depth + 1)) {
                        try blocks.append(allocator, .{ .kind = .block, .nesting = copy.lexer.nesting });
                    },
                    else => {},
                }
            }
        }
        copy.advance() catch |err| return if (err == error.OutOfMemory) err else false;
    }
    return false;
}

/// Look ahead from '[' to see whether it opens a list comprehension and, if so,
/// record its top-level `for` variables and where each variable enters scope for
/// subsequent clauses. Any syntax/lexer error returns null so the main parser
/// reports the authoritative diagnostic.
pub fn peek(self: *HeaderScanner) !?Plan {
    var scratch_diag: ?source.Diagnostic = null;
    var copy = self.parser;
    copy.source_block_sink = null;
    copy.diagnostic = &scratch_diag;
    const bracket_nesting = copy.lexer.nesting;
    copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;

    var blocks: std.ArrayList(BlockEntry) = .empty;
    defer blocks.deinit(self.allocator);
    var clauses: std.ArrayList(ClausePlan) = .empty;
    errdefer clauses.deinit(self.allocator);
    var first_for_start: usize = 0;

    while (copy.current.kind != .eof) {
        const token = copy.current;
        if (token.kind == .kw_typ) {
            if (copy.lexer.startsMember("show")) {
                copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
            } else {
                typst.skipTypstExpression(&copy) catch |err| return if (err == error.OutOfMemory) err else null;
            }
            continue;
        }
        const at_statement_level = blocks.items.len != 0 and copy.lexer.nesting == blocks.items[blocks.items.len - 1].nesting;
        if (blocks.items.len == 0 and copy.lexer.nesting + 1 == bracket_nesting and token.kind == .rbracket) {
            if (clauses.items.len == 0) {
                clauses.deinit(self.allocator);
                return null;
            }
            if (clauses.items[clauses.items.len - 1].tail_start == 0) {
                clauses.items[clauses.items.len - 1].tail_start = token.span.start;
            }
            return .{
                .first_for_start = first_for_start,
                .rbracket_start = token.span.start,
                .clauses = try clauses.toOwnedSlice(self.allocator),
            };
        }
        if (blocks.items.len == 0 and copy.lexer.nesting == bracket_nesting) {
            switch (token.kind) {
                .comma => {
                    if (clauses.items.len == 0) {
                        clauses.deinit(self.allocator);
                        return null;
                    }
                    // Invalid trailing comma after clauses; keep scanning to ']'
                    // so comprehension `for`/`if` keywords are not misread as statements.
                },
                .kw_for => {
                    if (clauses.items.len == 0) {
                        first_for_start = token.span.start;
                    } else if (clauses.items[clauses.items.len - 1].tail_start == 0) {
                        clauses.items[clauses.items.len - 1].tail_start = token.span.start;
                    }
                    copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
                    if (copy.current.kind != .identifier) {
                        clauses.deinit(self.allocator);
                        return null;
                    }
                    const name_tok = copy.current;
                    try clauses.append(self.allocator, .{
                        .name = copy.text(name_tok),
                        .name_span = name_tok.span,
                        .tail_start = 0,
                    });
                    copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
                    if (copy.current.kind == .kw_in) {
                        copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
                    }
                    continue;
                },
                .kw_if => {
                    if (try isConditionalIf(self.allocator, &copy, 0)) {
                        try blocks.append(self.allocator, .{ .kind = .block, .nesting = copy.lexer.nesting });
                        copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
                        continue;
                    }
                    if (clauses.items.len == 0) {
                        clauses.deinit(self.allocator);
                        return null;
                    }
                    if (clauses.items[clauses.items.len - 1].tail_start == 0) {
                        clauses.items[clauses.items.len - 1].tail_start = token.span.start;
                    }
                    copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
                    continue;
                },
                else => {},
            }
        }
        if (at_statement_level) {
            switch (token.kind) {
                .kw_for, .kw_while => try blocks.append(self.allocator, .{ .kind = .loop_pending, .nesting = copy.lexer.nesting }),
                .kw_do => {
                    if (blocks.items[blocks.items.len - 1].kind == .loop_pending) {
                        blocks.items[blocks.items.len - 1].kind = .block;
                    } else {
                        try blocks.append(self.allocator, .{ .kind = .block, .nesting = copy.lexer.nesting });
                    }
                },
                .kw_block, .kw_if, .kw_fn, .kw_expand_block, .kw_struct, .kw_precedence => try blocks.append(self.allocator, .{ .kind = .block, .nesting = copy.lexer.nesting }),
                .kw_end => _ = blocks.pop(),
                else => {},
            }
        } else {
            switch (token.kind) {
                .kw_block, .kw_do => try blocks.append(self.allocator, .{ .kind = .block, .nesting = copy.lexer.nesting }),
                .kw_if => if (try isConditionalIf(self.allocator, &copy, 0)) {
                    try blocks.append(self.allocator, .{ .kind = .block, .nesting = copy.lexer.nesting });
                },
                else => {},
            }
        }
        copy.advance() catch |err| return if (err == error.OutOfMemory) err else null;
    }
    clauses.deinit(self.allocator);
    return null;
}

pub fn scan(self: *HeaderScanner, plan: Plan) anyerror!void {
    const lbracket = self.parser.current;
    const bracket_nesting = self.parser.lexer.nesting;
    const outer_scope = self.active;
    const base_frames = self.frames.items.len;

    try self.parser.advance();
    self.statement_start = false;

    // Element scope binds all top-level `for` variables, later clauses shadowing earlier ones.
    const expr_scope = try self.open(.loop, lbracket.span.end);
    var idx = plan.clauses.len;
    while (idx > 0) {
        idx -= 1;
        const clause = plan.clauses[idx];
        try self.addLocal(expr_scope, .{ .name = clause.name, .span = clause.name_span });
    }

    while (self.parser.current.kind != .eof and self.parser.current.span.start < plan.first_for_start) {
        try self.scanToken();
    }
    self.setScopeEnd(expr_scope, plan.first_for_start);
    self.active = outer_scope;

    var opened: std.ArrayList(ScopeId) = .empty;
    defer opened.deinit(self.allocator);
    var next_clause: usize = 0;
    var pending_tail: ?usize = null;

    while (self.parser.current.kind != .eof and self.parser.current.span.start < plan.rbracket_start) {
        if (pending_tail) |clause_index| {
            const tail_start = plan.clauses[clause_index].tail_start;
            if (self.parser.current.span.start == tail_start) {
                const clause = plan.clauses[clause_index];
                const scope_id = try self.open(.loop, tail_start);
                try self.addLocal(scope_id, .{ .name = clause.name, .span = clause.name_span });
                try opened.append(self.allocator, scope_id);
                pending_tail = null;
            }
        }
        const at_top = self.frames.items.len == base_frames and self.parser.lexer.nesting == bracket_nesting;
        if (at_top and self.parser.current.kind == .kw_for and next_clause < plan.clauses.len) {
            pending_tail = next_clause;
            next_clause += 1;
            try self.parser.advance();
            if (self.parser.current.kind == .identifier) try self.parser.advance();
            if (self.parser.current.kind == .kw_in) try self.parser.advance();
            self.statement_start = false;
            continue;
        }
        if (at_top and self.parser.current.kind == .kw_if and !try isConditionalIf(self.allocator, &self.parser, 0)) {
            try self.parser.advance();
            self.statement_start = false;
            continue;
        }
        try self.scanToken();
    }

    for (opened.items) |scope_id| {
        self.setScopeEnd(scope_id, plan.rbracket_start);
    }
    self.active = outer_scope;
    if (self.parser.current.kind == .rbracket) try self.parser.advance();
    self.statement_start = false;
}
