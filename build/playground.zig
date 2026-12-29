//! The Playground: its WebAssembly engine and site, the editor files it copies, and its tests.
const std = @import("std");
const rust = @import("rust.zig");
const module_graph = @import("modules.zig");
const executables = @import("executables.zig");
const engineModules = module_graph.engineModules;
const module = module_graph.module;
const editor_grammar = executables.editor_grammar;

pub fn addPlayground(
    b: *std.Build,
    host_target: std.Build.ResolvedTarget,
    filters: []const []const u8,
) *std.Build.Step {
    const step = b.step("playground", "Build the standalone browser Playground");
    // Only resolve the lazy WASI OCCT packages when targeting WASI; host
    // invocations (`zig build playground` or `zig build test -Dsuite=playground`)
    // delegate to `-Dtarget=wasm32-wasi` so desktop builds never fetch WASI deps.
    if (host_target.result.os.tag != .wasi) {
        const build_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "playground", "-Dtarget=wasm32-wasi", "-p" });
        build_cmd.setCwd(b.path("."));
        build_cmd.has_side_effects = true;
        const staged = build_cmd.addOutputDirectoryArg("playground");
        step.dependOn(&b.addInstallDirectory(.{
            .source_dir = staged.path(b, "playground"),
            .install_dir = .prefix,
            .install_subdir = "playground",
        }).step);

        const test_cmd = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test", "-Dsuite=playground", "-Dtarget=wasm32-wasi" });
        test_cmd.setCwd(b.path("."));
        test_cmd.has_side_effects = true;
        for (filters) |filter| test_cmd.addArg(b.fmt("-Dtest-filter={s}", .{filter}));
        return &test_cmd.step;
    }

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_features_add = std.Target.wasm.featureSet(&.{.exception_handling}),
    });
    const modules = engineModules(b, target, .ReleaseSmall, .private);
    @import("../apps/playground/space_build.zig").link(b, modules.huak.module);

    const app = b.addExecutable(.{
        .name = "huak",
        .root_module = module(
            b,
            target,
            .ReleaseSmall,
            "apps/playground/main.zig",
            &.{ modules.huak, modules.native },
        ),
        .use_llvm = true,
    });
    const wasi = b.dependency("browser_wasi", .{});

    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = wasi.path("dist"),
        .include_extensions = &.{".js"},
        .install_dir = .prefix,
        .install_subdir = "playground/wasi",
    }).step);

    step.dependOn(&b.addInstallFile(
        wasi.path("LICENSE-MIT"),
        "playground/wasi/LICENSE-MIT",
    ).step);

    const cargo = rust.cargoCommand(b, &.{ "rustc", "--release", "--lib", "--crate-type", "staticlib" });
    app.step.dependOn(&cargo.step);

    const library = rust.setTarget(
        b,
        cargo,
        target.result,
        b.path("libtypst/target"),
    ).path(b, "release/libtypst.a");
    app.root_module.addObjectFile(library);

    const tests = b.addTest(.{
        .name = "playground",
        .root_module = app.root_module,
        .use_llvm = true,
        .filters = filters,
    });
    tests.step.dependOn(&cargo.step);
    tests.stack_size = 8 * 1024 * 1024;

    const check = b.addSystemCommand(&.{ "wasmtime", "-Wexceptions=y" });
    check.addArtifactArg(tests);

    app.root_module.export_symbol_names = &.{ "huak_input", "huak_set_files", "huak_render", "huak_result", "huak_result_len" };
    app.wasi_exec_model = .reactor;
    app.stack_size = 8 * 1024 * 1024;
    step.dependOn(&b.addInstallFile(
        app.getEmittedBin(),
        "playground/huak.wasm",
    ).step);

    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("apps/playground/site"),
        .install_dir = .prefix,
        .install_subdir = "playground",
    }).step);

    installPlaygroundEditor(b, step);
    const catalog = b.addRunArtifact(b.addExecutable(.{
        .name = "playground-catalog",
        .root_module = module(
            b,
            b.graph.host,
            .ReleaseSafe,
            "apps/playground/catalog.zig",
            &.{},
        ),
    }));
    const sources = b.addWriteFiles();
    _ = sources.addCopyDirectory(
        b.path("examples"),
        "examples",
        .{ .include_extensions = &.{ ".huak", ".csv", ".json" } },
    );
    const packages = [_][]const u8{ "arrows", "brushes", "circuit", "nodegraph", "plot" };
    for (packages) |pkg| {
        const root = b.fmt("packages/{s}", .{pkg});
        _ = sources.addCopyFile(b.path(b.fmt("{s}/huak.zon", .{root})), b.fmt("{s}/huak.zon", .{root}));
        _ = sources.addCopyFile(b.path(b.fmt("{s}/{s}.huak", .{ root, pkg })), b.fmt("{s}/{s}.huak", .{ root, pkg }));
        _ = sources.addCopyDirectory(
            b.path(b.fmt("{s}/{s}", .{ root, pkg })),
            b.fmt("{s}/{s}", .{ root, pkg }),
            .{ .include_extensions = &.{ ".huak", ".csv", ".json" } },
        );
        _ = sources.addCopyDirectory(
            b.path(b.fmt("{s}/examples", .{root})),
            b.fmt("{s}/examples", .{root}),
            .{ .include_extensions = &.{ ".huak", ".csv", ".json" } },
        );
    }
    for ([_][]const u8{ "distribution.csv", "spectrum.csv" }) |data| {
        _ = sources.addCopyFile(b.path(b.fmt("packages/brushes/{s}", .{data})), b.fmt("packages/brushes/{s}", .{data}));
    }
    catalog.addDirectoryArg(sources.getDirectory());
    const index = catalog.addOutputFileArg2("examples.json", .{});
    tests.root_module.addAnonymousImport(
        "example-catalog",
        .{ .root_source_file = index },
    );
    tests.root_module.addAnonymousImport(
        "space_contracts",
        .{ .root_source_file = b.path("tests/fixtures/space/contracts.zig") },
    );

    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("src/drawing/space/licenses"),
        .install_dir = .prefix,
        .install_subdir = "playground/licenses/occt",
    }).step);

    step.dependOn(&b.addInstallFile(index, "playground/examples.json").step);
    return &check.step;
}

