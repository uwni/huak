//! Cubic tensor strips with native segment time along u and a linear
//! cross-section along v. The stroke outline clips them all at once.
const std = @import("std");
const g = @import("../../geometry.zig");
const Point = g.Point;
const Cubic = g.Cubic;
const Path = @import("../../path/Path.zig");
const Span = Path.Source.Span;
const Mesh = @import("Mesh.zig");
const Sampler = @import("Sampler.zig");
const Options = @import("../outline.zig").Options;
const parallel = @import("../envelope/parallel.zig");
const disk = @import("../envelope/disk.zig");
const Pen = @import("../../style.zig").Pen;
const stationary = @import("../envelope/prepare.zig").stationary;

/// For an asymmetric nib the outline still decides coverage. Use a disk
/// containing the tip so the color extends to both sides of the outline.
fn coverRadius(nib: @import("../nib.zig").Nib) !f64 {
    const box = try nib.bounds();
    const radius = std.math.hypot(@max(@abs(box.min.x), @abs(box.max.x)), @max(@abs(box.min.y), @abs(box.max.y)));
    if (!std.math.isFinite(radius)) return error.NonFinite;
    return radius;
}

fn net(center: Cubic, normals: Cubic, radius: f64, tolerance: f64) !Mesh.Net {
    var points: Mesh.Net = undefined;
    inline for (.{ "p0", "p1", "p2", "p3" }, 0..) |field, i| {
        const point = @field(center, field);
        const offset = @field(normals, field).scale(radius);
        const a = try point.offsetWithin(offset, tolerance);
        const b = try point.offsetWithin(offset.scale(-1), tolerance);
        points[4 * i ..][0..4].* = .{ a, a.lerp(b, 1.0 / 3.0), a.lerp(b, 2.0 / 3.0), b };
    }
    return points;
}

fn constant(normal: Point) Cubic {
    return .{ .p0 = normal, .p1 = normal, .p2 = normal, .p3 = normal };
}

// Match the arc's angle parameter, not just its locus. The Hermite error
// is bounded by max |P''''| / 384 on the unit interval.
fn centerline(curve: Path.Curve, budget: f64) ?Cubic {
    if (curve != .arc) return curve.toCubic();
    const arc = curve.arc;
    const square = arc.sweep * arc.sweep;
    if ((arc.u.norm() + arc.v.norm()) * square * square / 384 > budget) return null;
    return .{
        .p0 = arc.start,
        .p1 = arc.start.add(arc.derivative(0).scale(1.0 / 3.0)),
        .p2 = arc.end.sub(arc.derivative(1).scale(1.0 / 3.0)),
        .p3 = arc.end,
    };
}

const Strip = struct {
    sampler: *const Sampler,
    radius: f64,
    explicit_nib: bool,
    options: Options,

    fn body(self: Strip, curve: Path.Curve, span: Span, depth: usize) !void {
        const tolerance = self.options.tolerance;
        // Allow for rounding and the independent fits of the two parallels
        // in the clip. Straight sides need no extension.
        const width = if (curve == .line) self.radius else self.radius + tolerance;
        if (centerline(curve, tolerance * 0.25)) |center| {
            const normals = if (curve == .line)
                constant(parallel.right(try curve.derivative(0).normalized()))
            else
                try parallel.normalField(center, tolerance * 0.25 / width);
            if (normals) |n| {
                const points = try net(center, n, width, tolerance);
                return self.sampler.ribbon(&points, span);
            }
        }
        if (depth == 0) return error.StrokeWorkLimit;
        const halves = span.split() orelse return error.PrecisionRange;
        try self.body(curve.subsegment(0, 0.5), halves[0], depth - 1);
        try self.body(curve.subsegment(0.5, 1), halves[1], depth - 1);
    }

    // Cover the real caps and corners behind the strips. Only the part
    // inside the outline and outside the varying strips stays visible.
    fn cover(self: Strip, point: Point, extent: f64, stamp: Span) !void {
        const dx: Point = .{ .x = extent, .y = 0 };
        const center = Cubic.line(point.sub(dx), point.add(dx));
        const points = try net(center, constant(.{ .x = 0, .y = 1 }), extent, self.options.tolerance);
        try self.sampler.ribbon(&points, stamp);
    }

    fn corner(self: Strip, point: Point, incoming: Point, outgoing: Point, span: Span) !void {
        if (incoming.eql(outgoing)) return;
        var extent = self.radius;
        if (self.options.join == .miter) {
            if (disk.miterOffset(parallel.right(incoming), parallel.right(outgoing), self.radius, self.options.miter_limit)) |offset|
                extent = @max(extent, offset.norm());
        }
        try self.cover(point, extent, span.portion(0, 0));
    }

    fn cap(self: Strip, point: Point, span: Span, u: f64) !void {
        // A translated or asymmetric nib can protrude even at a butt cap.
        if (self.options.cap == .butt and !self.explicit_nib) return;
        const extent = if (self.options.cap == .square) self.radius * @sqrt(2.0) else self.radius;
        try self.cover(point, extent, span.portion(u, u));
    }
};

const End = struct { direction: Point, span: Span };

const Run = struct {
    origin: Point,
    move: Span,
    first: ?End = null,
    last: End = undefined,

    fn finish(self: Run, strip: Strip, point: Point, closed: bool) !void {
        if (self.first) |first| {
            if (closed) return strip.corner(self.origin, self.last.direction, first.direction, first.span);
            try strip.cap(self.origin, first.span, 0);
            try strip.cap(point, self.last.span, 1);
        } else if (!closed) {
            try strip.cap(point, self.move, 0);
        }
    }
};

/// Both passes stream the source. No per-command copy or join index is
/// needed. In overlaps the later strip wins, as for other patch meshes.
pub fn trace(sampler: *const Sampler, center: Path.Source, pen: *const Pen, options: Options) !void {
    const strip: Strip = .{
        .sampler = sampler,
        .radius = if (pen.nib) |nib| try coverRadius(nib) else pen.width * 0.5,
        .explicit_nib = pen.nib != null,
        .options = options,
    };
    inline for (.{ false, true }) |bodies| {
        var cursor = try center.cursor();
        var current: ?Point = null;
        var run: Run = undefined;
        var it = center.path.segments.iterator();
        while (it.next()) |segment| {
            const step = cursor.next(segment, current, if (current != null) run.origin else .zero);
            if (segment == .move) {
                if (!bodies) if (current) |point| try run.finish(strip, point, false);
                current = segment.move;
                run = .{ .origin = segment.move, .move = step.interval };
                continue;
            }
            const point = current orelse return error.InvalidPath;
            const curve = Path.Curve.fromSegment(segment, point, run.origin);
            const cubic = curve.toCubic();
            if (step.advances and !stationary(cubic)) {
                if (bodies) {
                    try strip.body(curve, step.interval, options.max_depth);
                } else {
                    const start = try cubic.startTangent().normalized();
                    if (run.first != null) {
                        try strip.corner(point, run.last.direction, start, step.interval);
                    } else run.first = .{ .direction = start, .span = step.interval };
                    run.last = .{ .direction = try cubic.endTangent().normalized(), .span = step.interval };
                }
            }
            current = curve.end();
            if (segment == .close) {
                if (!bodies) try run.finish(strip, current.?, true);
                current = null;
            }
        }
        if (!bodies) if (current) |point| try run.finish(strip, point, false);
    }
}
