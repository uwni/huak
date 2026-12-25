//! `huak doc`: extract package documentation, verify/render ```huak``` and
//! ```example``` doc blocks, and typeset PDF / HTML / Typst source via libtypst.
const std = @import("std");
const huak = @import("huak");
const typst = @import("libtypst");
const flags = @import("options.zig");
const Session = @import("Session.zig");
const Report = @import("Report.zig");
const execution = @import("execution.zig");
const Manifest = huak.tooling.SourceLoader.Manifest;
const doc_extract = huak.tooling.doc_extract;
const doc_render = huak.tooling.doc_render;

const SelfPackageOverlay = struct {
    package_name: []const u8,
    entry_path: []const u8,
    entry_source: []const u8,

    fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) anyerror!huak.language.compiler.ResolvedSource {
        return error.FileNotFound;
    }

    fn package(ctx: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8, _: *?huak.language.compiler.Diagnostic) anyerror!huak.language.compiler.ResolvedSource {
        const self: *const SelfPackageOverlay = @ptrCast(@alignCast(ctx));
        if (std.mem.startsWith(u8, path, "@self/") and std.mem.eql(u8, path["@self/".len..], self.package_name)) {
            return .{ .name = self.entry_path, .source = self.entry_source };
        }
        return error.FileNotFound;
    }
};

const ResolvedTarget = struct {
    entry_path: []const u8,
    package_dir: []const u8,
    meta: doc_extract.Metadata,
};

