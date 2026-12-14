//! Recover repeated assemblies by their defining points, independent of
//! the DWG name, insertion angle, line direction and record order.
//! Consume only complete matches with identical solid strokes. Leads,
//! terminals, taps and annotations belong to the containing symbol.
const std = @import("std");
const Art = @import("Art.zig");
const Op = Art.Op;
const Point = @import("dxf.zig").Point;
const geo = @import("recognize.zig");
const sub = geo.delta;
const mid = geo.midpoint;
const same = geo.same;
const angle = geo.degrees;
const zero = Point{ 0, 0 };

pub const Part = struct {
    at: Point,
    angle: f64,
    body: union(enum) {
        winding: struct { chord: f64, turns: usize },
        light_rays: struct { length: f64 },
        arc_arrow: struct { radius: f64, sweep: f64, length: f64, width: f64 },
        diode: struct { width: f64, height: f64 },
        zigzag: struct { width: f64, height: f64, bends: usize, first_up: bool },
        plates: struct { gap: f64, height: f64, second: f64 },
        ground: struct { step: f64, count: usize },
        cross: struct { size: f64 },
    },
};

fn add(a: Point, b: Point) Point {
    return .{ a[0] + b[0], a[1] + b[1] };
}
fn mul(v: Point, k: f64) Point {
    return .{ v[0] * k, v[1] * k };
}
fn left(v: Point) Point {
    return .{ -v[1], v[0] };
}
fn norm(v: Point) f64 {
    return geo.distance(zero, v);
}
fn aligned(v: Point, axis: Point) bool {
    if (same(v, zero) or same(axis, zero)) return false;
    const d = norm(axis);
    return same(mul(axis, (v[0] * axis[0] + v[1] * axis[1]) / (d * d)), v);
}

pub fn windings(ops: []Op) void {
    for (ops, 0..) |*first, i| {
        if (first.shape != .arc or first.pen.dash.len != 0) continue;
        const arc = first.shape.arc;
        if (arc.sweep != 180 or arc.radius <= 0) continue;
        const theta = std.math.degreesToRadians(arc.start);
        const step = mul(.{ @cos(theta), @sin(theta) }, 2 * arc.radius);
        if (same(step, zero)) continue;
        var ends = [2]Point{ arc.center, arc.center };
        var turns: usize = 1;
        for (&ends, [_]f64{ -1, 1 }) |*end, sign| {
            while (true) {
                const expected = add(end.*, mul(step, sign));
                for (ops[i + 1 ..]) |*op| {
                    if (op.shape != .arc or !first.sameInk(op.*)) continue;
                    const next = op.shape.arc;
                    if (next.sweep != 180 or !same(next.center, expected)) continue;
                    const t = std.math.degreesToRadians(next.start);
                    if (!same(mul(.{ @cos(t), @sin(t) }, 2 * next.radius), step)) continue;
                    end.* = expected;
                    turns += 1;
                    op.shape = .skipped;
                    break;
                } else break;
            }
        }
        if (turns > 1) first.shape = .{ .part = .{ .at = mid(ends[0], ends[1]), .angle = arc.start, .body = .{ .winding = .{ .chord = 2 * arc.radius, .turns = turns } } } };
    }
}

const Line = struct {
    op: *Op,
    a: Point,
    b: Point,

    fn get(op: *Op, pen: *Op) ?Line {
        if (op.shape != .line or !pen.sameInk(op.*)) return null;
        const a, const b = op.shape.line;
        if (same(a, b)) return null;
        return .{ .op = op, .a = a, .b = b };
    }
    fn other(self: Line, at: Point) ?Point {
        return Art.otherEnd(.{ self.a, self.b }, at);
    }
    fn center(self: Line) Point {
        return mid(self.a, self.b);
    }
    fn vector(self: Line) Point {
        return sub(self.b, self.a);
    }
    fn length(self: Line) f64 {
        return norm(self.vector());
    }
    fn lead(self: Line, ops: []Op, outward: Point) bool {
        for (ops) |*op| {
            const candidate = get(op, self.op) orelse continue;
            const d = sub(candidate.other(self.center()) orelse continue, self.center());
            if (aligned(d, outward) and d[0] * outward[0] + d[1] * outward[1] > 0) return true;
        }
        return false;
    }
};

// AutoCAD's radiation mark is a pair of congruent arrows. The vector
// from head base to tip also gives the shaft vector. Its quarter turn
// separates the axes. Test actual corners and shaft endpoints, so two
// unrelated parallel arrows are never paired on direction alone.
const Ray = struct {
    base: Point,
    axis: Point,
    shaft: *Op,

    fn match(op: *Op, ops: []Op) ?Ray {
        if (op.shape != .head) return null;
        const h = op.shape.head;
        const base = h.base();
        const axis = sub(h.tip, base);
        const wing = mul(left(axis), 1.0 / 3.0);
        if (!same(h.a, add(base, wing)) and !same(h.a, sub(base, wing))) return null;
        for (ops) |*candidate| {
            const line = Line.get(candidate, candidate) orelse continue;
            const tail = line.other(base) orelse continue;
            if (same(tail, sub(base, axis))) return .{ .base = base, .axis = axis, .shaft = candidate };
        }
        return null;
    }
};

