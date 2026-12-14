//! Adaptive geometric key states, not rendered frames. Error is the maximum
//! control-point displacement at the three checked interior times per accepted
//! interval. This bounds spatial Bezier error at those times; it is not a
//! proof over time for an arbitrary caller-supplied function.
const std = @import("std");
const g = @import("../drawing/geometry.zig");
const Path = @import("../drawing/path/Path.zig");
const animation = @import("root.zig");

pub const Options = struct {
    tolerance: f64 = 0.05,
    minimum_depth: u8 = 2,
    maximum_depth: u8 = 12,
    maximum_keys: usize = 4096,
};
pub const Samples = struct {
    allocator: std.mem.Allocator,
    keys: []animation.PathKey,
    evaluations: usize,
    max_accepted_error: f64,

    pub fn deinit(self: *Samples) void {
        for (self.keys) |key| self.allocator.free(key.value);
        self.allocator.free(self.keys);
        self.* = undefined;
    }
};

/// evaluate(scratch_allocator, context, normalized_time) returns an owned Path.
/// It must be deterministic. All paths must have corresponding commands and
/// subpaths. The result owns independent copies; the callback owns no result
/// data after returning. This routine never invokes libtypst or an exporter.
pub fn samplePaths(allocator: std.mem.Allocator, context: anytype, comptime evaluate: anytype, options: Options) !Samples {
    if (!std.math.isFinite(options.tolerance) or options.tolerance <= 0 or
        options.maximum_depth > 24 or options.minimum_depth > options.maximum_depth or options.maximum_keys < 2)
        return error.InvalidSamplingOptions;
    const Sampler = struct {
        allocator: std.mem.Allocator,
        context: @TypeOf(context),
        options: Options,
        keys: std.ArrayList(animation.PathKey) = .empty,
        evaluations: usize = 0,
        max_error: f64 = 0,
        const Self = @This();

        fn get(self: *Self, time: f64) !Path {
            var result = try evaluate(self.allocator, self.context, time);
            errdefer result.deinit();
            self.evaluations += 1;
            try Path.validateSegments(result.segments.items, false);
            return result;
        }
        fn append(self: *Self, time: f64, segments: []const Path.Segment) !void {
            if (self.keys.items.len >= self.options.maximum_keys) return error.SamplingLimitExceeded;
            const copy = try self.allocator.dupe(Path.Segment, segments);
            errdefer self.allocator.free(copy);
            try self.keys.append(self.allocator, .{ .time = time, .value = copy });
        }
        fn refine(self: *Self, start: f64, left: []const Path.Segment, end: f64, right: []const Path.Segment, depth: u8) anyerror!void {
            if (!animation.sameTopology(left, right)) return error.IncompatiblePaths;
            const quarter = start * 0.75 + end * 0.25;
            const middle = start * 0.5 + end * 0.5;
            const third = start * 0.25 + end * 0.75;
            var q = try self.get(quarter);
            defer q.deinit();
            var m = try self.get(middle);
            defer m.deinit();
            var r = try self.get(third);
            defer r.deinit();
            const error_value = @max(try deviation(left, right, q.segments.items, 0.25), @max(try deviation(left, right, m.segments.items, 0.5), try deviation(left, right, r.segments.items, 0.75)));
            if (depth >= self.options.minimum_depth and error_value <= self.options.tolerance) {
                self.max_error = @max(self.max_error, error_value);
                try self.append(end, right);
            } else {
                if (depth == self.options.maximum_depth) return error.SamplingToleranceExceeded;
                try self.refine(start, left, middle, m.segments.items, depth + 1);
                try self.refine(middle, m.segments.items, end, right, depth + 1);
            }
        }
    };
    var sampler: Sampler = .{ .allocator = allocator, .context = context, .options = options };
    errdefer {
        for (sampler.keys.items) |key| allocator.free(key.value);
        sampler.keys.deinit(allocator);
    }
    var first = try sampler.get(0);
    defer first.deinit();
    var last = try sampler.get(1);
    defer last.deinit();
    try sampler.append(0, first.segments.items);
    try sampler.refine(0, first.segments.items, 1, last.segments.items, 0);
    return .{ .allocator = allocator, .keys = try sampler.keys.toOwnedSlice(allocator), .evaluations = sampler.evaluations, .max_accepted_error = sampler.max_error };
}

fn pointError(a: g.Point, b: g.Point, actual: g.Point, fraction: f64) !f64 {
    const expected = a.lerp(b, fraction);
    const result = expected.distance(actual);
    if (!expected.isFinite() or !std.math.isFinite(result)) return error.NonFinite;
    return result;
}

