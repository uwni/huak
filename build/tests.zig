//! Unit, integration and acceptance tests, and the OCCT projection tests.
const std = @import("std");
const space_contracts = @import("../tests/fixtures/space/contracts.zig");
const space_build = @import("space.zig");
const Import = std.Build.Module.Import;
const Configuration = @import("Configuration.zig");
const module_graph = @import("modules.zig");
const executables = @import("executables.zig");
const Modules = module_graph.Modules;
const Fixtures = module_graph.Fixtures;
const EditorTools = executables.EditorTools;
const module = module_graph.module;
const editor_grammar = executables.editor_grammar;
const editor_configuration = executables.editor_configuration;
const program = executables.program;

pub const Suite = enum { language, animation, cli, native_binding, typst, language_native, math, language_aggregates, output_batch, workers, typst_parallel, units, standard_library, drawing, pen_envelope, region_render, outlines, animation_native, abi, rust_targets, cli_options, disassemble, region_benchmark, metapost_benchmark, vm_dispatch, stdlib_catalog, region, region_operations, geometry, concurrency, backend, tools, hygiene, space_cpp, space, playground, vscode };

pub fn wantsOptIn(selected: ?[]const Suite, suite: Suite) bool {
    const list = selected orelse return false;
    return std.mem.findScalar(Suite, list, suite) != null;
}

pub fn onlyPlayground(selected: ?[]const Suite) bool {
    const list = selected orelse return false;
    for (list) |suite| if (suite != .playground) return false;
    return list.len > 0;
}

fn wants(selected: ?[]const Suite, candidates: []const Suite) bool {
    const list = selected orelse return true;
    for (candidates) |suite| if (std.mem.findScalar(Suite, list, suite) != null) return true;
    return false;
}

