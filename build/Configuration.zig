//! The desktop build settings every step receives.
const std = @import("std");
const rust = @import("rust.zig");

target: std.Build.ResolvedTarget,
optimize: std.lang.Optimize,
typst: rust.Libtypst,
use_llvm: ?bool,

pub fn sharedLibraryName(target: std.Build.ResolvedTarget, comptime stem: []const u8) []const u8 {
    return switch (target.result.os.tag) {
        .macos => "lib" ++ stem ++ ".dylib",
        .windows => stem ++ ".dll",
        else => "lib" ++ stem ++ ".so",
    };
}

pub fn runtimeLibraryName(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8) []const u8 {
    return if (target.result.os.tag == .macos) b.fmt("@rpath/{s}", .{name}) else name;
}
