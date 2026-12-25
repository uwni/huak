//! Lightweight Typst markup to Markdown fallback for LSP hover presentation.
//! Preserves code blocks, inline code, math (`$...$`), and lists; maps common
//! Typst headings, emphasis, links, and Huak doc fence tags to Markdown.
const std = @import("std");
const ExampleKind = @import("model.zig").ExampleKind;

pub fn fromTypst(allocator: std.mem.Allocator, typst: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, typst, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(allocator, '\n');
        first = false;
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            if (!in_fence) {
                in_fence = true;
                const indent = line[0 .. line.len - trimmed.len];
                const tag = std.mem.trim(u8, trimmed[3..], " \t\r");
                try out.appendSlice(allocator, indent);
                if (ExampleKind.fromFenceTag(tag) != null) {
                    try out.appendSlice(allocator, "```huak");
                } else {
                    try out.appendSlice(allocator, trimmed);
                }
            } else {
                in_fence = false;
                try out.appendSlice(allocator, line);
            }
            continue;
        }
        if (in_fence) {
            try out.appendSlice(allocator, line);
            continue;
        }
        try convertLine(allocator, &out, line);
    }
    return out.toOwnedSlice(allocator);
}

fn convertLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len > 0 and trimmed[0] == '=') {
        var level: usize = 0;
        while (level < trimmed.len and trimmed[level] == '=') level += 1;
        if (level <= 6 and level < trimmed.len and trimmed[level] == ' ') {
            for (0..level) |_| try out.append(allocator, '#');
            try out.append(allocator, ' ');
            try convertInline(allocator, out, trimmed[level + 1 ..]);
            return;
        }
    }
    try convertInline(allocator, out, line);
}

fn convertInline(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '\\' and i + 1 < text.len) {
            try out.appendSlice(allocator, text[i .. i + 2]);
            i += 2;
            continue;
        }
        if (ch == '`' or ch == '$') {
            if (findVerbatimEnd(text, i + 1, ch)) |end| {
                try out.appendSlice(allocator, text[i .. end + 1]);
                i = end + 1;
                continue;
            }
        }
        if (std.mem.startsWith(u8, text[i..], "#link(\"")) {
            if (parseTypstLink(text[i..])) |link| {
                try out.append(allocator, '[');
                try convertInline(allocator, out, link.label);
                try out.appendSlice(allocator, "](");
                try out.appendSlice(allocator, link.url);
                try out.append(allocator, ')');
                i += link.consumed;
                continue;
            }
        }
        if (ch == '*' and i + 1 < text.len and text[i + 1] != ' ' and text[i + 1] != '*') {
            if (findClosingDelimiter(text, i + 1, '*')) |end| {
                try out.appendSlice(allocator, "**");
                try convertInline(allocator, out, text[i + 1 .. end]);
                try out.appendSlice(allocator, "**");
                i = end + 1;
                continue;
            }
        }
        if (ch == '_' and !isWordByteBefore(text, i) and i + 1 < text.len and text[i + 1] != ' ' and text[i + 1] != '_') {
            if (findClosingDelimiter(text, i + 1, '_')) |end| if (!isWordByteAfter(text, end)) {
                try out.append(allocator, '*');
                try convertInline(allocator, out, text[i + 1 .. end]);
                try out.append(allocator, '*');
                i = end + 1;
                continue;
            };
        }
        try out.append(allocator, ch);
        i += 1;
    }
}

fn findVerbatimEnd(text: []const u8, start: usize, delim: u8) ?usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (delim == '$' and text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (text[i] == delim) return i;
    }
    return null;
}

fn findClosingDelimiter(text: []const u8, start: usize, delim: u8) ?usize {
    var i = start;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (text[i] == '`' or text[i] == '$') {
            i = findVerbatimEnd(text, i + 1, text[i]) orelse return null;
            continue;
        }
        if (text[i] == delim and i > start and text[i - 1] != ' ') return i;
    }
    return null;
}

fn isWordByteBefore(text: []const u8, pos: usize) bool {
    return pos > 0 and (std.ascii.isAlphanumeric(text[pos - 1]) or text[pos - 1] == '_');
}

fn isWordByteAfter(text: []const u8, pos: usize) bool {
    return pos + 1 < text.len and (std.ascii.isAlphanumeric(text[pos + 1]) or text[pos + 1] == '_');
}

const LinkMatch = struct { url: []const u8, label: []const u8, consumed: usize };

fn parseTypstLink(slice: []const u8) ?LinkMatch {
    var i: usize = "#link(\"".len;
    const url_start = i;
    while (i < slice.len) : (i += 1) {
        if (slice[i] == '\\' and i + 1 < slice.len) {
            i += 1;
            continue;
        }
        if (slice[i] == '"') break;
    }
    if (i >= slice.len or slice[i] != '"') return null;
    const url_end = i;
    if (url_end + 2 >= slice.len or slice[url_end + 1] != ')' or slice[url_end + 2] != '[') return null;
    const label_start = url_end + 3;
    var depth: usize = 1;
    var j = label_start;
    while (j < slice.len) : (j += 1) {
        if (slice[j] == '\\' and j + 1 < slice.len) {
            j += 1;
            continue;
        }
        if (slice[j] == '[') depth += 1 else if (slice[j] == ']') {
            depth -= 1;
            if (depth == 0) return .{ .url = slice[url_start..url_end], .label = slice[label_start..j], .consumed = j + 1 };
        }
    }
    return null;
}

test "typst markup degrades cleanly to markdown for hover" {
    const input =
        \\= Overview
        \\Use *bold*, _italic_, `foo_bar`, and $a_1 * b_2$.
        \\See #link("https://example.com")[nested [label] *here*] and `snake_case` names.
        \\Unclosed *star and trailing \ stay intact, as do foo_bar_baz and \*escaped\*.
        \\```example
        \\x := foo_bar * 2
        \\```
    ;
    const expected =
        \\# Overview
        \\Use **bold**, *italic*, `foo_bar`, and $a_1 * b_2$.
        \\See [nested [label] **here**](https://example.com) and `snake_case` names.
        \\Unclosed *star and trailing \ stay intact, as do foo_bar_baz and \*escaped\*.
        \\```huak
        \\x := foo_bar * 2
        \\```
    ;
    const rendered = try fromTypst(std.testing.allocator, input);
    defer std.testing.allocator.free(rendered);
    try std.testing.expectEqualStrings(expected, rendered);
}
