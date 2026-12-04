//! A `huak.zon` manifest. A package's manifest carries the package's own
//! name, and any manifest declares the packages that sources at or below its
//! directory import as `@namespace/name`, with each package's directory.
//! The syntax is kept with the values, so a problem is reported where it is
//! written.
const std = @import("std");
const Ast = std.zig.Ast;
const Zoir = std.zig.Zoir;
const packages = @import("../../language/ModuleGraph.zig").packages;
const source = @import("../../language/source.zig");
const Diagnostic = source.Diagnostic;

const Manifest = @This();

pub const file_name = "huak.zon";
pub const max_bytes: usize = 1024 * 1024;

/// The manifest as written.
pub const Fields = struct {
    /// A project that is not itself a package leaves its name out.
    name: ?[]const u8 = null,
    dependencies: []const Dependency = &.{},
};

pub const Dependency = struct {
    /// The import path, `@namespace/name`.
    name: []const u8,
    /// The package's directory, relative to the manifest's directory or absolute.
    path: []const u8,
};

path: []const u8,
text: [:0]const u8,
ast: Ast,
zoir: Zoir,
fields: Fields,

/// The manifest at `path`, with its text and syntax in `arena`. On
/// `error.InvalidManifest`, `failure` says what is wrong and where.
pub fn parse(arena: std.mem.Allocator, path: []const u8, text: [:0]const u8, failure: *?Diagnostic) !Manifest {
    var self: Manifest = .{ .path = path, .text = text, .ast = try Ast.parse(arena, text, .{ .mode = .zon }), .zoir = undefined, .fields = .{} };
    self.zoir = try std.zig.ZonGen.generate(arena, self.ast, .{ .parse_str_lits = false });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    self.fields = std.zon.parse.fromZoir(Fields, .{ .arena = arena, .ast = &self.ast, .zoir = &self.zoir, .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            // Syntax, unknown fields and wrong types, as std.zon locates them.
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
                } else {
                    self.report(failure, .{ .start = at, .end = end }, "{s}; {s}", .{ msg, note_msg });
                }
            } else {
                self.report(failure, .{ .start = at, .end = end }, "{s}", .{msg});
            }
            return error.InvalidManifest;
        },
    };
    var shown: [128]u8 = undefined;
    if (self.fields.name) |name| {
        const node = self.field(.root, "name").?;
        try self.requireString(node, failure);
        if (!packages.validName(name))
            return self.fail(failure, self.span(node), "package name '{s}' must use " ++ packages.name_form, .{Diagnostic.fitHead(name, &shown)});
    }
    for (self.fields.dependencies, 0..) |entry, index| {
        const entry_node = self.dependencyEntry(index);
        const name_node = self.field(entry_node, "name") orelse entry_node;
        const path_node = self.field(entry_node, "path") orelse entry_node;
        try self.requireString(name_node, failure);
        try self.requireString(path_node, failure);
        if (packages.parse(entry.name) == null)
            return self.fail(failure, self.span(name_node), "dependency '{s}' must be " ++ packages.path_form, .{Diagnostic.fitHead(entry.name, &shown)});
        if (entry.path.len == 0)
            return self.fail(failure, self.span(path_node), "dependency '{s}' has an empty path", .{entry.name});
        if (std.mem.findScalar(u8, entry.path, 0) != null)
            return self.fail(failure, self.span(path_node), "dependency '{s}' path must not contain NUL bytes", .{entry.name});
        if (self.dependency(entry.name).? != index)
            return self.fail(failure, self.span(name_node), "dependency '{s}' is declared twice", .{entry.name});
    }
    return self;
}

fn errorEnd(tree: *const Ast, first: std.zon.parse.Diagnostics.Error, at: usize, len: usize) usize {
    if (first.token.unwrap()) |token| {
        return if (first.node_or_offset == 0) @min(at + tree.tokenSlice(token).len, len) else at;
    }
    const node: Ast.Node.Index = @fromBackingInt(@intCast(first.node_or_offset));
    return @min(at + tree.tokenSlice(tree.nodeMainToken(node)).len, len);
}

