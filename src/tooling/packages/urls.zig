//! URL validation, canonical registry identity, default short names, and safe
//! archive subpaths. Remote URLs must use HTTPS; loopback HTTP and `file://`
//! are permitted for local development and offline registries.
const std = @import("std");
const packages = @import("../../language/ModuleGraph.zig").packages;

pub const Scheme = enum { https, http_loopback, file };

pub fn classifyUrl(raw: []const u8) error{ InvalidUrl, InsecureUrl }!Scheme {
    return (try parseChecked(raw, true)).scheme;
}

/// Canonical registry URL for identity equality: lowercase scheme and host,
/// no trailing slashes or `.git` suffix, and no query or fragment.
pub fn normalizeRegistryUrl(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const parsed = try parseChecked(raw, false);
    const uri = parsed.uri;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (uri.scheme) |ch| try out.append(allocator, std.ascii.toLower(ch));
    try out.appendSlice(allocator, "://");
    if (uri.host) |host| {
        const text = componentText(host);
        const bracket = std.mem.findScalar(u8, text, ':') != null and text[0] != '[';
        if (bracket) try out.append(allocator, '[');
        for (text) |ch| try out.append(allocator, std.ascii.toLower(ch));
        if (bracket) try out.append(allocator, ']');
    }
    if (uri.port) |port| {
        if (port != @as(u16, if (parsed.scheme == .https) 443 else 80)) try out.print(allocator, ":{d}", .{port});
    }
    var trimmed = std.mem.trimEnd(u8, componentText(uri.path), "/");
    if (std.mem.endsWith(u8, trimmed, ".git")) trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 4], "/");
    if (trimmed.len != 0) try out.appendSlice(allocator, trimmed);
    return out.toOwnedSlice(allocator);
}

/// Default namespace short name from a canonical registry URL: first path
/// segment (account name) for hosted repositories, or basename for `file://`.
pub fn defaultShortName(allocator: std.mem.Allocator, canonical_url: []const u8) ![]u8 {
    const parsed = try parseChecked(canonical_url, false);
    const path = std.mem.trimEnd(u8, componentText(parsed.uri.path), "/");
    const candidate = switch (parsed.scheme) {
        .file => std.Io.Dir.path.basename(path),
        .https, .http_loopback => blk: {
            var parts = std.mem.tokenizeScalar(u8, path, '/');
            break :blk parts.next() orelse return error.CannotDeriveShortName;
        },
    };
    if (candidate.len == 0) return error.CannotDeriveShortName;
    const lowered = try allocator.alloc(u8, candidate.len);
    errdefer allocator.free(lowered);
    for (candidate, lowered) |ch, *dst| dst.* = std.ascii.toLower(ch);
    if (!packages.validName(lowered)) return error.CannotDeriveShortName;
    return lowered;
}

/// Entry file URL `packages/<pkg>.zon` inside a registry. GitHub repository
/// URLs map to `raw.githubusercontent.com`; other registries append directly.
pub fn entryUrl(allocator: std.mem.Allocator, canonical_registry: []const u8, pkg_name: []const u8) ![]u8 {
    const uri = std.Uri.parse(canonical_registry) catch return error.InvalidUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https") and uri.port == null and
        uri.host != null and std.ascii.eqlIgnoreCase(componentText(uri.host.?), "github.com"))
    {
        var parts = std.mem.tokenizeScalar(u8, componentText(uri.path), '/');
        if (parts.next()) |owner| if (parts.next()) |repo| if (parts.next() == null) {
            return allocator.print("https://raw.githubusercontent.com/{s}/{s}/HEAD/packages/{s}.zon", .{ owner, repo, pkg_name });
        };
    }
    return allocator.print("{s}/packages/{s}.zon", .{ canonical_registry, pkg_name });
}

pub const DecodedComponent = struct {
    bytes: []const u8,
    allocated: bool,

    pub fn deinit(self: DecodedComponent, allocator: std.mem.Allocator) void {
        if (self.allocated) allocator.free(self.bytes);
    }
};

pub fn decodeComponent(allocator: std.mem.Allocator, component: std.Uri.Component) std.mem.Allocator.Error!DecodedComponent {
    return .{
        .bytes = try component.toRawMaybeAlloc(allocator),
        .allocated = component == .percent_encoded and std.mem.findScalar(u8, component.percent_encoded, '%') != null,
    };
}

pub fn filePathFromUrl(allocator: std.mem.Allocator, raw_url: []const u8) ![]u8 {
    const parsed = try parseChecked(raw_url, false);
    if (parsed.scheme != .file) return error.InvalidUrl;
    const decoded = try decodeComponent(allocator, parsed.uri.path);
    errdefer decoded.deinit(allocator);
    if (!std.Io.Dir.path.isAbsolute(decoded.bytes) or std.mem.findScalar(u8, decoded.bytes, 0) != null) return error.InvalidUrl;
    return if (decoded.allocated) @constCast(decoded.bytes) else allocator.dupe(u8, decoded.bytes);
}

pub fn validSubpath(subpath: []const u8) bool {
    if (subpath.len == 0 or subpath[0] == '/' or subpath[subpath.len - 1] == '/') return false;
    if (std.mem.findScalar(u8, subpath, 0) != null or std.mem.findScalar(u8, subpath, '\\') != null) return false;
    var start: usize = 0;
    while (start <= subpath.len) {
        const end = std.mem.findScalarPos(u8, subpath, start, '/') orelse subpath.len;
        const part = subpath[start..end];
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (end == subpath.len) break;
        start = end + 1;
    }
    return true;
}

fn parseChecked(raw: []const u8, allow_query: bool) error{ InvalidUrl, InsecureUrl }!struct { scheme: Scheme, uri: std.Uri } {
    if (raw.len == 0 or std.mem.findScalar(u8, raw, 0) != null) return error.InvalidUrl;
    const uri = std.Uri.parse(raw) catch return error.InvalidUrl;
    if (!allow_query and (uri.query != null or uri.fragment != null)) return error.InvalidUrl;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) {
        const host = uri.host orelse return error.InvalidUrl;
        if (host.isEmpty()) return error.InvalidUrl;
        return .{ .scheme = .https, .uri = uri };
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) {
        const host = componentText(uri.host orelse return error.InvalidUrl);
        if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or
            std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]"))
            return .{ .scheme = .http_loopback, .uri = uri };
        return error.InsecureUrl;
    }
    if (std.ascii.eqlIgnoreCase(uri.scheme, "file")) {
        if (uri.query != null or uri.fragment != null) return error.InvalidUrl;
        if (uri.host) |h| if (!h.isEmpty() and !isLocalhostComponent(h)) return error.InvalidUrl;
        const p = componentText(uri.path);
        if (p.len == 0 or p[0] != '/') return error.InvalidUrl;
        return .{ .scheme = .file, .uri = uri };
    }
    return error.InvalidUrl;
}

fn isLocalhostComponent(c: std.Uri.Component) bool {
    var buf: [16]u8 = undefined;
    const raw = switch (c) {
        .raw => |s| s,
        .percent_encoded => |s| blk: {
            var len: usize = 0;
            var i: usize = 0;
            while (i < s.len) {
                if (len == buf.len) return false;
                if (s[i] == '%') {
                    if (i + 2 >= s.len) return false;
                    buf[len] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return false;
                    i += 3;
                } else {
                    buf[len] = s[i];
                    i += 1;
                }
                len += 1;
            }
            break :blk buf[0..len];
        },
    };
    return std.ascii.eqlIgnoreCase(raw, "localhost");
}

fn componentText(c: std.Uri.Component) []const u8 {
    return switch (c) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
}
