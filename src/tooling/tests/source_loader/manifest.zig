//! Unit and OOM tests for `huak.zon` manifests (local and registry-backed).
const std = @import("std");
const packages = @import("../../../language/ModuleGraph.zig").packages;
const source = @import("../../../language/source.zig");
const Manifest = @import("../../source_loader/Manifest.zig");
const Diagnostic = source.Diagnostic;

const sample_hash = "sha256-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

test "manifests carry names, registries, local and remote dependencies, and round-trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var failure: ?Diagnostic = null;
    const text =
        \\.{
        \\    .name = "plot",
        \\    .diagnostics = .{ .flatten_stop_precision = .@"error", .flatten_mesh_approximation = .off },
        \\    .registries = .{
        \\        .{ .name = "uwni", .url = "https://GitHub.com/uwni/huak-registry.git/" },
        \\    },
        \\    .dependencies = .{
        \\        .{ .name = "@uwni/arrows", .path = "../arrows" },
        \\        .{
        \\            .name = "@uwni/brushes",
        \\            .version = "0.2.0",
        \\            .url = "https://example.com/brushes-0.2.0.tar.gz",
        \\            .subpath = "packages/brushes",
        \\            .hash = "sha256-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        \\        },
        \\    },
        \\}
    ;
    const plot = try Manifest.parse(a, "/packages/plot/huak.zon", text, &failure);
    try std.testing.expectEqualStrings("plot", plot.fields.name.?);
    try std.testing.expectEqualStrings("https://github.com/uwni/huak-registry", plot.registryUrl("uwni").?);
    try std.testing.expectEqual(@as(?usize, 0), plot.dependency("@uwni/arrows"));
    try std.testing.expectEqual(@as(?usize, 1), plot.dependency("@uwni/brushes"));
    try std.testing.expect(plot.dependency("@uwni/plot") == null);
    const at = plot.dependencySpan(0, "path");
    try std.testing.expectEqualStrings("\"../arrows\"", text[at.start..at.end]);
    const id = plot.identity("@uwni/brushes");
    try std.testing.expectEqualStrings("https://github.com/uwni/huak-registry", id.registry.url);
    try std.testing.expectEqualStrings("brushes", id.registry.name);
    try std.testing.expectEqual(@as(?usize, 1), plot.dependencyByIdentity(id));

    // Round-trip serialization parses identically.
    var out: std.Io.Writer.Allocating = .init(a);
    try Manifest.write(plot.fields, &out.writer);
    const reparsed = try Manifest.parse(a, "/packages/plot/huak.zon", try a.dupeSentinel(u8, out.written(), 0), &failure);
    try std.testing.expectEqualStrings("plot", reparsed.fields.name.?);
    try std.testing.expectEqualDeep(plot.fields.diagnostics, reparsed.fields.diagnostics);
    try std.testing.expect(reparsed.fields.diagnostics.flatten_stop_precision == .@"error");
    try std.testing.expect(reparsed.fields.diagnostics.flatten_mesh_approximation == .off);
    try std.testing.expect(reparsed.fields.diagnostics.flatten_gradient_approximation == null);
    try std.testing.expectEqual(@as(usize, 1), reparsed.fields.registries.len);
    try std.testing.expectEqual(@as(usize, 2), reparsed.fields.dependencies.len);
    try std.testing.expectEqualStrings("packages/brushes", reparsed.fields.dependencies[1].subpath.?);

    const project = try Manifest.parse(a, "/project/huak.zon", ".{ .dependencies = .{} }", &failure);
    try std.testing.expect(project.fields.name == null and project.fields.dependencies.len == 0);
    try std.testing.expect(failure == null);
}