pub fn run(session: *Session, report: *Report) !void {
    const arena = report.allocator;
    const io = session.io;
    const input_path = session.options.script orelse ".";
    const target = try resolveTarget(io, arena, input_path, report);
    const entry_source = std.Io.Dir.cwd().readFileAlloc(io, target.entry_path, arena, .unlimited) catch |err|
        return report.fail("{s}: cannot read entry file: {s}", .{ target.entry_path, @errorName(err) });

    const frontend: huak.tooling.Frontend = .{
        .allocator = session.allocator,
        .io = io,
        .source_parser = if (session.typesetter) |*library| .init(library) else |err| err,
        .package_paths = session.package_paths,
    };
    var diagnostic: ?huak.language.compiler.Diagnostic = null;
    const pkg = doc_extract.extract(&frontend, arena, entry_source, target.entry_path, target.meta, &diagnostic) catch |err| {
        if (diagnostic) |*detail| {
            report.print(target.entry_path, entry_source, detail);
            return error.Reported;
        }
        return err;
    };

    const format = resolveFormat(session.options);
    const virtual_files, const rendered_flags = try processExamples(session, arena, target, entry_source, pkg, report);
    const typst_source = try doc_render.renderTypst(arena, pkg, rendered_flags);

    const out_path: ?[]const u8 = session.options.doc_output orelse if (session.options.doc_check) null else try defaultOutputPath(arena, pkg.meta.name, format);

    if (format == .typst) {
        if (out_path) |path| {
            try writeFileCreatingParents(io, path, typst_source, report);
            if (virtual_files.len != 0) {
                const out_dir = std.Io.Dir.path.dirname(path) orelse ".";
                for (virtual_files) |vf| {
                    const asset_full = try std.Io.Dir.path.join(arena, &.{ out_dir, vf.path });
                    try writeFileCreatingParents(io, asset_full, vf.data, report);
                }
            }
            std.debug.print("wrote {s} ({d} bytes)\n", .{ path, typst_source.len });
        }
        return;
    }

    const library = if (session.typesetter) |*lib| lib else |err| return report.fail("huak: cannot load libtypst '{s}': {s}", .{ session.library_path, @errorName(err) });
    const fonts = try loadFonts(io, arena, session.options.fonts, report);
    for (session.options.font_dirs) |font_dir| {
        const dir = std.Io.Dir.cwd().openDir(io, font_dir, .{}) catch |err|
            return report.fail("huak: cannot open font directory '{s}': {s}", .{ font_dir, @errorName(err) });
        dir.close(io);
    }

    const target_input = [_]typst.Input{.{ .key = "huak-target", .value = if (format == .html) "html" else "paged" }};
    var engine = library.createEngineWithOptions(&.{
        .font_sources = fonts,
        .font_dirs = session.options.font_dirs,
        .system_fonts = session.options.system_fonts,
        .use_bundled_fonts = session.options.bundled_fonts,
        .html = format == .html,
        .files = virtual_files,
        .inputs = &target_input,
    }) catch |err| {
        var msg = library.lastError() catch null;
        defer if (msg) |*m| m.deinit();
        if (msg) |*m| if (m.bytes().len != 0) return report.fail("huak doc: {s}", .{m.bytes()});
        return report.fail("huak doc: cannot initialize Typst engine: {s}", .{@errorName(err)});
    };
    defer engine.deinit();

    switch (format) {
        .pdf => {
            var document = engine.compile(typst_source) catch |err| {
                var msg = library.lastError() catch null;
                defer if (msg) |*m| m.deinit();
                if (msg) |*m| if (m.bytes().len != 0) return report.fail("huak doc: Typst compilation failed:\n{s}", .{m.bytes()});
                return report.fail("huak doc: Typst compilation failed: {s}", .{@errorName(err)});
            };
            defer document.deinit();
            var pdf = document.exportPdfWithOptions(.{ .creator = "huak doc" }) catch |err| {
                var msg = library.lastError() catch null;
                defer if (msg) |*m| m.deinit();
                if (msg) |*m| if (m.bytes().len != 0) return report.fail("huak doc: PDF export failed: {s}", .{m.bytes()});
                return report.fail("huak doc: PDF export failed: {s}", .{@errorName(err)});
            };
            defer pdf.deinit();
            if (out_path) |path| {
                try writeFileCreatingParents(io, path, pdf.bytes(), report);
                std.debug.print("wrote {s} ({d} bytes)\n", .{ path, pdf.bytes().len });
            }
        },
        .html => {
            var html = engine.compileHtml(typst_source) catch |err| {
                var msg = library.lastError() catch null;
                defer if (msg) |*m| m.deinit();
                if (msg) |*m| if (m.bytes().len != 0) return report.fail("huak doc: HTML compilation failed:\n{s}", .{m.bytes()});
                return report.fail("huak doc: HTML compilation failed: {s}", .{@errorName(err)});
            };
            defer html.deinit();
            if (out_path) |path| {
                try writeFileCreatingParents(io, path, html.bytes(), report);
                std.debug.print("wrote {s} ({d} bytes)\n", .{ path, html.bytes().len });
            }
        },
        .typst => unreachable,
    }
}