pub fn lightRays(ops: []Op) void {
    for (ops, 0..) |*one, i| {
        const a = Ray.match(one, ops) orelse continue;
        const pitch = left(a.axis);
        for (ops[i + 1 ..]) |*two| {
            const b = Ray.match(two, ops) orelse continue;
            if (!same(a.axis, b.axis) or !a.shaft.sameInk(b.shaft.*)) continue;
            if (!same(b.base, add(a.base, pitch)) and !same(b.base, sub(a.base, pitch))) continue;
            one.pen = a.shaft.pen;
            one.shape = .{ .part = .{
                .at = mid(a.base, b.base),
                .angle = angle(a.axis),
                .body = .{ .light_rays = .{ .length = 2 * norm(a.axis) } },
            } };
            two.shape = .skipped;
            a.shaft.shape = .skipped;
            b.shaft.shape = .skipped;
            break;
        }
    }
}

// A diode is a closed triangle with the apex at the cathode midpoint.
// Two plates instead require separate outward leads at both midpoints.
fn pair(a: Line, b: Line, ops: []Op) bool {
    const axis = sub(b.center(), a.center());
    if (!aligned(axis, left(a.vector())) or !aligned(axis, left(b.vector()))) return false;
    const pos = mid(a.center(), b.center());
    const d = norm(axis);
    if (same(a.vector(), b.vector()) or same(a.vector(), mul(b.vector(), -1))) {
        if (a.op.findLine(ops, a.a, b.center())) |one| {
            if (a.op.findLine(ops, a.b, b.center())) |two| {
                a.op.shape = .{ .part = .{ .at = pos, .angle = angle(axis), .body = .{ .diode = .{ .width = d, .height = a.length() } } } };
                b.op.shape = .skipped;
                one.shape = .skipped;
                two.shape = .skipped;
                return true;
            }
        }
    }
    if (!a.lead(ops, mul(axis, -1)) or !b.lead(ops, axis)) return false;
    a.op.shape = .{ .part = .{ .at = pos, .angle = angle(axis), .body = .{ .plates = .{ .gap = d, .height = a.length(), .second = b.length() } } } };
    b.op.shape = .skipped;
    return true;
}

fn ground(a: Line, ops: []Op) bool {
    // Three centred bars whose half-lengths are three, two and one steps.
    const step = mul(a.vector(), 1.0 / 6.0);
    for ([_]f64{ 1, -1 }) |sign| {
        const x = mul(step, sign);
        const y = left(x);
        const pos = a.center();
        if (!a.lead(ops, y)) continue;
        const q = sub(pos, y);
        const r = sub(q, y);
        const second = a.op.findLine(ops, sub(q, mul(x, 2)), add(q, mul(x, 2))) orelse continue;
        const third = a.op.findLine(ops, sub(r, x), add(r, x)) orelse continue;
        a.op.shape = .{ .part = .{ .at = pos, .angle = angle(x), .body = .{ .ground = .{ .step = norm(step), .count = 3 } } } };
        second.shape = .skipped;
        third.shape = .skipped;
        return true;
    }
    return false;
}

fn zigzag(a: Line, ops: []Op, chain: []*Op) bool {
    for ([_]Point{ a.a, a.b }) |start| {
        const first = a.other(start).?;
        for (ops) |*op| {
            if (op == a.op) continue;
            const b = Line.get(op, a.op) orelse continue;
            const second = b.other(first) orelse continue;
            const half = mul(sub(second, first), 0.5);
            const step = add(sub(first, start), half);
            const height = sub(sub(first, start), half);
            if (!aligned(left(step), height)) continue;
            const first_up = step[0] * height[1] > step[1] * height[0];
            chain[0] = op;
            var bends: usize = 2;
            var p = second;
            var rise = height;
            while (bends <= chain.len) : (bends += 1) {
                const delta = add(step, rise);
                const end = add(p, mul(delta, 0.5));
                // Require both alternating full legs. A single middle leg
                // is also the common dogleg wire between transformer taps.
                if (bends >= 3) if (a.op.findLine(ops, p, end)) |last| {
                    a.op.shape = .{ .part = .{ .at = mid(start, end), .angle = angle(step), .body = .{ .zigzag = .{ .width = geo.distance(start, end), .height = norm(height), .bends = bends, .first_up = first_up } } } };
                    last.shape = .skipped;
                    for (chain[0 .. bends - 1]) |used| used.shape = .skipped;
                    return true;
                };
                const next = add(p, delta);
                chain[bends - 1] = a.op.findLine(ops, p, next) orelse break;
                p = next;
                rise = mul(rise, -1);
            }
        }
    }
    return false;
}

pub fn lines(allocator: std.mem.Allocator, ops: []Op) !void {
    const chain = try allocator.alloc(*Op, ops.len);
    for (ops) |*op| {
        const a = Line.get(op, op) orelse continue;
        if (ground(a, ops) or zigzag(a, ops, chain)) continue;
        for (ops) |*other| {
            if (op == other) continue;
            const b = Line.get(other, op) orelse continue;
            if (pair(a, b, ops)) break;
            if (!same(a.center(), b.center())) continue;
            const v = left(a.vector());
            if (!same(v, b.vector()) and !same(v, mul(b.vector(), -1))) continue;
            op.shape = .{ .part = .{ .at = a.center(), .angle = angle(a.vector()), .body = .{ .cross = .{ .size = a.length() } } } };
            other.shape = .skipped;
            break;
        }
    }
}
