//! SVG group and path attributes, SMIL animation elements and stage trigger
//! anchors. XML syntax and escaping belong to zig-xml; these routines only
//! format SVG attribute values from validated animation tracks. Numbers follow
//! Typst's SVG policy, and SMIL defaults stay implicit.
const std = @import("std");
const animation = @import("../../animation/root.zig");
const evaluate = @import("../../animation/evaluate.zig");
const Path = @import("../../drawing/path/Path.zig");
const values = @import("values.zig");
const XmlWriter = @import("xml_parser").Writer;
const number = values.number;

const SmilEncoder = @This();

/// Document-hashed prefix of SMIL trigger anchors (`huak-e<hash>-s<stage>`).
/// Only emitted when `Animation.stage_count > 1`.
pub const AnchorPrefix = struct {
    hash: u64,

    pub fn format(self: AnchorPrefix, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll("huak-e");
        try out.printInt(self.hash, values.id_radix, .lower, .{});
        try out.writeAll("-s");
    }
};

xml: XmlWriter,
value: *std.Io.Writer.Allocating,
primed: bool = false,

pub fn init(allocator: std.mem.Allocator, out: *std.Io.Writer, value: *std.Io.Writer.Allocating) SmilEncoder {
    // All generated names are unprefixed SVG names. The surrounding static
    // document, including its namespaces, is checked by the XML reader.
    return .{ .xml = .init(allocator, out, .{ .namespace_aware = false }), .value = value };
}

pub fn deinit(self: *SmilEncoder) void {
    self.xml.deinit();
}

/// Opens a disposable outer element once so zig-xml accepts sibling fragment
/// elements into a scratch writer.
pub fn primeFragment(self: *SmilEncoder) !void {
    if (self.primed) return;
    try self.xml.elementStart("g");
    try self.xml.embed("");
    self.primed = true;
}

pub fn attribute(self: *SmilEncoder, name: []const u8, comptime format: []const u8, args: anytype) !void {
    self.value.clearRetainingCapacity();
    try self.value.writer.print(format, args);
    try self.xml.attribute(name, self.value.written());
}

/// Emits one zero-paint `<set begin="indefinite">` anchor per trigger stage
/// `1..stage_count-1`, in document order.
pub fn writeStageAnchors(self: *SmilEncoder, stage_count: u32, prefix: AnchorPrefix) !void {
    if (stage_count <= 1) return;
    try self.xml.elementStart("g");
    for (1..stage_count) |stage| {
        try self.xml.elementStart("set");
        try self.attribute("id", "{f}{d}", .{ prefix, stage });
        try self.xml.attribute("attributeName", "visibility");
        try self.xml.attribute("to", "inherit");
        try self.xml.attribute("begin", "indefinite");
        try self.xml.elementEndEmpty();
    }
    try self.xml.elementEnd();
}

/// animate and animateTransform default to linear interpolation between
/// evenly spaced keys. animateMotion defaults to paced timing, and its
/// keyPoints require explicit keyTimes.
const Element = enum { animate, motion };

fn beginAttribute(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix) !void {
    const offset = number(track.timing.startSeconds());
    if (track.timing.stage == 0) {
        if (offset != 0) try self.attribute("begin", "{d}s", .{offset});
        return;
    }
    const prefix = anchor.?;
    if (offset == 0) {
        try self.attribute("begin", "{f}{d}.begin", .{ prefix, track.timing.stage });
    } else if (offset > 0) {
        try self.attribute("begin", "{f}{d}.begin+{d}s", .{ prefix, track.timing.stage, offset });
    } else {
        try self.attribute("begin", "{f}{d}.begin{d}s", .{ prefix, track.timing.stage, offset });
    }
}

/// Emits `<set>` consuming the pre-formatted `to` attribute from `self.value`
/// before `beginAttribute` reuses the scratch buffer.
fn writeSetFromValue(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix, attr_name: []const u8) !void {
    try self.xml.elementStart("set");
    try self.xml.attribute("attributeName", attr_name);
    try self.xml.attribute("to", self.value.written());
    try self.beginAttribute(track, anchor);
    try self.xml.elementEndEmpty();
}

