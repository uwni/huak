//! Parametric animation added to one native Typst SVG export, as CSS or SMIL.
//! Static glyph defs are shared unchanged. Typed tracks address marked scene
//! objects, never glyph definitions or an arbitrary path found elsewhere in
//! the document.
const std = @import("std");
const a = @import("../../animation/root.zig");
const Path = @import("drawing").Path;
const SmilEncoder = @import("SmilEncoder.zig");
const CssEncoder = @import("CssEncoder.zig");
const values = @import("values.zig");
const target_index = @import("animation/targets.zig");
const testing = @import("../tests/svg/animation/testing.zig");
const Range = target_index.Range;
const bindTargets = target_index.bindTargets;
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
    for (animation.tracks) |*track| values.hashTrack(&hasher, track);
    return hasher.final();
}

fn channelUsesSmil(tracks: []const *const a.Track) bool {
    var first_motion: ?a.Motion = null;
    for (tracks) |track| {
        if (track.smil or track.timing.stage > 0) return true;
        // CSS `offset-path`/`offset-rotate` is single-valued per element, so a
        // motion channel changing route or orientation across tracks uses SMIL.
        if (track.property == .motion) {
            const motion = track.property.motion;
            if (first_motion) |first| {
                if (motion.rotate != first.rotate or !motion.path.eql(first.path)) return true;
            } else {
                first_motion = motion;
            }
        }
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

const SmilPaintEntry = struct { track: *const a.Track, changes: values.ChannelChanges };

fn encodeWrappers(
    allocator: std.mem.Allocator,
    static_svg: []const u8,
    animation: *const a.Animation,
    index: *const target_index.TrackIndex,
    location: *const target_index.Location,
    anchor: ?SmilEncoder.AnchorPrefix,
    groups: *SmilEncoder,
    group_sink: *std.Io.Writer.Allocating,
    css: *CssEncoder,
    channel: *std.ArrayList(*const a.Track),
    edits: *std.ArrayList(Edit),
) !void {
    const props = location.property_order[0..location.properties.count()];
    // Each transform/opacity/motion property wraps the object's group
    // once, without IDs: several SVG files may share one page.
    var wrappers: usize = 0;
    for (props) |prop| {
        if (a.Property.targetsPath(prop)) continue;
        try index.collectChannel(location, prop, animation.tracks, channel, allocator);
        const smil = channelUsesSmil(channel.items);
        const active = try CssEncoder.staticFrame(channel.items, smil);
        try groups.primeFragment();
        if (wrappers == 0) group_sink.clearRetainingCapacity();
        try groups.wrapper(active);
        if (smil) {
            if (values.channelChanges(channel.items).any()) {
                for (channel.items) |track| try groups.wrapperAnimation(track, anchor);
            }
        } else if (try css.element(channel.items)) |class| {
            try groups.attribute("class", "{f}", .{class});
            if (css.style().len != 0) try groups.attribute("style", "{s}", .{css.style()});
        }
        wrappers += 1;
    }
    if (wrappers == 0) return;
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

fn encodePaintPath(
    allocator: std.mem.Allocator,
    static_svg: []const u8,
    animation: *const a.Animation,
    targets: *const target_index.Targets,
    location: *const target_index.Location,
    anchor: ?SmilEncoder.AnchorPrefix,
    paint: *SmilEncoder,
    fragment: *std.Io.Writer.Allocating,
    css: *CssEncoder,
    channel: *std.ArrayList(*const a.Track),
    smil_paint: *std.ArrayList(SmilPaintEntry),
    edits: *std.ArrayList(Edit),
) !void {
    if (location.properties.intersectWith(paint_properties).count() == 0) return;
    if (location.path_count != 1 or location.drawable_count != 1) return error.AmbiguousPathTarget;
    const tag = location.path.?;
    try paint.primeFragment();
    fragment.clearRetainingCapacity();
    try paint.xml.elementStart("path");
    const attributes_start = fragment.written().len;
    css.beginElement();
    smil_paint.clearRetainingCapacity();
    for (location.property_order[0..location.properties.count()]) |prop| {
        if (!a.Property.targetsPath(prop)) continue;
        try targets.index.collectChannel(location, prop, animation.tracks, channel, allocator);
        const smil = channelUsesSmil(channel.items);
        const active = try CssEncoder.staticFrame(channel.items, smil);
        try paint.basePaint(active);
        if (smil) {
            const changes = values.channelChanges(channel.items);
            if (changes.any()) {
                for (channel.items) |track| try smil_paint.append(allocator, .{ .track = track, .changes = changes });
            }
        } else {
            try css.addChannel(channel.items);
        }
    }
    if (try css.finishElement()) |class| {
        if (tag.styled) return error.StyledPathTarget;
        try paint.attribute("class", "{f}", .{class});
        if (css.style().len != 0) try paint.attribute("style", "{s}", .{css.style()});
    }
    try paint.xml.embed("");
    for (smil_paint.items) |entry| {
        try paint.paintAnimation(entry.track, anchor, entry.changes);
    }
    const content_end = fragment.written().len;
    try paint.xml.elementEnd();
    const tail = fragment.written()[attributes_start..if (tag.self_closing) fragment.written().len else content_end];
    const removals = targets.removals.items[tag.removal_start..][0..tag.removal_count];
    const tag_end = tag.end - (if (tag.self_closing) "/>".len else ">".len);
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

fn applyEdits(allocator: std.mem.Allocator, static_svg: []const u8, edits: []Edit) ![]u8 {
    std.mem.sort(Edit, edits, {}, struct {
        fn less(_: void, left: Edit, right: Edit) bool {
            const left_start = left.start();
            const right_start = right.start();
            return left_start < right_start or (left_start == right_start and left.order() < right.order());
        }
    }.less);
    var length: usize = 0;
    var copied: usize = 0;
    for (edits) |*edit| {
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
    for (edits) |*edit| {
        output.appendSliceAssumeCapacity(static_svg[copied..edit.start()]);
        output.appendSliceAssumeCapacity(edit.bytes());
        copied = edit.end();
    }
    output.appendSliceAssumeCapacity(static_svg[copied..]);
    return output.toOwnedSliceAssert();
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
        const target_edits = std.math.add(usize, group_edits, targets.paths.items.len) catch return error.OutOfMemory;
        const edit_count = std.math.add(usize, target_edits, 1) catch return error.OutOfMemory;
        try edits.ensureTotalCapacity(allocator, edit_count);
        var groups: SmilEncoder = .init(allocator, &group_sink.writer, &value);
        defer groups.deinit();
        var paint: SmilEncoder = .init(allocator, &fragment.writer, &value);
        defer paint.deinit();
        var css: CssEncoder = .init(allocator);
        defer css.deinit();
        var channel: std.ArrayList(*const a.Track) = .empty;
        defer channel.deinit(allocator);
        var smil_paint: std.ArrayList(SmilPaintEntry) = .empty;
        defer smil_paint.deinit(allocator);
        const anchor: ?SmilEncoder.AnchorPrefix = if (animation.stage_count > 1) .{ .hash = documentHash(static_svg, animation) } else null;
        for (targets.index.locations.values()) |*location| {
            try encodeWrappers(allocator, static_svg, animation, &targets.index, location, anchor, &groups, &group_sink, &css, &channel, &edits);
            try encodePaintPath(allocator, static_svg, animation, &targets, location, anchor, &paint, &fragment, &css, &channel, &smil_paint, &edits);
        }
        if (anchor != null or !css.empty()) {
            // Stage trigger anchors and stylesheets sit before the root's close tag.
            try groups.primeFragment();
            group_sink.clearRetainingCapacity();
            if (anchor) |prefix| try groups.writeStageAnchors(animation.stage_count, prefix);
            if (!css.empty()) {
                var text: std.Io.Writer.Allocating = .init(allocator);
                defer text.deinit();
                try css.stylesheet(&text.writer);
                try groups.xml.elementStart("style");
                try groups.xml.text(text.written());
                try groups.xml.elementEnd();
            }
            const bytes = try allocator.dupe(u8, group_sink.written());
            edits.appendAssumeCapacity(.{ .opening = .{ .position = targets.root_close, .storage = bytes, .content_len = bytes.len } });
        }
    }
    return applyEdits(allocator, static_svg, edits.items);
}

const t = std.testing;

fn allocationFailures(allocator: std.mem.Allocator) !void {
    const route = Path.View.literal(&.{ .{ .move = .{ .x = 20, .y = 30 } }, .{ .line = .{ .x = 100, .y = 30 } } });
    const animation: a.Animation = .{ .stage_count = 2, .tracks = &.{
        .{ .target = 7, .timing = .{ .duration_seconds = 1, .repeat = true }, .property = .{ .translate = &.{ .{ .time = 0, .value = .zero }, .{ .time = 1, .value = .{ .x = 20, .y = 30 } } } } },
        .{ .target = 7, .timing = .{ .stage = 1, .duration_seconds = 0.8 }, .property = .{ .fill = &.{ .{ .time = 0, .value = .black }, .{ .time = 1, .value = .{ .r = 1 } } } } },
        .{ .target = 9, .timing = .{ .duration_seconds = 1 }, .property = .{ .motion = .{ .path = route } } },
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
    _ = @import("../tests/svg/animation/targets.zig");
    _ = @import("../tests/svg/animation/paths.zig");
    _ = @import("../tests/svg/animation/groups.zig");
    _ = @import("../tests/svg/animation/css.zig");
}
