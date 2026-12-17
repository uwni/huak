//! Per-picture staged timeline state for DSL animations. Retains immutable key
//! geometry, object targets, sequential/parallel cursor state and chaining
//! history; never renders frame samples.
const std = @import("std");
const core = @import("../animation/root.zig");
const geometry = @import("../drawing/geometry.zig");
const DisplayList = @import("../drawing/DisplayList.zig");
const Path = @import("../drawing/path/Path.zig");
const Scene = @import("../drawing/Scene.zig");
const types = @import("types.zig");
pub const Clip = @import("AnimationClip.zig");
const TargetValue = Clip.TargetValue;

const AnimationState = @This();

const TargetKey = struct { scene: *const Scene, index: Scene.Index };
const ChannelKey = struct { scene: *const Scene, index: Scene.Index, property: std.meta.Tag(core.Property) };
const ParallelFrame = struct { start: f64, max_end: f64 };

/// Tracks and keys are immutable and share their owner's lifetime.
arena: std.heap.ArenaAllocator,
tracks: std.SinglyLinkedList = .{},
last: ?*std.SinglyLinkedList.Node = null,
/// Targeted object instances, for constant-time export selection.
target_ids: std.AutoHashMapUnmanaged(TargetKey, void) = .empty,
/// Latest value per `(object, property)` for automatic single-target chaining.
last_values: std.AutoHashMapUnmanaged(ChannelKey, TargetValue) = .empty,
stage_count: u32 = 1,
cursor: f64 = 0,
parallel_stack: std.ArrayList(ParallelFrame) = .empty,

pub const Entry = struct {
    node: std.SinglyLinkedList.Node = .{},
    target_scene: *const Scene,
    target_index: Scene.Index,
    property: core.Property,
    timing: core.Timing,
    easing: core.Easing,
    smil: bool,
    fallback: core.Fallback,

    pub fn toTrack(self: *const Entry, target: u64) core.Track {
        return .{
            .target = target,
            .property = self.property,
            .timing = self.timing,
            .easing = self.easing,
            .smil = self.smil,
            .fallback = self.fallback,
        };
    }
};

pub const Iterator = struct {
    node: ?*const std.SinglyLinkedList.Node,

    pub fn next(self: *Iterator) ?*const Entry {
        const node = self.node orelse return null;
        self.node = node.next;
        return @alignCast(@fieldParentPtr("node", node));
    }
};

pub fn iterator(self: *const AnimationState) Iterator {
    return .{ .node = self.tracks.first };
}

pub fn init(allocator: std.mem.Allocator) AnimationState {
    return .{ .arena = .init(allocator) };
}

pub fn deinit(self: *AnimationState) void {
    const gpa = self.arena.child_allocator;
    self.target_ids.deinit(gpa);
    self.last_values.deinit(gpa);
    self.parallel_stack.deinit(gpa);
    self.arena.deinit();
    self.* = undefined;
}

pub fn allocatedBytes(self: *const AnimationState) usize {
    const metadata_bytes = @sizeOf(std.meta.Child(@TypeOf(self.target_ids.metadata.?)));
    return self.arena.queryCapacity() +
        self.target_ids.capacity() * (@sizeOf(TargetKey) + metadata_bytes) +
        self.last_values.capacity() * (@sizeOf(ChannelKey) + @sizeOf(TargetValue) + metadata_bytes) +
        self.parallel_stack.capacity * @sizeOf(ParallelFrame);
}

pub fn hasTarget(self: *const AnimationState, scene: *const Scene, index: Scene.Index) bool {
    return self.target_ids.contains(.{ .scene = scene, .index = index });
}

pub fn isEmpty(self: *const AnimationState) bool {
    return self.tracks.first == null and self.stage_count == 1 and self.parallel_stack.items.len == 0;
}

fn currentStart(self: *const AnimationState) f64 {
    return if (self.parallel_stack.items.len != 0)
        self.parallel_stack.items[self.parallel_stack.items.len - 1].start
    else
        self.cursor;
}

fn advanceEnd(self: *AnimationState, end_t: f64) void {
    if (self.parallel_stack.items.len != 0) {
        const top = &self.parallel_stack.items[self.parallel_stack.items.len - 1];
        top.max_end = @max(top.max_end, end_t);
    } else {
        self.cursor = @max(self.cursor, end_t);
    }
}

