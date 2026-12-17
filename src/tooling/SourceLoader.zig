//! Filesystem policy for Huak imports: files by path and packages through
//! `huak.zon` manifests (local `.path` and offline content-addressed cache).
//! The compiler itself only uses a resolver and performs no network I/O.
const std = @import("std");
const compiler = @import("../language/compiler.zig");
const source = @import("../language/source.zig");
const packages = @import("../language/ModuleGraph.zig").packages;
const pkg_paths = @import("packages/paths.zig");
const Manifest = @import("source_loader/Manifest.zig");
const Policy = @import("../diagnostics.zig").Policy;

const SourceLoader = @This();
pub const PackagePaths = pkg_paths.PackagePaths;
pub const manifest_file_name = Manifest.file_name;

/// Physical path of an editor buffer or stdin input, resolving the nearest
/// existing parent when the file has not been saved yet.
pub fn canonicalPath(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![:0]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            const lexical = if (std.Io.Dir.path.isAbsolute(path))
                try std.Io.Dir.path.resolveAlloc(allocator, &.{path})
            else anchored: {
                const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
                defer allocator.free(cwd);
                break :anchored try std.Io.Dir.path.resolveAlloc(allocator, &.{ cwd, path });
            };
            defer allocator.free(lexical);
            var parent = std.Io.Dir.path.dirname(lexical);
            while (parent) |directory| : (parent = std.Io.Dir.path.dirname(directory)) {
                const actual = std.Io.Dir.cwd().realPathFileAlloc(io, directory, allocator) catch |parent_err| switch (parent_err) {
                    error.FileNotFound, error.NotDir => continue,
                    else => return parent_err,
                };
                defer allocator.free(actual);
                return std.Io.Dir.path.joinZ(allocator, &.{ actual, lexical[directory.len..] });
            }
            return allocator.dupeSentinel(u8, lexical, 0);
        },
        else => return err,
    };
}

const CachedSource = struct { name: [:0]u8, source: []u8 };
const CachedManifest = union(enum) { missing, loaded: Manifest };
pub const Observer = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub inline fn observe(self: Observer, path: []const u8) anyerror!void {
        return self.vtable.observe(self.ptr, path);
    }

    pub const VTable = struct { observe: *const fn (*anyopaque, []const u8) anyerror!void };
};

io: std.Io,
allocator: std.mem.Allocator,
sources: std.StringHashMapUnmanaged(CachedSource) = .{},
manifests: std.StringHashMapUnmanaged(CachedManifest) = .{},
manifest_arena: ?std.heap.ArenaAllocator = null,
/// Entry script of this compilation; its nearest manifest may override
/// transitive dependencies sharing the same canonical identity.
root_path: ?[]const u8 = null,
package_paths: PackagePaths = .{},
overlay: ?compiler.ImportResolver = null,
observer: ?Observer = null,

pub fn deinit(self: *SourceLoader) void {
    var sources = self.sources.valueIterator();
    while (sources.next()) |cached| {
        self.allocator.free(cached.name);
        self.allocator.free(cached.source);
    }
    self.sources.deinit(self.allocator);
    self.manifests.deinit(self.allocator);
    if (self.manifest_arena) |*arena| arena.deinit();
    self.* = undefined;
}

pub fn resolve(context: *anyopaque, _: std.mem.Allocator, importer: []const u8, path: []const u8) !compiler.ResolvedSource {
    const self: *SourceLoader = @ptrCast(@alignCast(context));
    const memory = self.allocator;
    if (self.overlay) |overlay| {
        if (overlay.resolve(memory, importer, path)) |resolved| return resolved else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    const absolute = std.Io.Dir.path.isAbsolute(path);
    const joined = if (absolute) path else try std.Io.Dir.path.join(memory, &.{ std.Io.Dir.path.dirname(importer) orelse ".", path });
    defer if (!absolute) memory.free(joined);
    if (self.observer) |observer| try observer.observe(joined);
    const canonical = try std.Io.Dir.cwd().realPathFileAlloc(self.io, joined, memory);
    errdefer memory.free(canonical);
    if (self.observer) |observer| try observer.observe(canonical);
    if (self.sources.get(canonical)) |existing| {
        memory.free(canonical);
        return .{ .name = existing.name, .source = existing.source };
    }
    const bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, canonical, memory, .unlimited);
    errdefer memory.free(bytes);
    try self.sources.put(memory, canonical, .{ .name = canonical, .source = bytes });
    return .{ .name = canonical, .source = bytes };
}

