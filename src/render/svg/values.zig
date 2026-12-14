//! Values shared by the SVG animation encoders: Typst's number policy, 8-bit
//! colors, path data and channel-wide variation checks that let constant
//! attributes stay static without single-track special cases.
const std = @import("std");
const animation = @import("../../animation/root.zig");
const g = @import("../../drawing/geometry.zig");
const DisplayList = @import("../../drawing/DisplayList.zig");
const Path = @import("../../drawing/path/Path.zig");

/// Radix for base-36 content-hash identifiers (`huak-k…`, `huak-a…`, `huak-e…`).
pub const id_radix = 36;

/// Typst's SVG number policy: round to nine decimal places and print the
/// shortest form, with -0 as 0. Values too large to scale keep their digits.
const svg_decimal_scale: f64 = 1e9;

pub fn number(value: f64) f64 {
    const scaled = @round(value * svg_decimal_scale) / svg_decimal_scale;
    const rounded = if (std.math.isFinite(scaled)) scaled else value;
    return if (rounded == 0) 0 else rounded;
}

/// Formats a non-negative duration without rounding tiny positive values down to 0.
pub fn duration(seconds: f64) f64 {
    const rounded = number(seconds);
    return if (rounded > 0) rounded else seconds;
}

pub fn degrees(value: f64) !f64 {
    const result = std.math.radiansToDegrees(value);
    if (!std.math.isFinite(result)) return error.NonFinite;
    return result;
}

pub fn channel(value: f64) u8 {
    return @intFromFloat(DisplayList.Color.level(value));
}

pub fn color(out: *std.Io.Writer, value: DisplayList.Color) !void {
    try out.print("rgb({d},{d},{d})", .{ channel(value.r), channel(value.g), channel(value.b) });
}

/// One count per source slot, shared by every key in an animated d value.
/// Purely polynomial tracks and unrelated properties allocate nothing.
pub fn morphLayout(allocator: std.mem.Allocator, property: animation.Property) ![]usize {
    if (property != .path) return &.{};
    const keys = property.path;
    var layout: []usize = &.{};
    errdefer allocator.free(layout);
    for (keys) |key| {
        for (key.value) |segment| if (segment == .arc) {
            layout = try allocator.alloc(usize, keys[0].value.len);
            var size: usize = 0;
            for (layout, 0..) |*count, i| {
                count.* = try animation.morphCount(keys, i);
                if (count.* > Path.max_segments - size) return error.GeometryWorkLimit;
                size += count.*;
            }
            return layout;
        };
    }
    return layout;
}

pub fn pathData(out: *std.Io.Writer, segments: []const Path.Segment, layout: []const usize) !void {
    for (segments, 0..) |segment, index| switch (segment) {
        .move => |point| try out.print("M {d} {d} ", .{ number(point.x), number(point.y) }),
        .line => |point| try out.print("L {d} {d} ", .{ number(point.x), number(point.y) }),
        .cubic, .arc => {
            const span = Path.Curve.explicitAt(segments, index) orelse return error.InvalidPath;
            // A stationary shape or motion route has no command matching
            // constraints. SVG supports oriented circular arcs directly.
            if (layout.len == 0 and span == .arc) {
                const a = span.arc;
                if (a.radius()) |r| {
                    try out.print("A {d} {d} 0 0 {d} {d} {d} ", .{ number(r), number(r), @intFromBool(a.circleCCW()), number(a.end.x), number(a.end.y) });
                    continue;
                }
            }
            const n = if (layout.len > 0) layout[index] else if (span == .arc) try span.arc.cubicCount(g.curve_tolerance) else 1;
            for (0..n) |i| {
                const curve = span.cubicPiece(i, n);
                if (!curve.isFinite()) return error.NonFinite;
                try out.print("C {d} {d} {d} {d} {d} {d} ", .{ number(curve.p1.x), number(curve.p1.y), number(curve.p2.x), number(curve.p2.y), number(curve.p3.x), number(curve.p3.y) });
            }
        },
        .close => try out.writeAll("Z "),
    };
}

