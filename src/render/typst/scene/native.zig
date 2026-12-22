//! C records in the builder's arena and the value conversions they need: items, styles, paths, child scenes, colors with the RGBA8 output policy, points, transforms and path segments.
const std = @import("std");
const typst = @import("libtypst");
const c = typst.c;
const g = @import("../../../drawing/geometry.zig");
const DisplayList = @import("../../../drawing/DisplayList.zig");
const Gradient = @import("../../../drawing/style.zig").Gradient;
const Path = @import("../../../drawing/path/Path.zig");
const svg_animation = @import("../../svg/animation.zig");
const typst_scene = @import("../scene.zig");
const Builder = typst_scene.Builder;

pub fn childScene(self: *Builder, items: []const c.TypstSceneItem) !*c.TypstScene {
    const result = try scene(self, items, self.size);
    errdefer self.library.functions.scene_release(result);
    try self.children.append(self.arena.allocator(), result);
    return result;
}

pub fn scene(self: *Builder, items: []const c.TypstSceneItem, size: c.TypstPoint) !*c.TypstScene {
    const options: c.TypstSceneOptions = .{
        .struct_size = @sizeOf(c.TypstSceneOptions),
        .flags = 0,
        .width_pt = size.x,
        .height_pt = size.y,
        .items = items.ptr,
        .item_count = items.len,
    };
    var result: ?*c.TypstScene = null;
    var diagnostic: ?*c.TypstDiagnostics = null;
    defer self.library.functions.diagnostics_release(diagnostic);
    const status = self.library.functions.scene_create(&options, &result, &diagnostic);
    errdefer self.library.functions.scene_release(result);
    try self.library.check(status, diagnostic);
    return result orelse error.InvalidResult;
}

pub const PathCache = struct {
    const capacity = 4;
    const Entry = struct { source: u32, first: usize, count: usize, native: *const c.TypstPath };

    entries: [capacity]Entry = undefined,
    len: u8 = 0,

    pub fn get(self: *PathCache, range: DisplayList.PathRef) ?*const c.TypstPath {
        for (self.entries[0..self.len], 0..) |entry, i| {
            if (entry.source == range.source and entry.first == range.first and entry.count == range.count) {
                if (i != 0) {
                    var j = i;
                    while (j > 0) : (j -= 1) self.entries[j] = self.entries[j - 1];
                    self.entries[0] = entry;
                }
                return entry.native;
            }
        }
        return null;
    }

    pub fn put(self: *PathCache, range: DisplayList.PathRef, native: *const c.TypstPath) void {
        const keep = @min(@as(usize, self.len), capacity - 1);
        var i = keep;
        while (i > 0) : (i -= 1) self.entries[i] = self.entries[i - 1];
        self.entries[0] = .{ .source = range.source, .first = range.first, .count = range.count, .native = native };
        if (self.len < capacity) self.len += 1;
    }
};

pub const StyleCache = struct {
    const capacity = 4;
    pub const Value = struct {
        style: *const c.TypstStyle,
        options: ?*const c.TypstSceneItemOptions,
    };
    const Entry = struct { source: *const DisplayList.Style, value: Value };

    entries: [capacity]Entry = undefined,
    len: u8 = 0,

    pub fn get(self: *StyleCache, source: *const DisplayList.Style) ?Value {
        for (self.entries[0..self.len], 0..) |entry, i| {
            if (entry.source == source) {
                if (i != 0) {
                    var j = i;
                    while (j > 0) : (j -= 1) self.entries[j] = self.entries[j - 1];
                    self.entries[0] = entry;
                }
                return entry.value;
            }
        }
        return null;
    }

    pub fn put(self: *StyleCache, source: *const DisplayList.Style, value: Value) void {
        const keep = @min(@as(usize, self.len), capacity - 1);
        var i = keep;
        while (i > 0) : (i -= 1) self.entries[i] = self.entries[i - 1];
        self.entries[0] = .{ .source = source, .value = value };
        if (self.len < capacity) self.len += 1;
    }
};

