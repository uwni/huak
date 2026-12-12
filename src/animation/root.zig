//! Borrowed animation tracks, renderer-independent except for an SVG encoding
//! hint. Times are normalized to [0, 1]; lengths and angles use the geometry
//! core's units and radians.
const std = @import("std");
const g = @import("../drawing/geometry.zig");
const DisplayList = @import("../drawing/DisplayList.zig");
const Path = @import("../drawing/path/Path.zig");

pub fn Key(comptime T: type) type {
    return struct { time: f64, value: T };
}
pub const ScalarKey = Key(f64);
pub const PointKey = Key(g.Point);
pub const ColorKey = Key(DisplayList.Color);
pub const PathKey = Key([]const Path.Segment);
pub const Spline = struct { x1: f64, y1: f64, x2: f64, y2: f64 };
pub const Easing = union(enum) {
    linear,
    discrete,
    spline: Spline,

    pub fn validate(self: Easing) Error!void {
        if (self == .spline) {
            const s = self.spline;
            for ([_]f64{ s.x1, s.y1, s.x2, s.y2 }) |value| if (!std.math.isFinite(value) or value < 0 or value > 1) return error.InvalidEasing;
        }
    }
};
pub const Rotation = struct { center: g.Point = .zero, keys: []const ScalarKey };
pub const Motion = struct {
    path: []const Path.Segment,
    rotate: enum { none, auto, auto_reverse } = .none,
    /// Fractions of motion path length, not Bezier curve parameter values.
    keys: []const ScalarKey = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } },
};
pub const Property = union(enum) {
    translate: []const PointKey,
    rotate: Rotation,
    scale: []const PointKey,
    opacity: []const ScalarKey,
    fill: []const ColorKey,
    stroke: []const ColorKey,
    stroke_width: []const ScalarKey,
    path: []const PathKey,
    motion: Motion,

    /// Whether a property animates a single path's paint or geometry directly
    /// (and therefore cannot target a resolved physical-nib stroke).
    pub fn targetsPath(tag: std.meta.Tag(Property)) bool {
        return switch (tag) {
            .fill, .stroke, .stroke_width, .path => true,
            .translate, .rotate, .scale, .opacity, .motion => false,
        };
    }

    pub fn validate(self: Property) Error!void {
        switch (self) {
            .translate, .scale => |keys| {
                try times(g.Point, keys);
                for (keys) |key| if (!key.value.isFinite()) return error.NonFinite;
            },
            .rotate => |rotation| {
                if (!rotation.center.isFinite()) return error.NonFinite;
                try scalars(rotation.keys);
            },
            .opacity => |keys| {
                try scalars(keys);
                for (keys) |key| try validateOpacity(key.value);
            },
            .stroke_width => |keys| {
                try scalars(keys);
                for (keys) |key| try validateWidth(key.value);
            },
            .fill, .stroke => |keys| {
                try times(DisplayList.Color, keys);
                for (keys) |key| if (!key.value.valid()) return error.InvalidColor;
            },
            .path => |keys| {
                try times([]const Path.Segment, keys);
                for (keys) |key| {
                    try validatePath(key.value);
                    if (!sameTopology(keys[0].value, key.value)) return error.IncompatiblePaths;
                }
            },
            .motion => |motion| {
                try validatePath(motion.path);
                try scalars(motion.keys);
                for (motion.keys) |key| if (key.value < 0 or key.value > 1) return error.InvalidMotion;
            },
        }
    }
};
pub const Track = struct {
    target: u64,
    property: Property,
    /// 0 plays at document start; 1..stage_count-1 wait for that trigger.
    stage: u32 = 0,
    /// Seconds after this track's stage starts.
    delay_seconds: f64 = 0,
    /// Duration in seconds. Zero sets the value immediately at start time.
    duration_seconds: f64 = 1,
    repeat: bool = false,
    easing: Easing = .linear,
    /// Share of a cycle, in [-1, 1], by which the track runs ahead of its own
    /// start. A loop shifts cyclically. A single run with a negative phase
    /// starts late and shows its first keys until then.
    phase: f64 = 0,
    /// An SVG output hint: write this track as SMIL even when stage == 0
    /// (for browsers lacking a CSS property such as `d`).
    smil: bool = false,

    /// Whether this track only establishes a static value at document load
    /// (stage 0, zero delay, zero duration) and therefore needs no animation
    /// element once its final key is written into the base attribute.
    pub fn isStaticSetup(self: *const Track) bool {
        return self.stage == 0 and self.delay_seconds == 0 and self.duration_seconds == 0;
    }

    /// Seconds after this track's stage starts at which the first cycle begins,
    /// negative when the track starts partway through a cycle. This is SMIL's
    /// stage-relative `begin` offset and CSS's `animation-delay`.
    pub fn startSeconds(self: *const Track) f64 {
        const ahead = if (self.repeat) self.phase - @floor(self.phase) else self.phase;
        const shift = if (ahead == 0) 0 else -ahead * self.duration_seconds;
        return self.delay_seconds + shift;
    }

    pub const Window = struct {
        /// Effective stage-local start time (>= 0) accounting for delay and phase.
        start: f64,
        /// Effective stage-local end time (`+inf` when `repeat`).
        end: f64,
    };

    /// Stage-local active interval `[start, end)` occupied by this track for
    /// `t >= 0`, accounting for both `delay_seconds` and `phase`.
    pub fn activeWindow(self: *const Track) Window {
        if (self.duration_seconds == 0) return .{ .start = self.delay_seconds, .end = self.delay_seconds };
        const begin = self.startSeconds();
        const start = @max(0.0, begin);
        if (self.repeat) return .{ .start = start, .end = std.math.inf(f64) };
        return .{ .start = start, .end = @max(start, begin + self.duration_seconds) };
    }

    pub fn validateTiming(self: *const Track) Error!void {
        return (Timing{
            .delay_seconds = self.delay_seconds,
            .duration_seconds = self.duration_seconds,
            .repeat = self.repeat,
            .phase = self.phase,
        }).validate();
    }

    /// Validate timing, easing and keyframe values after collection-level target checks.
    pub fn validateProperties(self: *const Track) Error!void {
        try self.validateTiming();
        try self.easing.validate();
        try self.property.validate();
    }
};

