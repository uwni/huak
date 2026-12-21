//! Shared projected coordinate. Non-identity axes retain rational
//! coordinates, or squared coordinates for incommensurate radii.
const std = @import("std");
const style = @import("../style.zig");
const coords = @import("coordinates.zig");
const Field = coords.Field;
const Q = @import("../algebra.zig").Rational;
const Ramp = style.Gradient.Ramp;
const Scale = style.Gradient.Scale;
const Allocator = std.mem.Allocator;

pub const Mapping = struct {
    scale: Scale,
    exact: ?[]const Q = null,
    irrational: bool = false,

    pub fn coordinate(m: Mapping, a: Allocator, i: usize) !Q {
        if (m.exact) |positions| return positions[i].copy(a);
        return Q.from(a, m.scale.position(i));
    }
};

pub const Axis = struct {
    field: Field,
    range: coords.Range,
    reverse: ?bool = null,

    pub fn init(f: Field) !Axis {
        const a = f.origin.x.arena();
        return .{ .field = f, .range = .{ .low = try Q.from(a, 0), .high = try Q.from(a, 1) } };
    }

    pub fn include(self: *Axis, f: Field, r: Ramp) !void {
        if (f.radial) {
            if (try (try self.field.direction.dot(self.field.direction)).less(try f.direction.dot(f.direction))) self.field = f;
            return;
        }
        const start = try self.field.parameter(f.origin);
        const end = try self.field.parameter(try f.origin.add(f.direction));
        try self.range.include(start);
        try self.range.include(end);
        for (r.offsets, 0..) |t, i| {
            if (i == 0 or r.offsets[i - 1] != t or std.meta.eql(r.colors[i - 1], r.colors[i])) continue;
            const reverse = try end.less(start);
            if (self.reverse) |previous| if (previous != reverse) return error.OverlappingVaryingPaints;
            self.reverse = reverse;
            break;
        }
    }

    pub fn finish(self: Axis) !Field {
        if (self.field.radial) return self.field;
        const lo = self.range.low;
        const hi = self.range.high;
        const reverse = self.reverse orelse false;
        return .{ .origin = try self.field.position(if (reverse) hi else lo), .direction = try self.field.direction.scale(if (reverse) try lo.sub(hi) else try hi.sub(lo)), .radial = false };
    }
};

pub fn ramp(f: Field, along: Scale) !Ramp {
    const start = try f.origin.point();
    const end = try (try f.origin.add(f.direction)).point();
    if (start.eql(end)) return error.PrecisionRange;
    return .{ .start = start, .end = end, .colors = along.colors, .offsets = along.positions };
}

pub fn map(a: Allocator, common: Field, f: Field, r: Ramp) !Mapping {
    const first = try common.parameter(f.origin);
    const last = try common.parameter(try f.origin.add(f.direction));
    if (first.zero() and last.one()) return .{ .scale = r.scale() };
    const width = if (common.radial) try last.sqrt() else try last.sub(first);
    const reversed = try last.less(first);
    const n = r.colors.len;
    const exact = try a.alloc(Q, n);
    var colors = r.colors;
    if (reversed) {
        const ordered = try a.dupe(style.Color, colors);
        std.mem.reverse(style.Color, ordered);
        colors = ordered;
    }
    for (exact, 0..) |*out, i| {
        const offset = r.scale().position(if (reversed) n - 1 - i else i);
        if (offset == 0) {
            out.* = first;
        } else if (offset == 1) {
            out.* = if (common.radial) width orelse last else last;
        } else {
            const t = try Q.from(a, offset);
            out.* = if (width) |w| try first.add(try w.mul(t)) else try last.mul(try t.square());
        }
    }
    return .{ .scale = .{ .colors = colors }, .exact = exact, .irrational = width == null };
}

/// Leave both endpoints of every reachable span untouched. Extend
/// endpoint colors through unreachable spans, including hidden jumps.
pub const Input = struct {
    field: Field,
    source: Ramp,
    constant: bool,

    fn key(a: Allocator, scale: Scale, i: usize, radial: bool) !Q {
        const t = try Q.from(a, scale.position(i));
        return if (radial) t.square() else t;
    }

    fn upperBound(a: Allocator, scale: Scale, limit: Q, radial: bool) !usize {
        if (limit.negative()) return 0;
        if (limit.orderOne() != .lt) return scale.colors.len;
        if (limit.zero() and scale.position(1) > 0) return 1;
        var lo: usize = 0;
        var hi = scale.colors.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (try limit.less(try key(a, scale, mid, radial))) hi = mid else lo = mid + 1;
        }
        return lo;
    }

    pub fn visible(a: Allocator, f: Field, r: Ramp, bounds: coords.Range) !Input {
        var last: usize = r.colors.len - 1;
        // Both bounds use the last stop at or below the parameter.
        // Include the following stop only for a strictly interior endpoint.
        const scale = r.scale();
        const first = (try upperBound(a, scale, bounds.low, f.radial)) -| 1;
        const past = try upperBound(a, scale, bounds.high, f.radial);
        if (past < r.colors.len) {
            last = past;
            if (past > 0 and bounds.high.equal(try key(a, scale, past - 1, f.radial))) last -= 1;
        }
        var source = r;
        if (first > 0 or last + 1 < r.colors.len) {
            const colors = try a.dupe(style.Color, r.colors);
            @memset(colors[0..first], colors[first]);
            @memset(colors[last + 1 ..], colors[last]);
            source.colors = colors;
        }
        const constant = for (source.colors[1..]) |c| {
            if (!std.meta.eql(c, source.colors[0])) break false;
        } else true;
        return .{ .field = f, .source = source, .constant = constant };
    }
};

/// Project the active inputs once. A clamped or cancelled parameter
/// contributes its color, never an axis or a hard-stop orientation.
pub fn project(a: Allocator, inputs: []const Input, maps: []Mapping) !?Field {
    const ref = for (inputs) |input| {
        if (!input.constant) break input.field;
    } else inputs[0].field;
    var common = try Axis.init(ref);
    for (inputs) |input| {
        if (input.constant) continue;
        if (!try ref.compatible(input.field)) return null;
        common.include(input.field, input.source) catch |err| switch (err) {
            error.OverlappingVaryingPaints => return null,
            else => return err,
        };
    }
    const frame = try common.finish();
    for (inputs, maps) |input, *m| m.* = if (input.constant) .{ .scale = input.source.scale() } else try map(a, frame, input.field, input.source);
    return frame;
}
