//! Immutable scene export. Language state, scheduling and filesystem I/O belong
//! to callers; every invocation owns its native document and result buffer.
const std = @import("std");
const typst = @import("libtypst");
const g = @import("drawing").geometry;
const DisplayList = @import("drawing").DisplayList;
const DrawingScene = @import("drawing").Scene;
const animation = @import("../animation/root.zig");
const Workers = @import("workers");
const backend = @import("typst/scene.zig");
const svg = @import("svg/animation.zig");
const svg_mesh = @import("svg/mesh.zig");
const svg_styles = @import("svg/styles.zig");

pub const FrameBounds = backend.FrameBounds;

pub fn bounds(picture: *const DisplayList, frames: []const typst.FrameRef) !?g.BBox {
    return picture.boundsWith(FrameBounds{ .frames = frames });
}

pub const viewport = backend.viewport;

pub const strokeFootprint = @import("typst/pen.zig").strokeFootprint;

pub const Format = enum {
    svg,
    pdf,

    /// Meshes need no check here: SVG reports a mesh it cannot draw as the
    /// encoder reaches it.
    pub fn validate(self: Format, animated: bool) !void {
        if (animated and self == .pdf) return error.AnimationRequiresSvg;
    }
};

/// Matching allocation owners stay with the bytes and never cross the ABI.
pub const Output = union(enum) {
    native: typst.Buffer,
    /// SVG that huak completed after Typst's export, with animations or the
    /// mesh stylesheet.
    edited: struct { allocator: std.mem.Allocator, data: []u8 },

    pub fn bytes(self: *const Output) []const u8 {
        return switch (self.*) {
            .native => |*buffer| buffer.bytes(),
            .edited => |buffer| buffer.data,
        };
    }

    pub fn deinit(self: *Output) void {
        switch (self.*) {
            .native => |*buffer| buffer.deinit(),
            .edited => |buffer| buffer.allocator.free(buffer.data),
        }
        self.* = undefined;
    }
};

pub const SvgMesh = DrawingScene.SvgMesh;

/// Borrowed read-only inputs. Retained layouts and the library must remain alive
/// until render returns. Concurrent calls use independent scratch allocators.
pub const Scene = struct {
    picture: *const DisplayList,
    /// An omitted size fits the page to its ink during submission.
    size: ?g.Point = null,
    origin: g.Point = .zero,
    frames: []const typst.FrameRef = &.{},
    object_ids: ?[]const u64 = null,
    tracks: ?animation.Animation = null,
    svg_mesh: SvgMesh = .default,
    workers: Workers = .serial,

    pub fn validate(self: Scene, format: Format) !void {
        try self.svg_mesh.validate();
        return format.validate(self.tracks != null);
    }

    /// Submit an owned native drawing for composition or subsequent export.
    /// Only SVG needs side data to finish styling and animation after export.
    pub fn submit(self: Scene, allocator: std.mem.Allocator, library: *typst.Library, target: union(enum) { pdf, svg: *backend.SvgRules }, diagnostic: *?typst.Buffer) !typst.Document {
        try self.validate(if (target == .pdf) .pdf else .svg);
        return backend.submitPicture(allocator, library, self.picture, self.size, .{
            .origin = self.origin,
            .frames = self.frames,
            .object_ids = self.object_ids,
            .pdf = target == .pdf,
            .svg_mesh = self.svg_mesh,
            .svg_rules = if (target == .svg) target.svg else null,
            .workers = self.workers,
        }) catch |err| {
            diagnostic.* = library.lastError() catch null;
            return err;
        };
    }

    /// diagnostic must initially own nothing. The caller owns the copied
    /// native diagnostic Buffer, including on failure.
    pub fn render(self: Scene, allocator: std.mem.Allocator, library: *typst.Library, format: Format, diagnostic: *?typst.Buffer) !Output {
        var emitted: backend.SvgRules = .{};
        defer emitted.layers.deinit(allocator);
        var document = try self.submit(allocator, library, if (format == .svg) .{ .svg = &emitted } else .pdf, diagnostic);
        defer document.deinit();
        const rules = &emitted.layers;
        if (emitted.triangles) try rules.appendSlice(allocator, svg_mesh.rule);
        var buffer = switch (format) {
            .svg => document.exportSvg(0),
            .pdf => exportPdf(allocator, &document),
        } catch |err| {
            diagnostic.* = library.lastError() catch null;
            return err;
        };
        if (self.tracks == null and rules.items.len == 0) return .{ .native = buffer };
        defer buffer.deinit();
        const animated: ?[]u8 = if (self.tracks) |tracks| try svg.encodeAnimatedSvg(allocator, buffer.bytes(), &tracks) else null;
        if (rules.items.len == 0) return .{ .edited = .{ .allocator = allocator, .data = animated.? } };
        defer if (animated) |bytes| allocator.free(bytes);
        return .{ .edited = .{ .allocator = allocator, .data = try svg_styles.add(allocator, animated orelse buffer.bytes(), rules.items) } };
    }
};

/// Export a prepared huak document with the host and loaded backend versions.
pub fn exportPdf(allocator: std.mem.Allocator, document: *const typst.Document) !typst.Buffer {
    const creator = try allocator.print("huak {s} (Typst {s})", .{
        @import("build_options").version,
        try document.library.typstVersion(),
    });
    defer allocator.free(creator);
    return document.exportPdfWithOptions(.{ .creator = creator });
}
