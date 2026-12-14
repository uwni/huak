//! Track values at one moment of playback, with the interpolation the SVG
//! encoders ask a browser to perform: linear, discrete steps or one shared
//! cubic timing curve, phases, and a single run frozen on its last keys. Values keep the
//! model's units; colors interpolate per channel before 8-bit SVG encoding.
const std = @import("std");
const animation = @import("root.zig");
const motion = @import("motion.zig");
const g = @import("../drawing/geometry.zig");
const DisplayList = @import("../drawing/DisplayList.zig");
const Path = @import("../drawing/path/Path.zig");

/// Normalized time of a track `seconds` into its stage. A loop restarts at
/// every whole duration, shifted by the track's phase. A single run shows its
/// first keys until its start and holds its last keys after it ends. Zero
/// duration switches to its final key at `delay_seconds`.
pub fn time(track: *const animation.Track, seconds: f64) error{InvalidTiming}!f64 {
    const timing = track.timing;
    timing.validateFor(std.meta.activeTag(track.property)) catch return error.InvalidTiming;
    if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidTiming;
    if (timing.duration_seconds == 0) return if (seconds < timing.delay_seconds) 0 else 1;
    const cycles = (seconds - timing.startSeconds()) / timing.duration_seconds;
    if (!std.math.isFinite(cycles)) return error.InvalidTiming;
    if (!timing.repeat) return std.math.clamp(cycles, 0, 1);
    return cycles - @floor(cycles);
}

pub const Active = struct {
    track: *const animation.Track,
    at: f64,
};

/// Streaming selector choosing the track that governs one `(target, property)`
/// channel at `seconds` into stage 0 (without external triggers).
pub const ChannelSelector = struct {
    const Candidate = struct {
        track: *const animation.Track,
        start: f64,
    };

    active_stage0: ?Candidate = null,
    earliest_stage0: ?Candidate = null,
    earliest_future: ?Candidate = null,

    pub fn observe(self: *ChannelSelector, track: *const animation.Track, seconds: f64) void {
        const start = track.timing.activeWindow().start;
        if (track.timing.stage == 0) {
            if (start <= seconds) {
                if (self.active_stage0 == null or start >= self.active_stage0.?.start)
                    self.active_stage0 = .{ .track = track, .start = start };
            }
            if (self.earliest_stage0 == null or start < self.earliest_stage0.?.start)
                self.earliest_stage0 = .{ .track = track, .start = start };
        } else {
            if (self.earliest_future) |prev| {
                if (track.timing.stage < prev.track.timing.stage or (track.timing.stage == prev.track.timing.stage and start < prev.start))
                    self.earliest_future = .{ .track = track, .start = start };
            } else {
                self.earliest_future = .{ .track = track, .start = start };
            }
        }
    }

    pub fn finish(self: ChannelSelector, seconds: f64) error{InvalidTiming}!?Active {
        if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidTiming;
        if (self.active_stage0) |chosen| return .{ .track = chosen.track, .at = try time(chosen.track, seconds) };
        if (self.earliest_stage0) |chosen| return .{ .track = chosen.track, .at = try time(chosen.track, seconds) };
        if (self.earliest_future) |chosen| {
            chosen.track.timing.validateFor(std.meta.activeTag(chosen.track.property)) catch return error.InvalidTiming;
            return .{ .track = chosen.track, .at = 0 };
        }
        return null;
    }
};

/// Select the track that determines one `(target, property)` channel's value at
/// `seconds` into stage 0 (without external triggers). When every track waits
/// for a later stage, returns the earliest track at its initial key (0).
pub fn activeTrack(tracks: []const *const animation.Track, seconds: f64) error{InvalidTiming}!?Active {
    var selector: ChannelSelector = .{};
    for (tracks) |track| selector.observe(track, seconds);
    return selector.finish(seconds);
}

/// The key interval containing `at` and the eased progress through it.
/// Discrete keys hold their value until the next key time.
const Position = struct { from: usize, progress: f64 };

