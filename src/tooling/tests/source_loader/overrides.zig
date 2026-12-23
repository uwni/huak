//! Root-manifest overrides (relocation and diamond deduplication), phantom
//! dependency rejection, ManifestNotFound, and cross-file root import spans.
const std = @import("std");
const compiler = @import("../../../language/compiler.zig");
const Frontend = @import("../../Frontend.zig");
const t = std.testing;

fn write(dir: std.Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try dir.createDirPath(t.io, parent);
    try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = bytes });
}

test "root manifest overrides relocate packages and unify diamond copies without phantom deps" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;
    const base = try dir.realPathFileAlloc(t.io, ".", a);

    // Relocated vendor/plot whose own ../arrows is absent, overridden by app/huak.zon.
    try write(dir, "app/my_arrows/huak.zon", ".{ .name = \"arrows\" }\n");
    try write(dir, "app/my_arrows/arrows.huak", "export fn tip() -> int\n    return 9\nend\n");
    try write(dir, "app/vendor/plot/huak.zon", ".{ .name = \"plot\", .dependencies = .{ .{ .name = \"@uwni/arrows\", .path = \"../arrows\" } } }\n");
    try write(dir, "app/vendor/plot/plot.huak", "import \"@uwni/arrows\"\nexport fn size() -> int\n    return arrows.tip()\nend\n");
    try write(dir, "app/huak.zon",
        \\.{
        \\    .dependencies = .{
        \\        .{ .name = "@uwni/plot", .path = "vendor/plot" },
        \\        .{ .name = "@uwni/arrows", .path = "my_arrows" },
        \\    },
        \\}
    );

    const frontend: Frontend = .{ .allocator = t.allocator, .io = t.io };
    var diagnostic: ?compiler.Diagnostic = null;
    const main_path = try std.Io.Dir.path.join(a, &.{ base, "app/main.huak" });
    try frontend.check("import \"@uwni/plot\"\nx := plot.size()\n", main_path, &diagnostic);

    // Diamond local copies: mid points to leaf-b, app overrides @uwni/leaf to leaf-a;
    // both share one Unit so struct S crosses the boundary without type splitting.
    const leaf_src = "export struct S value: int end\nexport fn consume(s: S) -> int\n    return s.value\nend\n";
    try write(dir, "leaf-a/huak.zon", ".{ .name = \"leaf\" }\n");
    try write(dir, "leaf-a/leaf.huak", leaf_src);
    try write(dir, "leaf-b/huak.zon", ".{ .name = \"leaf\" }\n");
    try write(dir, "leaf-b/leaf.huak", leaf_src);
    try write(dir, "mid/huak.zon", ".{ .name = \"mid\", .dependencies = .{ .{ .name = \"@uwni/leaf\", .path = \"../leaf-b\" } } }\n");
    try write(dir, "mid/mid.huak", "import \"@uwni/leaf\"\nexport fn make() -> leaf.S\n    return leaf.S(value: 7)\nend\n");
    try write(dir, "app/huak.zon",
        \\.{
        \\    .dependencies = .{
        \\        .{ .name = "@uwni/plot", .path = "vendor/plot" },
        \\        .{ .name = "@uwni/arrows", .path = "my_arrows" },
        \\        .{ .name = "@uwni/mid", .path = "../mid" },
        \\        .{ .name = "@uwni/leaf", .path = "../leaf-a" },
        \\    },
        \\}
    );
    try frontend.check("import \"@uwni/mid\"\nimport \"@uwni/leaf\"\nx := leaf.consume(mid.make())\n", main_path, &diagnostic);

    // No phantom dependencies: removing @uwni/arrows from plot's own manifest still fails.
    try write(dir, "app/vendor/plot/huak.zon", ".{ .name = \"plot\" }\n");
    const root_src = "x := 1\nimport \"@uwni/plot\"\n";
    const import_start = std.mem.find(u8, root_src, "import").?;
    try t.expectError(error.LanguageError, frontend.check(root_src, main_path, &diagnostic));
    try t.expectEqual(error.PackageNotDeclared, diagnostic.?.cause.?.module_import);
    try t.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ base, "app/vendor/plot/plot.huak" }), diagnostic.?.fileName().?);
    try t.expectEqual(import_start, diagnostic.?.root_span.?.start);

    // A broken root override points at the root manifest's .path, not plot's manifest.
    try write(dir, "app/vendor/plot/huak.zon", ".{ .name = \"plot\", .dependencies = .{ .{ .name = \"@uwni/arrows\", .path = \"../../my_arrows\" } } }\n");
    try write(dir, "app/huak.zon",
        \\.{
        \\    .dependencies = .{
        \\        .{ .name = "@uwni/plot", .path = "vendor/plot" },
        \\        .{ .name = "@uwni/arrows", .path = "missing_arrows" },
        \\    },
        \\}
    );
    try t.expectError(error.LanguageError, frontend.check(root_src, main_path, &diagnostic));
    try t.expectEqual(error.PackageManifestNotFound, diagnostic.?.cause.?.module_import);
    try t.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ base, "app/huak.zon" }), diagnostic.?.fileName().?);
    try t.expect(std.mem.find(u8, diagnostic.?.text(), "missing_arrows") != null);
    try t.expectEqual(import_start, diagnostic.?.root_span.?.start);
}