pub fn sameSegments(a: []const Path.Segment, b: []const Path.Segment) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| if (!std.meta.eql(left, right)) return false;
    return true;
}

/// Which written attributes of a `(target, property)` channel vary across all
/// of its tracks. Non-color properties use only `primary`; `fill` and `stroke`
/// track 8-bit RGB in `primary` and opacity in `alpha`.
pub const ChannelChanges = struct {
    primary: bool = false,
    alpha: bool = false,

    pub fn any(self: ChannelChanges) bool {
        return self.primary or self.alpha;
    }
};

fn valuesEqual(comptime T: type, a: T, b: T) bool {
    return if (T == []const Path.Segment) sameSegments(a, b) else std.meta.eql(a, b);
}

fn trackKeysVary(comptime T: type, track: *const animation.Track, keys: []const animation.Key(T), base: T) bool {
    if (track.timing.duration_seconds == 0) return !valuesEqual(T, keys[keys.len - 1].value, base);
    for (keys) |key| if (!valuesEqual(T, key.value, base)) return true;
    return false;
}

fn observeColorTrack(track: *const animation.Track, keys: []const animation.ColorKey, base: DisplayList.Color, changes: *ChannelChanges) void {
    const observe = struct {
        fn sample(c: DisplayList.Color, ref: DisplayList.Color, out: *ChannelChanges) void {
            out.primary = out.primary or channel(c.r) != channel(ref.r) or channel(c.g) != channel(ref.g) or channel(c.b) != channel(ref.b);
            out.alpha = out.alpha or c.a != ref.a;
        }
    }.sample;
    if (track.timing.duration_seconds == 0) {
        observe(keys[keys.len - 1].value, base, changes);
        return;
    }
    for (keys) |key| {
        observe(key.value, base, changes);
        if (changes.primary and changes.alpha) return;
    }
}

/// Which attributes of a chronologically ordered `(target, property)` channel
/// vary across all of its tracks. A single-track channel is just `len == 1`.
pub fn channelChanges(tracks: []const *const animation.Track) ChannelChanges {
    if (tracks.len == 0) return .{};
    const first = tracks[0];
    switch (first.property) {
        inline .translate, .scale, .opacity, .stroke_width, .path => |first_keys, tag| {
            const T = @FieldType(@TypeOf(first_keys[0]), "value");
            const base = first_keys[0].value;
            for (tracks) |track| {
                const keys = @field(track.property, @tagName(tag));
                if (trackKeysVary(T, track, keys, base)) return .{ .primary = true };
            }
            return .{};
        },
        .rotate => |first_rot| {
            const base = first_rot.keys[0].value;
            for (tracks) |track| {
                const rot = track.property.rotate;
                if (!std.meta.eql(rot.center, first_rot.center)) return .{ .primary = true };
                if (trackKeysVary(f64, track, rot.keys, base)) return .{ .primary = true };
            }
            return .{};
        },
        .motion => |first_motion| {
            const base = first_motion.keys[0].value;
            for (tracks) |track| {
                const motion = track.property.motion;
                if (motion.rotate != first_motion.rotate or !sameSegments(motion.path, first_motion.path)) return .{ .primary = true };
                if (trackKeysVary(f64, track, motion.keys, base)) return .{ .primary = true };
            }
            return .{};
        },
        inline .fill, .stroke => |first_keys, tag| {
            const base = first_keys[0].value;
            var changes: ChannelChanges = .{};
            for (tracks) |track| {
                const keys = @field(track.property, @tagName(tag));
                observeColorTrack(track, keys, base, &changes);
                if (changes.primary and changes.alpha) break;
            }
            return changes;
        },
    }
}

fn hashFloat(hasher: *std.hash.XxHash64, value: f64) void {
    const canonical: f64 = if (value == 0) 0 else value;
    hasher.update(std.mem.asBytes(&canonical));
}

