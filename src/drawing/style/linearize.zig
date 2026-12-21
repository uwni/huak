//! Certify a straight RGBA interpolant on a closed parameter box.
//! The ordered stop builder owns the 1D sampling and subdivision policy.
const std = @import("std");
const style = @import("../style.zig");
const Color = style.Color;
const Scale = style.Gradient.Scale;
const boxes = @import("color_bounds.zig");
const Chord = boxes.Interpolant(1);
const Stop = struct { position: f64, color: Color };
const Table = std.MultiArrayList(Stop);
const Allocator = std.mem.Allocator;

pub const Options = struct {
    tolerance: f64 = Color.tolerance,
    max_depth: usize = 32,
    max_segments: usize = 1 << 20,
    /// One budget across proof boxes, probes and uncached DAG visits.
    max_work: usize = 1 << 20,
    allow_estimates: bool = false,
};

/// The scale borrows either the input RGB table or this result's storage.
/// max_error is a uniform bound unless estimated is set.
pub const Result = struct {
    scale: Scale,
    storage: Table = .empty,
    max_error: f64 = 0,
    estimated: bool = false,

    pub fn deinit(self: *Result, allocator: Allocator) void {
        self.storage.deinit(allocator);
        self.* = undefined;
    }
};

/// A proof shares one work counter with its source's box and point
/// evaluators. Only the caller decides whether to refine or emit.
pub const Proof = struct {
    remaining: usize,
    tolerance: f64,
    allow_estimates: bool,
    estimated: bool = false,

    pub fn init(options: Options) !Proof {
        if (!(options.tolerance > 0) or !std.math.isFinite(options.tolerance)) return error.InvalidTolerance;
        return .{ .remaining = options.max_work, .tolerance = options.tolerance, .allow_estimates = options.allow_estimates };
    }

    pub fn noteEstimate(self: *Proof) !void {
        if (!self.allow_estimates) return error.Uncertified;
        self.estimated = true;
    }

    fn charge(self: *Proof) !void {
        if (self.remaining == 0) return error.WorkLimit;
        self.remaining -= 1;
    }

    /// Test the original candidate on a subbox of its domain. A null
    /// result means the requested tolerance was not established here.
    pub fn testBox(self: *Proof, comptime dim: usize, source: anytype, candidate: *const boxes.Interpolant(dim), box: boxes.Interpolant(dim).Box) !?f64 {
        try self.charge();
        const channels: Color.Bounds(dim).Channels = source.evaluate(box) catch |err| switch (err) {
            error.Subdivide => return null,
            else => return err,
        };
        const rounding = boxes.Interpolant(dim).rounding;
        const corners = candidate.restrict(box);
        var worst: f64 = 0;
        inline for (&channels, 0..) |*channel, i| {
            if (channel.estimated) try self.noteEstimate();
            var values: [corners.len]f64 = undefined;
            inline for (&values, &corners) |*dest, *c| dest.* = c.values()[i];
            worst = @max(worst, channel.deviation(values, self.tolerance - rounding));
        }
        const bound = std.math.nextAfter(f64, worst + rounding, std.math.inf(f64));
        return if (bound <= self.tolerance) bound else null;
    }
};