fn position(keys: anytype, easing: animation.Easing, at: f64) Position {
    const last = keys.len - 1;
    if (at >= keys[last].time) return .{ .from = last, .progress = 0 };
    var from: usize = 0;
    while (keys[from + 1].time <= at) from += 1;
    if (easing == .discrete) return .{ .from = from, .progress = 0 };
    const local = (at - keys[from].time) / (keys[from + 1].time - keys[from].time);
    return .{ .from = from, .progress = if (easing == .spline) eased(easing.spline, local) else local };
}

/// Solve the timing curve's monotonic x(s) = x by bisection until IEEE-754
/// convergence, then return y(s).
fn eased(curve: animation.Spline, x: f64) f64 {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    var low: f64 = 0;
    var high: f64 = 1;
    while (true) {
        const middle = (low + high) / 2;
        if (middle == low or middle == high) return bezier(curve.y1, curve.y2, middle);
        if (bezier(curve.x1, curve.x2, middle) < x) low = middle else high = middle;
    }
}

fn bezier(first: f64, second: f64, s: f64) f64 {
    const rest = 1 - s;
    return 3 * rest * rest * s * first + 3 * rest * s * s * second + s * s * s;
}

pub fn scalar(keys: []const animation.ScalarKey, easing: animation.Easing, at: f64) f64 {
    const at_key = position(keys, easing, at);
    if (at_key.progress == 0) return keys[at_key.from].value;
    return std.math.lerp(keys[at_key.from].value, keys[at_key.from + 1].value, at_key.progress);
}

pub fn point(keys: []const animation.PointKey, easing: animation.Easing, at: f64) g.Point {
    const at_key = position(keys, easing, at);
    const from = keys[at_key.from].value;
    if (at_key.progress == 0) return from;
    return from.lerp(keys[at_key.from + 1].value, at_key.progress);
}

pub fn color(keys: []const animation.ColorKey, easing: animation.Easing, at: f64) DisplayList.Color {
    const at_key = position(keys, easing, at);
    const from = keys[at_key.from].value;
    if (at_key.progress == 0) return from;
    return from.lerp(keys[at_key.from + 1].value, at_key.progress);
}

/// For equal sweeps affine interpolation commutes with evaluating an arc.
/// A blend of different sweeps or an arc and a cubic need not be an ellipse.
/// In that case interpolate the same matched controls as the SVG track.
pub fn path(out: *Path, keys: []const animation.PathKey, easing: animation.Easing, at: f64) !void {
    const at_key = position(keys, easing, at);
    const from = keys[at_key.from].value;
    const progress = at_key.progress;
    const to = if (progress == 0) from else keys[at_key.from + 1].value;
    try out.segments.reserveFor(out.allocator, from);
    for (0..from.len) |index| {
        const start = from.get(index);
        const end = to.get(index);
        switch (start) {
            .move => |p| try out.moveTo(p.lerp(end.move, progress)),
            .line => |p| try out.lineTo(p.lerp(end.line, progress)),
            .arc, .cubic => {
                if (start == .arc and end == .arc and start.arc.sweep == end.arc.sweep) {
                    const arc = start.arc;
                    try out.arcTo(.{
                        .center = arc.center.lerp(end.arc.center, progress),
                        .u = arc.u.lerp(end.arc.u, progress),
                        .v = arc.v.lerp(end.arc.v, progress),
                        .start = out.current.?,
                        .end = arc.end.lerp(end.arc.end, progress),
                        .sweep = arc.sweep,
                        .circle_radius = if (progress == 0 or (arc.u.eql(end.arc.u) and arc.v.eql(end.arc.v))) arc.circle_radius else 0,
                    });
                    continue;
                }
                const a = Path.Curve.explicitAt(from, index).?;
                const b = Path.Curve.explicitAt(to, index).?;
                const n = if (a == .cubic and b == .cubic) 1 else try animation.morphCount(keys, index);
                if (n > 1 and out.segments.len + n > Path.max_segments) return error.GeometryWorkLimit;
                for (0..n) |i| {
                    const p = a.cubicPiece(i, n);
                    const q = b.cubicPiece(i, n);
                    try out.cubicTo(p.p1.lerp(q.p1, progress), p.p2.lerp(q.p2, progress), p.p3.lerp(q.p3, progress));
                }
            },
            .close => try out.close(),
        }
    }
}

