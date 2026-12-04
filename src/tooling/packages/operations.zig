//! Package commands: `add` and `fetch`.
const std = @import("std");
const packages = @import("../../language/ModuleGraph.zig").packages;
const source = @import("../../language/source.zig");
const Manifest = @import("../source_loader/Manifest.zig");
const SourceLoader = @import("../SourceLoader.zig");
const RegistryEntry = @import("RegistryEntry.zig");
const archive = @import("archive.zig");
const paths = @import("paths.zig");
const transport = @import("transport.zig");
const urls = @import("urls.zig");

pub const AddOptions = struct {
    registry_url: []const u8,
    /// `<name>` or `<name>@<version>`.
    package_spec: []const u8,
    alias: ?[]const u8 = null,
    global: bool = false,
    cwd: ?[]const u8 = null,
};

pub const AddResult = struct {
    manifest_path: []const u8,
    import_path: []const u8,
    version: []const u8,
    hash: []const u8,
};

pub const FetchOptions = struct { global: bool = false, cwd: ?[]const u8 = null };
pub const FetchResult = struct { manifest_path: []const u8, downloaded: usize = 0, cached: usize = 0 };

pub fn add(io: std.Io, allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map, package_paths: paths.PackagePaths, options: AddOptions, detail: *?[]const u8) !AddResult {
    detail.* = null;
    const cache_dir = package_paths.cache_dir orelse return fail(allocator, detail, error.MissingCacheDir, "cannot determine package cache directory (set HUAK_CACHE_DIR or HOME)", .{});
    const spec = try parsePackageSpec(allocator, options.package_spec, detail);
    const canonical_registry = urls.normalizeRegistryUrl(allocator, options.registry_url) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InsecureUrl => return fail(allocator, detail, err, "registry URL must use https://: '{s}'", .{options.registry_url}),
        else => return fail(allocator, detail, err, "invalid registry URL '{s}'", .{options.registry_url}),
    };
    const manifest_path = try resolveTargetManifest(io, allocator, package_paths, options.global, options.cwd, true, detail);

    var existing: Manifest.Fields = .{};
    var existing_urls: []const []const u8 = &.{};
    if (try readOptionalManifest(io, allocator, manifest_path, detail)) |loaded| {
        existing = loaded.fields;
        existing_urls = loaded.canonical_registries;
    }
    const short_name = try resolveShortName(allocator, existing.registries, existing_urls, canonical_registry, options.alias, detail);

    const entry_url = try urls.entryUrl(allocator, canonical_registry, spec.name);
    const entry_bytes = try transport.fetchBytes(io, allocator, environ_map, entry_url, Manifest.max_bytes, detail);
    const entry = try RegistryEntry.parse(allocator, spec.name, try allocator.dupeSentinel(u8, entry_bytes, 0), detail);
    const selected = entry.select(spec.version) catch
        return fail(allocator, detail, error.VersionNotFound, "package '{s}' has no version '{s}' in '{s}'", .{ spec.name, spec.version orelse "", canonical_registry });

    var visited: std.StringHashMapUnmanaged(void) = .{};
    defer visited.deinit(allocator);
    var stats: FetchResult = .{ .manifest_path = manifest_path };
    try ensureCachedRecursive(io, allocator, environ_map, cache_dir, .{ .name = spec.name, .url = selected.url, .subpath = selected.subpath, .hash = selected.hash }, &visited, &stats, detail);

    const import_path = try allocator.print("@{s}/{s}", .{ short_name, spec.name });
    var regs: std.ArrayList(Manifest.Registry) = .empty;
    try regs.appendSlice(allocator, existing.registries);
    var has_reg = false;
    for (regs.items) |r| if (std.mem.eql(u8, r.name, short_name)) {
        has_reg = true;
        break;
    };
    if (!has_reg) try regs.append(allocator, .{ .name = short_name, .url = canonical_registry });

    var deps: std.ArrayList(Manifest.Dependency) = .empty;
    var replaced = false;
    const new_dep: Manifest.Dependency = .{ .name = import_path, .version = selected.version, .url = selected.url, .subpath = selected.subpath, .hash = selected.hash };
    for (existing.dependencies) |dep| {
        if (std.mem.eql(u8, dep.name, import_path)) {
            try deps.append(allocator, new_dep);
            replaced = true;
        } else try deps.append(allocator, dep);
    }
    if (!replaced) try deps.append(allocator, new_dep);

    try writeManifestAtomic(io, allocator, manifest_path, .{ .name = existing.name, .registries = regs.items, .dependencies = deps.items });
    return .{ .manifest_path = manifest_path, .import_path = import_path, .version = selected.version, .hash = selected.hash };
}