pub fn package(context: *anyopaque, allocator: std.mem.Allocator, importer: []const u8, path: []const u8, failure: *?compiler.Diagnostic) !compiler.ResolvedSource {
    const self: *SourceLoader = @ptrCast(@alignCast(context));
    const name = (packages.parse(path) orelse return error.InvalidPackagePath).name;
    if (self.overlay) |overlay| if (overlay.vtable.package != null) {
        if (overlay.package(allocator, importer, path, failure)) |resolved| return resolved else |err| switch (err) {
            error.FileNotFound => failure.* = null,
            else => return err,
        }
    };
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const file = try canonicalPath(self.io, scratch, importer);
    const start = std.Io.Dir.path.dirname(file) orelse file;
    const project = try self.nearestManifest(scratch, start, failure) orelse {
        atImport(failure, "no {s} in this file's directory or above", .{Manifest.file_name});
        return error.ManifestNotFound;
    };
    const index = project.dependency(path) orelse {
        var rel_buf: [160]u8 = undefined;
        atImport(failure, "not declared in {s}", .{compiler.Diagnostic.fitTail(try manifestLabel(scratch, start, project.path), &rel_buf)});
        return error.PackageNotDeclared;
    };
    var owner = project;
    var chosen = index;
    if (self.root_path) |root_path| {
        const root_file = try canonicalPath(self.io, scratch, root_path);
        const root_dir = std.Io.Dir.path.dirname(root_file) orelse root_file;
        if (!std.mem.eql(u8, root_dir, start)) {
            if (try self.nearestManifest(scratch, root_dir, failure)) |root_manifest| {
                if (!std.mem.eql(u8, root_manifest.path, project.path)) {
                    if (root_manifest.dependencyByIdentity(project.identity(path))) |override| {
                        owner = root_manifest;
                        chosen = override;
                    }
                }
            }
        }
    }
    const declared = owner.fields.dependencies[chosen];
    const resolved_dir = try self.resolvePackageDir(scratch, &owner, chosen, declared, failure);
    const target = (self.readManifestFile(scratch, try std.Io.Dir.path.join(scratch, &.{ resolved_dir.directory, Manifest.file_name }), failure) catch |err| {
        if (err != error.OutOfMemory and err != error.InvalidManifest)
            owner.report(failure, resolved_dir.at, "cannot read {s} in '{s}': {s}", .{ Manifest.file_name, resolved_dir.shown, @errorName(err) });
        return err;
    }) orelse {
        if (declared.path == null) {
            owner.report(failure, resolved_dir.at, "package '{s}' ({s}) is not in cache; run 'huak fetch'", .{ declared.name, declared.version orelse "" });
            return error.PackageNotCached;
        }
        owner.report(failure, resolved_dir.at, "no {s} in '{s}'", .{ Manifest.file_name, resolved_dir.shown });
        return error.PackageManifestNotFound;
    };
    if (!target.matchesName(name)) {
        if (target.fields.name) |other|
            owner.report(failure, resolved_dir.at, "'{s}' holds package '{s}', not '{s}'", .{ resolved_dir.shown, other, name })
        else
            owner.report(failure, resolved_dir.at, "the {s} in '{s}' has no .name; expected '{s}'", .{ Manifest.file_name, resolved_dir.shown, name });
        return error.PackageNameMismatch;
    }
    const entry = try packages.entryFile(scratch, name);
    return resolve(context, allocator, importer, try std.Io.Dir.path.join(scratch, &.{ resolved_dir.directory, entry })) catch |err| {
        if (err == error.FileNotFound) owner.report(failure, resolved_dir.at, "no {s} in '{s}'", .{ entry, resolved_dir.shown }) else if (err != error.OutOfMemory)
            owner.report(failure, resolved_dir.at, "cannot read {s} in '{s}': {s}", .{ entry, resolved_dir.shown, @errorName(err) });
        return err;
    };
}

const PackageDir = struct { directory: []const u8, at: source.Span, shown: []const u8 };

fn resolvePackageDir(self: *SourceLoader, scratch: std.mem.Allocator, owner: *const Manifest, index: usize, declared: Manifest.Dependency, failure: *?compiler.Diagnostic) !PackageDir {
    const shown_buf = try scratch.alloc(u8, 160);
    if (declared.path) |local_path| {
        const at = owner.dependencySpan(index, "path");
        const shown = compiler.Diagnostic.fitTail(local_path, shown_buf);
        const joined = if (std.Io.Dir.path.isAbsolute(local_path)) local_path else try std.Io.Dir.path.join(scratch, &.{ std.Io.Dir.path.dirname(owner.path).?, local_path });
        const directory = std.Io.Dir.cwd().realPathFileAlloc(self.io, joined, scratch) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.FileNotFound, error.NotDir => fallback: {
                if (self.overlay != null) break :fallback try canonicalPath(self.io, scratch, joined);
                if (self.observer) |observer| try observer.observe(try std.Io.Dir.path.join(scratch, &.{ joined, Manifest.file_name }));
                owner.report(failure, at, "no {s} in '{s}'", .{ Manifest.file_name, shown });
                return error.PackageManifestNotFound;
            },
            else => {
                owner.report(failure, at, "cannot open '{s}': {s}", .{ shown, @errorName(err) });
                return err;
            },
        };
        if (self.observer) |observer| if (!std.mem.eql(u8, joined, directory))
            try observer.observe(try std.Io.Dir.path.join(scratch, &.{ joined, Manifest.file_name }));
        return .{ .directory = directory, .at = at, .shown = shown };
    }
    const at = owner.dependencySpan(index, "hash");
    const digest = declared.hash.?;
    const cache_dir = self.package_paths.cache_dir orelse {
        owner.report(failure, at, "package '{s}' requires a cache directory", .{declared.name});
        return error.PackageNotCached;
    };
    const expected_dir = try pkg_paths.packageDir(scratch, cache_dir, digest);
    if (self.observer) |observer| try observer.observe(try pkg_paths.packageManifest(scratch, cache_dir, digest));
    const directory = std.Io.Dir.cwd().realPathFileAlloc(self.io, expected_dir, scratch) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.FileNotFound, error.NotDir => {
            owner.report(failure, at, "package '{s}' ({s}) is not in cache; run 'huak fetch'", .{ declared.name, declared.version orelse "" });
            return error.PackageNotCached;
        },
        else => {
            owner.report(failure, at, "cannot open cached package '{s}': {s}", .{ declared.name, @errorName(err) });
            return err;
        },
    };
    return .{ .directory = directory, .at = at, .shown = compiler.Diagnostic.fitTail(digest, shown_buf) };
}

