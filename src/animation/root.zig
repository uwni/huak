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
pub const PathKey = Key(Path.View);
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

    pub fn validateFor(self: Easing, instant: bool) Error!void {
        try self.validate();
        if (instant and self != .linear) return error.InvalidEasing;
    }
};
pub const Rotation = struct { center: g.Point = .zero, keys: []const ScalarKey };
pub const Motion = struct {
    path: Path.View,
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

    /// Whether a property supports zero-duration instant transitions after load
    /// (encoded as SMIL `<set>` or CSS `0s linear forwards`).
    pub fn supportsInstant(tag: std.meta.Tag(Property)) bool {
        return switch (tag) {
            .opacity, .fill, .stroke, .stroke_width, .path => true,
            .translate, .rotate, .scale, .motion => false,
        };
    }

    pub fn validate(self: Property, instant: bool) Error!void {
        switch (self) {
            .translate, .scale => |keys| {
                try times(g.Point, keys, instant);
                for (keys) |key| if (!key.value.isFinite()) return error.NonFinite;
            },
            .rotate => |rotation| {
                if (!rotation.center.isFinite()) return error.NonFinite;
                try scalars(rotation.keys, instant);
            },
            .opacity => |keys| {
                try scalars(keys, instant);
                for (keys) |key| try validateOpacity(key.value);
            },
            .stroke_width => |keys| {
                try scalars(keys, instant);
                for (keys) |key| try validateWidth(key.value);
            },
            .fill, .stroke => |keys| {
                try times(DisplayList.Color, keys, instant);
                for (keys) |key| if (!key.value.valid()) return error.InvalidColor;
            },
            .path => |keys| {
                try times(Path.View, keys, instant);
                for (keys) |key| {
                    try Path.validateSegments(key.value, false);
                    if (!instant and !sameTopology(keys[0].value, key.value)) return error.IncompatiblePaths;
                }
            },
            .motion => |motion| {
                try Path.validateSegments(motion.path, false);
                try scalars(motion.keys, instant);
                for (motion.keys) |key| if (key.value < 0 or key.value > 1) return error.InvalidMotion;
            },
        }
    }
};
pub const Timing = struct {
    /// 0 plays at document start; 1..stage_count-1 wait for that trigger.
    stage: u32 = 0,
    /// Seconds after this track's stage starts.
    delay_seconds: f64 = 0,
    /// Duration in seconds. Zero sets the value immediately at start time.
    duration_seconds: f64 = 1,
    repeat: bool = false,
    /// Share of a cycle, in [-1, 1], by which the track runs ahead of its own
    /// start. A loop shifts cyclically. A single run with a negative phase
    /// starts late and shows its first keys until then.
    phase: f64 = 0,

    pub const Window = struct {
        /// Effective stage-local start time (>= 0) accounting for delay and phase.
        start: f64,
        /// Effective stage-local end time (`+inf` when `repeat`).
        end: f64,
    };

    /// Seconds after this track's stage starts at which the first cycle begins,
    /// negative when the track starts partway through a cycle. This is SMIL's
    /// stage-relative `begin` offset and CSS's `animation-delay`.
    pub fn startSeconds(self: Timing) f64 {
        const ahead = if (self.repeat) self.phase - @floor(self.phase) else self.phase;
        const shift = if (ahead == 0) 0 else -ahead * self.duration_seconds;
        return self.delay_seconds + shift;
    }

    /// Stage-local active interval `[start, end)` occupied for `t >= 0`,
    /// accounting for both `delay_seconds` and `phase`.
    pub fn activeWindow(self: Timing) Window {
        if (self.duration_seconds == 0) return .{ .start = self.delay_seconds, .end = self.delay_seconds };
        const begin = self.startSeconds();
        const start = @max(0.0, begin);
        if (self.repeat) return .{ .start = start, .end = std.math.inf(f64) };
        return .{ .start = start, .end = @max(start, begin + self.duration_seconds) };
    }

    /// Whether two validated timings occupy overlapping active time within the
    /// same trigger stage. Sequential touching intervals and tracks in
    /// different stages do not conflict.
    pub fn conflicts(a: Timing, b: Timing) bool {
        if (a.stage != b.stage) return false;
        const wa = a.activeWindow();
        const wb = b.activeWindow();
        const a_instant = wa.start == wa.end;
        const b_instant = wb.start == wb.end;
        if (a_instant and b_instant) return wa.start == wb.start;
        if (a_instant) return wa.start >= wb.start and wa.start < wb.end;
        if (b_instant) return wb.start >= wa.start and wb.start < wa.end;
        return wa.start < wb.end and wb.start < wa.end;
    }

    /// Chronological order by trigger stage, then effective stage-local start.
    pub fn precedes(a: Timing, b: Timing) bool {
        return a.stage < b.stage or (a.stage == b.stage and a.activeWindow().start < b.activeWindow().start);
    }

    /// Validate an unplaced clip's timing against its property (before its
    /// final stage and delay are fixed on a timeline).
    pub fn validateForClip(self: Timing, property: std.meta.Tag(Property)) Error!void {
        if (!std.math.isFinite(self.duration_seconds) or self.duration_seconds < 0) return error.InvalidTiming;
        if (!std.math.isFinite(self.delay_seconds) or self.delay_seconds < 0) return error.InvalidTiming;
        if (self.repeat and self.duration_seconds <= 0) return error.InvalidTiming;
        if (!std.math.isFinite(self.phase) or self.phase < -1 or self.phase > 1) return error.InvalidPhase;
        if (self.duration_seconds == 0) {
            if (self.phase != 0) return error.InvalidPhase;
            if (!Property.supportsInstant(property)) return error.InvalidTiming;
        }
    }

    /// Validate a placed track's timing against its property: zero-duration
    /// instant transitions are only valid after document load (`stage > 0` or
    /// `delay_seconds > 0`).
    pub fn validateFor(self: Timing, property: std.meta.Tag(Property)) Error!void {
        try self.validateForClip(property);
        if (self.duration_seconds == 0 and self.stage == 0 and self.delay_seconds == 0) return error.InvalidTiming;
    }
};
pub const Fallback = enum { start, end };
pub const Track = struct {
    target: u64,
    property: Property,
    timing: Timing = .{},
    easing: Easing = .linear,
    /// An SVG output hint: write this track as SMIL even when stage == 0
    /// (for browsers lacking a CSS property such as `d`).
    smil: bool = false,
    /// Static SVG presentation when CSS animation is disabled.
    fallback: Fallback = .start,

    /// Validate easing and keyframe values after header and conflict checks.
    pub fn validateBody(self: *const Track) Error!void {
        const instant = self.timing.duration_seconds == 0;
        try self.easing.validateFor(instant);
        try self.property.validate(instant);
    }
};

