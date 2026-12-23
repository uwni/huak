//! Certify a straight RGBA interpolant on a closed parameter box.
//! The ordered stop builder owns the 1D sampling and subdivision policy.
const std = @import("std");
const style = @import("../style.zig");
const Color = style.Color;
const Scale = style.Gradient.Scale;
const boxes = @import("color_bounds.zig");
const subdivision = @import("../subdivision.zig");
pub const Field = @import("linearize/Field.zig");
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

    pub fn charge(self: *Proof) !void {
        if (self.remaining == 0) return error.WorkLimit;
        self.remaining -= 1;
    }

    /// Test the original candidate on a subbox of its domain. A null
    /// result means the requested tolerance was not established here.
    pub fn testBox(self: *Proof, comptime dim: usize, source: anytype, candidate: *const boxes.Interpolant(dim), box: boxes.Interpolant(dim).Box) !?f64 {
        return self.check(dim, source, candidate, box, {});
    }

    /// Only the adaptive surface builder needs directional information.
    /// Other queries keep no hint and visit no extra coefficients.
    pub fn check(self: *Proof, comptime dim: usize, source: anytype, candidate: *const boxes.Interpolant(dim), box: boxes.Interpolant(dim).Box, bend: anytype) !?f64 {
        try self.charge();
        const worst = if (dim == 1) single: {
            const channels = source.evaluate(box) catch |err| switch (err) {
                error.Subdivide => return null,
                else => return err,
            };
            const corners = candidate.restrict(box);
            break :single try deviation(dim, self, &channels, &corners, {});
        } else cover: {
            var probe: PatchTest(@TypeOf(bend)) = .{ .candidate = candidate, .box = box, .tolerance = self.tolerance, .bend = bend };
            source.visit(box, &probe) catch |err| switch (err) {
                error.Subdivide => return null,
                else => return err,
            };
            if (probe.corners == null) {
                if (probe.empty_guard) return 0;
                return null;
            }
            if (probe.estimated) try self.noteEstimate();
            break :cover probe.worst;
        };
        const rounding = boxes.Interpolant(dim).rounding;
        const bound = std.math.nextAfter(f64, worst + rounding, std.math.inf(f64));
        return if (bound <= self.tolerance) bound else null;
    }

    inline fn deviation(comptime dim: usize, proof: anytype, channels: *const Color.Bounds(dim).Channels, corners: *const boxes.Interpolant(dim).Corners, guards: anytype) !f64 {
        var worst: f64 = 0;
        const limit = proof.tolerance - boxes.Interpolant(dim).rounding;
        inline for (channels, 0..) |*channel, i| {
            if (channel.estimated) try proof.noteEstimate();
            var values: [corners.len]f64 = undefined;
            inline for (&values, corners) |*dest, *c| dest.* = c.values()[i];
            const d = if (@TypeOf(guards) == void)
                channel.deviation(values, limit)
            else
                channel.deviationConstrained(values, guards, limit);
            worst = @max(worst, d);
        }
        return worst;
    }

    /// Compare each possible result to the same restricted interpolant.
    /// Merging the channel polynomials first loses their relation to it.
    fn PatchTest(comptime Hint: type) type {
        return struct {
            const Self = @This();
            const Model = boxes.Interpolant(2);
            bend: Hint,
            candidate: *const Model,
            box: Model.Box,
            corners: ?Model.Corners = null,
            tolerance: f64,
            estimated: bool = false,
            empty_guard: bool = false,
            worst: f64 = 0,

            // A partial cover establishes nothing, including the provenance
            // of the final bound. Commit estimates only on a complete visit.
            fn noteEstimate(self: *Self) !void {
                self.estimated = true;
            }

            pub fn noteEmpty(self: *Self) void {
                self.empty_guard = true;
            }

            pub fn include(self: *Self, channels: *const Color.Bounds(2).Channels) !void {
                if (self.corners == null) self.corners = self.candidate.restrict(self.box);
                const bound = try deviation(2, self, channels, &self.corners.?, {});
                self.worst = @max(self.worst, bound);
                // A normalized polynomial's curvature is useful for choosing
                // a cut, never a certificate on its remainder or other arms.
                if (Hint != void and bound > self.tolerance - Model.rounding) {
                    inline for (0..2) |axis| for (channels) |*c| {
                        self.bend[axis] = @max(self.bend[axis], c.poly.net.curvature(axis));
                    };
                }
            }

            /// Lazy guard path: try the unconstrained check first and only
            /// materialize path guards if the unconstrained bound exceeds tolerance.
            pub fn includeGuarded(self: *Self, channels: *const Color.Bounds(2).Channels, lazy_guards: anytype) !void {
                if (self.corners == null) self.corners = self.candidate.restrict(self.box);
                const limit = self.tolerance - Model.rounding;
                const unconstrained = try deviation(2, self, channels, &self.corners.?, {});
                const bound = if (unconstrained > limit)
                    (try self.certifyWithGuards(channels, lazy_guards)) orelse return
                else
                    unconstrained;
                self.worst = @max(self.worst, bound);
                if (Hint != void and bound > limit) {
                    inline for (0..2) |axis| for (channels) |*c| {
                        self.bend[axis] = @max(self.bend[axis], c.poly.net.curvature(axis));
                    };
                }
            }

            noinline fn certifyWithGuards(self: *Self, channels: *const Color.Bounds(2).Channels, lazy_guards: anytype) !?f64 {
                var local: std.meta.Child(std.meta.Child(@TypeOf(lazy_guards.cached))) = undefined;
                const resolved = lazy_guards.materializeInto(&local);
                if (resolved.empty) return null;
                const guards = resolved.guards();
                if (guards.len == 0) return try deviation(2, self, channels, &self.corners.?, {});
                return try deviation(2, self, channels, &self.corners.?, guards);
            }
        };
    }

    /// Shrink only the proof domain. An unsuccessful half cannot be
    /// compensated by a tighter bound on the other half.
    pub fn prove(self: *Proof, comptime dim: usize, source: anytype, candidate: *const boxes.Interpolant(dim), box: boxes.Interpolant(dim).Box, axis: u1, comptime depth: u8) !?f64 {
        if (try self.testBox(dim, source, candidate, box)) |bound| return bound;
        if (depth == 0) return null;
        const parts = subdivision.bisect(dim, box, axis) orelse return null;
        const next = if (dim == 1) 0 else 1 - axis;
        const a = try self.prove(dim, source, candidate, parts[0], next, depth - 1) orelse return null;
        const b = try self.prove(dim, source, candidate, parts[1], next, depth - 1) orelse return null;
        return @max(a, b);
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

    // A sampled violation rules out a chord immediately. Never accept
    // based on the sample alone, even when no midpoint is representable.
    fn assess(self: *Builder, source: anytype, chord: Chord, center: *Stop) !?f64 {
        const lo = chord.domain.lo;
        const hi = chord.domain.hi;
        const mid = subdivision.midpoint(lo, hi);
        if (!(lo < mid and mid < hi)) return try self.proof.testBox(1, source, &chord, chord.domain) orelse error.PrecisionRange;
        try self.proof.charge();
        center.* = .{ .position = mid, .color = try source.sample(mid) };
        if (center.color.maxDiff(chord.at(mid)) > self.proof.tolerance) return null;
        return self.proof.prove(1, source, &chord, chord.domain, 0, 2);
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
    _ = @import("../tests/style/linearize.zig");
}