pub fn fetch(io: std.Io, allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map, package_paths: paths.PackagePaths, options: FetchOptions, detail: *?[]const u8) !FetchResult {
    detail.* = null;
    const cache_dir = package_paths.cache_dir orelse return fail(allocator, detail, error.MissingCacheDir, "cannot determine package cache directory (set HUAK_CACHE_DIR or HOME)", .{});
    const manifest_path = try resolveTargetManifest(io, allocator, package_paths, options.global, options.cwd, false, detail);
    const loaded = (try readOptionalManifest(io, allocator, manifest_path, detail)) orelse
        return fail(allocator, detail, error.ManifestNotFound, "no {s} found at '{s}'", .{ Manifest.file_name, manifest_path });

    var visited: std.StringHashMapUnmanaged(void) = .{};
    defer visited.deinit(allocator);
    var result: FetchResult = .{ .manifest_path = manifest_path };
    try fetchManifestDependencies(io, allocator, environ_map, cache_dir, &loaded, &visited, &result, detail);
    return result;
}

const RemoteTarget = struct { name: []const u8, url: []const u8, subpath: ?[]const u8, hash: []const u8 };

fn fetchManifestDependencies(io: std.Io, allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map, cache_dir: []const u8, manifest: *const Manifest, visited: *std.StringHashMapUnmanaged(void), stats: *FetchResult, detail: *?[]const u8) anyerror!void {
    for (manifest.fields.dependencies) |dep| {
        if (dep.path != null) continue;
        const pkg_name = (packages.parse(dep.name) orelse continue).name;
        try ensureCachedRecursive(io, allocator, environ_map, cache_dir, .{ .name = pkg_name, .url = dep.url.?, .subpath = dep.subpath, .hash = dep.hash.? }, visited, stats, detail);
    }
}

fn ensureCachedRecursive(io: std.Io, allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map, cache_dir: []const u8, target: RemoteTarget, visited: *std.StringHashMapUnmanaged(void), stats: *FetchResult, detail: *?[]const u8) anyerror!void {
    if (visited.contains(target.hash)) return;
    try visited.put(allocator, try allocator.dupe(u8, target.hash), {});
    const pkg_dir = try paths.packageDir(allocator, cache_dir, target.hash);
    const pkg_manifest = try std.Io.Dir.path.join(allocator, &.{ pkg_dir, Manifest.file_name });
    if (fileExists(io, pkg_manifest)) {
        stats.cached += 1;
    } else {
        const bytes = try transport.fetchBytes(io, allocator, environ_map, target.url, archive.max_archive_bytes, detail);
        try archive.unpackAndCache(io, allocator, bytes, .{ .expected_name = target.name, .expected_hash = target.hash, .subpath = target.subpath, .cache_dir = cache_dir }, detail);
        stats.downloaded += 1;
    }
    if (try readOptionalManifest(io, allocator, pkg_manifest, detail)) |loaded|
        try fetchManifestDependencies(io, allocator, environ_map, cache_dir, &loaded, visited, stats, detail);
}

fn parsePackageSpec(allocator: std.mem.Allocator, raw: []const u8, detail: *?[]const u8) !struct { name: []const u8, version: ?[]const u8 } {
    var pkg_name = raw;
    var version: ?[]const u8 = null;
    if (std.mem.findScalar(u8, raw, '@')) |at| {
        pkg_name = raw[0..at];
        version = raw[at + 1 ..];
        if (version.?.len == 0) return fail(allocator, detail, error.InvalidPackageSpec, "missing version after '@' in '{s}'", .{raw});
        _ = std.SemanticVersion.parse(version.?) catch return fail(allocator, detail, error.InvalidVersion, "version '{s}' must be a valid semantic version (e.g. 0.1.0)", .{version.?});
    }
    if (!packages.validName(pkg_name)) return fail(allocator, detail, error.InvalidPackageName, "package name '{s}' must use " ++ packages.name_form, .{pkg_name});
    return .{ .name = pkg_name, .version = version };
}

