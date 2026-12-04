//! Packages resolved against real directories: the nearest manifest, the
//! package's own name, one identity per entry file, observed manifests, and
//! each failure reported where it is written.
const std = @import("std");
const SourceLoader = @import("../SourceLoader.zig");
const Frontend = @import("../Frontend.zig");
const compiler = @import("../../language/compiler.zig");
const t = std.testing;

const Recorder = struct {
    arena: std.mem.Allocator,
    paths: std.ArrayList([]const u8) = .empty,

    fn observe(context: *anyopaque, path: []const u8) !void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        try self.paths.append(self.arena, try self.arena.dupe(u8, path));
    }

    fn saw(self: *const Recorder, path: []const u8) bool {
        for (self.paths.items) |seen| if (std.mem.eql(u8, seen, path)) return true;
        return false;
    }
};

/// A project whose figure imports `@uwni/arrows` from a sibling directory.
const Fixture = struct {
    temporary: t.TmpDir,
    base: []const u8,

    /// Where the project manifest writes the dependency's path.
    const dependency: compiler.Diagnostic.Position = .{ .line = 3, .column = 44 };

    fn init(arena: std.mem.Allocator) !Fixture {
        var temporary = t.tmpDir(.{});
        errdefer temporary.cleanup();
        try write(temporary.dir, "arrows/huak.zon", ".{ .name = \"arrows\" }");
        try write(temporary.dir, "arrows/arrows.huak", "export fn head()->int;return 1;end");
        try write(temporary.dir, "project/huak.zon",
            \\.{
            \\    .dependencies = .{
            \\        .{ .name = "@uwni/arrows", .path = "../arrows" },
            \\    },
            \\}
        );
        try write(temporary.dir, "project/figures/figure.huak", "import \"@uwni/arrows\" as tips");
        return .{ .temporary = temporary, .base = try temporary.dir.realPathFileAlloc(t.io, ".", arena) };
    }

    fn path(self: Fixture, arena: std.mem.Allocator, relative: []const u8) ![]const u8 {
        return std.Io.Dir.path.join(arena, &.{ self.base, relative });
    }
};

fn write(directory: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.Io.Dir.path.dirname(path)) |parent| try directory.createDirPath(t.io, parent);
    try directory.writeFile(t.io, .{ .sub_path = path, .data = data });
}

/// Look `path` up expecting `expected` with `message`, and return the reason.
fn lookupFails(loader: *SourceLoader, importer: []const u8, path: []const u8, expected: anyerror, message: []const u8) !compiler.Diagnostic {
    var failure: ?compiler.Diagnostic = null;
    try t.expectError(expected, SourceLoader.package(loader, t.allocator, importer, path, &failure));
    try t.expectEqualStrings(message, failure.?.text());
    return failure.?;
}

fn expectAt(file: []const u8, at: compiler.Diagnostic.Position, failure: compiler.Diagnostic) !void {
    try t.expectEqualStrings(file, failure.fileName().?);
    try t.expectEqual(at, failure.position(""));
}

test "package imports resolve through the nearest manifest to one entry identity" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.temporary.cleanup();
    var recorder: Recorder = .{ .arena = a };
    var loader: SourceLoader = .{ .io = t.io, .allocator = t.allocator, .observer = .{ .ptr = &recorder, .vtable = &.{ .observe = Recorder.observe } } };
    defer loader.deinit();
    const importer = try fixture.path(a, "project/figures/figure.huak");
    var failure: ?compiler.Diagnostic = null;
    const package = try SourceLoader.package(&loader, t.allocator, importer, "@uwni/arrows", &failure);
    try t.expect(failure == null);
    try t.expectEqualStrings(try fixture.path(a, "arrows/arrows.huak"), package.name);
    try t.expectEqualStrings("export fn head()->int;return 1;end", package.source);
    const relative = try SourceLoader.resolve(&loader, t.allocator, importer, "../../arrows/arrows.huak");
    try t.expectEqual(package.name.ptr, relative.name.ptr);
    // The missing nearer manifest is watched along with the ones read.
    for ([_][]const u8{ "project/figures/huak.zon", "project/huak.zon", "arrows/huak.zon", "arrows/arrows.huak" }) |watched|
        try t.expect(recorder.saw(try fixture.path(a, watched)));
    try t.expect(!recorder.saw(try fixture.path(a, "huak.zon")));
}