/// The index of the dependency imported as `path`.
pub fn dependency(self: *const Manifest, path: []const u8) ?usize {
    for (self.fields.dependencies, 0..) |entry, index| if (std.mem.eql(u8, entry.name, path)) return index;
    return null;
}

/// Where a field of a dependency is written, falling back to the entry itself.
pub fn dependencySpan(self: *const Manifest, index: usize, name: []const u8) source.Span {
    const entry = self.dependencyEntry(index);
    return self.span(self.field(entry, name) orelse entry);
}

fn dependencyEntry(self: *const Manifest, index: usize) Zoir.Node.Index {
    // Parsing succeeded, so each dependency is a struct in a written list.
    return switch (self.field(.root, "dependencies").?.get(&self.zoir)) {
        .array_literal => |entries| entries.at(@intCast(index)),
        else => unreachable,
    };
}

fn requireString(self: *const Manifest, node: Zoir.Node.Index, failure: *?Diagnostic) error{InvalidManifest}!void {
    if (node.get(&self.zoir) != .string_literal)
        return self.fail(failure, self.span(node), "expected string literal", .{});
}

/// Put a diagnostic at `at` in this manifest.
pub fn report(self: *const Manifest, failure: *?Diagnostic, at: source.Span, comptime format: []const u8, args: anytype) void {
    Diagnostic.set(failure, at, format, args).setSource(self.path, self.text);
}

fn fail(self: *const Manifest, failure: *?Diagnostic, at: source.Span, comptime format: []const u8, args: anytype) error{InvalidManifest} {
    self.report(failure, at, format, args);
    return error.InvalidManifest;
}

/// The value written for `name` in a struct literal.
fn field(self: *const Manifest, node: Zoir.Node.Index, name: []const u8) ?Zoir.Node.Index {
    const literal = switch (node.get(&self.zoir)) {
        .struct_literal => |literal| literal,
        else => return null,
    };
    for (literal.names, 0..) |written, index| if (std.mem.eql(u8, written.get(&self.zoir), name)) return literal.vals.at(@intCast(index));
    return null;
}

/// A value's main token, such as a string literal.
fn span(self: *const Manifest, node: Zoir.Node.Index) source.Span {
    const token = self.ast.nodeMainToken(node.getAstNode(&self.zoir));
    const start = self.ast.tokenStart(token);
    return .{ .start = start, .end = start + self.ast.tokenSlice(token).len };
}

test "manifests carry a package name and locate each dependency field" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failure: ?Diagnostic = null;
    const text =
        \\.{
        \\    .name = "plot",
        \\    .dependencies = .{
        \\        .{ .name = "@uwni/arrows", .path = "../arrows" },
        \\    },
        \\}
    ;
    const plot = try parse(arena.allocator(), "/packages/plot/huak.zon", text, &failure);
    try std.testing.expectEqualStrings("plot", plot.fields.name.?);
    try std.testing.expectEqual(@as(?usize, 0), plot.dependency("@uwni/arrows"));
    try std.testing.expect(plot.dependency("@uwni/plot") == null);
    const at = plot.dependencySpan(0, "path");
    try std.testing.expectEqualStrings("\"../arrows\"", text[at.start..at.end]);
    const project = try parse(arena.allocator(), "/project/huak.zon", ".{ .dependencies = .{} }", &failure);
    try std.testing.expect(project.fields.name == null and project.fields.dependencies.len == 0);
    try std.testing.expect(failure == null);
}

fn expectFailure(text: [:0]const u8, offset: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failure: ?Diagnostic = null;
    try std.testing.expectError(error.InvalidManifest, parse(arena.allocator(), "/project/huak.zon", text, &failure));
    try std.testing.expectEqualStrings(message, failure.?.text());
    try std.testing.expectEqualStrings("/project/huak.zon", failure.?.fileName().?);
    const expected = std.zig.findLineColumn(text, offset);
    try std.testing.expectEqual(Diagnostic.Position{ .line = expected.line + 1, .column = expected.column + 1 }, failure.?.position(""));
}

