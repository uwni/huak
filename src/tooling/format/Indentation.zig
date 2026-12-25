//! Unified block-and-delimiter indentation tracker for token-driven formatting.
const std = @import("std");
const Lexer = @import("../../language/Lexer.zig");
const format = @import("../format.zig");
const structure = @import("structure.zig");

const Token = structure.Token;
const opensDelimiter = structure.opensDelimiter;
const closesDelimiter = structure.closesDelimiter;
const isOpensBlock = structure.isOpensBlock;
const isLeadsOut = structure.isLeadsOut;

const Scope = union(enum) {
    block: usize,
    delim: usize,
};

const PendingLoop = struct {
    depth: usize,
    scope_len: usize,
};

const Indentation = @This();

scopes: std.ArrayList(Scope) = .empty,
pending_loops: std.ArrayList(PendingLoop) = .empty,
continuation: ?usize = null,

pub fn deinit(self: *Indentation, allocator: std.mem.Allocator) void {
    self.scopes.deinit(allocator);
    self.pending_loops.deinit(allocator);
}

pub fn lineDepth(self: *const Indentation, line_tokens: []const Token) usize {
    if (line_tokens.len != 0) {
        var closing: usize = 0;
        for (line_tokens) |token| {
            if (!closesDelimiter(token.kind)) break;
            closing += 1;
        }
        if (closing != 0) {
            var remaining = closing;
            var idx = self.scopes.items.len;
            while (idx > 0) {
                idx -= 1;
                switch (self.scopes.items[idx]) {
                    .delim => |base| {
                        remaining -= 1;
                        if (remaining == 0) return base;
                    },
                    .block => break,
                }
            }
        }
        if (line_tokens[0].kind) |kind| {
            if (isLeadsOut(kind)) {
                var idx = self.scopes.items.len;
                while (idx > 0) {
                    idx -= 1;
                    switch (self.scopes.items[idx]) {
                        .block => |base| return base,
                        .delim => {},
                    }
                }
                return 0;
            }
        }
    }
    if (self.continuation) |depth| return depth;
    if (self.scopes.items.len != 0) {
        return switch (self.scopes.items[self.scopes.items.len - 1]) {
            .block, .delim => |base| base + 1,
        };
    }
    return 0;
}

pub fn advance(self: *Indentation, allocator: std.mem.Allocator, line_tokens: []const Token, depth: usize) !void {
    if (line_tokens.len == 0) return;
    var last: ?Token = null;
    var previous: ?Lexer.Kind = null;
    for (line_tokens) |token| {
        previous = if (last) |item| item.kind else null;
        last = token;
        const kind = token.kind orelse continue;
        if (token.comprehension_clause or token.function_type_kw) continue;
        if (kind == .kw_for or kind == .kw_while) {
            try self.pending_loops.append(allocator, .{ .depth = depth, .scope_len = self.scopes.items.len });
            continue;
        }
        if (isOpensBlock(kind)) {
            var base = depth;
            if (kind == .kw_do and self.pending_loops.items.len != 0) {
                const pending = self.pending_loops.items[self.pending_loops.items.len - 1];
                if (pending.scope_len == self.scopes.items.len) {
                    base = pending.depth;
                    _ = self.pending_loops.pop();
                }
            }
            try self.scopes.append(allocator, .{ .block = base });
            continue;
        }
        if (kind == format.closes_block) {
            if (self.scopes.items.len != 0 and self.scopes.items[self.scopes.items.len - 1] == .block) {
                _ = self.scopes.pop();
            }
        } else if (opensDelimiter(kind)) {
            try self.scopes.append(allocator, .{ .delim = depth });
        } else if (closesDelimiter(kind)) {
            if (self.scopes.items.len != 0 and self.scopes.items[self.scopes.items.len - 1] == .delim) {
                _ = self.scopes.pop();
            }
        }
    }
    if (last) |token| {
        const inside_delim = self.scopes.items.len != 0 and self.scopes.items[self.scopes.items.len - 1] == .delim;
        if (token.value_colon or continues(token.kind, previous, inside_delim)) {
            self.continuation = self.continuation orelse depth + 1;
        } else {
            self.continuation = null;
        }
    }
}

fn continues(kind: ?Lexer.Kind, previous: ?Lexer.Kind, inside_delim: bool) bool {
    // In the validated grammar, star after dot ends a wildcard import;
    // unlike multiplication it does not require a following operand.
    if (kind == .star and previous == .dot) return false;
    return switch (kind orelse return false) {
        .ampersand,
        .assign,
        .caret,
        .coalesce,
        .declare,
        .equal,
        .greater,
        .greater_equal,
        .kw_and,
        .kw_or,
        .less,
        .less_equal,
        .minus,
        .not_equal,
        .percent,
        .plus,
        .plus_assign,
        .slash,
        .smooth_join,
        .star,
        .straight_join,
        => true,
        .comma => !inside_delim,
        else => false,
    };
}
