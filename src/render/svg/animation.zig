//! Parametric animation added to one native Typst SVG export, as CSS or SMIL.
//! Static glyph defs are shared unchanged. Typed tracks address marked scene
//! objects, never glyph definitions or an arbitrary path found elsewhere in
//! the document.
const std = @import("std");
const a = @import("../../animation/root.zig");
const evaluate = @import("../../animation/evaluate.zig");
const Path = @import("../../drawing/path/Path.zig");
const SmilEncoder = @import("SmilEncoder.zig");
const CssEncoder = @import("CssEncoder.zig");
const target_index = @import("animation/targets.zig");
const testing = @import("animation/testing.zig");
const Range = target_index.Range;
const bindTargets = target_index.bindTargets;
const isPaint = target_index.isPaint;
const paint_properties = target_index.paint_properties;
const encodeSmil = testing.encodeSmil;
const fixture = testing.fixture;

/// Native scene tag of a marked object's group, before its id. Typst writes
/// it as `data-typst-label`.
pub const object_label = "libtypst-object-";
const Buffer = std.ArrayList(u8);
const Edit = union(enum) {
    opening: struct { position: usize, storage: []u8, content_len: usize },
    closing: struct { position: usize, bytes: []const u8 },
    replacement: struct { source: Range, bytes: []u8 },

    fn start(edit: *const Edit) usize {
        return switch (edit.*) {
            .opening => |value| value.position,
            .closing => |value| value.position,
            .replacement => |value| value.source.start,
        };
    }
    fn end(edit: *const Edit) usize {
        return switch (edit.*) {
            .opening => |value| value.position,
            .closing => |value| value.position,
            .replacement => |value| value.source.end,
        };
    }
    fn bytes(edit: *const Edit) []const u8 {
        return switch (edit.*) {
            .opening => |value| value.storage[0..value.content_len],
            .closing => |value| value.bytes,
            .replacement => |value| value.bytes,
        };
    }
    fn order(edit: *const Edit) u8 {
        return switch (edit.*) {
            .closing => 0,
            .replacement => 1,
            .opening => 2,
        };
    }
    fn deinit(edit: *Edit, allocator: std.mem.Allocator) void {
        switch (edit.*) {
            .opening => |value| allocator.free(value.storage),
            .replacement => |value| allocator.free(value.bytes),
            .closing => {},
        }
        edit.* = undefined;
    }
};
comptime {
    std.debug.assert(@sizeOf(Edit) <= 40);
}

fn documentHash(static_svg: []const u8, animation: *const a.Animation) u64 {
    var hasher = std.hash.XxHash64.init(0);
    hasher.update(static_svg);
    hasher.update(std.mem.asBytes(&animation.stage_count));
    for (animation.tracks) |track| {
        const tag: u8 = @intFromEnum(std.meta.activeTag(track.property));
        const flags: u8 = (@as(u8, @intFromBool(track.repeat))) | (@as(u8, @intFromBool(track.smil)) << 1);
        hasher.update(std.mem.asBytes(&track.target));
        hasher.update(&[_]u8{ tag, flags });
        hasher.update(std.mem.asBytes(&track.stage));
        hasher.update(std.mem.asBytes(&track.delay_seconds));
        hasher.update(std.mem.asBytes(&track.duration_seconds));
        hasher.update(std.mem.asBytes(&track.phase));
    }
    return hasher.final();
}

fn channelUsesSmil(tracks: []const *const a.Track) bool {
    for (tracks) |track| {
        if (track.smil or track.stage > 0) return true;
    }
    return false;
}

/// Transform and motion tracks (including rotation centers) use each marked
/// group's parent coordinates; huak supplies a y-up parent group. Path-morph
/// keys and stroke widths use the actual instance path's local coordinates,
/// before its preserved base/ancestor transforms. Typed angles are radians.
/// Stage-0 channels play as CSS animations, which share keyframes between
/// elements and stop for readers who prefer reduced motion. Channels marked
/// `smil` or containing triggered stages (`stage > 0`) play as SMIL instead,
/// synced to one `<set begin="indefinite">` anchor per trigger stage.
pub fn encodeAnimatedSvg(allocator: std.mem.Allocator, static_svg: []const u8, animation: *const a.Animation) ![]u8 {
    return encode(allocator, static_svg, animation) catch |err| switch (err) {
        // Both writer sinks are memory-only; WriteFailed can only be allocation failure.
        error.WriteFailed => error.OutOfMemory,
        else => return err,
    };
}