test "manifest errors are reported where they are written" {
    const find = std.mem.find;
    const syntax = ".{\n    .name = \"plot\"\n";
    try expectFailure(syntax, find(u8, syntax, "\"plot\"").? + "\"plot\"".len, "expected ',' after initializer");
    const unknown = ".{\n    .nmae = \"plot\",\n}";
    try expectFailure(unknown, find(u8, unknown, "nmae").?, "unexpected field 'nmae'; supported: 'name', 'dependencies'");
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var failure: ?Diagnostic = null;
        try std.testing.expectError(error.InvalidManifest, parse(arena.allocator(), "/project/huak.zon", unknown, &failure));
        try std.testing.expectEqualStrings("nmae", unknown[failure.?.span.start..failure.?.span.end]);
    }
    const kind = ".{ .name = .plot }";
    try expectFailure(kind, find(u8, kind, "plot").?, "expected optional string");
    const missing = ".{ .dependencies = .{\n    .{ .name = \"@uwni/arrows\" },\n} }";
    try expectFailure(missing, find(u8, missing, "{ .name").?, "missing required field path");
    const name = ".{ .name = \"Plot\" }";
    try expectFailure(name, find(u8, name, "\"Plot\"").?, "package name 'Plot' must use " ++ packages.name_form);
    const dash = ".{ .name = \"--help\" }";
    try expectFailure(dash, find(u8, dash, "\"--help\"").?, "package name '--help' must use " ++ packages.name_form);
    const unqualified = ".{ .dependencies = .{.{ .name = \"arrows\", .path = \"../arrows\" }} }";
    try expectFailure(unqualified, find(u8, unqualified, "\"arrows\"").?, "dependency 'arrows' must be " ++ packages.path_form);
    const byte_array = ".{ .name = .{ 97, 114 } }";
    try expectFailure(byte_array, find(u8, byte_array, "{ 97").?, "expected string literal");
    const path_array = ".{ .dependencies = .{.{ .name = \"@uwni/arrows\", .path = .{} }} }";
    try expectFailure(path_array, find(u8, path_array, "{} }").?, "expected string literal");
    const nul_path = ".{ .dependencies = .{.{ .name = \"@uwni/arrows\", .path = \"../arrows\\x00x\" }} }";
    try expectFailure(nul_path, find(u8, nul_path, "\"../arrows").?, "dependency '@uwni/arrows' path must not contain NUL bytes");
    const empty = ".{ .dependencies = .{.{ .name = \"@uwni/arrows\", .path = \"\" }} }";
    try expectFailure(empty, find(u8, empty, "\"\"").?, "dependency '@uwni/arrows' has an empty path");
    const dup_field = ".{\n    .name = \"a\",\n    .name = \"b\",\n}";
    try expectFailure(dup_field, find(u8, dup_field, "name = \"a\"").?, "duplicate struct field name; duplicate name here (line 3:6)");
    const twice =
        \\.{ .dependencies = .{
        \\    .{ .name = "@uwni/arrows", .path = "a" },
        \\    .{ .name = "@uwni/arrows", .path = "b" },
        \\} }
    ;
    try expectFailure(twice, std.mem.findLast(u8, twice, "\"@uwni/arrows\"").?, "dependency '@uwni/arrows' is declared twice");
}

fn manifestAllocationCase(allocator: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var failure: ?Diagnostic = null;
    const text = ".{ .name = \"plot\", .dependencies = .{ .{ .name = \"@uwni/arrows\", .path = \"../arrows\" } } }";
    const parsed = try parse(arena.allocator(), "/packages/plot/huak.zon", text, &failure);
    try std.testing.expectEqualStrings("plot", parsed.fields.name.?);
}

test "manifest parsing releases every partial allocation on OOM" {
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), manifestAllocationCase, .{});
}