pub fn trigger(self: *AnimationState) !void {
    if (self.parallel_stack.items.len != 0) return error.TriggerInsideTogether;
    if (self.stage_count == std.math.maxInt(u32)) return error.InvalidTiming;
    self.stage_count += 1;
    self.cursor = 0;
}

pub fn beginParallel(self: *AnimationState) !void {
    const start = self.currentStart();
    try self.parallel_stack.append(self.arena.child_allocator, .{ .start = start, .max_end = start });
}

pub fn endParallel(self: *AnimationState) !void {
    if (self.parallel_stack.items.len == 0) return error.UnbalancedAnimationGroup;
    const frame = self.parallel_stack.pop().?;
    self.advanceEnd(frame.max_end);
}

/// Commit a validated Clip onto this timeline's current `(stage, cursor)`.
pub fn appendClip(self: *AnimationState, target_scene: *const Scene, target_index: Scene.Index, clip: *const Clip) !void {
    const alloc = self.arena.allocator();
    const gpa = self.arena.child_allocator;
    const prop_tag = clip.propertyTag();
    var timing = clip.timing;
    timing.stage = self.stage_count - 1;
    timing.delay_seconds = self.currentStart();
    const instant = timing.duration_seconds == 0;
    try timing.validateFor(prop_tag);
    try clip.easing.validateFor(instant);

    var it = self.iterator();
    while (it.next()) |existing| {
        if (existing.target_scene != target_scene or existing.target_index != target_index) continue;
        if (std.meta.activeTag(existing.property) != prop_tag) continue;
        if (core.Timing.conflicts(existing.timing, timing)) return error.ConflictingTracks;
    }

    const property = switch (clip.spec) {
        .keys => |prop| blk: {
            try prop.validate(instant);
            break :blk try Clip.dupeProperty(alloc, prop);
        },
        .to => |to_value| blk: {
            const resolved = try self.resolveToProperty(target_scene, target_index, to_value);
            try resolved.validate(instant);
            break :blk resolved;
        },
    };

    const entry = try alloc.create(Entry);
    try self.target_ids.ensureUnusedCapacity(gpa, 1);
    const final = endValue(property);
    if (final != null) try self.last_values.ensureUnusedCapacity(gpa, 1);

    self.target_ids.putAssumeCapacity(.{ .scene = target_scene, .index = target_index }, {});
    if (final) |val| {
        self.last_values.putAssumeCapacity(.{ .scene = target_scene, .index = target_index, .property = prop_tag }, val);
    }
    entry.* = .{
        .target_scene = target_scene,
        .target_index = target_index,
        .property = property,
        .timing = timing,
        .easing = clip.easing,
        .smil = clip.smil,
        .fallback = clip.fallback,
    };
    if (self.last) |last| last.insertAfter(&entry.node) else self.tracks.prepend(&entry.node);
    self.last = &entry.node;

    if (!timing.repeat) self.advanceEnd(timing.activeWindow().end);
}

fn resolveToProperty(self: *AnimationState, target_scene: *const Scene, target_index: Scene.Index, to_value: TargetValue) !core.Property {
    const alloc = self.arena.allocator();
    const key: ChannelKey = .{ .scene = target_scene, .index = target_index, .property = to_value.propertyTag() };
    const prev = self.last_values.get(key);
    const from_value: TargetValue = switch (to_value) {
        .translate => .{ .translate = if (prev) |p| p.translate else geometry.Point.zero },
        .scale => .{ .scale = if (prev) |p| p.scale else .{ .x = 1, .y = 1 } },
        .rotate => |dest| .{ .rotate = .{
            .center = dest.center orelse if (prev) |p| p.rotate.center.? else geometry.Point.zero,
            .angle = if (prev) |p| p.rotate.angle else 0,
        } },
        .opacity => .{ .opacity = if (prev) |p| p.opacity else 1 },
        .fill => .{ .fill = if (prev) |p| p.fill else try solidColor((try basePath(target_scene, target_index)).path.style.fill) },
        .stroke => .{ .stroke = if (prev) |p| p.stroke else try solidColor(if ((try basePath(target_scene, target_index)).path.style.pen) |pen| pen.paint else null) },
        .stroke_width => .{ .stroke_width = if (prev) |p| p.stroke_width else ((try basePath(target_scene, target_index)).path.style.pen orelse return error.InvalidWidth).width },
        .path => .{ .path = if (prev) |p| p.path else blk: {
            const resolved = try basePath(target_scene, target_index);
            const ref = resolved.path.path;
            break :blk try (try resolved.scene.storage.range(ref)).dupe(alloc);
        } },
    };
    const dest_value: TargetValue = switch (to_value) {
        .path => |dest| .{ .path = try dest.dupe(alloc) },
        else => to_value,
    };
    return Clip.buildRangeProperty(alloc, from_value, dest_value);
}

