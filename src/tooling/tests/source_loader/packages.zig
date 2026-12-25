//! Packages resolved against real directories: the nearest manifest, the
//! package's own name, one identity per entry file, observed manifests, and
//! each failure reported where it is written.
const std = @import("std");
const SourceLoader = @import("../../SourceLoader.zig");
const Frontend = @import("../../Frontend.zig");
const compiler = @import("../../../language/compiler.zig");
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

/// Look `path` up in a fresh loader expecting `expected` with `message`.
fn lookupFails(importer: []const u8, path: []const u8, expected: anyerror, message: []const u8) !compiler.Diagnostic {
    var loader: SourceLoader = .{ .io = t.io, .allocator = t.allocator };
    defer loader.deinit();
    var failure: ?compiler.Diagnostic = null;
    try t.expectError(expected, SourceLoader.package(&loader, t.allocator, importer, path, &failure));
    try t.expectEqualStrings(message, failure.?.text());
    return failure.?;
}

fn expectAt(file: []const u8, at: compiler.Diagnostic.Position, failure: compiler.Diagnostic) !void {
    try t.expectEqualStrings(file, failure.fileName().?);
    try t.expectEqual(at, failure.position(""));
}

test "package imports resolve through the nearest manifest to one entry identity and cache manifests" {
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
    // A second lookup in the same compilation reuses cached manifests even if
    // the file on disk is overwritten mid-build.
    const seen_before = recorder.paths.items.len;
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"mutated\" }");
    const again = try SourceLoader.package(&loader, t.allocator, importer, "@uwni/arrows", &failure);
    try t.expectEqual(package.name.ptr, again.name.ptr);
    try t.expect(recorder.paths.items.len == seen_before + 2 or recorder.paths.items.len == seen_before + 3);
}

test "lookup failures are reported at the import, the dependency or the manifest at fault" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.temporary.cleanup();
    const importer = try fixture.path(a, "project/figures/figure.huak");
    const project = try fixture.path(a, "project/huak.zon");
    // An undeclared package is the import's fault; the reason names the manifest read.
    const undeclared = try lookupFails(importer, "@uwni/plot", error.PackageNotDeclared, "not declared in ../huak.zon");
    try t.expect(undeclared.fileName() == null);
    _ = try lookupFails(importer, "@other/arrows", error.PackageNotDeclared, "not declared in ../huak.zon");
    // What the dependency's path leads to is reported at that path.
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"tips\" }");
    try expectAt(project, Fixture.dependency, try lookupFails(importer, "@uwni/arrows", error.PackageNameMismatch, "'../arrows' holds package 'tips', not 'arrows'"));
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{}");
    try expectAt(project, Fixture.dependency, try lookupFails(importer, "@uwni/arrows", error.PackageNameMismatch, "the huak.zon in '../arrows' has no .name; expected 'arrows'"));
    try fixture.temporary.dir.deleteFile(t.io, "arrows/huak.zon");
    try expectAt(project, Fixture.dependency, try lookupFails(importer, "@uwni/arrows", error.PackageManifestNotFound, "no huak.zon in '../arrows'"));
    try fixture.temporary.dir.createDirPath(t.io, "arrows/huak.zon");
    try expectAt(project, Fixture.dependency, try lookupFails(importer, "@uwni/arrows", error.IsDir, "cannot read huak.zon in '../arrows': IsDir"));
    try fixture.temporary.dir.deleteDir(t.io, "arrows/huak.zon");
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"arrows\" }");
    try fixture.temporary.dir.deleteFile(t.io, "arrows/arrows.huak");
    try expectAt(project, Fixture.dependency, try lookupFails(importer, "@uwni/arrows", error.FileNotFound, "no arrows.huak in '../arrows'"));
    try fixture.temporary.dir.createDirPath(t.io, "arrows/arrows.huak");
    try expectAt(project, Fixture.dependency, try lookupFails(importer, "@uwni/arrows", error.IsDir, "cannot read arrows.huak in '../arrows': IsDir"));
    try fixture.temporary.dir.deleteDir(t.io, "arrows/arrows.huak");
    // A malformed manifest is reported in itself, the package's as well as the project's.
    try write(fixture.temporary.dir, "arrows/huak.zon", ".{ .name = \"arrows\", .unknown = \"1.0.0\" }");
    try expectAt(try fixture.path(a, "arrows/huak.zon"), .{ .line = 1, .column = 23 }, try lookupFails(importer, "@uwni/arrows", error.InvalidManifest, "unexpected field 'unknown'; supported: 'name', 'version', 'description', 'license', 'repository', 'registries', 'dependencies', 'diagnostics'"));
    try write(fixture.temporary.dir, "project/huak.zon", ".{ .dependencies = .{ .{ .name = \"@uwni/arrows\" } } }");
    try expectAt(project, .{ .line = 1, .column = 24 }, try lookupFails(importer, "@uwni/arrows", error.InvalidManifest, "dependency '@uwni/arrows' must specify .path or .version/.url/.hash"));
    // A nearer manifest replaces the project's, even when it declares nothing.
    try write(fixture.temporary.dir, "project/figures/huak.zon", ".{}");
    _ = try lookupFails(importer, "@uwni/arrows", error.PackageNotDeclared, "not declared in huak.zon");
}

