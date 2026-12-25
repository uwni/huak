//! Tests for registry URLs, deterministic directory hashing, SemVer selection,
//! safe `.tar.gz` extraction, and end-to-end `add`/`fetch` workflows.
const std = @import("std");
const compiler = @import("../../language/compiler.zig");
const Frontend = @import("../Frontend.zig");
const RegistryEntry = @import("../packages/RegistryEntry.zig");
const archive = @import("../packages/archive.zig");
const hash_util = @import("../packages/hash.zig");
const ops = @import("../packages/operations.zig");
const paths = @import("../packages/paths.zig");
const urls = @import("../packages/urls.zig");
const t = std.testing;

fn write(dir: std.Io.Dir, sub_path: []const u8, bytes: []const u8) !void {
    if (std.Io.Dir.path.dirname(sub_path)) |parent| try dir.createDirPath(t.io, parent);
    try dir.writeFile(t.io, .{ .sub_path = sub_path, .data = bytes });
}

fn hashDir(dir: std.Io.Dir, allocator: std.mem.Allocator, sub_path: []const u8) !hash_util.Formatted {
    var sub = try dir.openDir(t.io, sub_path, .{ .iterate = true });
    defer sub.close(t.io);
    return hash_util.directoryChecked(t.io, allocator, sub, null, null);
}

const TarFile = struct {
    path: []const u8,
    bytes: []const u8 = "",
    mode: u32 = 0o644,
    link_target: ?[]const u8 = null,
};

fn buildTarGz(allocator: std.mem.Allocator, files: []const TarFile) ![]u8 {
    var tar_buf: std.Io.Writer.Allocating = .init(allocator);
    defer tar_buf.deinit();
    var tw: std.tar.Writer = .{ .underlying_writer = &tar_buf.writer };
    for (files) |entry| {
        if (entry.link_target) |target| {
            try tw.writeLink(entry.path, target, .{});
        } else {
            try tw.writeFileBytes(entry.path, entry.bytes, .{ .mode = entry.mode });
        }
    }
    try tw.finishPedantically();

    var gz_buf = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    errdefer gz_buf.deinit();
    const flate_buf = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(flate_buf);
    var comp = try std.compress.flate.Compress.init(&gz_buf.writer, flate_buf, .gzip, .fastest);
    try comp.writer.writeAll(tar_buf.written());
    try comp.finish();
    return gz_buf.toOwnedSlice();
}

test "registry URL normalization, short names, entry URLs, and subpaths" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try t.expectEqualStrings("https://github.com/uwni/huak-registry", try urls.normalizeRegistryUrl(a, "https://GitHub.com/uwni/huak-registry.git/"));
    try t.expectEqualStrings("https://example.com:8443/org/reg", try urls.normalizeRegistryUrl(a, "https://EXAMPLE.COM:8443/org/reg/"));
    try t.expectEqualStrings("uwni", try urls.defaultShortName(a, "https://github.com/UWNI/huak-registry"));
    try t.expectEqualStrings("uwni", try urls.defaultShortName(a, "file:///tmp/regs/uwni"));
    try t.expectError(error.CannotDeriveShortName, urls.defaultShortName(a, "https://example.com/"));
    try t.expectError(error.InsecureUrl, urls.classifyUrl("http://example.com/pkg.tar.gz"));
    try t.expectEqual(urls.Scheme.http_loopback, try urls.classifyUrl("http://127.0.0.1:8080/pkg.tar.gz"));
    try t.expectEqual(urls.Scheme.file, try urls.classifyUrl("file:///tmp/pkg.tar.gz"));

    try t.expectEqualStrings(
        "https://raw.githubusercontent.com/uwni/huak-registry/HEAD/packages/arrows.zon",
        try urls.entryUrl(a, "https://github.com/uwni/huak-registry", "arrows"),
    );
    try t.expectEqualStrings(
        "https://packages.example.com/uwni/packages/plot.zon",
        try urls.entryUrl(a, "https://packages.example.com/uwni", "plot"),
    );

    try t.expect(urls.validSubpath("packages/arrows"));
    try t.expect(!urls.validSubpath(""));
    try t.expect(!urls.validSubpath("/packages/arrows"));
    try t.expect(!urls.validSubpath("packages/arrows/"));
    try t.expect(!urls.validSubpath("packages/../arrows"));
    try t.expect(!urls.validSubpath("packages//arrows"));
}

