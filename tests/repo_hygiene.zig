//! Repository hygiene contracts: code excluding comments stays within the 20,000-byte
//! token budget enforced by `.githooks/pre-commit`, disallowed scripting files
//! stay absent, READMEs match C ABI versions, tests/benchmarks stay decoupled
//! from application entrypoints, and legacy C-import APIs stay absent.
const std = @import("std");
const t = std.testing;

const budget = @import("repo_hygiene/source_size.zig");

const source_roots = [_][]const u8{
    ".github",
    ".githooks",
    "src",
    "cli",
    "apps",
    "build",
    "tests",
    "stdlib",
    "packages",
    "libtypst/src",
    "libtypst/tests",
    "bench",
    "editors",
    "examples",
};

pub const zig_roots = [_][]const u8{
    "src",
    "cli",
    "apps",
    "build",
    "tests",
    "bench",
    "examples",
    "stdlib",
    "packages",
};

const banned_script_extensions = [_][]const u8{
    ".py", ".pyw", ".pl",  ".pm",  ".awk", ".rb",  ".php", ".lua",
    ".ts", ".mts", ".cts", ".mjs", ".cjs", ".jsx", ".tsx",
};

const allowed_js_prefixes = [_][]const u8{
    "editors/vscode/src/",
    "editors/vscode/media/",
    "apps/playground/site/",
};

pub fn skippedDirectory(name: []const u8) bool {
    return std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
        std.mem.eql(u8, name, "zig-pkg") or
        std.mem.eql(u8, name, ".git") or
        std.mem.eql(u8, name, "node_modules") or
        std.mem.eql(u8, name, "dist") or
        std.mem.eql(u8, name, "docs") or
        std.mem.eql(u8, name, ".test-data");
}

fn endsWithIgnoreCase(path: []const u8, suffix: []const u8) bool {
    if (path.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(path[path.len - suffix.len ..], suffix);
}

fn isAllowedJs(path: []const u8) bool {
    for (allowed_js_prefixes) |prefix| {
        if (std.ascii.startsWithIgnoreCase(path, prefix)) return true;
    }
    return false;
}

/// Matches the script/source ban in `.githooks/pre-commit`.
fn disallowedScript(path: []const u8) bool {
    for (banned_script_extensions) |ext| {
        if (endsWithIgnoreCase(path, ext)) return true;
    }
    if (endsWithIgnoreCase(path, ".js") and !isAllowedJs(path)) return true;
    return false;
}

const local_artifact_extensions = [_][]const u8{ ".vsix", ".log" };

const ignored_extensions = [_][]const u8{
    ".md", ".lock", ".svg", ".png", ".jpg", ".jpeg", ".otf", ".ttf", ".pdf", ".csv",
};

const ignored_path_patterns = [_][]const u8{
    "package-lock.json | */package-lock.json",
    "bench/*/results/*.json",
    "tests/fixtures/*.json",
    "libtypst/include/libtypst.h",
    "licenses/* | */licenses/*",
};

/// Matches `read_as_source` in `.githooks/pre-commit`, plus untracked local
/// `.vsix`/`.log` artifacts (which the hook bans from being staged).
fn readAsSource(path: []const u8) bool {
    for (ignored_extensions) |ext| {
        if (endsWithIgnoreCase(path, ext)) return false;
    }
    for (local_artifact_extensions) |ext| {
        if (endsWithIgnoreCase(path, ext)) return false;
    }
    if (std.ascii.eqlIgnoreCase(path, "package-lock.json") or endsWithIgnoreCase(path, "/package-lock.json")) return false;
    if (endsWithIgnoreCase(path, ".json")) {
        if (std.ascii.startsWithIgnoreCase(path, "tests/fixtures/")) return false;
        if (std.ascii.startsWithIgnoreCase(path, "bench/") and std.mem.find(u8, path, "/results/") != null) return false;
    }
    if (std.ascii.eqlIgnoreCase(path, "libtypst/include/libtypst.h")) return false;
    if (std.ascii.startsWithIgnoreCase(path, "licenses/") or std.mem.find(u8, path, "/licenses/") != null) return false;
    const base = std.Io.Dir.path.basename(path);
    if (std.ascii.eqlIgnoreCase(base, "license") or
        std.ascii.startsWithIgnoreCase(base, "license.") or
        std.ascii.startsWithIgnoreCase(base, "license_")) return false;
    return true;
}

fn checkFile(dir: std.Io.Dir, name: []const u8, full_path: []const u8, failures: *usize) !void {
    if (disallowedScript(full_path)) {
        std.debug.print("disallowed script file: {s}\n", .{full_path});
        failures.* += 1;
        return;
    }
    if (!readAsSource(full_path)) return;
    const stat = try dir.statFile(t.io, name, .{});
    if (stat.size <= budget.limit) return;
    const code = try dir.readFileAllocOptions(t.io, name, t.allocator, .unlimited, .of(u8), 0);
    defer t.allocator.free(code);
    const size = budget.count(full_path, code);
    if (size > budget.limit) {
        std.debug.print("oversize source file: {s} ({d} code bytes > {d}, {d} total)\n", .{ full_path, size, budget.limit, stat.size });
        failures.* += 1;
    }
}

fn checkDirectory(allocator: std.mem.Allocator, dir: std.Io.Dir, prefix: []const u8, failures: *usize) !void {
    var iterator = dir.iterate();
    while (try iterator.next(t.io)) |entry| {
        if (entry.kind == .directory) {
            if (skippedDirectory(entry.name)) continue;
            const child_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(child_path);
            var child = try dir.openDir(t.io, entry.name, .{ .iterate = true });
            defer child.close(t.io);
            try checkDirectory(allocator, child, child_path, failures);
        } else if (entry.kind == .file) {
            const full_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(full_path);
            try checkFile(dir, entry.name, full_path, failures);
        }
    }
}

fn scanZigContains(allocator: std.mem.Allocator, dir: std.Io.Dir, prefix: []const u8, needles: []const []const u8, failures: *usize) !void {
    var iterator = dir.iterate();
    while (try iterator.next(t.io)) |entry| {
        if (entry.kind == .directory) {
            if (skippedDirectory(entry.name)) continue;
            const child_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(child_path);
            var child = try dir.openDir(t.io, entry.name, .{ .iterate = true });
            defer child.close(t.io);
            try scanZigContains(allocator, child, child_path, needles, failures);
        } else if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".zig")) {
            const full_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(full_path);
            const bytes = try dir.readFileAlloc(t.io, entry.name, allocator, .limited(1024 * 1024));
            defer allocator.free(bytes);
            for (needles) |needle| {
                if (std.mem.find(u8, bytes, needle) != null) {
                    std.debug.print("forbidden token '{s}' in {s}\n", .{ needle, full_path });
                    failures.* += 1;
                }
            }
        }
    }
}

