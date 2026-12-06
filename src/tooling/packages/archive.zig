//! Safe `.tar.gz` unpacking via `std.compress.flate.Decompress` and
//! `std.tar.extract`, verifying manifest `.name`, entry file, symlink bounds,
//! and unpacked SHA-256 before atomic publication into `<cache>/packages/<hash>/`.
const std = @import("std");
const packages = @import("../../language/ModuleGraph.zig").packages;
const Manifest = @import("../source_loader/Manifest.zig");
const source = @import("../../language/source.zig");
const hash_util = @import("hash.zig");
const paths = @import("paths.zig");
const urls = @import("urls.zig");

pub const max_archive_bytes: usize = 64 * 1024 * 1024;
const tree_limits: hash_util.Limits = .{ .max_entries = 16 * 1024, .max_bytes = 256 * 1024 * 1024 };

pub const UnpackSpec = struct {
    expected_name: []const u8,
    expected_hash: []const u8,
    subpath: ?[]const u8 = null,
    cache_dir: []const u8,
};

pub fn unpackAndCache(io: std.Io, allocator: std.mem.Allocator, tar_gz: []const u8, spec: UnpackSpec, detail: *?[]const u8) !void {
    detail.* = null;
    if (!hash_util.isValid(spec.expected_hash)) return error.InvalidHash;
    if (spec.subpath) |sub| if (!urls.validSubpath(sub)) return error.InvalidSubpath;
    if (tar_gz.len < 10) return fail(allocator, detail, error.InvalidArchive, "archive is too short to be a valid .tar.gz", .{});

    const packages_root = try paths.packagesDir(allocator, spec.cache_dir);
    defer allocator.free(packages_root);
    const tmp_root = try std.Io.Dir.path.join(allocator, &.{ spec.cache_dir, "tmp" });
    defer allocator.free(tmp_root);
    try std.Io.Dir.cwd().createDirPath(io, packages_root);
    try std.Io.Dir.cwd().createDirPath(io, tmp_root);

    const final_path = try paths.packageDir(allocator, spec.cache_dir, spec.expected_hash);
    defer allocator.free(final_path);
    if (try paths.isCached(io, allocator, spec.cache_dir, spec.expected_hash)) return;

    var rand: [12]u8 = undefined;
    io.random(&rand);
    const stage_name = std.fmt.bytesToHex(rand, .lower);
    const stage_path = try std.Io.Dir.path.join(allocator, &.{ tmp_root, &stage_name });
    defer allocator.free(stage_path);
    const raw_path = try std.Io.Dir.path.join(allocator, &.{ stage_path, "raw" });
    defer allocator.free(raw_path);
    try std.Io.Dir.cwd().createDirPath(io, raw_path);
    defer std.Io.Dir.cwd().deleteTree(io, stage_path) catch {};

    var raw_dir = try std.Io.Dir.cwd().openDir(io, raw_path, .{ .iterate = true });
    defer raw_dir.close(io);
    const flate_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(flate_buf);
    var in = std.Io.Reader.fixed(tar_gz);
    var gunzip = std.compress.flate.Decompress.init(&in, .gzip, flate_buf);
    var tar_diag: std.tar.Diagnostics = .{ .allocator = allocator };
    defer tar_diag.deinit();
    std.tar.extract(io, raw_dir, &gunzip.reader, .{ .diagnostics = &tar_diag }) catch |err| {
        if (gunzip.err) |gz| return fail(allocator, detail, error.InvalidArchive, "corrupt gzip stream: {s}", .{@errorName(gz)});
        return fail(allocator, detail, error.InvalidArchive, "corrupt tar archive: {s}", .{@errorName(err)});
    };
    if (gunzip.err) |gz| return fail(allocator, detail, error.InvalidArchive, "corrupt gzip stream: {s}", .{@errorName(gz)});
    if (tar_diag.errors.items.len != 0) return switch (tar_diag.errors.items[0]) {
        .components_outside_stripped_prefix => fail(allocator, detail, error.UnsafeArchivePath, "archive contains unsafe path", .{}),
        .unsupported_file_type => fail(allocator, detail, error.InvalidArchive, "archive contains unsupported file type", .{}),
        else => fail(allocator, detail, error.InvalidArchive, "archive extraction failed", .{}),
    };

    const root_rel = try selectRootDir(io, allocator, raw_dir, spec.subpath);
    defer allocator.free(root_rel);
    const pkg_rel = if (spec.subpath) |sub|
        if (root_rel.len == 0) try allocator.dupe(u8, sub) else try std.Io.Dir.path.join(allocator, &.{ root_rel, sub })
    else
        try allocator.dupe(u8, root_rel);
    defer allocator.free(pkg_rel);

    var pkg_dir = try openSubpathNoSymlinks(io, raw_dir, pkg_rel, allocator, detail);
    defer pkg_dir.close(io);
    const actual = try hash_util.directoryChecked(io, allocator, pkg_dir, tree_limits, detail);
    try verifyPackage(io, allocator, pkg_dir, spec.expected_name, detail);

    if (!std.mem.eql(u8, &actual, spec.expected_hash))
        return fail(allocator, detail, error.HashMismatch, "hash mismatch for '{s}': expected {s}, got {s}", .{ spec.expected_name, spec.expected_hash, &actual });

    const src_path = if (pkg_rel.len == 0) try allocator.dupe(u8, raw_path) else try std.Io.Dir.path.join(allocator, &.{ raw_path, pkg_rel });
    defer allocator.free(src_path);
    std.Io.Dir.cwd().rename(src_path, std.Io.Dir.cwd(), final_path, io) catch |err| switch (err) {
        error.DirNotEmpty => {
            if (try paths.isCached(io, allocator, spec.cache_dir, spec.expected_hash)) return;
            try std.Io.Dir.cwd().deleteTree(io, final_path);
            std.Io.Dir.cwd().rename(src_path, std.Io.Dir.cwd(), final_path, io) catch |retry_err| switch (retry_err) {
                error.DirNotEmpty => if (!try paths.isCached(io, allocator, spec.cache_dir, spec.expected_hash)) return retry_err,
                else => return retry_err,
            };
        },
        else => return err,
    };
}

