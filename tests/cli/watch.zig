//! Live CLI acceptance: edit actual files while the native watch process runs.
const std = @import("std");
const h = @import("harness.zig");
const t = std.testing;

const Event = struct {
    event: []const u8,
    outputs: []const struct { name: []const u8, path: []const u8 } = &.{},
    duration_ms: ?i64 = null,
    message: ?[]const u8 = null,
    diagnostics: []const struct { code: []const u8, severity: []const u8, message: []const u8 } = &.{},
};

const Watch = struct {
    context: *h.Harness,
    child: std.process.Child,
    buffer: std.Io.File.MultiReader.Buffer(2),
    reader: std.Io.File.MultiReader,

    fn init(self: *Watch, context: *h.Harness, args: []const []const u8) !void {
        const argv = try context.allocator().alloc([]const u8, args.len + 4);
        argv[0] = context.executable;
        argv[1] = "watch";
        argv[2] = "--libtypst";
        argv[3] = context.library;
        @memcpy(argv[4..], args);
        self.context = context;
        var env = std.process.Environ.Map.init(context.allocator());
        try env.put("CLICOLOR_FORCE", "1");
        self.child = try std.process.spawn(t.io, .{ .argv = argv, .cwd = .{ .dir = context.temporary.dir }, .environ_map = &env, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
        self.reader.init(context.allocator(), t.io, self.buffer.toStreams(), &.{ self.child.stdout.?, self.child.stderr.? });
    }

    fn deinit(self: *Watch) void {
        self.reader.deinit();
        self.child.kill(t.io);
    }

    fn next(self: *Watch) !Event {
        const timeout: std.Io.Timeout = .{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(10), .clock = .awake }) };
        while (true) {
            const stream = self.reader.reader(0);
            if (std.mem.findScalar(u8, stream.buffered(), '\n')) |end| {
                const parsed = try std.json.parseFromSlice(Event, self.context.allocator(), stream.buffered()[0..end], .{ .allocate = .alloc_always });
                stream.toss(end + 1);
                return parsed.value;
            }
            self.reader.fill(256, timeout) catch |err| {
                std.debug.print("watch stdout: {s}\nwatch stderr: {s}\n", .{ stream.buffered(), self.reader.reader(1).buffered() });
                return err;
            };
            if (self.reader.reader(1).buffered().len > 1024 * 1024) return error.WatchStderrTooLong;
        }
    }

    fn outcome(self: *Watch, expected: []const u8) !Event {
        const start = try self.next();
        try t.expectEqualStrings("build_start", start.event);
        const result = try self.next();
        if (!std.mem.eql(u8, expected, result.event)) {
            std.debug.print("watch expected {s}, got {s}: {s}\nstderr: {s}\n", .{ expected, result.event, result.message orelse "", self.reader.reader(1).buffered() });
            return error.UnexpectedWatchEvent;
        }
        return result;
    }

    fn finish(self: *Watch, signal: std.posix.SIG) !void {
        try std.posix.kill(self.child.id.?, signal);
        try self.reader.fillRemaining(.{ .deadline = .fromNow(t.io, .{ .raw = .fromSeconds(5), .clock = .awake }) });
        const term = try self.child.wait(t.io);
        try t.expect(term == .exited and term.exited == 0);
    }
};

