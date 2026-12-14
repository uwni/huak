//! One drawable interval with its actual start, including an implicit
//! closing line. Parameter time belongs to the native primitive.
const g = @import("../geometry.zig");
const Point = g.Point;
const Path = @import("Path.zig");

pub const Curve = union(enum) {
    line: [2]Point,
    cubic: g.Cubic,
    arc: Path.Arc,

    /// Random access to one drawable command, including implicit closing
    /// lines. Only the command and contour origin indices need to persist.
    pub const Ref = struct {
        index: u32,
        origin: u32,

        pub fn resolve(self: Ref, segments: Path.View) Curve {
            const i = self.index;
            if (segments.tag(i) == .close)
                return .{ .line = .{ segments.endPoint(i - 1).?, segments.payload(self.origin, .move) } };
            return explicitAt(segments, i).?;
        }
    };

    pub fn fromSegment(segment: Path.Segment, current: Point, origin: Point) Curve {
        return switch (segment) {
            .line => |p| .{ .line = .{ current, p } },
            .close => .{ .line = .{ current, origin } },
            .cubic => |c| .{ .cubic = .{ .p0 = current, .p1 = c.c1, .p2 = c.c2, .p3 = c.end } },
            .arc => |a| .{ .arc = a },
            .move => unreachable,
        };
    }

    /// Random access by command index. Unlike a time lookup, this only
    /// accepts explicit edges and needs no scan for the contour origin.
    pub fn explicitAt(segments: Path.View, index: usize) ?Curve {
        if (index == 0 or index >= segments.len) return null;
        const segment = segments.get(index);
        if (segment == .move or segment == .close) return null;
        const p = segments.endPoint(index - 1) orelse return null;
        return fromSegment(segment, p, .zero);
    }

    pub fn start(self: Curve) Point {
        return switch (self) {
            .line => |l| l[0],
            .cubic => |c| c.p0,
            .arc => |a| a.start,
        };
    }

    pub fn end(self: Curve) Point {
        return switch (self) {
            .line => |l| l[1],
            .cubic => |c| c.p3,
            .arc => |a| a.end,
        };
    }

    pub fn at(self: Curve, t: f64) Point {
        return switch (self) {
            .line => |l| l[0].lerp(l[1], t),
            .cubic => |c| c.at(t),
            .arc => |a| a.at(t),
        };
    }

    pub fn derivative(self: Curve, t: f64) Point {
        return switch (self) {
            .line => |l| l[1].sub(l[0]),
            .cubic => |c| c.derivative(t),
            .arc => |a| a.derivative(t),
        };
    }

    pub fn isFinite(self: Curve) bool {
        return switch (self) {
            .line => |l| l[0].isFinite() and l[1].isFinite(),
            .cubic => |c| c.isFinite(),
            .arc => |a| a.isFinite(),
        };
    }

    pub fn validate(self: Curve, current: Point) error{ InvalidPath, NonFinite }!void {
        if (!self.isFinite()) return error.NonFinite;
        if (self != .arc) return;
        const a = self.arc;
        if (!a.start.eql(current) or @abs(a.sweep) > Path.Arc.quarter or a.circle_radius < 0) return error.InvalidPath;
        if (a.sweep == 0 and !a.start.eql(a.end)) return error.InvalidPath;
    }

    /// One polynomial span for consumers that explicitly need four controls.
    /// Its interior parameter is not the angle of the source arc.
    pub fn toCubic(self: Curve) g.Cubic {
        return switch (self) {
            .line => |l| .line(l[0], l[1]),
            .cubic => |c| c,
            .arc => |a| a.cubic(),
        };
    }

    pub fn cubicPiece(self: Curve, index: usize, count: usize) g.Cubic {
        if (self == .arc) return self.arc.cubicPiece(index, count);
        const n: f64 = @floatFromInt(count);
        return self.subsegment(@as(f64, @floatFromInt(index)) / n, @as(f64, @floatFromInt(index + 1)) / n).toCubic();
    }

    /// Restrict to a valid interval of segment time. Store event endpoints
    /// independently of how the interval was split to keep neighbours welded.
    pub fn subsegment(self: Curve, lo: f64, hi: f64) Curve {
        if (lo == 0 and hi == 1) return self;
        if (self == .arc) return .{ .arc = self.arc.subsegment(lo, hi) };
        if (self == .line) return .{ .line = .{ self.at(lo), self.at(hi) } };
        const c = self.cubic;
        var cut = if (hi < lo) (c.trimmed(hi, lo) catch unreachable).reversed() else c.trimmed(lo, hi) catch unreachable;
        cut.p0 = c.at(lo);
        cut.p3 = c.at(hi);
        return .{ .cubic = cut };
    }
};

pub const Position = struct {
    curve: Curve,
    t: f64 = 0,

    pub fn at(self: Position, t: f64) Point {
        return self.curve.at(t);
    }

    pub fn derivative(self: Position, t: f64) Point {
        return self.curve.derivative(t);
    }
};