fn manifestLabel(scratch: std.mem.Allocator, start: []const u8, manifest_path: []const u8) ![]const u8 {
    if (std.Io.Dir.path.dirname(manifest_path)) |dir| {
        const is_ancestor = std.mem.eql(u8, start, dir) or
            (std.mem.startsWith(u8, start, dir) and (std.mem.endsWith(u8, dir, "/") or start[dir.len] == '/'));
        if (!is_ancestor) return manifest_path;
    }
    return std.Io.Dir.path.relativeAlloc(scratch, start, null, start, manifest_path);
}

fn atImport(failure: *?compiler.Diagnostic, comptime format: []const u8, args: anytype) void {
    _ = compiler.Diagnostic.set(failure, .{ .start = 0, .end = 0 }, format, args);
}

fn manifestAllocator(self: *SourceLoader) std.mem.Allocator {
    if (self.manifest_arena == null) self.manifest_arena = .init(self.allocator);
    return self.manifest_arena.?.allocator();
}

/// Resolve only the entry's policy, using the same manifest cache and watch
/// observer as imports. Missing keys inherit from the user even in a project.
pub fn diagnosticPolicy(self: *SourceLoader, path: []const u8, failure: *?compiler.Diagnostic) !Policy {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const entry = if (std.Io.Dir.path.isAbsolute(path)) path else try canonicalPath(self.io, scratch, path);
    const directory = std.Io.Dir.path.dirname(entry) orelse entry;
    var policy: Policy = .{};
    if (try self.globalManifest(scratch, directory, failure)) |global| policy.apply(global.fields.diagnostics);
    if (try self.projectManifest(scratch, directory, failure)) |project| policy.apply(project.fields.diagnostics);
    return policy;
}

fn nearestManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    if (try self.projectManifest(scratch, directory, failure)) |project| return project;
    return self.globalManifest(scratch, directory, failure);
}

fn projectManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    var walk = pkg_paths.ancestorManifests(directory);
    while (try walk.next(scratch)) |candidate| {
        if (try self.probeManifest(scratch, directory, candidate, failure)) |m| return m;
    }
    return null;
}

fn globalManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    if (self.package_paths.global_manifest) |global_path| {
        return self.probeManifest(scratch, directory, try canonicalPath(self.io, scratch, global_path), failure);
    }
    return null;
}

fn probeManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, manifest_path: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    return self.readManifestFile(scratch, manifest_path, failure) catch |err| {
        if (err != error.OutOfMemory and err != error.InvalidManifest) {
            var path_buf: [160]u8 = undefined;
            atImport(failure, "cannot read {s}: {s}", .{ compiler.Diagnostic.fitTail(try manifestLabel(scratch, directory, manifest_path), &path_buf), @errorName(err) });
        }
        return err;
    };
}

fn readManifestFile(self: *SourceLoader, scratch: std.mem.Allocator, path: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    if (self.manifests.get(path)) |cached| return switch (cached) {
        .missing => null,
        .loaded => |manifest| manifest,
    };
    if (self.observer) |observer| try observer.observe(path);
    const memory = self.manifestAllocator();
    const overlaid: ?[:0]const u8 = if (self.overlay) |overlay| overlay: {
        if (overlay.resolve(scratch, path, path)) |resolved| {
            if (resolved.source.len > Manifest.max_bytes) return error.StreamTooLong;
            break :overlay try memory.dupeSentinel(u8, resolved.source, 0);
        } else |err| switch (err) {
            error.FileNotFound => break :overlay null,
            else => return err,
        }
    } else null;
    const text = overlaid orelse std.Io.Dir.cwd().readFileAllocOptions(self.io, path, memory, .limited(Manifest.max_bytes), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            try self.manifests.put(self.allocator, try memory.dupe(u8, path), .missing);
            return null;
        },
        else => return err,
    };
    const stored_path = try memory.dupe(u8, path);
    const manifest = try Manifest.parse(memory, stored_path, text, failure);
    try self.manifests.put(self.allocator, stored_path, .{ .loaded = manifest });
    return manifest;
}

test {
    _ = Manifest;
    _ = @import("source_loader/manifest_test.zig");
    _ = @import("source_loader/packages_test.zig");
    _ = @import("source_loader/overrides_test.zig");
}