/// Motion position and resolved rotation angle in radians at `at`.
pub fn motionPose(allocator: std.mem.Allocator, route: animation.Motion, easing: animation.Easing, at: f64) motion.Error!motion.Pose {
    const pose = try motion.motionPose(allocator, route.path, scalar(route.keys, easing, at));
    const angle: f64 = switch (route.rotate) {
        .none => 0,
        .auto => pose.angle,
        .auto_reverse => pose.angle + std.math.pi,
    };
    if (!pose.position.isFinite() or !std.math.isFinite(angle)) return error.NonFinite;
    return .{ .position = pose.position, .angle = angle };
}

/// The wrapper transform of a translate, rotate, scale or motion track at
/// `at`, in its parent's coordinates. Other properties return null.
pub fn transform(allocator: std.mem.Allocator, track: *const animation.Track, at: f64) motion.Error!?g.Transform {
    switch (track.property) {
        .translate => |keys| {
            const offset = point(keys, track.easing, at);
            return g.Transform.translation(offset.x, offset.y);
        },
        .scale => |keys| {
            const factor = point(keys, track.easing, at);
            return g.Transform.scaling(factor.x, factor.y);
        },
        .rotate => |rotation| {
            const center = rotation.center;
            const angle = scalar(rotation.keys, track.easing, at);
            return g.Transform.translation(-center.x, -center.y).then(g.Transform.rotation(angle)).then(g.Transform.translation(center.x, center.y));
        },
        .motion => |route| {
            const pose = try motionPose(allocator, route, track.easing, at);
            return g.Transform.rotation(pose.angle).then(g.Transform.translation(pose.position.x, pose.position.y));
        },
        else => return null,
    }
}

const t = std.testing;

test "time loops at whole durations, follows phases and freezes a single run" {
    const keys = [_]animation.ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } };
    var loop: animation.Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .opacity = &keys } };
    try t.expectEqual(@as(f64, 0.25), try time(&loop, 1));
    try t.expectEqual(@as(f64, 0), try time(&loop, 8));
    try t.expectEqual(@as(f64, 0.5), try time(&loop, 10));
    var once: animation.Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = false }, .property = .{ .opacity = &keys } };
    try t.expectEqual(@as(f64, 0.5), try time(&once, 2));
    try t.expectEqual(@as(f64, 1), try time(&once, 9));
    // A loop runs ahead cyclically; a negative phase delays a single run.
    loop.timing.phase = 0.5;
    once.timing.phase = 0.5;
    try t.expectEqual(@as(f64, 0.75), try time(&loop, 1));
    try t.expectEqual(@as(f64, 0.75), try time(&once, 1));
    loop.timing.phase = -0.25;
    once.timing.phase = -0.25;
    try t.expectEqual(@as(f64, 0.75), try time(&loop, 0));
    try t.expectEqual(@as(f64, 0), try time(&once, 0.5));
    try t.expectEqual(@as(f64, 0.25), try time(&once, 2));
    // Delays shift stage-local timing; zero duration flips at its delay.
    var delayed: animation.Track = .{ .target = 1, .timing = .{ .delay_seconds = 1, .duration_seconds = 2 }, .property = .{ .opacity = &keys } };
    try t.expectEqual(@as(f64, 0), try time(&delayed, 0.5));
    try t.expectEqual(@as(f64, 0.5), try time(&delayed, 2));
    try t.expectEqual(@as(f64, 1), try time(&delayed, 4));
    delayed.timing.duration_seconds = 0;
    try t.expectEqual(@as(f64, 0), try time(&delayed, 0.5));
    try t.expectEqual(@as(f64, 1), try time(&delayed, 1));
    try t.expectError(error.InvalidTiming, time(&loop, -1));
    try t.expectError(error.InvalidTiming, time(&loop, std.math.inf(f64)));
    var bad: animation.Track = .{ .target = 1, .timing = .{ .duration_seconds = -1 }, .property = .{ .opacity = &keys } };
    try t.expectError(error.InvalidTiming, time(&bad, 1));
    // Channel selection follows sequential stage-0 tracks and holds stage>=1 pre-trigger.
    const first: animation.Track = .{ .target = 1, .timing = .{ .delay_seconds = 0, .duration_seconds = 1 }, .property = .{ .opacity = &keys } };
    const second: animation.Track = .{ .target = 1, .timing = .{ .delay_seconds = 1, .duration_seconds = 2 }, .property = .{ .opacity = &keys } };
    const staged: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 1 }, .property = .{ .opacity = &keys } };
    const seq = [_]*const animation.Track{ &first, &second, &staged };
    try t.expectEqual(@as(f64, 0.5), (try activeTrack(&seq, 0.5)).?.at);
    try t.expectEqual(&second, (try activeTrack(&seq, 2)).?.track);
    try t.expectEqual(@as(f64, 0.5), (try activeTrack(&seq, 2)).?.at);
    const future = [_]*const animation.Track{&staged};
    try t.expectEqual(@as(f64, 0), (try activeTrack(&future, 5)).?.at);
    // Active track selection follows the phase-shifted active window.
    const lead: animation.Track = .{ .target = 1, .timing = .{ .delay_seconds = 2, .duration_seconds = 4, .phase = 0.5 }, .property = .{ .opacity = &keys } };
    const early_lead = (try activeTrack(&.{&lead}, 1)).?;
    try t.expectEqual(@as(f64, 0.25), early_lead.at);
}