pub fn path(self: *Builder, range: DisplayList.PathRef) !*const c.TypstPath {
    if (self.path_cache.get(range)) |cached| return cached;
    const result = try pathData(self, try self.segments.slice(range));
    self.path_cache.put(range, result);
    return result;
}

pub fn pathData(self: *Builder, segments: []const c.TypstPathSegment) !*const c.TypstPath {
    return pathDataIn(self.arena.allocator(), segments);
}

pub fn pathDataIn(memory: std.mem.Allocator, segments: []const c.TypstPathSegment) !*const c.TypstPath {
    const result = try memory.create(c.TypstPath);
    result.* = .{ .segments = segments.ptr, .segment_count = segments.len };
    return result;
}

/// An item placed by `transform`, clipped by `clip`, labeled by `id`, with
/// the gradients of `paints`: of its fill and of its stroke.
pub fn item(self: *Builder, transform: g.Transform, clip: ?DisplayList.PathRef, id: u64, paints: ?*const DisplayList.Style) !c.TypstSceneItem {
    return itemIn(self, self.arena.allocator(), transform, clip, id, paints);
}

pub fn itemIn(self: *Builder, memory: std.mem.Allocator, transform: g.Transform, clip: ?DisplayList.PathRef, id: u64, paints: ?*const DisplayList.Style) !c.TypstSceneItem {
    var result = std.mem.zeroes(c.TypstSceneItem);
    result.transform = nativeTransform(transform);
    if (clip) |range| result.clip = try path(self, range);
    const fill_gradient = if (paints) |style_| style_.gradientFor(.fill) else null;
    const stroke_gradient = if (paints) |style_| style_.gradientFor(.stroke) else null;
    if (id == 0 and fill_gradient == null and stroke_gradient == null) return result;
    const options = try memory.create(c.TypstSceneItemOptions);
    options.* = std.mem.zeroes(c.TypstSceneItemOptions);
    options.struct_size = @sizeOf(c.TypstSceneItemOptions);
    if (id != 0) {
        const tag = try memory.print(svg_animation.object_label ++ "{d}", .{id});
        options.flags = c.TYPST_SCENE_ITEM_ISOLATE_TRANSFORM;
        options.tag = .{ .data = tag.ptr, .len = tag.len };
    }
    if (fill_gradient) |gradient| options.fill_gradient = try nativeGradientIn(self, memory, gradient);
    if (stroke_gradient) |gradient| options.stroke_gradient = try nativeGradientIn(self, memory, gradient);
    result.options = options;
    return result;
}

fn nativeGradientIn(self: *Builder, memory: std.mem.Allocator, gradient: *const Gradient) !*const c.TypstGradient {
    const ramp = switch (gradient.*) {
        // `paint` encodes mesh fills before any native item exists, and a
        // stroke painted with a mesh is drawn as its footprint.
        .patches, .fan, .color_patches, .field, .path => unreachable,
        .linear, .radial => |value| value,
    };
    const colors = try memory.alloc(c.TypstColor, ramp.colors.len);
    for (ramp.colors, colors) |value, *dest| dest.* = nativeColor(value);
    const placed = ramp.offsets.len != 0;
    if (placed and !try self.library.supports(c.TYPST_CAP_GRADIENT_STOPS)) return error.Unsupported;
    const native = try memory.create(c.TypstGradient);
    native.* = .{
        .kind = if (gradient.* == .radial) c.TYPST_GRADIENT_RADIAL else c.TYPST_GRADIENT_LINEAR,
        .flags = if (placed) c.TYPST_GRADIENT_STOP_OFFSETS else 0,
        .start = .{ .x = ramp.start.x, .y = ramp.start.y },
        .end = .{ .x = ramp.end.x, .y = ramp.end.y },
        .colors = colors.ptr,
        .count = colors.len,
        .offsets = if (placed) ramp.offsets.ptr else null,
    };
    return native;
}

