//! A `huak.zon` manifest holds the package name, registry bindings, local
//! or cached remote dependencies and diagnostic overrides. Retain syntax
//! so errors point to the field that caused them.
const std = @import("std");
const Ast = std.zig.Ast;
const Zoir = std.zig.Zoir;
const packages = @import("../../language/ModuleGraph.zig").packages;
const source = @import("../../language/source.zig");
const hash_util = @import("../packages/hash.zig");
const urls = @import("../packages/urls.zig");
const Diagnostic = source.Diagnostic;

const Manifest = @This();

pub const file_name = "huak.zon";
pub const max_bytes: usize = 1024 * 1024;

pub const Registry = struct { name: []const u8, url: []const u8 };
pub const Fields = struct {
    name: ?[]const u8 = null,
    version: ?[]const u8 = null,
    description: ?[]const u8 = null,
    license: ?[]const u8 = null,
    repository: ?[]const u8 = null,
    registries: []const Registry = &.{},
    dependencies: []const Dependency = &.{},
    diagnostics: @import("../../diagnostics.zig").Overrides = .{},
};
pub const Dependency = struct {
    name: []const u8,
    path: ?[]const u8 = null,
    version: ?[]const u8 = null,
    url: ?[]const u8 = null,
    subpath: ?[]const u8 = null,
    hash: ?[]const u8 = null,
};

pub const Identity = union(enum) {
    registry: struct { url: []const u8, name: []const u8 },
    local: []const u8,

    pub fn eql(a: Identity, b: Identity) bool {
        return switch (a) {
            .registry => |ar| b == .registry and std.mem.eql(u8, ar.url, b.registry.url) and std.mem.eql(u8, ar.name, b.registry.name),
            .local => |al| b == .local and std.mem.eql(u8, al, b.local),
        };
    }
};

path: []const u8,
text: [:0]const u8,
ast: Ast,
zoir: Zoir,
fields: Fields,
canonical_registries: []const []const u8 = &.{},

