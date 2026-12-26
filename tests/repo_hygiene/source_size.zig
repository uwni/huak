//! Source budget shared by the Git index check and the working-tree test.
//! Count UTF-8 bytes of code, preserving the contents of literals. Comments
//! (including doc comments) and whitespace between tokens have no cost.
const std = @import("std");
pub const limit = 20_000;

const Syntax = enum {
    zig,
    huak,
    typst,
    c,
    rust,
    js,
    css,
    html,
    hash,
    mp,
    plain,

    fn of(path: []const u8) Syntax {
        const ext = std.Io.Dir.path.extension(path);
        const types = .{
            .{ ".zig", .zig },   .{ ".zon", .zig },   .{ ".huak", .huak },
            .{ ".typ", .typst }, .{ ".rs", .rust },   .{ ".js", .js },
            .{ ".json", .js },   .{ ".jsonc", .js },  .{ ".c", .c },
            .{ ".h", .c },       .{ ".cpp", .c },     .{ ".hpp", .c },
            .{ ".cc", .c },      .{ ".hxx", .c },     .{ ".css", .css },
            .{ ".html", .html }, .{ ".sh", .hash },   .{ ".yaml", .hash },
            .{ ".yml", .hash },  .{ ".toml", .hash }, .{ ".mp", .mp },
        };
        inline for (types) |pair| if (std.ascii.eqlIgnoreCase(ext, pair[0])) return pair[1];
        const name = std.Io.Dir.path.basename(path);
        for ([_][]const u8{ "pre-commit", ".gitignore", ".gitattributes", ".vscodeignore" }) |candidate| {
            if (std.mem.eql(u8, name, candidate)) return .hash;
        }
        return .plain;
    }
};

fn zigBytes(source: [:0]const u8) usize {
    var lexer = std.zig.Tokenizer.init(source);
    var size: usize = 0;
    while (true) {
        const token = lexer.next();
        switch (token.tag) {
            .eof => return size,
            .doc_comment, .container_doc_comment => {},
            else => size += token.loc.end - token.loc.start,
        }
    }
}

fn blockEnd(s: []const u8, nested: bool) usize {
    var depth: usize = 1;
    var i: usize = 2;
    while (i + 1 < s.len) {
        if (s[i] == '*' and s[i + 1] == '/') {
            depth -= 1;
            if (depth == 0) return i + 2;
            i += 2;
        } else if (nested and s[i] == '/' and s[i + 1] == '*') {
            depth += 1;
            i += 2;
        } else i += 1;
    }
    return s.len;
}

fn rawEnd(s: []const u8, lang: Syntax) ?usize {
    if (lang == .rust and s[0] == 'r') {
        var i: usize = 1;
        while (i < s.len and s[i] == '#') i += 1;
        if (i == s.len or s[i] != '"') return null;
        const hashes = s[1..i];
        while (std.mem.findScalarPos(u8, s, i + 1, '"')) |q| {
            if (std.mem.startsWith(u8, s[q + 1 ..], hashes)) return q + 1 + hashes.len;
            i = q;
        }
        return s.len;
    }
    if (lang == .c and std.mem.startsWith(u8, s, "R\"")) {
        const open = std.mem.findScalar(u8, s[2..@min(19, s.len)], '(') orelse return null;
        const delim = s[2..][0..open];
        var i = 3 + open;
        while (std.mem.findScalarPos(u8, s, i, ')')) |q| {
            const end = q + 1 + delim.len;
            if (end < s.len and s[end] == '"' and std.mem.startsWith(u8, s[q + 1 ..], delim)) return end + 1;
            i = q + 1;
        }
        return s.len;
    }
    return null;
}

fn literal(s: []const u8, lang: Syntax) usize {
    if (rawEnd(s, lang)) |end| return end;
    const quote = s[0];
    if (quote == '`' and (lang == .typst or lang == .huak)) {
        var n: usize = 1;
        while (n < s.len and s[n] == '`') n += 1;
        const end = std.mem.findPos(u8, s, n, s[0..n]) orelse return n;
        return end + n;
    }
    if (quote == '\'') {
        if (lang == .huak or lang == .typst or lang == .mp) return 1;
        // A lifetime such as 'a or 'static does not open a Rust string.
        if (lang == .rust and s.len > 1 and (std.ascii.isAlphabetic(s[1]) or s[1] == '_') and
            (s.len < 3 or s[2] != '\'')) return 1;
    } else if (quote != '"' and !(quote == '`' and lang == .js)) return 1;
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == quote) return i + 1;
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
    }
    return s.len;
}

