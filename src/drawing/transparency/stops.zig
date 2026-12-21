//! Merge monotone tables in their common coordinate. Each cursor names
//! the first unconsumed stop. The preceding open interval and both limits
//! at the next event are determined before projecting to output precision.
const std = @import("std");
const Mapping = @import("axis.zig").Mapping;
const Q = @import("../algebra.zig").Rational;
const style = @import("../style.zig");
const Color = style.Color;
const Allocator = std.mem.Allocator;

const Stop = struct {
    m: *const Mapping,
    i: usize,

    fn key(s: Stop, a: Allocator, squared: bool) !Q {
        const x = try s.m.coordinate(a, s.i);
        return if (squared and !s.m.irrational) x.square() else x;
    }

    fn order(x: Stop, y: Stop, a: Allocator) (Allocator.Error || error{NonFinite})!std.math.Order {
        if (x.m == y.m) {
            if (x.i == y.i) return .eq;
            if (x.m.exact) |p| return if (p[x.i].equal(p[y.i])) .eq else std.math.order(x.i, y.i);
        }
        if (x.m.exact == null and y.m.exact == null)
            return std.math.order(x.m.scale.position(x.i), y.m.scale.position(y.i));
        // Projected ramp stops lie in [0,1]. An endpoint comparison
        // needs only a zero/one test, also for squared distances.
        if (x.m.exact == null) return (try y.order(x, a)).invert();
        if (y.m.exact == null) {
            const offset = y.m.scale.position(y.i);
            const q = x.m.exact.?[x.i];
            if (offset == 0) return if (q.zero()) .eq else .gt;
            if (offset == 1) return if (q.one()) .eq else .lt;
        }
        const squared = x.m.irrational or y.m.irrational;
        const lhs = try x.key(a, squared);
        const rhs = try y.key(a, squared);
        if (lhs.equal(rhs)) return .eq;
        return if (try lhs.less(rhs)) .lt else .gt;
    }

    fn output(s: Stop) f64 {
        const p = s.m.exact orelse return s.m.scale.position(s.i);
        return if (s.m.irrational) @floatCast(@sqrt(p[s.i].wide())) else p[s.i].float();
    }

    fn fraction(s: Stop, a: Allocator, m: *const Mapping, span: [2]usize) !f64 {
        if (m.exact == null and m.scale.position(span[0]) == 0 and m.scale.position(span[1]) == 1) return s.output();
        if (s.m.exact == null and m.exact == null)
            return style.Gradient.Coordinate.fraction(s.output(), m.scale.position(span[0]), m.scale.position(span[1]));
        const squared = s.m.irrational or m.irrational;
        const x = try s.key(a, squared);
        const lo = try (Stop{ .m = m, .i = span[0] }).key(a, squared);
        const hi = try (Stop{ .m = m, .i = span[1] }).key(a, squared);
        const ratio = try (try x.sub(lo)).div(try hi.sub(lo));
        if (!squared) return ratio.float();
        // Rationalize differences of roots to avoid subtracting near equals.
        const start = @sqrt(lo.wide());
        return @floatCast(ratio.wide() * ((@sqrt(hi.wide()) + start) / (@sqrt(x.wide()) + start)));
    }
};

pub const Sweep = struct {
    maps: []const Mapping,
    next_index: []usize,
    spans: [][2]usize,
    before: []Color,
    after: []Color,

    pub fn init(a: Allocator, maps: []const Mapping) !Sweep {
        const indices = try a.alloc(usize, maps.len);
        @memset(indices, 0);
        return .{
            .maps = maps,
            .next_index = indices,
            .spans = try a.alloc([2]usize, maps.len),
            .before = try a.alloc(Color, maps.len),
            .after = try a.alloc(Color, maps.len),
        };
    }

    pub fn fixedOpacity(self: Sweep) bool {
        for (self.maps, self.spans) |m, span| {
            if (m.scale.colors[span[0]].a != m.scale.colors[span[1]].a) return false;
        }
        return true;
    }

    pub fn next(self: Sweep, a: Allocator) !?f64 {
        var first: ?Stop = null;
        for (self.maps, self.next_index) |*m, i| {
            if (i == m.scale.colors.len) continue;
            const candidate: Stop = .{ .m = m, .i = i };
            if (first == null or try candidate.order(first.?, a) == .lt) first = candidate;
        }
        const stop = first orelse return null;
        for (self.maps, self.next_index, self.spans, self.before, self.after) |*m, *cursor, *span, *left, *right| {
            const colors = m.scale.colors;
            const i = cursor.*;
            span.* = .{ i -| 1, @min(i, colors.len - 1) };
            while (cursor.* < colors.len and try stop.order(.{ .m = m, .i = cursor.* }, a) == .eq) cursor.* += 1;
            if (cursor.* != i) {
                left.* = colors[i];
                right.* = colors[cursor.* - 1];
            } else {
                const c = colors[span[0]];
                left.* = if (span[0] == span[1] or std.meta.eql(c, colors[span[1]])) c else c.lerp(colors[span[1]], try stop.fraction(a, m, span.*));
                right.* = left.*;
            }
        }
        return stop.output();
    }
};