fn processExamples(
    session: *Session,
    arena: std.mem.Allocator,
    target: ResolvedTarget,
    entry_source: []const u8,
    pkg: doc_extract.PackageDoc,
    report: *Report,
) !struct { []const typst.VirtualFile, []const bool } {
    const count = pkg.examples.len;
    const rendered = try arena.alloc(bool, count);
    @memset(rendered, false);
    if (count == 0) return .{ &.{}, rendered };

    var overlay_state: SelfPackageOverlay = .{
        .package_name = pkg.meta.name,
        .entry_path = target.entry_path,
        .entry_source = entry_source,
    };
    const frontend: huak.tooling.Frontend = .{
        .allocator = session.allocator,
        .io = session.io,
        .source_parser = if (session.typesetter) |*library| .init(library) else |err| err,
        .overlay = .{ .ptr = &overlay_state, .vtable = &.{ .resolve = SelfPackageOverlay.resolve, .package = SelfPackageOverlay.package } },
        .package_paths = session.package_paths,
    };
    const virtual_path = try std.Io.Dir.path.join(arena, &.{ target.package_dir, "__doc_example__.huak" });
    var files: std.ArrayList(typst.VirtualFile) = .empty;
    const workers = huak.Workers.init(session.io, session.options.jobs);

    for (pkg.examples, 0..) |example, idx| {
        if (example.kind == .ignore) continue;
        const label = try arena.print("{s} (doc example #{d} in {s})", .{ target.entry_path, example.id, example.owner });
        if (example.kind == .check or !session.options.doc_render_examples) {
            if (session.options.doc_check or example.kind == .render) {
                var diag: ?huak.language.compiler.Diagnostic = null;
                frontend.check(example.code, virtual_path, &diag) catch |err| {
                    if (diag) |*detail| {
                        if (detail.fileName()) |f| if (std.mem.eql(u8, f, virtual_path)) detail.setSource(label, example.code);
                        report.print(label, example.code, detail);
                        return error.Reported;
                    }
                    return report.fail("{s}: {s}", .{ label, @errorName(err) });
                };
            }
            continue;
        }
        // Execute ```example``` block and capture its default output as in-memory SVG.
        const library = if (session.typesetter) |*lib| lib else |err| return report.fail("huak: cannot load libtypst '{s}': {s}", .{ session.library_path, @errorName(err) });
        var diag: ?huak.language.compiler.Diagnostic = null;
        var program = frontend.compile(example.code, virtual_path, &diag) catch |err| {
            if (diag) |*detail| {
                if (detail.fileName()) |f| if (std.mem.eql(u8, f, virtual_path)) detail.setSource(label, example.code);
                report.print(label, example.code, detail);
                return error.Reported;
            }
            return report.fail("{s}: {s}", .{ label, @errorName(err) });
        };
        defer program.deinit();

        var meshes: huak.core.DisplayList.MeshStore = .init(std.heap.c_allocator);
        defer meshes.deinit();
        var run_opts = session.options;
        const default_out = [_]flags.Output{.{ .name = huak.language.bytecode.Output.default_name, .path = example.asset_path }};
        run_opts.outputs = &default_out;
        var batch = try execution.execute(session.allocator, session.io, .{
            .typst = library,
            .projection = huak.Projection.linked(),
            .meshes = &meshes,
            .workers = workers,
        }, &program, run_opts, label, example.code, report);
        defer batch.deinit();

        var render_scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer render_scratch.deinit();
        var render_diag: ?typst.Buffer = null;
        defer if (render_diag) |*m| m.deinit();
        var svg = batch.render(render_scratch.allocator(), 0, .svg, workers, &render_diag) catch |err| {
            if (render_diag) |*m| return report.fail("{s}: render failed: {s}", .{ label, m.bytes() });
            return report.fail("{s}: render failed: {s}", .{ label, @errorName(err) });
        };
        defer svg.deinit();

        const owned_svg = try arena.dupe(u8, svg.bytes());
        try files.append(arena, .{ .path = example.asset_path, .data = owned_svg });
        rendered[idx] = true;
    }

    return .{ try files.toOwnedSlice(arena), rendered };
}

