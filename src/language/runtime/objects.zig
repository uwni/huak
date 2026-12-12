//! Language-owned drawing storage and immutable render selections. Object
//! identity survives placement; selection borrows geometry and animation keys.
const std = @import("std");
const Scene = @import("../../drawing/Scene.zig");
const AnimationState = @import("../AnimationState.zig");
const core_animation = @import("../../animation/root.zig");
const evaluate = @import("../../animation/evaluate.zig");
const Path = @import("../../drawing/path/Path.zig");

pub const Owner = struct {
    scene: Scene,
    owner_index: u32,
    animation_state: AnimationState,

    pub fn fromScene(scene: *const Scene) *Owner {
        return @fieldParentPtr("scene", @constCast(scene));
    }

    pub fn takeStorage(self: *Owner) Storage {
        const result: Storage = .{ .picture = Scene.ownership.takeStorage(&self.scene), .animation_state = self.animation_state };
        self.animation_state = .init(result.animation_state.arena.child_allocator);
        return result;
    }

    /// IDs are generated only for animated objects and are unique across stores.
    /// Worker adoption updates owner_index before any output is selected.
    pub fn identity(self: *const Owner, index: u32) u64 {
        return (@as(u64, self.owner_index) << @bitSizeOf(u32)) | (@as(u64, index) + 1);
    }

    pub fn hasResolvedStroke(self: *const Owner, index: Scene.Index) bool {
        return hasResolvedStrokeInSubtree(self.scene.object(index));
    }

    fn hasResolvedStrokeInSubtree(object_: Scene.Object) bool {
        const command = object_.scene.getNode(object_.index) catch return false;
        if (command.* == .path) {
            if (command.path.style.pen) |pen| if (pen.resolvesStroke()) return true;
        }
        var children = object_.scene.children(object_.index) catch return false;
        while (children.next()) |child| if (hasResolvedStrokeInSubtree(child)) return true;
        return false;
    }

    /// Reject path-targeting animations on targets containing a resolved physical-nib stroke.
    pub fn requirePathAnimationTarget(self: *const Owner, index: Scene.Index, property: std.meta.Tag(core_animation.Property)) !void {
        if (core_animation.Property.targetsPath(property) and self.hasResolvedStroke(index)) {
            return error.UnsupportedResolvedStrokeAnimation;
        }
    }

    /// Reject placing `source` under `target` (or adding a resolved stroke to
    /// `target` when `source == null`) if any ancestor timeline has a
    /// path-targeting track that would cover a resolved physical-nib stroke.
    pub fn checkPathAnimationStroke(target: Scene.Object, source: ?Scene.Object) !void {
        var source_has_stroke: ?bool = if (source == null) true else null;
        var ancestor: ?Scene.Object = target;
        while (ancestor) |node| : (ancestor = try node.scene.parentObject(node.index)) {
            const owner = fromScene(node.scene);
            var tracks = owner.animation_state.iterator();
            while (tracks.next()) |entry| {
                if (!core_animation.Property.targetsPath(std.meta.activeTag(entry.property))) continue;
                if (entry.target_scene.contains(entry.target_index, target)) {
                    const has_stroke = source_has_stroke orelse blk: {
                        const s = source.?;
                        const computed = fromScene(s.scene).hasResolvedStroke(s.index);
                        source_has_stroke = computed;
                        break :blk computed;
                    };
                    if (has_stroke) return error.UnsupportedResolvedStrokeAnimation;
                }
                if (source) |src| {
                    if (src.scene.contains(src.index, entry.target_scene.object(entry.target_index)) and
                        fromScene(entry.target_scene).hasResolvedStroke(entry.target_index))
                    {
                        return error.UnsupportedResolvedStrokeAnimation;
                    }
                }
            }
        }
    }

    const Identifier = struct {
        root_owner: *const Owner,
        root_index: Scene.Index,

        pub fn identifier(self: @This(), object_: Scene.Object) u64 {
            const target_owner = fromScene(object_.scene);
            var cur: ?Scene.Object = object_;
            while (cur) |node| {
                const owner = fromScene(node.scene);
                if (owner.animation_state.hasTarget(object_.scene, object_.index)) return target_owner.identity(object_.index);
                if (owner == self.root_owner and node.index == self.root_index) break;
                cur = node.scene.parentObject(node.index) catch break;
            }
            return 0;
        }
    };

    pub fn view(self: *Owner, allocator: std.mem.Allocator, index: Scene.Index) !View {
        return self.viewWithBounds(allocator, index, null);
    }

    pub fn viewWithBounds(self: *Owner, allocator: std.mem.Allocator, index: Scene.Index, labels: anytype) !View {
        const settings = (try self.scene.settings(index)).*;
        const ids_ctx: Identifier = .{ .root_owner = self, .root_index = index };
        var result: View = .{
            .snapshot = try Scene.snapshots.snapshotWithBounds(&self.scene, allocator, index, ids_ctx, labels),
            .settings = settings,
        };
        errdefer result.deinit();
        // Export IDs follow drawing order, independently of worker allocation
        // and storage pages. Object handles retain their own stable identity.
        var ids: std.AutoHashMapUnmanaged(u64, u64) = .empty;
        defer ids.deinit(allocator);
        for (result.snapshot.ids.items, 0..) |*id, position| {
            if (id.* == 0) continue;
            const exported = position + 1;
            try ids.put(allocator, id.*, exported);
            id.* = exported;
        }
        for (result.snapshot.owners.keys()) |scene| {
            const owner = fromScene(scene);
            if (owner.animation_state.parallel_stack.items.len != 0) return error.UnbalancedAnimationGroup;
            var tracks = owner.animation_state.iterator();
            var contributed = false;
            while (tracks.next()) |entry| {
                const target_owner = fromScene(entry.target_scene);
                const target = ids.get(target_owner.identity(entry.target_index)) orelse continue;
                try target_owner.requirePathAnimationTarget(entry.target_index, std.meta.activeTag(entry.property));
                try result.tracks.append(allocator, entry.toTrack(target));
                contributed = true;
            }
            if (contributed) result.stage_count = @max(result.stage_count, owner.animation_state.stage_count);
        }
        return result;
    }
};

