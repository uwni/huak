//! Exercise the real flattener, both output formats and both manifest scopes.
const std = @import("std");
const h = @import("harness.zig");
const t = std.testing;

pub fn run(ctx: *h.Harness) !void {
    const dir = ctx.temporary.dir;
    var env = std.process.Environ.Map.init(ctx.allocator());
    try env.put("HUAK_CONFIG_DIR", try ctx.path("user"));
    try dir.createDirPath(t.io, "user");
    const path = try ctx.script("project/src/demo", @embedFile("../fixtures/cli/diagnostics.huak"));
    const args = [_][]const u8{ "run", path, "--libtypst", ctx.library, "--output", "file.svg", "--output", "file.pdf" };
    const normal = try ctx.invokeIn(dir, &env, &args, true);
    try h.output(normal, "");
    try h.excludes(normal.stderr, "\x1b");
    try t.expectEqual(1, std.mem.count(u8, normal.stderr, "warning[flatten_gradient_approximation]"));
    try t.expectEqual(1, std.mem.count(u8, normal.stderr, "warning[flatten_stop_precision]"));
    const original = try ctx.read("file.svg");
    try h.contains(original, "linearGradient");
    try h.contains(try ctx.read("file.pdf"), "%PDF-");

    try ctx.write("file.svg", "previous");
    try dir.deleteFile(t.io, "file.pdf");
    const strict = try ctx.invokeIn(dir, &env, &(args ++ .{"--warnings-as-errors"}), false);
    try h.contains(strict.stderr, "error[flatten_gradient_approximation]");
    try h.contains(strict.stderr, "error[flatten_stop_precision]");
    try t.expectEqualStrings("previous", try ctx.read("file.svg"));
    try ctx.absent("file.pdf");

    try ctx.write("user/huak.zon", ".{ .diagnostics = .{ .flatten_gradient_approximation = .@\"error\", .flatten_stop_precision = .info } }");
    try ctx.write("project/huak.zon", ".{ .diagnostics = .{ .flatten_stop_precision = .off } }");
    const blocked = try ctx.invokeIn(dir, &env, &args, false);
    try h.contains(blocked.stderr, "error[flatten_gradient_approximation]");
    try h.excludes(blocked.stderr, "flatten_stop_precision");
    const accepted = try ctx.invokeIn(dir, &env, &(args ++ .{ "--warnings-as-errors", "--diagnostic", "flatten_gradient_approximation=info" }), true);
    try h.contains(accepted.stderr, "info[flatten_gradient_approximation]");
    try h.excludes(accepted.stderr, "flatten_stop_precision");
    try t.expectEqualStrings(original, try ctx.read("file.svg"));

    const check = [_][]const u8{ "check", path, "--libtypst", ctx.library };
    try h.excludes((try ctx.invokeIn(dir, &env, &check, true)).stderr, "flatten_");
    try ctx.write("project/src/huak.zon", ".{\n .diagnostics = .{ .InvalidColor = .off }\n}");
    const invalid = try ctx.invokeIn(dir, &env, &check, false);
    try h.contains(invalid.stderr, "huak.zon:2:");
    try h.contains(invalid.stderr, "InvalidColor");
    try ctx.write("project/src/huak.zon", ".{ .diagnostics = .{ .flatten_stop_precision = .unexpected } }");
    try h.contains((try ctx.invokeIn(dir, &env, &args, false)).stderr, "huak.zon:1:");

    // No policy can make an invalid paper produce a valid picture.
    const broken = try ctx.script("broken",
        \\import paint.*
        \\import colors.alpha
        \\import object.flatten_transparency
        \\default flatten_transparency(picture(), paper:rgb(0,0,0).alpha(0.5))
    );
    const failed = try ctx.invokeIn(dir, &env, &.{ "run", broken, "--libtypst", ctx.library, "--diagnostic=flatten_gradient_approximation=off" }, false);
    try h.contains(failed.stderr, "needs an opaque paper");
}

pub fn packages(ctx: *h.Harness) !void {
    const dep = try ctx.script("dep/mesh", @embedFile("../fixtures/cli/mesh_diagnostic.huak"));
    try ctx.write("dep/huak.zon", ".{ .name = \"mesh\", .diagnostics = .{ .flatten_mesh_approximation = .@\"error\" } }");
    const entry = try ctx.script("app/main", "import \"@local/mesh\"\ndefault mesh.result\n");
    try ctx.write("app/huak.zon",
        \\.{
        \\    .dependencies = .{ .{ .name = "@local/mesh", .path = "../dep" } },
        \\    .diagnostics = .{ .flatten_mesh_approximation = .info },
        \\}
    );
    try h.contains((try ctx.command("run", dep, &.{}, false)).stderr, "error[flatten_mesh_approximation]");
    try h.contains((try ctx.command("run", entry, &.{}, true)).stderr, "info[flatten_mesh_approximation]");
    const strict = try ctx.command("run", entry, &.{"--diagnostic=flatten_mesh_approximation=error"}, false);
    try h.contains(strict.stderr, "error[flatten_mesh_approximation]");
}

pub fn colors(ctx: *h.Harness) !void {
    const dir = ctx.temporary.dir;
    var env = std.process.Environ.Map.init(ctx.allocator());
    try env.put("CLICOLOR_FORCE", "1");
    const path = try ctx.fixture("diagnostics");
    const args = [_][]const u8{ "run", path, "--libtypst", ctx.library, "--diagnostic=flatten_gradient_approximation=info" };
    const result = try ctx.invokeIn(dir, &env, &args, true);
    try h.contains(result.stderr, "\x1b[36minfo[flatten_gradient_approximation]: \x1b[0m");
    try h.contains(result.stderr, "\x1b[33mwarning[flatten_stop_precision]: \x1b[0m");
    try h.excludes(result.stdout, "\x1b");
    const promoted = try ctx.invokeIn(dir, &env, &(args ++ .{"--warnings-as-errors"}), false);
    try h.contains(promoted.stderr, "\x1b[31merror[flatten_stop_precision]: \x1b[0m");
    const broken = try ctx.script("invalid", "value := missing_symbol");
    const check = [_][]const u8{ "check", broken, "--libtypst", ctx.library };
    try h.contains((try ctx.invokeIn(dir, &env, &check, false)).stderr, "\x1b[31merror:");
    try env.put("NO_COLOR", "1");
    try h.excludes((try ctx.invokeIn(dir, &env, &args, true)).stderr, "\x1b");
    try h.excludes((try ctx.invokeIn(dir, &env, &check, false)).stderr, "\x1b");
}