fn encode(allocator: std.mem.Allocator, static_svg: []const u8, animation: *const a.Animation) ![]u8 {
    var edits: std.ArrayList(Edit) = .empty;
    defer {
        for (edits.items) |*edit| edit.deinit(allocator);
        edits.deinit(allocator);
    }
    {
        var group_sink: std.Io.Writer.Allocating = .init(allocator);
        defer group_sink.deinit();
        var fragment: std.Io.Writer.Allocating = .init(allocator);
        defer fragment.deinit();
        var value: std.Io.Writer.Allocating = .init(allocator);
        defer value.deinit();
        var targets = try bindTargets(allocator, static_svg, animation);
        defer targets.deinit();
        const group_edits = std.math.mul(usize, targets.index.locations.count(), 2) catch return error.OutOfMemory;
        const edit_count = std.math.add(usize, group_edits, targets.paths.items.len) catch return error.OutOfMemory;
        try edits.ensureTotalCapacity(allocator, edit_count);
        var groups: SmilEncoder = .init(allocator, &group_sink.writer, &value);
        defer groups.deinit();
        var paint: SmilEncoder = .init(allocator, &fragment.writer, &value);
        defer paint.deinit();
        var css: CssEncoder = .init(allocator);
        defer css.deinit();
        var channel: std.ArrayList(*const a.Track) = .empty;
        defer channel.deinit(allocator);
        var css_paint: std.ArrayList(*const a.Track) = .empty;
        defer css_paint.deinit(allocator);
        const SmilPaintEntry = struct { track: *const a.Track, solo_stage0: bool };
        var smil_paint: std.ArrayList(SmilPaintEntry) = .empty;
        defer smil_paint.deinit(allocator);
        const anchor: ?SmilEncoder.AnchorPrefix = if (animation.stage_count > 1) .{ .hash = documentHash(static_svg, animation) } else null;
        var groups_started = false;
        var paint_started = false;
        for (targets.index.locations.values()) |*location| {
            const props = location.property_order[0..location.properties.count()];
            // Each transform/opacity/motion property wraps the object's group
            // once, without IDs: several SVG files may share one page.
            var wrappers: usize = 0;
            for (props) |prop| {
                if (isPaint(prop)) continue;
                try targets.index.collectChannel(location, prop, animation.tracks, &channel, allocator);
                const active = (try evaluate.activeTrack(channel.items, 0)).?;
                if (!groups_started) {
                    try groups.xml.elementStart("g");
                    try groups.xml.embed("");
                    groups_started = true;
                }
                if (wrappers == 0) group_sink.clearRetainingCapacity();
                try groups.wrapper(active);
                if (channelUsesSmil(channel.items)) {
                    const solo_stage0 = channel.items.len == 1 and channel.items[0].stage == 0 and channel.items[0].delay_seconds == 0;
                    for (channel.items) |track| try groups.wrapperAnimation(track, anchor, solo_stage0);
                } else if (try css.element(channel.items)) |class| {
                    try groups.attribute("class", "{f}", .{class});
                    if (css.style().len != 0) try groups.attribute("style", "{s}", .{css.style()});
                }
                wrappers += 1;
            }
            if (wrappers != 0) {
                try groups.xml.embed("");
                const opening_end = group_sink.written().len;
                for (0..wrappers) |_| try groups.xml.elementEnd();
                const group = try allocator.dupe(u8, group_sink.written());
                const marker = @intFromPtr(location.marker.?) - @intFromPtr(static_svg.ptr);
                // Reuse serialization scratch; edits retain only their exact bytes.
                // The closing edit borrows its owner tail across sorting.
                edits.appendAssumeCapacity(.{ .opening = .{ .position = marker, .storage = group, .content_len = opening_end } });
                edits.appendAssumeCapacity(.{ .closing = .{ .position = location.end, .bytes = group[opening_end..] } });
            }

            if (location.properties.intersectWith(paint_properties).count() == 0) continue;
            if (location.path_count != 1 or location.drawable_count != 1) return error.AmbiguousPathTarget;
            const tag = location.path.?;
            if (!paint_started) {
                try paint.xml.elementStart("g");
                try paint.xml.embed("");
                paint_started = true;
            }
            fragment.clearRetainingCapacity();
            try paint.xml.elementStart("path");
            const attributes_start = fragment.written().len;
            css_paint.clearRetainingCapacity();
            smil_paint.clearRetainingCapacity();
            for (props) |prop| {
                if (!isPaint(prop)) continue;
                try targets.index.collectChannel(location, prop, animation.tracks, &channel, allocator);
                const active = (try evaluate.activeTrack(channel.items, 0)).?;
                try paint.basePaint(active);
                if (channelUsesSmil(channel.items)) {
                    const solo_stage0 = channel.items.len == 1 and channel.items[0].stage == 0 and channel.items[0].delay_seconds == 0;
                    for (channel.items) |track| try smil_paint.append(allocator, .{ .track = track, .solo_stage0 = solo_stage0 });
                } else {
                    try css_paint.appendSlice(allocator, channel.items);
                }
            }
            if (css_paint.items.len != 0) if (try css.element(css_paint.items)) |class| {
                if (tag.styled) return error.StyledPathTarget;
                try paint.attribute("class", "{f}", .{class});
                if (css.style().len != 0) try paint.attribute("style", "{s}", .{css.style()});
            };
            try paint.xml.embed("");
            for (smil_paint.items) |entry| {
                try paint.paintAnimation(entry.track, anchor, entry.solo_stage0);
            }
            const content_end = fragment.written().len;
            try paint.xml.elementEnd();
            const tail = fragment.written()[attributes_start..if (tag.self_closing) fragment.written().len else content_end];
            const removals = targets.removals.items[tag.removal_start..][0..tag.removal_count];
            const tag_end = tag.end - (if (tag.self_closing) @as(usize, 2) else 1);
            var length = tag_end - tag.start;
            for (removals) |range| length -= range.end - range.start;
            length = std.math.add(usize, length, tail.len) catch return error.OutOfMemory;
            var replacement = try Buffer.initCapacity(allocator, length);
            defer replacement.deinit(allocator);
            var copied = tag.start;
            for (removals) |range| {
                replacement.appendSliceAssumeCapacity(static_svg[copied..range.start]);
                copied = range.end;
            }
            replacement.appendSliceAssumeCapacity(static_svg[copied..tag_end]);
            replacement.appendSliceAssumeCapacity(tail);
            edits.appendAssumeCapacity(.{ .replacement = .{ .source = .{ .start = tag.start, .end = tag.end }, .bytes = replacement.toOwnedSliceAssert() } });
        }
        if (anchor != null or !css.empty()) {
            // Stage trigger anchors and stylesheets sit before the root's close tag.
            var tail_sink: std.Io.Writer.Allocating = .init(allocator);
            defer tail_sink.deinit();
            var tail_encoder: SmilEncoder = .init(allocator, &tail_sink.writer, &value);
            defer tail_encoder.deinit();
            try tail_encoder.xml.elementStart("g");
            try tail_encoder.xml.embed("");
            tail_sink.clearRetainingCapacity();
            if (anchor) |prefix| try tail_encoder.writeStageAnchors(animation.stage_count, prefix);
            if (!css.empty()) {
                var text: std.Io.Writer.Allocating = .init(allocator);
                defer text.deinit();
                try css.stylesheet(&text.writer);
                try tail_encoder.xml.elementStart("style");
                try tail_encoder.xml.text(text.written());
                try tail_encoder.xml.elementEnd();
            }
            const bytes = try allocator.dupe(u8, tail_sink.written());
            edits.append(allocator, .{ .opening = .{ .position = targets.root_close, .storage = bytes, .content_len = bytes.len } }) catch |err| {
                allocator.free(bytes);
                return err;
            };
        }
    }
    std.mem.sort(Edit, edits.items, {}, struct {
        fn less(_: void, left: Edit, right: Edit) bool {
            const left_start = left.start();
            const right_start = right.start();
            return left_start < right_start or (left_start == right_start and left.order() < right.order());
        }
    }.less);
    var length: usize = 0;
    var copied: usize = 0;
    for (edits.items) |*edit| {
        const edit_start = edit.start();
        const edit_end = edit.end();
        if (edit_start < copied or edit_end < edit_start or edit_end > static_svg.len) return error.InvalidSvg;
        length = std.math.add(usize, length, edit_start - copied) catch return error.OutOfMemory;
        length = std.math.add(usize, length, edit.bytes().len) catch return error.OutOfMemory;
        copied = edit_end;
    }
    length = std.math.add(usize, length, static_svg.len - copied) catch return error.OutOfMemory;
    var output = try Buffer.initCapacity(allocator, length);
    copied = 0;
    for (edits.items) |*edit| {
        output.appendSliceAssumeCapacity(static_svg[copied..edit.start()]);
        output.appendSliceAssumeCapacity(edit.bytes());
        copied = edit.end();
    }
    output.appendSliceAssumeCapacity(static_svg[copied..]);
    return output.toOwnedSliceAssert();
}