/// Whether two validated tracks occupy overlapping active time within the same
/// target, property and trigger stage.
pub fn tracksConflict(a: *const Track, b: *const Track) bool {
    if (a.target != b.target) return false;
    if (std.meta.activeTag(a.property) != std.meta.activeTag(b.property)) return false;
    return Timing.conflicts(a.timing, b.timing);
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
        if (track.timing.stage >= self.stage_count) return error.InvalidTiming;
        try track.timing.validateFor(std.meta.activeTag(track.property));
    }

    pub fn validate(self: Animation) Error!void {
        if (self.stage_count == 0) return error.InvalidTiming;
        for (self.tracks, 0..) |*track, index| {
            try self.validateTrackHeader(track);
            for (self.tracks[0..index]) |*previous| {
                if (tracksConflict(previous, track)) return error.ConflictingTracks;
            }
            try track.validateBody();
        }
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

fn times(comptime T: type, keys: []const Key(T), instant: bool) Error!void {
    if (keys.len < 2 or (instant and keys.len != 2) or keys[0].time != 0 or keys[keys.len - 1].time != 1) return error.InvalidKeys;
    for (keys, 0..) |key, index| {
        if (!std.math.isFinite(key.time) or key.time < 0 or key.time > 1) return error.InvalidKeys;
        if (index > 0 and keys[index - 1].time >= key.time) return error.InvalidKeys;
    }
}
fn scalars(keys: []const ScalarKey, instant: bool) Error!void {
    try times(f64, keys, instant);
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
pub fn sameTopology(a: Path.View, b: Path.View) bool {
    if (a.len != b.len) return false;
    for (0..a.len) |i| {
        const left = a.tag(i);
        const right = b.tag(i);
        // Curved spans morph through corresponding control polygons.
        if ((left == .arc or left == .cubic) and (right == .arc or right == .cubic)) continue;
        if (left != right) return false;
    }
    return true;
}

/// The same slot must map to the same number of cubic commands at every
/// key. A smaller arc may therefore need the subdivision of a larger one.
pub fn morphCount(keys: []const PathKey, index: usize) !usize {
    var count: usize = 1;
    for (keys) |key| {
        if (key.value.tag(index) == .arc) count = @max(count, try key.value.payload(index, .arc).cubicCount(g.curve_tolerance));
    }
    return count;
}

test {
    _ = @import("root_test.zig");
}
