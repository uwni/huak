//! Host locations for the unpacked package cache and user-level `--global`
//! manifest. Tests omit these paths so compilation stays isolated from `$HOME`.
const std = @import("std");
const builtin = @import("builtin");

pub const PackagePaths = struct {
    cache_dir: ?[]const u8 = null,
    global_manifest: ?[]const u8 = null,

    pub fn deinit(self: *PackagePaths, allocator: std.mem.Allocator) void {
        if (self.cache_dir) |p| allocator.free(p);
        if (self.global_manifest) |p| allocator.free(p);
        self.* = .{};
    }
};

pub fn resolve(allocator: std.mem.Allocator, environ: std.process.Environ) !PackagePaths {
    var out: PackagePaths = .{};
    errdefer out.deinit(allocator);
    out.cache_dir = if (env(environ, "HUAK_CACHE_DIR")) |d|
        try allocator.dupe(u8, d)
    else if (env(environ, "XDG_CACHE_HOME")) |d|
        try std.Io.Dir.path.join(allocator, &.{ d, "huak" })
    else if (env(environ, "HOME")) |h|
        try std.Io.Dir.path.join(allocator, if (builtin.os.tag == .macos) &.{ h, "Library", "Caches", "huak" } else &.{ h, ".cache", "huak" })
    else
        null;
    out.global_manifest = if (env(environ, "HUAK_CONFIG_DIR")) |d|
        try std.Io.Dir.path.join(allocator, &.{ d, "huak.zon" })
    else if (env(environ, "XDG_CONFIG_HOME")) |d|
        try std.Io.Dir.path.join(allocator, &.{ d, "huak", "huak.zon" })
    else if (env(environ, "HOME")) |h|
        try std.Io.Dir.path.join(allocator, &.{ h, ".config", "huak", "huak.zon" })
    else
        null;
    return out;
}

pub fn packageDir(allocator: std.mem.Allocator, cache_dir: []const u8, content_hash: []const u8) ![]u8 {
    return std.Io.Dir.path.join(allocator, &.{ cache_dir, "packages", content_hash });
}

pub fn accessOk(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
    dir.access(io, name, .{}) catch return false;
    return true;
}

fn env(environ: std.process.Environ, key: []const u8) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    const value = environ.getPosix(key) orelse return null;
    return if (value.len == 0) null else value;
}