test "missing manifest and imported semantic errors preserve locations and root import span" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;
    const base = try dir.realPathFileAlloc(t.io, ".", a);
    const frontend: Frontend = .{ .allocator = t.allocator, .io = t.io };
    var diagnostic: ?compiler.Diagnostic = null;

    // Isolated directory without any huak.zon above it reports ManifestNotFound.
    try dir.createDirPath(t.io, "loose");
    const loose = try std.Io.Dir.path.join(a, &.{ base, "loose/figure.huak" });
    try t.expectError(error.LanguageError, frontend.check("import \"@uwni/arrows\"\n", loose, &diagnostic));
    try t.expectEqual(error.ManifestNotFound, diagnostic.?.cause.?.module_import);
    try t.expectEqualStrings("cannot import '@uwni/arrows': no huak.zon in this file's directory or above", diagnostic.?.text());
    try t.expectEqualStrings(loose, diagnostic.?.fileName().?);

    // Semantic error inside an imported package keeps the root document's import span.
    try write(dir, "pkg/huak.zon", ".{ .name = \"pkg\" }\n");
    try write(dir, "pkg/pkg.huak", "export bad := unknown_symbol\n");
    try write(dir, "proj/huak.zon", ".{ .dependencies = .{ .{ .name = \"@uwni/pkg\", .path = \"../pkg\" } } }\n");
    const src = "y := 1\nimport \"@uwni/pkg\"\n";
    const at = std.mem.find(u8, src, "import").?;
    const proj_file = try std.Io.Dir.path.join(a, &.{ base, "proj/fig.huak" });
    try t.expectError(error.LanguageError, frontend.check(src, proj_file, &diagnostic));
    try t.expectEqualStrings(try std.Io.Dir.path.join(a, &.{ base, "pkg/pkg.huak" }), diagnostic.?.fileName().?);
    try t.expectEqual(at, diagnostic.?.root_span.?.start);
    try t.expectEqual(at + "import \"@uwni/pkg\"".len, diagnostic.?.root_span.?.end);
}

test "cross-package registry URL identity unifies --as aliases and isolates distinct registries" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;
    const base = try dir.realPathFileAlloc(t.io, ".", a);

    // Same registry URL mapped under `mine` in app and `uwni` in mid:
    // app's @mine/leaf overrides mid's @uwni/leaf so struct S stays unified.
    const leaf_src = "export struct S v: int end\nexport fn take(s: S) -> int\n    return s.v\nend\n";
    try write(dir, "leaf-a/huak.zon", ".{ .name = \"leaf\" }\n");
    try write(dir, "leaf-a/leaf.huak", leaf_src);
    try write(dir, "leaf-b/huak.zon", ".{ .name = \"leaf\" }\n");
    try write(dir, "leaf-b/leaf.huak", leaf_src);
    try write(dir, "mid/huak.zon",
        \\.{
        \\    .name = "mid",
        \\    .registries = .{ .{ .name = "uwni", .url = "https://github.com/uwni/reg" } },
        \\    .dependencies = .{ .{ .name = "@uwni/leaf", .path = "../leaf-b" } },
        \\}
    );
    try write(dir, "mid/mid.huak", "import \"@uwni/leaf\"\nexport fn make() -> leaf.S\n    return leaf.S(v: 3)\nend\n");
    try write(dir, "app/huak.zon",
        \\.{
        \\    .registries = .{ .{ .name = "mine", .url = "https://GitHub.com/uwni/reg.git/" } },
        \\    .dependencies = .{
        \\        .{ .name = "@mine/mid", .path = "../mid" },
        \\        .{ .name = "@mine/leaf", .path = "../leaf-a" },
        \\    },
        \\}
    );
    const frontend: Frontend = .{ .allocator = t.allocator, .io = t.io };
    var diagnostic: ?compiler.Diagnostic = null;
    const main_file = try std.Io.Dir.path.join(a, &.{ base, "app/main.huak" });
    try frontend.check("import \"@mine/mid\"\nimport \"@mine/leaf\"\nx := leaf.take(mid.make())\n", main_file, &diagnostic);

    // Different registry URLs sharing the same short name `uwni` must NOT collide:
    // app's @uwni/leaf (other registry, different API) must NOT hijack mid's @uwni/leaf.
    try write(dir, "other-leaf/huak.zon", ".{ .name = \"leaf\" }\n");
    try write(dir, "other-leaf/leaf.huak", "export unrelated := 1\n");
    try write(dir, "app/huak.zon",
        \\.{
        \\    .registries = .{
        \\        .{ .name = "uwni", .url = "https://github.com/other/reg" },
        \\        .{ .name = "orig", .url = "https://github.com/uwni/reg" },
        \\    },
        \\    .dependencies = .{
        \\        .{ .name = "@orig/mid", .path = "../mid" },
        \\        .{ .name = "@uwni/leaf", .path = "../other-leaf" },
        \\    },
        \\}
    );
    try frontend.check("import \"@orig/mid\"\nimport \"@uwni/leaf\"\nx := mid.make().v + leaf.unrelated\n", main_file, &diagnostic);
}
