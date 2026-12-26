//! Borrowed color tables for ramps, scalar fields and path coordinates.
//! Validate when accepting a table. Lookups allocate nothing and use the
//! selected color space only for interpolation between adjacent stops.
const std = @import("std");
const style = @import("../style.zig");
const Coordinate = @import("Coordinate.zig");
const Point = @import("../geometry.zig").Point;
const Color = style.Color;

/// Empty positions space the colors uniformly over [0, 1]. Otherwise the
/// positions are finite, nondecreasing values in the coordinate's units.
pub const Scale = struct {
    colors: []const Color,
    positions: []const f64 = &.{},

    /// Consecutive, distinct stops. A solved branch owns its pair, including
    /// the one-sided colors at jumps. The solver can then discard the table.
    pub const Pair = struct {
        colors: [2]Color,
        positions: [2]f64,

        pub fn from(scale: Scale, i: usize) Pair {
            return .{
                .colors = scale.colors[i..][0..2].*,
                .positions = .{ scale.position(i), scale.position(i + 1) },
            };
        }

        pub fn sample(self: *const Pair, at: Coordinate, space: Color.Space) Color {
            if (at.value <= self.positions[0]) return self.colors[0];
            if (at.value >= self.positions[1]) return self.colors[1];
            const t = Coordinate.fraction(at.value, self.positions[0], self.positions[1]);
            return self.colors[0].mix(self.colors[1], t, space) catch unreachable;
        }
    };

    pub fn dupe(self: Scale, allocator: std.mem.Allocator) !Scale {
        const colors = try allocator.dupe(Color, self.colors);
        errdefer allocator.free(colors);
        return .{ .colors = colors, .positions = try allocator.dupe(f64, self.positions) };
    }

    /// Restrict an already linearized RGB table to a spatial ramp. A bound
    /// palette can extend beyond the unit interval or cover only part of it.
    /// Keep interior jumps and both limits at 1, and extend with endpoint colors.
    pub fn dupeUnit(self: Scale, allocator: std.mem.Allocator) !Scale {
        if (self.colors.len >= 2 and self.position(0) == 0 and self.position(self.colors.len - 1) == 1)
            return self.dupe(allocator);
        const begin = self.bound(0, true);
        const end = self.bound(1, true);
        const extend = end == 0 or self.position(end - 1) < 1;
        const n = 1 + (end - begin) + @as(usize, @intFromBool(extend));
        const colors = try allocator.alloc(Color, n);
        errdefer allocator.free(colors);
        const positions = try allocator.alloc(f64, n);
        colors[0] = self.sample(.{ .value = 0 }, .rgb);
        positions[0] = 0;
        @memcpy(colors[1..][0 .. end - begin], self.colors[begin..end]);
        for (begin..end, 1..) |i, j| positions[j] = self.position(i);
        if (extend) {
            colors[n - 1] = self.sample(.{ .value = 1 }, .rgb);
            positions[n - 1] = 1;
        }
        return .{ .colors = colors, .positions = positions };
    }

    pub fn free(self: Scale, allocator: std.mem.Allocator) void {
        allocator.free(self.colors);
        allocator.free(self.positions);
    }

    pub fn dataSize(self: Scale) usize {
        return self.colors.len * @sizeOf(Color) + self.positions.len * @sizeOf(f64);
    }

    pub fn hash(self: Scale, seed: u64) u64 {
        const bytes = std.hash.Wyhash.hash;
        return bytes(bytes(seed, style.bits(self.colors)), style.bits(self.positions));
    }

    pub fn eql(a: Scale, b: Scale) bool {
        return std.mem.eql(u8, style.bits(a.colors), style.bits(b.colors)) and
            std.mem.eql(u8, style.bits(a.positions), style.bits(b.positions));
    }

    pub fn validate(self: Scale) error{ InvalidStyle, InvalidColor }!void {
        return self.check(false);
    }

    fn check(self: Scale, comptime normalized: bool) error{ InvalidStyle, InvalidColor }!void {
        const minimum: usize = if (normalized) 2 else 1;
        if (self.colors.len < minimum) return error.InvalidStyle;
        for (self.colors) |color| if (!color.valid()) return error.InvalidColor;
        if (self.positions.len == 0) return;
        if (self.positions.len != self.colors.len) return error.InvalidStyle;
        const first = self.positions[0];
        const last = self.positions[self.positions.len - 1];
        if (normalized) {
            if (first != 0 or last != 1) return error.InvalidStyle;
        } else if (!std.math.isFinite(first) or !std.math.isFinite(last)) return error.InvalidStyle;
        for (self.positions[0 .. self.positions.len - 1], self.positions[1..]) |a, b| {
            if (!(a <= b)) return error.InvalidStyle;
        }
    }

    pub fn position(self: Scale, index: usize) f64 {
        if (self.positions.len != 0) return self.positions[index];
        return uniformPosition(index, self.colors.len - 1);
    }

    fn uniformPosition(index: usize, last: usize) f64 {
        if (last == 0) return 0;
        return @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(last));
    }

    /// Source endpoints of the span immediately after a merged stop.
    /// Interpolated endpoints could round to the same color on a short span.
    pub fn spanAfter(self: Scale, value: f64) [2]usize {
        return self.neighbors(self.bound(value, true));
    }

    fn neighbors(self: Scale, next: usize) [2]usize {
        return .{ next -| 1, @min(next, self.colors.len - 1) };
    }

    /// Hold the endpoint colors outside the table. At a repeated position
    /// choose the last color, so a step takes effect exactly at the stop.
    pub fn sample(self: Scale, coordinate: Coordinate, space: Color.Space) Color {
        if (self.positions.len != 0) return self.explicit(coordinate.value, space);
        const at = uniformInterval(self.colors.len, coordinate);
        if (at.fraction == 0) return self.colors[at.index];
        return self.mix(at.index, at.fraction, space);
    }

    /// A nonempty, evenly spaced palette can be sampled without materializing
    /// the colors. A zero fraction selects one stop, including the last one.
    pub fn uniformInterval(count: usize, coordinate: Coordinate) struct { index: usize, fraction: f64 = 0 } {
        const value = coordinate.value;
        const last = count - 1;
        if (value <= 0 or last == 0) return .{ .index = 0 };
        if (value >= 1) return .{ .index = last };
        const scaled = value * @as(f64, @floatFromInt(last));
        const i: usize = @intFromFloat(scaled);
        if (i == last) return .{ .index = last };
        // Multiplying a rounded i / last back by last may miss i by one ulp.
        const low = uniformPosition(i, last);
        const high = uniformPosition(i + 1, last);
        if (value <= low) return .{ .index = i };
        if (value >= high) return .{ .index = i + 1 };
        return .{ .index = i, .fraction = Coordinate.fraction(value, low, high) };
    }

    /// Distinct one-sided limits are needed when splitting or compositing
    /// a hard stop. Avoid the second search for ordinary, continuous colors.
    pub fn sides(self: Scale, coordinate: Coordinate, space: Color.Space) [2]Color {
        if (self.positions.len == 0) return @splat(self.sample(coordinate, space));
        const value = coordinate.value;
        const past = self.upperBound(value);
        if (past >= 2 and self.positions[past - 2] == value) {
            const first = self.lowerBound(value);
            return .{ self.colors[first], self.colors[past - 1] };
        }
        return @splat(self.between(past, value, space));
    }

    fn upperBound(self: Scale, value: f64) usize {
        return std.sort.partitionPoint(f64, self.positions, value, struct {
            fn notAbove(target: f64, level: f64) bool {
                return level <= target;
            }
        }.notAbove);
    }

    fn lowerBound(self: Scale, value: f64) usize {
        return std.sort.partitionPoint(f64, self.positions, value, struct {
            fn below(target: f64, level: f64) bool {
                return level < target;
            }
        }.below);
    }

    // Look up even implicit stops by their rounded positions, like sample.
    fn bound(self: Scale, value: f64, upper: bool) usize {
        if (self.positions.len != 0) return if (upper) self.upperBound(value) else self.lowerBound(value);
        var lo: usize = 0;
        var hi = self.colors.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const v = self.position(mid);
            if (v < value or (upper and v == value)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    pub const Sample = struct { color: Color, level: f64 };

    /// Resolve the color and fractional stop index together. A hard stop
    /// has two indices, so a scalar field can encode both one-sided limits.
    pub fn locate(self: Scale, coordinate: Coordinate, side: enum { left, right }, space: Color.Space) Sample {
        return self.located(coordinate, self.bound(coordinate.value, side == .right), space);
    }

    fn stop(self: Scale, i: usize) Sample {
        return .{ .color = self.colors[i], .level = @floatFromInt(i) };
    }

    fn located(self: Scale, coordinate: Coordinate, next: usize, space: Color.Space) Sample {
        if (next == 0) return self.stop(0);
        if (next == self.colors.len) return self.stop(next - 1);
        const u = Coordinate.fraction(coordinate.value, self.position(next - 1), self.position(next));
        return .{ .color = self.mix(next - 1, u, space), .level = @as(f64, @floatFromInt(next - 1)) + u };
    }

    pub const Interval = struct {
        start: Sample,
        end: Sample,
        /// Interior cut in scale units, null at the requested endpoint.
        cut: ?f64,
    };

    /// A cursor lies between stops. At a cut the arriving and departing
    /// indices can differ. Keeping indices lets proofs use the original
    /// colors even when both ends of a span have been clipped.
    pub const Cuts = struct {
        scale: Scale,
        cursor: usize,
        limit: usize,

        fn index(self: *const Cuts) usize {
            return if (self.cursor < self.limit) self.cursor else self.cursor - 1;
        }

        pub fn span(self: *const Cuts) [2]usize {
            return self.scale.neighbors(self.cursor);
        }

        pub fn next(self: *Cuts) ?[2]usize {
            if (self.cursor == self.limit) return null;
            const first = self.index();
            const level = self.scale.position(first);
            var last = first;
            while (true) {
                if (self.cursor < self.limit) self.cursor += 1 else self.cursor -= 1;
                if (self.cursor == self.limit or self.scale.position(self.index()) != level) break;
                last = self.index();
            }
            return .{ first, last };
        }
    };

    pub fn cuts(self: Scale, from: f64, to: f64) Cuts {
        return .{
            .scale = self,
            .cursor = self.bound(from, from <= to),
            .limit = self.bound(to, to <= from),
        };
    }

    pub const Intervals = struct {
        stops: Cuts,
        start: ?Sample,
        end: Sample,

        pub fn next(self: *Intervals) ?Interval {
            const start = self.start orelse return null;
            const cut = self.stops.next() orelse {
                self.start = null;
                return .{ .start = start, .end = self.end, .cut = null };
            };
            const scale = self.stops.scale;
            self.start = scale.stop(cut[1]);
            return .{ .start = start, .end = scale.stop(cut[0]), .cut = scale.position(cut[0]) };
        }
    };

    /// Continuous intervals in traversal order. Two endpoint searches,
    /// then one pass over the enclosed stops, including reversed scales.
    pub fn intervals(self: Scale, from: Coordinate, to: Coordinate, space: Color.Space) Intervals {
        const stops = self.cuts(from.value, to.value);
        return .{
            .stops = stops,
            .start = self.located(from, stops.cursor, space),
            .end = self.located(to, stops.limit, space),
        };
    }

    fn explicit(self: Scale, value: f64, space: Color.Space) Color {
        return self.between(self.upperBound(value), value, space);
    }

    fn between(self: Scale, next: usize, value: f64, space: Color.Space) Color {
        if (next == 0) return self.colors[0];
        if (next == self.positions.len) return self.colors[next - 1];
        return Pair.from(self, next - 1).sample(.{ .value = value }, space);
    }

    inline fn mix(self: Scale, i: usize, u: f64, space: Color.Space) Color {
        // Both lookups supply a finite fraction between validated neighbors.
        return self.colors[i].mix(self.colors[i + 1], u, space) catch unreachable;
    }
};

/// Colors at strictly increasing finite levels of a scalar field, linear
/// between levels. Values beyond the first or last level keep its color.
pub const Stops = struct {
    levels: []const f64,
    colors: []const Color,

    pub fn validate(self: Stops) error{ InvalidStyle, InvalidColor }!void {
        if (self.levels.len == 0 or self.levels.len != self.colors.len) return error.InvalidStyle;
        for (self.levels, self.colors, 0..) |level, color, index| {
            if (!std.math.isFinite(level)) return error.InvalidStyle;
            if (!color.valid()) return error.InvalidColor;
            if (index != 0 and !(self.levels[index - 1] < level)) return error.InvalidStyle;
        }
    }

    pub fn isOpaque(self: Stops) bool {
        return style.allOpaque(self.colors);
    }

    /// Whether they paint any color on a field with these
    /// coefficients, which a field on a patch stays within.
    pub fn paints(self: Stops, coefficients: []const f64) bool {
        const low = std.mem.min(f64, coefficients);
        const high = std.mem.max(f64, coefficients);
        if (self.at(low).a != 0 or self.at(high).a != 0) return true;
        for (self.levels, self.colors) |level, color| {
            if (level > low and level < high and color.a != 0) return true;
        }
        return false;
    }

    pub fn at(self: Stops, value: f64) Color {
        return self.sample(value, .rgb);
    }

    pub fn sample(self: Stops, value: f64, space: Color.Space) Color {
        // Fields always have explicit levels. Keep the direct lookup in
        // raster and mesh loops, with no check for uniform spacing.
        return self.scale().explicit(value, space);
    }

    pub fn scale(self: Stops) Scale {
        return .{ .colors = self.colors, .positions = self.levels };
    }
};

/// A linear or radial gradient has at least two colors. Explicit offsets
/// run from 0 to 1 in nondecreasing order.
pub const Ramp = struct {
    start: Point,
    end: Point,
    colors: []const Color,
    offsets: []const f64 = &.{},

    pub fn validate(self: Ramp) error{ InvalidStyle, InvalidColor }!void {
        if (!self.start.isFinite() or !self.end.isFinite() or self.start.eql(self.end)) return error.InvalidStyle;
        return self.scale().check(true);
    }

    pub fn scale(self: Ramp) Scale {
        return .{ .colors = self.colors, .positions = self.offsets };
    }
};
