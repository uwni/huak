//! A block is an ordered list of placements. Pool geometry across the
//! library by exact definition, independently of location, labels and pins.
const std = @import("std");
const dxf = @import("dxf.zig");
const geo = @import("geometry.zig");
const recognize = @import("recognize.zig");
const parts = @import("parts.zig");
const lettering = @import("lettering.zig");
const Art = @This();
const Point = dxf.Point;
const Bytes = dxf.Bytes;
const Stroke = geo.Stroke;
const Vertex = geo.Vertex;

pub const Pool = struct {
    allocator: std.mem.Allocator,
    definitions: std.array_hash_map.String(void) = .empty,
    placements: usize = 0,

    fn intern(self: *Pool, data: Bytes) !usize {
        self.placements += 1;
        if (self.definitions.getIndex(data)) |id| return id;
        const id = self.definitions.count();
        try self.definitions.put(self.allocator, try self.allocator.dupe(u8, data), {});
        return id;
    }
    pub fn write(self: *const Pool, writer: *std.Io.Writer) !void {
        try writer.writeAll("[\n");
        for (self.definitions.keys(), 0..) |data, i| {
            if (i != 0) try writer.writeAll(",\n");
            try writer.writeAll(data);
        }
        try writer.writeAll("\n]");
    }
};

const Shape = union(enum) {
    part: parts.Part,
    line: [2]Point,
    arc: Arc,
    circle: recognize.Round,
    ellipse: recognize.Ellipse,
    glyph: lettering.Glyph,
    head: recognize.Head,
    face: recognize.Boundary,
    box: recognize.Box,
    poly: struct { vertices: []const Vertex, closed: bool },
    raw: Bytes,
    text: lettering.Label,
    skipped,
};
pub const Arc = recognize.Arc;
pub const Op = struct {
    shape: Shape,
    pen: Stroke,
    pub fn sameInk(self: Op, other: Op) bool {
        return self.pen.dash.len == 0 and other.pen.dash.len == 0 and self.pen.width == other.pen.width;
    }
    pub fn findLine(self: *Op, ops: []Op, a: Point, b: Point) ?*Op {
        if (recognize.same(a, b)) return null;
        for (ops) |*op| {
            if (op == self or op.shape != .line or !self.sameInk(op.*)) continue;
            const end = otherEnd(op.shape.line, a) orelse continue;
            if (recognize.same(end, b)) return op;
        }
        return null;
    }
};
const plain: Stroke = .{ .width = 0, .dash = &.{} };
a: std.mem.Allocator,
pool: *Pool,
ops: std.ArrayList(Op) = .empty,

fn push(self: *Art, shape: Shape, pen: Stroke) !void {
    try self.ops.append(self.a, .{ .shape = shape, .pen = pen });
}
pub fn write(self: *Art, v: anytype) !void {
    try self.push(.{ .raw = try std.json.Stringify.valueAlloc(self.a, v, .{}) }, plain);
}
pub fn label(self: *Art, v: lettering.Label) !void {
    try self.push(.{ .text = v }, plain);
}
pub fn line(self: *Art, p: Point, q: Point, pen: Stroke) !void {
    try self.push(.{ .line = .{ p, q } }, pen);
}
pub fn circle(self: *Art, p: Point, r: f64, pen: Stroke) !void {
    try self.push(.{ .circle = .{ .center = p, .radius = r } }, pen);
}
pub fn arc(self: *Art, v: Arc, pen: Stroke) !void {
    if (v.sweep == 360) return self.circle(v.center, v.radius, pen);
    try self.push(.{ .arc = v }, pen);
}
pub fn solid(self: *Art, points: []const Point) !void {
    if (points.len == 3) {
        if (recognize.head(points[0..3].*)) |h| return self.push(.{ .head = h }, plain);
    }
    const v = try self.a.alloc(Vertex, points.len);
    for (v, points) |*item, p| item.* = .{ .p = p };
    try self.face(.{ .vertices = v });
}
pub fn face(self: *Art, boundary: recognize.Boundary) !void {
    try self.push(.{ .face = boundary }, plain);
}
pub fn poly(self: *Art, vertices: []const Vertex, closed: bool, pen: Stroke) !void {
    var v = vertices;
    var loop = closed;
    if (v.len > 2 and recognize.same(v[0].p, v[v.len - 1].p) and v[v.len - 1].bulge == 0) {
        v = v[0 .. v.len - 1];
        loop = true;
    }
    if (loop) {
        // A closed polyline made of one repeated vertex has no edge.
        for (v) |vertex| {
            if (!std.mem.eql(f64, &vertex.p, &v[0].p)) break;
        } else return;
        if (recognize.disk(v)) |disk| return self.circle(disk.center, disk.radius, pen);
        if (recognize.boxOutline(v)) |box| return self.push(.{ .box = box }, pen);
        if (pen.dash.len == 0) {
            if (recognize.ellipse(v)) |oval| return self.push(.{ .ellipse = oval }, pen);
        }
    } else if (v.len == 2 and v[0].bulge == 0) {
        return self.line(v[0].p, v[1].p, pen);
    }
    try self.push(.{ .poly = .{ .vertices = v, .closed = loop } }, pen);
}

