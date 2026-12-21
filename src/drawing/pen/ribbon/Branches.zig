//! Single-valued pieces of a ruled projection, grouped by original patch.
//! Body domains are clipped by the sign of J(t,u), never by a chord
//! through the critical curve. The ink and both halos share this index.
//! No measured chords, height nodes or temporary rationals are retained.
const std = @import("std");
const g = @import("../../geometry.zig");
const algebra = @import("../../algebra.zig");
const Path = @import("../../path/Path.zig");
const Ribbon = @import("../Ribbon.zig");
const range = @import("range.zig");
const vertices = @import("vertices.zig");
const Cut = vertices.Cut;
const B = algebra.Bounds;
const Allocator = std.mem.Allocator;
const Branches = @This();

allocator: Allocator,
offsets: []u32,
items: std.ArrayList(Branch) = .empty,
/// The root domain belongs to the input material. Tightening a local
/// branch must not move the global subdivision grid.
bounds: ?g.BBox = null,

fn include(self: *Branches, xy: g.BBox) void {
    self.bounds = if (self.bounds) |prev| prev.unite(xy) else xy;
}

/// On a regular open branch J has the indicated strict sign. Both
/// closures include their common critical edge. An unresolved interval
/// carries all preimages and makes no claim about their number.
pub const Orientation = enum { positive, negative, unresolved };
pub const Edge = enum { regular, fold, collapse };

pub const Branch = struct {
    begin: Cut,
    end: Cut,
    u: B,
    xy: g.BBox,
    orientation: Orientation,
    edge: Edge = .regular,

    /// These outer bounds may overlap at a shared isolating interval.
    /// Neither the time nor the lateral box alone defines membership.
    pub fn time(self: *const Branch) B {
        return .{ .low = self.begin.t.low, .high = self.end.t.high };
    }
};

pub fn forPatch(self: *const Branches, i: usize) []const Branch {
    return self.items.items[self.offsets[i]..self.offsets[i + 1]];
}

pub fn deinit(self: *Branches) void {
    self.items.deinit(self.allocator);
    self.allocator.free(self.offsets);
    self.* = undefined;
}

pub fn init(a: Allocator, ribbon: *const Ribbon, max_depth: usize, max_branches: usize, remaining: *usize) !Branches {
    const n = ribbon.patches.len;
    const limit = @min(remaining.*, max_branches, std.math.maxInt(u32));
    if (n > limit or n == std.math.maxInt(usize) or max_depth > 64) return error.GeometryWorkLimit;
    var result: Branches = .{ .allocator = a, .offsets = try a.alloc(u32, n + 1) };
    errdefer result.deinit();
    try result.items.ensureTotalCapacityPrecise(a, n);
    var builder: Builder = .{ .out = &result, .remaining = remaining, .max_depth = max_depth, .limit = limit };
    result.offsets[0] = 0;
    for (ribbon.patches, 0..) |p, i| {
        const extent = p.width(ribbon).outer;
        if (p.chord(ribbon)) |d| {
            const u = B{ .low = -extent, .high = extent };
            const f = range.directed(ribbon.layout.measures[p.path].curve(p.index), p.t, d);
            const xy = (try f.projection(u)).xy;
            result.include(xy);
            try builder.emit(xy, .at(p.t.low), .at(p.t.high), u, if (f.speed.low > 0) .positive else if (f.speed.high < 0) .negative else .unresolved, .regular);
        } else if (p.kind == .body) {
            // A dash run can revisit one command across intervening caps.
            // Retain only its five possible vertices, until the next curve.
            if (builder.path != p.path or builder.index != p.index) {
                builder.path = p.path;
                builder.index = p.index;
                builder.roots = null;
            }
            builder.curve = ribbon.layout.measures[p.path].curve(p.index);
            builder.extent = extent;
            try builder.body(p.t, 0);
        } else {
            const f = ribbon.fans[p.index];
            const metric = &ribbon.layout.measures[p.path];
            const u: B = .{ .low = 0, .high = extent };
            const projection = try range.fan(f, p.fanRadius(ribbon), try f.center(metric, p.contour), p.t, u);
            result.include(projection.xy);
            const reversed = if (f.sweep == 0) g.crossSign(f.offset, f.from, f.offset, f.to) == .gt else f.sweep > 0;
            // The builder excludes collinear triangles and emits sectors
            // of at most a half turn. Only u = 0 is many-to-one.
            try builder.append(.{
                .begin = .at(p.t.low),
                .end = .at(p.t.high),
                .u = u,
                .xy = projection.xy,
                .orientation = if (reversed) .negative else .positive,
                .edge = .collapse,
            });
        }
        result.offsets[i + 1] = @intCast(result.items.items.len);
    }
    return result;
}

