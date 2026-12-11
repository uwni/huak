//! Builtins for animation clips, staged timelines and snapshots.
const std = @import("std");
const typst = @import("libtypst");
const g = @import("../../drawing/geometry.zig");
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const AnimationState = @import("../AnimationState.zig");
const Clip = AnimationState.Clip;
const anim = @import("../../animation/root.zig");
const renderer = @import("../../render/root.zig");
const testOwner = @import("testing.zig").testOwner;
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const object_handles = @import("object_handles.zig");
const builtin_calls = @import("builtin_calls.zig");
const conversions = @import("conversions.zig");
const numeric = conversions.numeric;
const boolean = conversions.boolean;
const string = conversions.string;
const sequence = conversions.sequence;
const checkedIndex = conversions.checkedIndex;
const point = conversions.point;

fn storeClip(self: *Runtime, clip: Clip) !Value {
    var owned = clip;
    errdefer owned.deinit(self.gpa);
    return conversions.store(self, Clip, &self.clips, owned, .clip);
}

fn requirePicture(self: *Runtime, value: Value, mutable: bool) !object_handles.Instance {
    const instance = try object_handles.objectValue(self, value, mutable);
    if ((try instance.owner.scene.getNode(instance.index)).* != .picture) return error.ExpectedPicture;
    return instance;
}

/// Animation clips, staged timeline builder operations and snapshots.
pub fn invoke(self: *Runtime, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    switch (id) {
        .animate, .animate_prop => {
            const instance = try object_handles.objectValue(self, arg.object, false);
            const property = try string(arg.property);
            const duration = if (arg.duration) |value| try numeric(value) else 0;
            const center: ?g.Point = if (arg.center) |value| try point(value) else null;
            const options: AnimationState.Options = .{
                .easing = if (arg.easing) |value| try AnimationState.easing(value) else .linear,
                .center = center,
                .phase = if (arg.phase) |value| try numeric(value) else 0,
                .repeat = if (arg.repeat) |value| try boolean(value) else false,
                .smil = if (arg.smil) |value| try boolean(value) else false,
            };
            const clip = try Clip.parseAnimate(self.gpa, arg.object.object, property, arg.value, duration, options, self);
            _ = instance;
            return storeClip(self, clip);
        },
        .motion => {
            _ = try object_handles.objectValue(self, arg.object, false);
            const duration = try numeric(arg.duration);
            const keys = if (arg.keys) |value| try sequence(value) else null;
            const rotate = if (arg.rotate) |value| try string(value) else "auto";
            const options: AnimationState.Options = .{
                .easing = if (arg.easing) |value| try AnimationState.easing(value) else .linear,
                .phase = if (arg.phase) |value| try numeric(value) else 0,
                .repeat = if (arg.repeat) |value| try boolean(value) else false,
                .smil = if (arg.smil) |value| try boolean(value) else false,
            };
            const clip = try Clip.parseMotion(self.gpa, arg.object.object, arg.curve, duration, keys, rotate, options, self);
            return storeClip(self, clip);
        },
        .eased => {
            const idx = try checkedIndex(arg.clip, .clip, self.clips.items.len);
            const curve = try AnimationState.easing(arg.easing);
            var copy = try self.clips.items[idx].clone(self.gpa);
            copy.easing = curve;
            return storeClip(self, copy);
        },
        .animation_append => {
            const target = try requirePicture(self, arg.target, true);
            const idx = try checkedIndex(arg.clip, .clip, self.clips.items.len);
            const clip = &self.clips.items[idx];
            const instance = try object_handles.objectValue(self, .{ .object = clip.target }, false);
            if (anim.Property.targetsPath(clip.propertyTag()) and instance.owner.hasResolvedStroke(instance.index)) {
                return error.UnsupportedResolvedStrokeAnimation;
            }
            try target.owner.animation_state.appendClip(&instance.owner.scene, instance.index, clip);
            return .unit;
        },
        .animation_trigger => {
            const target = try requirePicture(self, arg.target, true);
            try target.owner.animation_state.trigger();
            return .unit;
        },
        .animation_begin_parallel => {
            const target = try requirePicture(self, arg.target, true);
            try target.owner.animation_state.beginParallel();
            return .unit;
        },
        .animation_end_parallel => {
            const target = try requirePicture(self, arg.target, true);
            try target.owner.animation_state.endParallel();
            return .unit;
        },
        .animation_snapshot => {
            const target = try requirePicture(self, arg.target, false);
            var selected = try target.owner.viewWithBounds(self.gpa, target.index, renderer.FrameBounds{ .frames = self.frames.items });
            defer selected.deinit();
            const still = selected.still(self.scene_allocator, self.gpa, try numeric(arg.time)) catch |err| {
                self.native_message = switch (err) {
                    error.UnsupportedSnapshotStroke => "a snapshot of a stroke or stroke width animation needs a path that already has a stroke",
                    else => return err,
                };
                return err;
            };
            return object_handles.sceneResult(self, still, 0);
        },
        else => comptime unreachable,
    }
}