fn writeSetScalar(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix, attr_name: []const u8, value: f64) !void {
    self.value.clearRetainingCapacity();
    try self.value.writer.print("{d}", .{number(value)});
    try self.writeSetFromValue(track, anchor, attr_name);
}

fn common(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix, keys: anytype, element: Element) !void {
    try self.playback(track, anchor);
    const linear = element == .animate and track.easing == .linear;
    if (!linear) try self.xml.attribute("calcMode", @tagName(track.easing));
    // Discrete keys end at time 1, while discrete SMIL's implicit spacing ends
    // at (n-1)/n, so only linear keys can match the default.
    if (!linear or !evenlySpaced(keys)) {
        self.value.clearRetainingCapacity();
        for (keys, 0..) |key, i| {
            if (i != 0) try self.value.writer.writeByte(';');
            try self.value.writer.print("{d}", .{number(key.time)});
        }
        try self.xml.attribute("keyTimes", self.value.written());
    }
    if (track.easing == .spline) {
        const spline = track.easing.spline;
        self.value.clearRetainingCapacity();
        for (0..keys.len - 1) |i| {
            if (i != 0) try self.value.writer.writeByte(';');
            try self.value.writer.print("{d} {d} {d} {d}", .{ number(spline.x1), number(spline.y1), number(spline.x2), number(spline.y2) });
        }
        try self.xml.attribute("keySplines", self.value.written());
    }
    try self.xml.elementEndEmpty();
}

/// Animations begin at time 0 by default; a delay or phase shifts begin, and a
/// triggered stage syncs to its anchor's `.begin`. A loop never ends, so only a
/// single run needs `fill="freeze"` to hold its last value.
fn playback(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix) !void {
    try self.attribute("dur", "{d}s", .{values.duration(track.timing.duration_seconds)});
    try self.beginAttribute(track, anchor);
    if (track.timing.repeat) try self.xml.attribute("repeatCount", "indefinite") else try self.xml.attribute("fill", "freeze");
}

/// Opens the group of a transform, opacity or motion channel, with its state
/// at document start.
pub fn wrapper(self: *SmilEncoder, active: evaluate.Active) !void {
    try self.xml.elementStart("g");
    const track = active.track;
    const at = active.at;
    switch (track.property) {
        .translate, .scale => |keys| {
            const kind = if (track.property == .translate) "translate" else "scale";
            const value = evaluate.point(keys, track.easing, at);
            try self.attribute("transform", "{s}({d} {d})", .{ kind, number(value.x), number(value.y) });
        },
        .rotate => |rotation| {
            const angle = try values.degrees(evaluate.scalar(rotation.keys, track.easing, at));
            try self.attribute("transform", "rotate({d} {d} {d})", .{ number(angle), number(rotation.center.x), number(rotation.center.y) });
        },
        .opacity => |keys| try self.attribute("opacity", "{d}", .{number(evaluate.scalar(keys, track.easing, at))}),
        .motion => |motion| {
            const pose = try evaluate.motionPose(self.value.allocator, motion, track.easing, at);
            try self.attribute("transform", "translate({d} {d}) rotate({d})", .{ number(pose.position.x), number(pose.position.y), number(try values.degrees(pose.angle)) });
        },
        else => unreachable,
    }
}

