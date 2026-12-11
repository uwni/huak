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
pub const TargetValue = Clip.TargetValue;
pub const ClipSpec = Clip.ClipSpec;
pub const Options = Clip.Options;
pub const easing = Clip.parseEasing;

const AnimationState = @This();

pub const TargetKey = struct { scene: *const Scene, index: Scene.Index };
pub const ChannelKey = struct { scene: *const Scene, index: Scene.Index, property: std.meta.Tag(core.Property) };
pub const ParallelFrame = struct { start: f64, max_end: f64 };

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
    track: core.Track,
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
    return self.arena.queryCapacity() +
        self.parallel_stack.capacity * @sizeOf(ParallelFrame);
}

pub fn hasTarget(self: *const AnimationState, scene: *const Scene, index: Scene.Index) bool {
    return self.target_ids.contains(.{ .scene = scene, .index = index });
}

pub fn trigger(self: *AnimationState) !void {
    if (self.parallel_stack.items.len != 0) return error.TriggerInsideTogether;
    if (self.stage_count == std.math.maxInt(u32)) return error.InvalidTiming;
    self.stage_count += 1;
    self.cursor = 0;
}

pub fn beginParallel(self: *AnimationState) !void {
    const start = if (self.parallel_stack.items.len != 0)
        self.parallel_stack.items[self.parallel_stack.items.len - 1].start
    else
        self.cursor;
    try self.parallel_stack.append(self.arena.child_allocator, .{ .start = start, .max_end = start });
}

pub fn endParallel(self: *AnimationState) !void {
    if (self.parallel_stack.items.len == 0) return error.UnbalancedAnimationGroup;
    const frame = self.parallel_stack.pop().?;
    if (self.parallel_stack.items.len != 0) {
        const parent = &self.parallel_stack.items[self.parallel_stack.items.len - 1];
        parent.max_end = @max(parent.max_end, frame.max_end);
    } else {
        self.cursor = frame.max_end;
    }
}

/// Commit a validated Clip onto this timeline's current `(stage, cursor)`.
pub fn appendClip(self: *AnimationState, target_scene: *const Scene, target_index: Scene.Index, clip: *const Clip) !void {
    const alloc = self.arena.allocator();
    const gpa = self.arena.child_allocator;
    const prop_tag = clip.propertyTag();
    const stage = self.stage_count - 1;
    const start_t = if (self.parallel_stack.items.len != 0)
        self.parallel_stack.items[self.parallel_stack.items.len - 1].start
    else
        self.cursor;

    const property: core.Property = switch (clip.spec) {
        .keys => |prop| try Clip.dupeProperty(alloc, prop),
        .to => |to_value| try self.resolveToProperty(target_scene, target_index, to_value, clip.duration_seconds == 0 and stage == 0 and start_t == 0),
    };
    const track: core.Track = .{
        .target = 1,
        .property = property,
        .stage = stage,
        .delay_seconds = start_t,
        .duration_seconds = clip.duration_seconds,
        .repeat = clip.repeat,
        .easing = clip.easing,
        .phase = clip.phase,
        .smil = clip.smil,
    };
    try track.validateProperties();

    var replaceable: ?*Entry = null;
    var cur = self.tracks.first;
    while (cur) |node| : (cur = node.next) {
        const entry: *Entry = @alignCast(@fieldParentPtr("node", node));
        if (entry.target_scene != target_scene or entry.target_index != target_index) continue;
        if (std.meta.activeTag(entry.track.property) != prop_tag) continue;
        if (entry.track.stage == stage and entry.track.delay_seconds == start_t and entry.track.duration_seconds == 0) {
            replaceable = entry;
            continue;
        }
        var existing = entry.track;
        existing.target = 1;
        if (core.tracksConflict(&existing, &track)) return error.ConflictingTracks;
    }

    try self.target_ids.put(gpa, .{ .scene = target_scene, .index = target_index }, {});
    if (endValue(property)) |final| {
        try self.last_values.put(gpa, .{ .scene = target_scene, .index = target_index, .property = prop_tag }, final);
    }
    if (replaceable) |entry| {
        entry.track = track;
    } else {
        const entry = try alloc.create(Entry);
        entry.* = .{ .target_scene = target_scene, .target_index = target_index, .track = track };
        if (self.last) |last| last.insertAfter(&entry.node) else self.tracks.prepend(&entry.node);
        self.last = &entry.node;
    }

    if (!clip.repeat) {
        const end_t = start_t + clip.duration_seconds;
        if (self.parallel_stack.items.len != 0) {
            const top = &self.parallel_stack.items[self.parallel_stack.items.len - 1];
            top.max_end = @max(top.max_end, end_t);
        } else {
            self.cursor = end_t;
        }
    }
}

