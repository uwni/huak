//! Values shared by the SVG animation encoders: Typst's number policy, 8-bit
//! colors, path data and channel-wide variation checks that let constant
//! attributes stay static without single-track special cases.
const std = @import("std");
const animation = @import("../../animation/root.zig");
const DisplayList = @import("../../drawing/DisplayList.zig");
const Path = @import("../../drawing/path/Path.zig");

/// Typst's SVG number policy: round to nine decimal places and print the
/// shortest form, with -0 as 0. Values too large to scale keep their digits.
pub fn number(value: f64) f64 {
    const scaled = @round(value * 1e9) / 1e9;
    const rounded = if (std.math.isFinite(scaled)) scaled else value;
    return if (rounded == 0) 0 else rounded;
}

pub fn degrees(value: f64) !f64 {
    const result = value * (180.0 / std.math.pi);
    if (!std.math.isFinite(result)) return error.NonFinite;
    return result;
}

pub fn channel(value: f64) u8 {
    return @intFromFloat(DisplayList.Color.level(value));
}

pub fn color(out: *std.Io.Writer, value: DisplayList.Color) !void {
    try out.print("rgb({d},{d},{d})", .{ channel(value.r), channel(value.g), channel(value.b) });
}

pub fn pathData(out: *std.Io.Writer, segments: []const Path.Segment) !void {
    for (segments) |segment| switch (segment) {
        .move => |point| try out.print("M {d} {d} ", .{ number(point.x), number(point.y) }),
        .line => |point| try out.print("L {d} {d} ", .{ number(point.x), number(point.y) }),
        .cubic => |curve| try out.print("C {d} {d} {d} {d} {d} {d} ", .{ number(curve.c1.x), number(curve.c1.y), number(curve.c2.x), number(curve.c2.y), number(curve.end.x), number(curve.end.y) }),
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

fn baseKeyIndex(first: *const animation.Track, len: usize) usize {
    return if (first.isStaticSetup()) len - 1 else 0;
}

fn metaEql(comptime T: type) fn (T, T) bool {
    return struct {
        fn eql(a: T, b: T) bool {
            return std.meta.eql(a, b);
        }
    }.eql;
}

fn trackKeysVary(comptime T: type, track: *const animation.Track, index: usize, keys: []const animation.Key(T), base: T, comptime equal: fn (T, T) bool) bool {
    if (track.isStaticSetup() or (track.duration_seconds == 0 and index > 0)) {
        return !equal(keys[keys.len - 1].value, base);
    }
    if (track.duration_seconds == 0) {
        return !equal(keys[0].value, base) or !equal(keys[keys.len - 1].value, base);
    }
    for (keys) |key| if (!equal(key.value, base)) return true;
    return false;
}

fn observeColorTrack(track: *const animation.Track, index: usize, keys: []const animation.ColorKey, base: DisplayList.Color, changes: *ChannelChanges) void {
    const observe = struct {
        fn sample(c: DisplayList.Color, ref: DisplayList.Color, out: *ChannelChanges) void {
            out.primary = out.primary or channel(c.r) != channel(ref.r) or channel(c.g) != channel(ref.g) or channel(c.b) != channel(ref.b);
            out.alpha = out.alpha or c.a != ref.a;
        }
    }.sample;
    if (track.isStaticSetup() or (track.duration_seconds == 0 and index > 0)) {
        observe(keys[keys.len - 1].value, base, changes);
        return;
    }
    if (track.duration_seconds == 0) {
        observe(keys[0].value, base, changes);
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
        inline .translate, .scale, .opacity, .stroke_width => |first_keys, tag| {
            const T = @FieldType(@TypeOf(first_keys[0]), "value");
            const base = first_keys[baseKeyIndex(first, first_keys.len)].value;
            for (tracks, 0..) |track, index| {
                const keys = @field(track.property, @tagName(tag));
                if (trackKeysVary(T, track, index, keys, base, metaEql(T))) return .{ .primary = true };
            }
            return .{};
        },
        .rotate => |first_rot| {
            const base = first_rot.keys[baseKeyIndex(first, first_rot.keys.len)].value;
            for (tracks, 0..) |track, index| {
                const rot = track.property.rotate;
                if (!std.meta.eql(rot.center, first_rot.center)) return .{ .primary = true };
                if (trackKeysVary(f64, track, index, rot.keys, base, metaEql(f64))) return .{ .primary = true };
            }
            return .{};
        },
        .motion => |first_motion| {
            const base = first_motion.keys[baseKeyIndex(first, first_motion.keys.len)].value;
            for (tracks, 0..) |track, index| {
                const motion = track.property.motion;
                if (motion.rotate != first_motion.rotate or !sameSegments(motion.path, first_motion.path)) return .{ .primary = true };
                if (trackKeysVary(f64, track, index, motion.keys, base, metaEql(f64))) return .{ .primary = true };
            }
            return .{};
        },
        .path => |first_keys| {
            const base = first_keys[baseKeyIndex(first, first_keys.len)].value;
            for (tracks, 0..) |track, index| {
                if (trackKeysVary([]const Path.Segment, track, index, track.property.path, base, sameSegments)) return .{ .primary = true };
            }
            return .{};
        },
        inline .fill, .stroke => |first_keys, tag| {
            const base = first_keys[baseKeyIndex(first, first_keys.len)].value;
            var changes: ChannelChanges = .{};
            for (tracks, 0..) |track, index| {
                const keys = @field(track.property, @tagName(tag));
                observeColorTrack(track, index, keys, base, &changes);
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

/// Hashes every semantic field of a track (timing, easing, keys and payloads)
/// so trigger anchor IDs stay collision-free across inline SVGs.
pub fn hashTrack(hasher: *std.hash.XxHash64, track: *const animation.Track) void {
    const prop_tag: u8 = @backingInt(std.meta.activeTag(track.property));
    const easing_tag: u8 = @backingInt(std.meta.activeTag(track.easing));
    const flags: u8 = (@as(u8, @intFromBool(track.repeat))) | (@as(u8, @intFromBool(track.smil)) << 1);
    hasher.update(std.mem.asBytes(&track.target));
    hasher.update(&[_]u8{ prop_tag, easing_tag, flags });
    hasher.update(std.mem.asBytes(&track.stage));
    hashFloat(hasher, track.delay_seconds);
    hashFloat(hasher, track.duration_seconds);
    hashFloat(hasher, track.phase);
    if (track.easing == .spline) {
        const s = track.easing.spline;
        for ([_]f64{ s.x1, s.y1, s.x2, s.y2 }) |v| hashFloat(hasher, v);
    }
    switch (track.property) {
        .translate, .scale => |keys| {
            hasher.update(std.mem.asBytes(&keys.len));
            for (keys) |key| {
                hashFloat(hasher, key.time);
                hashFloat(hasher, key.value.x);
                hashFloat(hasher, key.value.y);
            }
        },
        .rotate => |rot| {
            hashFloat(hasher, rot.center.x);
            hashFloat(hasher, rot.center.y);
            hasher.update(std.mem.asBytes(&rot.keys.len));
            for (rot.keys) |key| {
                hashFloat(hasher, key.time);
                hashFloat(hasher, key.value);
            }
        },
        .opacity, .stroke_width => |keys| {
            hasher.update(std.mem.asBytes(&keys.len));
            for (keys) |key| {
                hashFloat(hasher, key.time);
                hashFloat(hasher, key.value);
            }
        },
        .fill, .stroke => |keys| {
            hasher.update(std.mem.asBytes(&keys.len));
            for (keys) |key| {
                hashFloat(hasher, key.time);
                hashFloat(hasher, key.value.r);
                hashFloat(hasher, key.value.g);
                hashFloat(hasher, key.value.b);
                hashFloat(hasher, key.value.a);
            }
        },
        .path => |keys| {
            hasher.update(std.mem.asBytes(&keys.len));
            for (keys) |key| {
                hashFloat(hasher, key.time);
                hashSegments(hasher, key.value);
            }
        },
        .motion => |motion| {
            const rot_tag: u8 = @backingInt(motion.rotate);
            hasher.update(&[_]u8{rot_tag});
            hashSegments(hasher, motion.path);
            hasher.update(std.mem.asBytes(&motion.keys.len));
            for (motion.keys) |key| {
                hashFloat(hasher, key.time);
                hashFloat(hasher, key.value);
            }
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
    const t0: animation.Track = .{ .target = 1, .stage = 0, .duration_seconds = 1, .property = .{ .opacity = &same_op } };
    const t1: animation.Track = .{ .target = 1, .stage = 1, .duration_seconds = 1, .property = .{ .opacity = &same_op } };
    const t2: animation.Track = .{ .target = 1, .stage = 1, .duration_seconds = 1, .property = .{ .opacity = &other_op } };
    try t.expect(!channelChanges(&.{&t0}).any());
    try t.expect(!channelChanges(&.{ &t0, &t1 }).any());
    try t.expect(channelChanges(&.{ &t0, &t2 }).primary);

    // Multi-stage opaque fill varies RGB while keeping alpha constant across stages.
    const c0 = [_]animation.ColorKey{ .{ .time = 0, .value = .{ .b = 1 } }, .{ .time = 1, .value = .{ .r = 1 } } };
    const c1 = [_]animation.ColorKey{ .{ .time = 0, .value = .{ .r = 1 } }, .{ .time = 1, .value = .{ .g = 1 } } };
    const f0: animation.Track = .{ .target = 1, .stage = 1, .duration_seconds = 1, .property = .{ .fill = &c0 } };
    const f1: animation.Track = .{ .target = 1, .stage = 2, .duration_seconds = 1, .property = .{ .fill = &c1 } };
    try t.expectEqual(ChannelChanges{ .primary = true, .alpha = false }, channelChanges(&.{ &f0, &f1 }));

    // Load-time static setup only exposes its final key; a constant continuation matching it stays static.
    const setup_keys = [_]animation.ScalarKey{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 0.5 } };
    const setup: animation.Track = .{ .target = 1, .stage = 0, .delay_seconds = 0, .duration_seconds = 0, .property = .{ .opacity = &setup_keys } };
    try t.expect(!channelChanges(&.{ &setup, &t1 }).any());
    try t.expect(channelChanges(&.{ &setup, &t2 }).primary);

    // Different rotation centers across stages are not constant even with equal angles.
    const zero_angle = [_]animation.ScalarKey{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 1 } };
    const r0: animation.Track = .{ .target = 1, .stage = 0, .duration_seconds = 1, .property = .{ .rotate = .{ .center = .zero, .keys = &zero_angle } } };
    const r1: animation.Track = .{ .target = 1, .stage = 1, .duration_seconds = 1, .property = .{ .rotate = .{ .center = .{ .x = 10, .y = 0 }, .keys = &zero_angle } } };
    try t.expect(channelChanges(&.{ &r0, &r1 }).primary);
}
