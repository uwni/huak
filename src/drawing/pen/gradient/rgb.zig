//! Approximate an OKLab scale in RGB once, independently of how often
//! a path visits each interval. Equal positions retain both limits.
const std = @import("std");
const DisplayList = @import("../../DisplayList.zig");
const Color = DisplayList.Color;
const Scale = DisplayList.Gradient.Scale;
const Stop = struct { position: f64, color: Color };
pub const Table = std.MultiArrayList(Stop);

const Interval = struct {
    allocator: std.mem.Allocator,
    table: *Table,
    limit: usize,
    tolerance: f64,
    first: Stop,
    last: Stop,

    fn sample(self: Interval, u: f64) Color {
        return self.first.color.mix(self.last.color, u, .oklab);
    }

    fn append(self: Interval, lo: f64, hi: f64, a: Color, b: Color, depth: usize) !void {
        if (self.table.len > self.limit) return error.GeometryWorkLimit;
        // The conversion to sRGB can clip. Check each half as well as
        // the midpoint, always sampling the original, unclipped interval.
        if (self.first.position < self.last.position) {
            for ([_]f64{ 0.25, 0.5, 0.75 }) |f| {
                if (self.sample(std.math.lerp(lo, hi, f)).maxDiff(a.lerp(b, f)) <= self.tolerance) continue;
                if (depth == 0) return error.StrokeWorkLimit;
                const mid = (lo + hi) * 0.5;
                if (!(lo < mid and mid < hi)) return error.PrecisionRange;
                const center = self.sample(mid);
                try self.append(lo, mid, a, center, depth - 1);
                return self.append(mid, hi, center, b, depth - 1);
            }
        }
        const position = (try (DisplayList.Gradient.Coordinate{ .value = hi }).remap(.{ 0, 1 }, .{ self.first.position, self.last.position })).value;
        if (self.first.position < self.last.position and position <= self.table.items(.position)[self.table.len - 1]) return error.PrecisionRange;
        try self.table.append(self.allocator, .{ .position = position, .color = b });
    }
};

pub fn linearize(allocator: std.mem.Allocator, table: *Table, scale: Scale, tolerance: f64, limit: usize, depth: usize) !Scale {
    var stop: Stop = .{ .position = scale.position(0), .color = scale.colors[0] };
    try table.append(allocator, stop);
    for (1..scale.colors.len) |i| {
        const next: Stop = .{ .position = scale.position(i), .color = scale.colors[i] };
        const interval: Interval = .{ .allocator = allocator, .table = table, .limit = limit, .tolerance = tolerance, .first = stop, .last = next };
        try interval.append(0, 1, stop.color, next.color, depth);
        stop = next;
    }
    return .{ .positions = table.items(.position), .colors = table.items(.color) };
}
