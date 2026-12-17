//! CSS animations of SVG groups and paths. Tracks with the same keys share one
//! @keyframes and elements with the same animations share one class, so an
//! element writes inline only what is its own: the tracks' delays/phases as
//! `animation-delay`, and a motion's fallback distance. The classes apply only
//! without a reduced motion preference. Removing animations restores the
//! selected static frame. Numbers follow Typst's SVG policy.
const std = @import("std");
const animation = @import("../../animation/root.zig");
const evaluate = @import("../../animation/evaluate.zig");
const values = @import("values.zig");
const number = values.number;

const CssEncoder = @This();

/// A keyframes or class name: a prefix and a 64-bit hash of the CSS text it
/// names, in base36. Like Typst's glyph and clip IDs, a name repeats only
/// with its text, so SVG files inlined into one page, whose stylesheets all
/// apply page-wide, cannot redefine each other's names.
pub const Name = struct {
    kind: Kind,
    hash: u64,

    pub const Kind = enum { keyframes, class };

    /// The name of a keyframes body or a class rule.
    pub fn of(kind: Kind, text: []const u8) Name {
        return .{ .kind = kind, .hash = std.hash.XxHash64.hash(0, text) };
    }

    pub fn format(self: Name, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll(switch (self.kind) {
            .keyframes => "huak-k",
            .class => "huak-a",
        });
        try out.printInt(self.hash, values.id_radix, .lower, .{});
    }
};

/// Owns the keyframe and rule texts in insertion order, with their names.
arena: std.heap.ArenaAllocator,
keyframes: std.array_hash_map.String(Name) = .empty,
rules: std.array_hash_map.String(Name) = .empty,
keyframe: std.Io.Writer.Allocating,
rule: std.Io.Writer.Allocating,
delays: std.Io.Writer.Allocating,
/// The last element's style attribute.
declarations: std.Io.Writer.Allocating,
delayed: bool = false,
distance: f64 = 0,
count: usize = 0,

pub fn init(allocator: std.mem.Allocator) CssEncoder {
    return .{ .arena = .init(allocator), .keyframe = .init(allocator), .rule = .init(allocator), .delays = .init(allocator), .declarations = .init(allocator) };
}

pub fn deinit(self: *CssEncoder) void {
    self.keyframe.deinit();
    self.rule.deinit();
    self.delays.deinit();
    self.declarations.deinit();
    self.arena.deinit();
}

pub fn beginElement(self: *CssEncoder) void {
    self.rule.clearRetainingCapacity();
    self.delays.clearRetainingCapacity();
    self.declarations.clearRetainingCapacity();
    self.delayed = false;
    self.distance = 0;
    self.count = 0;
}

/// A channel has one presentation attribute. For a finite CSS animation its
/// final key can stand in for playback. A leading instant set has no backwards
/// fill, so it must keep its initial value until its scheduled start.
pub fn staticFrame(channel: []const *const animation.Track, smil: bool) !evaluate.Active {
    const first = channel[0];
    for (channel) |track| {
        if (track.fallback != first.fallback) return error.ConflictingAnimationFallback;
        if (track.fallback == .end and (smil or track.timing.repeat or first.timing.duration_seconds == 0))
            return error.InvalidAnimationFallback;
    }
    if (first.fallback == .end) return .{ .track = channel[channel.len - 1], .at = 1 };
    return (try evaluate.activeTrack(channel, 0)).?;
}