pub fn addTests(b: *std.Build, config: Configuration, modules: Modules, fixtures: Fixtures, cli: *std.Build.Step.Compile, editors: EditorTools, all_tests: *std.Build.Step, selected: ?[]const Suite, filters: []const []const u8) void {
    const native = modules.native;
    const huak = modules.huak;
    const sample = fixtures.sample;
    const drawing = fixtures.drawing;
    const fixture_options = b.addOptions();
    fixture_options.addOptionPathUntracked("library_path", config.typst.library);
    fixture_options.addOptionPath("incompatible_path", fixture(b, config, "incompatible", true).getEmittedBin());
    fixture_options.addOptionPath("incomplete_path", fixture(b, config, "incomplete", false).getEmittedBin());
    const loader_options: Import = .{ .name = "test_options", .module = fixture_options.createModule() };
    const test_options: Import = .{ .name = "test_options", .module = modules.options.module };
    const cli_options = b.addOptions();
    cli_options.addOptionPath("executable_path", cli.getEmittedBin());
    cli_options.addOptionPathUntracked("library_path", config.typst.library);
    cli_options.addOption([]const u8, "huak_version", @import("../build.zig.zon").version);
    const cli_options_mod = module(b, config.target, config.optimize, "cli/options.zig", &.{ modules.clap, huak });
    const suites = [_]struct { source: []const u8, id: Suite, imports: []const Import, native: bool = true, group: ?Suite = null }{
        .{ .source = "tests/cli.zig", .id = .cli, .imports = &.{ native, .{ .name = "test_options", .module = cli_options.createModule() }, modules.xml, modules.tooling }, .group = .language },
        .{ .source = "cli/disassemble.zig", .id = .disassemble, .imports = &.{huak}, .native = false, .group = .cli },
        .{ .source = "tests/native_binding.zig", .id = .native_binding, .imports = &.{ modules.binding, test_options } },
        .{ .source = "tests/typst.zig", .id = .typst, .imports = &.{ native, sample, loader_options } },
        .{ .source = "tests/language.zig", .id = .language_native, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/math.zig", .id = .math, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/aggregates.zig", .id = .language_aggregates, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/output_batch.zig", .id = .output_batch, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/workers.zig", .id = .workers, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/typst_parallel.zig", .id = .typst_parallel, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/units.zig", .id = .units, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/standard_library.zig", .id = .standard_library, .imports = &.{ native, huak, test_options }, .group = .language },
        .{ .source = "tests/drawing.zig", .id = .drawing, .imports = &.{ native, huak, drawing, test_options } },
        .{ .source = "tests/pens.zig", .id = .pen_envelope, .imports = &.{huak}, .native = false },
        .{ .source = "tests/regions.zig", .id = .region_render, .imports = &.{ native, huak, test_options } },
        .{ .source = "tests/outlines.zig", .id = .outlines, .imports = &.{ native, huak, test_options } },
        .{ .source = "tests/animation.zig", .id = .animation_native, .imports = &.{ native, huak, test_options }, .group = .animation },
        .{ .source = "tests/abi.zig", .id = .abi, .imports = &.{ native, modules.binding, huak, test_options } },
        .{ .source = "build/rust.zig", .id = .rust_targets, .imports = &.{}, .native = false },
        .{ .source = "bench/regions_compare.zig", .id = .region_benchmark, .imports = &.{modules.clap}, .native = false },
        .{ .source = "bench/pen_compare/metapost.zig", .id = .metapost_benchmark, .imports = &.{modules.drawing}, .native = false },
        .{ .source = "stdlib/catalog.zig", .id = .stdlib_catalog, .imports = &.{}, .native = false },
        .{ .source = "tests/region/regressions.zig", .id = .region, .imports = &.{fixtures.regions}, .native = false },
        .{ .source = "tests/region.zig", .id = .region_operations, .imports = &.{modules.drawing}, .native = false },
        .{ .source = "src/concurrency/Workers.zig", .id = .concurrency, .imports = &.{}, .native = false },
    };
    inline for (suites) |suite| {
        const match = if (suite.group) |group| wants(selected, &.{ suite.id, group }) else wants(selected, &.{suite.id});
        if (match) {
            const root = module(b, config.target, config.optimize, suite.source, suite.imports);
            const command = b.addRunArtifact(b.addTest(.{ .name = @tagName(suite.id), .root_module = root, .use_llvm = config.use_llvm, .filters = filters }));
            if (suite.native) config.typst.loadIn(command);
            all_tests.dependOn(&command.step);
        }
    }
    if (wants(selected, &.{.vm_dispatch})) {
        const imports = module_graph.profiledImports(b, config, modules.options);
        const root = module(b, config.target, config.optimize, "bench/vm_dispatch.zig", &imports);
        all_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "vm_dispatch", .root_module = root, .use_llvm = config.use_llvm, .filters = filters })).step);
    }
    if (wants(selected, &.{.cli_options})) {
        all_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "cli_options", .root_module = cli_options_mod, .use_llvm = config.use_llvm, .filters = filters })).step);
    }
    if (wants(selected, &.{.geometry})) {
        all_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "geometry", .root_module = modules.drawing.module, .use_llvm = config.use_llvm, .filters = filters })).step);
    }
    if (wants(selected, &.{ .backend, .language, .animation })) {
        const pure = b.addRunArtifact(b.addTest(.{ .name = "backend", .root_module = modules.huak.module, .use_llvm = config.use_llvm, .filters = filters }));
        all_tests.dependOn(&pure.step);
    }
    if (wants(selected, &.{.tools})) {
        const editor_options = b.addOptions();
        editor_options.addOptionPathUntracked("library_path", config.typst.library);
        editor_options.addOptionPath("formatter_path", editors.formatter.getEmittedBin());
        editor_options.addOptionPath("language_server_path", editors.language_server.getEmittedBin());
        const editor_tests = b.addRunArtifact(b.addTest(.{ .name = "editor-tools", .use_llvm = config.use_llvm, .filters = filters, .root_module = module(b, config.target, config.optimize, "tests/editor_tools.zig", &.{ modules.tooling, modules.native, .{ .name = "test_options", .module = editor_options.createModule() } }) }));
        config.typst.loadIn(editor_tests);
        all_tests.dependOn(&editor_tests.step);
        // The editor files against what the language and the tools define.
        const command_line: Import = .{ .name = "cli_options", .module = cli_options_mod };
        const contract = module(b, config.target, config.optimize, "tests/editor_contract.zig", &.{ modules.huak, command_line });
        contract.addAnonymousImport("editor_grammar", .{ .root_source_file = b.path(editor_grammar) });
        contract.addAnonymousImport("editor_configuration", .{ .root_source_file = b.path(editor_configuration) });
        for ([_][2][]const u8{ .{ "extension_main", "extension.js" }, .{ "extension_render", "render.js" }, .{ "extension_preview", "preview.js" }, .{ "extension_watch", "watch.js" }, .{ "extension_outputs", "outputs.js" } }) |file|
            contract.addAnonymousImport(file[0], .{ .root_source_file = b.path(b.fmt("editors/vscode/src/{s}", .{file[1]})) });
        all_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "editor-contract", .use_llvm = config.use_llvm, .filters = filters, .root_module = contract })).step);
        all_tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "tooling", .use_llvm = config.use_llvm, .filters = filters, .root_module = modules.tooling.module })).step);
    }
    if (wants(selected, &.{.hygiene})) {
        const hygiene = module(b, config.target, config.optimize, "tests/repo_hygiene.zig", &.{});
        hygiene.addAnonymousImport("space_projection_h", .{ .root_source_file = b.path("src/drawing/space/projection.h") });
        hygiene.addAnonymousImport("space_readme", .{ .root_source_file = b.path("src/drawing/space/README.md") });
        hygiene.addAnonymousImport("libtypst_h", .{ .root_source_file = b.path("libtypst/include/libtypst.h") });
        hygiene.addAnonymousImport("libtypst_manifest", .{ .root_source_file = b.path("libtypst/include/libtypst.json") });
        hygiene.addAnonymousImport("libtypst_readme", .{ .root_source_file = b.path("libtypst/README.md") });
        hygiene.addAnonymousImport("pre_commit_hook", .{ .root_source_file = b.path(".githooks/pre-commit") });
        hygiene.addAnonymousImport("vscode_package_json", .{ .root_source_file = b.path("editors/vscode/package.json") });
        hygiene.addAnonymousImport("vscode_package_lock", .{ .root_source_file = b.path("editors/vscode/package-lock.json") });
        hygiene.addAnonymousImport("vscode_build_zon", .{ .root_source_file = b.path("editors/vscode/build.zig.zon") });
        hygiene.addAnonymousImport("vscode_readme", .{ .root_source_file = b.path("editors/vscode/README.md") });
        const hygiene_tests = b.addRunArtifact(b.addTest(.{ .name = "hygiene", .use_llvm = config.use_llvm, .filters = filters, .root_module = hygiene }));
        hygiene_tests.has_side_effects = true;
        all_tests.dependOn(&hygiene_tests.step);
    }
    _ = program(b, config, .{ .name = "animation-references", .source = "tests/animation/references.zig", .step = "verify-animation", .description = "Generate native animation reference fixtures", .imports = &.{ modules.native, modules.huak, fixtures.animation, modules.options } });
}