fn selectRootDir(io: std.Io, allocator: std.mem.Allocator, raw: std.Io.Dir, subpath: ?[]const u8) ![]u8 {
    if (subpath) |sub| {
        const direct = try std.Io.Dir.path.join(allocator, &.{ sub, Manifest.file_name });
        defer allocator.free(direct);
        if (paths.accessOk(io, raw, direct)) return allocator.dupe(u8, "");
    } else if (paths.accessOk(io, raw, Manifest.file_name)) return allocator.dupe(u8, "");
    var iter = raw.iterate();
    var single: ?[]u8 = null;
    errdefer if (single) |d| allocator.free(d);
    var dirs: usize = 0;
    while (try iter.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        dirs += 1;
        if (dirs == 1) single = try allocator.dupe(u8, entry.name) else if (single) |d| {
            allocator.free(d);
            single = null;
        }
    }
    return if (dirs == 1) single.? else allocator.dupe(u8, "");
}

fn openSubpathNoSymlinks(io: std.Io, base: std.Io.Dir, rel: []const u8, allocator: std.mem.Allocator, detail: *?[]const u8) !std.Io.Dir {
    var current = try base.openDir(io, ".", .{ .iterate = true });
    errdefer current.close(io);
    var parts = std.mem.tokenizeScalar(u8, rel, '/');
    while (parts.next()) |part| {
        const next = current.openDir(io, part, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return fail(allocator, detail, error.PackageSubpathNotFound, "archive does not contain directory '{s}'", .{rel}),
            error.SymLinkLoop => return fail(allocator, detail, error.UnsafeArchivePath, "archive subpath '{s}' traverses a symbolic link", .{rel}),
            else => return err,
        };
        current.close(io);
        current = next;
    }
    return current;
}

fn verifyPackage(io: std.Io, allocator: std.mem.Allocator, pkg_dir: std.Io.Dir, expected_name: []const u8, detail: *?[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = pkg_dir.readFileAllocOptions(io, Manifest.file_name, a, .limited(Manifest.max_bytes), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return fail(allocator, detail, error.PackageManifestNotFound, "archive contains no {s}", .{Manifest.file_name}),
        else => return err,
    };
    var failure: ?source.Diagnostic = null;
    const manifest = Manifest.parse(a, Manifest.file_name, text, &failure) catch |err| switch (err) {
        error.InvalidManifest => return fail(allocator, detail, err, "invalid {s} in archive: {s}", .{ Manifest.file_name, if (failure) |*d| d.text() else "invalid manifest" }),
        else => return err,
    };
    if (!manifest.matchesName(expected_name))
        return fail(allocator, detail, error.PackageNameMismatch, "archive holds package '{s}', expected '{s}'", .{ manifest.fields.name orelse "(unnamed)", expected_name });
    const entry_name = try packages.entryFile(a, expected_name);
    if (!paths.accessOk(io, pkg_dir, entry_name)) return fail(allocator, detail, error.FileNotFound, "archive has no entry file '{s}'", .{entry_name});
}

fn fail(allocator: std.mem.Allocator, detail: *?[]const u8, err: anyerror, comptime fmt: []const u8, args: anytype) anyerror {
    detail.* = allocator.print(fmt, args) catch return error.OutOfMemory;
    return err;
}