fn installPlaygroundEditor(b: *std.Build, step: *std.Build.Step) void {
    const monaco = b.dependency("monaco", .{});
    const grammars = b.dependency("tm_grammars", .{});
    const themes = b.dependency("tm_themes", .{});
    const modules = [_][]const u8{
        "editor-core.mjs",
        "editor-worker-main.mjs",
        "editor-worker.mjs",
        "shiki.mjs",
        "shiki-wasm.mjs",
        "cache.mjs",
        "util.mjs",
    };
    for (modules) |file| {
        step.dependOn(&b.addInstallFile(monaco.path(b.fmt("dist/{s}", .{file})), b.fmt("playground/monaco/{s}", .{file})).step);
    }
    step.dependOn(&b.addInstallFile(
        monaco.path("LICENSE"),
        "playground/monaco/LICENSE",
    ).step);

    step.dependOn(&b.addInstallFile(
        b.path(editor_grammar),
        "playground/syntax/huak.json",
    ).step);

    step.dependOn(&b.addInstallFile(
        grammars.path("grammars/typst.json"),
        "playground/syntax/typst.json",
    ).step);

    step.dependOn(&b.addInstallFile(
        themes.path("themes/light-plus.json"),
        "playground/syntax/light-plus.json",
    ).step);

    for ([_][]const u8{ "LICENSE", "NOTICE" }) |file| {
        step.dependOn(&b.addInstallFile(
            grammars.path(file),
            b.fmt("playground/syntax/grammars-{s}", .{file}),
        ).step);
        step.dependOn(&b.addInstallFile(
            themes.path(file),
            b.fmt("playground/syntax/themes-{s}", .{file}),
        ).step);
    }
}