/// Exercise the files a VSIX consumer receives without touching a Code profile.
pub fn addVsCodeTest(b: *std.Build, tests: *std.Build.Step, vsix: std.Build.LazyPath, runtime: std.Build.LazyPath) void {
    const unzip = b.addSystemCommand(&.{ "unzip", "-q" });
    unzip.addFileArg(vsix);
    unzip.addArg("-d");
    const installed = unzip.addOutputDirectoryArg("unpacked").path(b, "extension/native");
    for ([_][]const u8{ "bin", "lib", "share" }) |dir| {
        const diff = b.addSystemCommand(&.{ "diff", "-qr" });
        diff.addDirectoryArg(runtime.path(b, dir));
        diff.addDirectoryArg(installed.path(b, dir));
        tests.dependOn(&diff.step);
    }
    // No --libtypst or library search path override. The shipped libtypst
    // library must be discoverable relative to the extracted executable.
    const render = std.Build.Step.Run.create(b, "render with bundled huak");
    render.stdio = .inherit;
    render.addFileArg(installed.path(b, "bin/huak"));
    render.addArg("run");
    render.addFileArg(b.path("examples/space/torus.huak"));
    render.addArg("--output");
    _ = render.addOutputFileArg("torus.svg");
    tests.dependOn(&render.step);
}

