//! Visibility culling and color-patch composition for mesh gradients shared
//! across translucent layers.
const std = @import("std");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const outline = @import("../outline.zig");
const enclosure = @import("../enclosure.zig");
const color_patches = @import("../color_patches.zig");
const conic_mesh = @import("../conic.zig");
const transparency = @import("../transparency.zig");
const paints = @import("paints.zig");
const visibility = @import("visibility.zig");
const Color = style.Color;
const Gradient = style.Gradient;
const Real = enclosure.Real;
const Rgba = enclosure.Rgba;
const Expr = transparency.Expr;
const opaqueColor = transparency.opaqueColor;
const netsOf = transparency.netsOf;
const Where = visibility.Where;
const paintOf = paints.paintOf;
const composedInto = paints.composedInto;

/// Of patches `nets` with `colorings`, which are narrowed to match,
/// those that can show, or null when none can: those that can meet
/// `where`, and with `painting` only those where no field is
/// transparent across the patch. A field paint claims nothing (see
/// `paints.claims`), so where it paints nothing other pieces paint what
/// shows, as long as every piece of its group leaves the same patches
/// out: pieces on a paint's own patches do, but conic paints are
/// lowered to different patches for different pieces.
pub fn showingPatches(self: anytype, nets: []const [16]g.Point, colorings: []color_patches.Coloring, where: Where, painting: bool) !?[]const [16]g.Point {
    // Fully visible inputs need no index list. Materialize the prefix
    // only when a visible patch follows a hole.
    var prefix: usize = 0;
    var kept: std.ArrayList(usize) = .empty;
    defer kept.deinit(self.gpa);
    for (nets, 0..) |*net, k| {
        if (!where.meets(net, self.options.tolerance)) continue;
        const shows = !painting or for (colorings) |coloring| {
            if (coloring == .field and !coloring.field.stops.paints(&coloring.field.values[k])) break false;
        } else true;
        if (!shows) continue;
        if (prefix == k) {
            prefix += 1;
            continue;
        }
        if (kept.items.len == 0) {
            const indices = try kept.addManyAsSlice(self.gpa, prefix);
            for (indices, 0..) |*p, i| p.* = i;
        }
        try kept.append(self.gpa, k);
    }
    if (kept.items.len == 0) {
        if (prefix == 0) return null;
        for (colorings) |*coloring| switch (coloring.*) {
            .field => |*field| field.values = field.values[0..prefix],
            .corners => |*corners| corners.* = corners.*[0..prefix],
        };
        return nets[0..prefix];
    }
    for (colorings) |*coloring| switch (coloring.*) {
        .field => |*field| field.values = try select(self, [16]f64, field.values, kept.items),
        .corners => |*corners| corners.* = try select(self, [4]Color, corners.*, kept.items),
    };
    return try select(self, [16]g.Point, nets, kept.items);
}

fn select(self: anytype, comptime T: type, items: []const T, kept: []const usize) ![]const T {
    const result = try self.arena.alloc(T, kept.len);
    for (kept, result) |k, *item| item.* = items[k];
    return result;
}

const Mapping = @import("axis.zig").Mapping;

const Scalar = struct { stops: Gradient.Stops, tolerance: f64 };

/// Compare visible coefficients, not just geometry. Retain one field
/// and merge stop tables in its units, before lowering to corner colors.
fn scalar(self: anytype, value: *const Expr, ids: []const u32, colors: []const color_patches.Coloring, comptime tag: std.meta.Tag(Gradient)) !?Scalar {
    var local: [4]Mapping = undefined;
    const maps = if (ids.len <= local.len) local[0..ids.len] else try self.arena.alloc(Mapping, ids.len);
    const first = @field(paintOf(self, ids[0]).gradient.*, @tagName(tag));
    var tolerance = first.tolerance;
    for (ids, maps, 0..) |id, *map, k| {
        const grad = paintOf(self, id).gradient;
        if (grad.* != tag) return null;
        const field = @field(grad.*, @tagName(tag));
        const ref = if (tag == .fan) first.values else colors[0].field.values;
        const vals = if (tag == .fan) field.values else colors[k].field.values;
        if (!transparency.sameBits(ref, vals)) return null;
        tolerance = @min(tolerance, field.tolerance);
        map.* = .{ .scale = field.stops.scale() };
    }
    // If a product is nonlinear in the field, the patch polynomial
    // may still be bilinear on its actual range. Try it before warning.
    const scale = (try paints.compositeScale(self, value, ids, maps, if (ids.len == 1) .interpolate else .exact)) orelse return null;
    return .{ .stops = .{ .levels = scale.positions, .colors = scale.colors }, .tolerance = tolerance };
}