pub const Timing = struct {
    delay_seconds: f64 = 0,
    duration_seconds: f64 = 1,
    repeat: bool = false,
    phase: f64 = 0,

    pub fn validate(self: Timing) Error!void {
        if (!std.math.isFinite(self.duration_seconds) or self.duration_seconds < 0) return error.InvalidTiming;
        if (!std.math.isFinite(self.delay_seconds) or self.delay_seconds < 0) return error.InvalidTiming;
        if (self.repeat and self.duration_seconds <= 0) return error.InvalidTiming;
        if (!std.math.isFinite(self.phase) or self.phase < -1 or self.phase > 1) return error.InvalidPhase;
        if (self.duration_seconds == 0 and self.phase != 0) return error.InvalidPhase;
    }
};

/// Whether two validated tracks occupy overlapping active time within the same
/// target, property and trigger stage. Sequential touching intervals and tracks
/// in different stages do not conflict.
pub fn tracksConflict(a: *const Track, b: *const Track) bool {
    if (a.target != b.target or a.stage != b.stage) return false;
    if (std.meta.activeTag(a.property) != std.meta.activeTag(b.property)) return false;
    const wa = a.activeWindow();
    const wb = b.activeWindow();
    const a_instant = wa.start == wa.end;
    const b_instant = wb.start == wb.end;
    if (a_instant and b_instant) return wa.start == wb.start;
    if (a_instant) return wa.start >= wb.start and wa.start < wb.end;
    if (b_instant) return wb.start >= wa.start and wb.start < wa.end;
    return wa.start < wb.end and wb.start < wa.end;
}

pub const Animation = struct {
    /// Number of trigger stages. Stage 0 starts at document load; stages
    /// 1..stage_count-1 wait for external triggers.
    stage_count: u32 = 1,
    /// For one target, transform channels compose from outer to inner in the
    /// order their properties first appear in this array.
    tracks: []const Track,

    pub fn validateTrackHeader(self: Animation, track: *const Track) Error!void {
        if (track.target == 0) return error.InvalidTarget;
        if (track.stage >= self.stage_count) return error.InvalidTiming;
        try track.validateTiming();
    }

    pub fn validate(self: Animation) Error!void {
        try self.validateTiming();
        for (self.tracks, 0..) |*track, index| {
            try self.validateTrackHeader(track);
            for (self.tracks[0..index]) |*previous| {
                if (tracksConflict(previous, track)) return error.ConflictingTracks;
            }
            try track.validateProperties();
        }
    }

    pub fn validateTiming(self: Animation) Error!void {
        if (self.stage_count == 0) return error.InvalidTiming;
    }
};

pub const Error = error{
    InvalidTiming,
    InvalidPhase,
    InvalidTarget,
    InvalidKeys,
    InvalidEasing,
    ConflictingTracks,
    NonFinite,
    InvalidOpacity,
    InvalidWidth,
    InvalidColor,
    InvalidMotion,
    InvalidPath,
    IncompatiblePaths,
};

