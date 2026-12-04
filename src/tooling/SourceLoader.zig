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
            const lexical = try std.Io.Dir.path.resolveAlloc(allocator, &.{path});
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
overlay: ?compiler.ImportResolver = null,
observer: ?Observer = null,

pub fn deinit(self: *SourceLoader) void {
    var sources = self.sources.valueIterator();
    while (sources.next()) |cached| {
        self.allocator.free(cached.name);
        self.allocator.free(cached.source);
    }
    self.sources.deinit(self.allocator);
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
        atImport(failure, "not declared in {s}", .{try std.Io.Dir.path.relativeAlloc(scratch, start, null, start, project.path)});
        return error.PackageNotDeclared;
    };
    const declared = project.fields.dependencies[index];
    const at = project.dependencySpan(index, "path");
    const directory = try std.Io.Dir.path.resolveAlloc(scratch, &.{ std.Io.Dir.path.dirname(project.path).?, declared.path });
    const target = try self.readManifest(scratch, directory, failure) orelse {
        project.report(failure, at, "no {s} in '{s}'", .{ Manifest.file_name, declared.path });
        return error.PackageManifestNotFound;
    };
    if (!std.mem.eql(u8, target.fields.name orelse "", name)) {
        if (target.fields.name) |other|
            project.report(failure, at, "'{s}' holds package '{s}', not '{s}'", .{ declared.path, other, name })
        else
            project.report(failure, at, "the {s} in '{s}' has no .name; expected '{s}'", .{ Manifest.file_name, declared.path, name });
        return error.PackageNameMismatch;
    }
    const entry = try scratch.print("{s}.huak", .{name});
    return resolve(context, allocator, importer, try std.Io.Dir.path.join(scratch, &.{ directory, entry })) catch |err| {
        if (err == error.FileNotFound) project.report(failure, at, "no {s} in '{s}'", .{ entry, declared.path });
        return err;
    };
}

/// A failure of the import itself is reported at the import, so it names no file.
fn atImport(failure: *?compiler.Diagnostic, comptime format: []const u8, args: anytype) void {
    _ = compiler.Diagnostic.set(failure, .{ .start = 0, .end = 0 }, format, args);
}

/// The nearest manifest at or above `directory`. Each directory is probed,
/// and observed, up to the first manifest, so one created nearer changes the
/// answer.
fn nearestManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    var current: ?[]const u8 = directory;
    while (current) |probed| : (current = std.Io.Dir.path.dirname(probed)) {
        if (try self.readManifest(scratch, probed, failure)) |manifest| return manifest;
    }
    return null;
}

fn readManifest(self: *SourceLoader, scratch: std.mem.Allocator, directory: []const u8, failure: *?compiler.Diagnostic) !?Manifest {
    const path = try std.Io.Dir.path.join(scratch, &.{ directory, Manifest.file_name });
    if (self.observer) |observer| try observer.observe(path);
    const text = std.Io.Dir.cwd().readFileAllocOptions(self.io, path, scratch, .unlimited, .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    return try Manifest.parse(scratch, path, text, failure);
}

test {
    _ = Manifest;
    _ = @import("source_loader/packages_test.zig");
}