test "directory hashing is deterministic and sensitive to content and permissions" {
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;

    try write(dir, "one/huak.zon", ".{ .name = \"box\" }\n");
    try write(dir, "one/box.huak", "export x := 1\n");
    try write(dir, "one/sub/helper.huak", "export y := 2\n");
    // Write in opposite order into a second directory.
    try write(dir, "two/sub/helper.huak", "export y := 2\n");
    try write(dir, "two/box.huak", "export x := 1\n");
    try write(dir, "two/huak.zon", ".{ .name = \"box\" }\n");

    var d1 = try dir.openDir(t.io, "one", .{ .iterate = true });
    defer d1.close(t.io);
    var d2 = try dir.openDir(t.io, "two", .{ .iterate = true });
    defer d2.close(t.io);
    const h1 = try hash_util.directoryChecked(t.io, t.allocator, d1, null, null);
    const h2 = try hash_util.directoryChecked(t.io, t.allocator, d2, null, null);
    try t.expect(hash_util.isValid(&h1));
    try t.expectEqualStrings(&h1, &h2);

    // Modifying content changes the hash.
    try write(dir, "two/box.huak", "export x := 2\n");
    const h3 = try hash_util.directoryChecked(t.io, t.allocator, d2, null, null);
    try t.expect(!std.mem.eql(u8, &h1, &h3));

    // Restoring content recovers h1; toggling executable permission changes the hash.
    try write(dir, "two/box.huak", "export x := 1\n");
    const h4 = try hash_util.directoryChecked(t.io, t.allocator, d2, null, null);
    try t.expectEqualStrings(&h1, &h4);
    if (std.Io.File.Permissions.has_executable_bit) {
        var file = try d2.openFile(t.io, "box.huak", .{});
        defer file.close(t.io);
        try file.setPermissions(t.io, .fromMode(0o755));
        const h5 = try hash_util.directoryChecked(t.io, t.allocator, d2, null, null);
        try t.expect(!std.mem.eql(u8, &h1, &h5));
    }
}