/// Appends one chronologically ordered stage-0 `(target, property)` channel
/// onto the element currently being built. Constant channels add nothing.
pub fn addChannel(self: *CssEncoder, channel: []const *const animation.Track) !void {
    const changes = values.channelChanges(channel);
    if (!changes.any()) return;
    const arena = self.arena.allocator();
    for (channel, 0..) |track, index| {
        const track_timing = track.timing;
        self.keyframe.clearRetainingCapacity();
        if (track_timing.duration_seconds == 0) {
            try writeInstantKeyframes(&self.keyframe.writer, track, changes);
        } else {
            const layout = try values.morphLayout(self.keyframe.allocator, track.property);
            defer self.keyframe.allocator.free(layout);
            try writeKeyframes(&self.keyframe.writer, track, changes, layout);
        }
        const keyframes = try self.keyframes.getOrPut(arena, self.keyframe.written());
        if (!keyframes.found_existing) {
            keyframes.key_ptr.* = try arena.dupe(u8, self.keyframe.written());
            keyframes.value_ptr.* = .of(.keyframes, keyframes.key_ptr.*);
        }
        if (self.count == 0) {
            if (track.property == .motion) {
                try motionDeclarations(&self.rule.writer, track.property.motion);
                const active = try staticFrame(channel, false);
                self.distance = percent(evaluate.scalar(active.track.property.motion.keys, active.track.easing, active.at));
            }
            try self.rule.writer.writeAll("animation:");
        } else {
            try self.rule.writer.writeByte(',');
            try self.delays.writer.writeByte(',');
        }
        try self.rule.writer.print("{f} {d}s ", .{ keyframes.value_ptr.*, values.duration(track_timing.duration_seconds) });
        if (track_timing.duration_seconds == 0) {
            try self.rule.writer.writeAll("linear");
        } else {
            try timing(&self.rule.writer, track.easing);
        }
        // Only the channel's first non-zero single run uses `both` (holding its
        // first key until a late start, then its last). Subsequent runs and
        // zero-duration sets use `forwards` so they do not override an earlier
        // run or the static start state while waiting.
        if (track_timing.repeat) {
            try self.rule.writer.writeAll(" infinite");
        } else if (track_timing.duration_seconds == 0 or index > 0) {
            try self.rule.writer.writeAll(" forwards");
        } else {
            try self.rule.writer.writeAll(" both");
        }
        const begin = number(track_timing.startSeconds());
        self.delayed = self.delayed or begin != 0;
        try self.delays.writer.print("{d}s", .{begin});
        self.count += 1;
    }
}

/// Finalizes the element's class rule, or null when no channel varied. Until
/// the next element, style() holds the element's own inline declarations.
pub fn finishElement(self: *CssEncoder) !?Name {
    if (self.count == 0) return null;
    if (self.delayed) try self.declarations.writer.print("animation-delay:{s}", .{self.delays.written()});
    // The class places a motion on its path, at the default distance 0 while
    // no animation runs. Retain the fallback pose even with animation-name:none.
    if (self.distance != 0) {
        if (self.delayed) try self.declarations.writer.writeByte(';');
        try self.declarations.writer.print("offset-distance:{d}%", .{self.distance});
    }
    const arena = self.arena.allocator();
    const class = try self.rules.getOrPut(arena, self.rule.written());
    if (!class.found_existing) {
        class.key_ptr.* = try arena.dupe(u8, self.rule.written());
        class.value_ptr.* = .of(.class, class.key_ptr.*);
    }
    return class.value_ptr.*;
}

/// Encodes a single-channel element (such as a wrapper group).
pub fn element(self: *CssEncoder, channel: []const *const animation.Track) !?Name {
    self.beginElement();
    try self.addChannel(channel);
    return self.finishElement();
}

/// The last element's style attribute; empty when it needs none.
pub fn style(self: *CssEncoder) []const u8 {
    return self.declarations.written();
}

pub fn empty(self: *const CssEncoder) bool {
    return self.rules.count() == 0;
}

/// The stylesheet text for every element() so far.
pub fn stylesheet(self: *const CssEncoder, out: *std.Io.Writer) !void {
    for (self.keyframes.keys(), self.keyframes.values()) |body, name| try out.print("@keyframes {f}{{{s}}}", .{ name, body });
    try out.writeAll("@media (prefers-reduced-motion:no-preference){");
    for (self.rules.keys(), self.rules.values()) |body, name| try out.print(".{f}{{{s}}}", .{ name, body });
    try out.writeByte('}');
}

fn percent(time: f64) f64 {
    return number(time * 100);
}

