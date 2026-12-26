const std = @import("std");

/// Cargo writes explicitly targeted artifacts below a directory named after
/// the Rust target. Only the Cargo step depends on this mapping.
pub fn setTarget(b: *std.Build, cargo: *std.Build.Step.Run, target: std.Target, output: std.Build.LazyPath) std.Build.LazyPath {
    const name = targetName(target) orelse {
        cargo.step.dependOn(
            &b.addFail(b.fmt(
                "no Rust target mapping for Zig target {t}-{t}-{t}",
                .{ target.cpu.arch, target.os.tag, target.abi },
            )).step,
        );
        return output;
    };
    cargo.addArgs(&.{ "--target", name });
    return output.path(b, name);
}

fn targetName(target: std.Target) ?[]const u8 {
    return switch (target.os.tag) {
        .linux => switch (target.cpu.arch) {
            .aarch64 => switch (target.abi) {
                .gnu => "aarch64-unknown-linux-gnu",
                .musl => "aarch64-unknown-linux-musl",
                else => null,
            },
            .x86_64 => switch (target.abi) {
                .gnu => "x86_64-unknown-linux-gnu",
                .musl => "x86_64-unknown-linux-musl",
                else => null,
            },
            else => null,
        },
        .macos => if (target.abi != .none) null else switch (target.cpu.arch) {
            .aarch64 => "aarch64-apple-darwin",
            .x86_64 => "x86_64-apple-darwin",
            else => null,
        },
        .wasi => if (target.cpu.arch == .wasm32 and target.abi == .musl) "wasm32-wasip1" else null,
        .windows => switch (target.cpu.arch) {
            .aarch64 => if (target.abi == .msvc) "aarch64-pc-windows-msvc" else null,
            .x86_64 => switch (target.abi) {
                .gnu => "x86_64-pc-windows-gnu",
                .msvc => "x86_64-pc-windows-msvc",
                else => null,
            },
            else => null,
        },
        else => null,
    };
}

/// The desktop library as Cargo builds it or as `-Dlibtypst` names it.
pub const Libtypst = struct {
    /// Tests and benchmarks load the library here, a path that stays the same
    /// when it is rebuilt; the installed tools load the installed copy.
    library: std.Build.LazyPath,
    /// The Cargo build that writes `library`; null for a given library.
    cargo: ?*std.Build.Step,
    /// Installs the library and its C header.
    install: *std.Build.Step,

    /// A run that loads the library waits for it and reruns when it changes.
    pub fn loadIn(typst: Libtypst, run: *std.Build.Step.Run) void {
        if (typst.cargo) |cargo| run.step.dependOn(cargo);
        run.addFileInput(typst.library);
    }
};

pub fn cargoCommand(b: *std.Build, args: []const []const u8) *std.Build.Step.Run {
    const cargo = b.addSystemCommand(&.{"cargo"});
    cargo.addArgs(args);
    cargo.addArgs(&.{ "--locked", "--target-dir", "target" });
    cargo.setCwd(b.path("libtypst"));
    cargo.removeEnvironmentVariable("CARGO_BUILD_TARGET");
    return cargo;
}

pub fn libtypst(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    name: []const u8,
    prebuilt: ?[]const u8,
) Libtypst {
    const step = b.step("libtypst", "Build and install the desktop Typst library and C header");
    var build: ?*std.Build.Step = null;
    const library = if (prebuilt) |path| b.graph.cwdRelativePath(path) else lib: {
        const cargo = cargoCommand(b, &.{ "build", "--lib" });
        const profile = if (optimize == .debug) "debug" else "release";
        if (optimize != .debug) cargo.addArg("--release");
        var dir = b.path("libtypst/target");
        if (!target.query.isNative()) {
            dir = setTarget(b, cargo, target.result, dir);
        }
        build = &cargo.step;
        break :lib dir.path(b, profile).path(b, name);
    };
    const install = if (target.result.os.tag == .windows)
        b.addInstallBinFile(library, name)
    else
        b.addInstallLibFile(library, name);
    if (build) |cargo| install.step.dependOn(cargo);
    step.dependOn(&install.step);
    step.dependOn(&b.addInstallHeaderFile(b.path("libtypst/include/libtypst.h"), "libtypst.h").step);
    step.dependOn(&b.addInstallHeaderFile(b.path("libtypst/include/libtypst.json"), "libtypst.json").step);
    return .{ .library = library, .cargo = build, .install = step };
}

test "Cargo target mapping covers supported platforms" {
    const Case = struct { query: std.Target.Query, name: ?[]const u8 };
    const cases = [_]Case{
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu }, .name = "x86_64-unknown-linux-gnu" },
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl }, .name = "aarch64-unknown-linux-musl" },
        .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .name = "aarch64-apple-darwin" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .msvc }, .name = "x86_64-pc-windows-msvc" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu }, .name = "x86_64-pc-windows-gnu" },
        .{ .query = .{ .cpu_arch = .wasm32, .os_tag = .wasi }, .name = "wasm32-wasip1" },
        .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .freebsd }, .name = null },
    };
    for (cases) |case| {
        const target = try std.zig.system.resolveTargetQuery(std.testing.io, case.query);
        const name = targetName(target);
        if (case.name) |expected| {
            try std.testing.expectEqualStrings(expected, name orelse return error.MissingRustTarget);
        } else try std.testing.expect(name == null);
    }
}