// CAD breaks straight edges at junctions. Combine touching solid strokes
// after recognising intact frames so neighbouring boxes keep their edges.
fn joinLines(ops: []Op) bool {
    var changed = false;
    for (ops, 0..) |*one, i| {
        if (one.shape != .line or one.pen.dash.len != 0) continue;
        const ends = &one.shape.line;
        extending: while (true) {
            for (ops[i + 1 ..]) |*next| {
                if (next.shape != .line or !one.sameInk(next.*)) continue;
                for (0..2) |k| {
                    const q = otherEnd(next.shape.line, ends[k]) orelse continue;
                    if (!recognize.between(ends[1 - k], ends[k], q)) continue;
                    ends[k] = q;
                    next.shape = .skipped;
                    changed = true;
                    continue :extending;
                }
            }
            break;
        }
    }
    return changed;
}

fn cleanHead(ops: []Op, head: *Op) !void {
    const h = head.shape.head;
    for (ops) |*op| switch (op.shape) {
        .arc => |curve| {
            if (head.shape != .head) continue;
            const shaft = try h.arcShaft(curve) orelse continue;
            op.shape = .{ .part = .{
                .at = shaft.center,
                .angle = shaft.start,
                .body = .{ .arc_arrow = .{
                    .radius = shaft.radius,
                    .sweep = shaft.sweep,
                    .length = recognize.distance(h.tip, h.base()),
                    .width = recognize.distance(h.a, h.b),
                } },
            } };
            head.shape = .skipped;
        },
        .line => |*ends| {
            if (h.edge(ends[0], ends[1])) {
                op.shape = .skipped;
            } else {
                h.shaft(&ends[0], ends[1]);
                h.shaft(&ends[1], ends[0]);
            }
        },
        .poly => |p| {
            const v = p.vertices;
            if (!p.closed or v.len != 3) continue;
            for (v, 0..) |u, i| {
                if (u.bulge != 0 or !h.edge(u.p, v[(i + 1) % 3].p)) break;
            } else op.shape = .skipped;
        },
        else => {},
    };
}

// An unbroken four-edge cycle of one pen can use a single closed join.
// Match by endpoints, independent of DXF order or line direction.
fn rectangles(ops: []Op) void {
    for (ops, 0..) |*one, i| {
        if (one.shape != .line or one.pen.dash.len != 0) continue;
        const a = one.shape.line[0];
        const b = one.shape.line[1];
        if (recognize.same(a, b)) continue;
        outer: for (ops[i + 1 ..]) |*two| {
            if (two.shape != .line or !one.sameInk(two.*)) continue;
            const c = otherEnd(two.shape.line, b) orelse continue;
            if (recognize.same(b, c)) continue;
            const d = Point{ a[0] + (c[0] - b[0]), a[1] + (c[1] - b[1]) };
            const box = recognize.rectangle(.{ a, b, c, d }) orelse continue;
            var third: ?*Op = null;
            var fourth: ?*Op = null;
            for (ops[i + 1 ..]) |*candidate| {
                if (candidate == two or candidate.shape != .line or !one.sameInk(candidate.*)) continue;
                if (otherEnd(candidate.shape.line, c)) |p| if (recognize.same(p, d)) {
                    third = candidate;
                };
                if (otherEnd(candidate.shape.line, a)) |p| if (recognize.same(p, d)) {
                    fourth = candidate;
                };
                if (third != null and fourth != null and third != fourth) {
                    one.shape = .{ .box = box };
                    two.shape = .skipped;
                    third.?.shape = .skipped;
                    fourth.?.shape = .skipped;
                    break :outer;
                }
            }
        }
    }
}
pub fn otherEnd(line_points: [2]Point, p: Point) ?Point {
    if (recognize.same(line_points[0], p)) return line_points[1];
    if (recognize.same(line_points[1], p)) return line_points[0];
    return null;
}