fn writeKeyDeclaration(out: *std.Io.Writer, comptime tag: std.meta.Tag(animation.Property), property: animation.Property, value: anytype, changes: values.ChannelChanges, layout: []const usize) !void {
    switch (tag) {
        .translate => try out.print("transform:translate({d}px,{d}px)", .{ number(value.x), number(value.y) }),
        .scale => try out.print("transform:scale({d},{d})", .{ number(value.x), number(value.y) }),
        .rotate => {
            const center = property.rotate.center;
            const angle = number(try values.degrees(value));
            if (center.x == 0 and center.y == 0)
                try out.print("transform:rotate({d}deg)", .{angle})
            else
                try out.print("transform:translate({d}px,{d}px) rotate({d}deg) translate({d}px,{d}px)", .{ number(center.x), number(center.y), angle, number(-center.x), number(-center.y) });
        },
        .opacity => try out.print("opacity:{d}", .{number(value)}),
        .motion => try out.print("offset-distance:{d}%", .{percent(value)}),
        .fill, .stroke => {
            const name = if (tag == .fill) "fill" else "stroke";
            if (changes.primary) {
                try out.print("{s}:", .{name});
                try values.color(out, value);
                if (changes.alpha) try out.writeByte(';');
            }
            if (changes.alpha) try out.print("{s}-opacity:{d}", .{ name, number(value.a) });
        },
        .stroke_width => try out.print("stroke-width:{d}px", .{number(value)}),
        .path => {
            try out.writeAll("d:path(\"");
            try values.pathData(out, value, layout);
            try out.writeAll("\")");
        },
    }
}

fn writeInstantKeyframes(out: *std.Io.Writer, track: *const animation.Track, changes: values.ChannelChanges) !void {
    switch (track.property) {
        inline .opacity, .fill, .stroke, .stroke_width, .path => |keys, tag| {
            try out.writeAll("0%,100%{");
            try writeKeyDeclaration(out, tag, track.property, keys[keys.len - 1].value, changes, &.{});
            try out.writeByte('}');
        },
        .translate, .scale, .rotate, .motion => unreachable,
    }
}

/// Keyframes for a track belonging to a varying channel.
/// Rotation centers and motion follow SVG: the group's own coordinates.
fn writeKeyframes(out: *std.Io.Writer, track: *const animation.Track, changes: values.ChannelChanges, layout: []const usize) !void {
    switch (track.property) {
        inline else => |payload, tag| {
            const keys = if (tag == .rotate or tag == .motion) payload.keys else payload;
            for (keys) |key| {
                try out.print("{d}%{{", .{percent(key.time)});
                try writeKeyDeclaration(out, tag, track.property, key.value, changes, layout);
                try out.writeByte('}');
            }
        },
    }
}

/// Motion replaces the group's static pose, its base transform, with a place
/// on the path while it plays.
fn motionDeclarations(out: *std.Io.Writer, motion: animation.Motion) !void {
    try out.writeAll("transform:none;offset-path:path(\"");
    try values.pathData(out, motion.path, &.{});
    try out.print("\");offset-rotate:{s};", .{switch (motion.rotate) {
        .none => "0deg",
        .auto => "auto",
        .auto_reverse => "reverse",
    }});
}

/// The timing function of every key interval, as in SMIL.
fn timing(out: *std.Io.Writer, easing: animation.Easing) !void {
    switch (easing) {
        .linear => try out.writeAll("linear"),
        .discrete => try out.writeAll("steps(1,end)"),
        .spline => |s| try out.print("cubic-bezier({d},{d},{d},{d})", .{ number(s.x1), number(s.y1), number(s.x2), number(s.y2) }),
    }
}

