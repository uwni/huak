//! Builds `libhuak_space` (with OCCT statically linked) and its C++ unit/loader tests.
const std = @import("std");
const occt_build = @import("occt.zig");
const Configuration = @import("Configuration.zig");
const LazyPath = std.Build.LazyPath;
const Step = std.Build.Step;

pub const adapter_sources = [_][]const u8{
    "model.cpp",
    "projection.cpp",
    "view_curves.cpp",
    "view_arrange.cpp",
    "view_cells.cpp",
    "view_regions.cpp",
    "arrangement.cpp",
    "arrangement_polyline.cpp",
    "arrangement_nearest.cpp",
    "arrangement_stretches.cpp",
    "arrangement_crossings.cpp",
    "arrangement_arcs.cpp",
    "curves.cpp",
    "sights.cpp",
    "sights_grid.cpp",
    "contours.cpp",
    "contour_boundary.cpp",
    "contour_fit.cpp",
    "contour_function.cpp",
    "contour_grid.cpp",
    "contour_pieces.cpp",
};

pub const adapter_headers = [_][]const u8{
    "space.hxx",
    "projection.h",
    "view.hxx",
    "sights.hxx",
    "arranging.hxx",
    "contours.hxx",
    "contour_function.hxx",
};

const adapter_flags = [_][]const u8{
    "-std=c++17",
    "-fexceptions",
    "-frtti",
    "-fvisibility=hidden",
    "-fvisibility-inlines-hidden",
    "-ffunction-sections",
    "-fdata-sections",
    "-DOCCT_STATIC_BUILD",
    "-Wno-deprecated-declarations",
};

pub const Backend = struct {
    install: *Step,
    checks: []const *Step,
    library: LazyPath,
    name: []const u8,
    /// The name passed to `dlopen` by the CLI (`@rpath/...` on macOS).
    runtime_name: []const u8,
};

pub fn build(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    occt: occt_build.Library,
) Backend {
    const step = b.step("space-backend", "Build and install the native OCCT projection library");
    const name = Configuration.sharedLibraryName(target, "huak_space");
    const runtime_name = Configuration.runtimeLibraryName(b, target, name);
    const shared_mod = adapterModule(b, target, optimize, occt);
    const library = b.addLibrary(.{
        .name = "huak_space",
        .linkage = .dynamic,
        .root_module = shared_mod,
    });
    library.link_gc_sections = true;
    if (target.result.os.tag == .macos) {
        library.install_name = runtime_name;
    }

    const install = b.addInstallArtifact(library, .{});
    step.dependOn(&install.step);
    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path("src/drawing/space/licenses"),
        .install_dir = .prefix,
        .install_subdir = "share/licenses/huak/occt",
    }).step);

    const objects = b.addLibrary(.{
        .name = "huak_space_objects",
        .linkage = .static,
        .root_module = adapterModule(b, target, optimize, occt),
    });

    var checks: std.ArrayList(*Step) = .empty;
    for ([_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "space_projection_test", .source = "tests/space_projection.cpp" },
        .{ .name = "space_contour_function_test", .source = "tests/space_contour_function.cpp" },
        .{ .name = "space_regions_test", .source = "tests/space_regions.cpp" },
    }) |spec| {
        const test_mod = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .link_libcpp = true,
            .pic = true,
        });
        test_mod.addCSourceFile(.{
            .file = b.path(spec.source),
            .flags = &adapter_flags,
        });
        test_mod.linkLibrary(objects);
        occt.linkInto(test_mod);
        const exe = b.addExecutable(.{
            .name = spec.name,
            .root_module = test_mod,
        });
        exe.link_gc_sections = true;
        checks.append(b.allocator, &b.addRunArtifact(exe).step) catch @panic("OOM");
    }

    const loader_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
    });
    loader_mod.addCSourceFile(.{
        .file = b.path("tests/space_loader.cpp"),
        .flags = &.{ "-std=c++17", "-fexceptions" },
    });
    const loader = b.addExecutable(.{
        .name = "space_loader",
        .root_module = loader_mod,
    });
    const run_loader = b.addRunArtifact(loader);
    run_loader.addFileArg(library.getEmittedBin());
    checks.append(b.allocator, &run_loader.step) catch @panic("OOM");

    const custom_loader = b.addRunArtifact(loader);
    custom_loader.addPassthruArgs();
    b.step("run-space-loader", "Verify a packaged projection shared library with space_loader").dependOn(&custom_loader.step);

    return .{
        .install = step,
        .checks = checks.items,
        .library = library.getEmittedBin(),
        .name = name,
        .runtime_name = runtime_name,
    };
}

fn adapterModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    occt: occt_build.Library,
) *std.Build.Module {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .link_libcpp = true,
        .pic = true,
    });
    mod.addCSourceFiles(.{
        .root = b.path("src/drawing/space"),
        .files = &adapter_sources,
        .flags = &adapter_flags,
    });
    occt.linkInto(mod);
    return mod;
}