test "RegistryEntry parses SemVer versions and prefers highest stable" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = "sha256-0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const text =
        \\.{
        \\    .name = "arrows",
        \\    .versions = .{
        \\        .{ .version = "0.1.0", .url = "https://example.com/a-0.1.0.tar.gz", .hash = "
    ++ h ++
        \\" },
        \\        .{ .version = "0.2.0-rc.1", .url = "https://example.com/a-0.2.0-rc1.tar.gz", .hash = "
    ++ h ++
        \\" },
        \\        .{ .version = "0.1.5", .url = "https://example.com/a-0.1.5.tar.gz", .subpath = "packages/arrows", .hash = "
    ++ h ++
        \\" },
        \\    },
        \\}
    ;
    var detail: ?[]const u8 = null;
    const entry = try RegistryEntry.parse(a, "arrows", text, &detail);
    try t.expectEqualStrings("0.1.5", (try entry.select(null)).version);
    try t.expectEqualStrings("0.2.0-rc.1", (try entry.select("0.2.0-rc.1")).version);
    try t.expectError(error.VersionNotFound, entry.select("9.9.9"));
    try t.expectError(error.InvalidRegistryEntry, RegistryEntry.parse(a, "plot", text, &detail));
}

test "archive unpacking supports wrapped monorepos and rejects unsafe or tampered archives" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;
    const base = try dir.realPathFileAlloc(t.io, ".", a);
    const cache_dir = try std.Io.Dir.path.join(a, &.{ base, "cache" });

    // Compute ground-truth hash for the package files.
    try write(dir, "ref/huak.zon", ".{ .name = \"arrows\" }\n");
    try write(dir, "ref/arrows.huak", "export fn head() -> int\n    return 5\nend\n");
    var ref_dir = try dir.openDir(t.io, "ref", .{ .iterate = true });
    defer ref_dir.close(t.io);
    const expected_hash = try hash_util.directoryChecked(t.io, a, ref_dir, null, null);

    // GitHub-style wrapped monorepo tarball with subpath `packages/arrows`.
    const monorepo = try buildTarGz(a, &.{
        .{ .path = "huak-v0.1.0/README.md", .bytes = "root" },
        .{ .path = "huak-v0.1.0/packages/arrows/huak.zon", .bytes = ".{ .name = \"arrows\" }\n" },
        .{ .path = "huak-v0.1.0/packages/arrows/arrows.huak", .bytes = "export fn head() -> int\n    return 5\nend\n" },
    });
    var detail: ?[]const u8 = null;
    try archive.unpackAndCache(t.io, a, monorepo, .{
        .expected_name = "arrows",
        .expected_hash = &expected_hash,
        .subpath = "packages/arrows",
        .cache_dir = cache_dir,
    }, &detail);
    const cached_entry = try std.Io.Dir.path.join(a, &.{ cache_dir, "packages", &expected_hash, "arrows.huak" });
    try std.Io.Dir.cwd().access(t.io, cached_entry, .{});

    // Flat monorepo tarball (no wrapper dir; `packages/` is the sole top-level directory).
    const cache_flat = try std.Io.Dir.path.join(a, &.{ base, "cache_flat" });
    const flat_mono = try buildTarGz(a, &.{
        .{ .path = "packages/arrows/huak.zon", .bytes = ".{ .name = \"arrows\" }\n" },
        .{ .path = "packages/arrows/arrows.huak", .bytes = "export fn head() -> int\n    return 5\nend\n" },
    });
    try archive.unpackAndCache(t.io, a, flat_mono, .{
        .expected_name = "arrows",
        .expected_hash = &expected_hash,
        .subpath = "packages/arrows",
        .cache_dir = cache_flat,
    }, &detail);
    try std.Io.Dir.cwd().access(t.io, try std.Io.Dir.path.join(a, &.{ cache_flat, "packages", &expected_hash, "arrows.huak" }), .{});

    // Incomplete cache directory (no huak.zon) does not count as cached and is replaced.
    const cache_incomplete = try std.Io.Dir.path.join(a, &.{ base, "cache_incomplete" });
    try write(dir, try a.print("cache_incomplete/packages/{s}/stale.txt", .{&expected_hash}), "leftover");
    try t.expect(!try paths.isCached(t.io, a, cache_incomplete, &expected_hash));
    try archive.unpackAndCache(t.io, a, flat_mono, .{
        .expected_name = "arrows",
        .expected_hash = &expected_hash,
        .subpath = "packages/arrows",
        .cache_dir = cache_incomplete,
    }, &detail);
    try t.expect(try paths.isCached(t.io, a, cache_incomplete, &expected_hash));
    try std.Io.Dir.cwd().access(t.io, try std.Io.Dir.path.join(a, &.{ cache_incomplete, "packages", &expected_hash, "arrows.huak" }), .{});

    // Hash mismatch leaves cache clean and reports both hashes.
    const wrong_hash = "sha256-ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
    try t.expectError(error.HashMismatch, archive.unpackAndCache(t.io, a, monorepo, .{
        .expected_name = "arrows",
        .expected_hash = wrong_hash,
        .subpath = "packages/arrows",
        .cache_dir = cache_dir,
    }, &detail));
    try t.expect(std.mem.find(u8, detail.?, &expected_hash) != null);

    // Zip-slip path traversal and escaping symlinks are rejected.
    const zip_slip = try buildTarGz(a, &.{
        .{ .path = "../evil.huak", .bytes = "x := 1\n" },
    });
    try t.expectError(error.UnsafeArchivePath, archive.unpackAndCache(t.io, a, zip_slip, .{
        .expected_name = "arrows",
        .expected_hash = wrong_hash,
        .cache_dir = cache_dir,
    }, &detail));

    const bad_link = try buildTarGz(a, &.{
        .{ .path = "pkg/huak.zon", .bytes = ".{ .name = \"arrows\" }\n" },
        .{ .path = "pkg/escape", .link_target = "../../secret" },
    });
    try t.expectError(error.UnsafeArchivePath, archive.unpackAndCache(t.io, a, bad_link, .{
        .expected_name = "arrows",
        .expected_hash = wrong_hash,
        .cache_dir = cache_dir,
    }, &detail));
}

test "end-to-end add, transitive fetch, conflict --as, cold cache, and --global manifest" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    const dir = temporary.dir;
    const base = try dir.realPathFileAlloc(t.io, ".", a);

    // Prepare two registries: `regs/uwni` (hosting arrows & plot->arrows) and `regs/other/uwni` (name conflict).
    try write(dir, "src_arrows/huak.zon", ".{ .name = \"arrows\" }\n");
    try write(dir, "src_arrows/arrows.huak", "export fn tip() -> int\n    return 11\nend\n");
    const arrows_hash = try hashDir(dir, a, "src_arrows");
    const arrows_tgz = try buildTarGz(a, &.{
        .{ .path = "arrows-0.1.0/huak.zon", .bytes = ".{ .name = \"arrows\" }\n" },
        .{ .path = "arrows-0.1.0/arrows.huak", .bytes = "export fn tip() -> int\n    return 11\nend\n" },
    });
    try write(dir, "tarballs/arrows-0.1.0.tar.gz", arrows_tgz);
    const arrows_url = try a.print("file://{s}/tarballs/arrows-0.1.0.tar.gz", .{base});
    const reg_uwni = try a.print("file://{s}/regs/uwni", .{base});

    // Plot depends remotely on @uwni/arrows.
    const plot_zon = try a.print(
        \\.{{
        \\    .name = "plot",
        \\    .registries = .{{ .{{ .name = "uwni", .url = "{s}" }} }},
        \\    .dependencies = .{{
        \\        .{{ .name = "@uwni/arrows", .version = "0.1.0", .url = "{s}", .hash = "{s}" }},
        \\    }},
        \\}}
        \\
    , .{ reg_uwni, arrows_url, &arrows_hash });
    const plot_huak = "import \"@uwni/arrows\"\nexport fn size() -> int\n    return arrows.tip() + 1\nend\n";
    try write(dir, "src_plot/huak.zon", plot_zon);
    try write(dir, "src_plot/plot.huak", plot_huak);
    const plot_hash = try hashDir(dir, a, "src_plot");
    const plot_tgz = try buildTarGz(a, &.{
        .{ .path = "plot-0.2.0/huak.zon", .bytes = plot_zon },
        .{ .path = "plot-0.2.0/plot.huak", .bytes = plot_huak },
    });
    try write(dir, "tarballs/plot-0.2.0.tar.gz", plot_tgz);
    const plot_url = try a.print("file://{s}/tarballs/plot-0.2.0.tar.gz", .{base});

    try write(dir, "regs/uwni/packages/arrows.zon", try a.print(
        \\.{{ .name = "arrows", .versions = .{{ .{{ .version = "0.1.0", .url = "{s}", .hash = "{s}" }} }} }}
    , .{ arrows_url, &arrows_hash }));
    try write(dir, "regs/uwni/packages/plot.zon", try a.print(
        \\.{{ .name = "plot", .versions = .{{ .{{ .version = "0.2.0", .url = "{s}", .hash = "{s}" }} }} }}
    , .{ plot_url, &plot_hash }));

    // Conflicting registry with same derived short name `uwni`.
    try write(dir, "src_extra/huak.zon", ".{ .name = \"extra\" }\n");
    try write(dir, "src_extra/extra.huak", "export val := 99\n");
    const extra_hash = try hashDir(dir, a, "src_extra");
    try write(dir, "tarballs/extra-1.0.0.tar.gz", try buildTarGz(a, &.{
        .{ .path = "huak.zon", .bytes = ".{ .name = \"extra\" }\n" },
        .{ .path = "extra.huak", .bytes = "export val := 99\n" },
    }));
    const reg_other = try a.print("file://{s}/regs/other/uwni", .{base});
    try write(dir, "regs/other/uwni/packages/extra.zon", try a.print(
        \\.{{ .name = "extra", .versions = .{{ .{{ .version = "1.0.0", .url = "file://{s}/tarballs/extra-1.0.0.tar.gz", .hash = "{s}" }} }} }}
    , .{ base, &extra_hash }));

    const cache_dir = try std.Io.Dir.path.join(a, &.{ base, "cache" });
    const global_manifest = try std.Io.Dir.path.join(a, &.{ base, "config/huak.zon" });
    const pkg_paths: paths.PackagePaths = .{ .cache_dir = cache_dir, .global_manifest = global_manifest };
    const project_dir = try std.Io.Dir.path.join(a, &.{ base, "project" });
    try dir.createDirPath(t.io, "project");

    // 1. Add plot: automatically fetches transitive @uwni/arrows into cache too.
    var detail: ?[]const u8 = null;
    const added = try ops.add(t.io, a, null, pkg_paths, .{
        .registry_url = reg_uwni,
        .package_spec = "plot",
        .cwd = project_dir,
    }, &detail);
    try t.expectEqualStrings("@uwni/plot", added.import_path);
    try t.expectEqualStrings("0.2.0", added.version);

    const frontend: Frontend = .{ .allocator = t.allocator, .io = t.io, .package_paths = pkg_paths };
    var diagnostic: ?compiler.Diagnostic = null;
    const main_file = try std.Io.Dir.path.join(a, &.{ project_dir, "main.huak" });
    try frontend.check("import \"@uwni/plot\"\nx := plot.size()\n", main_file, &diagnostic);

    // 2. Conflicting short name fails with existing URL & --as hint, then succeeds with --as.
    try t.expectError(error.RegistryConflict, ops.add(t.io, a, null, pkg_paths, .{
        .registry_url = reg_other,
        .package_spec = "extra",
        .cwd = project_dir,
    }, &detail));
    try t.expect(std.mem.find(u8, detail.?, reg_uwni) != null);
    try t.expect(std.mem.find(u8, detail.?, "--as") != null);

    const aliased = try ops.add(t.io, a, null, pkg_paths, .{
        .registry_url = reg_other,
        .package_spec = "extra",
        .alias = "alt",
        .cwd = project_dir,
    }, &detail);
    try t.expectEqualStrings("@alt/extra", aliased.import_path);
    try frontend.check("import \"@uwni/plot\"\nimport \"@alt/extra\"\nx := plot.size() + extra.val\n", main_file, &diagnostic);

    // 3. Cold cache: removing cache triggers PackageNotCached; `fetch` restores both plot and transitive arrows.
    try std.Io.Dir.cwd().deleteTree(t.io, cache_dir);
    try t.expectError(error.LanguageError, frontend.check("import \"@uwni/plot\"\n", main_file, &diagnostic));
    try t.expectEqual(error.PackageNotCached, diagnostic.?.cause.?.module_import);
    try t.expect(std.mem.find(u8, diagnostic.?.text(), "huak fetch") != null);

    const fetched = try ops.fetch(t.io, a, null, pkg_paths, .{ .cwd = project_dir }, &detail);
    try t.expectEqual(@as(usize, 3), fetched.downloaded);
    try frontend.check("import \"@uwni/plot\"\nimport \"@alt/extra\"\nx := plot.size() + extra.val\n", main_file, &diagnostic);

    // 4. --global manifest resolves packages for scripts without a project huak.zon.
    _ = try ops.add(t.io, a, null, pkg_paths, .{
        .registry_url = reg_uwni,
        .package_spec = "arrows@0.1.0",
        .global = true,
    }, &detail);
    try dir.createDirPath(t.io, "loose");
    const loose_file = try std.Io.Dir.path.join(a, &.{ base, "loose/sketch.huak" });
    try frontend.check("import \"@uwni/arrows\"\nx := arrows.tip()\n", loose_file, &diagnostic);
}
