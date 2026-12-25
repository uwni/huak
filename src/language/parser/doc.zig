//! Doc comment parsing (`//!` module docs and `///` item/field docs) and
//! strict attachment validation.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const Parser = @import("../Parser.zig");

pub const Context = enum { top_level, expand_block, inner };
pub const Target = enum { statement, field };

/// Whether `source[prev_end..next_start]` crosses exactly one line break with
/// only horizontal whitespace (no blank lines and no ordinary `//` comments).
pub fn isContiguousLineGap(text: []const u8, prev_end: usize, next_start: usize) bool {
    if (next_start < prev_end or next_start > text.len) return false;
    var newlines: usize = 0;
    for (text[prev_end..next_start]) |byte| switch (byte) {
        '\n' => newlines += 1,
        ' ', '\t', '\r' => {},
        else => return false,
    };
    return newlines == 1;
}

/// Whether the token at `start` is the first non-whitespace item on its line.
pub fn startsOwnLine(text: []const u8, start: usize) bool {
    var pos = start;
    while (pos > 0) {
        pos -= 1;
        switch (text[pos]) {
            '\n' => return true,
            ' ', '\t', '\r' => {},
            else => return false,
        }
    }
    return true;
}

/// Parse leading contiguous `//!` module doc comments at the top of a file.
pub fn parseModuleDoc(self: *Parser) !?source.Span {
    while (self.current.kind == .newline) try self.advance();
    if (self.current.kind != .module_doc_comment) return null;
    if (!startsOwnLine(self.lexer.source, self.current.span.start))
        return self.fail(self.current.span, "module doc comments must start on their own line", .{});
    const first = self.current.span;
    var last = first;
    try self.advance();
    while (true) {
        if (self.current.kind == .newline) try self.advance();
        if (self.current.kind != .module_doc_comment) break;
        if (!isContiguousLineGap(self.lexer.source, last.end, self.current.span.start))
            return self.fail(self.current.span, "module doc comments must be contiguous at the top of a file", .{});
        last = self.current.span;
        try self.advance();
    }
    return source.Span.join(first, last);
}

/// Parse a contiguous block of `///` lines immediately preceding a declaration
/// or struct field. Rejects dangling docs, blank lines, and intervening comments.
pub fn parseDocComment(self: *Parser, comptime target: Target) !?source.Span {
    if (self.current.kind != .doc_comment) return null;
    if (!startsOwnLine(self.lexer.source, self.current.span.start))
        return self.fail(self.current.span, "doc comments must start on their own line", .{});
    const first = self.current.span;
    var last = first;
    try self.advance();
    while (true) {
        if (self.current.kind == .newline) try self.advance();
        if (self.current.kind != .doc_comment) break;
        if (!startsOwnLine(self.lexer.source, self.current.span.start))
            return self.fail(self.current.span, "doc comments must start on their own line", .{});
        if (!isContiguousLineGap(self.lexer.source, last.end, self.current.span.start))
            return self.fail(self.current.span, "doc comments must be contiguous without blank lines or ordinary comments", .{});
        last = self.current.span;
        try self.advance();
    }
    const invalid_follower = switch (self.current.kind) {
        .eof, .kw_end, .kw_else, .kw_elseif, .rparen, .semicolon, .newline, .module_doc_comment => true,
        else => false,
    };
    const msg = switch (target) {
        .statement => "doc comment must immediately precede a declaration",
        .field => "doc comment must immediately precede a struct field",
    };
    if (invalid_follower or !isContiguousLineGap(self.lexer.source, last.end, self.current.span.start))
        return self.fail(source.Span.join(first, last), "{s}", .{msg});
    return source.Span.join(first, last);
}

/// Verify that a parsed statement may carry a `///` doc comment in the current context.
pub fn validateAttachment(self: *Parser, doc: source.Span, stmt: *const ast.Stmt) !void {
    switch (self.doc_context) {
        .top_level => switch (stmt.value) {
            .function, .expand_block, .structure, .parameter, .precedence_group, .mixfix_binding => return,
            .assignment => |a| if (a.declaration) return,
            .exported => |e| {
                if (e.names.len == 1) return;
                return self.fail(doc, "doc comment cannot attach to a multi-name export", .{});
            },
            .imported => |imp| {
                if (!imp.exported)
                    return self.fail(doc, "doc comment cannot attach to a private import", .{});
                const single = switch (imp.form) {
                    .namespace => true,
                    .selected => |s| s.len == 1,
                    .all => false,
                };
                if (single) return;
                return self.fail(doc, "doc comment can only attach to a single-symbol or namespace 'export import'", .{});
            },
            else => {},
        },
        .expand_block => switch (stmt.value) {
            .mixfix_binding => return,
            .assignment => |a| if (a.declaration) return,
            else => {},
        },
        .inner => {},
    }
    return self.fail(doc, "doc comments are only allowed on declarations, struct fields, and expand_block bindings", .{});
}