fn expectFailure(text: [:0]const u8, offset: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var failure: ?Diagnostic = null;
    try std.testing.expectError(error.InvalidManifest, Manifest.parse(arena.allocator(), "/project/huak.zon", text, &failure));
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
    try expectFailure(unknown, find(u8, unknown, "nmae").?, "unexpected field 'nmae'; supported: 'name', 'version', 'description', 'license', 'repository', 'registries', 'dependencies', 'diagnostics'");
    {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var failure: ?Diagnostic = null;
        try std.testing.expectError(error.InvalidManifest, Manifest.parse(arena.allocator(), "/project/huak.zon", unknown, &failure));
        try std.testing.expectEqualStrings("nmae", unknown[failure.?.span.start..failure.?.span.end]);
    }
    const kind = ".{ .name = .plot }";
    try expectFailure(kind, find(u8, kind, "plot").?, "expected optional string");
    const missing = ".{ .dependencies = .{\n    .{ .name = \"@uwni/arrows\" },\n} }";
    try expectFailure(missing, find(u8, missing, "{ .name").?, "dependency '@uwni/arrows' must specify .path or .version/.url/.hash");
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

    // Registry and remote dependency validation.
    const insecure_reg = ".{ .registries = .{ .{ .name = \"uwni\", .url = \"http://example.com/reg\" } } }";
    try expectFailure(insecure_reg, find(u8, insecure_reg, "\"http://").?, "registry 'uwni' URL must use https://");
    const dup_reg = ".{ .registries = .{ .{ .name = \"uwni\", .url = \"https://a.example/r\" }, .{ .name = \"uwni\", .url = \"https://b.example/r\" } } }";
    try expectFailure(dup_reg, std.mem.findLast(u8, dup_reg, "\"uwni\"").?, "registry 'uwni' is declared twice");
    const mixed = ".{ .dependencies = .{ .{ .name = \"@uwni/a\", .path = \"../a\", .version = \"1.0.0\" } } }";
    try expectFailure(mixed, find(u8, mixed, "{ .name").?, "dependency '@uwni/a' cannot combine .path with remote fields");
    const no_reg = ".{ .dependencies = .{ .{ .name = \"@uwni/a\", .version = \"1.0.0\", .url = \"https://example.com/a.tar.gz\", .hash = \"" ++ sample_hash ++ "\" } } }";
    try expectFailure(no_reg, find(u8, no_reg, "\"@uwni/a\"").?, "registry 'uwni' is not declared in .registries");
    const bad_hash = ".{ .registries = .{ .{ .name = \"uwni\", .url = \"https://example.com/r\" } }, .dependencies = .{ .{ .name = \"@uwni/a\", .version = \"1.0.0\", .url = \"https://example.com/a.tar.gz\", .hash = \"sha256-deadbeef\" } } }";
    try expectFailure(bad_hash, find(u8, bad_hash, "\"sha256-deadbeef\"").?, "dependency '@uwni/a' hash must be 'sha256-<64 lowercase hex>'");
    const bad_sub = ".{ .registries = .{ .{ .name = \"uwni\", .url = \"https://example.com/r\" } }, .dependencies = .{ .{ .name = \"@uwni/a\", .version = \"1.0.0\", .url = \"https://example.com/a.tar.gz\", .subpath = \"../escape\", .hash = \"" ++ sample_hash ++ "\" } } }";
    try expectFailure(bad_sub, find(u8, bad_sub, "\"../escape\"").?, "dependency '@uwni/a' has an invalid subpath");
}

fn manifestAllocationCase(allocator: std.mem.Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var failure: ?Diagnostic = null;
    const text = ".{ .name = \"plot\", .registries = .{ .{ .name = \"uwni\", .url = \"https://github.com/uwni/reg\" } }, .dependencies = .{ .{ .name = \"@uwni/arrows\", .path = \"../arrows\" } } }";
    const parsed = try Manifest.parse(arena.allocator(), "/packages/plot/huak.zon", text, &failure);
    try std.testing.expectEqualStrings("plot", parsed.fields.name.?);
}

test "manifest parsing releases every partial allocation on OOM" {
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), manifestAllocationCase, .{});
}