fn times(comptime T: type, keys: []const Key(T)) Error!void {
    if (keys.len < 2 or keys[0].time != 0 or keys[keys.len - 1].time != 1) return error.InvalidKeys;
    for (keys, 0..) |key, index| {
        if (!std.math.isFinite(key.time) or key.time < 0 or key.time > 1) return error.InvalidKeys;
        if (index > 0 and keys[index - 1].time >= key.time) return error.InvalidKeys;
    }
}
fn scalars(keys: []const ScalarKey) Error!void {
    try times(f64, keys);
    for (keys) |key| if (!std.math.isFinite(key.value)) return error.NonFinite;
}
pub fn validateOpacity(value: f64) Error!void {
    if (!std.math.isFinite(value)) return error.NonFinite;
    if (value < 0 or value > 1) return error.InvalidOpacity;
}
pub fn validateWidth(value: f64) Error!void {
    if (!std.math.isFinite(value)) return error.NonFinite;
    if (value < 0) return error.InvalidWidth;
}
pub fn validatePath(segments: []const Path.Segment) Error!void {
    return Path.validateSegments(segments, false);
}
pub fn sameTopology(a: []const Path.Segment, b: []const Path.Segment) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return true;
}

test "animation retains typed object tracks with continuous times and radian angles" {
    const tracks = [_]Track{
        .{ .target = 1, .duration_seconds = 2, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 100, .y = 30 } } } } },
        .{ .target = 1, .duration_seconds = 2, .property = .{ .rotate = .{ .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = std.math.pi } } } }, .easing = .{ .spline = .{ .x1 = 0.4, .y1 = 0, .x2 = 0.6, .y2 = 1 } } },
    };
    try (Animation{ .tracks = &tracks }).validate();
}

test "invalid keys conflicts opacity easing stages and path topology fail explicitly" {
    var track: Track = .{ .target = 1, .duration_seconds = 2, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } };
    var animation: Animation = .{ .tracks = &.{track} };
    try animation.validate();
    animation.tracks = &.{ track, track };
    try std.testing.expectError(error.ConflictingTracks, animation.validate());
    // Sequential touching tracks and tracks in different stages do not conflict.
    var next_seq = track;
    next_seq.delay_seconds = 2;
    try (Animation{ .tracks = &.{ track, next_seq } }).validate();
    var next_stage = track;
    next_stage.stage = 1;
    try (Animation{ .stage_count = 2, .tracks = &.{ track, next_stage } }).validate();
    try std.testing.expectError(error.InvalidTiming, (Animation{ .stage_count = 1, .tracks = &.{next_stage} }).validate());
    track.property.opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 0.5, .value = 1 } };
    animation.tracks = &.{track};
    try std.testing.expectError(error.InvalidKeys, animation.validate());
    track.property.opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 2 } };
    animation.tracks = &.{track};
    try std.testing.expectError(error.InvalidOpacity, animation.validate());
    const a = [_]Path.Segment{ .{ .move = .zero }, .{ .line = .{ .x = 5, .y = 5 } } };
    const b = [_]Path.Segment{ .{ .move = .zero }, .{ .cubic = .{ .c1 = .zero, .c2 = .zero, .end = .{ .x = 5, .y = 5 } } } };
    animation.tracks = &.{.{ .target = 2, .property = .{ .path = &.{ .{ .time = 0, .value = &a }, .{ .time = 1, .value = &b } } } }};
    try std.testing.expectError(error.IncompatiblePaths, animation.validate());
}

fn expectValidationError(expected: Error, animation: Animation) !void {
    try std.testing.expectError(expected, animation.validate());
}

