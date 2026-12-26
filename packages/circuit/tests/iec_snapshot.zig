//! Cross-check the local 2020-12 snapshot without including the PDF in
//! the package. The geometry checks in iec.huak are independent of this.
const std = @import("std");
const Bytes = []const u8;
const edition = "IEC 60617:2020-12 DS";
const created = "IEC 60617 database snapshot created on 2020-12-01";

fn isId(word: Bytes) bool {
    if (word.len != 6 or (word[0] != 'S' and word[0] != 'A')) return false;
    for (word[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

// The first standalone identifier is the page heading. Later identifiers
// include cross-references and cannot establish the entry's page.
fn heading(page: Bytes) !Bytes {
    if (std.mem.find(u8, page, created) == null) return error.WrongIecSnapshotDate;
    var words = std.mem.tokenizeAny(u8, page, " \r\n\t");
    while (words.next()) |word| if (isId(word)) return word;
    return error.MissingIecHeading;
}

// A field may span several lines. Stop at the paragraph break before
// the next label so unrelated cross-references cannot satisfy a check.
fn related(page: Bytes, label: Bytes) std.mem.TokenIterator(u8, .any) {
    const field = if (std.mem.find(u8, page, label)) |pos| blk: {
        const text = std.mem.trimStart(u8, page[pos + label.len ..], " \t\r\n");
        break :blk text[0 .. std.mem.find(u8, text, "\n\n") orelse text.len];
    } else "";
    return std.mem.tokenizeAny(u8, field, " \t\r\n,;");
}

const Presets = std.StringHashMapUnmanaged(void);

pub fn readPresets(a: std.mem.Allocator, presets: Bytes) !Presets {
    var pending: Presets = .empty;
    errdefer pending.deinit(a);
    var exports = std.mem.tokenizeScalar(u8, presets, '\n');
    while (exports.next()) |line| {
        if (!std.mem.startsWith(u8, line, "export S")) continue;
        const id = std.mem.sliceTo(line["export ".len..], ' ');
        if (!isId(id)) return error.InvalidIecReference;
        if ((try pending.getOrPut(a, id)).found_existing) return error.DuplicateIecPreset;
    }
    if (pending.count() == 0) return error.MissingIecPresets;
    return pending;
}

fn verifyApplications(a: std.mem.Allocator, pages: []const Bytes, presets: *const Presets) !void {
    var entries: std.StringHashMapUnmanaged(Bytes) = .empty;
    defer entries.deinit(a);
    var replacements: std.StringHashMapUnmanaged(Bytes) = .empty;
    defer replacements.deinit(a);
    for (pages) |page| {
        if (std.mem.find(u8, page, "\nName:") == null) continue;
        const id = try heading(page);
        if (id[0] != 'S') continue;
        try entries.put(a, id, page);
        var former = related(page, "\nReplacing:");
        while (former.next()) |old| if (isId(old)) {
            try replacements.put(a, old, id);
        };
    }
    var pairs: usize = 0;
    var replaced: usize = 0;
    var codes = presets.keyIterator();
    while (codes.next()) |parent| {
        const entry = entries.get(parent.*) orelse return error.MissingIecPreset;
        var parts = related(entry, "\nApplies:");
        while (parts.next()) |id| {
            // Some entries still name a withdrawn part. Its successor's
            // Replacing field records the change, not a reverse citation.
            const part = entries.get(id) orelse {
                const current = replacements.get(id) orelse return error.UnknownIecPart;
                std.debug.print("{s} cites {s}, replaced by {s}.\n", .{ parent.*, id, current });
                replaced += 1;
                continue;
            };
            var users = related(part, "\nApplied in:");
            while (users.next()) |user| {
                if (std.mem.eql(u8, user, parent.*)) break;
            } else {
                std.debug.print("{s} is missing from Applied in of {s}\n", .{ parent.*, id });
                return error.WrongIecParent;
            }
            pairs += 1;
        }
    }
    if (pairs == 0) return error.MissingIecParts;
    std.debug.print("Verified {d} Applies / Applied in pairs and {d} replacements.\n", .{ pairs, replaced });
}

fn citedPage(pages: []const Bytes, ref: Bytes) !Bytes {
    if (ref.len < 10 or !isId(ref[0..6]) or !std.mem.eql(u8, ref[6..9], " p.")) return error.InvalidIecReference;
    const number = try std.fmt.parseInt(usize, ref[9..], 10);
    if (number == 0 or number > pages.len) return error.InvalidIecPage;
    return pages[number - 1];
}

fn verifyTable(pages: []const Bytes, references: Bytes) !void {
    const header = "| Applies |\n";
    const start = std.mem.find(u8, references, header) orelse return error.MissingIecTable;
    var rows = std.mem.splitScalar(u8, references[start + header.len ..], '\n');
    _ = rows.next(); // Markdown separator row.
    var count: usize = 0;
    while (rows.next()) |row| {
        if (row.len == 0) break;
        var fields = std.mem.tokenizeAny(u8, row, "|,");
        const parent = std.mem.trim(u8, fields.next() orelse return error.InvalidIecReference, " ");
        var applies = related(try citedPage(pages, parent), "\nApplies:");
        while (fields.next()) |raw| {
            const part = std.mem.trim(u8, raw, " ");
            _ = try citedPage(pages, part);
            const id = applies.next() orelse return error.MissingIecPart;
            if (!std.mem.eql(u8, id, part[0..6])) {
                std.debug.print("{s} applies {s}, expected {s}\n", .{ parent, id, part });
                return error.WrongIecPart;
            }
            count += 1;
        }
        if (isId(applies.next() orelse "")) return error.UnlistedIecPart;
    }
    if (count == 0) return error.MissingIecParts;
}

pub fn verify(a: std.mem.Allocator, text: Bytes, references: Bytes, presets: *const Presets) !void {
    var pages: [1971]Bytes = undefined;
    var split = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\x0c\r\n "), '\x0c');
    pages[0] = split.first();
    if (std.mem.find(u8, pages[0], edition) == null) return error.WrongIecEdition;
    for (pages[1..]) |*page| page.* = split.next() orelse return error.WrongIecPageCount;
    if (split.next() != null) return error.WrongIecPageCount;

    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.findPos(u8, references, pos, " p.")) |start| {
        pos = start + 3;
        if (start < 6) return error.InvalidIecReference;
        const id = references[start - 6 .. start];
        while (pos < references.len and std.ascii.isDigit(references[pos])) pos += 1;
        const ref = references[start - 6 .. pos];
        const actual = try heading(try citedPage(&pages, ref));
        if (!std.mem.eql(u8, id, actual)) {
            std.debug.print("Wrong reference {s}, found {s}\n", .{ ref, actual });
            return error.WrongIecReference;
        }
        count += 1;
    }
    if (count == 0) return error.MissingIecReferences;
    try verifyTable(&pages, references);
    try verifyApplications(a, &pages, presets);
    std.debug.print("{s} verified {d} cited entries on their PDF pages.\n", .{ edition, count });
}

pub fn gallery(text: Bytes, references: Bytes, pending: *Presets) !void {
    const expected = pending.count();
    var lines = std.mem.tokenizeAny(u8, text, "\r\n\x0c");
    if (!std.mem.eql(u8, lines.next() orelse return error.MissingIecEdition, edition)) return error.WrongIecEdition;
    while (lines.next()) |line| {
        if (line.len < 6 or !isId(line[0..6])) continue;
        if (line.len < 10 or !std.mem.startsWith(u8, line[6..], " p.")) return error.InvalidIecCaption;
        for (line[9..]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidIecCaption;
        const pos = std.mem.find(u8, references, line) orelse {
            std.debug.print("Unknown IEC gallery caption: {s}\n", .{line});
            return error.UnknownIecCaption;
        };
        const end = pos + line.len;
        if (end < references.len and std.ascii.isDigit(references[end])) return error.WrongIecCaptionPage;
        if (!pending.remove(line[0..6])) return error.DuplicateOrUnknownIecCaption;
    }
    if (pending.count() != 0) {
        var it = pending.keyIterator();
        while (it.next()) |id| std.debug.print("Missing IEC caption for {s}\n", .{id.*});
        return error.MissingIecCaption;
    }
    std.debug.print("Verified all {d} IEC preset captions.\n", .{expected});
}