test "lookup failures are reported at the import, the dependency or the manifest at fault" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.temporary.cleanup();
    var loader: SourceLoader = .{ .io = t.io, .allocator = t.allocator };
    defer loader.deinit();
    const importer = try fixture.path(a, "project/figures/figure.huak");
    const project = try fixture.path(a, "project/huak.zon");
    // An undeclared package is the import's fault; the reason names the manifest read.
    const undeclared = try lookupFails(&loader, importer, "@uwni/plot", error.PackageNotDeclared, "not declared in ../huak.zon");
    try t.expect(undeclared.fileName() == null);
    _ = try lookupFails(&loader, importer, "@other/arrows", error.PackageNotDeclared, "not declared in ../huak.zon");
    // What the dependency's path leads to is reported at that path.
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"tips\" }");
    try expectAt(project, Fixture.dependency, try lookupFails(&loader, importer, "@uwni/arrows", error.PackageNameMismatch, "'../arrows' holds package 'tips', not 'arrows'"));
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{}");
    try expectAt(project, Fixture.dependency, try lookupFails(&loader, importer, "@uwni/arrows", error.PackageNameMismatch, "the huak.zon in '../arrows' has no .name; expected 'arrows'"));
    try fixture.temporary.dir.deleteFile(t.io, "arrows/huak.zon");
    try expectAt(project, Fixture.dependency, try lookupFails(&loader, importer, "@uwni/arrows", error.PackageManifestNotFound, "no huak.zon in '../arrows'"));
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"arrows\" }");
    try fixture.temporary.dir.deleteFile(t.io, "arrows/arrows.huak");
    try expectAt(project, Fixture.dependency, try lookupFails(&loader, importer, "@uwni/arrows", error.FileNotFound, "no arrows.huak in '../arrows'"));
    // A malformed manifest is reported in itself, the package's as well as the project's.
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"arrows\", .version = \"1.0.0\" }");
    try expectAt(try fixture.path(a, "arrows/huak.zon"), .{ .line = 1, .column = 23 }, try lookupFails(&loader, importer, "@uwni/arrows", error.InvalidManifest, "unexpected field 'version'; supported: 'name', 'dependencies'"));
    try write(fixture.temporary.dir, "project/huak.zon", ".{ .dependencies = .{ .{ .name = \"@uwni/arrows\" } } }");
    try expectAt(project, .{ .line = 1, .column = 24 }, try lookupFails(&loader, importer, "@uwni/arrows", error.InvalidManifest, "missing required field path"));
    // A nearer manifest replaces the project's, even when it declares nothing.
    try write(fixture.temporary.dir, "project/figures/huak.zon", ".{}");
    _ = try lookupFails(&loader, importer, "@uwni/arrows", error.PackageNotDeclared, "not declared in huak.zon");
}

test "compilation reports package failures through the frontend's loader" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.temporary.cleanup();
    const frontend: Frontend = .{ .allocator = t.allocator, .io = t.io };
    var diagnostic: ?compiler.Diagnostic = null;
    const importer = try fixture.path(a, "project/figures/figure.huak");
    try frontend.check("import \"@uwni/arrows\"\nimport \"@uwni/arrows\" as tips\nvalue:=arrows.head()+tips.head()", importer, &diagnostic);
    try t.expectError(error.LanguageError, frontend.check("value:=1\nimport \"@uwni/plot\" as plot", importer, &diagnostic));
    try t.expectEqualStrings("cannot import '@uwni/plot': not declared in ../huak.zon", diagnostic.?.text());
    try expectAt(importer, .{ .line = 2, .column = 1 }, diagnostic.?);
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"tips\" }");
    try t.expectError(error.LanguageError, frontend.check("import \"@uwni/arrows\"", importer, &diagnostic));
    try t.expectEqualStrings("cannot import '@uwni/arrows': '../arrows' holds package 'tips', not 'arrows'", diagnostic.?.text());
    try expectAt(try fixture.path(a, "project/huak.zon"), Fixture.dependency, diagnostic.?);
    try t.expectEqual(error.PackageNameMismatch, diagnostic.?.cause.?.module_import);
}