test "explicit nib animations preserve transform tracks and reject unnormalized stroke tracks" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var runtime = try Runtime.init(a, a, &unused_library, .{});
    defer runtime.deinit();
    const picture = try builtin_calls.invoke(&runtime, a, .picture, &.{});
    const path_value = try builtin_calls.invoke(&runtime, a, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 10, .y = 10 } } });
    const nib = try builtin_calls.invoke(&runtime, a, .pencircle, &.{.{ .int = 3 }});
    const id = try builtin_calls.invoke(&runtime, a, .append, &.{ picture, try builtin_calls.invoke(&runtime, a, .draw, &.{ path_value, nib }) });
    const scalar_keys = types.listView(&.{ types.listView(&.{ .{ .int = 0 }, .{ .int = 0 } }), types.listView(&.{ .{ .int = 1 }, .{ .int = 1 } }) });
    const width_clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ id, .{ .string = "stroke_width" }, scalar_keys, .{ .int = 1 } });
    try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .animation_append, &.{ picture, width_clip }));
    const black = try builtin_calls.invoke(&runtime, a, .rgb, &.{ .{ .int = 0 }, .{ .int = 0 }, .{ .int = 0 } });
    const color_keys = types.listView(&.{ types.listView(&.{ .{ .int = 0 }, black }), types.listView(&.{ .{ .int = 1 }, black }) });
    for ([_][]const u8{ "stroke", "fill" }) |prop| {
        const clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ id, .{ .string = prop }, color_keys, .{ .int = 1 } });
        try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .animation_append, &.{ picture, clip }));
    }
    const path_keys = types.listView(&.{ types.listView(&.{ .{ .int = 0 }, path_value }), types.listView(&.{ .{ .int = 1 }, path_value }) });
    const path_clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ id, .{ .string = "path" }, path_keys, .{ .int = 1 } });
    try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .animation_append, &.{ picture, path_clip }));

    const target = testOwner(picture);
    try std.testing.expectEqual(@as(usize, 0), target.animation_state.tracks.len());
    const op_clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ id, .{ .string = "opacity" }, scalar_keys, .{ .int = 1 } });
    _ = try builtin_calls.invoke(&runtime, a, .animation_append, &.{ picture, op_clip });
    try std.testing.expectEqual(@as(usize, 1), target.animation_state.tracks.len());
    const group = try builtin_calls.invoke(&runtime, a, .append, &.{ picture, try builtin_calls.invoke(&runtime, a, .picture, &.{}), try builtin_calls.invoke(&runtime, a, .scale, &.{.{ .int = 1 }}) });
    _ = try builtin_calls.invoke(&runtime, a, .append, &.{ group, try builtin_calls.invoke(&runtime, a, .draw, &.{ path_value, nib }) });
    const group_clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ group, .{ .string = "stroke_width" }, scalar_keys, .{ .int = 1 } });
    try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .animation_append, &.{ picture, group_clip }));
}

test "animated ancestors constrain placed subtrees and style changes without rejecting transform tracks" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var runtime = try Runtime.init(a, a, &unused_library, .{});
    defer runtime.deinit();
    const picture = try builtin_calls.invoke(&runtime, a, .picture, &.{});
    const transform = try builtin_calls.invoke(&runtime, a, .scale, &.{.{ .int = 1 }});
    const group = try builtin_calls.invoke(&runtime, a, .append, &.{ picture, try builtin_calls.invoke(&runtime, a, .picture, &.{}), transform });
    const keys = types.listView(&.{ types.listView(&.{ .{ .int = 0 }, .{ .int = 1 } }), types.listView(&.{ .{ .int = 1 }, .{ .int = 2 } }) });
    const sw_clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ group, .{ .string = "stroke_width" }, keys, .{ .int = 1 } });
    _ = try builtin_calls.invoke(&runtime, a, .animation_append, &.{ picture, sw_clip });
    const path_value = try builtin_calls.invoke(&runtime, a, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 10, .y = 10 } } });
    const nib = try builtin_calls.invoke(&runtime, a, .pensquare, &.{.{ .int = 3 }});
    const ordinary = try builtin_calls.invoke(&runtime, a, .append, &.{ group, try builtin_calls.invoke(&runtime, a, .draw, &.{path_value}) });
    const scene = &(try object_handles.objectValue(&runtime, ordinary, false)).owner.scene;
    const previous = (try scene.getNode(ordinary.object.index)).path.style;
    try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .object_style, &.{ ordinary, .omitted, nib }));
    try std.testing.expectEqualDeep(previous, (try scene.getNode(ordinary.object.index)).path.style);
    const rejected = try builtin_calls.invoke(&runtime, a, .draw, &.{ path_value, nib });
    try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .append, &.{ group, rejected }));
    try std.testing.expectEqual(@as(usize, 1), testOwner(picture).animation_state.tracks.len());

    try std.testing.expect((try (try object_handles.objectValue(&runtime, rejected, false)).owner.scene.parentObject(rejected.object.index)) == null);
    const nested = try builtin_calls.invoke(&runtime, a, .append, &.{ group, try builtin_calls.invoke(&runtime, a, .picture, &.{}) });
    const source = try builtin_calls.invoke(&runtime, a, .picture, &.{});
    _ = try builtin_calls.invoke(&runtime, a, .append, &.{ source, rejected });
    try std.testing.expectError(error.UnsupportedResolvedStrokeAnimation, builtin_calls.invoke(&runtime, a, .append, &.{ nested, source }));
    try std.testing.expect((try testOwner(source).scene.parentObject(source.object.index)) == null);
    try std.testing.expect((try testOwner(rejected).scene.parentObject(rejected.object.index)).?.eql(testOwner(source).scene.object(source.object.index)));
    const moving = try builtin_calls.invoke(&runtime, a, .picture, &.{});
    const rot_clip = try builtin_calls.invoke(&runtime, a, .animate, &.{ moving, .{ .string = "rotate" }, keys, .{ .int = 1 } });
    _ = try builtin_calls.invoke(&runtime, a, .animation_append, &.{ moving, rot_clip });
    _ = try builtin_calls.invoke(&runtime, a, .append, &.{ moving, source });
    try std.testing.expect((try testOwner(source).scene.parentObject(source.object.index)).?.eql(testOwner(moving).scene.object(moving.object.index)));
    try std.testing.expect(testOwner(source).hasResolvedStroke(source.object.index));
    var selected = try testOwner(picture).view(a, picture.object.index);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 1), selected.tracks.items.len);
}