fn hashSegments(hasher: *std.hash.XxHash64, segments: []const Path.Segment) void {
    hasher.update(std.mem.asBytes(&segments.len));
    for (segments) |segment| {
        const tag: u8 = @backingInt(std.meta.activeTag(segment));
        hasher.update(&[_]u8{tag});
        switch (segment) {
            .move, .line => |p| {
                hashFloat(hasher, p.x);
                hashFloat(hasher, p.y);
            },
            .arc => |arc| {
                for ([_]g.Point{ arc.start, arc.center, arc.u, arc.v, arc.end }) |p| {
                    hashFloat(hasher, p.x);
                    hashFloat(hasher, p.y);
                }
                hashFloat(hasher, arc.sweep);
                hashFloat(hasher, arc.circle_radius);
            },
            .cubic => |c| {
                hashFloat(hasher, c.c1.x);
                hashFloat(hasher, c.c1.y);
                hashFloat(hasher, c.c2.x);
                hashFloat(hasher, c.c2.y);
                hashFloat(hasher, c.end.x);
                hashFloat(hasher, c.end.y);
            },
            .close => {},
        }
    }
}

fn hashKeys(hasher: *std.hash.XxHash64, keys: anytype) void {
    hasher.update(std.mem.asBytes(&keys.len));
    for (keys) |key| {
        hashFloat(hasher, key.time);
        switch (@TypeOf(key.value)) {
            f64 => hashFloat(hasher, key.value),
            g.Point => {
                hashFloat(hasher, key.value.x);
                hashFloat(hasher, key.value.y);
            },
            DisplayList.Color => {
                hashFloat(hasher, key.value.r);
                hashFloat(hasher, key.value.g);
                hashFloat(hasher, key.value.b);
                hashFloat(hasher, key.value.a);
            },
            []const Path.Segment => hashSegments(hasher, key.value),
            else => @compileError("unsupported key value type"),
        }
    }
}

/// Hashes every semantic field of a track (timing, easing, keys and payloads)
/// so trigger anchor IDs stay collision-free across inline SVGs.
pub fn hashTrack(hasher: *std.hash.XxHash64, track: *const animation.Track) void {
    const prop_tag: u8 = @backingInt(std.meta.activeTag(track.property));
    const easing_tag: u8 = @backingInt(std.meta.activeTag(track.easing));
    hasher.update(std.mem.asBytes(&track.target));
    hasher.update(&[_]u8{ prop_tag, easing_tag, @intFromBool(track.timing.repeat), @intFromBool(track.smil) });
    hasher.update(std.mem.asBytes(&track.timing.stage));
    hashFloat(hasher, track.timing.delay_seconds);
    hashFloat(hasher, track.timing.duration_seconds);
    hashFloat(hasher, track.timing.phase);
    if (track.easing == .spline) {
        const s = track.easing.spline;
        for ([_]f64{ s.x1, s.y1, s.x2, s.y2 }) |v| hashFloat(hasher, v);
    }
    switch (track.property) {
        inline .translate, .scale, .opacity, .stroke_width, .fill, .stroke, .path => |keys| hashKeys(hasher, keys),
        .rotate => |rot| {
            hashFloat(hasher, rot.center.x);
            hashFloat(hasher, rot.center.y);
            hashKeys(hasher, rot.keys);
        },
        .motion => |motion| {
            const rot_tag: u8 = @backingInt(motion.rotate);
            hasher.update(&[_]u8{rot_tag});
            hashSegments(hasher, motion.path);
            hashKeys(hasher, motion.keys);
        },
    }
}

test "numbers follow Typst's SVG precision" {
    try std.testing.expectEqual(@as(f64, 0.309740584), number(0.30974058379240427));
    try std.testing.expectEqual(@as(f64, 0), number(-0.0000000001));
    try std.testing.expect(!std.math.signbit(number(-0.0)));
    try std.testing.expectEqual(@as(f64, 1e300), number(1e300));
}