const ResolvedPath = struct {
    scene: *const Scene,
    path: @FieldType(Scene.Node, "path"),
};

fn basePath(scene: *const Scene, index: Scene.Index) !ResolvedPath {
    const target = try scene.uniquePath(index);
    return .{ .scene = target.scene, .path = (try target.scene.getNode(target.index)).path };
}

fn solidColor(paint: ?DisplayList.Paint) !DisplayList.Color {
    const value = paint orelse return error.InvalidColor;
    return switch (value) {
        .color => |c| c,
        .gradient => error.InvalidColor,
    };
}

fn endValue(property: core.Property) ?TargetValue {
    return switch (property) {
        inline .translate, .scale, .opacity, .fill, .stroke, .stroke_width, .path => |keys, tag| @unionInit(TargetValue, @tagName(tag), keys[keys.len - 1].value),
        .rotate => |rot| .{ .rotate = .{ .center = rot.center, .angle = rot.keys[rot.keys.len - 1].value } },
        .motion => null,
    };
}

test "staged animation adapter chains targets, groups parallel clips and rejects trigger inside together" {
    const t = std.testing;
    var scene = try Scene.init(t.allocator);
    defer scene.deinit();
    var curve = try Path.circle(t.allocator, .zero, 5);
    defer curve.deinit();
    const id = try scene.addPath(0, &curve, &.{ .fill = .black }, .{});
    const obj: types.Object = .{ .owner = &scene, .index = id };

    var state = AnimationState.init(t.allocator);
    defer state.deinit();

    // Zero-duration `<set>` is rejected at document load and on transform properties.
    var load_set = try Clip.parseAnimate(t.allocator, obj, "opacity", .{ .int = 0 }, 0, .{}, null);
    defer load_set.deinit(t.allocator);
    try t.expectError(error.InvalidTiming, state.appendClip(&scene, id, &load_set));
    try t.expectError(error.InvalidTiming, Clip.parseAnimate(t.allocator, obj, "translate", .{ .vec2 = .{ .x = 10, .y = 0 } }, 0, .{}, null));

    // Explicit `from` sets start state directly without a zero-duration track.
    var c1 = try Clip.parseAnimate(t.allocator, obj, "opacity", .{ .int = 1 }, 0.4, .{ .from = .{ .int = 0 } }, null);
    defer c1.deinit(t.allocator);
    try state.appendClip(&scene, id, &c1);
    try t.expectEqual(@as(usize, 1), state.tracks.len());
    try t.expectEqual(@as(f64, 0.4), state.cursor);

    // Parallel block aligns cursor to longest child and rejects nested triggers.
    try state.beginParallel();
    try t.expectError(error.TriggerInsideTogether, state.trigger());
    var c2 = try Clip.parseAnimate(t.allocator, obj, "translate", .{ .vec2 = .{ .x = 10, .y = 0 } }, 0.8, .{}, null);
    defer c2.deinit(t.allocator);
    var c3 = try Clip.parseAnimate(t.allocator, obj, "scale", .{ .vec2 = .{ .x = 2, .y = 2 } }, 0.5, .{}, null);
    defer c3.deinit(t.allocator);
    try state.appendClip(&scene, id, &c2);
    try state.appendClip(&scene, id, &c3);
    try state.endParallel();
    try t.expectApproxEqAbs(@as(f64, 1.2), state.cursor, 1e-12);

    // Trigger starts stage 1 and chains translate from (10, 0) to (30, 5).
    try state.trigger();
    try t.expectEqual(@as(u32, 2), state.stage_count);
    try t.expectEqual(@as(f64, 0), state.cursor);
    var c4 = try Clip.parseAnimate(t.allocator, obj, "translate", .{ .vec2 = .{ .x = 30, .y = 5 } }, 0.6, .{}, null);
    defer c4.deinit(t.allocator);
    try state.appendClip(&scene, id, &c4);

    var it = state.iterator();
    const t0 = it.next().?;
    try t.expectEqual(@as(u32, 0), t0.timing.stage);
    try t.expectEqual(@as(f64, 0), t0.property.opacity[0].value);
    try t.expectEqual(@as(f64, 1), t0.property.opacity[1].value);
    const t1 = it.next().?;
    try t.expectEqual(@as(f64, 0.4), t1.timing.delay_seconds);
    try t.expectEqual(@as(f64, 10), t1.property.translate[1].value.x);
    _ = it.next().?; // scale
    const t3 = it.next().?;
    try t.expectEqual(@as(u32, 1), t3.timing.stage);
    try t.expectEqual(@as(f64, 0), t3.timing.delay_seconds);
    try t.expectEqual(@as(f64, 10), t3.property.translate[0].value.x);
    try t.expectEqual(@as(f64, 30), t3.property.translate[1].value.x);
    try t.expect(it.next() == null);
    try t.expect(state.allocatedBytes() > 0);

    // Single-target paint clip resolves base style through a single-path group across owners.
    var wrapper = try Scene.init(t.allocator);
    defer wrapper.deinit();
    var leaf = try Scene.init(t.allocator);
    defer leaf.deinit();
    const leaf_id = try leaf.addPath(null, &curve, &.{ .fill = .{ .color = .{ .b = 1 } } }, .{});
    try Scene.placement.place(&wrapper, 0, leaf.object(leaf_id), null);
    const group_fill: Clip = .{
        .target = .{ .owner = &wrapper, .index = 0 },
        .spec = .{ .to = .{ .fill = .{ .r = 1 } } },
        .timing = .{ .duration_seconds = 0.5 },
    };
    try state.appendClip(&wrapper, 0, &group_fill);
    var it2 = state.iterator();
    var last_entry: *const Entry = undefined;
    while (it2.next()) |e| last_entry = e;
    try t.expectEqual(DisplayList.Color{ .b = 1 }, last_entry.property.fill[0].value);
    try t.expectEqual(DisplayList.Color{ .r = 1 }, last_entry.property.fill[1].value);

    // Chained `rotate to` inherits the previous center when omitted, and overrides when explicit.
    const pivot: geometry.Point = .{ .x = 12, .y = -4 };
    var r1 = try Clip.parseAnimate(t.allocator, obj, "rotate", .{ .number = 1 }, 0.5, .{ .center = pivot }, null);
    defer r1.deinit(t.allocator);
    try state.appendClip(&scene, id, &r1);
    var r2 = try Clip.parseAnimate(t.allocator, obj, "rotate", .{ .number = 2 }, 0.5, .{}, null);
    defer r2.deinit(t.allocator);
    try state.appendClip(&scene, id, &r2);
    var r3 = try Clip.parseAnimate(t.allocator, obj, "rotate", .{ .number = 3 }, 0.5, .{ .center = .zero }, null);
    defer r3.deinit(t.allocator);
    try state.appendClip(&scene, id, &r3);

    // Negative phase advances the cursor to `activeWindow().end`, so the next clip does not conflict.
    var phased = try Clip.parseAnimate(t.allocator, obj, "opacity", .{ .number = 0.5 }, 2, .{ .phase = -0.25 }, null);
    defer phased.deinit(t.allocator);
    const before_phase = state.cursor;
    try state.appendClip(&scene, id, &phased);
    try t.expectApproxEqAbs(before_phase + 2.5, state.cursor, 1e-12);
    var after_phase = try Clip.parseAnimate(t.allocator, obj, "opacity", .{ .number = 0.25 }, 1, .{}, null);
    defer after_phase.deinit(t.allocator);
    try state.appendClip(&scene, id, &after_phase);

    var it3 = state.iterator();
    var rot_seen: usize = 0;
    while (it3.next()) |e| {
        if (e.property != .rotate) continue;
        switch (rot_seen) {
            0 => try t.expectEqual(pivot, e.property.rotate.center),
            1 => {
                try t.expectEqual(pivot, e.property.rotate.center);
                try t.expectEqual(@as(f64, 1), e.property.rotate.keys[0].value);
                try t.expectEqual(@as(f64, 2), e.property.rotate.keys[1].value);
            },
            2 => try t.expectEqual(geometry.Point.zero, e.property.rotate.center),
            else => unreachable,
        }
        rot_seen += 1;
    }
    try t.expectEqual(@as(usize, 3), rot_seen);
}