fn resolveShortName(allocator: std.mem.Allocator, existing: []const Manifest.Registry, existing_urls: []const []const u8, canonical_url: []const u8, explicit: ?[]const u8, detail: *?[]const u8) ![]const u8 {
    if (explicit) |alias| {
        if (!packages.validName(alias)) return fail(allocator, detail, error.InvalidRegistryName, "namespace '{s}' must use " ++ packages.name_form, .{alias});
        for (existing, 0..) |reg, i| if (std.mem.eql(u8, reg.name, alias) and !std.mem.eql(u8, existing_urls[i], canonical_url))
            return fail(allocator, detail, error.RegistryConflict, "short name '{s}' is already mapped to '{s}'; choose another name with --as", .{ alias, reg.url });
        return alias;
    }
    for (existing, 0..) |reg, i| if (std.mem.eql(u8, existing_urls[i], canonical_url)) return reg.name;
    const derived = urls.defaultShortName(allocator, canonical_url) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return fail(allocator, detail, error.CannotDeriveShortName, "cannot derive a namespace short name from '{s}'; specify one with --as <name>", .{canonical_url}),
    };
    for (existing, 0..) |reg, i| if (std.mem.eql(u8, reg.name, derived) and !std.mem.eql(u8, existing_urls[i], canonical_url))
        return fail(allocator, detail, error.RegistryConflict, "short name '{s}' is already mapped to '{s}'; pass --as <name> to use a different namespace", .{ derived, reg.url });
    return derived;
}

fn resolveTargetManifest(io: std.Io, allocator: std.mem.Allocator, package_paths: paths.PackagePaths, global: bool, cwd_override: ?[]const u8, allow_create: bool, detail: *?[]const u8) ![]const u8 {
    if (global) {
        const p = package_paths.global_manifest orelse return fail(allocator, detail, error.MissingConfigDir, "cannot determine global manifest path (set HUAK_CONFIG_DIR or HOME)", .{});
        return allocator.dupe(u8, p);
    }
    const start = if (cwd_override) |dir| try SourceLoader.canonicalPath(io, allocator, dir) else try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    var current: ?[]const u8 = start;
    while (current) |dir| : (current = std.Io.Dir.path.dirname(dir)) {
        const candidate = try std.Io.Dir.path.join(allocator, &.{ dir, Manifest.file_name });
        if (fileExists(io, candidate)) return candidate;
    }
    if (allow_create) return std.Io.Dir.path.join(allocator, &.{ start, Manifest.file_name });
    return fail(allocator, detail, error.ManifestNotFound, "no {s} in '{s}' or above", .{ Manifest.file_name, start });
}

fn readOptionalManifest(io: std.Io, allocator: std.mem.Allocator, path: []const u8, detail: *?[]const u8) !?Manifest {
    const text = std.Io.Dir.cwd().readFileAllocOptions(io, path, allocator, .limited(Manifest.max_bytes), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return fail(allocator, detail, err, "cannot read '{s}': {s}", .{ path, @errorName(err) }),
    };
    var failure: ?source.Diagnostic = null;
    return Manifest.parse(allocator, path, text, &failure) catch |err| switch (err) {
        error.InvalidManifest => return fail(allocator, detail, err, "{s}: {s}", .{ path, if (failure) |*d| d.text() else "invalid manifest" }),
        else => return err,
    };
}

fn writeManifestAtomic(io: std.Io, allocator: std.mem.Allocator, path: []const u8, fields: Manifest.Fields) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    try Manifest.write(fields, &buf.writer);
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, buf.written());
    try atomic.replace(io);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn fail(allocator: std.mem.Allocator, detail: *?[]const u8, err: anyerror, comptime fmt: []const u8, args: anytype) anyerror {
    detail.* = allocator.print(fmt, args) catch return error.OutOfMemory;
    return err;
}