test "channelChanges treats single and multi-track channels uniformly" {
    const t = std.testing;
    const same_op = [_]animation.ScalarKey{ .{ .time = 0, .value = 0.5 }, .{ .time = 1, .value = 0.5 } };
    const other_op = [_]animation.ScalarKey{ .{ .time = 0, .value = 0.2 }, .{ .time = 1, .value = 0.2 } };
    const t0: animation.Track = .{ .target = 1, .timing = .{ .stage = 0, .duration_seconds = 1 }, .property = .{ .opacity = &same_op } };
    const t1: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 1 }, .property = .{ .opacity = &same_op } };
    const t2: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 1 }, .property = .{ .opacity = &other_op } };
    try t.expect(!channelChanges(&.{&t0}).any());
    try t.expect(!channelChanges(&.{ &t0, &t1 }).any());
    try t.expect(channelChanges(&.{ &t0, &t2 }).primary);

    // Multi-stage opaque fill varies RGB while keeping alpha constant across stages.
    const c0 = [_]animation.ColorKey{ .{ .time = 0, .value = .{ .b = 1 } }, .{ .time = 1, .value = .{ .r = 1 } } };
    const c1 = [_]animation.ColorKey{ .{ .time = 0, .value = .{ .r = 1 } }, .{ .time = 1, .value = .{ .g = 1 } } };
    const f0: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 1 }, .property = .{ .fill = &c0 } };
    const f1: animation.Track = .{ .target = 1, .timing = .{ .stage = 2, .duration_seconds = 1 }, .property = .{ .fill = &c1 } };
    try t.expectEqual(ChannelChanges{ .primary = true, .alpha = false }, channelChanges(&.{ &f0, &f1 }));

    // Triggered instant `<set>` switching to the same value stays static; differing target varies.
    const set_same: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .opacity = &same_op } };
    const set_diff: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 0 }, .property = .{ .opacity = &.{ .{ .time = 0, .value = 0.5 }, .{ .time = 1, .value = 0.2 } } } };
    try t.expect(!channelChanges(&.{&set_same}).any());
    try t.expect(channelChanges(&.{&set_diff}).primary);

    // Different rotation centers across stages are not constant even with equal angles.
    const zero_angle = [_]animation.ScalarKey{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 1 } };
    const r0: animation.Track = .{ .target = 1, .timing = .{ .stage = 0, .duration_seconds = 1 }, .property = .{ .rotate = .{ .center = .zero, .keys = &zero_angle } } };
    const r1: animation.Track = .{ .target = 1, .timing = .{ .stage = 1, .duration_seconds = 1 }, .property = .{ .rotate = .{ .center = .{ .x = 10, .y = 0 }, .keys = &zero_angle } } };
    try t.expect(channelChanges(&.{ &r0, &r1 }).primary);
}

test "CSS and SMIL use one matched cubic layout for all keys and circular routes keep direction" {
    const t = std.testing;
    const svg = @import("animation.zig");
    const fixture = @import("animation/testing.zig").fixture;
    var small = try Path.arcs.arc(t.allocator, .zero, 1, 0, 0.5);
    defer small.deinit();
    var large = try Path.arcs.arc(t.allocator, .zero, 10000, 0, -Path.Arc.quarter);
    defer large.deinit();
    var poly = Path.init(t.allocator);
    defer poly.deinit();
    try poly.moveTo(.zero);
    try poly.cubicTo(.{ .x = 2, .y = 0 }, .{ .x = 1, .y = 3 }, .{ .x = 4, .y = 5 });
    const keys = [_]animation.PathKey{
        .{ .time = 0, .value = small.segments.items },
        .{ .time = 0.5, .value = poly.segments.items },
        .{ .time = 1, .value = large.segments.items },
    };
    const n = try large.segments.items[1].arc.cubicCount(g.curve_tolerance);
    try t.expect(n > 1);
    for ([_]bool{ false, true }) |smil| {
        const result = try svg.encodeAnimatedSvg(t.allocator, fixture, &.{ .tracks = &.{
            .{ .target = 7, .property = .{ .path = &keys }, .smil = smil },
            .{ .target = 9, .property = .{ .motion = .{ .path = large.segments.items } }, .smil = smil },
        } });
        defer t.allocator.free(result);
        try t.expectEqual(keys.len * n, std.mem.count(u8, result, "C "));
        try t.expect(std.mem.find(u8, result, "A 10000 10000 0 0 0 0 -10000 ") != null);
    }
}
