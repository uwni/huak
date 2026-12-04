//! Process-level CLI acceptance for `huak add`, `huak fetch`, offline cache
//! builds, `--global` fallback, and short-name conflict hints.
const std = @import("std");
const tooling = @import("huak_tooling");
const h = @import("harness.zig");
const t = std.testing;

fn runProcess(context: *h.Harness, cwd: std.Io.Dir, env: *const std.process.Environ.Map, argv: []const []const u8, expect_ok: bool) !std.process.RunResult {
    const result = try std.process.run(context.allocator(), t.io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd },
        .environ_map = env,
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .timeout = .{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(30), .clock = .awake }) },
    });
    const ok = result.term == .exited and result.term.exited == 0;
    if (result.term != .exited or ok != expect_ok) {
        std.debug.print("argv {any}\nterm: {any}\nstdout:\n{s}\nstderr:\n{s}\n", .{ argv, result.term, result.stdout, result.stderr });
        return error.UnexpectedCliResult;
    }
    return result;
}

fn runHuak(context: *h.Harness, cwd: std.Io.Dir, env: *const std.process.Environ.Map, args: []const []const u8, expect_ok: bool) !std.process.RunResult {
    const argv = try context.allocator().alloc([]const u8, args.len + 1);
    argv[0] = context.executable;
    @memcpy(argv[1..], args);
    return runProcess(context, cwd, env, argv, expect_ok);
}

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
    const box_hash = try tooling.packages.hash.directoryAt(t.io, a, try context.path("stage/box-v1.0.0"));
    try dir.createDirPath(t.io, "dist");
    _ = try runProcess(context, dir, &env, &.{ "tar", "-C", "stage", "-czf", "dist/box-1.0.0.tar.gz", "box-v1.0.0" }, true);

    try dir.createDirPath(t.io, "regs/uwni/packages");
    try dir.createDirPath(t.io, "regs/other/uwni/packages");
    const entry_zon = try context.fmt(
        \\.{{ .name = "box", .versions = .{{ .{{ .version = "1.0.0", .url = "file://{s}/dist/box-1.0.0.tar.gz", .hash = "{s}" }} }} }}
    , .{ context.work, &box_hash });
    try context.write("regs/uwni/packages/box.zon", entry_zon);
    try context.write("regs/other/uwni/packages/box.zon", entry_zon);

    // 2. `huak add` writes huak.zon, populates cache, and renders offline.
    try dir.createDirPath(t.io, "proj");
    var proj_dir = try dir.openDir(t.io, "proj", .{});
    defer proj_dir.close(t.io);
    const reg_url = try context.fmt("file://{s}/regs/uwni", .{context.work});
    try h.contains((try runHuak(context, proj_dir, &env, &.{ "add", reg_url, "box" }, true)).stdout, "added @uwni/box 1.0.0");
    _ = try context.script("proj/fig", "import paint.picture\nimport \"@uwni/box\"\ndefault picture(box.width, 10)\n");
    _ = try runHuak(context, proj_dir, &env, &.{ "run", "fig.huak", "--libtypst", context.library, "--output", "out.svg" }, true);
    try (try context.svg("proj/out.svg")).viewBox("0 0 32 10");

    // 3. Conflicting short name prints existing mapping + `--as` hint.
    const other_reg = try context.fmt("file://{s}/regs/other/uwni", .{context.work});
    const conflict = try runHuak(context, proj_dir, &env, &.{ "add", other_reg, "box" }, false);
    try h.contains(conflict.stderr, reg_url);
    try h.contains(conflict.stderr, "--as");
    _ = try runHuak(context, proj_dir, &env, &.{ "add", other_reg, "box", "--as", "mirror" }, true);

    // 4. Cold cache fails cleanly; `huak fetch` restores it.
    try dir.deleteTree(t.io, "cache");
    try h.contains((try runHuak(context, proj_dir, &env, &.{ "check", "fig.huak", "--libtypst", context.library }, false)).stderr, "huak fetch");
    try h.contains((try runHuak(context, proj_dir, &env, &.{"fetch"}, true)).stdout, "fetched 1 package(s)");
    _ = try runHuak(context, proj_dir, &env, &.{ "check", "fig.huak", "--libtypst", context.library }, true);

    // 5. `--global` manifest resolves packages for loose scripts outside any project.
    _ = try runHuak(context, dir, &env, &.{ "add", reg_url, "box", "--global" }, true);
    try dir.createDirPath(t.io, "loose");
    _ = try context.script("loose/fig", "import \"@uwni/box\"\nx := box.width\n");
    _ = try runHuak(context, dir, &env, &.{ "check", "loose/fig.huak", "--libtypst", context.library }, true);
}