test "linear discrete and spline keys follow SMIL interpolation" {
    const keys = [_]animation.ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 0.25, .value = 1 }, .{ .time = 1, .value = 4 } };
    try t.expectEqual(@as(f64, 0.5), scalar(&keys, .linear, 0.125));
    try t.expectEqual(@as(f64, 2.5), scalar(&keys, .linear, 0.625));
    try t.expectEqual(@as(f64, 4), scalar(&keys, .linear, 1));
    // A discrete key holds until the next key time, which shows its own value.
    try t.expectEqual(@as(f64, 0), scalar(&keys, .discrete, 0.2));
    try t.expectEqual(@as(f64, 1), scalar(&keys, .discrete, 0.25));
    try t.expectEqual(@as(f64, 4), scalar(&keys, .discrete, 1));
    // The identity curve and its mirror image bracket linear progress.
    const identity: animation.Spline = .{ .x1 = 0, .y1 = 0, .x2 = 1, .y2 = 1 };
    try t.expectApproxEqAbs(@as(f64, 0.37), eased(identity, 0.37), 1e-12);
    const ease_in: animation.Spline = .{ .x1 = 0.42, .y1 = 0, .x2 = 1, .y2 = 1 };
    const ease_out: animation.Spline = .{ .x1 = 0, .y1 = 0, .x2 = 0.58, .y2 = 1 };
    try t.expect(eased(ease_in, 0.5) < 0.5 and eased(ease_out, 0.5) > 0.5);
    try t.expectApproxEqAbs(eased(ease_in, 0.3), 1 - eased(ease_out, 0.7), 1e-12);
    try t.expectApproxEqAbs(@as(f64, 0.5) + 0.5 * eased(ease_in, 0.5), scalar(&.{ .{ .time = 0, .value = 0.5 }, .{ .time = 1, .value = 1 } }, .{ .spline = ease_in }, 0.5), 1e-12);
}

