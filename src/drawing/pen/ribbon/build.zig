//! Stream the original command clock or a measured dash trace. Only
//! actual run boundaries get caps. A smooth internal seam adds no patch.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const Lift = @import("../../path/Lift.zig");
const Measure = @import("../../path/Measure.zig");
const Direction = @import("../../path/Direction.zig");
const Pen = @import("../../style.zig").Pen;
const envelope = @import("../envelope.zig");
const prep = @import("../envelope/prepare.zig");
const dash = @import("../dash.zig");
const frames = @import("frame.zig");
const Ribbon = @import("../Ribbon.zig");
const Span = Path.Source.Span;
const Point = g.Point;
const Allocator = std.mem.Allocator;
const Support = @import("Support.zig");
pub const Endpoint = struct { time: f64, tangent: Point, support: ?Support = null, residual: f64 = 0 };

pub const Builder = struct {
    allocator: Allocator,
    patches: std.ArrayList(Ribbon.Patch) = .empty,
    fans: std.ArrayList(Ribbon.Fan) = .empty,
    chords: std.ArrayList(Ribbon.Chord) = .empty,
    cuts: std.ArrayList(f64) = .empty,
    vertices: []const Point = &.{},
    width: Ribbon.Width = undefined,
    walk: ?envelope.Builder = null,
    options: envelope.Options,
    path: u32 = 0,
    contour: u32 = 0,
    anchor: f64 = 0,
    first: ?Endpoint = null,
    last: ?Endpoint = null,

    pub fn append(b: *Builder, kind: Ribbon.Kind, index: usize, lo: f64, hi: f64) !void {
        if (b.patches.items.len >= b.options.max_segments or index > std.math.maxInt(u32)) return error.StrokeWorkLimit;
        try b.patches.append(b.allocator, .{ .path = b.path, .contour = b.contour, .index = @intCast(index), .kind = kind, .t = .{ .low = lo, .high = hi } });
    }

    pub fn appendFan(b: *Builder, kind: Ribbon.Kind, f: Ribbon.Fan, basis: Ribbon.Fan.Basis) !void {
        if (!f.from.isFinite() or !f.to.isFinite() or !f.offset.isFinite()) return error.ResolutionLimit;
        if (f.sweep == 0 and g.crossSign(f.offset, f.from, f.offset, f.to) == .eq) return;
        try b.append(kind, b.fans.items.len, 0, 1);
        b.patches.items[b.patches.items.len - 1].fan_basis = basis;
        try b.fans.append(b.allocator, f);
    }

    fn fan(b: *Builder, kind: Ribbon.Kind, time: f64, from: Point, to: Point, sweep: f64) !void {
        return b.appendFan(kind, .{ .time = time, .from = from, .to = to, .sweep = sweep }, .unit);
    }

    pub fn join(b: *Builder, incoming: Endpoint, outgoing: Endpoint) !void {
        if (incoming.support != null) return Support.join(b, incoming, outgoing);
        const a = incoming.tangent;
        const c = outgoing.tangent;
        const side = g.crossSign(.zero, a, .zero, c);
        if (side == .eq and a.dot(c) > 0) return;
        const sign: f64 = if (side == .lt) -1 else 1;
        const from = frames.right(a).scale(sign);
        const to = frames.right(c).scale(sign);
        const time = outgoing.time;
        switch (b.options.join) {
            .round => {
                const angle = Direction.turnAngle(.{ a.x, a.y }, .{ c.x, c.y });
                if (angle == 0) return error.PrecisionRange;
                return b.fan(.join, time, from, to, angle);
            },
            .miter => if (envelope.disk.miterOffset(from, to, 1, b.options.miter_limit)) |tip| {
                try b.fan(.join, time, from, tip, 0);
                return b.fan(.join, time, tip, to, 0);
            },
            .bevel => {},
        }
        try b.fan(.join, time, from, to, 0);
    }

    fn cap(b: *Builder, end: Endpoint, sign: f64) !void {
        if (end.support) |s| return s.cap(b, end, sign);
        const forward = end.tangent.scale(sign);
        const from = frames.right(forward);
        const to = from.scale(-1);
        switch (b.options.cap) {
            .butt => {},
            .round => try b.fan(.cap, end.time, from, to, std.math.pi),
            .square => {
                const a = from.add(forward);
                const c = to.add(forward);
                try b.fan(.cap, end.time, from, a, 0);
                try b.fan(.cap, end.time, a, c, 0);
                try b.fan(.cap, end.time, c, to, 0);
            },
        }
    }

    fn finish(b: *Builder, closed: bool) !void {
        if (b.first) |first| {
            if (closed) {
                try b.join(b.last.?, first);
            } else {
                try b.cap(first, -1);
                try b.cap(b.last.?, 1);
            }
        } else if (!closed and b.options.cap != .butt) {
            // The disk envelope stamps a circle for a stationary run.
            if (b.vertices.len != 0) {
                try Support.stamp(b);
            } else {
                const x = Point{ .x = 1, .y = 0 };
                try b.fan(.dot, b.anchor, x, x.scale(-1), std.math.pi);
                try b.fan(.dot, b.anchor, x.scale(-1), x, std.math.pi);
            }
        }
        b.first = null;
        b.last = null;
    }

    fn body(b: *Builder, metric: *const Measure, span: Span) !void {
        if (span.begin == span.end) return;
        const base = @floor(span.begin);
        const index: usize = @intFromFloat(base);
        if (span.contour != b.contour or index >= metric.curveCount() or span.end > base + 1) return error.InvalidPath;
        const curve = metric.curve(index);
        switch (curve) {
            .line => |l| if (l[0].eql(l[1])) return,
            .cubic => |c| if (prep.stationary(c)) return,
            .arc => |a| if (a.sweep == 0 or (prep.zero(a.u) and prep.zero(a.v))) return,
        }
        const lo = span.begin - base;
        const hi = span.end - base;
        if (b.vertices.len != 0) return Support.sweep(b, curve, index, lo, hi);
        const first: Endpoint = .{ .time = span.begin, .tangent = try frames.direction(curve, lo) };
        if (b.last) |last| try b.join(last, first) else b.first = first;
        try b.append(.body, index, lo, hi);
        b.last = .{ .time = span.end, .tangent = if (curve == .line) first.tangent else try frames.direction(curve, hi) };
    }

    fn read(b: *Builder, metric: *const Measure, input: Path.Source) !void {
        const segments = input.path.segments.view();
        if (segments.len > b.options.max_segments *| 2 +| 1) return error.StrokeWorkLimit;
        var cursor = try input.cursor();
        var point: ?Point = null;
        var start: Point = .zero;
        for (0..segments.len) |i| {
            const tag = segments.tag(i);
            const step = cursor.next(tag, point, start);
            if (tag == .move) {
                if (point != null) try b.finish(false);
                b.contour = std.math.cast(u32, step.interval.contour) orelse return error.StrokeWorkLimit;
                b.anchor = step.interval.begin;
                start = segments.endPoint(i).?;
            } else if (step.advances) try b.body(metric, step.interval);
            if (tag == .close) try b.finish(true);
            point = segments.endPoint(i);
        }
        if (point != null) try b.finish(false);
    }
};

