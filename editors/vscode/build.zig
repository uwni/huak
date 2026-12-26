//! Standalone package graph so ordinary Huak builds never fetch editor packages.
const std = @import("std");

const Metadata = struct {
    name: []const u8,
    publisher: []const u8,
    version: []const u8,
    // zlinter-disable-next-line field_naming - VS Code manifest JSON field name
    displayName: []const u8,
    description: []const u8,
    engines: struct { vscode: []const u8 },
};

fn xml(b: *std.Build, text: []const u8) []const u8 {
    var result = text;
    for ([_][2][]const u8{ .{ "&", "&amp;" }, .{ "<", "&lt;" }, .{ ">", "&gt;" }, .{ "\"", "&quot;" } }) |pair| {
        result = std.mem.replaceOwned(u8, b.allocator, result, pair[0], pair[1]) catch @panic("OOM");
    }
    return result;
}

pub fn build(b: *std.Build) !void {
    const meta = try std.json.parseFromSliceLeaky(Metadata, b.allocator, @embedFile("package.json"), .{ .ignore_unknown_fields = true });
    const files = b.addWriteFiles();
    _ = files.add("extension.vsixmanifest", b.fmt(
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
        \\  <Metadata>
        \\    <Identity Language="en-US" Id="{s}" Publisher="{s}" Version="{s}"/>
        \\    <DisplayName>{s}</DisplayName>
        \\    <Description xml:space="preserve">{s}</Description>
        \\    <Properties>
        \\      <Property Id="Microsoft.VisualStudio.Code.Engine" Value="{s}"/>
        \\    </Properties>
        \\  </Metadata>
        \\  <Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation>
        \\  <Dependencies/>
        \\  <Assets>
        \\    <Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/>
        \\    <Asset Type="Microsoft.VisualStudio.Services.Content.Details" Path="extension/readme.md" Addressable="true"/>
        \\  </Assets>
        \\</PackageManifest>
    , .{ xml(b, meta.name), xml(b, meta.publisher), xml(b, meta.version), xml(b, meta.displayName), xml(b, meta.description), xml(b, meta.engines.vscode) }));
    _ = files.add("[Content_Types].xml",
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        \\  <Default Extension="vsixmanifest" ContentType="text/xml"/>
        \\  <Default Extension="js" ContentType="application/javascript"/>
        \\  <Default Extension="json" ContentType="application/json"/>
        \\  <Default Extension="md" ContentType="text/markdown"/>
        \\  <Default Extension="txt" ContentType="text/plain"/>
        \\  <Default Extension="dylib" ContentType="application/octet-stream"/>
        \\  <Default Extension="so" ContentType="application/octet-stream"/>
        \\  <Default Extension="dll" ContentType="application/octet-stream"/>
        \\  <Default Extension="exe" ContentType="application/octet-stream"/>
        \\</Types>
    );
    _ = files.addCopyFile(b.path("package.json"), "extension/package.json");
    _ = files.addCopyFile(b.path("README.md"), "extension/readme.md");
    _ = files.addCopyFile(b.path("language-configuration.json"), "extension/language-configuration.json");
    _ = files.addCopyDirectory(b.path("src"), "extension/dist", .{ .include_extensions = &.{ ".js", ".json" } });
    _ = files.addCopyDirectory(b.path("media"), "extension/media", .{});
    _ = files.addCopyDirectory(b.path("syntaxes"), "extension/syntaxes", .{ .include_extensions = &.{".json"} });
    if (b.option([]const u8, "runtime", "Host desktop installation prefix")) |prefix| {
        const runtime = b.graph.cwdRelativePath(prefix);
        _ = files.addCopyFile(runtime.path(b, "include/libtypst.json"), "extension/native/include/libtypst.json");
        for ([_][]const u8{ "bin", "lib", "share" }) |dir| {
            _ = files.addCopyDirectory(runtime.path(b, dir), b.pathJoin(&.{ "extension/native", dir }), .{});
        }
    }
    // Every dependency of this package belongs to the extension host's
    // CommonJS tree. Keep package metadata, conditional exports and licenses.
    for (b.available_deps) |entry| {
        const name = entry[0];
        _ = files.addCopyDirectory(b.dependency(name, .{}).path(""), b.pathJoin(&.{ "extension/node_modules", name }), .{
            .exclude_extensions = &.{ ".ts", ".map", ".tsbuildinfo" },
        });
    }
    const use_7z = b.graph.host.result.os.tag == .windows and b.findProgram(.{ .names = &.{"zip"} }) == null;
    const archive = if (use_7z)
        b.addSystemCommand(&.{ "7z", "a", "-tzip", "-bso0", "-bsp0" })
    else
        b.addSystemCommand(&.{ "zip", "-q", "-X", "-r" });
    archive.setCwd(files.getDirectory());
    const vsix = archive.addOutputFileArg("huak.vsix");
    archive.addArg(".");
    b.getInstallStep().dependOn(&b.addInstallFile(vsix, "huak.vsix").step);
}