fn parseDefineU32(header: []const u8, marker: []const u8) !u32 {
    const start = (std.mem.find(u8, header, marker) orelse return error.AbiVersionNotFound) + marker.len;
    const end = std.mem.findScalarPos(u8, header, start, '\n') orelse header.len;
    const raw = std.mem.trimEnd(u8, std.mem.trim(u8, header[start..end], " \t\r"), "uU");
    return std.fmt.parseInt(u32, raw, 0);
}

test "source files stay within the 20,000-byte limit and ban script files" {
    var failures: usize = 0;
    var root_dir = try std.Io.Dir.cwd().openDir(t.io, ".", .{ .iterate = true });
    defer root_dir.close(t.io);
    var root_it = root_dir.iterate();
    while (try root_it.next(t.io)) |entry| {
        if (entry.kind == .file) try checkFile(root_dir, entry.name, entry.name, &failures);
    }
    for ([_][]const u8{ "libtypst/README.md", "libtypst/Cargo.toml" }) |path| {
        try checkFile(std.Io.Dir.cwd(), path, path, &failures);
    }
    for (source_roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        try checkDirectory(t.allocator, dir, root, &failures);
    }
    try t.expectEqual(@as(usize, 0), failures);

    const hook = @embedFile("pre_commit_hook");
    try t.expect(std.mem.find(u8, hook, std.fmt.comptimePrint("limit={d}", .{budget.limit})) != null);
    try t.expect(std.mem.find(u8, hook, "tests/repo_hygiene/staged_size.zig") != null);
    for (ignored_path_patterns) |pattern| {
        try t.expect(std.mem.find(u8, hook, pattern) != null);
    }
    for (banned_script_extensions ++ local_artifact_extensions ++ ignored_extensions) |ext| {
        var pat: [16]u8 = undefined;
        const needle = try std.mem.print(&pat, "*{s}", .{ext});
        try t.expect(std.mem.find(u8, hook, needle) != null);
    }
    for (allowed_js_prefixes) |prefix| {
        try t.expect(std.mem.find(u8, hook, prefix) != null);
    }
}

test {
    _ = @import("repo_hygiene/zig_format.zig");
}

