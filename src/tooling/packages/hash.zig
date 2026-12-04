//! Deterministic content hash (`sha256-<64 lowercase hex>`) of an unpacked
//! package directory, independent of archive container, timestamps, and order.
const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;

const prefix = "sha256-";
pub const Formatted = [prefix.len + Sha256.digest_length * 2]u8;
pub const Limits = struct { max_entries: usize, max_bytes: u64, check_symlinks: bool = true };

pub fn isValid(text: []const u8) bool {
    if (text.len != @sizeOf(Formatted) or !std.mem.startsWith(u8, text, prefix)) return false;
    for (text[prefix.len..]) |ch| switch (ch) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

const Entry = struct { path: []u8, kind: enum { file, sym_link } };

pub fn directory(io: std.Io, allocator: std.mem.Allocator, root: std.Io.Dir) !Formatted {
    return directoryChecked(io, allocator, root, null, null);
}

pub fn directoryChecked(io: std.Io, allocator: std.mem.Allocator, root: std.Io.Dir, limits: ?Limits, detail: ?*?[]const u8) !Formatted {
    var entries: std.ArrayList(Entry) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e.path);
        entries.deinit(allocator);
    }
    var walker = try root.walk(allocator);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |item| {
        count += 1;
        if (limits) |lim| if (count > lim.max_entries) return report(allocator, detail, error.ArchiveTooLarge, "archive exceeds maximum entry limit", .{});
        switch (item.kind) {
            .directory => {},
            .file, .sym_link => {
                const p = try allocator.dupe(u8, item.path);
                for (p) |*ch| if (ch.* == '\\') {
                    ch.* = '/';
                };
                try entries.append(allocator, .{ .path = p, .kind = if (item.kind == .file) .file else .sym_link });
            },
            else => return if (limits != null)
                report(allocator, detail, error.InvalidArchive, "archive contains unsupported file type", .{})
            else
                error.UnsupportedFileType,
        }
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);

    var outer = Sha256.init(.{});
    var buf: [16 * 1024]u8 = undefined;
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var total_bytes: u64 = 0;
    for (entries.items) |entry| switch (entry.kind) {
        .file => {
            var file = try root.openFile(io, entry.path, .{});
            defer file.close(io);
            const stat = try file.stat(io);
            if (limits) |lim| {
                if (stat.size > lim.max_bytes -| total_bytes) return report(allocator, detail, error.ArchiveTooLarge, "archive exceeds maximum unpacked size", .{});
                total_bytes += stat.size;
            }
            const exec = (stat.permissions.toMode() & 0o111) != 0;
            var reader = file.reader(io, &.{});
            var hashing: std.Io.Writer.Hashing(Sha256) = .init(&buf);
            _ = reader.interface.streamRemaining(&hashing.writer) catch |err| switch (err) {
                error.ReadFailed => return reader.err.?,
                else => return err,
            };
            try hashing.writer.flush();
            const digest = hashing.hasher.finalResult();
            outer.update("F\x00");
            outer.update(entry.path);
            outer.update(if (exec) "\x001\x00" else "\x000\x00");
            outer.update(&digest);
        },
        .sym_link => {
            const target = link_buf[0..try root.readLink(io, entry.path, &link_buf)];
            if (limits) |lim| if (lim.check_symlinks and !symlinkWithinRoot(entry.path, target))
                return report(allocator, detail, error.UnsafeArchivePath, "symlink '{s}' escapes package directory", .{entry.path});
            var inner = Sha256.init(.{});
            inner.update(target);
            const digest = inner.finalResult();
            outer.update("L\x00");
            outer.update(entry.path);
            outer.update("\x00");
            outer.update(&digest);
        },
    };
    var out: Formatted = undefined;
    @memcpy(out[0..prefix.len], prefix);
    const hex = std.fmt.bytesToHex(outer.finalResult(), .lower);
    @memcpy(out[prefix.len..], &hex);
    return out;
}

pub fn directoryAt(io: std.Io, allocator: std.mem.Allocator, dir_path: []const u8) !Formatted {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    return directory(io, allocator, dir);
}

fn symlinkWithinRoot(link_rel_path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target[0] == '/' or std.mem.findScalar(u8, target, 0) != null or std.mem.findScalar(u8, target, '\\') != null) return false;
    var depth: isize = 0;
    if (std.Io.Dir.path.dirname(link_rel_path)) |parent| {
        var it = std.mem.tokenizeScalar(u8, parent, '/');
        while (it.next()) |_| depth += 1;
    }
    var parts = std.mem.tokenizeScalar(u8, target, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        depth += if (std.mem.eql(u8, part, "..")) @as(isize, -1) else 1;
        if (depth < 0) return false;
    }
    return true;
}

fn report(allocator: std.mem.Allocator, detail: ?*?[]const u8, err: anyerror, comptime fmt: []const u8, args: anytype) anyerror {
    if (detail) |slot| slot.* = allocator.print(fmt, args) catch return error.OutOfMemory;
    return err;
}
