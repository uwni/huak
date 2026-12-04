//! Filesystem policy for Huak imports: files by path and packages through
//! `huak.zon` manifests. The compiler itself only uses a resolver.
const std = @import("std");
const compiler = @import("../language/compiler.zig");
const packages = @import("../language/ModuleGraph.zig").packages;
const Manifest = @import("source_loader/Manifest.zig");

const SourceLoader = @This();

/// Identify an editor buffer or stdin input by its physical path, including
/// the nearest existing parent of a file that has not been saved yet.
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
/// Hosts can observe paths attempted by the resolver, including missing
/// imports. The callback borrows the path only for the duration of the call.
pub const Observer = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub inline fn observe(self: Observer, path: []const u8) anyerror!void {
        return self.vtable.observe(self.ptr, path);
    }

    pub const VTable = struct {
        observe: *const fn (*anyopaque, []const u8) anyerror!void,
    };
};
io: std.Io,
allocator: std.mem.Allocator,
sources: std.StringHashMapUnmanaged(CachedSource) = .{},
manifests: std.StringHashMapUnmanaged(CachedManifest) = .{},
manifest_arena: ?std.heap.ArenaAllocator = null,
/// Entry script of this compilation. When its nearest manifest declares the
/// same `@namespace/name` dependency as an imported package's manifest, the
/// root manifest's `.path` overrides it for relocation and diamond dedup.
root_path: ?[]const u8 = null,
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

/// The compiler copies each source into its Program. Release these raw
/// filesystem buffers when compilation ends, rather than retaining copies
/// throughout layout and rendering.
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

/// Resolve `@namespace/name` with the nearest `huak.zon` at or above the
/// importing module. Its dependency of that name gives the package's
/// directory, whose own manifest must carry the same package name and whose
/// entry is `<name>.huak`. The entry then resolves as a file, so a package
/// keeps one identity however it is reached. A failure is reported where it
/// is written: in a manifest, at the dependency's path, or else at the import.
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
        const relative = try std.Io.Dir.path.relativeAlloc(scratch, start, null, start, project.path);
        atImport(failure, "not declared in {s}", .{compiler.Diagnostic.fitTail(relative, &rel_buf)});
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
                    if (root_manifest.dependency(path)) |override| {
                        owner = root_manifest;
                        chosen = override;
                    }
                }
            }
        }
    }
    const declared = owner.fields.dependencies[chosen];
    const at = owner.dependencySpan(chosen, "path");
    var path_buf: [160]u8 = undefined;
    const shown = compiler.Diagnostic.fitTail(declared.path, &path_buf);
    const base = std.Io.Dir.path.dirname(owner.path).?;
    const joined = if (std.Io.Dir.path.isAbsolute(declared.path))
        declared.path
    else
        try std.Io.Dir.path.join(scratch, &.{ base, declared.path });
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
    const target = (self.readManifest(scratch, directory, failure) catch |err| {
        if (err != error.OutOfMemory and err != error.InvalidManifest)
            owner.report(failure, at, "cannot read {s} in '{s}': {s}", .{ Manifest.file_name, shown, @errorName(err) });
        return err;
    }) orelse {
        owner.report(failure, at, "no {s} in '{s}'", .{ Manifest.file_name, shown });
        return error.PackageManifestNotFound;
    };
    if (!std.mem.eql(u8, target.fields.name orelse "", name)) {
        if (target.fields.name) |other|
            owner.report(failure, at, "'{s}' holds package '{s}', not '{s}'", .{ shown, other, name })
        else
            owner.report(failure, at, "the {s} in '{s}' has no .name; expected '{s}'", .{ Manifest.file_name, shown, name });
        return error.PackageNameMismatch;
    }
    const entry = try scratch.print("{s}.huak", .{name});
    return resolve(context, allocator, importer, try std.Io.Dir.path.join(scratch, &.{ directory, entry })) catch |err| {
        if (err == error.FileNotFound) {
            owner.report(failure, at, "no {s} in '{s}'", .{ entry, shown });
        } else if (err != error.OutOfMemory) {
            owner.report(failure, at, "cannot read {s} in '{s}': {s}", .{ entry, shown, @errorName(err) });
        }
        return err;
    };
}

/// A failure of the import itself is reported at the import, so it names no file.
fn atImport(failure: *?compiler.Diagnostic, comptime format: []const u8, args: anytype) void {
    _ = compiler.Diagnostic.set(failure, .{ .start = 0, .end = 0 }, format, args);
}

fn manifestAllocator(self: *SourceLoader) std.mem.Allocator {
    if (self.manifest_arena == null) self.manifest_arena = .init(self.allocator);
    return self.manifest_arena.?.allocator();
}

/// The nearest manifest at or above `directory`. Each directory is probed,
/// and observed, up to the first manifest, so one created nearer changes the
/// answer.
fn nearestManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    var current: ?[]const u8 = directory;
    while (current) |probed| : (current = std.Io.Dir.path.dirname(probed)) {
        const found = self.readManifest(scratch, probed, failure) catch |err| {
            if (err != error.OutOfMemory and err != error.InvalidManifest) {
                var path_buf: [160]u8 = undefined;
                const manifest_path = try std.Io.Dir.path.join(scratch, &.{ probed, Manifest.file_name });
                const relative = try std.Io.Dir.path.relativeAlloc(scratch, directory, null, directory, manifest_path);
                atImport(failure, "cannot read {s}: {s}", .{ compiler.Diagnostic.fitTail(relative, &path_buf), @errorName(err) });
            }
            return err;
        };
        if (found) |manifest| return manifest;
    }
    return null;
}

fn readManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    if (self.manifests.get(directory)) |cached| return switch (cached) {
        .missing => null,
        .loaded => |manifest| manifest,
    };
    const path = try std.Io.Dir.path.join(scratch, &.{ directory, Manifest.file_name });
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
            try self.manifests.put(self.allocator, try memory.dupe(u8, directory), .missing);
            return null;
        },
        else => return err,
    };
    const stored_path = try memory.dupe(u8, path);
    const manifest = try Manifest.parse(memory, stored_path, text, failure);
    try self.manifests.put(self.allocator, try memory.dupe(u8, directory), .{ .loaded = manifest });
    return manifest;
}

test {
    _ = Manifest;
    _ = @import("source_loader/packages_test.zig");
    _ = @import("source_loader/overrides_test.zig");
}
