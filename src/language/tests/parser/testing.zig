//! Test helpers shared by parser, compiler, VM and tooling unit tests.
const std = @import("std");
const SourceParser = @import("../../Parser.zig").SourceParser;

/// A stand-in for the native source parser in unit tests: a block runs to
/// its matching bracket, `huak.name` is found by text, `#let huak` marks a
/// rebinding and any other `huak` is a whole-value use. Native parsing is
/// covered by the integration suites.
pub const TestSourceParser = struct {
    var marker: u8 = 0;
    pub const parser: SourceParser = .{ .ptr = &marker, .vtable = &.{ .block = block, .uses = uses } };

    pub fn block(_: *anyopaque, input: []const u8) !usize {
        if (input.len == 0 or input[0] != '[') return error.UnexpectedTestBlock;
        var depth: usize = 0;
        for (input, 0..) |byte, index| switch (byte) {
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) return index + 1;
            },
            else => {},
        };
        return error.UnexpectedTestBlock;
    }

    pub fn word(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte == '_';
    }

    pub fn uses(_: *anyopaque, allocator: std.mem.Allocator, code: []const u8, name: []const u8) !SourceParser.MemberUses {
        var found: std.ArrayList(SourceParser.MemberUse) = .empty;
        errdefer found.deinit(allocator);
        var from: usize = 0;
        var whole = false;
        const binding = "#let ";
        while (std.mem.findPos(u8, code, from, name)) |at| {
            from = at + name.len;
            if ((at > 0 and word(code[at - 1])) or (from < code.len and word(code[from]))) continue;
            var end = from + 1;
            while (end < code.len and word(code[end])) end += 1;
            if (from < code.len and code[from] == '.' and end > from + 1) {
                try found.append(allocator, .{ .member = code[from + 1 .. end], .start = from + 1, .end = end });
            } else if (!std.mem.endsWith(u8, code[0..at], binding)) whole = true;
        }
        return .{ .uses = try found.toOwnedSlice(allocator), .rebound = std.mem.find(u8, code, "#let huak") != null, .whole = whole };
    }
};
