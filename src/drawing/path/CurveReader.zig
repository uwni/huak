//! Advances in drawable-segment time. Moves and empty closing edges consume no time.
const g = @import("../geometry.zig");
const Point = g.Point;
const Path = @import("Path.zig");
const CurveReader = @This();
const Segment = Path.Segment;
const PathError = Path.PathError;

segments: []const Segment,
current: Point = .zero,
start: Point = .zero,
open: bool = false,

pub fn read(self: *CurveReader, skip: usize) PathError!Path.CurvePosition {
    var remaining = skip;
    var current = self.current;
    var start = self.start;
    var open = self.open;
    for (self.segments, 0..) |segment, i| {
        if (segment == .move) {
            if (!segment.move.isFinite()) return error.NonFinite;
            current = segment.move;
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
            self.* = .{ .segments = self.segments[i + 1 ..], .current = current, .start = start, .open = open };
            return .{ .curve = curve };
        }
        remaining -= 1;
    }
    return error.InvalidPath;
}