pub fn compositeMesh(self: anytype, value: *const Expr, ids: []const u32, where: Where) !?Gradient {
    const first = paintOf(self, ids[0]).gradient;
    const lowered = first.* == .fan;
    if (lowered) if (try scalar(self, value, ids, &.{}, .fan)) |s| {
        var fan = first.fan;
        fan.stops = s.stops;
        fan.tolerance = s.tolerance;
        return .{ .fan = fan };
    };
    const colorings = try self.arena.alloc(color_patches.Coloring, ids.len);
    var nets: []const [16]g.Point = undefined;
    var margin: f64 = 0;
    var has_opaque = false;
    if (lowered) {
        const conics = try self.arena.alloc(Gradient.Conic, ids.len);
        for (ids, conics) |id, *conic| conic.* = paintOf(self, id).gradient.fan;
        const shared = try conic_mesh.sharedPatches(self.arena, conics, where.cover, outline.max_items);
        nets = shared.points;
        for (conics, colorings, 0..) |conic, *coloring, index| {
            coloring.* = .{ .field = .{ .values = shared.field(index), .stops = conic.stops } };
        }
    } else {
        nets = netsOf(first).?;
        for (ids, colorings) |id, *coloring| {
            const paint = paintOf(self, id);
            has_opaque = has_opaque or paint.isOpaque();
            switch (paint.gradient.*) {
                inline .patches, .color_patches => |p, tag| {
                    margin = @max(margin, p.margin);
                    coloring.* = if (tag == .patches) .{ .field = .{ .values = p.values, .stops = p.stops } } else .{ .corners = p.colors };
                },
                else => unreachable,
            }
        }
    }
    const shown = try showingPatches(self, nets, colorings, where, !lowered and !has_opaque) orelse return null;
    if (first.* == .patches) if (try scalar(self, value, ids, colorings, .patches)) |s| {
        return .{ .patches = .{ .points = shown, .values = colorings[0].field.values, .stops = s.stops, .margin = margin, .tolerance = s.tolerance } };
    };
    // Lowering a conic to patches may itself approximate the field.
    const exact = !lowered and try @import("proof_budget.zig").prove(self.gpa, @import("bilinear.zig").exact, .{ self, value, ids, colorings, shown.len });
    if (exact) {
        if (shown.len > outline.max_items) return error.GeometryWorkLimit;
        const leaf = try self.arena.alloc(Rgba(Real), ids.len);
        if (self.options.meshes) |store| {
            const target = store.lockedAllocator();
            const points = try target.dupe([16]g.Point, shown);
            errdefer target.free(points);
            const colors = try target.alloc([4]Color, shown.len);
            errdefer target.free(colors);
            mapCorners(self, value, ids, colorings, leaf, colors);
            return .{ .color_patches = try adoptColorPatches(self, store, .{ .points = points, .colors = colors, .margin = margin }) };
        }
        const colors = try self.arena.alloc([4]Color, shown.len);
        mapCorners(self, value, ids, colorings, leaf, colors);
        return .{ .color_patches = .{ .points = shown, .colors = colors, .margin = margin } };
    }
    self.approximations.mesh = true;
    const Flattening = @TypeOf(self);
    const Combine = struct {
        flattener: Flattening,
        value: *const Expr,
        ids: []const u32,

        pub fn colorInto(context: @This(), comptime T: type, colors: []const Rgba(T), out: *Rgba(T)) void {
            composedInto(context.flattener, T, context.value, context.ids, colors, out);
        }
    };
    const opts: color_patches.ComposeOptions = .{ .tolerance = Color.tolerance, .max_patches = outline.max_items, .workers = self.options.workers };
    const combiner: Combine = .{ .flattener = self, .value = value, .ids = ids };
    if (self.options.meshes) |store| {
        const target = store.lockedAllocator();
        const owned = try color_patches.compose(target, shown, colorings, combiner, opts);
        errdefer owned.deinit(target);
        var view = owned.view();
        view.margin = margin;
        return .{ .color_patches = try adoptColorPatches(self, store, view) };
    }
    var composed = try color_patches.composeArena(self.arena, shown, colorings, combiner, opts);
    composed.margin = margin;
    return .{ .color_patches = composed };
}

fn mapCorners(self: anytype, value: *const Expr, ids: []const u32, inks: []const color_patches.Coloring, leaves: []Rgba(Real), dest: [][4]Color) void {
    for (dest, 0..) |*out, k| {
        for (out, 0..) |*mapped, j| {
            for (inks, leaves) |paint, *leaf| {
                const color = switch (paint) {
                    .corners => |colors| colors[k][j],
                    .field => |f| f.stops.at(f.values[k][color_patches.corner_index[j]]),
                };
                enclosure.constantsInto(Real, color, leaf);
            }
            var result: Rgba(Real) = undefined;
            composedInto(self, Real, value, ids, leaves, &result);
            mapped.* = opaqueColor(result);
        }
    }
}