/// Strip `///` or `//!` prefixes and at most one leading space per line,
/// returning clean Typst markup allocated in `allocator`.
pub fn extractText(allocator: std.mem.Allocator, source_text: []const u8, span: source.Span) ![]u8 {
    const raw = source_text[span.start..span.end];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first_line = true;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trimStart(u8, line, " \t");
        const body = if (std.mem.startsWith(u8, trimmed, "///") or std.mem.startsWith(u8, trimmed, "//!"))
            trimmed[3..]
        else
            trimmed;
        const stripped = if (body.len != 0 and body[0] == ' ') body[1..] else body;
        if (!first_line) try out.append(allocator, '\n');
        first_line = false;
        try out.appendSlice(allocator, stripped);
    }
    return out.toOwnedSlice(allocator);
}

test "doc comments attach to declarations, struct fields, and expand_block bindings" {
    const input =
        \\//! Module overview.
        \\//!
        \\//! Second paragraph.
        \\
        \\/// A point with coordinates.
        \\export struct Point(
        \\    /// Horizontal coordinate.
        \\    x: length,
        \\    /// Vertical coordinate.
        \\    y: length = 0pt,
        \\)
        \\    /// Internal tag.
        \\    _kind: string = "point"
        \\end
        \\
        \\/// Exported constant with explicit type.
        \\export UNIT: length := 1cm
        \\
        \\/// Exported precedence group.
        \\export precedence styling
        \\    below addition
        \\    associativity left
        \\end
        \\
        \\/// Helper block.
        \\export expand_block scene(target: picture)
        \\    /// Local command.
        \\    put := object.draw
        \\    ...
        \\    target
        \\end
        \\
        \\//// Ordinary separator comment is ignored.
        \\x := 1
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?source.Diagnostic = null;
    var parser = try Parser.init(arena.allocator(), input, .{}, &diagnostic);
    const script = try parser.parse();
    try std.testing.expect(script.doc != null);
    const mod_doc = try extractText(arena.allocator(), input, script.doc.?);
    try std.testing.expectEqualStrings("Module overview.\n\nSecond paragraph.", mod_doc);
    try std.testing.expectEqual(@as(usize, 5), script.statements.len);

    const pt = script.statements[0];
    try std.testing.expectEqualStrings("A point with coordinates.", try extractText(arena.allocator(), input, pt.doc.?));
    const fields = pt.value.structure.fields;
    try std.testing.expectEqualStrings("Horizontal coordinate.", try extractText(arena.allocator(), input, fields[0].doc.?));
    try std.testing.expectEqualStrings("Vertical coordinate.", try extractText(arena.allocator(), input, fields[1].doc.?));
    try std.testing.expectEqualStrings("Internal tag.", try extractText(arena.allocator(), input, fields[2].doc.?));

    const unit = script.statements[1];
    try std.testing.expectEqualStrings("Exported constant with explicit type.", try extractText(arena.allocator(), input, unit.doc.?));
    try std.testing.expect(unit.value.exported.annotation != null);

    const prec = script.statements[2];
    try std.testing.expect(prec.value.precedence_group.exported);
    try std.testing.expectEqualStrings("Exported precedence group.", try extractText(arena.allocator(), input, prec.doc.?));

    const eb = script.statements[3];
    try std.testing.expectEqualStrings("Helper block.", try extractText(arena.allocator(), input, eb.doc.?));
    try std.testing.expectEqualStrings("Local command.", try extractText(arena.allocator(), input, eb.value.expand_block.body[0].doc.?));
    try std.testing.expect(script.statements[4].doc == null);
}

test "invalid doc comment placements are rejected" {
    const invalid = [_][]const u8{
        "/// dangling at eof",
        "/// blank line before fn\n\nfn f() end",
        "/// comment between\n// ordinary\nfn f() end",
        "/// multi export\nexport a, b",
        "/// private import\nimport math",
        "/// wildcard export import\nexport import math.*",
        "/// multi export import\nexport import math.{sin, cos}",
        "fn f()\n    /// inside fn\n    x := 1\nend",
        "x := 1\n//! late module doc",
        "//! first\n\n//! second",
        "struct S(\n    a: int, /// trailing\n    b: int,\n) end",
        "struct S\n    /// dangling field doc\nend",
    };
    for (invalid) |input| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var diagnostic: ?source.Diagnostic = null;
        var parser = try Parser.init(arena.allocator(), input, .{}, &diagnostic);
        try std.testing.expectError(error.LanguageError, parser.parse());
        try std.testing.expect(diagnostic != null);
    }
}
