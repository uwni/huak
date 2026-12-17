//! Process-level CLI acceptance for `huak add`, `huak fetch`, offline cache
//! builds, `--global` fallback, and short-name conflict hints.
const std = @import("std");
const tooling = @import("huak_tooling");
const h = @import("harness.zig");
const t = std.testing;

pub fn run(context: *h.Harness) !void {
    const a = context.allocator();
    const dir = context.temporary.dir;

    var env = std.process.Environ.Map.init(a);
    try env.put("HUAK_CACHE_DIR", try context.path("cache"));
    try env.put("HUAK_CONFIG_DIR", try context.path("config"));
    try env.put("COPYFILE_DISABLE", "1");

    // 1. Pack a real package with system `tar` and compute its canonical hash.
    try dir.createDirPath(t.io, "stage/box-v1.0.0");
    try context.write("stage/box-v1.0.0/huak.zon", ".{ .name = \"box\" }\n");
    try context.write("stage/box-v1.0.0/box.huak", "export width := 32\n");
    var stage_dir = try dir.openDir(t.io, "stage/box-v1.0.0", .{ .iterate = true });
    defer stage_dir.close(t.io);
    const box_hash = try tooling.packages.hash.directoryChecked(t.io, a, stage_dir, null, null);
    try dir.createDirPath(t.io, "dist");
    _ = try context.runProcess(dir, &env, &.{ "tar", "-C", "stage", "-czf", "dist/box-1.0.0.tar.gz", "box-v1.0.0" }, true);

    try dir.createDirPath(t.io, "regs/uwni/packages");
    try dir.createDirPath(t.io, "regs/other/uwni/packages");
    const entry_zon = try context.fmt(
        \\.{{ .name = "box", .versions = .{{ .{{ .version = "1.0.0", .url = "file://{s}/dist/box-1.0.0.tar.gz", .hash = "{s}" }} }} }}
    , .{ context.work, &box_hash });
    try context.write("regs/uwni/packages/box.zon", entry_zon);
    try context.write("regs/other/uwni/packages/box.zon", entry_zon);

    // 2. `huak add` writes huak.zon, populates cache, and renders offline.
    try dir.createDirPath(t.io, "proj");
    try context.write("proj/huak.zon", ".{ .diagnostics = .{ .flatten_stop_precision = .@\"error\" } }\n");
    var proj_dir = try dir.openDir(t.io, "proj", .{});
    defer proj_dir.close(t.io);
    const reg_url = try context.fmt("file://{s}/regs/uwni", .{context.work});
    try h.contains((try context.invokeIn(proj_dir, &env, &.{ "add", reg_url, "box" }, true)).stdout, "added @uwni/box 1.0.0");
    _ = try context.script("proj/fig", "import paint.picture\nimport \"@uwni/box\"\ndefault picture(box.width, 10)\n");
    _ = try context.invokeIn(proj_dir, &env, &.{ "run", "fig.huak", "--libtypst", context.library, "--output", "out.svg" }, true);
    try (try context.svg("proj/out.svg")).viewBox("0 0 32 10");

    // 3. Conflicting short name prints existing mapping + `--as` hint.
    const other_reg = try context.fmt("file://{s}/regs/other/uwni", .{context.work});
    const conflict = try context.invokeIn(proj_dir, &env, &.{ "add", other_reg, "box" }, false);
    try h.contains(conflict.stderr, reg_url);
    try h.contains(conflict.stderr, "--as");
    _ = try context.invokeIn(proj_dir, &env, &.{ "add", other_reg, "box", "--as", "mirror" }, true);
    try h.contains(try context.read("proj/huak.zon"), ".flatten_stop_precision = .@\"error\"");

    // 4. Cold cache fails cleanly; `huak fetch` restores it.
    try dir.deleteTree(t.io, "cache");
    try h.contains((try context.invokeIn(proj_dir, &env, &.{ "check", "fig.huak", "--libtypst", context.library }, false)).stderr, "huak fetch");
    try h.contains((try context.invokeIn(proj_dir, &env, &.{"fetch"}, true)).stdout, "fetched 1 package(s)");
    _ = try context.invokeIn(proj_dir, &env, &.{ "check", "fig.huak", "--libtypst", context.library }, true);

    // 5. `--global` manifest resolves packages for loose scripts outside any project.
    _ = try context.invokeIn(dir, &env, &.{ "add", reg_url, "box", "--global" }, true);
    try dir.createDirPath(t.io, "loose");
    _ = try context.script("loose/fig", "import \"@uwni/box\"\nx := box.width\n");
    _ = try context.invokeIn(dir, &env, &.{ "check", "loose/fig.huak", "--libtypst", context.library }, true);
}