fn resolveTarget(io: std.Io, arena: std.mem.Allocator, input_path: []const u8, report: *Report) !ResolvedTarget {
    const canonical = std.Io.Dir.cwd().realPathFileAlloc(io, input_path, arena) catch |err|
        return report.fail("{s}: cannot open path: {s}", .{ input_path, @errorName(err) });

    // Directory mode: load `<dir>/huak.zon` and `<dir>/<name>.huak`.
    if (std.Io.Dir.cwd().openDir(io, canonical, .{})) |opened| {
        opened.close(io);
        const manifest_path = try std.Io.Dir.path.join(arena, &.{ canonical, Manifest.file_name });
        const manifest_bytes = std.Io.Dir.cwd().readFileAllocOptions(io, manifest_path, arena, .limited(Manifest.max_bytes), .of(u8), 0) catch |err|
            return report.fail("{s}: cannot read {s}: {s}", .{ input_path, Manifest.file_name, @errorName(err) });
        var fail_diag: ?huak.language.compiler.Diagnostic = null;
        const manifest = Manifest.parse(arena, manifest_path, manifest_bytes, &fail_diag) catch |err| {
            if (fail_diag) |*detail| {
                report.print(manifest_path, manifest_bytes, detail);
                return error.Reported;
            }
            return report.fail("{s}: invalid manifest: {s}", .{ manifest_path, @errorName(err) });
        };
        const pkg_name = manifest.fields.name orelse
            return report.fail("{s}: manifest must declare `.name` for `huak doc`", .{manifest_path});
        const entry_name = try arena.print("{s}.huak", .{pkg_name});
        const entry_path = try std.Io.Dir.path.join(arena, &.{ canonical, entry_name });
        return .{
            .entry_path = entry_path,
            .package_dir = canonical,
            .meta = .{
                .name = pkg_name,
                .version = manifest.fields.version,
                .description = manifest.fields.description,
                .license = manifest.fields.license,
                .repository = manifest.fields.repository,
            },
        };
    } else |_| {}

    // Single `.huak` file mode: optionally inherit metadata from sibling `huak.zon`.
    const dir = std.Io.Dir.path.dirname(canonical) orelse ".";
    const stem = std.Io.Dir.path.stem(canonical);
    var meta: doc_extract.Metadata = .{ .name = stem };
    const manifest_path = try std.Io.Dir.path.join(arena, &.{ dir, Manifest.file_name });
    if (std.Io.Dir.cwd().readFileAllocOptions(io, manifest_path, arena, .limited(Manifest.max_bytes), .of(u8), 0)) |bytes| {
        var fail_diag: ?huak.language.compiler.Diagnostic = null;
        if (Manifest.parse(arena, manifest_path, bytes, &fail_diag)) |manifest| {
            if (manifest.fields.name) |n| if (std.mem.eql(u8, n, stem)) {
                meta.version = manifest.fields.version;
                meta.description = manifest.fields.description;
                meta.license = manifest.fields.license;
                meta.repository = manifest.fields.repository;
            };
        } else |_| {}
    } else |_| {}
    return .{ .entry_path = canonical, .package_dir = dir, .meta = meta };
}

fn resolveFormat(options: flags.Options) flags.DocFormat {
    if (options.doc_format) |fmt| return fmt;
    if (options.doc_output) |path| {
        const ext = std.Io.Dir.path.extension(path);
        if (std.mem.eql(u8, ext, ".html") or std.mem.eql(u8, ext, ".htm")) return .html;
        if (std.mem.eql(u8, ext, ".typ")) return .typst;
    }
    return .pdf;
}

fn defaultOutputPath(arena: std.mem.Allocator, pkg_name: []const u8, format: flags.DocFormat) ![]u8 {
    const ext = switch (format) {
        .pdf => "pdf",
        .html => "html",
        .typst => "typ",
    };
    return arena.print("{s}.{s}", .{ pkg_name, ext });
}

fn loadFonts(io: std.Io, arena: std.mem.Allocator, font_paths: []const []const u8, report: *Report) ![]const typst.FontSource {
    const fonts = try arena.alloc(typst.FontSource, font_paths.len);
    for (fonts, font_paths) |*font, font_path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, font_path, arena, .unlimited) catch |err|
            return report.fail("huak: cannot read font '{s}': {s}", .{ font_path, @errorName(err) });
        font.* = .{ .data = bytes };
    }
    return fonts;
}

fn writeFileCreatingParents(io: std.Io, path: []const u8, bytes: []const u8, report: *Report) !void {
    const dir = std.Io.Dir.cwd();
    if (std.Io.Dir.path.dirname(path)) |parent| {
        if (parent.len != 0 and !std.mem.eql(u8, parent, ".")) {
            dir.createDirPath(io, parent) catch |err|
                return report.fail("huak doc: cannot create directory '{s}': {s}", .{ parent, @errorName(err) });
        }
    }
    dir.writeFile(io, .{ .sub_path = path, .data = bytes }) catch |err|
        return report.fail("huak doc: cannot write '{s}': {s}", .{ path, @errorName(err) });
}