pub const Builder = struct {
    allocator: Allocator,
    proof: Proof,
    max_depth: usize,
    max_segments: usize,
    table: Table = .empty,
    max_error: f64 = 0,

    pub fn init(allocator: Allocator, options: Options) !Builder {
        const proof = try Proof.init(options);
        if (options.max_depth > 64) return error.DepthLimit;
        return .{ .allocator = allocator, .proof = proof, .max_depth = options.max_depth, .max_segments = options.max_segments };
    }

    pub fn deinit(self: *Builder) void {
        self.table.deinit(self.allocator);
    }

    pub fn finish(self: *Builder) Result {
        const table = self.table;
        self.table = .empty;
        return .{
            .scale = .{ .positions = table.items(.position), .colors = table.items(.color) },
            .storage = table,
            .max_error = self.max_error,
            .estimated = self.proof.estimated,
        };
    }

    pub fn append(self: *Builder, x: f64, color: Color) !void {
        if (self.table.len > self.max_segments) return error.SegmentLimit;
        try self.table.append(self.allocator, .{ .position = x, .color = color });
    }

    fn midpoint(lo: f64, hi: f64) f64 {
        return if (std.math.isFinite(hi - lo)) lo + (hi - lo) * 0.5 else (lo + hi) * 0.5;
    }

    // Bounded proof subdivision preserves the original chord. The small
    // depth is independent of output depth and limits speculative work.
    fn prove(self: *Builder, source: anytype, chord: *const Chord, lo: f64, hi: f64, comptime depth: u8) !?f64 {
        if (try self.proof.testBox(1, source, chord, .{ .lo = lo, .hi = hi })) |bound| return bound;
        if (depth == 0) return null;
        const mid = midpoint(lo, hi);
        if (!(lo < mid and mid < hi)) return null;
        const left = try self.prove(source, chord, lo, mid, depth - 1) orelse return null;
        const right = try self.prove(source, chord, mid, hi, depth - 1) orelse return null;
        return @max(left, right);
    }

    // A sampled violation rules out a chord immediately. Never accept
    // based on the sample alone, even when no midpoint is representable.
    fn assess(self: *Builder, source: anytype, chord: Chord, center: *Stop) !?f64 {
        const lo = chord.domain.lo;
        const hi = chord.domain.hi;
        const mid = midpoint(lo, hi);
        if (!(lo < mid and mid < hi)) return try self.proof.testBox(1, source, &chord, chord.domain) orelse error.PrecisionRange;
        try self.proof.charge();
        center.* = .{ .position = mid, .color = try source.sample(mid) };
        if (center.color.maxDiff(chord.at(mid)) > self.proof.tolerance) return null;
        return self.prove(source, &chord, lo, hi, 2);
    }

    /// Append after an already emitted first stop. The DFS stack holds
    /// only pending right endpoints. A split evaluates its center once.
    pub fn span(self: *Builder, source: anytype, hi: f64, last: Color) !void {
        var left = self.table.get(self.table.len - 1);
        var pending: [65]struct { stop: Stop, depth: usize } = undefined;
        pending[0] = .{ .stop = .{ .position = hi, .color = last }, .depth = 0 };
        var count: usize = 1;
        while (count > 0) {
            const entry = &pending[count - 1];
            var center: Stop = undefined;
            const chord: Chord = .{
                .domain = .{ .lo = left.position, .hi = entry.stop.position },
                .colors = .{ left.color, entry.stop.color },
            };
            if (try self.assess(source, chord, &center)) |bound| {
                left = entry.stop;
                count -= 1;
                self.max_error = @max(self.max_error, bound);
                try self.append(left.position, left.color);
            } else {
                if (entry.depth == self.max_depth) return error.DepthLimit;
                entry.depth += 1;
                pending[count] = .{ .stop = center, .depth = entry.depth };
                count += 1;
            }
        }
    }
};

/// A validated table. Restrict the work to the requested range, keeping
/// original endpoints for Lab conversion, even if the range clips a span.
pub fn palette(allocator: Allocator, scale: Scale, space: Color.Space, domain: ?[2]f64, options: Options) !Result {
    var out = try Builder.init(allocator, options);
    errdefer out.deinit();
    if (space == .rgb or scale.colors.len == 1) return .{ .scale = scale };
    const last = scale.colors.len - 1;
    const lo, const hi = domain orelse [2]f64{ scale.position(0), scale.position(last) };
    if (lo == hi and domain != null) {
        try out.append(lo, scale.sample(.{ .value = lo }, space));
        return out.finish();
    }
    const first = if (domain == null) 0 else scale.spanAfter(lo)[0];
    const start = @max(lo, scale.position(first));
    try out.append(start, if (start == scale.position(first)) scale.colors[first] else scale.sample(.{ .value = start }, space));
    for (first..last) |i| {
        const a = scale.position(i);
        const b = scale.position(i + 1);
        if (a > hi or (a == hi and a < b)) break;
        if (a == b) {
            try out.append(b, scale.colors[i + 1]);
            continue;
        }
        const ramp = try boxes.LabRamp(1).init(.from(scale, i));
        const end = @min(b, hi);
        try out.span(&ramp, end, try ramp.sample(end));
        if (end < b) break;
    }
    return out.finish();
}

test {
    _ = @import("linearize_test.zig");
}