pub fn count(path: []const u8, source: [:0]const u8) usize {
    const lang = Syntax.of(path);
    if (lang == .zig) return zigBytes(source);
    if (lang == .plain) return source.len;
    const slash = lang == .huak or lang == .typst or lang == .c or lang == .rust or lang == .js;
    var size: usize = 0;
    var i: usize = 0;
    while (i < source.len) {
        const s = source[i..];
        if (std.ascii.isWhitespace(s[0])) {
            i += 1;
        } else if ((slash and std.mem.startsWith(u8, s, "//")) or
            (lang == .hash and s[0] == '#' and (i == 0 or std.ascii.isWhitespace(source[i - 1]))) or
            (lang == .mp and s[0] == '%'))
        {
            i += std.mem.findScalar(u8, s, '\n') orelse s.len;
        } else if ((slash or lang == .css) and std.mem.startsWith(u8, s, "/*")) {
            // Huak can contain embedded Typst, which accepts nested blocks.
            i += blockEnd(s, lang == .rust or lang == .typst or lang == .huak);
        } else if (lang == .html and std.mem.startsWith(u8, s, "<!--")) {
            i += if (std.mem.findPos(u8, s, 4, "-->")) |end| end + 3 else s.len;
        } else {
            const len = literal(s, lang);
            i += len;
            size += len;
        }
    }
    return size;
}

test "file, declaration, ordinary and inline comments cost zero" {
    const notes = "//! module\r\n   /// docs\n//// separator\n// \"quote\n\t// last";
    inline for (.{ "api.huak", "api.ZIG", "api.zon", "app.rs" }) |path| {
        try std.testing.expectEqual(0, count(path, notes));
        try std.testing.expectEqual(count(path, "x = 3;"), count(path, notes ++ "\nx = 3; // text\n"));
    }
    var large: [limit + 1:0]u8 = @splat('x');
    try std.testing.expectEqual(limit + 1, count("a.huak", &large));
    try std.testing.expectEqual(limit, count("a.huak", large[1..]));
    @memcpy(large[0..2], "//");
    try std.testing.expectEqual(0, count("a.huak", &large));
}

test "comment markers in strings and raw literals remain code" {
    const url = "\"https://a\\\" // b\"";
    inline for (.{ "a.huak", "b.zig", "c.rs", "d.cpp", "e.js" }) |path| {
        try std.testing.expectEqual(url.len, count(path, url ++ " // end"));
    }
    const multiline = "\\\\// literal";
    try std.testing.expectEqual(multiline.len, count("a.zig", multiline));
    const raw = "r##\"a\" // /* b */\"##";
    try std.testing.expectEqual(raw.len, count("a.rs", raw ++ " // end"));
    const cpp = "R\"tag(\" // hi)tag\"";
    try std.testing.expectEqual(cpp.len, count("a.cpp", cpp ++ " /* end */"));
    try std.testing.expectEqual(3, count("a.huak", "x / y // division"));
}

test "block comments leave the code on either side intact" {
    try std.testing.expectEqual(2, count("a.c", "a/*\n// */b"));
    try std.testing.expectEqual(2, count("a.css", "a/* text */ b"));
    try std.testing.expectEqual(2, count("a.rs", "a/* a /* b */ c */b"));
    try std.testing.expectEqual(2, count("a.typ", "a/* a /* b */ c */b"));
    try std.testing.expectEqual(7, count("a.huak", "typ[a/* a /* b */ c */b]"));
    try std.testing.expectEqual(9, count("a.huak", "typ[`//`] // caption"));
    try std.testing.expectEqual(2, count("a.html", "a<!-- a\nb -->b"));
    try std.testing.expectEqual(3, count("a.yml", "\"#\" # note"));
    try std.testing.expectEqual(2, count("a.mp", "a % comment\nb"));
    try std.testing.expectEqual(4, count("file.dat", "//xx"));
}