test "tests and benchmarks do not import application entrypoints and Zig avoids legacy C imports" {
    var failures: usize = 0;
    const legacy = [_][]const u8{ "@" ++ "cImport", "add" ++ "TranslateC" };
    for (zig_roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        try scanZigContains(t.allocator, dir, root, &legacy, &failures);
    }
    const build_zig = try std.Io.Dir.cwd().readFileAlloc(t.io, "build.zig", t.allocator, .limited(1024 * 1024));
    defer t.allocator.free(build_zig);
    for (legacy) |needle| if (std.mem.find(u8, build_zig, needle) != null) {
        failures += 1;
    };

    const no_main = [_][]const u8{"main." ++ "zig"};
    for ([_][]const u8{ "tests", "bench" }) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        try scanZigContains(t.allocator, dir, root, &no_main, &failures);
    }
    for ([_][]const u8{ "build/tests.zig", "build/benchmarks.zig" }) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .limited(1024 * 1024));
        defer t.allocator.free(bytes);
        if (std.mem.find(u8, bytes, no_main[0]) != null) {
            std.debug.print("forbidden token '{s}' in {s}\n", .{ no_main[0], path });
            failures += 1;
        }
    }
    try t.expectEqual(@as(usize, 0), failures);
}

test "space README matches HUAK_SPACE_ABI_VERSION in projection.h" {
    const header = @embedFile("space_projection_h");
    const readme = @embedFile("space_readme");
    const version = try parseDefineU32(header, "#define HUAK_SPACE_ABI_VERSION ");
    const major = version >> 16;

    var expected_buf: [32]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "huak_space_api_v{d}", .{major});
    try t.expect(std.mem.find(u8, header, expected) != null);

    const prefix = "huak_space_api_v";
    var found: usize = 0;
    var at: usize = 0;
    while (std.mem.findPos(u8, readme, at, prefix)) |pos| {
        var tail = pos + prefix.len;
        while (tail < readme.len and std.ascii.isDigit(readme[tail])) : (tail += 1) {}
        const mentioned = readme[pos..tail];
        if (!std.mem.eql(u8, mentioned, expected)) {
            std.debug.print("src/drawing/space/README.md mentions '{s}', expected '{s}'\n", .{ mentioned, expected });
            return error.TestUnexpectedResult;
        }
        found += 1;
        at = tail;
    }
    try t.expect(found > 0);
}

test "libtypst README and release manifest match TYPST_ABI_VERSION in libtypst.h" {
    const header = @embedFile("libtypst_h");
    const readme = @embedFile("libtypst_readme");
    const version = try parseDefineU32(header, "#define TYPST_ABI_VERSION ");
    const major = version >> 16;
    const minor = version & 0xffff;

    const Manifest = struct { abi: struct { major: u16, minor: u16 } };
    const manifest = try std.json.parseFromSlice(Manifest, t.allocator, @embedFile("libtypst_manifest"), .{ .ignore_unknown_fields = true });
    defer manifest.deinit();
    try t.expectEqual(major, manifest.value.abi.major);
    try t.expectEqual(minor, manifest.value.abi.minor);

    var expected_buf: [64]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "The current ABI is {d}.{d}, encoded as `0x{X:0>8}`", .{ major, minor, version });
    if (std.mem.find(u8, readme, expected) == null) {
        std.debug.print("libtypst/README.md does not declare '{s}'\n", .{expected});
        return error.TestUnexpectedResult;
    }
}

test "libtypst header does not leak legacy libtypst_ symbols" {
    const header = @embedFile("libtypst_h");
    if (std.mem.find(u8, header, "libtypst_") != null) {
        std.debug.print("libtypst/include/libtypst.h contains forbidden 'libtypst_' prefix\n", .{});
        return error.TestUnexpectedResult;
    }
}

