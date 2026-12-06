//! Package import paths, `"@namespace/name"`. The compiler checks their form
//! and hands them to the host, whose manifests say where each package is.
const std = @import("std");

pub const Package = struct { namespace: []const u8, name: []const u8 };

/// The forms `parse` and `validName` accept, as diagnostics state them.
pub const name_form = "lowercase letters, digits, '-' and '_', starting with a letter or digit";
pub const path_form = "'@namespace/name' in " ++ name_form;

/// Whether a quoted import path names a package rather than a file.
pub fn isPackage(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "@");
}

/// The namespace and name of `@namespace/name`, or null for any other form.
pub fn parse(path: []const u8) ?Package {
    if (!isPackage(path)) return null;
    const slash = std.mem.findScalar(u8, path, '/') orelse return null;
    const package: Package = .{ .namespace = path[1..slash], .name = path[slash + 1 ..] };
    return if (validName(package.namespace) and validName(package.name)) package else null;
}

/// Namespaces and package names use lowercase ASCII letters, digits, `-` and
/// `_`, starting with a letter or digit so names never collide with CLI flags.
pub fn validName(text: []const u8) bool {
    if (text.len == 0) return false;
    switch (text[0]) {
        'a'...'z', '0'...'9' => {},
        else => return false,
    }
    for (text[1..]) |byte| switch (byte) {
        'a'...'z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

/// Entry source filename of a package (`<name>.huak`).
pub fn entryFile(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    return allocator.print("{s}.huak", .{name});
}

test "package paths name one namespace and one package" {
    const arrows = parse("@uwni/arrows").?;
    try std.testing.expectEqualStrings("uwni", arrows.namespace);
    try std.testing.expectEqualStrings("arrows", arrows.name);
    try std.testing.expectEqualStrings("node_graph-2", parse("@my-org/node_graph-2").?.name);
    try std.testing.expectEqualStrings("2d_plot", parse("@0x/2d_plot").?.name);
    const invalid = [_][]const u8{
        "@",            "@/",           "@uwni",              "@uwni/",            "@/arrows",
        "@Uwni/arrows", "@uwni/Arrows", "@uwni/arrows/extra", "@uwni/arrows.huak", "@uw ni/arrows",
        "uwni/arrows",  "arrows",       "@uwni//arrows",      "./@uwni/arrows",    "@uwni/arrows ",
        "@-/arrows",    "@uwni/-",      "@uwni/--help",       "@_org/arrows",      "@uwni/_arrows",
    };
    for (invalid) |path| try std.testing.expect(parse(path) == null);
    try std.testing.expect(isPackage("@uwni") and !isPackage("./@uwni/arrows") and !isPackage("arrows.huak"));
    try std.testing.expect(validName("arrows") and validName("2d") and !validName("") and !validName("-") and !validName("_") and !validName("--help") and !validName("arrows.huak"));
}