test "animation follows object placement across stores without ID collisions" {
    const t = std.testing;
    const types = @import("../types.zig");
    var first: Owner = .{ .scene = try Scene.init(t.allocator), .owner_index = 0, .animation_state = .init(t.allocator) };
    defer first.scene.deinit();
    defer first.animation_state.deinit();
    var second: Owner = .{ .scene = try Scene.init(t.allocator), .owner_index = 1, .animation_state = .init(t.allocator) };
    defer second.scene.deinit();
    defer second.animation_state.deinit();
    var curve = try Path.circle(t.allocator, .zero, 5);
    defer curve.deinit();
    const left = try first.scene.addPath(0, &curve, &.{ .fill = .black }, .{});
    const right = try second.scene.addPath(0, &curve, &.{ .fill = .black }, .{});
    const keys: []const types.Value = &.{
        types.listView(&.{ .{ .int = 0 }, .{ .int = 0 } }),
        types.listView(&.{ .{ .int = 1 }, .{ .int = 1 } }),
    };
    var left_clip = try AnimationState.Clip.parseAnimate(t.allocator, .{ .owner = &first, .index = left }, "opacity", types.listView(keys), 2, .{}, null);
    defer left_clip.deinit(t.allocator);
    try first.animation_state.appendClip(&first.scene, left, &left_clip);
    var right_clip = try AnimationState.Clip.parseAnimate(t.allocator, .{ .owner = &second, .index = right }, "opacity", types.listView(keys), 3, .{}, null);
    defer right_clip.deinit(t.allocator);
    try second.animation_state.appendClip(&second.scene, right, &right_clip);
    try Scene.placement.place(&first.scene, 0, second.scene.object(right), null);
    {
        var selected = try first.view(t.allocator, 0);
        defer selected.deinit();
        const tracks = selected.animation().?;
        try t.expectEqual(@as(usize, 2), tracks.tracks.len);
        try t.expect(tracks.tracks[0].target != tracks.tracks[1].target);
        try t.expectEqualSlices(u64, &.{ 0, 2, 3, 0 }, selected.snapshot.ids.items);
        try t.expectEqual(@as(f64, 2), tracks.tracks[0].timing.duration_seconds);
        try t.expectEqual(@as(f64, 3), tracks.tracks[1].timing.duration_seconds);
    }
    try Scene.placement.remove(&second.scene, right);
    try Scene.placement.place(&second.scene, 0, second.scene.object(right), null);
    var selected = try second.view(t.allocator, 0);
    defer selected.deinit();
    const tracks = selected.animation().?;
    try t.expectEqual(@as(usize, 1), tracks.tracks.len);
    try t.expectEqual(@as(u64, 2), tracks.tracks[0].target);
    try t.expectEqual(@as(f64, 3), tracks.tracks[0].timing.duration_seconds);
    try t.expect(!tracks.tracks[0].timing.repeat);
}

/// A rendering job owns references to these allocations, never a mutable VM.
pub const Storage = struct {
    picture: @import("../../drawing/Storage.zig"),
    animation_state: AnimationState,

    pub fn deinit(self: *Storage) void {
        self.picture.deinit();
        self.animation_state.deinit();
        self.* = undefined;
    }
};