pub fn diagnostics(context: *h.Harness) !void {
    const path = try context.script("policy/fig", @embedFile("../fixtures/cli/diagnostics.huak"));
    const manifest = "policy/huak.zon";
    try context.write(manifest, ".{ .diagnostics = .{ .flatten_gradient_approximation = .info, .flatten_stop_precision = .off } }");
    var process: Watch = undefined;
    try process.init(context, &.{ path, "--json", "--output", "watch.svg" });
    defer process.deinit();
    const first = try process.outcome("success");
    try t.expectEqual(1, first.diagnostics.len);
    try t.expectEqualStrings("flatten_gradient_approximation", first.diagnostics[0].code);
    try t.expectEqualStrings("info", first.diagnostics[0].severity);
    const before = try context.temporary.dir.statFile(t.io, "watch.svg", .{});
    try context.write(manifest, ".{ .diagnostics = .{ .flatten_gradient_approximation = .@\"error\", .flatten_stop_precision = .warning } }");
    const blocked = try process.outcome("error");
    try h.contains(blocked.message.?, "error[flatten_gradient_approximation]");
    try h.excludes(blocked.message.?, "\x1b");
    try t.expectEqual(2, blocked.diagnostics.len);
    try t.expectEqualStrings("error", blocked.diagnostics[0].severity);
    try t.expectEqualStrings("warning", blocked.diagnostics[1].severity);
    try t.expectEqual(before.inode, (try context.temporary.dir.statFile(t.io, "watch.svg", .{})).inode);
    try context.write(manifest, ".{ .diagnostics = .{ .typo = .off } }");
    try h.contains((try process.outcome("error")).message.?, "huak.zon:");
    try context.write(manifest, ".{ .diagnostics = .{ .flatten_gradient_approximation = .off, .flatten_stop_precision = .off } }");
    try t.expectEqual(0, (try process.outcome("success")).diagnostics.len);
    try process.finish(.TERM);
    try h.excludes(process.reader.reader(1).buffered(), "\x1b");
}