pub fn style(self: *Builder, value: *const DisplayList.Style) !*const c.TypstStyle {
    return styleIn(self.arena.allocator(), value);
}

/// Convert and reuse native style and gradient records for an immutable Style
/// pointer owned by the picture or prepared strokes.
pub fn cachedStyle(self: *Builder, value: *const DisplayList.Style) !StyleCache.Value {
    if (self.style_cache.get(value)) |cached| return cached;
    const memory = self.arena.allocator();
    const fill_gradient = value.gradientFor(.fill);
    const stroke_gradient = value.gradientFor(.stroke);
    var options: ?*const c.TypstSceneItemOptions = null;
    if (fill_gradient != null or stroke_gradient != null) {
        const record = try memory.create(c.TypstSceneItemOptions);
        record.* = std.mem.zeroes(c.TypstSceneItemOptions);
        record.struct_size = @sizeOf(c.TypstSceneItemOptions);
        if (fill_gradient) |gradient| record.fill_gradient = try nativeGradientIn(self, memory, gradient);
        if (stroke_gradient) |gradient| record.stroke_gradient = try nativeGradientIn(self, memory, gradient);
        options = record;
    }
    const result: StyleCache.Value = .{ .style = try styleIn(memory, value), .options = options };
    self.style_cache.put(value, result);
    return result;
}

pub fn styleIn(memory: std.mem.Allocator, value: *const DisplayList.Style) !*const c.TypstStyle {
    const result = try memory.create(c.TypstStyle);
    result.* = std.mem.zeroes(c.TypstStyle);
    result.fill_rule = switch (value.fill_rule) {
        .nonzero => c.TYPST_FILL_NONZERO,
        .evenodd => c.TYPST_FILL_EVENODD,
    };
    if (value.fill) |*fill| {
        result.flags |= c.TYPST_STYLE_FILL;
        result.fill = nativeColor(fill.fallback());
    }
    if (value.pen) |*pen| {
        result.flags |= c.TYPST_STYLE_STROKE;
        result.stroke = nativeColor(pen.paint.fallback());
        result.stroke_width_pt = pen.width;
        result.line_cap = switch (pen.cap) {
            .butt => c.TYPST_CAP_BUTT,
            .round => c.TYPST_CAP_ROUND,
            .square => c.TYPST_CAP_SQUARE,
        };
        result.line_join = switch (pen.join) {
            .miter => c.TYPST_JOIN_MITER,
            .round => c.TYPST_JOIN_ROUND,
            .bevel => c.TYPST_JOIN_BEVEL,
        };
        result.miter_limit = pen.miter_limit;
        result.dashes = pen.dash.ptr;
        result.dash_count = pen.dash.len;
        result.dash_phase_pt = pen.dash_phase;
    }
    return result;
}

fn nativeColor(value: DisplayList.Color) c.TypstColor {
    // Keep huak's existing RGBA8 output policy at the host boundary. libtypst's
    // generic scene interface continues to accept full native float channels.
    return .{ .r = channel(value.r), .g = channel(value.g), .b = channel(value.b), .a = channel(value.a) };
}

fn channel(value: f64) f64 {
    return DisplayList.Color.level(value) / DisplayList.Color.max_level;
}

pub fn pointOf(value: c.TypstPoint) g.Point {
    return .{ .x = value.x, .y = value.y };
}

pub fn nativeTransform(value: g.Transform) c.TypstTransform {
    return .{ .xx = value.a, .yx = value.b, .xy = value.c, .yy = value.d, .dx = value.e, .dy = value.f };
}

/// This is the boundary between analytic drawing geometry and the
/// MOVE/LINE/CUBIC/CLOSE records accepted by libtypst.
pub fn segmentSize(segments: Path.View, i: usize) !usize {
    return if (segments.tag(i) == .arc) segments.payload(i, .arc).cubicCount(g.curve_tolerance) else 1;
}

