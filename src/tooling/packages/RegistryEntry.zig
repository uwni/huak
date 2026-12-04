//! Registry package entry file (`packages/<name>.zon`): published versions,
//! archive URLs, optional archive subdirectories, and unpacked hashes.
const std = @import("std");
const Manifest = @import("../source_loader/Manifest.zig");
const packages = @import("../../language/ModuleGraph.zig").packages;
const hash_util = @import("hash.zig");
const urls = @import("urls.zig");

const RegistryEntry = @This();

pub const Version = struct { version: []const u8, url: []const u8, subpath: ?[]const u8 = null, hash: []const u8 };
pub const Fields = struct { name: []const u8, versions: []const Version };

fields: Fields,

pub fn parse(arena: std.mem.Allocator, expected_name: []const u8, text: [:0]const u8, detail: *?[]const u8) !RegistryEntry {
    detail.* = null;
    const ast = try std.zig.Ast.parse(arena, text, .{ .mode = .zon });
    const zoir = try std.zig.ZonGen.generate(arena, ast, .{ .parse_str_lits = false });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const fields = std.zon.parse.fromZoir(Fields, .{ .arena = arena, .ast = &ast, .zoir = &zoir, .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.ParseZon => {
            const first = diagnostics.errors[0];
            return fail(arena, detail, "line {d}:{d}: {s}", .{ first.loc.line + 1, first.loc.column + 1, first.msg });
        },
    };
    const name_node = Manifest.fieldNode(&zoir, .root, "name") orelse return fail(arena, detail, "missing .name field", .{});
    if (name_node.get(&zoir) != .string_literal) return fail(arena, detail, ".name must be a string literal", .{});
    if (!packages.validName(fields.name) or !std.mem.eql(u8, fields.name, expected_name))
        return fail(arena, detail, "registry entry declares package '{s}', expected '{s}'", .{ fields.name, expected_name });
    if (fields.versions.len == 0) return fail(arena, detail, "package '{s}' has no published versions", .{fields.name});
    const versions = switch ((Manifest.fieldNode(&zoir, .root, "versions") orelse return fail(arena, detail, "missing .versions field", .{})).get(&zoir)) {
        .array_literal => |entries| entries,
        else => return fail(arena, detail, ".versions must be a list", .{}),
    };
    for (fields.versions, 0..) |entry, i| {
        const node = versions.at(@intCast(i));
        for ([_][]const u8{ "version", "url", "hash" }) |k| if ((Manifest.fieldNode(&zoir, node, k) orelse return fail(arena, detail, "missing '.{s}'", .{k})).get(&zoir) != .string_literal)
            return fail(arena, detail, "'.{s}' must be a string literal", .{k});
        if (entry.subpath != null and (Manifest.fieldNode(&zoir, node, "subpath") orelse node).get(&zoir) != .string_literal)
            return fail(arena, detail, "'.subpath' must be a string literal", .{});
        _ = std.SemanticVersion.parse(entry.version) catch return fail(arena, detail, "invalid semantic version '{s}'", .{entry.version});
        for (fields.versions[0..i]) |prev| if (std.mem.eql(u8, prev.version, entry.version))
            return fail(arena, detail, "duplicate version '{s}'", .{entry.version});
        _ = urls.classifyUrl(entry.url) catch |err| return fail(arena, detail, "version '{s}' {s}", .{
            entry.version,
            if (err == error.InsecureUrl) "URL must use https://" else "has an invalid URL",
        });
        if (entry.subpath) |sub| if (!urls.validSubpath(sub)) return fail(arena, detail, "version '{s}' has an invalid subpath", .{entry.version});
        if (!hash_util.isValid(entry.hash)) return fail(arena, detail, "version '{s}' hash must be 'sha256-<64 lowercase hex>'", .{entry.version});
    }
    return .{ .fields = fields };
}

pub fn select(self: *const RegistryEntry, requested: ?[]const u8) error{VersionNotFound}!Version {
    if (requested) |wanted| {
        for (self.fields.versions) |entry| if (std.mem.eql(u8, entry.version, wanted)) return entry;
        return error.VersionNotFound;
    }
    var best_stable: ?struct { entry: Version, semver: std.SemanticVersion } = null;
    var best_any: ?struct { entry: Version, semver: std.SemanticVersion } = null;
    for (self.fields.versions) |entry| {
        const semver = std.SemanticVersion.parse(entry.version) catch unreachable;
        if (best_any == null or semver.order(best_any.?.semver) == .gt) best_any = .{ .entry = entry, .semver = semver };
        if (semver.pre == null and (best_stable == null or semver.order(best_stable.?.semver) == .gt))
            best_stable = .{ .entry = entry, .semver = semver };
    }
    if (best_stable) |c| return c.entry;
    if (best_any) |c| return c.entry;
    return error.VersionNotFound;
}

fn fail(arena: std.mem.Allocator, detail: *?[]const u8, comptime fmt: []const u8, args: anytype) error{ OutOfMemory, InvalidRegistryEntry } {
    detail.* = try arena.print(fmt, args);
    return error.InvalidRegistryEntry;
}