pub fn build(a: Allocator, layout: *const Lift.Layout, pens: []const Pen, gap: f64, options: envelope.Options, comptime rulings: enum { normal, support }) !Ribbon {
    if (pens.len != layout.measures.len or !(gap >= 0 and std.math.isFinite(gap))) return error.InvalidParameter;
    if (pens.len > std.math.maxInt(u32)) return error.StrokeWorkLimit;
    const widths = try a.alloc(Ribbon.Width, pens.len);
    errdefer a.free(widths);
    var b: Builder = .{ .allocator = a, .options = options };
    defer b.patches.deinit(a);
    defer b.fans.deinit(a);
    defer b.chords.deinit(a);
    defer b.cuts.deinit(a);
    for (pens, layout.measures, widths, 0..) |*pen, *metric, *width, i| {
        b.options = options.forPen(pen);
        try b.options.validate();
        if (!pen.paint.hasInk() or (pen.nib == null and pen.motion == null and pen.width == 0)) {
            width.* = .{ .radius = 0, .outer = 0 };
            continue;
        }
        const nib = try pen.fixedNib();
        const disk = try nib.diskRadius();
        if (disk == null and rulings != .support) return error.UnsupportedRibbonNib;
        const path = Path.borrowed(a, metric.source);
        b.vertices = if (disk == null) try @import("../outline.zig").nibVertices(a, nib, path, b.options) else &.{};
        defer if (nib == .ellipse) a.free(b.vertices);
        const r = disk orelse try Support.radius(b.vertices);
        const outer = r + gap;
        if (!std.math.isFinite(outer) or (gap > 0 and outer == r)) return error.PrecisionRange;
        width.* = .{ .radius = r, .outer = outer };
        b.width = width.*;
        if (r == 0) continue;
        b.walk = if (b.vertices.len > 0) try envelope.Builder.init(a, .{ .polygon = b.vertices }, b.options) else null;
        defer if (b.walk) |*walk| walk.result.deinit();
        b.path = @intCast(i);
        if (pen.dash.len == 0) {
            try b.read(metric, .{ .path = path });
        } else {
            var trace = try dash.measuredTrace(a, metric, pen.dash, pen.dash_phase, b.options);
            defer trace.deinit();
            try b.read(metric, trace.source());
        }
    }
    const patches = try b.patches.toOwnedSlice(a);
    errdefer a.free(patches);
    const chords = try b.chords.toOwnedSlice(a);
    errdefer a.free(chords);
    return .{ .allocator = a, .layout = layout, .widths = widths, .patches = patches, .fans = try b.fans.toOwnedSlice(a), .chords = chords };
}