fn spanError(keys: []const animation.PathKey, index: usize, fraction: f64) !f64 {
    const a = Path.Curve.explicitAt(keys[0].value, index).?;
    const b = Path.Curve.explicitAt(keys[1].value, index).?;
    const v = Path.Curve.explicitAt(keys[2].value, index).?;
    if (a == .arc and b == .arc and v == .arc and a.arc.sweep == b.arc.sweep and a.arc.sweep == v.arc.sweep) {
        const frame = try pointError(a.arc.center, b.arc.center, v.arc.center, fraction) +
            try pointError(a.arc.u, b.arc.u, v.arc.u, fraction) +
            try pointError(a.arc.v, b.arc.v, v.arc.v, fraction);
        return @max(frame, try pointError(a.arc.end, b.arc.end, v.arc.end, fraction));
    }
    const n = try animation.morphCount(keys, index);
    var result: f64 = 0;
    for (0..n) |i| {
        const x = a.cubicPiece(i, n);
        const y = b.cubicPiece(i, n);
        const z = v.cubicPiece(i, n);
        inline for (.{ "p1", "p2", "p3" }) |field| {
            result = @max(result, try pointError(@field(x, field), @field(y, field), @field(z, field), fraction));
        }
    }
    return result;
}

fn deviation(left: []const Path.Segment, right: []const Path.Segment, actual: []const Path.Segment, fraction: f64) !f64 {
    // refine checks the interval endpoints once, before evaluating its samples.
    if (!animation.sameTopology(left, actual)) return error.IncompatiblePaths;
    const keys = [_]animation.PathKey{
        .{ .time = 0, .value = left }, .{ .time = 1, .value = right }, .{ .time = fraction, .value = actual },
    };
    var result: f64 = 0;
    for (left, right, actual, 0..) |a, b, value, index| {
        const current = switch (a) {
            .move => |point| try pointError(point, b.move, value.move, fraction),
            .line => |point| try pointError(point, b.line, value.line, fraction),
            .arc, .cubic => try spanError(&keys, index, fraction),
            .close => 0,
        };
        result = @max(result, current);
    }
    return result;
}

fn testCurve(allocator: std.mem.Allocator, nonlinear: bool, time: f64) !Path {
    var result = Path.init(allocator);
    errdefer result.deinit();
    try result.moveTo(.zero);
    const y = if (nonlinear) @sin(2 * std.math.pi * time) * 20 else time * 20;
    try result.lineTo(.{ .x = time * 10, .y = y });
    return result;
}
test "adaptive path keys reproduce linear motion with endpoints only" {
    var result = try samplePaths(std.testing.allocator, false, testCurve, .{ .minimum_depth = 0 });
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), result.keys.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0), result.max_accepted_error, 1e-12);
}
test "nonlinear paths refine by checked geometric error instead of frame rate" {
    var result = try samplePaths(std.testing.allocator, true, testCurve, .{ .tolerance = 0.02 });
    defer result.deinit();
    try std.testing.expect(result.keys.len > 4 and result.keys.len < 256);
    try std.testing.expect(result.max_accepted_error <= 0.02);
    for (result.keys[0 .. result.keys.len - 1], result.keys[1..]) |left, right| {
        for ([_]f64{ 0.125, 0.375, 0.625, 0.875 }) |fraction| {
            const time = left.time * (1 - fraction) + right.time * fraction;
            var actual = try testCurve(std.testing.allocator, true, time);
            defer actual.deinit();
            try std.testing.expect(try deviation(left.value, right.value, actual.segments.items, fraction) <= 0.021);
        }
    }
}
test "sampling limits and invalid options fail instead of silently losing accuracy" {
    try std.testing.expectError(error.SamplingToleranceExceeded, samplePaths(std.testing.allocator, true, testCurve, .{ .minimum_depth = 0, .maximum_depth = 0 }));
    try std.testing.expectError(error.SamplingLimitExceeded, samplePaths(std.testing.allocator, true, testCurve, .{ .maximum_keys = 2 }));
    try std.testing.expectError(error.InvalidSamplingOptions, samplePaths(std.testing.allocator, true, testCurve, .{ .tolerance = 0 }));
}
fn allocationCase(allocator: std.mem.Allocator) !void {
    var result = try samplePaths(allocator, true, testCurve, .{ .tolerance = 2, .minimum_depth = 0 });
    defer result.deinit();
}
test "adaptive path ownership cleans up on every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationCase, .{});
}

fn changingArc(allocator: std.mem.Allocator, varying_sweep: bool, time: f64) !Path {
    return Path.arcs.arc(allocator, .zero, 20 + time * 10, 0, if (varying_sweep) 0.2 + time else 1.2);
}

test "adaptive keys distinguish matching frames from a varying sweep" {
    var radial = try samplePaths(std.testing.allocator, false, changingArc, .{ .minimum_depth = 0 });
    defer radial.deinit();
    try std.testing.expectEqual(@as(usize, 2), radial.keys.len);
    var swept = try samplePaths(std.testing.allocator, true, changingArc, .{ .minimum_depth = 0 });
    defer swept.deinit();
    try std.testing.expect(swept.keys.len > 2);
    try std.testing.expect(swept.max_accepted_error <= 0.05);
    for (swept.keys) |k| try std.testing.expect(k.value[1] == .arc);
}