pub fn run(context: *h.Harness) !void {
    const font = @embedFile("../fixtures/fonts/LibertinusSerif-Regular.otf");
    try context.write("watch-font.otf", font);
    _ = try context.script("watch/dependency", "export width:=10");
    const root_source =
        \\import drawing.drawing
        \\import paint.{draw, picture};import assertions.assert
        \\import "watch/dependency.huak" as config
        \\param size:int=100
        \\print("watch script print")
        \\pic:=picture(size,30)
        \\drawing pic do +draw (0,0)--(config.width,20) end
        \\default pic
        \\export alias:=pic
    ;
    const root = try context.script("watch-root", root_source);
    var process: Watch = undefined;
    try process.init(context, &.{ root, "--json", "--param", "size=120", "--font", "watch-font.otf", "--output", "watch-first.svg", "--output", "alias=watch-second.svg" });
    defer process.deinit();
    const first = try process.outcome("success");
    try t.expectEqual(@as(usize, 2), first.outputs.len);
    try t.expectEqualStrings("default", first.outputs[0].name);
    try t.expectEqualStrings("alias", first.outputs[1].name);
    try t.expectEqualStrings(try context.path("watch-first.svg"), first.outputs[0].path);
    try t.expect(std.Io.Dir.path.isAbsolute(first.outputs[1].path));
    try t.expect(first.duration_ms.? >= 0);
    try (try context.svg("watch-first.svg")).viewBox("0 0 120 30");
    try t.expectEqualStrings(try context.read("watch-first.svg"), try context.read("watch-second.svg"));
    const original = try context.read("watch-first.svg");
    const previous_output = try context.temporary.dir.openFile(t.io, "watch-first.svg", .{});
    defer previous_output.close(t.io);

    // A script panic is a failed build, not a host/process exit. Keep the
    // previous successful outputs and recover in this same watch process.
    _ = try context.script("watch-root", root_source ++ "\nassert(false,\"watch assertion failure\")\n");
    try h.contains((try process.outcome("error")).message.?, "watch assertion failure");
    try t.expectEqualStrings(original, try context.read("watch-first.svg"));
    try t.expectEqualStrings(original, try context.read("watch-second.svg"));
    _ = try context.script("watch-root", root_source);
    _ = try process.outcome("success");
    try t.expectEqualStrings(original, try context.read("watch-first.svg"));

    // Module-only edits recompile the source graph and update completed files.
    _ = try context.script("watch/dependency", "export width:=20");
    _ = try process.outcome("success");
    try t.expect(!std.mem.eql(u8, original, try context.read("watch-first.svg")));
    // A preview reading the previous success must never see a later rebuild
    // truncate that inode. Publication replaces the pathname atomically.
    const previous_bytes = try context.allocator().alloc(u8, original.len);
    try t.expectEqual(original.len, try previous_output.readPositionalAll(t.io, previous_bytes, 0));
    try t.expectEqualStrings(original, previous_bytes);
    _ = try context.script("watch/dependency", "export width:=unknown_value");
    const broken = try process.outcome("error");
    try h.contains(broken.message.?, "unknown_value");
    try t.expect(!std.mem.eql(u8, "Reported", broken.message.?));

    // Editor-style atomic replacement and deletion/recreation keep monitoring
    // the pathname rather than a stale file descriptor or inode.
    try context.write("watch/replacement", "export width:=30");
    try context.temporary.dir.rename("watch/replacement", context.temporary.dir, "watch/dependency.huak", t.io);
    _ = try process.outcome("success");
    try context.temporary.dir.deleteFile(t.io, "watch/dependency.huak");
    try h.contains((try process.outcome("error")).message.?, "cannot import");
    _ = try context.script("watch/dependency", "export width:=40");
    _ = try process.outcome("success");

    // A failed import must already be in the dependency set before it exists.
    const with_missing = "import \"watch/new.json\" as added\n" ++ root_source ++ "\nassert(added == 1, \"edited imported data\")";
    _ = try context.script("watch-root", with_missing);
    try h.contains((try process.outcome("error")).message.?, "watch/new.json");
    try context.write("watch/new.json", "1");
    _ = try process.outcome("success");
    try context.write("watch/new.json", "2");
    try h.contains((try process.outcome("error")).message.?, "edited imported data");
    try context.write("watch/new.json", "1");
    _ = try process.outcome("success");

    // Font changes and root removal recover without restarting the process.
    try context.temporary.dir.deleteFile(t.io, "watch-font.otf");
    try h.contains((try process.outcome("error")).message.?, "cannot read font");
    try context.write("watch-font.otf", font);
    _ = try process.outcome("success");
    try context.temporary.dir.deleteFile(t.io, "watch-root.huak");
    try h.contains((try process.outcome("error")).message.?, "cannot read script");
    try context.write("watch-root-replacement", root_source);
    try context.temporary.dir.rename("watch-root-replacement", context.temporary.dir, "watch-root.huak", t.io);
    _ = try process.outcome("success");
    try h.contains(process.reader.reader(1).buffered(), "watch script print");
    try process.finish(.TERM);

    // The initial root can be absent, and Ctrl-C stops a healthy watcher.
    var absent: Watch = undefined;
    try absent.init(context, &.{ "watch-created.huak", "--json", "--output", "watch-created.svg" });
    defer absent.deinit();
    try h.contains((try absent.outcome("error")).message.?, "cannot read script");
    _ = try context.script("watch-created", "import paint.picture;default picture(12,14)");
    _ = try absent.outcome("success");
    try (try context.svg("watch-created.svg")).viewBox("0 0 12 14");
    // The root was stamped before build_start. Replace it again while
    // that version is in flight, before waiting for the first success.
    try context.write("watch-next", "import paint.picture;default picture(21,14)");
    _ = try context.script("watch-created", "import paint.picture;default picture(18,14)");
    try t.expectEqualStrings("build_start", (try absent.next()).event);
    try context.temporary.dir.rename("watch-next", context.temporary.dir, "watch-created.huak", t.io);
    try t.expectEqualStrings("success", (try absent.next()).event);
    _ = try absent.outcome("success");
    try (try context.svg("watch-created.svg")).viewBox("0 0 21 14");
    try absent.finish(.INT);

    // Package manifests are watched, including missing nearer directories.
    try context.temporary.dir.createDirPath(t.io, "pkg-a");
    try context.temporary.dir.createDirPath(t.io, "pkg-b");
    try context.temporary.dir.createDirPath(t.io, "pkg-proj");
    try context.write("pkg-a/huak.zon", ".{ .name = \"box\" }\n");
    try context.write("pkg-a/box.huak", "export size := 24\n");
    try context.write("pkg-b/huak.zon", ".{ .name = \"box\" }\n");
    try context.write("pkg-b/box.huak", "export size := 48\n");
    try context.write("pkg-proj/huak.zon", ".{ .dependencies = .{ .{ .name = \"@uwni/box\", .path = \"../pkg-a\" } } }\n");
    const pkg_script = try context.script("pkg-proj/figures/fig", "import paint.picture\nimport \"@uwni/box\"\ndefault picture(box.size, 10)\n");
    var pkg_watch: Watch = undefined;
    try pkg_watch.init(context, &.{ pkg_script, "--json", "--output", "watch-pkg.svg" });
    defer pkg_watch.deinit();
    _ = try pkg_watch.outcome("success");
    try (try context.svg("watch-pkg.svg")).viewBox("0 0 24 10");
    // A nearer manifest shadows the project manifest and triggers a rebuild.
    try context.write("pkg-proj/figures/huak.zon", ".{}\n");
    try h.contains((try pkg_watch.outcome("error")).message.?, "not declared in huak.zon");
    try context.temporary.dir.deleteFile(t.io, "pkg-proj/figures/huak.zon");
    _ = try pkg_watch.outcome("success");
    try (try context.svg("watch-pkg.svg")).viewBox("0 0 24 10");
    // Editing the project manifest to point to another package updates the output.
    try context.write("pkg-proj/huak.zon", ".{ .dependencies = .{ .{ .name = \"@uwni/box\", .path = \"../pkg-b\" } } }\n");
    _ = try pkg_watch.outcome("success");
    try (try context.svg("watch-pkg.svg")).viewBox("0 0 48 10");
    try pkg_watch.finish(.TERM);
}