fn resolveToProperty(self: *AnimationState, target_scene: *const Scene, target_index: Scene.Index, to_value: TargetValue, initial_setup: bool) !core.Property {
    const alloc = self.arena.allocator();
    const key: ChannelKey = .{ .scene = target_scene, .index = target_index, .property = to_value.propertyTag() };
    const prev = if (initial_setup) null else self.last_values.get(key);
    return switch (to_value) {
        .translate => |dest| blk: {
            const from = if (initial_setup) dest else if (prev) |p| p.translate else geometry.Point.zero;
            break :blk .{ .translate = try alloc.dupe(core.PointKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest } }) };
        },
        .scale => |dest| blk: {
            const from = if (initial_setup) dest else if (prev) |p| p.scale else geometry.Point{ .x = 1, .y = 1 };
            break :blk .{ .scale = try alloc.dupe(core.PointKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest } }) };
        },
        .rotate => |dest| blk: {
            const from = if (initial_setup) dest.angle else if (prev) |p| p.rotate.angle else 0;
            break :blk .{ .rotate = .{ .center = dest.center, .keys = try alloc.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest.angle } }) } };
        },
        .opacity => |dest| blk: {
            const from = if (initial_setup) dest else if (prev) |p| p.opacity else 1;
            break :blk .{ .opacity = try alloc.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest } }) };
        },
        .fill => |dest| blk: {
            const from = if (initial_setup) dest else if (prev) |p| p.fill else try baseFillColor(target_scene, target_index);
            break :blk .{ .fill = try alloc.dupe(core.ColorKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest } }) };
        },
        .stroke => |dest| blk: {
            const from = if (initial_setup) dest else if (prev) |p| p.stroke else try baseStrokeColor(target_scene, target_index);
            break :blk .{ .stroke = try alloc.dupe(core.ColorKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest } }) };
        },
        .stroke_width => |dest| blk: {
            const from = if (initial_setup) dest else if (prev) |p| p.stroke_width else try baseStrokeWidth(target_scene, target_index);
            break :blk .{ .stroke_width = try alloc.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = from }, .{ .time = 1, .value = dest } }) };
        },
        .path => |dest| blk: {
            const dest_copy = try alloc.dupe(Path.Segment, dest);
            const from_copy = if (initial_setup) dest_copy else if (prev) |p| p.path else try alloc.dupe(Path.Segment, try basePathSegments(target_scene, target_index));
            break :blk .{ .path = try alloc.dupe(core.PathKey, &.{ .{ .time = 0, .value = from_copy }, .{ .time = 1, .value = dest_copy } }) };
        },
    };
}

fn baseFillColor(scene: *const Scene, index: Scene.Index) !DisplayList.Color {
    const node = try scene.getNode(index);
    if (node.* != .path) return error.ExpectedPathObject;
    const paint = node.path.style.fill orelse return error.InvalidColor;
    return switch (paint) {
        .color => |c| c,
        .gradient => error.InvalidColor,
    };
}

fn baseStrokeColor(scene: *const Scene, index: Scene.Index) !DisplayList.Color {
    const node = try scene.getNode(index);
    if (node.* != .path) return error.ExpectedPathObject;
    const pen = node.path.style.pen orelse return error.InvalidColor;
    return switch (pen.paint) {
        .color => |c| c,
        .gradient => error.InvalidColor,
    };
}

fn baseStrokeWidth(scene: *const Scene, index: Scene.Index) !f64 {
    const node = try scene.getNode(index);
    if (node.* != .path) return error.ExpectedPathObject;
    const pen = node.path.style.pen orelse return error.InvalidWidth;
    return pen.width;
}

fn basePathSegments(scene: *const Scene, index: Scene.Index) ![]const Path.Segment {
    const node = try scene.getNode(index);
    if (node.* != .path) return error.ExpectedPathObject;
    const ref = node.path.path;
    return scene.storage.segments.items[ref.first..][0..ref.count];
}

fn endValue(property: core.Property) ?TargetValue {
    return switch (property) {
        .translate => |keys| .{ .translate = keys[keys.len - 1].value },
        .scale => |keys| .{ .scale = keys[keys.len - 1].value },
        .rotate => |rot| .{ .rotate = .{ .center = rot.center, .angle = rot.keys[rot.keys.len - 1].value } },
        .opacity => |keys| .{ .opacity = keys[keys.len - 1].value },
        .fill => |keys| .{ .fill = keys[keys.len - 1].value },
        .stroke => |keys| .{ .stroke = keys[keys.len - 1].value },
        .stroke_width => |keys| .{ .stroke_width = keys[keys.len - 1].value },
        .path => |keys| .{ .path = keys[keys.len - 1].value },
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

    // Instant initial opacity 0 followed immediately by fade-in collapses cleanly.
    var c0 = try Clip.parseAnimate(t.allocator, obj, "opacity", .{ .int = 0 }, 0, .{}, null);
    defer c0.deinit(t.allocator);
    try state.appendClip(&scene, id, &c0);
    var c1 = try Clip.parseAnimate(t.allocator, obj, "opacity", .{ .int = 1 }, 0.4, .{}, null);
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
    const t0 = it.next().?.track;
    try t.expectEqual(@as(u32, 0), t0.stage);
    try t.expectEqual(@as(f64, 0), t0.property.opacity[0].value);
    try t.expectEqual(@as(f64, 1), t0.property.opacity[1].value);
    const t1 = it.next().?.track;
    try t.expectEqual(@as(f64, 0.4), t1.delay_seconds);
    try t.expectEqual(@as(f64, 10), t1.property.translate[1].value.x);
    _ = it.next().?; // scale
    const t3 = it.next().?.track;
    try t.expectEqual(@as(u32, 1), t3.stage);
    try t.expectEqual(@as(f64, 0), t3.delay_seconds);
    try t.expectEqual(@as(f64, 10), t3.property.translate[0].value.x);
    try t.expectEqual(@as(f64, 30), t3.property.translate[1].value.x);
    try t.expect(it.next() == null);
}
