//! Repository hygiene contracts: source files stay within the 20,000-byte
//! token budget enforced by `.githooks/pre-commit`, disallowed scripting files
//! stay absent, READMEs match C ABI versions, tests/benchmarks stay decoupled
//! from application entrypoints, and legacy C-import APIs stay absent.
const std = @import("std");
const t = std.testing;

const size_limit: u64 = 20_000;

const root_sources = [_][]const u8{
    "build.zig",
    "build.zig.zon",
    "README.md",
    ".githooks/pre-commit",
    "libtypst/README.md",
    "libtypst/Cargo.toml",
};

const source_roots = [_][]const u8{
    ".github",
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

const zig_roots = [_][]const u8{
    "src",
    "cli",
    "apps",
    "build",
    "tests",
    "bench",
    "examples",
};

fn skippedDirectory(name: []const u8) bool {
    return std.mem.eql(u8, name, "target") or
        std.mem.eql(u8, name, ".zig-cache") or
        std.mem.eql(u8, name, "zig-out") or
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
    return std.mem.startsWith(u8, path, "editors/vscode/src/") or
        std.mem.startsWith(u8, path, "editors/vscode/media/") or
        std.mem.startsWith(u8, path, "apps/playground/site/");
}

/// Matches the script/source ban in `.githooks/pre-commit`.
fn disallowedScript(path: []const u8) bool {
    const banned_extensions = [_][]const u8{
        ".py", ".pyw", ".pl", ".pm", ".awk", ".rb", ".php", ".lua",
        ".ts", ".mts", ".cts", ".mjs", ".cjs", ".jsx", ".tsx",
    };
    for (banned_extensions) |ext| {
        if (endsWithIgnoreCase(path, ext)) return true;
    }
    if (endsWithIgnoreCase(path, ".js") and !isAllowedJs(path)) return true;
    return false;
}

/// Matches `read_as_source` in `.githooks/pre-commit` (plus untracked local `.vsix` artifacts).
fn readAsSource(path: []const u8) bool {
    const ignored_extensions = [_][]const u8{
        ".lock", ".svg", ".png", ".jpg", ".jpeg", ".otf", ".ttf", ".pdf", ".csv", ".vsix", ".log",
    };
    for (ignored_extensions) |ext| {
        if (endsWithIgnoreCase(path, ext)) return false;
    }
    if (endsWithIgnoreCase(path, "/package-lock.json")) return false;
    if (endsWithIgnoreCase(path, ".json")) {
        if (std.mem.startsWith(u8, path, "tests/fixtures/")) return false;
        if (std.mem.startsWith(u8, path, "bench/") and std.mem.find(u8, path, "/results/") != null) return false;
    }
    if (std.mem.eql(u8, path, "libtypst/include/libtypst.h")) return false;
    if (std.mem.startsWith(u8, path, "licenses/") or std.mem.find(u8, path, "/licenses/") != null) return false;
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
    if (stat.size > size_limit) {
        std.debug.print("oversize source file: {s} ({d} bytes > {d})\n", .{ full_path, stat.size, size_limit });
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
    for (root_sources) |path| try checkFile(std.Io.Dir.cwd(), path, path, &failures);
    for (source_roots) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        try checkDirectory(t.allocator, dir, root, &failures);
    }
    try t.expectEqual(@as(usize, 0), failures);
    try t.expect(std.mem.find(u8, @embedFile("pre_commit_hook"), "limit=20000") != null);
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

    const no_main = [_][]const u8{ "main." ++ "zig" };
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

test "libtypst README matches TYPST_ABI_VERSION in libtypst.h" {
    const header = @embedFile("libtypst_h");
    const readme = @embedFile("libtypst_readme");
    const version = try parseDefineU32(header, "#define TYPST_ABI_VERSION ");
    const major = version >> 16;
    const minor = version & 0xffff;

    var expected_buf: [64]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "The current ABI is {d}.{d}, encoded as `0x{X:0>8}`", .{ major, minor, version });
    if (std.mem.find(u8, readme, expected) == null) {
        std.debug.print("libtypst/README.md does not declare '{s}'\n", .{expected});
        return error.TestUnexpectedResult;
    }
}