pub fn strokes(context: *h.Harness) !void {
    const draw =
        \\import paint.*
        \\import pen.{pensquare,stroke_outline}
        \\import math.{seed,random}
        \\seed(123)
        \\guide := (3pt,4pt) -- (finish,16pt)
        \\outline := stroke_outline(guide,pensquare(width),tolerance:tol)
        \\pic := picture(40pt,30pt)
        \\drawing pic do +(outline filled rgb(random(),0,0)) shifted (dx,0pt) end
        \\default pic
    ;
    const first = "width:=3pt;finish:=19pt;tol:=0.01pt;dx:=0pt\n" ++ draw;
    const edits = [_][]const u8{
        "width:=3pt;finish:=19pt;tol:=0.01pt;dx:=4pt\n" ++ draw,
        "width:=6pt;finish:=19pt;tol:=0.01pt;dx:=4pt\n" ++ draw,
        "width:=6pt;finish:=24pt;tol:=0.01pt;dx:=4pt\n" ++ draw,
        first,
    };
    for ([_][]const u8{ "1", "4" }) |jobs| {
        const script = try context.script("stroke-watch", first);
        var process: Watch = undefined;
        try process.init(context, &.{ script, "--json", "--jobs", jobs, "--output", "stroke-watch.svg" });
        defer process.deinit();
        _ = try process.outcome("success");
        const original = try context.read("stroke-watch.svg");
        for (edits) |edit| {
            _ = try context.script("stroke-watch", edit);
            _ = try process.outcome("success");
            _ = try context.command("run", script, &.{ "--jobs", jobs, "--output", "stroke-ref.svg" }, true);
            try t.expectEqualStrings(try context.read("stroke-ref.svg"), try context.read("stroke-watch.svg"));
        }
        try t.expectEqualStrings(original, try context.read("stroke-watch.svg"));
        _ = try context.script("stroke-watch", "width:=3pt;finish:=19pt;tol:=0pt;dx:=0pt\n" ++ draw);
        _ = try process.outcome("error");
        try t.expectEqualStrings(original, try context.read("stroke-watch.svg"));
        _ = try context.script("stroke-watch", first);
        _ = try process.outcome("success");
        try t.expectEqualStrings(original, try context.read("stroke-watch.svg"));
        try process.finish(.TERM);
    }
}