pub const View = struct {
    snapshot: Scene.Snapshot,
    tracks: std.ArrayList(core_animation.Track) = .empty,
    stage_count: u32 = 1,
    settings: Scene.Settings,

    pub fn deinit(self: *View) void {
        self.tracks.deinit(self.snapshot.picture.storage.allocator);
        self.snapshot.deinit();
        self.* = undefined;
    }

    /// Borrow the selected tracks. Validate them when preparing an output,
    /// before publication; reading an immutable view does not revalidate it.
    pub fn animation(self: *const View) ?core_animation.Animation {
        if (self.tracks.items.len == 0) return null;
        return .{
            .stage_count = self.stage_count,
            .tracks = self.tracks.items,
        };
    }

    /// A static, independently owned copy `seconds` into stage 0, as the SVG
    /// export plays it. It keeps the canvas size but no tracks.
    pub fn still(self: *const View, allocator: std.mem.Allocator, scratch: std.mem.Allocator, seconds: f64) !Scene {
        var copied = try self.snapshot.picture.copy(allocator);
        errdefer copied.deinit();
        // Commands become nodes in order; end markers are not nodes.
        const nodes = try scratch.alloc(Scene.Index, copied.commands.items.len);
        defer scratch.free(nodes);
        var count: Scene.Index = 0;
        for (copied.commands.items, nodes) |command, *node| {
            node.* = count;
            if (command != .pop) count += 1;
        }
        var scene = try Scene.ownership.fromDisplayList(&copied);
        errdefer scene.deinit();
        // A root wrapper, when added, precedes every converted command.
        const wrap = @as(Scene.Index, @intCast(scene.nodes.items.len)) - count;
        (try scene.settings(0)).* = .{ .size = self.settings.size, .svg_mesh = self.settings.svg_mesh };
        const timing = self.animation() orelse return scene;
        try timing.validate();
        if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidTiming;
        const Key = struct { target: u64, property: std.meta.Tag(core_animation.Property) };
        var selectors: std.array_hash_map.Auto(Key, evaluate.ChannelSelector) = .empty;
        defer selectors.deinit(scratch);
        for (self.tracks.items) |*track| {
            const key: Key = .{ .target = track.target, .property = std.meta.activeTag(track.property) };
            const entry = try selectors.getOrPut(scratch, key);
            if (!entry.found_existing) entry.value_ptr.* = .{};
            entry.value_ptr.observe(track, seconds);
        }
        const actives = try scratch.alloc(evaluate.Active, selectors.count());
        defer scratch.free(actives);
        for (selectors.values(), actives) |selector, *active| {
            active.* = (try selector.finish(seconds)).?;
        }
        // Selection IDs are command positions plus one.
        const Locate = struct {
            fn node(map: []const Scene.Index, offset: Scene.Index, target: u64) !Scene.Index {
                if (target == 0 or target > map.len) return error.InvalidAnimationTarget;
                return offset + map[@intCast(target - 1)];
            }
        };
        const keys_list = selectors.keys();
        // Wrappers nest outermost first, so the innermost applies first.
        var remaining = keys_list.len;
        while (remaining > 0) {
            remaining -= 1;
            const active = actives[remaining];
            if (try evaluate.transform(scratch, active.track, active.at)) |value| {
                try scene.applyTransform(try Locate.node(nodes, wrap, keys_list[remaining].target), value);
            }
        }
        // Paints are set before the opacity that scales them.
        for (keys_list, actives) |key, active| if (core_animation.Property.targetsPath(key.property)) {
            try paintStill(&scene, scratch, try Locate.node(nodes, wrap, key.target), active.track, active.at);
        };
        for (keys_list, actives) |key, active| if (key.property == .opacity) {
            try opacityStill(&scene, try Locate.node(nodes, wrap, key.target), evaluate.scalar(active.track.property.opacity, active.track.easing, active.at));
        };
        return scene;
    }
};

fn paintStill(scene: *Scene, scratch: std.mem.Allocator, index: Scene.Index, track: *const core_animation.Track, at: f64) !void {
    const target = (try scene.uniquePath(index)).index;
    if (track.property == .path) {
        var shape = Path.init(scratch);
        defer shape.deinit();
        try evaluate.path(&shape, track.property.path, track.easing, at);
        return scene.setPath(target, &shape);
    }
    var style = (try scene.getNode(target)).path.style.*;
    switch (track.property) {
        .fill => |keys| style.fill = .{ .color = evaluate.color(keys, track.easing, at) },
        .stroke => |keys| {
            var pen = style.pen orelse return error.UnsupportedSnapshotStroke;
            pen.paint = .{ .color = evaluate.color(keys, track.easing, at) };
            style.pen = pen;
        },
        .stroke_width => |keys| {
            var pen = style.pen orelse return error.UnsupportedSnapshotStroke;
            pen.width = evaluate.scalar(keys, track.easing, at);
            style.pen = pen;
        },
        else => unreachable,
    }
    try scene.setStyle(target, &style);
}

/// Opacity 0 hides the object and 1 leaves it unchanged. Any other value is
/// group opacity, as SVG playback blends the object. A picture takes it on in
/// its own opacity. A path with one solid paint carries it in that paint,
/// which is the same and needs no layer. Anything else is put in a picture
/// of its own at that opacity.
fn opacityStill(scene: *Scene, index: Scene.Index, value: f64) !void {
    if (value >= 1) return;
    if (value <= 0) return scene.setVisible(index, false);
    switch ((try scene.getNode(index)).*) {
        .picture => |group| return scene.setOpacity(index, group.opacity * value),
        .path => |draw| if ((draw.style.fill == null) != (draw.style.pen == null)) {
            var style = draw.style.*;
            const paint = if (style.fill) |*fill| fill else &style.pen.?.paint;
            if (paint.* == .color) {
                paint.color.a *= value;
                return scene.setStyle(index, &style);
            }
        },
        .label => {},
    }
    try scene.setOpacity(try Scene.placement.enclose(scene, index), value);
}