pub fn addSpaceTests(b: *std.Build, config: Configuration, modules: Modules, cli: *std.Build.Step.Compile, backend: space_build.Backend, all_tests: *std.Build.Step, selected: ?[]const Suite) void {
    if (wants(selected, &.{ .space_cpp, .space })) {
        for (backend.checks) |check| all_tests.dependOn(check);
    }
    if (!wants(selected, &.{.space})) return;
    // Smooth light against exact light, through the statically linked adapter.
    const shading_exe = b.addExecutable(.{ .name = "space-shading", .use_llvm = config.use_llvm, .root_module = module(b, config.target, config.optimize, "tests/space_shading.zig", &.{ modules.huak, modules.space_c }) });
    backend.linkInto(shading_exe);
    const shading = b.addRunArtifact(shading_exe);
    all_tests.dependOn(&shading.step);
    for (space_contracts.names) |name| {
        const projection = runCli(b, config, cli, b.path(b.fmt("tests/fixtures/space/{s}.huak", .{name})));
        for ([_][]const u8{ "svg", "pdf" }) |extension| {
            projection.addArg("--output");
            const output = projection.addOutputFileArg2(b.fmt("{s}.{s}", .{ name, extension }), .{});
            // The colors the tones fixture draws are read from its SVG.
            if (std.mem.eql(u8, name, "tones") and std.mem.eql(u8, extension, "svg")) {
                const colors = b.addRunArtifact(b.addExecutable(.{ .name = "space-tones", .use_llvm = config.use_llvm, .root_module = module(b, config.target, config.optimize, "tests/space_tones.zig", &.{}) }));
                colors.addFileArg2(output, .{});
                all_tests.dependOn(&colors.step);
            }
        }
        all_tests.dependOn(&projection.step);
    }
    const painter_check = b.addRunArtifact(b.addExecutable(.{ .name = "space-painter-pdf", .use_llvm = config.use_llvm, .root_module = module(b, config.target, config.optimize, "tests/space_shading/painter_pdf.zig", &.{}) }));
    for ([_]struct { name: []const u8, colored: []const u8, translucent: []const u8 }{
        .{ .name = "painter-shaded-flat.pdf", .colored = "false", .translucent = "false" },
        .{ .name = "painter-shaded-trans.pdf", .colored = "false", .translucent = "true" },
        .{ .name = "painter-colored-flat.pdf", .colored = "true", .translucent = "false" },
        .{ .name = "painter-colored-trans.pdf", .colored = "true", .translucent = "true" },
    }) |case| {
        const run = runCli(b, config, cli, b.path("tests/space_shading/painter.huak"));
        run.addArgs(&.{ "--param", b.fmt("colored={s}", .{case.colored}), "--param", b.fmt("translucent={s}", .{case.translucent}) });
        run.addArg("--output");
        const pdf = run.addOutputFileArg2(case.name, .{});
        painter_check.addFileArg2(pdf, .{});
    }
    all_tests.dependOn(&painter_check.step);
}

fn runCli(b: *std.Build, config: Configuration, cli: *std.Build.Step.Compile, script: std.Build.LazyPath) *std.Build.Step.Run {
    const run = b.addRunArtifact(cli);
    run.addArg("run");
    run.addFileArg(script);
    run.addArg("--libtypst");
    run.addFileArg(config.typst.library);
    config.typst.loadIn(run);
    return run;
}

fn fixture(b: *std.Build, config: Configuration, name: []const u8, incompatible: bool) *std.Build.Step.Compile {
    const root = b.createModule(.{ .target = config.target, .optimize = .Debug, .link_libc = true });
    const headers = b.addWriteFiles();
    const header = headers.addCopyFile(b.path("libtypst/include/libtypst.h"), "libtypst.h");
    root.addIncludePath(header.dirname());
    root.addCSourceFile(.{ .file = b.path("tests/fixtures/typst_loader.c"), .flags = &.{ "-std=c11", if (incompatible) "-DTYPST_TEST_INCOMPATIBLE=1" else "-DTYPST_TEST_INCOMPATIBLE=0" } });
    return b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = root, .use_llvm = config.use_llvm });
}
