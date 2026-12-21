const std = @import("std");
const space_build = @import("build/space.zig");
const rust = @import("build/rust.zig");
const Import = std.Build.Module.Import;
const playground = @import("build/playground.zig");
const Configuration = @import("build/Configuration.zig");
const module_graph = @import("build/modules.zig");
const executables = @import("build/executables.zig");
const benchmarks = @import("build/benchmarks.zig");
const lint = @import("build/lint.zig");
const tests = @import("build/tests.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const prebuilt = b.option(
        []const u8,
        "libtypst",
        "Use an independently built libtypst instead of building it",
    );
    const test_step = b.step("test", "Run tests (filter with -Dsuite=..., -Dtest-filter=...)");
    const suites = b.option([]const tests.Suite, "suite", "Test suites to run (repeatable)");
    addVsCode(b, prebuilt, if (tests.wantsOptIn(suites, .vscode)) test_step else null);
    const test_filters = b.option([]const []const u8, "test-filter", "Filter unit test names (repeatable)") orelse &.{};
    const playground_test = playground.addPlayground(b, test_filters);
    if (tests.wantsOptIn(suites, .playground)) test_step.dependOn(playground_test);
    switch (target.result.os.tag) {
        .macos, .linux => {},
        else => {
            const message = "huak desktop currently supports macOS and Linux";
            b.getInstallStep().dependOn(&b.addFail(message).step);
            if (!tests.onlyPlayground(suites)) {
                test_step.dependOn(&b.addFail(message ++ "; pass -Dsuite=playground for Wasm tests").step);
            }
            return;
        },
    }
    const name = Configuration.sharedLibraryName(target, "typst");
    const typst = rust.libtypst(
        b,
        target,
        optimize,
        name,
        prebuilt,
    );
    b.getInstallStep().dependOn(typst.install);
    const tools = b.step(
        "tools",
        "Build and install the desktop executables",
    );
    b.getInstallStep().dependOn(tools);
    // Zig 0.17's x86_64 ELF backend emits unresolved debug references for C
    // function types; LLVM correctly keeps dynamically bound symbols unlinked.
    const config: Configuration = .{
        .target = target,
        .optimize = optimize,
        .typst = typst,
        .use_llvm = if (target.result.os.tag == .linux and target.result.cpu.arch == .x86_64) true else null,
    };

    const modules = module_graph.addModules(b, config);
    const occt = @import("build/occt.zig").build(b, target, optimize);
    const backend = space_build.build(
        b,
        target,
        optimize,
        occt,
    );
    const runtime_options = b.addOptions();
    const runtime_name = Configuration.runtimeLibraryName(b, target, name);

    runtime_options.addOption(
        []const u8,
        "library_path",
        b.option(
            []const u8,
            "runtime-libtypst",
            "Override the installed tools' default libtypst name or path",
        ) orelse runtime_name,
    );
    runtime_options.addOption([]const u8, "projection_library_path", backend.runtime_name);
    const desktop: Import = .{
        .name = "host_options",
        .module = runtime_options.createModule(),
    };
    const cli = executables.addCli(
        b,
        config,
        modules,
        desktop,
        tools,
    );
    b.getInstallStep().dependOn(backend.install);
    const run = executables.runInstalled(
        b,
        config,
        cli,
        backend.install,
    );
    run.addPassthruArgs();
    b.step("run", "Run the huak script CLI").dependOn(&run.step);
    const editors = executables.addEditorTools(
        b,
        config,
        modules,
        desktop,
        tools,
    );
    const fixtures = module_graph.fixtureModules(
        b,
        config,
        modules,
    );
    executables.addExamples(
        b,
        config,
        modules,
        fixtures,
        desktop,
    );
    benchmarks.addBenchmarks(
        b,
        config,
        modules,
        fixtures,
        cli,
        backend.install,
        desktop,
    );
    tests.addTests(
        b,
        config,
        modules,
        fixtures,
        cli.artifact,
        editors,
        test_step,
        suites,
        test_filters,
    );
    tests.addSpaceTests(
        b,
        config,
        modules,
        cli.artifact,
        backend,
        test_step,
        suites,
    );

    lint.addLint(b);
}

/// Reuse the desktop install graph in its own prefix. The extension runs on
/// the host, independently of the caller's target, optimization and zig-out.
fn addVsCode(b: *std.Build, prebuilt: ?[]const u8, verify: ?*std.Build.Step) void {
    const release = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "-Doptimize=ReleaseFast", "-p" });
    release.setCwd(b.path("."));
    release.has_side_effects = true;
    const runtime = release.addOutputDirectoryArg("desktop");
    if (prebuilt) |path| release.addPrefixedFileArg("-Dlibtypst=", b.graph.cwdRelativePath(path));

    const package = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "-p" });
    package.setCwd(b.path("editors/vscode"));
    package.has_side_effects = true; // Let the nested build track its inputs.
    const vsix = package.addOutputDirectoryArg("vscode").path(b, "huak.vsix");
    package.addPrefixedDirectoryArg("-Druntime=", runtime);
    b.step("vscode-package", "Package the VS Code extension and ReleaseFast desktop runtime").dependOn(&b.addInstallFile(vsix, "huak.vsix").step);
    if (verify) |step| tests.addVsCodeTest(b, step, vsix, runtime);

    const profile = b.option([]const u8, "vscode-profile", "VS Code profile name (defaults to the Code CLI's profile)");
    const install = b.addSystemCommand(&.{ "code", "--install-extension" });
    install.addFileArg(vsix);
    install.addArg("--force");
    if (profile) |name| install.addArgs(&.{ "--profile", name });
    install.addPassthruArgs();
    install.has_side_effects = true;
    b.step("vscode-install", "Install the VS Code extension with its ReleaseFast desktop runtime").dependOn(&install.step);
}
