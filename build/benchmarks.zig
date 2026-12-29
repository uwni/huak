//! Every benchmark under the top-level `bench` step, selected via `-Dbench=...`.
const std = @import("std");
const Translator = @import("translate_c").Translator;
const Import = std.Build.Module.Import;
const Configuration = @import("Configuration.zig");
const module_graph = @import("modules.zig");
const executables = @import("executables.zig");
const Modules = module_graph.Modules;
const Fixtures = module_graph.Fixtures;
const module = module_graph.module;
const runProgram = executables.runProgram;
const desktopExecutable = executables.desktopExecutable;
const runInstalled = executables.runInstalled;

const Bench = enum { algebra, precision, lift, ribbon, visibility, expr, scalar, conditions, symbolic, colors, subdivision, color_function, color_math, color_graph, regions, regions_compare, path_storage, offset, compare, drawing, typst, language, vm, vm_dispatch, pen_motion, brushes, plot, brushes_process, workers, typst_parallel, outlines, animation, pen_envelope, pen_compare, copies, build_copies, outputs, space };

fn wants(selected: []const Bench, target: Bench) bool {
    return std.mem.findScalar(Bench, selected, target) != null;
}

pub fn addBenchmarks(b: *std.Build, config: Configuration, modules: Modules, fixtures: Fixtures, cli: *std.Build.Step.InstallArtifact, desktop: Import) void {
    const step = b.step("bench", "Run benchmarks (select with -Dbench=...)");
    const selected = b.option([]const Bench, "bench", "Benchmarks to run (repeatable)") orelse {
        step.dependOn(&b.addFail("select a benchmark with -Dbench=<name> (see zig build -h)").step);
        return;
    };
    const resources: Translator = .init(b.dependency("translate_c", .{}), .{ .c_source_file = b.path("bench/support/resources.h"), .target = config.target, .optimize = config.optimize });
    const metrics: Import = .{ .name = "metrics", .module = module(b, config.target, config.optimize, "bench/support/metrics.zig", &.{.{ .name = "resources", .module = resources.mod }}) };
    const programs = [_]struct { id: Bench, source: []const u8, imports: []const Import }{
        .{ .id = .algebra, .source = "bench/algebra.zig", .imports = &.{ modules.huak, metrics } },
        .{ .id = .precision, .source = "bench/precision.zig", .imports = &.{ modules.drawing, metrics } },
        .{ .id = .lift, .source = "bench/lift.zig", .imports = &.{ modules.drawing, metrics } },
        .{ .id = .ribbon, .source = "bench/ribbon.zig", .imports = &.{ modules.drawing, metrics } },
        .{ .id = .visibility, .source = "bench/visibility.zig", .imports = &.{ modules.drawing, metrics } },
        .{ .id = .scalar, .source = "bench/scalar.zig", .imports = &.{ modules.huak, metrics } },
        .{ .id = .conditions, .source = "bench/conditions.zig", .imports = &.{ modules.huak, metrics } },
        .{ .id = .color_math, .source = "bench/color_math.zig", .imports = &.{ modules.huak, metrics } },
        .{ .id = .color_graph, .source = "bench/color_graph.zig", .imports = &.{ modules.huak, metrics } },
        .{ .id = .regions, .source = "bench/regions.zig", .imports = &.{ fixtures.regions, metrics, modules.clap } },
        .{ .id = .regions_compare, .source = "bench/regions_compare.zig", .imports = &.{modules.clap} },
        .{ .id = .path_storage, .source = "bench/path_storage.zig", .imports = &.{modules.drawing} },
        .{ .id = .offset, .source = "bench/offset.zig", .imports = &.{modules.drawing} },
        .{ .id = .compare, .source = "bench/compare.zig", .imports = &.{} },
        .{ .id = .drawing, .source = "bench/drawing.zig", .imports = &.{ modules.native, fixtures.drawing_workflow, modules.options, metrics } },
        .{ .id = .typst, .source = "bench/typst.zig", .imports = &.{ modules.native, fixtures.sample, fixtures.typst_workflow, modules.options, metrics } },
        .{ .id = .language, .source = "bench/language.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .vm, .source = "bench/vm.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .expr, .source = "bench/expr.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .colors, .source = "bench/colors.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .subdivision, .source = "bench/subdivision.zig", .imports = &.{ modules.drawing, metrics } },
        .{ .id = .color_function, .source = "bench/color_function.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .symbolic, .source = "bench/symbolic.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .pen_motion, .source = "bench/pen_motion.zig", .imports = &.{modules.huak} },
        .{ .id = .brushes, .source = "bench/brushes.zig", .imports = &.{ modules.native, modules.huak, metrics } },
        .{ .id = .plot, .source = "packages/plot/bench/native.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics, .{ .name = "Counter", .module = module(b, config.target, config.optimize, "bench/support/Counter.zig", &.{}) } } },
        .{ .id = .brushes_process, .source = "bench/brushes_process.zig", .imports = &.{metrics} },
        .{ .id = .workers, .source = "bench/workers.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .typst_parallel, .source = "bench/typst_parallel.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .outlines, .source = "bench/outlines.zig", .imports = &.{ modules.native, modules.huak, modules.options, metrics } },
        .{ .id = .animation, .source = "bench/animation.zig", .imports = &.{ modules.native, modules.huak, fixtures.animation, modules.options, metrics } },
        .{ .id = .pen_envelope, .source = "bench/pen_envelope.zig", .imports = &.{modules.huak} },
        .{ .id = .pen_compare, .source = "bench/pen_compare.zig", .imports = &.{ modules.drawing, metrics } },
    };
    for (programs) |spec| if (wants(selected, spec.id)) {
        step.dependOn(&runProgram(b, config, b.fmt("bench-{s}", .{@tagName(spec.id)}), spec.source, spec.imports).step);
    };
    if (wants(selected, .vm_dispatch)) {
        const imports = module_graph.profiledImports(b, config, modules.options);
        const run = runProgram(b, config, "bench-vm_dispatch", "bench/vm_dispatch.zig", &imports);
        step.dependOn(&run.step);
    }
    if (wants(selected, .copies) or wants(selected, .build_copies)) {
        const copies = b.addInstallArtifact(desktopExecutable(b, config, "bench-copies", "bench/copies.zig", &.{ modules.native, modules.huak, desktop, metrics }), .{});
        if (wants(selected, .build_copies)) step.dependOn(&copies.step);
        if (wants(selected, .copies)) {
            const copies_run = runInstalled(b, config, copies);
            copies_run.addPassthruArgs();
            step.dependOn(&copies_run.step);
        }
    }
    if (wants(selected, .outputs)) {
        const batch = b.addExecutable(.{ .name = "bench-outputs", .use_llvm = config.use_llvm, .root_module = module(b, config.target, config.optimize, "bench/outputs.zig", &.{}) });
        const batch_run = b.addRunArtifact(batch);
        config.typst.loadIn(batch_run);
        batch_run.addArtifactArg(cli.artifact);
        batch_run.addFileArg(config.typst.library);
        batch_run.addPassthruArgs();
        step.dependOn(&batch_run.step);
    }
    if (wants(selected, .space)) {
        const space_bench = b.addExecutable(.{ .name = "bench-space", .use_llvm = config.use_llvm, .root_module = module(b, config.target, config.optimize, "bench/space.zig", &.{}) });
        const space_run = b.addRunArtifact(space_bench);
        space_run.addFileArg2(b.graph.path(.install_bin, cli.artifact.name), .{});
        space_run.step.dependOn(&cli.step);
        space_run.step.dependOn(config.typst.install);
        space_run.addPassthruArgs();
        step.dependOn(&space_run.step);
    }
}
