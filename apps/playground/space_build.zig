//! Link the prebuilt OCCT WASI kernel with the C++ headers and exception ABI
//! it was built against. Dependencies are hash-locked in `build.zig.zon`.
const std = @import("std");
const space_build = @import("../../build/space.zig");
const adapter_sources = space_build.adapter_sources;
const adapter_headers = space_build.adapter_headers;

const HostSdk = struct {
    dep_name: []const u8,
    subdir: []const u8,
};

fn hostWasiSdk(host: std.Target) HostSdk {
    return switch (host.os.tag) {
        .macos => switch (host.cpu.arch) {
            .aarch64 => .{ .dep_name = "wasi_sdk_arm64_macos", .subdir = "wasi-sdk-34.0-arm64-macos" },
            .x86_64 => .{ .dep_name = "wasi_sdk_x86_64_macos", .subdir = "wasi-sdk-34.0-x86_64-macos" },
            else => @panic("unsupported macOS host architecture for WASI SDK"),
        },
        .linux => switch (host.cpu.arch) {
            .x86_64 => .{ .dep_name = "wasi_sdk_x86_64_linux", .subdir = "wasi-sdk-34.0-x86_64-linux" },
            .aarch64 => .{ .dep_name = "wasi_sdk_arm64_linux", .subdir = "wasi-sdk-34.0-arm64-linux" },
            else => @panic("unsupported Linux host architecture for WASI SDK"),
        },
        else => @panic("unsupported host OS for Playground WASI OCCT build"),
    };
}

pub fn link(b: *std.Build, kernel: *std.Build.Module) void {
    const occt_wasm = b.dependencyLazy("occt_wasm", .{}) catch null;
    const occtswift = b.dependencyLazy("occtswift", .{}) catch null;
    const swift_sdk = b.dependencyLazy("swift_wasm_sdk", .{}) catch null;
    const sdk_info = hostWasiSdk(b.graph.host.result);
    const wasi_sdk = b.dependencyLazy(sdk_info.dep_name, .{}) catch null;
    if (occt_wasm == null or occtswift == null or swift_sdk == null or wasi_sdk == null) return;

    const sdk = wasi_sdk.?.path(sdk_info.subdir);
    const syslib = sdk.path(b, "share/wasi-sysroot/lib/wasm32-wasip1");
    const sysroot = swift_sdk.?.path("swift-6.4.0-RELEASE_wasm.artifactbundle/swift-6.4.0-RELEASE_wasm/wasm32-unknown-wasip1/WASI.sdk");
    const threading_shim = occtswift.?.path("Scripts/wasm-shims/wasi-std-threading.hpp");
    const occt_headers = occt_wasm.?.path("occt-headers-wasm");

    for (adapter_sources) |file| {
        const part = std.Io.Dir.path.stem(file);
        const cc = std.Build.Step.Run.create(b, b.fmt("compile OCCT WASI {s}", .{part}));
        cc.addFileArg(sdk.path(b, "bin/clang++"));
        cc.addArgs(&.{
            "--target=wasm32-wasip1",
            "-std=c++17",
            "-Os",
            "-Wno-deprecated-declarations",
            "-fwasm-exceptions",
            "-mllvm",
            "-wasm-use-legacy-eh=false",
            "-mllvm",
            "-wasm-enable-sjlj",
        });
        cc.addDirectoryArg2(sysroot, .{ .prefix = "--sysroot=" });
        cc.addArg("-include");
        cc.addFileArg(threading_shim);
        cc.addArg("-isystem");
        cc.addDirectoryArg2(occt_headers, .{});
        cc.addArg("-c");
        cc.addFileArg(b.path("src/drawing/space").path(b, file));
        for (adapter_headers) |header|
            cc.addFileInput(b.path("src/drawing/space").path(b, header));
        cc.addArg("-o");
        kernel.addObjectFile(cc.addOutputFileArg2(b.fmt("{s}.o", .{part}), .{}));
    }
    kernel.addObjectFile(occt_wasm.?.path("libOCCT-wasm.a"));
    for ([_][]const u8{
        "eh/libc++.a",
        "eh/libc++abi.a",
        "eh/libunwind.a",
        "libwasi-emulated-signal.a",
        "libwasi-emulated-mman.a",
        "libwasi-emulated-process-clocks.a",
        "libwasi-emulated-getpid.a",
    }) |lib|
        kernel.addObjectFile(syslib.path(b, lib));
}