/// SMIL children animating an open wrapper for a varying channel.
pub fn wrapperAnimation(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix) !void {
    if (track.timing.duration_seconds == 0) {
        const keys = track.property.opacity;
        return self.writeSetScalar(track, anchor, "opacity", keys[keys.len - 1].value);
    }
    switch (track.property) {
        .translate, .scale => |keys| {
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", if (track.property == .translate) "translate" else "scale");
            self.value.clearRetainingCapacity();
            for (keys, 0..) |key, i| {
                if (i != 0) try self.value.writer.writeByte(';');
                try self.value.writer.print("{d} {d}", .{ number(key.value.x), number(key.value.y) });
            }
            try self.xml.attribute("values", self.value.written());
            try self.common(track, anchor, keys, .animate);
        },
        .rotate => |rotation| {
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", "rotate");
            self.value.clearRetainingCapacity();
            for (rotation.keys, 0..) |key, i| {
                if (i != 0) try self.value.writer.writeByte(';');
                try self.value.writer.print("{d} {d} {d}", .{ number(try values.degrees(key.value)), number(rotation.center.x), number(rotation.center.y) });
            }
            try self.xml.attribute("values", self.value.written());
            try self.common(track, anchor, rotation.keys, .animate);
        },
        .opacity => |keys| try self.scalar(track, anchor, "opacity", keys),
        .motion => |motion| {
            // Replace our static fallback transform while `animateMotion` runs,
            // preserving the marked object's own transform.
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", "translate");
            try self.xml.attribute("additive", "replace");
            try self.xml.attribute("values", "0 0;0 0");
            try self.xml.attribute("calcMode", "discrete");
            try self.playback(track, anchor);
            try self.xml.elementEndEmpty();
            try self.xml.elementStart("animateMotion");
            self.value.clearRetainingCapacity();
            try values.pathData(&self.value.writer, motion.path, &.{});
            try self.xml.attribute("path", self.value.written());
            try self.xml.attribute("rotate", switch (motion.rotate) {
                .none => "0",
                .auto => "auto",
                .auto_reverse => "auto-reverse",
            });
            self.value.clearRetainingCapacity();
            for (motion.keys, 0..) |key, i| {
                if (i != 0) try self.value.writer.writeByte(';');
                try self.value.writer.print("{d}", .{number(key.value)});
            }
            try self.xml.attribute("keyPoints", self.value.written());
            try self.common(track, anchor, motion.keys, .motion);
        },
        else => unreachable,
    }
}

fn scalar(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix, name: []const u8, keys: []const animation.ScalarKey) !void {
    try self.xml.elementStart("animate");
    try self.xml.attribute("attributeName", name);
    self.value.clearRetainingCapacity();
    for (keys, 0..) |key, i| {
        if (i != 0) try self.value.writer.writeByte(';');
        try self.value.writer.print("{d}", .{number(key.value)});
    }
    try self.xml.attribute("values", self.value.written());
    try self.common(track, anchor, keys, .animate);
}

/// The path's paint or geometry attributes at document start.
pub fn basePaint(self: *SmilEncoder, active: evaluate.Active) !void {
    const track = active.track;
    const at = active.at;
    switch (track.property) {
        .fill, .stroke => |keys| {
            const value = evaluate.color(keys, track.easing, at);
            self.value.clearRetainingCapacity();
            try values.color(&self.value.writer, value);
            try self.xml.attribute(if (track.property == .fill) "fill" else "stroke", self.value.written());
            try self.attribute(if (track.property == .fill) "fill-opacity" else "stroke-opacity", "{d}", .{number(value.a)});
        },
        .stroke_width => |keys| try self.attribute("stroke-width", "{d}", .{number(evaluate.scalar(keys, track.easing, at))}),
        .path => |keys| {
            var shape = Path.init(self.value.allocator);
            defer shape.deinit();
            try evaluate.path(&shape, keys, track.easing, at);
            self.value.clearRetainingCapacity();
            try values.pathData(&self.value.writer, shape.segments.view(), &.{});
            try self.xml.attribute("d", self.value.written());
        },
        else => unreachable,
    }
}

fn paintSet(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix, changes: values.ChannelChanges) !void {
    switch (track.property) {
        .fill, .stroke => |keys| {
            const final = keys[keys.len - 1].value;
            if (changes.primary) {
                self.value.clearRetainingCapacity();
                try values.color(&self.value.writer, final);
                try self.writeSetFromValue(track, anchor, if (track.property == .fill) "fill" else "stroke");
            }
            if (changes.alpha) {
                try self.writeSetScalar(track, anchor, if (track.property == .fill) "fill-opacity" else "stroke-opacity", final.a);
            }
        },
        .stroke_width => |keys| try self.writeSetScalar(track, anchor, "stroke-width", keys[keys.len - 1].value),
        .path => |keys| {
            self.value.clearRetainingCapacity();
            try values.pathData(&self.value.writer, keys[keys.len - 1].value, &.{});
            try self.writeSetFromValue(track, anchor, "d");
        },
        else => unreachable,
    }
}