test "animation validation preserves diagnostic source order" {
    const valid: Track = .{ .target = 1, .duration_seconds = 1, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } } } };
    const invalid_keys: Track = .{ .target = 2, .duration_seconds = 1, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 0.5, .value = 1 } } } };
    try expectValidationError(error.InvalidTiming, .{ .stage_count = 0, .tracks = &.{invalid_keys} });
    var bad_dur = valid;
    bad_dur.duration_seconds = -1;
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{bad_dur} });
    bad_dur.duration_seconds = std.math.nan(f64);
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{bad_dur} });
    bad_dur.duration_seconds = 0;
    bad_dur.repeat = true;
    try expectValidationError(error.InvalidTiming, .{ .tracks = &.{bad_dur} });
    var invalid = invalid_keys;
    invalid.target = 0;
    try expectValidationError(error.InvalidTarget, .{ .tracks = &.{invalid} });
    try expectValidationError(error.InvalidKeys, .{ .tracks = &.{ valid, invalid_keys } });
    invalid.target = 1;
    try expectValidationError(error.ConflictingTracks, .{ .tracks = &.{ valid, invalid } });
    try expectValidationError(error.InvalidKeys, .{ .tracks = &.{ invalid_keys, invalid_keys } });
    invalid.easing = .{ .spline = .{ .x1 = -1, .y1 = 0, .x2 = 1, .y2 = 1 } };
    try expectValidationError(error.InvalidEasing, .{ .tracks = &.{invalid} });
    const cases = [_]struct { property: Property, expected: Error }{
        .{ .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = std.math.inf(f64), .y = 0 } } } }, .expected = error.NonFinite },
        .{ .property = .{ .scale = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 0, .y = std.math.nan(f64) } } } }, .expected = error.NonFinite },
        .{ .property = .{ .rotate = .{ .center = .{ .x = std.math.nan(f64), .y = 0 }, .keys = &.{} } }, .expected = error.NonFinite },
        .{ .property = .{ .opacity = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 2 } } }, .expected = error.InvalidOpacity },
        .{ .property = .{ .stroke_width = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = -1 } } }, .expected = error.InvalidWidth },
        .{ .property = .{ .fill = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .r = 2 } } } }, .expected = error.InvalidColor },
        .{ .property = .{ .stroke = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .a = std.math.nan(f64) } } } }, .expected = error.InvalidColor },
        .{ .property = .{ .path = &.{ .{ .time = 0, .value = &.{} }, .{ .time = 1, .value = &.{} } } }, .expected = error.InvalidPath },
        .{ .property = .{ .path = &.{ .{ .time = 0, .value = &.{.{ .move = .zero }} }, .{ .time = 1, .value = &.{ .{ .move = .zero }, .close } } } }, .expected = error.IncompatiblePaths },
        .{ .property = .{ .motion = .{ .path = &.{} } }, .expected = error.InvalidPath },
        .{ .property = .{ .motion = .{ .path = &.{.{ .move = .zero }}, .keys = &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 2 } } } }, .expected = error.InvalidMotion },
    };
    for (cases) |case| try expectValidationError(case.expected, .{ .tracks = &.{.{ .target = 1, .property = case.property }} });
}

test "phases start tracks partway through a loop or late in a single run" {
    const keys = [_]ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } };
    var loop: Track = .{ .target = 1, .duration_seconds = 4, .repeat = true, .property = .{ .opacity = &keys }, .phase = 0.25 };
    var once: Track = .{ .target = 1, .duration_seconds = 4, .repeat = false, .property = .{ .opacity = &keys }, .phase = 0.25 };
    try std.testing.expectEqual(@as(f64, -1), loop.startSeconds());
    try std.testing.expectEqual(@as(f64, -1), once.startSeconds());
    // A loop shifts cyclically; a single run starts a quarter cycle late.
    loop.phase = -0.25;
    once.phase = -0.25;
    try std.testing.expectEqual(@as(f64, -3), loop.startSeconds());
    try std.testing.expectEqual(@as(f64, 1), once.startSeconds());
    once.delay_seconds = 2;
    try std.testing.expectEqual(@as(f64, 3), once.startSeconds());
    loop.phase = 1;
    once.phase = 1;
    once.delay_seconds = 0;
    try std.testing.expectEqual(@as(f64, 0), loop.startSeconds());
    try std.testing.expectEqual(@as(f64, -4), once.startSeconds());
    try loop.validateProperties();
    for ([_]f64{ 1.5, -1.01, std.math.nan(f64), std.math.inf(f64) }) |phase| {
        loop.phase = phase;
        try std.testing.expectError(error.InvalidPhase, loop.validateProperties());
    }
    // Single-run phase shifts the active conflict window `[start, end)`.
    const late: Track = .{ .target = 1, .delay_seconds = 0, .duration_seconds = 4, .phase = -0.25, .property = .{ .opacity = &keys } }; // [1, 5)
    const early_ok: Track = .{ .target = 1, .delay_seconds = 0, .duration_seconds = 1, .property = .{ .opacity = &keys } }; // [0, 1)
    const overlap: Track = .{ .target = 1, .delay_seconds = 4, .duration_seconds = 2, .property = .{ .opacity = &keys } }; // [4, 6)
    const after_ok: Track = .{ .target = 1, .delay_seconds = 5, .duration_seconds = 2, .property = .{ .opacity = &keys } }; // [5, 7)
    try (Animation{ .tracks = &.{ early_ok, late, after_ok } }).validate();
    try std.testing.expectError(error.ConflictingTracks, (Animation{ .tracks = &.{ late, overlap } }).validate());
}
