//! Build the static example catalog (examples + packages + package manifest map)
//! from the staged repository tree for the browser Playground.
const std = @import("std");

const Manifest = struct {
    name: ?[]const u8 = null,
    dependencies: []const Dependency = &.{},
    const Dependency = struct {
        name: []const u8,
        path: ?[]const u8 = null,
    };
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var dir = try std.Io.Dir.cwd().openDir(init.io, args[1], .{ .iterate = true });
    defer dir.close(init.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();

    var raw_paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(init.io)) |item| {
        if (item.kind != .file) continue;
        const path = try arena.dupe(u8, item.path);
        std.mem.replaceScalar(u8, path, std.Io.Dir.path.sep, '/');
        try raw_paths.append(arena, path);
    }
    std.mem.sort([]const u8, raw_paths.items, {}, byPath);

    var files: std.json.ArrayHashMap([]const u8) = .{};
    var packages: std.json.ArrayHashMap([]const u8) = .{};
    var entries: std.ArrayList([]const u8) = .empty;

    for (raw_paths.items) |raw| {
        if (std.mem.startsWith(u8, raw, "examples/")) {
            const rel = raw["examples/".len..];
            const content = try dir.readFileAlloc(init.io, raw, arena, .unlimited);
            try files.map.put(arena, rel, content);
            if (!std.mem.endsWith(u8, rel, ".huak")) continue;
            if (inDir(rel, "lib")) continue;
            try entries.append(arena, rel);
        } else if (std.mem.startsWith(u8, raw, "packages/")) {
            const content = try dir.readFileAlloc(init.io, raw, arena, .unlimited);
            if (std.mem.endsWith(u8, raw, "/huak.zon")) {
                try registerManifest(arena, raw, content, &packages);
                continue;
            }
            try files.map.put(arena, raw, content);
            if (!std.mem.endsWith(u8, raw, ".huak")) continue;
            if (!inDir(raw, "examples")) continue;
            if (!hasDefaultExport(content)) continue;
            try entries.append(arena, raw);
        }
    }

    const json = try std.json.Stringify.valueAlloc(arena, .{
        .entries = entries.items,
        .files = files,
        .packages = packages,
    }, .{});
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = json });
}

fn registerManifest(
    arena: std.mem.Allocator,
    manifest_path: []const u8,
    content: []const u8,
    packages: *std.json.ArrayHashMap([]const u8),
) !void {
    const ztext = try arena.allocSentinel(u8, content.len, 0);
    @memcpy(ztext, content);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(Manifest, .{
        .gpa = arena,
        .arena = arena,
        .source = ztext,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });
    const dir = std.Io.Dir.path.dirnamePosix(manifest_path) orelse return;
    if (parsed.name) |pkg_name| {
        const key = try arena.print("@uwni/{s}", .{pkg_name});
        const entry = try arena.print("{s}/{s}.huak", .{ dir, pkg_name });
        try packages.map.put(arena, key, entry);
    }
    for (parsed.dependencies) |dep| {
        const rel = dep.path orelse continue;
        const target_dir = try std.Io.Dir.path.resolveAllocPosix(arena, &.{ dir, rel });
        const slash = std.mem.findScalar(u8, dep.name, '/') orelse continue;
        const dep_pkg = dep.name[slash + 1 ..];
        const entry = try arena.print("{s}/{s}.huak", .{ target_dir, dep_pkg });
        try packages.map.put(arena, dep.name, entry);
    }
}

fn inDir(path: []const u8, name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, name)) return true;
    }
    return false;
}

fn hasDefaultExport(source: []const u8) bool {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "default ") or std.mem.startsWith(u8, line, "default\t")) return true;
    }
    return false;
}

fn byPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