test "relative unsaved paths, symlinked dependency paths, transitive diamonds, overlays and long paths work" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fixture = try Fixture.init(a);
    defer fixture.temporary.cleanup();
    // canonicalPath anchors unsaved relative paths to cwd so stdin formatting finds huak.zon.
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(t.io, ".", a);
    const unsaved = try SourceLoader.canonicalPath(t.io, a, "unsaved-audit-probe.huak");
    try t.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ cwd, "unsaved-audit-probe.huak" }), unsaved);
    const nested_unsaved = try SourceLoader.canonicalPath(t.io, a, "missing_dir/unsaved.huak");
    try t.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ cwd, "missing_dir/unsaved.huak" }), nested_unsaved);
    // Symlink followed by `..` resolves like the filesystem, not lexically.
    try fixture.temporary.dir.createDirPath(t.io, "external/realpkg/sub");
    try write(fixture.temporary.dir, "external/linked/huak.zon", ".{ .name = \"linked\" }");
    try write(fixture.temporary.dir, "external/linked/linked.huak", "export value:=9");
    try fixture.temporary.dir.symLink(t.io, "../external/realpkg/sub", "project/link", .{});
    try write(fixture.temporary.dir, "project/huak.zon",
        \\.{ .dependencies = .{
        \\    .{ .name = "@uwni/arrows", .path = "../arrows" },
        \\    .{ .name = "@uwni/linked", .path = "link/../../linked" },
        \\    .{ .name = "@uwni/bridge", .path = "../bridge" },
        \\} }
    );
    try write(fixture.temporary.dir, "bridge/huak.zon", ".{ .name = \"bridge\", .dependencies = .{ .{ .name = \"@uwni/arrows\", .path = \"../arrows\" } } }");
    try write(fixture.temporary.dir, "bridge/bridge.huak", "import \"@uwni/arrows\"\nexport fn twice()->int return arrows.head()*2 end");
    const frontend: Frontend = .{ .allocator = t.allocator, .io = t.io };
    var diagnostic: ?compiler.Diagnostic = null;
    const importer = try fixture.path(a, "project/figures/figure.huak");
    try frontend.check("import \"@uwni/linked\"\nimport \"@uwni/bridge\"\nimport \"@uwni/arrows\"\nx:=linked.value+bridge.twice()+arrows.head()", importer, &diagnostic);
    // Long paths truncate cleanly instead of collapsing to the capacity fallback.
    var long_path: [360]u8 = undefined;
    for (&long_path, 0..) |*ch, i| ch.* = if (i % 31 == 30) '/' else 'a';
    try write(fixture.temporary.dir, "project/huak.zon", try a.print(".{{ .dependencies = .{{ .{{ .name = \"@uwni/arrows\", .path = \"{s}\" }} }} }}", .{&long_path}));
    try t.expectError(error.LanguageError, frontend.check("import \"@uwni/arrows\"", importer, &diagnostic));
    try t.expect(std.mem.startsWith(u8, diagnostic.?.text(), "cannot import '@uwni/arrows': no huak.zon in '..."));
    try t.expectEqualStrings(try fixture.path(a, "project/huak.zon"), diagnostic.?.fileName().?);
    // An overlay can supply an unsaved huak.zon without touching disk.
    const Overlay = struct {
        manifest_path: []const u8,
        fn resolve(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, p: []const u8) !compiler.ResolvedSource {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, p, self.manifest_path))
                return .{ .name = self.manifest_path, .source = ".{ .dependencies = .{ .{ .name = \"@uwni/arrows\", .path = \"../arrows\" } } }" };
            return error.FileNotFound;
        }
    };
    var overlay: Overlay = .{ .manifest_path = try fixture.path(a, "project/huak.zon") };
    const overlaid: Frontend = .{ .allocator = t.allocator, .io = t.io, .overlay = .{ .ptr = &overlay, .vtable = &.{ .resolve = Overlay.resolve } } };
    try overlaid.check("import \"@uwni/arrows\"\nx:=arrows.head()", importer, &diagnostic);
}

test "package resolution releases every partial allocation on OOM" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var fixture = try Fixture.init(arena.allocator());
    defer fixture.temporary.cleanup();
    const importer = try fixture.path(arena.allocator(), "project/figures/figure.huak");
    const Case = struct {
        fn run(allocator: std.mem.Allocator, file: []const u8) !void {
            var loader: SourceLoader = .{ .io = t.io, .allocator = allocator };
            defer loader.deinit();
            var failure: ?compiler.Diagnostic = null;
            const resolved = try SourceLoader.package(&loader, allocator, file, "@uwni/arrows", &failure);
            try t.expect(resolved.source.len > 0);
        }
    };
    var stable = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    try t.checkAllAllocationFailures(stable.allocator(), Case.run, .{importer});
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
