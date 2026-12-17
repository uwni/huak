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

pub fn verify(text: Bytes, references: Bytes) !void {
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
        if (start < 6 or !isId(references[start - 6 .. start])) return error.InvalidIecReference;
        const id = references[start - 6 .. start];
        const first = pos;
        while (pos < references.len and std.ascii.isDigit(references[pos])) pos += 1;
        const page = try std.fmt.parseInt(usize, references[first..pos], 10);
        if (page == 0 or page > pages.len) return error.InvalidIecPage;
        const actual = try heading(pages[page - 1]);
        if (!std.mem.eql(u8, id, actual)) {
            std.debug.print("IEC page {d} contains {s}, expected {s}\n", .{ page, actual, id });
            return error.WrongIecReference;
        }
        count += 1;
    }
    if (count == 0) return error.MissingIecReferences;
    std.debug.print("{s} verified {d} cited entries on their PDF pages.\n", .{ edition, count });
}

pub fn gallery(text: Bytes, references: Bytes) !void {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n\x0c");
    if (!std.mem.eql(u8, lines.next() orelse return error.MissingIecEdition, edition)) return error.WrongIecEdition;
    var seen: [256]Bytes = undefined;
    var count: usize = 0;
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
        for (seen[0..count]) |prev| if (std.mem.eql(u8, prev, line)) return error.DuplicateIecCaption;
        if (count >= seen.len) return error.TooManyIecCaptions;
        seen[count] = line;
        count += 1;
    }
    const expected = 214;
    if (count != expected) {
        std.debug.print("Expected {d} IEC gallery captions, found {d}\n", .{ expected, count });
        return error.MissingIecCaption;
    }
}