test "VS Code documentation and packaged dependencies match the extension lockfile" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pkg = (try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("vscode_package_json"), .{})).object;
    const lock = (try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("vscode_package_lock"), .{})).object;
    const packages = lock.get("packages").?.object;
    const version = pkg.get("version").?.string;
    try t.expectEqualStrings(version, lock.get("version").?.string);
    const root = packages.get("").?.object;
    try t.expectEqualStrings(version, root.get("version").?.string);
    const direct = pkg.get("dependencies").?.object;
    const locked = root.get("dependencies").?.object;
    try t.expectEqual(direct.count(), locked.count());
    for (direct.keys(), direct.values()) |name, dep|
        try t.expectEqualStrings(dep.string, (locked.get(name) orelse return error.UnlockedDependency).string);

    // The packager installs one flat CommonJS tree. Catch new or changed
    // transitive dependencies without fetching them in the native test suite.
    const zon = @embedFile("vscode_build_zon");
    try t.expectEqual(packages.count() - 1, std.mem.count(u8, zon, ".url"));
    for (packages.keys(), packages.values()) |path, package| {
        if (path.len == 0) continue;
        try t.expect(std.mem.startsWith(u8, path, "node_modules/"));
        try t.expect(std.mem.find(u8, path, "/node_modules/") == null);
        const url = package.object.get("resolved").?.string;
        if (std.mem.find(u8, zon, url) == null) {
            std.debug.print("editors/vscode/build.zig.zon is missing {s}\n", .{url});
            return error.UnpinnedExtensionDependency;
        }
    }

    const readme = @embedFile("vscode_readme");
    const expected = try a.print("huak-{s}.vsix", .{version});
    if (std.mem.find(u8, readme, expected) == null) {
        std.debug.print("editors/vscode/README.md does not reference '{s}'\n", .{expected});
        return error.TestUnexpectedResult;
    }
}

fn isHistoricalBenchDir(path: []const u8) bool {
    return std.mem.eql(u8, path, "bench/pathops_compare") or std.mem.eql(u8, path, "bench/region_kernel");
}

fn targetEntersGitignoredDocs(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "docs/") or std.mem.eql(u8, path, "docs") or std.mem.find(u8, path, "/docs/") != null;
}

fn checkReadmeFile(allocator: std.mem.Allocator, full_path: []const u8, failures: *usize) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, full_path, allocator, .limited(1024 * 1024));
    defer allocator.free(bytes);

    const parent = std.Io.Dir.path.dirname(full_path) orelse ".";
    if (!isHistoricalBenchDir(parent)) {
        for ([_][]const u8{ "zig build test-", "zig build bench-", "bench-plot", "-Docct", "-Dwasm-occt", "space-backend", "run-space-loader" }) |retired| {
            if (std.mem.find(u8, bytes, retired) != null) {
                std.debug.print("retired build reference '{s}' in {s}\n", .{ retired, full_path });
                failures.* += 1;
            }
        }
    }

    var in_fence = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;
        var pos: usize = 0;
        while (std.mem.findPos(u8, line, pos, "](")) |mid| {
            const target_start = mid + 2;
            const target_end = std.mem.findScalarPos(u8, line, target_start, ')') orelse break;
            pos = target_end + 1;
            const raw = std.mem.trim(u8, line[target_start..target_end], " \t<>");
            if (raw.len == 0 or raw[0] == '#' or std.mem.startsWith(u8, raw, "http://") or
                std.mem.startsWith(u8, raw, "https://") or std.mem.startsWith(u8, raw, "mailto:")) continue;
            const without_anchor = if (std.mem.findScalar(u8, raw, '#')) |hash| raw[0..hash] else raw;
            const clean = std.mem.trimEnd(u8, without_anchor, "/");
            if (clean.len == 0) continue;
            const resolved = try std.Io.Dir.path.resolveAllocPosix(allocator, &.{ parent, clean });
            defer allocator.free(resolved);
            std.Io.Dir.cwd().access(t.io, resolved, .{}) catch {
                if (targetEntersGitignoredDocs(resolved)) continue;
                std.debug.print("broken link '{s}' (resolved '{s}') in {s}\n", .{ raw, resolved, full_path });
                failures.* += 1;
            };
        }
    }
}

fn scanReadmes(allocator: std.mem.Allocator, dir: std.Io.Dir, prefix: []const u8, failures: *usize) !void {
    var iterator = dir.iterate();
    while (try iterator.next(t.io)) |entry| {
        if (entry.kind == .directory) {
            if (skippedDirectory(entry.name)) continue;
            const child_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(child_path);
            var child = try dir.openDir(t.io, entry.name, .{ .iterate = true });
            defer child.close(t.io);
            try scanReadmes(allocator, child, child_path, failures);
        } else if (entry.kind == .file and std.mem.eql(u8, entry.name, "README.md")) {
            const full_path = try allocator.print("{s}/{s}", .{ prefix, entry.name });
            defer allocator.free(full_path);
            try checkReadmeFile(allocator, full_path, failures);
        }
    }
}

test "tracked READMEs have valid relative links and no retired build commands" {
    var failures: usize = 0;
    try checkReadmeFile(t.allocator, "README.md", &failures);
    try checkReadmeFile(t.allocator, "libtypst/README.md", &failures);
    for (source_roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        try scanReadmes(t.allocator, dir, root, &failures);
    }
    try t.expectEqual(@as(usize, 0), failures);
}
