//! Advances in drawable-segment time. Moves and empty closing edges consume no time.
const g = @import("../geometry.zig");
const Point = g.Point;
const Path = @import("Path.zig");
const CurveReader = @This();
const PathError = Path.PathError;

segments: Path.View,
current: Point = .zero,
start: Point = .zero,
open: bool = false,
consumed: u32 = 0,
origin: u32 = 0,

pub fn reference(self: CurveReader) Path.Curve.Ref {
    return .{ .index = self.consumed - 1, .origin = self.origin };
}

pub fn read(self: *CurveReader, skip: usize) PathError!Path.CurvePosition {
    var remaining = skip;
    var current = self.current;
    var start = self.start;
    var open = self.open;
    var origin = self.origin;
    for (0..self.segments.len) |i| {
        const segment = self.segments.get(i);
        if (segment == .move) {
            if (!segment.move.isFinite()) return error.NonFinite;
            current = segment.move;
            origin = self.consumed + @as(u32, @intCast(i));
            start = current;
            open = true;
            continue;
        }
        if (!open) return error.InvalidPath;
        open = segment != .close;
        if (!open and current.eql(start)) continue;
        const curve = Path.Curve.fromSegment(segment, current, start);
        try curve.validate(current);
        current = curve.end();
        if (remaining == 0) {
            self.* = .{ .segments = self.segments.slice(i + 1, self.segments.len), .current = current, .start = start, .open = open, .consumed = self.consumed + @as(u32, @intCast(i + 1)), .origin = origin };
            return .{ .curve = curve };
        }
        remaining -= 1;
    }
    return error.InvalidPath;
}
