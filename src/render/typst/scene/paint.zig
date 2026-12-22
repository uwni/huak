//! Routing a path's paint: a native item with its gradient, or the PDF or SVG mesh route; and the control bounds both routes share.
const std = @import("std");
const typst = @import("libtypst");
const c = typst.c;
const g = @import("../../../drawing/geometry.zig");
const Gradient = @import("../../../drawing/style.zig").Gradient;
const DisplayList = @import("../../../drawing/DisplayList.zig");
const Path = @import("../../../drawing/path/Path.zig");
const typst_scene = @import("../scene.zig");
const pdf_graphics = @import("pdf_graphics.zig");
const svg_meshes = @import("svg_meshes.zig");
const native_records = @import("native.zig");
const Builder = typst_scene.Builder;
const pointOf = native_records.pointOf;

/// Ordinary commands share the picture's encoded intervals. Prepared strokes
/// need their original geometry only when an SVG mesh samples the boundary.
pub const Shape = union(enum) {
    stored: DisplayList.PathRef,
    encoded: *const c.TypstPath,
    mesh: Path.View,

    fn native(self: Shape, builder: *Builder) !*const c.TypstPath {
        return switch (self) {
            .stored => |ref| native_records.path(builder, ref),
            .encoded => |p| p,
            .mesh => |source| native_records.pathData(builder, try native_records.encodePath(builder.arena.allocator(), source)),
        };
    }

    fn boundary(self: Shape, picture: *const DisplayList) !Path.View {
        return switch (self) {
            .stored => |ref| picture.range(ref),
            .mesh => |source| source,
            .encoded => unreachable,
        };
    }
};

/// Style provenance for native record caching: stable pointers live for the
/// duration of `Builder`, while transient structs are built on a caller's stack.
pub const StyleRef = union(enum) {
    stable: *const DisplayList.Style,
    transient: *const DisplayList.Style,

    fn ptr(self: StyleRef) *const DisplayList.Style {
        return switch (self) {
            .stable, .transient => |s| s,
        };
    }
};

/// Paints a path with its fill and stroke: a mesh fill by the PDF or SVG
/// mesh route, with the stroke after it, and everything else as one native
/// item, each component with its own gradient. A stroke painted with a mesh
/// never comes here: it is drawn as its footprint (see `Pen.resolvesStroke`).
pub fn paint(self: *Builder, shape: Shape, style_ref: StyleRef, transform: g.Transform, id: u64) !void {
    const style_ = style_ref.ptr();
    const path_ = try shape.native(self);
    if (style_.gradientFor(.fill)) |value| if (value.isMesh()) {
        const evenodd = style_.fill_rule == .evenodd;
        if (value.* == .field) {
            try paintField(self, shape, path_, evenodd, value.field, transform, id);
        } else if (self.pdf) switch (value.*) {
            .patches => |patches| try pdf_graphics.pdfPatches(self, path_, evenodd, patches, transform, id),
            .fan => |conic| try pdf_graphics.pdfFan(self, path_, evenodd, conic, transform, id),
            .color_patches => |patches| try pdf_graphics.pdfColors(self, path_, evenodd, patches, transform, id),
            .linear, .radial, .field, .path => unreachable,
        } else {
            const clip: svg_meshes.Clip = .{ .native = path_, .source = try shape.boundary(self.picture), .evenodd = evenodd };
            switch (value.*) {
                .patches => |patches| try svg_meshes.svgPatches(self, clip, patches, transform, id),
                .fan => |conic| try svg_meshes.svgFan(self, clip, conic, transform, id),
                .color_patches => |patches| try svg_meshes.svgColors(self, clip, patches, transform, id),
                .linear, .radial, .field, .path => unreachable,
            }
        }
        if (style_.pen) |pen| try paint(self, .{ .encoded = path_ }, .{ .transient = &.{ .pen = pen } }, transform, 0);
        return;
    };
    var raw: c.TypstSceneItem = undefined;
    switch (style_ref) {
        .stable => |stable| {
            const cached = try native_records.cachedStyle(self, stable);
            if (id == 0) {
                raw = std.mem.zeroes(c.TypstSceneItem);
                raw.transform = native_records.nativeTransform(transform);
                raw.options = cached.options;
            } else {
                raw = try native_records.item(self, transform, null, id, null);
                if (cached.options) |gradients| {
                    const mutable: *c.TypstSceneItemOptions = @constCast(raw.options.?);
                    mutable.fill_gradient = gradients.fill_gradient;
                    mutable.stroke_gradient = gradients.stroke_gradient;
                }
            }
            raw.style = cached.style;
        },
        .transient => |transient| {
            raw = try native_records.item(self, transform, null, id, transient);
            raw.style = try native_records.style(self, transient);
        },
    }
    raw.kind = c.TYPST_ITEM_PATH;
    raw.path = path_;
    try self.append(raw);
}