pub fn parse(arena: std.mem.Allocator, path: []const u8, text: [:0]const u8, failure: *?Diagnostic) !Manifest {
    var self: Manifest = .{ .path = path, .text = text, .ast = try Ast.parse(arena, text, .{ .mode = .zon }), .zoir = undefined, .fields = .{} };
    self.zoir = try std.zig.ZonGen.generate(arena, self.ast, .{ .parse_str_lits = false });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    self.fields = std.zon.parse.fromZoir(Fields, .{ .arena = arena, .ast = &self.ast, .zoir = &self.zoir, .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            const first = diagnostics.errors[0];
            const at = @min(first.loc.line_start + first.loc.column, text.len);
            const end = errorEnd(&self.ast, first, at, text.len);
            var msg_buf: [220]u8 = undefined;
            const msg = Diagnostic.fitHead(first.msg, &msg_buf);
            if (first.notes.len != 0) {
                const note = first.notes[0];
                var note_buf: [120]u8 = undefined;
                const note_msg = Diagnostic.fitHead(note.msg, &note_buf);
                if (note.loc.line != first.loc.line or note.loc.column != first.loc.column) {
                    self.report(failure, .{ .start = at, .end = end }, "{s}; {s} (line {d}:{d})", .{ msg, note_msg, note.loc.line + 1, note.loc.column + 1 });
                } else self.report(failure, .{ .start = at, .end = end }, "{s}; {s}", .{ msg, note_msg });
            } else self.report(failure, .{ .start = at, .end = end }, "{s}", .{msg});
            return error.InvalidManifest;
        },
    };
    var shown: [128]u8 = undefined;
    if (self.fields.name) |name| {
        const node = fieldNode(&self.zoir, .root, "name").?;
        try self.requireString(node, failure);
        if (!packages.validName(name))
            return self.fail(failure, self.span(node), "package name '{s}' must use " ++ packages.name_form, .{Diagnostic.fitHead(name, &shown)});
    }
    if (self.fields.version) |ver| {
        const node = fieldNode(&self.zoir, .root, "version").?;
        try self.requireString(node, failure);
        _ = std.SemanticVersion.parse(ver) catch
            return self.fail(failure, self.span(node), "package version '{s}' must be valid semantic version", .{Diagnostic.fitHead(ver, &shown)});
    }
    inline for (.{ "description", "license", "repository" }) |field_name| {
        if (@field(self.fields, field_name) != null) {
            const node = fieldNode(&self.zoir, .root, field_name).?;
            try self.requireString(node, failure);
        }
    }
    if (self.fields.registries.len != 0) {
        const canonical = try arena.alloc([]const u8, self.fields.registries.len);
        for (self.fields.registries, 0..) |reg, index| {
            const entry_node = self.listEntry("registries", index);
            const name_node = fieldNode(&self.zoir, entry_node, "name") orelse entry_node;
            const url_node = fieldNode(&self.zoir, entry_node, "url") orelse entry_node;
            try self.requireString(name_node, failure);
            try self.requireString(url_node, failure);
            if (!packages.validName(reg.name))
                return self.fail(failure, self.span(name_node), "registry name '{s}' must use " ++ packages.name_form, .{Diagnostic.fitHead(reg.name, &shown)});
            for (self.fields.registries[0..index]) |prev| if (std.mem.eql(u8, prev.name, reg.name))
                return self.fail(failure, self.span(name_node), "registry '{s}' is declared twice", .{reg.name});
            canonical[index] = urls.normalizeRegistryUrl(arena, reg.url) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InsecureUrl => return self.fail(failure, self.span(url_node), "registry '{s}' URL must use https://", .{reg.name}),
                else => return self.fail(failure, self.span(url_node), "registry '{s}' has an invalid URL", .{reg.name}),
            };
        }
        self.canonical_registries = canonical;
    }
    for (self.fields.dependencies, 0..) |entry, index| {
        const entry_node = self.listEntry("dependencies", index);
        const name_node = fieldNode(&self.zoir, entry_node, "name") orelse entry_node;
        try self.requireString(name_node, failure);
        const parsed = packages.parse(entry.name) orelse
            return self.fail(failure, self.span(name_node), "dependency '{s}' must be " ++ packages.path_form, .{Diagnostic.fitHead(entry.name, &shown)});
        if (self.dependency(entry.name).? != index)
            return self.fail(failure, self.span(name_node), "dependency '{s}' is declared twice", .{entry.name});
        if (entry.path) |local_path| {
            const path_node = fieldNode(&self.zoir, entry_node, "path") orelse entry_node;
            try self.requireString(path_node, failure);
            if (local_path.len == 0) return self.fail(failure, self.span(path_node), "dependency '{s}' has an empty path", .{entry.name});
            if (std.mem.findScalar(u8, local_path, 0) != null) return self.fail(failure, self.span(path_node), "dependency '{s}' path must not contain NUL bytes", .{entry.name});
            if (entry.version != null or entry.url != null or entry.subpath != null or entry.hash != null)
                return self.fail(failure, self.span(entry_node), "dependency '{s}' cannot combine .path with remote fields", .{entry.name});
        } else try self.validateRemoteDependency(entry, parsed.namespace, entry_node, name_node, &shown, failure);
    }
    return self;
}

fn validateRemoteDependency(self: *const Manifest, entry: Dependency, namespace: []const u8, entry_node: Zoir.Node.Index, name_node: Zoir.Node.Index, shown: *[128]u8, failure: *?Diagnostic) error{InvalidManifest}!void {
    if (entry.version == null and entry.url == null and entry.hash == null and entry.subpath == null)
        return self.fail(failure, self.span(entry_node), "dependency '{s}' must specify .path or .version/.url/.hash", .{entry.name});
    const ver = entry.version orelse return self.fail(failure, self.span(entry_node), "dependency '{s}' is missing .version", .{entry.name});
    const url = entry.url orelse return self.fail(failure, self.span(entry_node), "dependency '{s}' is missing .url", .{entry.name});
    const digest = entry.hash orelse return self.fail(failure, self.span(entry_node), "dependency '{s}' is missing .hash", .{entry.name});
    const ver_node = fieldNode(&self.zoir, entry_node, "version") orelse entry_node;
    const url_node = fieldNode(&self.zoir, entry_node, "url") orelse entry_node;
    const hash_node = fieldNode(&self.zoir, entry_node, "hash") orelse entry_node;
    try self.requireString(ver_node, failure);
    try self.requireString(url_node, failure);
    try self.requireString(hash_node, failure);
    _ = std.SemanticVersion.parse(ver) catch
        return self.fail(failure, self.span(ver_node), "dependency '{s}' has an invalid version '{s}'", .{ entry.name, Diagnostic.fitHead(ver, shown) });
    _ = urls.classifyUrl(url) catch |err| switch (err) {
        error.InsecureUrl => return self.fail(failure, self.span(url_node), "dependency '{s}' URL must use https://", .{entry.name}),
        else => return self.fail(failure, self.span(url_node), "dependency '{s}' has an invalid URL", .{entry.name}),
    };
    if (entry.subpath) |sub| {
        const sub_node = fieldNode(&self.zoir, entry_node, "subpath") orelse entry_node;
        try self.requireString(sub_node, failure);
        if (!urls.validSubpath(sub)) return self.fail(failure, self.span(sub_node), "dependency '{s}' has an invalid subpath", .{entry.name});
    }
    if (!hash_util.isValid(digest))
        return self.fail(failure, self.span(hash_node), "dependency '{s}' hash must be 'sha256-<64 lowercase hex>'", .{entry.name});
    if (self.registryUrl(namespace) == null)
        return self.fail(failure, self.span(name_node), "registry '{s}' is not declared in .registries", .{namespace});
}

