//! Zero-duration delayed and triggered SMIL element emission (`<set>` for
//! scalar/color/path attributes, 1ms discrete `<animateTransform>` for
//! transforms since SMIL `<set>` has no `type` attribute).
const animation = @import("../../../animation/root.zig");
const values = @import("../values.zig");
const SmilEncoder = @import("../SmilEncoder.zig");
const number = values.number;

pub fn wrapper(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix) !void {
    switch (track.property) {
        .opacity => |keys| {
            try self.xml.elementStart("set");
            try self.xml.attribute("attributeName", "opacity");
            try self.attribute("to", "{d}", .{number(keys[keys.len - 1].value)});
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.elementEndEmpty();
        },
        .translate, .scale => |keys| {
            const final = keys[keys.len - 1].value;
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", if (track.property == .translate) "translate" else "scale");
            try self.attribute("values", "{d} {d};{d} {d}", .{ number(final.x), number(final.y), number(final.x), number(final.y) });
            try self.xml.attribute("dur", "0.001s");
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.attribute("calcMode", "discrete");
            try self.xml.elementEndEmpty();
        },
        .rotate => |rotation| {
            const angle = number(try values.degrees(rotation.keys[rotation.keys.len - 1].value));
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", "rotate");
            try self.attribute("values", "{d} {d} {d};{d} {d} {d}", .{ angle, number(rotation.center.x), number(rotation.center.y), angle, number(rotation.center.x), number(rotation.center.y) });
            try self.xml.attribute("dur", "0.001s");
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.attribute("calcMode", "discrete");
            try self.xml.elementEndEmpty();
        },
        .motion => |motion| {
            const final = number(motion.keys[motion.keys.len - 1].value);
            try self.xml.elementStart("animateTransform");
            try self.xml.attribute("attributeName", "transform");
            try self.xml.attribute("type", "translate");
            try self.xml.attribute("additive", "replace");
            try self.xml.attribute("values", "0 0;0 0");
            try self.xml.attribute("calcMode", "discrete");
            try self.xml.attribute("dur", "0.001s");
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.elementEndEmpty();
            try self.xml.elementStart("animateMotion");
            self.value.clearRetainingCapacity();
            try values.pathData(&self.value.writer, motion.path);
            try self.xml.attribute("path", self.value.written());
            try self.xml.attribute("rotate", switch (motion.rotate) {
                .none => "0",
                .auto => "auto",
                .auto_reverse => "auto-reverse",
            });
            try self.attribute("keyPoints", "{d};{d}", .{ final, final });
            try self.xml.attribute("dur", "0.001s");
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.attribute("calcMode", "discrete");
            try self.xml.attribute("keyTimes", "0;1");
            try self.xml.elementEndEmpty();
        },
        else => unreachable,
    }
}

pub fn paint(self: *SmilEncoder, track: *const animation.Track, anchor: ?SmilEncoder.AnchorPrefix) !void {
    switch (track.property) {
        .fill, .stroke => |keys| {
            const final = keys[keys.len - 1].value;
            try self.xml.elementStart("set");
            try self.xml.attribute("attributeName", if (track.property == .fill) "fill" else "stroke");
            self.value.clearRetainingCapacity();
            try values.color(&self.value.writer, final);
            try self.xml.attribute("to", self.value.written());
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.elementEndEmpty();
            try self.xml.elementStart("set");
            try self.xml.attribute("attributeName", if (track.property == .fill) "fill-opacity" else "stroke-opacity");
            try self.attribute("to", "{d}", .{number(final.a)});
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.elementEndEmpty();
        },
        .stroke_width => |keys| {
            try self.xml.elementStart("set");
            try self.xml.attribute("attributeName", "stroke-width");
            try self.attribute("to", "{d}", .{number(keys[keys.len - 1].value)});
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.elementEndEmpty();
        },
        .path => |keys| {
            try self.xml.elementStart("set");
            try self.xml.attribute("attributeName", "d");
            self.value.clearRetainingCapacity();
            try values.pathData(&self.value.writer, keys[keys.len - 1].value);
            try self.xml.attribute("to", self.value.written());
            try self.beginAttribute(track, anchor);
            try self.xml.attribute("fill", "freeze");
            try self.xml.elementEndEmpty();
        },
        else => unreachable,
    }
}