const t = std.testing;

fn allocationFailures(allocator: std.mem.Allocator) !void {
    const route = [_]Path.Segment{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .line = .{ .x = 100, .y = 30 } } };
    const animation: a.Animation = .{ .stage_count = 2, .tracks = &.{
        .{ .target = 7, .duration_seconds = 1, .repeat = true, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 20, .y = 30 } } } } },
        .{ .target = 7, .stage = 1, .duration_seconds = 0.8, .property = .{ .fill = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .r = 1 } } } } },
        .{ .target = 9, .duration_seconds = 1, .property = .{ .motion = .{ .path = &route } } },
    } };
    const result = try encodeSmil(allocator, fixture, &animation);
    defer allocator.free(result);
}
test "all allocation failures clean up locations edits and final SVG" {
    // Keep failure indices independent of heap placement and in-place growth,
    // using the same standard allocation fallback as the XML reader tests.
    var moving = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    try t.checkAllAllocationFailures(moving.allocator(), allocationFailures, .{});
}

test {
    _ = SmilEncoder;
    _ = CssEncoder;
    _ = @import("values.zig");
    _ = @import("animation/targets_test.zig");
    _ = @import("animation/paths_test.zig");
    _ = @import("animation/groups_test.zig");
    _ = @import("animation/css_test.zig");
}