test "identical keys share keyframes and classes while phases stay inline" {
    var css: CssEncoder = .init(std.testing.allocator);
    defer css.deinit();
    const keys = [_]animation.ScalarKey{ .{ .time = 0, .value = 0.2 }, .{ .time = 0.5, .value = 1 }, .{ .time = 1, .value = 0.2 } };
    var first: animation.Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .opacity = &keys } };
    var second = first;
    second.timing.phase = 0.25;
    const class = (try css.element(&.{&first})).?;
    try std.testing.expectEqualStrings("", css.style());
    try std.testing.expectEqual(class, (try css.element(&.{&second})).?);
    try std.testing.expectEqualStrings("animation-delay:-1s", css.style());
    const constant = [_]animation.ScalarKey{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 1 } };
    first.property = .{ .opacity = &constant };
    try std.testing.expectEqual(@as(?Name, null), try css.element(&.{&first}));
    try std.testing.expectEqualStrings("", css.style());
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try css.stylesheet(&out.writer);
    // Each name is the hash of the text it names.
    const body = "0%{opacity:0.2}50%{opacity:1}100%{opacity:0.2}";
    const keyframes: Name = .of(.keyframes, body);
    var rule: [64]u8 = undefined;
    const rule_text = try std.mem.print(&rule, "animation:{f} 4s linear infinite", .{keyframes});
    try std.testing.expectEqual(Name.of(.class, rule_text), class);
    var expected: [256]u8 = undefined;
    try std.testing.expectEqualStrings(try std.mem.print(&expected, "@keyframes {f}{{{s}}}@media (prefers-reduced-motion:no-preference){{.{f}{{{s}}}}}", .{ keyframes, body, class, rule_text }), out.written());
}

test "names follow the rules they name, not the document or its order" {
    const rising = [_]animation.ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } };
    const falling = [_]animation.ScalarKey{ .{ .time = 0, .value = 1 }, .{ .time = 1, .value = 0 } };
    const up: animation.Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .opacity = &rising } };
    const down: animation.Track = .{ .target = 2, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .opacity = &falling } };
    // Two documents meet the same rules in opposite orders.
    var one: CssEncoder = .init(std.testing.allocator);
    defer one.deinit();
    const up_one = (try one.element(&.{&up})).?;
    const down_one = (try one.element(&.{&down})).?;
    var two: CssEncoder = .init(std.testing.allocator);
    defer two.deinit();
    const down_two = (try two.element(&.{&down})).?;
    const up_two = (try two.element(&.{&up})).?;
    try std.testing.expectEqual(up_one, up_two);
    try std.testing.expectEqual(down_one, down_two);
    try std.testing.expect(up_one.hash != down_one.hash);
    var text: [32]u8 = undefined;
    const small: Name = .{ .kind = .class, .hash = 35 };
    try std.testing.expectEqualStrings("huak-az", try std.mem.print(&text, "{f}", .{small}));
    const large: Name = .{ .kind = .keyframes, .hash = std.math.maxInt(u64) };
    try std.testing.expectEqualStrings("huak-k3w5e11264sgsf", try std.mem.print(&text, "{f}", .{large}));
}

test "a motion keeps its start distance inline for pages that stop the animation" {
    var css: CssEncoder = .init(std.testing.allocator);
    defer css.deinit();
    const line = @import("../../drawing/path/Path.zig").View.literal(&.{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 100, .y = 0 } } });
    const from_start = [_]animation.ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } };
    var track: animation.Track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .motion = .{ .path = line, .keys = &from_start, .rotate = .none } } };
    _ = try css.element(&.{&track});
    try std.testing.expectEqualStrings("", css.style());
    track.timing.phase = 0.5;
    _ = try css.element(&.{&track});
    try std.testing.expectEqualStrings("animation-delay:-2s;offset-distance:50%", css.style());
    const late = [_]animation.ScalarKey{ .{ .time = 0, .value = 0.25 }, .{ .time = 1, .value = 0.75 } };
    track = .{ .target = 1, .timing = .{ .duration_seconds = 4, .repeat = true }, .property = .{ .motion = .{ .path = line, .keys = &late, .rotate = .none } } };
    _ = try css.element(&.{&track});
    try std.testing.expectEqualStrings("offset-distance:25%", css.style());
}
