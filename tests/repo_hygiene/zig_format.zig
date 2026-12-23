//! Verifies that controlled Zig source files stay formatted with `zig fmt`.
const std = @import("std");
const t = std.testing;
const hygiene = @import("../repo_hygiene.zig");

fn checkFile(allocator: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, full_path: []const u8, failures: *usize) !void {
    const raw = try dir.readFileAlloc(t.io, name, allocator, .limited(1024 * 1024));
    defer allocator.free(raw);
    const source = try allocator.dupeSentinel(u8, raw, 0);
    defer allocator.free(source);
    var tree = try std.zig.Ast.parse(allocator, source, .{ .mode = .zig });
    defer tree.deinit(allocator);
    if (tree.errors.len != 0) {
        std.debug.print("zig syntax error in {s}\n", .{full_path});
        failures.* += 1;
        return;
    }
    const rendered = try tree.renderAlloc(allocator);
    defer allocator.free(rendered);
    if (!std.mem.eql(u8, raw, rendered)) {
        std.debug.print("unformatted zig source: {s}\n", .{full_path});
        failures.* += 1;
    }
}

fn scanDir(allocator: std.mem.Allocator, dir: std.Io.Dir, prefix: []const u8, failures: *usize) !void {
    var iterator = dir.iterate();
    while (try iterator.next(t.io)) |entry| {
        if (entry.kind == .directory) {
            if (hygiene.skippedDirectory(entry.name)) continue;
            const child_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(child_path);
            var child = try dir.openDir(t.io, entry.name, .{ .iterate = true });
            defer child.close(t.io);
            try scanDir(allocator, child, child_path, failures);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".zig")) {
            const full_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(full_path);
            try checkFile(allocator, dir, entry.name, full_path, failures);
        }
    }
}

test "controlled Zig source files are zig-fmt clean" {
    var failures: usize = 0;
    for ([_][]const u8{ "build.zig", "editors/vscode/build.zig" }) |path| {
        try checkFile(t.allocator, std.Io.Dir.cwd(), path, path, &failures);
    }
    for (hygiene.zig_roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        try scanDir(t.allocator, dir, root, &failures);
    }
    try t.expectEqual(@as(usize, 0), failures);
}