const Builder = struct {
    out: *Branches,
    remaining: *usize,
    max_depth: usize,
    limit: usize,
    curve: Path.Curve = undefined,
    extent: f64 = undefined,
    path: u32 = 0,
    index: u32 = 0,
    roots: ?vertices.List = null,

    fn append(b: *Builder, branch: Branch) !void {
        const list = &b.out.items;
        if (list.items.len == b.limit or !algebra.takeWork(b.remaining, 1)) return error.GeometryWorkLimit;
        if (list.items.len == list.capacity) {
            try list.ensureTotalCapacityPrecise(b.out.allocator, @min(b.limit, list.capacity +| list.capacity / 2 +| 1));
        }
        list.appendAssumeCapacity(branch);
    }

    fn emit(b: *Builder, xy: g.BBox, begin: Cut, end: Cut, u: B, orientation: Orientation, edge: Edge) !void {
        try b.append(.{ .begin = begin, .end = end, .u = u, .orientation = orientation, .edge = edge, .xy = xy });
    }

    /// With pairwise acute tangents a fixed offset has displacement
    /// ∫ J(t,u) T(t) dt. If J keeps a strict sign, its dot product with
    /// either endpoint tangent cannot vanish. At a double preimage it
    /// would have to vanish, since the other offset differs by a normal.
    /// When rho = speed/turn is monotone, choose the endpoint offset
    /// satisfying the more restrictive bound on the given side of rho.
    /// It keeps that sign throughout, proving injectivity on EACH side.
    fn body(b: *Builder, t: B, depth: usize) !void {
        var f = range.frame(b.curve, t);
        const u: B = .{ .low = -b.extent, .high = b.extent };
        const full = try f.projection(u);
        if (depth == 0) b.out.include(full.xy);
        const lo = Cut.at(t.low);
        const hi = Cut.at(t.high);
        if (b.curve == .arc) {
            const arc = b.curve.arc;
            if (arc.radius()) |r| {
                if (r > b.extent) return b.emit(full.xy, lo, hi, u, .positive, .regular);
                // A circular span covers at most one quadrant. Its
                // critical set is an entire ruling family at the center.
                return b.split(f, lo, hi, B.point(if (arc.circleCCW()) r else -r), .collapse);
            }
        }
        if (f.speed.low > 0 and f.speed.finite() and f.ray.dot(f.ray).low > 0) {
            if (full.jacobian) |j| {
                var lower = j.low;
                if (j.low <= 0 and b.curve == .cubic and f.turn.?.contains(0)) {
                    f.refineTurn(b.curve.cubic, t);
                    lower = f.jacobian(u).?.low;
                }
                if (lower > 0) return b.emit(full.xy, lo, hi, u, .positive, .regular);
                if (f.signedRadius()) |rho| return b.turning(f, t, rho);
            }
        }
        const mid = (t.low + t.high) * 0.5;
        if (depth >= b.max_depth or !(mid > t.low and mid < t.high) or b.curve == .line)
            return b.emit(full.xy, lo, hi, u, .unresolved, .regular);
        if (!algebra.takeWork(b.remaining, 1)) return error.GeometryWorkLimit;
        try b.body(.{ .low = t.low, .high = mid }, depth + 1);
        try b.body(.{ .low = mid, .high = t.high }, depth + 1);
    }

    fn turning(b: *Builder, f: range.Frame, t: B, bound: B) !void {
        if (b.roots == null) {
            switch (b.curve) {
                .line => unreachable,
                .cubic => |c| b.roots = try vertices.cubic(b.out.allocator, c, b.remaining),
                .arc => |a| b.roots = try vertices.ellipse(a, b.remaining),
            }
        }
        const roots = &b.roots.?;
        var begin = Cut.at(t.low);
        var end = Cut.at(t.high);
        var first = range.frame(b.curve, begin.t).signedRadius() orelse bound;
        for (roots.cuts[0..roots.count]) |root| {
            if (root.t.high < t.low or root.t.low > t.high) continue;
            if (root.t.high == t.low and root.t.low != t.low) continue;
            if (root.t.low == t.high and root.t.high != t.high) continue;
            // Clamp the actual cut to the slab. A root enclosure may
            // straddle an artificial boundary. In that case one of
            // the adjacent open pieces can be empty, never omitted.
            var cut = root;
            cut.clipped = root.t.low < t.low or root.t.high > t.high;
            cut.t.low = @max(t.low, cut.t.low);
            cut.t.high = @min(t.high, cut.t.high);
            if (cut.t.low == t.high) {
                end = cut;
                break;
            }
            if (cut.t.high > t.low) {
                const span = range.frame(b.curve, .{ .low = begin.t.low, .high = cut.t.high });
                const next = range.frame(b.curve, cut.t).signedRadius() orelse bound;
                try b.split(span, begin, cut, first.hull(next), .fold);
                first = next;
            }
            begin = cut;
        }
        const last = if (begin.t.low == t.low) f else range.frame(b.curve, .{ .low = begin.t.low, .high = t.high });
        // Monotonicity makes the endpoint enclosures sufficient. A
        // loose speed/turn quotient on the slab can invent a second
        // sheet even when the critical edge misses the entire stroke.
        const final = range.frame(b.curve, end.t).signedRadius() orelse bound;
        try b.split(last, begin, end, first.hull(final), .fold);
    }

    fn split(b: *Builder, f: range.Frame, lo: Cut, hi: Cut, rho: B, edge: Edge) !void {
        const e = b.extent;
        var positive: B = .{ .low = -e, .high = e };
        var negative = positive;
        if (rho.low > 0) {
            positive.high = @min(e, rho.high);
            negative.low = rho.low;
        } else {
            positive.low = @max(-e, rho.low);
            negative.high = rho.high;
        }
        const touched = negative.low <= negative.high;
        try b.emit((try f.projection(positive)).xy, lo, hi, positive, .positive, if (touched) edge else .regular);
        if (negative.low < negative.high) try b.emit((try f.projection(negative)).xy, lo, hi, negative, .negative, edge);
    }
};
