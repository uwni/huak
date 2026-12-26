//! Condense only undocumented mixfix forms that differ at one literal word.
//! A choice never implies an unregistered combination of two independent slots.
const std = @import("std");
const Command = @import("model.zig").CommandDoc;

pub fn group(arena: std.mem.Allocator, commands: []const Command) ![]const Command {
    const used = try arena.alloc(bool, commands.len);
    @memset(used, false);
    var out: std.ArrayList(Command) = .empty;
    for (commands, 0..) |command, i| {
        if (used[i]) continue;
        try out.append(arena, command);
        if (command.doc != null or command.signature != null) continue;
        const syntax = command.syntax;
        var words = std.mem.tokenizeScalar(u8, syntax, ' ');
        _ = words.next(); // Keep the head of the command.
        while (words.next()) |word| {
            if (!isLiteral(word)) continue;
            const prefix = syntax[0 .. words.index - word.len];
            const suffix = syntax[words.index..];
            var choices: std.ArrayList([]const u8) = .empty;
            for (commands[i + 1 ..], i + 1..) |other, j| {
                if (used[j] or other.doc != null or other.signature != null) continue;
                const s = other.syntax;
                if (s.len <= prefix.len + suffix.len or !std.mem.startsWith(u8, s, prefix) or !std.mem.endsWith(u8, s, suffix)) continue;
                const alt = s[prefix.len .. s.len - suffix.len];
                if (!isLiteral(alt) or std.mem.findScalar(u8, alt, ' ') != null) continue;
                if (choices.items.len == 0) try choices.append(arena, word);
                try choices.append(arena, alt);
                used[j] = true;
            }
            if (choices.items.len > 0) {
                const variants = try std.mem.join(arena, " | ", choices.items);
                out.items[out.items.len - 1].syntax = try arena.print("{s}({s}){s}", .{ prefix, variants, suffix });
                break;
            }
        }
    }
    return out.toOwnedSlice(arena);
}

fn isLiteral(word: []const u8) bool {
    return !std.mem.eql(u8, word, "_") and !(word[0] == '<' and word[word.len - 1] == '>');
}
