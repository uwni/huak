//! DXF geometry used by the Electrical IEC 60617 library. Coordinates stay in
//! drawing units. Do not quantize small offsets or recover radii from an image.
const std = @import("std");
const dxf = @import("dxf.zig");
const Point = dxf.Point;
const Record = dxf.Record;
const Allocator = std.mem.Allocator;
const Art = @import("Art.zig");

pub const Frame = struct {
    origin: Point = .{ 0, 0 },
    angle: f64 = 0,
    scale: f64 = 1,

    pub fn vector(self: Frame, p: Point) Point {
        const a = std.math.degreesToRadians(self.angle);
        const c = @cos(a) * self.scale;
        const s = @sin(a) * self.scale;
        return .{ p[0] * c - p[1] * s, p[1] * c + p[0] * s };
    }

    pub fn at(self: Frame, p: Point) Point {
        const v = self.vector(p);
        return .{ v[0] + self.origin[0], v[1] + self.origin[1] };
    }

    pub fn nested(self: Frame, r: Record, base: Point) !Frame {
        const scale = try r.num(41, 1);
        if (scale <= 0 or scale != try r.num(42, 1) or try r.integer(70) > 1 or try r.integer(71) > 1)
            return error.UnsupportedInsertion;
        var f: Frame = .{ .scale = self.scale * scale, .angle = self.angle + try r.num(50, 0), .origin = self.at(try r.point(10)) };
        f.origin = f.at(.{ -base[0], -base[1] });
        return f;
    }
};

pub const Vertex = struct {
    p: Point,
    bulge: f64 = 0,
    start: f64 = 0,
    end: f64 = 0,

    pub fn jsonStringify(v: Vertex, out: *std.json.Stringify) !void {
        if (v.bulge == 0) return out.write(v.p);
        try out.write(.{ v.p[0], v.p[1], v.bulge });
    }
};

// 10 starts a vertex. 40/41 and 42 belong to that vertex only. Hatch
// polylines use the same encoding, without widths.
fn readVertices(a: Allocator, fields: []const dxf.Field, n: usize, frame: Frame) ![]Vertex {
    var vertices: std.ArrayList(Vertex) = .empty;
    var i: usize = 0;
    while (i < fields.len) {
        if (fields[i].code != 10) {
            i += 1;
            continue;
        }
        const first = i;
        i += 1;
        while (i < fields.len and fields[i].code != 10) i += 1;
        const r: Record = .{ .kind = "VERTEX", .fields = fields[first..i] };
        try vertices.append(a, .{ .p = frame.at(try r.point(10)), .bulge = try r.num(42, 0), .start = try r.num(40, 0) * frame.scale, .end = try r.num(41, 0) * frame.scale });
    }
    if (vertices.items.len != n or n < 2) return error.InvalidVertices;
    return vertices.items;
}

pub const Stroke = struct {
    width: f64,
    dash: []const f64,
    pub fn make(a: Allocator, drawing: dxf.Drawing, r: Record, f: Frame) !Stroke {
        const factor = try r.num(48, 1) * f.scale;
        const name = r.text(6);
        const pattern = if (name.len == 0) &.{} else drawing.types.get(name) orelse return error.MissingLineType;
        const dash = try a.dupe(f64, pattern);
        for (dash) |*v| v.* *= factor;
        // DXF lineweights are in hundredths of a millimetre. Zero selects
        // the renderer's inherited weight. Explicit polyline widths override it.
        return .{ .width = @max(0, try r.num(370, 0)) / 100, .dash = dash };
    }
};

fn emitPolyline(out: *Art, vertices: []const Vertex, closed: bool, pen: Stroke) !void {
    for (vertices) |v| {
        if (v.start != 0 or v.end != 0) break;
    } else {
        return out.poly(vertices, closed, pen);
    }
    // The library also uses per-vertex widths for solid arrow tips.
    for (0..vertices.len - @as(usize, @intFromBool(!closed))) |i| {
        const v = vertices[i];
        const q = vertices[(i + 1) % vertices.len].p;
        if (v.start == v.end) {
            const segment = try out.a.dupe(Vertex, &.{ v, .{ .p = q } });
            try out.poly(segment, false, .{ .width = if (v.start > 0) v.start else pen.width, .dash = pen.dash });
            continue;
        }
        if (v.bulge != 0) return error.CurvedTaper;
        const dx = q[0] - v.p[0];
        const dy = q[1] - v.p[1];
        const len = @sqrt(dx * dx + dy * dy);
        if (len == 0) return error.ZeroTaper;
        const x = -dy / (2 * len);
        const y = dx / (2 * len);
        const points = [_]Point{
            .{ v.p[0] + x * v.start, v.p[1] + y * v.start }, .{ q[0] + x * v.end, q[1] + y * v.end },
            .{ q[0] - x * v.end, q[1] - y * v.end },         .{ v.p[0] - x * v.start, v.p[1] - y * v.start },
        };
        try out.solid(if (v.end == 0) &.{ points[0], points[1], points[3] } else if (v.start == 0) points[0..3] else &points);
    }
}

