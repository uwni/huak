//! Zero-duration delayed and triggered SMIL element emission (`<set>` for
//! scalar/color/path attributes, 1ms discrete `<animateTransform>` for
//! transforms since SMIL `<set>` has no `type` attribute).
const animation = @import("../../../animation/root.zig");
const values = @import("../values.zig");
const SmilEncoder = @import("../SmilEncoder.zig");
const number = values.number;

fn writeSet(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix, attr_name: []const u8, to_value: []const u8) !void {
    try self.xml.elementStart("set");
    try self.xml.attribute("attributeName", attr_name);
    try self.xml.attribute("to", to_value);
    try self.beginAttribute(track, anchor);
    try self.xml.attribute("fill", "freeze");
    try self.xml.elementEndEmpty();
}

fn writeSetScalar(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix, attr_name: []const u8, value: f64) !void {
    self.value.clearRetainingCapacity();
    try self.value.writer.print("{d}", .{number(value)});
    try writeSet(self, track, anchor, attr_name, self.value.written());
}

fn writeInstantTiming(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix, discrete: bool) !void {
    try self.xml.attribute("dur", SmilEncoder.instant_duration);
    try self.beginAttribute(track, anchor);
    try self.xml.attribute("fill", "freeze");
    if (discrete) try self.xml.attribute("calcMode", "discrete");
}

pub fn wrapper(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix) !void {
    switch (track.property) {
        .opacity => |keys| try writeSetScalar(self, track, anchor, "opacity", keys[keys.len - 1].value),
        .translate, .scale => |keys| {
            const final = keys[keys.len - 1].value;
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", if (track.property == .translate) "translate" else "scale");
            try self.attribute("values", "{d} {d};{d} {d}", .{ number(final.x), number(final.y), number(final.x), number(final.y) });
            try writeInstantTiming(self, track, anchor, true);
            try self.xml.elementEndEmpty();
        },
        .rotate => |rotation| {
            const angle = number(try values.degrees(rotation.keys[rotation.keys.len - 1].value));
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", "rotate");
            try self.attribute("values", "{d} {d} {d};{d} {d} {d}", .{ angle, number(rotation.center.x), number(rotation.center.y), angle, number(rotation.center.x), number(rotation.center.y) });
            try writeInstantTiming(self, track, anchor, true);
            try self.xml.elementEndEmpty();
        },
        .motion => |motion| {
            const final = number(motion.keys[motion.keys.len - 1].value);
            try self.startMotionFallback();
            try writeInstantTiming(self, track, anchor, false);
            try self.xml.elementEndEmpty();
            try self.startAnimateMotion(motion);
            try self.attribute("keyPoints", "{d};{d}", .{ final, final });
            try writeInstantTiming(self, track, anchor, true);
            try self.xml.attribute("keyTimes", "0;1");
            try self.xml.elementEndEmpty();
        },
        else => unreachable,
    }
}

pub fn paint(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix, changes: values.ChannelChanges) !void {
    switch (track.property) {
        .fill, .stroke => |keys| {
            const final = keys[keys.len - 1].value;
            if (changes.primary) {
                self.value.clearRetainingCapacity();
                try values.color(&self.value.writer, final);
                try writeSet(self, track, anchor, if (track.property == .fill) "fill" else "stroke", self.value.written());
            }
            if (changes.alpha) {
                try writeSetScalar(self, track, anchor, if (track.property == .fill) "fill-opacity" else "stroke-opacity", final.a);
            }
        },
        .stroke_width => |keys| try writeSetScalar(self, track, anchor, "stroke-width", keys[keys.len - 1].value),
        .path => |keys| {
            self.value.clearRetainingCapacity();
            try values.pathData(&self.value.writer, keys[keys.len - 1].value);
            try writeSet(self, track, anchor, "d", self.value.written());
        },
        else => unreachable,
    }
}
