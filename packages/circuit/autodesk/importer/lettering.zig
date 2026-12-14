//! Exploded lettering in the Electrical library. Match the complete
//! construction before replacing anything. Ordinary ellipses, terminals
//! and neighbouring strokes remain independent of the text.
const std = @import("std");
const geo = @import("recognize.zig");
const Op = @import("Art.zig").Op;
const Point = @import("dxf.zig").Point;

pub const Label = struct {
    tag: []const u8,
    body: []const u8,
    origin: Point,
    at: Point,
    height: f64,
    x: u32,
    y: u32,
    angle: f64,
    aspect: f64,
};

pub const Glyph = struct {
    name: enum { theta, reactive_current, power_factor },
    center: Point,
    size: Point,
};

// A serif meets the vertical end of the bar along an edge of the same
// length. The two edges can overlap without their endpoints coinciding.
fn serif(ops: []Op, bar: *Op, p: Point, q: Point, side: f64) ?*Op {
    for (ops) |*op| {
        if (op == bar or op.shape != .face) continue;
        const v = op.shape.face.vertices;
        if (v.len != 4) continue;
        for (v, 0..) |u, i| {
            const a = u.p;
            const b = v[(i + 1) % 4].p;
            if (!geo.same(.{ a[0], b[0] }, .{ p[0], q[0] })) continue;
            if (!geo.same(.{ @abs(a[1] - b[1]), 0 }, .{ q[1] - p[1], 0 })) continue;
            if (@max(a[1], b[1]) <= p[1] or @min(a[1], b[1]) >= q[1]) continue;
            const c = v[(i + 2) % 4].p;
            const d = v[(i + 3) % 4].p;
            if ((c[0] - p[0]) * side <= 0 or (d[0] - p[0]) * side <= 0) continue;
            if (geo.distance(c, d) > geo.distance(a, b)) return op;
        }
    }
    return null;
}

// The source builds up the oval with eleven displaced copies. Its
// extent follows from the exact projections of the two radius vectors.
const Oval = struct {
    strokes: [11]*Op = undefined,
    low: Point = @splat(std.math.inf(f64)),
    high: Point = @splat(-std.math.inf(f64)),

    fn match(ops: []Op, bar: *Op, a: Point, b: Point) ?Oval {
        var oval: Oval = .{};
        var n: usize = 0;
        for (ops) |*op| {
            if (op.shape != .ellipse or !op.sameInk(bar.*)) continue;
            const e = op.shape.ellipse;
            const t = std.math.degreesToRadians(e.angle);
            const c = @cos(t);
            const s = @sin(t);
            const radius = Point{
                std.math.hypot(e.major * c, e.minor * s),
                std.math.hypot(e.major * s, e.minor * c),
            };
            if (e.center[0] - radius[0] > a[0] or e.center[0] + radius[0] < b[0] or
                e.center[1] - radius[1] > a[1] or e.center[1] + radius[1] < b[1]) continue;
            if (n == oval.strokes.len) return null;
            if (n > 0) {
                const first = oval.strokes[0].shape.ellipse;
                if (!geo.same(.{ e.major, e.minor }, .{ first.major, first.minor }) or
                    !geo.same(.{ e.angle, 0 }, .{ first.angle, 0 })) return null;
            }
            for (0..2) |i| {
                oval.low[i] = @min(oval.low[i], e.center[i] - radius[i]);
                oval.high[i] = @max(oval.high[i], e.center[i] + radius[i]);
            }
            oval.strokes[n] = op;
            n += 1;
        }
        if (n != oval.strokes.len) return null;
        return oval;
    }
};

pub fn recognizeTheta(ops: []Op) void {
    for (ops) |*bar| {
        if (bar.shape != .face) continue;
        const box = geo.boxOutline(bar.shape.face.vertices) orelse continue;
        if (box.angle != 0 or box.width <= box.height) continue;
        const a = box.at;
        const b = Point{ a[0] + box.width, a[1] + box.height };
        const oval = Oval.match(ops, bar, a, b) orelse continue;
        const top_left = Point{ a[0], b[1] };
        const bottom_right = Point{ b[0], a[1] };
        const left = serif(ops, bar, a, top_left, -1) orelse continue;
        const right = serif(ops, bar, bottom_right, b, 1) orelse continue;
        // The three solids may have any subset of their outlines repeated
        // as separate LINEs. Remove only exact matches to their own edges.
        for ([_]*Op{ bar, left, right }) |face| {
            const v = face.shape.face.vertices;
            for (v, 0..) |u, i| {
                if (face.findLine(ops, u.p, v[(i + 1) % v.len].p)) |edge| edge.shape = .skipped;
            }
            face.shape = .skipped;
        }
        for (oval.strokes) |op| op.shape = .skipped;
        bar.shape = .{ .glyph = .{ .name = .theta, .center = geo.midpoint(oval.low, oval.high), .size = geo.delta(oval.high, oval.low) } };
    }
}