pub fn encodeSegment(segment: Path.Segment, out: []c.TypstPathSegment) void {
    if (segment == .arc) {
        for (out, 0..) |*dest, i| {
            const v = segment.arc.cubicPiece(i, out.len);
            dest.* = pathSegment(.{ .cubic = .{ .c1 = v.p1, .c2 = v.p2, .end = v.p3 } });
        }
    } else out[0] = pathSegment(segment);
}

pub fn encodePath(allocator: std.mem.Allocator, segments: Path.View) ![]c.TypstPathSegment {
    var count: usize = 0;
    for (0..segments.len) |i| count = std.math.add(usize, count, try segmentSize(segments, i)) catch return error.OutOfMemory;
    const data = try allocator.alloc(c.TypstPathSegment, count);
    errdefer allocator.free(data);
    var cursor: usize = 0;
    for (0..segments.len) |i| {
        const n = try segmentSize(segments, i);
        encodeSegment(segments.get(i), data[cursor..][0..n]);
        cursor += n;
    }
    return data;
}

pub fn pathSegment(segment: Path.Segment) c.TypstPathSegment {
    var raw = std.mem.zeroes(c.TypstPathSegment);
    switch (segment) {
        .move => |point| {
            raw.kind = c.TYPST_SEGMENT_MOVE;
            raw.p1 = .{ .x = point.x, .y = point.y };
        },
        .line => |point| {
            raw.kind = c.TYPST_SEGMENT_LINE;
            raw.p1 = .{ .x = point.x, .y = point.y };
        },
        .cubic => |curve| {
            raw.kind = c.TYPST_SEGMENT_CUBIC;
            raw.p1 = .{ .x = curve.c1.x, .y = curve.c1.y };
            raw.p2 = .{ .x = curve.c2.x, .y = curve.c2.y };
            raw.p3 = .{ .x = curve.end.x, .y = curve.end.y };
        },
        .arc => unreachable, // Variable-length encoding goes through encodeSegment.
        .close => raw.kind = c.TYPST_SEGMENT_CLOSE,
    }
    return raw;
}

