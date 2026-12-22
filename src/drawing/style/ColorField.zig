//! Piecewise-smooth 2D color field in local drawing coordinates: a contiguous
//! bank of closed vector clip paths paired with either solid fills or slices of
//! contiguous bilinear color patches. Smooth (unsplit) fields convert directly
//! to `Gradient.ColorPatches` and pay none of this clip overhead.
const std = @import("std");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const Segments = @import("../path/Segments.zig");
const color_patches = @import("../color_patches.zig");
const drawing_style = @import("../style.zig");
const LinearField = @import("linearize/Field.zig");
const bits = drawing_style.bits;
const Store = drawing_style.Gradient.Store;
const Color = drawing_style.Color;
const ColorPatches = drawing_style.Gradient.ColorPatches;
const Gradient = drawing_style.Gradient;
const ColorField = @This();

pub const PatchRange = struct {
    start: u32,
    len: u32,
};

pub const Fill = union(enum) {
    solid: Color,
    patches: PatchRange,
};

pub const Piece = struct {
    clip_start: u32,
    clip_len: u32,
    fill: Fill,
};

/// Contiguous segment bank holding every piece's closed clip path.
clips: Segments,
pieces: []const Piece,
/// Contiguous patch nets and corner colors indexed by `Piece.fill.patches`.
/// Empty when every piece has a solid fill.
points: []const [16]g.Point = &.{},
colors: []const [4]Color = &.{},
/// Set by style pools on owned values; leave null when constructing.
shared: ?*Shared = null,

pub const Shared = Store.Shared(ColorField);

pub fn clipOf(self: ColorField, piece: Piece) Path.View {
    return self.clips.slice(piece.clip_start, piece.clip_start + piece.clip_len);
}

pub fn patchesOf(self: ColorField, range: PatchRange) ColorPatches {
    return .{
        .points = self.points[range.start..][0..range.len],
        .colors = self.colors[range.start..][0..range.len],
    };
}

pub fn hasInk(self: ColorField) bool {
    for (self.pieces) |piece| switch (piece.fill) {
        .solid => |color| if (color.a > 0) return true,
        .patches => |range| if (self.patchesOf(range).hasInk()) return true,
    };
    return false;
}

pub fn isOpaque(self: ColorField) bool {
    for (self.pieces) |piece| switch (piece.fill) {
        .solid => |color| if (color.a != 1) return false,
        .patches => {},
    };
    return drawing_style.allOpaque(std.mem.bytesAsSlice(Color, std.mem.sliceAsBytes(self.colors)));
}

pub fn fallback(self: ColorField) Color {
    for (self.pieces) |piece| switch (piece.fill) {
        .solid => |color| return color,
        .patches => |range| if (range.len != 0) return self.colors[range.start][0],
    };
    return .{ .a = 0 };
}

pub fn dataSize(self: ColorField) usize {
    return self.clips.view().byteSize() +
        self.pieces.len * @sizeOf(Piece) +
        self.points.len * (@sizeOf([16]g.Point) + @sizeOf([4]Color));
}

pub fn validate(self: ColorField) error{ InvalidStyle, InvalidColor, NonFinite }!void {
    if (self.pieces.len == 0 or self.points.len != self.colors.len) return error.InvalidStyle;
    for (self.points) |patch| for (patch) |point| if (!point.isFinite()) return error.NonFinite;
    for (self.colors) |corners| for (corners) |color| if (!color.valid()) return error.InvalidColor;
    for (self.clips.view().scalars()) |scalar| if (!std.math.isFinite(scalar)) return error.NonFinite;
    for (self.pieces) |piece| {
        const end = std.math.add(usize, piece.clip_start, piece.clip_len) catch return error.InvalidStyle;
        if (piece.clip_len == 0 or end > self.clips.len) return error.InvalidStyle;
        switch (piece.fill) {
            .solid => |color| if (!color.valid()) return error.InvalidColor,
            .patches => |range| {
                const pend = std.math.add(usize, range.start, range.len) catch return error.InvalidStyle;
                if (range.len == 0 or pend > self.points.len) return error.InvalidStyle;
            },
        }
    }
}

pub fn pooled(self: ColorField, allocator: std.mem.Allocator, store: ?*Store) !ColorField {
    return Shared.pooled(allocator, store, self);
}

pub fn adopt(self: ColorField, allocator: std.mem.Allocator, store: ?*Store) !ColorField {
    return (try Shared.adopt(allocator, store, self)).view();
}

