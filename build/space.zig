//! Builds the static `huak_space` projection adapter (against OCCT) and its C++ unit tests.
const std = @import("std");
const occt_build = @import("occt.zig");
const Step = std.Build.Step;

pub const adapter_sources = [_][]const u8{
    "model.cpp",
    "projection.cpp",
    "curves.cpp",
    "view/curves.cpp",
    "view/arrange.cpp",
    "view/cells.cpp",
    "view/regions.cpp",
    "arrangement/arrange.cpp",
    "arrangement/polyline.cpp",
    "arrangement/nearest.cpp",
    "arrangement/stretches.cpp",
    "arrangement/crossings.cpp",
    "arrangement/arcs.cpp",
    "sights/sights.cpp",
    "sights/grid.cpp",
    "contour/contours.cpp",
    "contour/boundary.cpp",
    "contour/fit.cpp",
    "contour/function.cpp",
    "contour/grid.cpp",
    "contour/pieces.cpp",
};

pub const adapter_headers = [_][]const u8{
    "space.hxx",
    "projection.h",
    "view.hxx",
    "sights/sights.hxx",
    "arrangement/arranging.hxx",
    "contour/contours.hxx",
    "contour/function.hxx",
};

const adapter_flags = [_][]const u8{
    "-std=c++17",
    "-fexceptions",
    "-frtti",
    "-fvisibility=hidden",
    "-fvisibility-inlines-hidden",
    "-ffunction-sections",
    "-fdata-sections",
    "-D_USE_MATH_DEFINES",
    "-DOCCT_STATIC_BUILD",
    "-Wno-deprecated-declarations",
};

pub const Backend = struct {
    archive: *std.Build.Step.Compile,
    occt: occt_build.Library,
    licenses: *Step,
    checks: []const *Step,

    /// Statically link the C++ projection adapter and OCCT into an executable.
    pub fn linkInto(self: Backend, exe: *std.Build.Step.Compile) void {
        exe.root_module.link_libcpp = true;
        exe.root_module.linkLibrary(self.archive);
        exe.root_module.linkLibrary(self.occt.archive);
        exe.link_gc_sections = true;
    }
};

pub fn build(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    occt: occt_build.Library,
) Backend {
    const archive = b.addLibrary(.{
        .name = "huak_space",
        .linkage = .static,
        .root_module = adapterModule(b, target, optimize, occt),
    });
    const licenses = &b.addInstallDirectory(.{
        .source_dir = b.path("src/drawing/space/licenses"),
        .install_dir = .prefix,
        .install_subdir = "share/licenses/huak/occt",
    }).step;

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
        test_mod.linkLibrary(archive);
        occt.linkInto(test_mod);
        const exe = b.addExecutable(.{
            .name = spec.name,
            .root_module = test_mod,
        });
        exe.link_gc_sections = true;
        checks.append(b.allocator, &b.addRunArtifact(exe).step) catch @panic("OOM");
    }

    return .{
        .archive = archive,
        .occt = occt,
        .licenses = licenses,
        .checks = checks.items,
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