/// Renders a piecewise-smooth `ColorField` clipped to the target shape:
/// solid pieces emit native vector paths; patch pieces reuse the PDF/SVG
/// `ColorPatches` encoders clipped to each piece's exact vector contour.
fn paintField(self: *Builder, shape: Shape, path_: *const c.TypstPath, evenodd: bool, field: Gradient.ColorField, transform: g.Transform, id: u64) !void {
    if (!field.hasInk()) return;
    const outer_clip = if (evenodd)
        try svg_meshes.nonzeroClip(self, .{ .native = path_, .source = try shape.boundary(self.picture), .evenodd = true })
    else
        path_;
    try self.levels.append(self.arena.allocator(), .{ .transform = transform });
    errdefer {
        var abandoned = self.levels.pop().?;
        abandoned.items.deinit(self.arena.child_allocator);
    }
    for (field.pieces) |piece| {
        const clip_view = field.clipOf(piece);
        const piece_native = try native_records.pathData(self, try native_records.encodePath(self.arena.allocator(), clip_view));
        switch (piece.fill) {
            .solid => |color| {
                if (color.a == 0) continue;
                var raw = std.mem.zeroes(c.TypstSceneItem);
                raw.kind = c.TYPST_ITEM_PATH;
                raw.transform = native_records.nativeTransform(.{});
                raw.path = piece_native;
                raw.style = try native_records.style(self, &.{ .fill = .{ .color = color } });
                try self.append(raw);
            },
            .patches => |range| {
                const cp = field.patchesOf(range);
                if (!cp.hasInk()) continue;
                if (self.pdf) {
                    try pdf_graphics.pdfColors(self, piece_native, false, cp, .{}, 0);
                } else {
                    try svg_meshes.svgColors(self, .{ .native = piece_native, .source = clip_view, .evenodd = false }, cp, .{}, 0);
                }
            },
        }
    }
    var level = self.levels.pop().?;
    defer level.items.deinit(self.arena.child_allocator);
    if (level.items.items.len == 0) return;
    var outer = try native_records.item(self, transform, null, id, null);
    outer.kind = c.TYPST_ITEM_SCENE;
    outer.scene = try native_records.childScene(self, level.items.items);
    outer.clip = outer_clip;
    try self.append(outer);
}

/// The patches of a paint that paint any color: those where its stops are
/// transparent across the field are left out, into arrays of their own.
pub const Painted = struct {
    patches: Gradient.Patches,
    owned: bool = false,

    /// Null when no patch paints.
    pub fn of(allocator: std.mem.Allocator, patches: Gradient.Patches) !?Painted {
        var count: usize = 0;
        for (patches.values) |*values| count += @intFromBool(patches.stops.paints(values));
        if (count == 0) return null;
        if (count == patches.values.len) return .{ .patches = patches };
        const points = try allocator.alloc([16]g.Point, count);
        errdefer allocator.free(points);
        const values = try allocator.alloc([16]f64, count);
        var next: usize = 0;
        for (patches.points, patches.values) |*net, *coefficients| if (patches.stops.paints(coefficients)) {
            points[next] = net.*;
            values[next] = coefficients.*;
            next += 1;
        };
        var result = patches;
        result.points = points;
        result.values = values;
        result.shared = null;
        return .{ .patches = result, .owned = true };
    }

    pub fn deinit(self: Painted, allocator: std.mem.Allocator) void {
        if (!self.owned) return;
        allocator.free(self.patches.points);
        allocator.free(self.patches.values);
    }
};

/// The extent of a path's control points, which holds its curves.
pub fn controlBounds(path_: *const c.TypstPath) !g.BBox {
    var box: ?g.BBox = null;
    for (path_.segments[0..path_.segment_count]) |segment| {
        const count: usize = switch (segment.kind) {
            c.TYPST_SEGMENT_MOVE, c.TYPST_SEGMENT_LINE => 1,
            c.TYPST_SEGMENT_CUBIC => 3,
            c.TYPST_SEGMENT_CLOSE => 0,
            else => return error.InvalidPath,
        };
        const controls = [3]c.TypstPoint{ segment.p1, segment.p2, segment.p3 };
        for (controls[0..count]) |control| {
            const point = pointOf(control);
            box = if (box) |found| found.include(point) else .fromPoint(point);
        }
    }
    return box orelse error.InvalidPath;
}