fn adoptColorPatches(self: anytype, store: *Gradient.Store, patches: Gradient.ColorPatches) !Gradient.ColorPatches {
    const shared = try Gradient.ColorPatches.Shared.adopt(self.gpa, store, patches);
    errdefer shared.release();
    try self.adopted_colors.append(self.arena, shared);
    return shared.view();
}

/// Flattens a single `ColorField` composited with solid paints and layer
/// opacities over the paper: solid pieces composite directly and patch pieces
/// composite bilinearly over the shared corner nets.
pub fn compositeField(self: anytype, value: *const Expr, ids: []const u32, where: Where) !?Gradient {
    _ = where;
    std.debug.assert(ids.len == 1);
    const source = paintOf(self, ids[0]).gradient.field;
    const store = self.options.meshes;
    const target = if (store) |s| s.lockedAllocator() else self.arena;

    var clips = try source.clips.clone(target);
    errdefer if (store != null) clips.deinit(target);
    const pieces = try target.alloc(Gradient.ColorField.Piece, source.pieces.len);
    errdefer if (store != null) target.free(pieces);

    var leaf: [1]Rgba(Real) = undefined;
    for (source.pieces, pieces) |piece, *out| {
        out.* = piece;
        if (piece.fill == .solid) {
            enclosure.constantsInto(Real, piece.fill.solid, &leaf[0]);
            var result: Rgba(Real) = undefined;
            composedInto(self, Real, value, ids, &leaf, &result);
            out.fill = .{ .solid = opaqueColor(result) };
        }
    }

    var pts: [][16]g.Point = &.{};
    errdefer if (store != null) target.free(pts);
    var cols: [][4]Color = &.{};
    errdefer if (store != null) target.free(cols);
    if (source.points.len != 0) {
        const coloring = [_]color_patches.Coloring{.{ .corners = source.colors }};
        const exact = try @import("proof_budget.zig").prove(self.gpa, @import("bilinear.zig").exact, .{ self, value, ids, &coloring, source.points.len });
        if (exact) {
            if (source.points.len > outline.max_items) return error.GeometryWorkLimit;
            pts = try target.dupe([16]g.Point, source.points);
            cols = try target.alloc([4]Color, source.colors.len);
            mapCorners(self, value, ids, &coloring, &leaf, cols);
        } else {
            self.approximations.mesh = true;
            const Flattening = @TypeOf(self);
            const Combine = struct {
                flattener: Flattening,
                value: *const Expr,
                ids: []const u32,

                pub fn colorInto(context: @This(), comptime T: type, colors: []const Rgba(T), out: *Rgba(T)) void {
                    composedInto(context.flattener, T, context.value, context.ids, colors, out);
                }
            };
            var all_pts: std.ArrayList([16]g.Point) = .empty;
            errdefer if (store != null) all_pts.deinit(target);
            var all_cols: std.ArrayList([4]Color) = .empty;
            errdefer if (store != null) all_cols.deinit(target);
            const opts: color_patches.ComposeOptions = .{ .tolerance = Color.tolerance, .max_patches = outline.max_items, .workers = self.options.workers };
            const combiner: Combine = .{ .flattener = self, .value = value, .ids = ids };
            for (pieces) |*piece| {
                if (piece.fill != .patches) continue;
                const r = piece.fill.patches;
                const sub = source.patchesOf(r);
                const start: u32 = @intCast(all_pts.items.len);
                const sub_col = [_]color_patches.Coloring{.{ .corners = sub.colors }};
                const owned = try color_patches.compose(self.gpa, sub.points, &sub_col, combiner, opts);
                defer owned.deinit(self.gpa);
                if (all_pts.items.len + owned.points.len > outline.max_items) return error.GeometryWorkLimit;
                try all_pts.appendSlice(target, owned.points);
                try all_cols.appendSlice(target, owned.colors);
                piece.fill = .{ .patches = .{ .start = start, .len = @intCast(owned.points.len) } };
            }
            pts = if (store != null) try all_pts.toOwnedSlice(target) else all_pts.items;
            cols = if (store != null) try all_cols.toOwnedSlice(target) else all_cols.items;
        }
    }
    const raw: Gradient.ColorField = .{ .clips = clips, .pieces = pieces, .points = pts, .colors = cols };
    if (store) |s| {
        const shared = try Gradient.ColorField.Shared.adopt(self.gpa, s, raw);
        errdefer shared.release();
        try self.adopted_fields.append(self.arena, shared);
        return .{ .field = shared.view() };
    }
    return .{ .field = raw };
}