pub fn registryUrl(self: *const Manifest, short_name: []const u8) ?[]const u8 {
    for (self.fields.registries, 0..) |reg, i| if (std.mem.eql(u8, reg.name, short_name)) return self.canonical_registries[i];
    return null;
}

pub fn identity(self: *const Manifest, import_path: []const u8) Identity {
    if (packages.parse(import_path)) |parsed| if (self.registryUrl(parsed.namespace)) |url|
        return .{ .registry = .{ .url = url, .name = parsed.name } };
    return .{ .local = import_path };
}

pub fn matchesName(self: *const Manifest, expected: []const u8) bool {
    return std.mem.eql(u8, self.fields.name orelse "", expected);
}

pub fn dependency(self: *const Manifest, path: []const u8) ?usize {
    for (self.fields.dependencies, 0..) |entry, index| if (std.mem.eql(u8, entry.name, path)) return index;
    return null;
}

pub fn dependencyByIdentity(self: *const Manifest, target: Identity) ?usize {
    for (self.fields.dependencies, 0..) |entry, index| if (self.identity(entry.name).eql(target)) return index;
    return null;
}

pub fn dependencySpan(self: *const Manifest, index: usize, name: []const u8) source.Span {
    const entry = self.listEntry("dependencies", index);
    return self.span(fieldNode(&self.zoir, entry, name) orelse entry);
}

pub fn report(self: *const Manifest, failure: *?Diagnostic, at: source.Span, comptime format: []const u8, args: anytype) void {
    Diagnostic.set(failure, at, format, args).setSource(self.path, self.text);
}

pub fn write(fields: Fields, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var clean = fields;
    if (fields.registries.len == 0) clean.registries = &.{};
    if (fields.dependencies.len == 0) clean.dependencies = &.{};
    try std.zon.stringify.serialize(clean, .{ .emit_default_optional_fields = false }, writer);
    try writer.writeByte('\n');
}

/// Shared Zoir struct-literal field lookup for ZON manifests and registry entries.
pub fn fieldNode(zoir: *const Zoir, node: Zoir.Node.Index, name: []const u8) ?Zoir.Node.Index {
    const literal = switch (node.get(zoir)) {
        .struct_literal => |literal| literal,
        else => return null,
    };
    for (literal.names, 0..) |written, index| if (std.mem.eql(u8, written.get(zoir), name)) return literal.vals.at(@intCast(index));
    return null;
}

fn errorEnd(tree: *const Ast, first: std.zon.parse.Diagnostics.Error, at: usize, len: usize) usize {
    if (first.token.unwrap()) |token| return if (first.node_or_offset == 0) @min(at + tree.tokenSlice(token).len, len) else at;
    const node: Ast.Node.Index = @fromBackingInt(@intCast(first.node_or_offset));
    return @min(at + tree.tokenSlice(tree.nodeMainToken(node)).len, len);
}

fn listEntry(self: *const Manifest, list_name: []const u8, index: usize) Zoir.Node.Index {
    return switch (fieldNode(&self.zoir, .root, list_name).?.get(&self.zoir)) {
        .array_literal => |entries| entries.at(@intCast(index)),
        else => unreachable,
    };
}

fn requireString(self: *const Manifest, node: Zoir.Node.Index, failure: *?Diagnostic) error{InvalidManifest}!void {
    if (node.get(&self.zoir) != .string_literal) return self.fail(failure, self.span(node), "expected string literal", .{});
}

fn fail(self: *const Manifest, failure: *?Diagnostic, at: source.Span, comptime format: []const u8, args: anytype) error{InvalidManifest} {
    self.report(failure, at, format, args);
    return error.InvalidManifest;
}

fn span(self: *const Manifest, node: Zoir.Node.Index) source.Span {
    const token = self.ast.nodeMainToken(node.getAstNode(&self.zoir));
    const start = self.ast.tokenStart(token);
    return .{ .start = start, .end = start + self.ast.tokenSlice(token).len };
}