fn circles(ops: []Op) void {
    for (ops, 0..) |*one, i| {
        if (one.shape != .arc or one.pen.dash.len != 0) continue;
        const first = one.shape.arc;
        for (ops[i + 1 ..]) |*two| {
            if (two.shape != .arc or !one.sameInk(two.*)) continue;
            const second = two.shape.arc;
            if (!recognize.same(first.center, second.center) or !recognize.same(.{ first.radius, 0 }, .{ second.radius, 0 })) continue;
            if (!recognize.same(.{ first.sweep + second.sweep, 0 }, .{ 360, 0 })) continue;
            const gap = first.start + first.sweep - second.start;
            if (!recognize.same(.{ gap, 0 }, .{ @round(gap / 360) * 360, 0 })) continue;
            one.shape = .{ .circle = .{ .center = first.center, .radius = first.radius } };
            two.shape = .skipped;
            break;
        }
    }
}

fn place(self: *Art, out: *std.json.Stringify, at: Point, angle: f64, definition: anytype) !void {
    const data = try std.json.Stringify.valueAlloc(self.a, definition, .{});
    try out.write(.{ "use", try self.pool.intern(data), at, angle });
}

// Solid primitives have no pen to distort. A single unit mark serves every
// size, including heads whose source dimensions differ by a few ulps.
fn stamp(self: *Art, out: *std.json.Stringify, at: Point, angle: f64, size: Point, definition: anytype) !void {
    const data = try std.json.Stringify.valueAlloc(self.a, definition, .{});
    try out.write(.{ "use", try self.pool.intern(data), at, angle, size });
}

fn localVertices(self: *Art, vertices: []const Vertex) ![]Vertex {
    const local = try self.a.dupe(Vertex, vertices);
    for (local) |*point| point.p = recognize.delta(point.p, vertices[0].p);
    return local;
}

pub fn emit(self: *Art, out: *std.json.Stringify) !void {
    const ops = self.ops.items;
    lettering.recognizeTheta(ops);
    lettering.recognizePhase(ops);
    for (ops) |*op| if (op.shape == .head) {
        try cleanHead(ops, op);
    };
    parts.lightRays(ops);
    circles(ops);
    parts.windings(ops);
    rectangles(ops);
    if (joinLines(ops)) rectangles(ops);
    try parts.lines(self.a, ops);
    for (ops) |op| {
        const w = op.pen.width;
        const dash = op.pen.dash;
        switch (op.shape) {
            .skipped => {},
            .part => |part| switch (part.body) {
                inline else => |params, tag| try self.place(out, part.at, part.angle, .{ @tagName(tag), params, w, dash }),
            },
            .text => |v| try out.write(.{ "text", v.tag, v.body, v.at, v.height, v.x, v.y, v.angle, v.aspect }),
            .raw => |body| try out.write(.{ "use", try self.pool.intern(body), Point{ 0, 0 }, 0 }),
            .line => |p| try self.place(out, p[0], 0, .{ "line", recognize.delta(p[1], p[0]), w, dash }),
            .arc => |v| try self.place(out, v.center, v.start, .{ "arc", .{ v.radius, v.sweep }, w, dash }),
            .circle => |v| try self.place(out, v.center, 0, .{ "circle", v.radius, w, dash }),
            .ellipse => |v| try self.place(out, v.center, v.angle, .{ "ellipse", .{ v.major, v.minor }, w, dash }),
            .glyph => |v| try self.stamp(out, v.center, 0, v.size, .{@tagName(v.name)}),
            .box => |v| try self.place(out, v.at, v.angle, .{ "rectangle", .{ v.width, v.height }, w, dash }),
            .head => |v| try self.stamp(out, v.tip, recognize.degrees(recognize.delta(v.tip, v.base())), .{ recognize.distance(v.tip, v.base()), recognize.distance(v.a, v.b) }, .{"arrow"}),
            .face => |v| {
                if (recognize.disk(v.vertices)) |disk| {
                    try self.stamp(out, disk.center, 0, .{ disk.radius, disk.radius }, .{ "disk", Point{ 0, 0 }, 1 });
                } else if (recognize.boxOutline(v.vertices)) |box| {
                    try self.stamp(out, box.at, box.angle, .{ box.width, box.height }, .{ "box", Point{ 0, 0 }, 1, 1, 0 });
                } else {
                    try self.place(out, v.vertices[0].p, 0, .{ "solid", try self.localVertices(v.vertices) });
                }
            },
            .poly => |v| {
                const kind: Bytes = if (v.closed) "polygon" else "polyline";
                try self.place(out, v.vertices[0].p, 0, .{ kind, try self.localVertices(v.vertices), w, dash });
            },
        }
    }
}