// An open phi is a connected chain of circular arcs ending in a
// descending stem. Follow it backwards from the join, retaining every
// extremum of the source curves for the Typst ink box.
const Phase = struct {
    arcs: [4]*Op = undefined,
    low: Point,
    high: Point,

    fn include(self: *Phase, p: Point) void {
        for (0..2) |i| {
            self.low[i] = @min(self.low[i], p[i]);
            self.high[i] = @max(self.high[i], p[i]);
        }
    }

    fn match(ops: []Op, stem: *Op, n: usize) ?Phase {
        const a, const b = stem.shape.line;
        var p = if (a[1] > b[1]) a else b;
        const bottom = if (a[1] > b[1]) b else a;
        if (bottom[0] >= p[0]) return null;
        var result = Phase{ .low = p, .high = p };
        for (0..n) |i| {
            for (ops) |*candidate| {
                if (candidate.shape != .arc or !stem.sameInk(candidate.*)) continue;
                const arc = candidate.shape.arc;
                if (!geo.same(arc.point(arc.sweep), p)) continue;
                if (std.mem.findScalar(*Op, result.arcs[0..i], candidate) != null) return null;
                result.arcs[i] = candidate;
                p = arc.point(0);
                result.include(p);
                for ([_]f64{ 0, 90, 180, 270 }) |axis| {
                    const offset = @mod(axis - arc.start, 360);
                    if (offset < arc.sweep) result.include(arc.point(offset));
                }
                break;
            } else return null;
        }
        // The free end curls up to the left of the join. The stem
        // projects below the loop, inside its horizontal span.
        const join = if (a[1] > b[1]) a else b;
        if (p[0] >= join[0] or p[1] <= join[1] or bottom[1] >= result.low[1] or
            bottom[0] <= result.low[0] or join[0] >= result.high[0]) return null;
        result.include(bottom);
        return result;
    }
};

// A centered, fixed operator identifies the two constructions. Never
// interpret attribute values or isolated diagonal wires as lettering.
pub fn recognizePhase(ops: []Op) void {
    for (ops) |*op| {
        if (op.shape != .text) continue;
        const label = op.shape.text;
        if (label.tag.len != 0 or label.angle != 0 or label.x != 1) continue;
        const sine = std.mem.eql(u8, label.body, "sin");
        if (!sine and !std.mem.eql(u8, label.body, "cos")) continue;
        const n: usize = if (sine) 4 else 3;
        for (ops) |*stem| {
            if (stem.shape != .line) continue;
            var phase = Phase.match(ops, stem, n) orelse continue;
            if (phase.low[0] <= label.at[0] or phase.low[1] >= label.at[1] or phase.high[1] <= label.at[1]) continue;
            if (sine) {
                // IEC 60617 S00914, A00146. In "I sin φ" the sloping
                // stroke left of sin is the italic current symbol I.
                for (ops) |*current| {
                    if (current.shape != .line or !stem.sameInk(current.*)) continue;
                    const a, const b = current.shape.line;
                    const low = if (a[1] < b[1]) a else b;
                    const high = if (a[1] < b[1]) b else a;
                    if (!geo.same(.{ low[1], 0 }, .{ label.at[1], 0 })) continue;
                    if (high[0] >= label.at[0] or high[1] > label.at[1] + label.height or
                        low[0] >= high[0] or low[1] >= high[1]) continue;
                    phase.include(low);
                    phase.include(high);
                    current.shape = .skipped;
                    break;
                } else continue;
            }
            // Include the original TEXT insertion point (10) as well as
            // the other strokes. Typst sets the entire expression at once.
            phase.include(label.origin);
            phase.include(.{ label.origin[0], label.origin[1] + label.height });
            for (phase.arcs[0..n]) |arc| arc.shape = .skipped;
            stem.shape = .skipped;
            op.shape = .{ .glyph = .{
                .name = if (sine) .reactive_current else .power_factor,
                .center = geo.midpoint(phase.low, phase.high),
                .size = geo.delta(phase.high, phase.low),
            } };
            break;
        }
    }
}
