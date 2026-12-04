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

/// The manifest as written.
pub const Fields = struct {
    /// A project that is not itself a package leaves its name out.
    name: ?[]const u8 = null,
    dependencies: []const Dependency = &.{},
};

pub const Dependency = struct {
    /// The import path, `@namespace/name`.
    name: []const u8,
    /// The package's directory, relative to the manifest's directory.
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
            const note = if (first.notes.len != 0) first.notes[0].msg else "";
            self.report(failure, .{ .start = at, .end = at }, "{s}{s}{s}", .{ first.msg, if (note.len != 0) "; " else "", note });
            return error.InvalidManifest;
        },
    };
    if (self.fields.name) |name| if (!packages.validName(name))
        return self.fail(failure, self.span(self.field(.root, "name").?), "package name '{s}' must use " ++ packages.name_form, .{name});
    for (self.fields.dependencies, 0..) |entry, index| {
        if (packages.parse(entry.name) == null)
            return self.fail(failure, self.dependencySpan(index, "name"), "dependency '{s}' must be " ++ packages.path_form, .{entry.name});
        if (entry.path.len == 0)
            return self.fail(failure, self.dependencySpan(index, "path"), "dependency '{s}' has an empty path", .{entry.name});
        if (self.dependency(entry.name).? != index)
            return self.fail(failure, self.dependencySpan(index, "name"), "dependency '{s}' is declared twice", .{entry.name});
    }
    return self;
}

/// The index of the dependency imported as `path`.
pub fn dependency(self: *const Manifest, path: []const u8) ?usize {
    for (self.fields.dependencies, 0..) |entry, index| if (std.mem.eql(u8, entry.name, path)) return index;
    return null;
}

/// Where a field of a dependency is written.
pub fn dependencySpan(self: *const Manifest, index: usize, name: []const u8) source.Span {
    // Parsing succeeded, so each dependency is a struct in a written list.
    const entry = switch (self.field(.root, "dependencies").?.get(&self.zoir)) {
        .array_literal => |entries| entries.at(@intCast(index)),
        else => unreachable,
    };
    return self.span(self.field(entry, name).?);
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
    const kind = ".{ .name = .plot }";
    try expectFailure(kind, find(u8, kind, "plot").?, "expected optional string");
    const missing = ".{ .dependencies = .{\n    .{ .name = \"@uwni/arrows\" },\n} }";
    try expectFailure(missing, find(u8, missing, "{ .name").?, "missing required field path");
    const name = ".{ .name = \"Plot\" }";
    try expectFailure(name, find(u8, name, "\"Plot\"").?, "package name 'Plot' must use lowercase letters, digits, '-' and '_'");
    const unqualified = ".{ .dependencies = .{.{ .name = \"arrows\", .path = \"../arrows\" }} }";
    try expectFailure(unqualified, find(u8, unqualified, "\"arrows\"").?, "dependency 'arrows' must be '@namespace/name' in lowercase letters, digits, '-' and '_'");
    const empty = ".{ .dependencies = .{.{ .name = \"@uwni/arrows\", .path = \"\" }} }";
    try expectFailure(empty, find(u8, empty, "\"\"").?, "dependency '@uwni/arrows' has an empty path");
    const twice =
        \\.{ .dependencies = .{
        \\    .{ .name = "@uwni/arrows", .path = "a" },
        \\    .{ .name = "@uwni/arrows", .path = "b" },
        \\} }
    ;
    try expectFailure(twice, std.mem.findLast(u8, twice, "\"@uwni/arrows\"").?, "dependency '@uwni/arrows' is declared twice");
}
