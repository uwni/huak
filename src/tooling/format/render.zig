//! Token-and-trivia driven source rendering with unified block/delimiter
//! indentation and Zig-style comma-list expansion/collapsing.
const std = @import("std");
const Lexer = @import("../../language/Lexer.zig");
const format = @import("../format.zig");
const structure = @import("structure.zig");
const Indentation = @import("Indentation.zig");

const Token = structure.Token;
const Trivia = structure.Trivia;
const opensDelimiter = structure.opensDelimiter;
const closesDelimiter = structure.closesDelimiter;
const isOpensBlock = structure.isOpensBlock;

pub fn render(
    allocator: std.mem.Allocator,
    input: []const u8,
    tokens: []const Token,
    options: format.Options,
) ![]u8 {
    var renderer: Renderer = .{
        .allocator = allocator,
        .input = input,
        .tokens = tokens,
        .options = options,
        .default_eol = Trivia.defaultEol(input),
    };
    defer renderer.deinit();
    errdefer renderer.output.deinit(allocator);
    try renderer.output.ensureTotalCapacity(allocator, input.len);
    try renderer.run();
    return renderer.output.toOwnedSlice(allocator);
}

const Enclosing = union(enum) {
    block,
    delim: usize,
};

const Renderer = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    tokens: []const Token,
    options: format.Options,
    default_eol: []const u8,
    output: std.ArrayList(u8) = .empty,
    line_buf: std.ArrayList(u8) = .empty,
    line_tokens: std.ArrayList(Token) = .empty,
    enclosing: std.ArrayList(Enclosing) = .empty,
    indentation: Indentation = .{},

    fn deinit(self: *Renderer) void {
        self.line_buf.deinit(self.allocator);
        self.line_tokens.deinit(self.allocator);
        self.enclosing.deinit(self.allocator);
        self.indentation.deinit(self.allocator);
    }

    fn run(self: *Renderer) !void {
        if (self.tokens.len == 0) {
            try self.emitTokenlessFile();
            return;
        }
        try self.emitLeadingTrivia(self.input[0..self.tokens[0].span.start]);
        for (self.tokens, 0..) |token, index| {
            try self.emitToken(token, index);
            if (index + 1 < self.tokens.len) {
                const next = self.tokens[index + 1];
                const raw = self.input[token.span.end..next.span.start];
                try self.emitGap(token, next, index, raw);
            }
        }
        const last = self.tokens[self.tokens.len - 1];
        try self.emitTrailingTrivia(last, self.input[last.span.end..]);
    }

    fn emitTokenlessFile(self: *Renderer) !void {
        if (self.input.len == 0) return;
        var iter = Trivia.lines(self.input);
        var emitted = false;
        while (iter.next()) |item| {
            if (item.eol.len == 0 and item.comment == null and item.leading_ws.len == 0 and emitted) break;
            const eol = if (item.eol.len != 0) item.eol else self.default_eol;
            if (item.comment) |comment| {
                try self.line_buf.appendSlice(self.allocator, comment);
                try self.flushLine(eol);
            } else {
                try self.flushBlank(eol);
            }
            emitted = true;
        }
    }

    fn emitLeadingTrivia(self: *Renderer, raw: []const u8) !void {
        var iter = Trivia.lines(raw);
        while (iter.next()) |item| {
            if (item.eol.len == 0) break;
            if (item.comment) |comment| {
                try self.line_buf.appendSlice(self.allocator, comment);
                try self.flushLine(item.eol);
            } else {
                try self.flushBlank(item.eol);
            }
        }
    }

    fn emitTrailingTrivia(self: *Renderer, last: Token, raw: []const u8) !void {
        var iter = Trivia.lines(raw);
        const first = iter.next() orelse {
            try self.flushLine(self.default_eol);
            return;
        };
        if (first.comment) |comment| {
            try self.appendCommentPrefix(last, first.leading_ws);
            try self.line_buf.appendSlice(self.allocator, comment);
        }
        try self.flushLine(if (first.eol.len != 0) first.eol else self.default_eol);
        if (first.eol.len == 0) return;
        while (iter.next()) |item| {
            if (item.eol.len == 0) {
                if (item.comment) |comment| {
                    try self.line_buf.appendSlice(self.allocator, comment);
                    try self.flushLine(self.default_eol);
                } else if (item.leading_ws.len != 0) {
                    try self.flushBlank(self.default_eol);
                }
                break;
            }
            if (item.comment) |comment| {
                try self.line_buf.appendSlice(self.allocator, comment);
                try self.flushLine(item.eol);
            } else {
                try self.flushBlank(item.eol);
            }
        }
    }

    fn emitToken(self: *Renderer, token: Token, index: usize) !void {
        try self.line_buf.appendSlice(self.allocator, self.input[token.span.start..token.span.end]);
        try self.line_tokens.append(self.allocator, token);
        const kind = token.kind orelse return;
        if (opensDelimiter(kind)) {
            try self.enclosing.append(self.allocator, .{ .delim = index });
        } else if (closesDelimiter(kind)) {
            if (self.enclosing.items.len != 0 and self.enclosing.items[self.enclosing.items.len - 1] == .delim) {
                _ = self.enclosing.pop();
            }
        } else if (isOpensBlock(kind)) {
            try self.enclosing.append(self.allocator, .block);
        } else if (kind == format.closes_block) {
            if (self.enclosing.items.len != 0 and self.enclosing.items[self.enclosing.items.len - 1] == .block) {
                _ = self.enclosing.pop();
            }
        }
    }

    fn emitGap(self: *Renderer, left: Token, right: Token, left_index: usize, raw: []const u8) !void {
        if (self.enclosing.items.len != 0) switch (self.enclosing.items[self.enclosing.items.len - 1]) {
            .delim => |open_index| {
                const open_tok = self.tokens[open_index];
                if (open_tok.role.isCommaList()) {
                    const close_index = open_tok.pair orelse open_index;
                    const is_boundary = left_index == open_index or
                        left_index + 1 == close_index or
                        left.kind == .comma or
                        right.kind == .comma or
                        left.param_semicolon or
                        right.param_semicolon;
                    if (is_boundary) {
                        switch (open_tok.layout) {
                            .compact => try self.emitCompactBoundary(left, right, left_index, open_index, close_index),
                            .expanded => try self.emitExpandedBoundary(left, right, left_index, open_index, close_index, raw),
                        }
                        return;
                    }
                }
            },
            .block => {},
        };

        if (!Trivia.hasNewline(raw)) {
            try self.emitInlineGap(left, right, raw);
        } else {
            try self.emitBreakGap(raw, left, false, false);
        }
    }

    fn emitCompactBoundary(
        self: *Renderer,
        left: Token,
        right: Token,
        left_index: usize,
        open_index: usize,
        close_index: usize,
    ) !void {
        if (left_index == open_index or
            left_index + 1 == close_index or
            right.kind == .comma or
            right.param_semicolon) return;
        if (left.kind == .comma or left.param_semicolon) {
            try self.line_buf.append(self.allocator, ' ');
        }
    }

    fn emitExpandedBoundary(
        self: *Renderer,
        left: Token,
        right: Token,
        left_index: usize,
        open_index: usize,
        close_index: usize,
        raw: []const u8,
    ) !void {
        const before_close = left_index + 1 == close_index;
        if (left_index == open_index) {
            try self.emitBreakGap(raw, left, true, before_close);
        } else if (left.kind == .comma or left.param_semicolon) {
            try self.emitBreakGap(raw, left, false, before_close);
        } else if (before_close) {
            try self.emitBreakGap(raw, left, false, true);
        } else if (right.kind == .comma or right.param_semicolon) {
            if (Trivia.hasComment(raw)) {
                try self.emitBreakGap(raw, left, false, false);
            }
        }
    }

    fn emitInlineGap(self: *Renderer, left: Token, right: Token, raw: []const u8) !void {
        if (right.kind == .comma or
            right.kind == .colon or
            right.kind == .question or
            right.param_semicolon or
            ((left.kind == .comma or left.value_colon) and closesDelimiter(right.kind))) return;
        if (needsSpaceAfter(left) or spaced(right.kind)) {
            try self.line_buf.append(self.allocator, ' ');
        } else {
            try self.line_buf.appendSlice(self.allocator, raw);
        }
    }

    fn emitBreakGap(
        self: *Renderer,
        raw: []const u8,
        left: Token,
        strip_leading_blanks: bool,
        strip_trailing_blanks: bool,
    ) !void {
        var iter = Trivia.lines(raw);
        const first = iter.next() orelse {
            try self.flushLine(self.default_eol);
            return;
        };
        if (first.comment) |comment| {
            try self.appendCommentPrefix(left, first.leading_ws);
            try self.line_buf.appendSlice(self.allocator, comment);
        }
        try self.flushLine(if (first.eol.len != 0) first.eol else self.default_eol);
        if (first.eol.len == 0) return;

        var seen_comment = first.comment != null;
        var pending_blanks: usize = 0;
        var pending_eol = self.default_eol;
        while (iter.next()) |mid| {
            if (mid.eol.len == 0) break;
            if (mid.comment) |comment| {
                for (0..pending_blanks) |_| try self.flushBlank(pending_eol);
                pending_blanks = 0;
                seen_comment = true;
                try self.line_buf.appendSlice(self.allocator, comment);
                try self.flushLine(mid.eol);
            } else if (!strip_leading_blanks or seen_comment) {
                pending_blanks += 1;
                pending_eol = mid.eol;
            }
        }
        if (!strip_trailing_blanks) {
            for (0..pending_blanks) |_| try self.flushBlank(pending_eol);
        }
    }

    fn appendCommentPrefix(self: *Renderer, left: Token, leading_ws: []const u8) !void {
        if (needsSpaceAfter(left)) {
            try self.line_buf.append(self.allocator, ' ');
        } else {
            try self.line_buf.appendSlice(self.allocator, leading_ws);
        }
    }

    fn flushBlank(self: *Renderer, eol: []const u8) !void {
        try self.output.appendSlice(self.allocator, eol);
    }

    fn flushLine(self: *Renderer, eol: []const u8) !void {
        if (self.line_buf.items.len != 0) {
            const depth = self.indentation.lineDepth(self.line_tokens.items);
            const indent_byte: u8 = if (self.options.insert_spaces) ' ' else '\t';
            const indent_count = depth * if (self.options.insert_spaces) self.options.tab_size else @as(usize, 1);
            try self.output.appendNTimes(self.allocator, indent_byte, indent_count);
            try self.output.appendSlice(self.allocator, self.line_buf.items);
            try self.output.appendSlice(self.allocator, eol);
            try self.indentation.advance(self.allocator, self.line_tokens.items, depth);
        } else {
            try self.output.appendSlice(self.allocator, eol);
        }
        self.line_buf.clearRetainingCapacity();
        self.line_tokens.clearRetainingCapacity();
    }
};

fn spaced(kind: ?Lexer.Kind) bool {
    return switch (kind orelse return false) {
        .assign, .coalesce, .declare, .equal, .greater, .greater_equal, .less, .less_equal, .not_equal, .plus_assign => true,
        else => false,
    };
}

fn needsSpaceAfter(token: Token) bool {
    return token.value_colon or token.param_semicolon or token.kind == .comma or spaced(token.kind);
}