test "colors paths and transforms interpolate their components" {
    const colors = [_]animation.ColorKey{ .{ .time = 0, .value = .{ .r = 1, .a = 0.2 } }, .{ .time = 1, .value = .{ .b = 1, .a = 0.6 } } };
    const mixed = color(&colors, .linear, 0.25);
    inline for (.{ "r", "g", "b", "a" }, .{ 0.75, 0, 0.25, 0.3 }) |channel, expected|
        try t.expectApproxEqAbs(@as(f64, expected), @field(mixed, channel), 1e-15);
    const first = Path.View.literal(&.{ .{ .move = .zero }, .{ .cubic = .{ .c1 = .{ .x = 0, .y = 4 }, .c2 = .{ .x = 4, .y = 4 }, .end = .{ .x = 4, .y = 0 } } }, .close });
    const last = Path.View.literal(&.{ .{ .move = .{ .x = 2, .y = 2 } }, .{ .cubic = .{ .c1 = .{ .x = 2, .y = 8 }, .c2 = .{ .x = 8, .y = 8 }, .end = .{ .x = 8, .y = 2 } } }, .close });
    var shape = Path.init(t.allocator);
    defer shape.deinit();
    try path(&shape, &.{ .{ .time = 0, .value = first }, .{ .time = 1, .value = last } }, .linear, 0.5);
    try t.expectEqual(g.Point{ .x = 1, .y = 1 }, shape.segments.get(0).move);
    try t.expectEqual(g.Point{ .x = 6, .y = 1 }, shape.segments.get(1).cubic.end);
    try t.expect(shape.segments.get(2) == .close);
    const rotate: animation.Track = .{ .target = 1, .property = .{ .rotate = .{ .center = .{ .x = 10, .y = 0 }, .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = std.math.pi } } } } };
    const turned = (try transform(t.allocator, &rotate, 0.5)).?.apply(.{ .x = 20, .y = 0 });
    try t.expectApproxEqAbs(@as(f64, 10), turned.x, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 10), turned.y, 1e-12);
    const route = Path.View.literal(&.{ .{ .move = .zero }, .{ .line = .{ .x = 0, .y = 8 } } });
    const moving: animation.Track = .{ .target = 1, .property = .{ .motion = .{ .path = route, .rotate = .auto } } };
    const placed = (try transform(t.allocator, &moving, 0.25)).?;
    try t.expectApproxEqAbs(@as(f64, 2), placed.apply(.zero).y, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 2), placed.apply(.{ .x = 1, .y = 0 }).y - 1, 1e-12);
    const opacity: animation.Track = .{ .target = 1, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } };
    try t.expect(try transform(t.allocator, &opacity, 0.5) == null);
}

test "morph snapshots retain common sweeps and pair the controls of unlike spans" {
    var a = try Path.arcs.arc(t.allocator, .zero, 5, 0.1, 0.8);
    defer a.deinit();
    var b = try Path.arcs.arc(t.allocator, .zero, 500, 0.1, 0.8);
    defer b.deinit();
    var c = try Path.arcs.arc(t.allocator, .zero, 800, 0.1, -1.5);
    defer c.deinit();
    const keys = [_]animation.PathKey{
        .{ .time = 0, .value = a.segments.view() }, .{ .time = 0.5, .value = b.segments.view() }, .{ .time = 1, .value = c.segments.view() },
    };
    var equal = Path.init(t.allocator);
    defer equal.deinit();
    try path(&equal, &keys, .linear, 0.25);
    try t.expect(equal.open and equal.hasArcs());
    try t.expectApproxEqAbs(@as(f64, 252.5), equal.segments.get(1).arc.radius().?, 1e-12);
    try Path.validateSegments(equal.segments.view(), false);
    var mixed = Path.init(t.allocator);
    defer mixed.deinit();
    try path(&mixed, &keys, .linear, 0.75);
    const n = try animation.morphCount(&keys, 1);
    try t.expect(n > 1);
    try t.expectEqual(n, mixed.segmentCount());
    for (0..n) |i| {
        const p = b.segments.get(1).arc.cubicPiece(i, n);
        const q = c.segments.get(1).arc.cubicPiece(i, n);
        const span = mixed.segments.get(i + 1).cubic;
        try t.expectEqual(p.p1.lerp(q.p1, 0.5), span.c1);
        try t.expectEqual(p.p2.lerp(q.p2, 0.5), span.c2);
        try t.expectEqual(p.p3.lerp(q.p3, 0.5), span.end);
    }
    try t.expectEqual(mixed.current.?, mixed.segments.get(n).cubic.end);
}