fn hatch(a: Allocator, out: *Art, r: Record, f: Frame) !void {
    var paths: std.ArrayList(@import("recognize.zig").Boundary) = .empty;
    for (r.fields, 0..) |field, i| {
        if (field.code != 92) continue;
        var end = i + 1;
        while (end < r.fields.len and r.fields[end].code != 97) end += 1;
        if (end == r.fields.len) return error.IncompleteHatch;
        const loop: Record = .{ .kind = "loop", .fields = r.fields[i..end] };
        const poly = try loop.integer(92) & 2 != 0;
        if (!poly) {
            for (loop.fields) |edge| if (edge.code == 72 and try edge.number() != 1) return error.UnknownHatchEdge;
        } else if (try loop.integer(73) != 1) return error.OpenHatch;
        try paths.append(a, .{ .vertices = try readVertices(a, loop.fields, try loop.integer(93), f) });
    }
    if (paths.items.len == 0 or paths.items.len != try r.integer(91)) return error.InvalidBoundary;
    if (try r.integer(70) == 1) {
        if (paths.items.len == 1) return out.face(paths.items[0]);
        try out.write(.{ "hatch", paths.items });
    } else {
        if (try r.integer(78) != 1 or try r.integer(79) != 0) return error.UnknownPattern;
        try out.write(.{ "pattern", paths.items, f.at(.{ try r.required(43), try r.required(44) }), f.vector(.{ try r.required(45), try r.required(46) }), f.angle + try r.required(53) });
    }
}

extern fn circuit_cubic_arcs(xy: [*]const Point, count: c_int, knots: [*]const f64, multiplicities: [*]const c_int, distinct: c_int, out: [*][4]Point) bool;
fn spline(a: Allocator, r: Record, f: Frame) ![][4]Point {
    if (try r.integer(71) != 3 or try r.integer(70) & 7 != 0 or r.get(41) != null) return error.UnknownSpline;
    const poles = try readVertices(a, r.fields, try r.integer(73), f);
    const points = try a.alloc(Point, poles.len);
    for (points, poles) |*p, v| p.* = v.p;
    var knots: std.ArrayList(f64) = .empty;
    var mults: std.ArrayList(c_int) = .empty;
    var count: usize = 0;
    for (r.fields) |field| if (field.code == 40) {
        const knot = try field.number();
        if (knots.items.len == 0 or knots.items[knots.items.len - 1] != knot) {
            try knots.append(a, knot);
            try mults.append(a, 0);
        }
        mults.items[mults.items.len - 1] += 1;
        count += 1;
    };
    if (count != poles.len + 4 or count != try r.integer(72) or knots.items.len < 2) return error.InvalidKnots;
    const parts = try a.alloc([4]Point, knots.items.len - 1);
    if (!circuit_cubic_arcs(points.ptr, @intCast(points.len), knots.items.ptr, mults.items.ptr, @intCast(knots.items.len), parts.ptr))
        return error.InvalidSpline;
    return parts;
}

pub fn emit(a: Allocator, out: *Art, drawing: dxf.Drawing, records: []const Record, index: *usize, f: Frame) !void {
    const r = records[index.*];
    var pen = try Stroke.make(a, drawing, r, f);
    if (r.is("HATCH")) return hatch(a, out, r, f);
    if (r.is("SPLINE")) return out.write(.{ "cubic", try spline(a, r, f), pen.width, pen.dash });
    if (r.is("LWPOLYLINE") or r.is("POLYLINE")) {
        const closed = try r.integer(70) & 1 != 0;
        if (r.is("LWPOLYLINE")) {
            const width = try r.num(43, 0);
            if (width > 0) pen.width = width * f.scale;
            return emitPolyline(out, try readVertices(a, r.fields, try r.integer(90), f), closed, pen);
        }
        var vertices: std.ArrayList(Vertex) = .empty;
        index.* += 1;
        while (index.* < records.len and records[index.*].is("VERTEX")) : (index.* += 1) {
            const v = records[index.*];
            try vertices.append(a, .{ .p = f.at(try v.point(10)), .bulge = try v.num(42, 0), .start = try v.num(40, 0) * f.scale, .end = try v.num(41, 0) * f.scale });
        }
        if (index.* == records.len or !records[index.*].is("SEQEND") or vertices.items.len < 2) return error.BadPolyline;
        return emitPolyline(out, vertices.items, closed, pen);
    }
    const p = f.at(try r.point(10));
    if (r.is("LINE")) return out.line(p, f.at(try r.point(11)), pen);
    if (r.is("CIRCLE")) return out.circle(p, try r.required(40) * f.scale, pen);
    if (r.is("ARC")) {
        const start = try r.required(50);
        var sweep = try r.required(51) - start;
        if (sweep <= 0) sweep += 360;
        return out.arc(.{ .center = p, .radius = try r.required(40) * f.scale, .start = start + f.angle, .sweep = sweep }, pen);
    }
    if (r.is("SOLID")) {
        // DXF traces alternate sides. A triangle repeats its last vertex.
        const q = f.at(try r.point(11));
        const s = f.at(try r.point(12));
        const t = f.at(try r.point(13));
        if (std.mem.eql(f64, &s, &t)) return out.solid(&.{ p, q, s });
        return out.solid(&.{ p, q, t, s });
    }
    std.debug.print("Unsupported DXF entity {s}\n", .{r.kind});
    return error.UnhandledGeometry;
}