test "builder path and style caches reuse native records without aliasing transient styles" {
    const t = std.testing;
    const NativeSegments = @import("NativeSegments.zig");
    const paint_routes = @import("paint.zig");
    const strokes_mod = @import("strokes.zig");
    const pens = @import("../../../drawing/pen/root.zig");
    const a = t.allocator;
    var circle = try Path.circle(a, .zero, 3);
    defer circle.deinit();
    var rect = try Path.rectangle(a, .zero, 4, 4);
    defer rect.deinit();
    var picture = DisplayList.init(a);
    defer picture.deinit();
    const grad: DisplayList.Gradient = .{ .linear = .{
        .start = .zero,
        .end = .{ .x = 4, .y = 0 },
        .colors = &.{ .black, .white },
    } };
    const solid: DisplayList.Style = .{ .fill = .black };
    const ramped: DisplayList.Style = .{ .fill = .{ .gradient = &grad } };
    for (0..8) |i| {
        const dx: f64 = @floatFromInt(i * 10);
        try picture.addPathView(&circle, &solid, .translation(dx, 0));
        try picture.addPathView(&rect, &ramped, .translation(dx, 10));
    }
    var library: typst.Library = undefined;
    var builder: Builder = .{
        .arena = .init(a),
        .library = &library,
        .picture = &picture,
        .size = .{ .x = 100, .y = 100 },
    };
    defer builder.deinit();
    builder.segments = try NativeSegments.init(builder.arena.allocator(), &picture);
    try builder.levels.append(builder.arena.allocator(), .{});
    for (picture.commands.items) |*command| {
        const draw = &command.path;
        try paint_routes.paint(&builder, .{ .stored = draw.path }, .{ .stable = draw.style }, draw.transform, 0);
    }
    const items = builder.levels.items[0].items.items;
    try t.expectEqual(@as(usize, 16), items.len);
    for (1..8) |i| {
        try t.expectEqual(items[0].path, items[i * 2].path);
        try t.expectEqual(items[0].style, items[i * 2].style);
        try t.expectEqual(items[1].path, items[i * 2 + 1].path);
        try t.expectEqual(items[1].style, items[i * 2 + 1].style);
        try t.expectEqual(items[1].options, items[i * 2 + 1].options);
        try t.expect(items[1].options != null);
    }
    // Transient stack styles must produce distinct records even at the same stack address.
    for ([_]DisplayList.Color{ .black, .white }) |color| {
        const temp: DisplayList.Style = .{ .fill = .{ .color = color } };
        try paint_routes.paint(&builder, .{ .stored = picture.commands.items[0].path.path }, .{ .transient = &temp }, .{}, 0);
    }
    const all = builder.levels.items[0].items.items;
    try t.expect(all[16].style != all[17].style);
    try t.expectEqual(@as(f64, 0), all[16].style.*.fill.r);
    try t.expectEqual(@as(f64, 1), all[17].style.*.fill.r);

    // Repeated physical-nib instances resolve once and share encoded stroke paths.
    var nib_pic = DisplayList.init(a);
    defer nib_pic.deinit();
    const nib_style: DisplayList.Style = .{ .pen = .{ .nib = pens.Nib.square(), .width = 1 } };
    for (0..8) |i| try nib_pic.addPathView(&circle, &nib_style, .translation(@floatFromInt(i * 10), 0));
    var nib_builder: Builder = .{ .arena = .init(a), .library = &library, .picture = &nib_pic, .size = .{ .x = 100, .y = 100 } };
    defer nib_builder.deinit();
    const prepared = try strokes_mod.prepareStrokes(&nib_builder);
    try t.expectEqual(@as(usize, 8), prepared.len);
    for (prepared[1..]) |entry| try t.expectEqual(prepared[0].?.path.encoded, entry.?.path.encoded);
}

test "interleaved non-adjacent native banks merge without growing interval capacity linearly" {
    const t = std.testing;
    const NativeSegments = @import("NativeSegments.zig");
    const a = t.allocator;
    const bank_a = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 1, .y = 0 } } });
    const bank_b = Path.View.literal(&.{ .{ .move = .{ .x = 2, .y = 0 } }, .{ .line = .{ .x = 3, .y = 0 } } });
    var picture = DisplayList.init(a);
    defer picture.deinit();
    try picture.sources.appendSlice(a, &.{ .{ .segments = bank_a }, .{ .segments = bank_b } });
    const ref_a: DisplayList.PathRef = .{ .source = 1, .first = 0, .count = bank_a.len };
    const ref_b: DisplayList.PathRef = .{ .source = 2, .first = 0, .count = bank_b.len };
    for (0..64) |_| {
        try picture.commands.append(a, .{ .path = .{ .path = ref_a, .style = &.{ .fill = .black }, .transform = .{} } });
        try picture.commands.append(a, .{ .path = .{ .path = ref_b, .style = &.{ .fill = .black }, .transform = .{} } });
    }
    var counter = t.FailingAllocator.init(a, .{});
    const native = try NativeSegments.init(counter.allocator(), &picture);
    defer native.deinit(counter.allocator());
    try t.expectEqual(@as(usize, 2), native.intervals.len);
    try t.expectEqual(bank_a.len + bank_b.len, native.data.len);
    // Live bytes must stay bounded to the 2 merged intervals + 4 segments.
    try t.expectEqual(
        (bank_a.len + bank_b.len) * @sizeOf(c.TypstPathSegment) + 2 * @sizeOf(NativeSegments.Interval),
        counter.allocated_bytes - counter.freed_bytes,
    );
    try t.expect(counter.allocated_bytes <= 4096);
}
