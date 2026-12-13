//! Opt-in CAD importer. Normal Huak builds and drawings need no CAD files.
const std = @import("std");
const OCCT = @import("occt.zig").Library;

pub fn addImporter(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, occt: OCCT) void {
    const dir = "packages/circuit/autodesk/importer/";
    const mod = b.createModule(.{
        .root_source_file = b.path(dir ++ "main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
    });
    mod.addCSourceFile(.{
        .file = b.path(dir ++ "spline.cpp"),
        .flags = &.{ "-std=c++17", "-DOCCT_STATIC_BUILD", "-fexceptions" },
    });
    occt.linkInto(mod);
    const exe = b.addExecutable(.{ .name = "circuit-import", .root_module = mod });
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("circuit-import", "Convert AutoCAD Electrical blocks for the optional Autodesk package").dependOn(&run.step);
}