pub fn digest(self: ColorField) u64 {
    if (self.shared) |shared| return shared.digest;
    const hashBytes = std.hash.Wyhash.hash;
    const view = self.clips.view();
    var h = hashBytes(0, std.mem.sliceAsBytes(view.commands[0..view.len]));
    h = hashBytes(h, bits(view.scalars()));
    h = hashBytes(h, bits(self.points));
    h = hashBytes(h, bits(self.colors));
    for (self.pieces) |piece| {
        h = hashBytes(h, std.mem.asBytes(&piece.clip_start));
        h = hashBytes(h, std.mem.asBytes(&piece.clip_len));
        const tag: u8 = @backingInt(piece.fill);
        h = hashBytes(h, &.{tag});
        switch (piece.fill) {
            .solid => |*color| h = hashBytes(h, bits(color)),
            .patches => |*range| {
                h = hashBytes(h, std.mem.asBytes(&range.start));
                h = hashBytes(h, std.mem.asBytes(&range.len));
            },
        }
    }
    return h;
}

pub fn eql(a: ColorField, b: ColorField) bool {
    if (a.shared != null and b.shared != null) {
        if (a.shared == b.shared) return true;
        if (a.shared.?.digest != b.shared.?.digest) return false;
    }
    if (a.pieces.len != b.pieces.len or a.points.len != b.points.len or a.colors.len != b.colors.len) return false;
    if (!a.clips.eql(b.clips.view())) return false;
    if (a.points.ptr != b.points.ptr and !std.mem.eql(u8, bits(a.points), bits(b.points))) return false;
    if (a.colors.ptr != b.colors.ptr and !std.mem.eql(u8, bits(a.colors), bits(b.colors))) return false;
    for (a.pieces, b.pieces) |pa, pb| {
        if (pa.clip_start != pb.clip_start or pa.clip_len != pb.clip_len) return false;
        if (std.meta.activeTag(pa.fill) != std.meta.activeTag(pb.fill)) return false;
        switch (pa.fill) {
            .solid => |*ca| if (!std.mem.eql(u8, bits(ca), bits(&pb.fill.solid))) return false,
            .patches => |ra| if (ra.start != pb.fill.patches.start or ra.len != pb.fill.patches.len) return false,
        }
    }
    return true;
}

pub fn dupe(self: ColorField, allocator: std.mem.Allocator) !ColorField {
    var clips = try self.clips.clone(allocator);
    errdefer clips.deinit(allocator);
    const pieces = try allocator.dupe(Piece, self.pieces);
    errdefer allocator.free(pieces);
    const points = try allocator.dupe([16]g.Point, self.points);
    errdefer allocator.free(points);
    const colors = try allocator.dupe([4]Color, self.colors);
    return .{ .clips = clips, .pieces = pieces, .points = points, .colors = colors };
}

pub fn free(self: ColorField, allocator: std.mem.Allocator) void {
    var clips = self.clips;
    clips.deinit(allocator);
    allocator.free(self.pieces);
    allocator.free(self.points);
    allocator.free(self.colors);
}

/// Converts a linearized 2D `Field` in parameter coordinates into an adopted
/// `Gradient` in drawing coordinates under the affine `param_to_world` map.
/// Smooth fields (`regions.len == 0`) become plain `Gradient.color_patches`;
/// piecewise fields become `Gradient.field` with transformed clip contours.
pub fn fromLinearization(
    allocator: std.mem.Allocator,
    store: ?*Store,
    field: *const LinearField,
    param_to_world: g.Transform,
) !Gradient {
    if (!param_to_world.isFinite()) return error.NonFinite;
    const target = if (store) |s| s.lockedAllocator() else allocator;

    if (field.regions.len == 0) {
        if (field.patches.len == 0) return error.InvalidStyle;
        const pts = try target.alloc([16]g.Point, field.patches.len);
        errdefer target.free(pts);
        const cols = try target.alloc([4]Color, field.patches.len);
        errdefer target.free(cols);
        fillPatches(field.patches, param_to_world, pts, cols);
        const raw: ColorPatches = .{ .points = pts, .colors = cols };
        try raw.validate();
        return .{ .color_patches = try raw.adopt(allocator, store) };
    }

    var total_cmds: usize = 0;
    var total_scalars: usize = 0;
    for (field.regions) |*region| {
        const view = region.clip.segments.view();
        if (view.len == 0) return error.InvalidStyle;
        total_cmds = std.math.add(usize, total_cmds, view.len) catch return error.OutOfMemory;
        total_scalars = std.math.add(usize, total_scalars, view.scalarCount()) catch return error.OutOfMemory;
    }

    var clips: Segments = .empty;
    errdefer clips.deinit(target);
    try clips.reserve(target, total_cmds, total_scalars);

    const pieces = try target.alloc(Piece, field.regions.len);
    errdefer target.free(pieces);

    for (field.regions, pieces) |*region, *piece| {
        const start: u32 = @intCast(clips.len);
        const view = region.clip.segments.view();
        for (0..view.len) |i| {
            clips.appendAssumeCapacity(transformSegment(view.get(i), param_to_world));
        }
        piece.* = .{
            .clip_start = start,
            .clip_len = @intCast(view.len),
            .fill = switch (region.fill) {
                .solid => |c| .{ .solid = c },
                .patches => |s| .{ .patches = .{ .start = s.start, .len = s.len } },
            },
        };
    }

    const pts = try target.alloc([16]g.Point, field.patches.len);
    errdefer target.free(pts);
    const cols = try target.alloc([4]Color, field.patches.len);
    errdefer target.free(cols);
    fillPatches(field.patches, param_to_world, pts, cols);

    const raw: ColorField = .{
        .clips = clips,
        .pieces = pieces,
        .points = pts,
        .colors = cols,
    };
    try raw.validate();
    return .{ .field = try raw.adopt(allocator, store) };
}