/// SMIL children animating the path's paint or geometry for a varying channel.
pub fn paintAnimation(self: *SmilEncoder, track: *const animation.Track, anchor: ?AnchorPrefix, changes: values.ChannelChanges) !void {
    if (!changes.any()) return;
    if (track.timing.duration_seconds == 0) return self.paintSet(track, anchor, changes);
    switch (track.property) {
        .fill, .stroke => |keys| {
            if (changes.primary) {
                try self.xml.elementStart("animate");
                try self.xml.attribute("attributeName", if (track.property == .fill) "fill" else "stroke");
                self.value.clearRetainingCapacity();
                for (keys, 0..) |key, i| {
                    if (i != 0) try self.value.writer.writeByte(';');
                    try values.color(&self.value.writer, key.value);
                }
                try self.xml.attribute("values", self.value.written());
                try self.common(track, anchor, keys, .animate);
            }
            if (changes.alpha) {
                try self.xml.elementStart("animate");
                try self.xml.attribute("attributeName", if (track.property == .fill) "fill-opacity" else "stroke-opacity");
                self.value.clearRetainingCapacity();
                for (keys, 0..) |key, i| {
                    if (i != 0) try self.value.writer.writeByte(';');
                    try self.value.writer.print("{d}", .{number(key.value.a)});
                }
                try self.xml.attribute("values", self.value.written());
                try self.common(track, anchor, keys, .animate);
            }
        },
        .stroke_width => |keys| try self.scalar(track, anchor, "stroke-width", keys),
        .path => |keys| {
            try self.xml.elementStart("animate");
            try self.xml.attribute("attributeName", "d");
            self.value.clearRetainingCapacity();
            const layout = try values.morphLayout(self.value.allocator, track.property);
            defer self.value.allocator.free(layout);
            for (keys, 0..) |key, i| {
                if (i != 0) try self.value.writer.writeByte(';');
                try values.pathData(&self.value.writer, key.value, layout);
            }
            try self.xml.attribute("values", self.value.written());
            try self.common(track, anchor, keys, .animate);
        },
        else => unreachable,
    }
}

/// Whether the written key times equal linear SMIL's implicit i/(n-1) spacing.
fn evenlySpaced(keys: anytype) bool {
    if (keys.len < 2) return false;
    const intervals: f64 = @floatFromInt(keys.len - 1);
    for (keys, 0..) |key, index| {
        if (number(key.time) != number(@as(f64, @floatFromInt(index)) / intervals)) return false;
    }
    return true;
}

test "evenly spaced key times stay implicit in SMIL" {
    const even = [_]animation.ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 1.0 / 3.0, .value = 1 }, .{ .time = 2.0 / 3.0, .value = 0 }, .{ .time = 1, .value = 1 } };
    try std.testing.expect(evenlySpaced(&even));
    // An accumulated 0.6000000000000001 writes the same digits as 3/5.
    var accumulated: [6]animation.ScalarKey = undefined;
    var time: f64 = 0;
    for (&accumulated, 0..) |*key, index| {
        key.* = .{ .time = if (index == accumulated.len - 1) 1 else time, .value = 0 };
        time += 0.2;
    }
    try std.testing.expect(accumulated[3].time != 3.0 / 5.0);
    try std.testing.expect(evenlySpaced(&accumulated));
    const shifted = [_]animation.ScalarKey{ .{ .time = 0, .value = 0 }, .{ .time = 0.37, .value = 1 }, .{ .time = 1, .value = 0 } };
    try std.testing.expect(!evenlySpaced(&shifted));
}