fn fillPatches(src: []const LinearField.Patch, transform: g.Transform, pts: [][16]g.Point, cols: [][4]Color) void {
    for (src, pts, cols) |*patch, *net, *corners| {
        const lo = transform.apply(.{ .x = patch.domain[0].lo, .y = patch.domain[1].lo });
        const hi = transform.apply(.{ .x = patch.domain[0].hi, .y = patch.domain[1].hi });
        net.* = color_patches.plane(lo, hi);
        corners.* = patch.colors;
    }
}

fn transformSegment(segment: Path.Segment, transform: g.Transform) Path.Segment {
    return switch (segment) {
        .move => |p| .{ .move = transform.apply(p) },
        .line => |p| .{ .line = transform.apply(p) },
        .cubic => |c| .{ .cubic = .{
            .c1 = transform.apply(c.c1),
            .c2 = transform.apply(c.c2),
            .end = transform.apply(c.end),
        } },
        .arc => |arc| .{ .arc = arc.transformed(transform) },
        .close => .close,
    };
}

test "ColorField adopts, shares through Store, validates and cleans up across OOM" {
    const t = std.testing;
    const exercise = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var store = Store.init(allocator);
            defer store.deinit();
            var pool_a = drawing_style.Pool.initWithMeshes(allocator, &store);
            defer pool_a.deinit();
            var pool_b = drawing_style.Pool.initWithMeshes(allocator, &store);
            defer pool_b.deinit();

            var left = try Path.rectangle(allocator, .{ .x = 0, .y = 0 }, 0.5, 1);
            defer left.deinit();
            var right = try Path.rectangle(allocator, .{ .x = 0.5, .y = 0 }, 0.5, 1);
            defer right.deinit();

            const patch: LinearField.Patch = .{
                .domain = .{ .{ .lo = 0.5, .hi = 1 }, .{ .lo = 0, .hi = 1 } },
                .colors = .{ .{ .r = 0, .g = 0, .b = 1, .a = 0.5 }, .{ .r = 0, .g = 1, .b = 1, .a = 0.5 }, .{ .r = 1, .g = 1, .b = 1, .a = 1 }, .{ .r = 1, .g = 0, .b = 1, .a = 1 } },
            };
            const field: LinearField = .{
                .patches = &.{patch},
                .regions = &.{
                    .{ .clip = left, .fill = .{ .solid = .{ .r = 1, .g = 0, .b = 0 } }, .bbox = .{ .min = .zero, .max = .{ .x = 0.5, .y = 1 } } },
                    .{ .clip = right, .fill = .{ .patches = .{ .start = 0, .len = 1 } }, .bbox = .{ .min = .{ .x = 0.5, .y = 0 }, .max = .{ .x = 1, .y = 1 } } },
                },
                .max_error = 0,
                .estimated = false,
            };

            const grad = try fromLinearization(allocator, &store, &field, .{ .a = 100, .d = 50, .e = 10, .f = 20 });
            defer grad.deinit(allocator);
            try t.expect(grad == .field);
            try t.expect(!grad.isOpaque());
            try t.expect(grad.hasInk());
            try t.expectEqual(@as(f64, 1), grad.fallback().r);

            const style: drawing_style.Style = .{ .fill = .{ .gradient = &grad } };
            const s1 = try pool_a.intern(&style);
            const s2 = try pool_b.intern(s1);
            try t.expectEqual(s1.gradientFor(.fill).?.field.pieces.ptr, s2.gradientFor(.fill).?.field.pieces.ptr);
            try t.expectEqual(@as(usize, 1), store.count());
            try t.expectEqual(@as(usize, 3), grad.field.shared.?.referenceCount());
        }
    }.run;
    try exercise(t.allocator);
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}
