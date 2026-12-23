//! Tests of sparse placement exclusions across storage pages, nested scenes, clones and OOM rollback.
const std = @import("std");
const Path = @import("../../path/Path.zig");
const Scene = @import("../../Scene.zig");
const placement = @import("../../scene/placement.zig");
const snapshots = @import("../../scene/snapshots.zig");
const Index = Scene.Index;

test "sparse exclusions belong to the parent even across storage pages" {
    const t = std.testing;
    const a = t.allocator;
    var parent = try Scene.init(a);
    defer parent.deinit();
    var page = try Scene.init(a);
    defer page.deinit();
    var square = try Path.rectangle(a, .zero, 8, 8);
    defer square.deinit();
    const first = page.object(try page.addPath(null, &square, &.{ .fill = .black }, .{}));
    const second = page.object(try page.addPath(null, &square, &.{ .fill = .black }, .{}));
    try placement.place(&parent, 0, first, null);
    try placement.place(&parent, 0, second, null);
    try t.expectEqual(@as(usize, 40), @sizeOf(@TypeOf(first.link().*)));
    try t.expectEqual(@as(usize, 0), parent.exclusions.capacity);
    try t.expectEqual(@as(usize, 0), page.exclusions.capacity);
    {
        var plain_copy = try parent.copy(a, null, 0);
        defer plain_copy.deinit();
        try t.expectEqual(@as(usize, 0), plain_copy.exclusions.capacity);
    }

    var hole = try Path.rectangle(a, .{ .x = 1, .y = 1 }, 2, 2);
    defer hole.deinit();
    try placement.exclude(&parent, 0, &.{ first, second, first }, hole);
    try t.expectEqual(@as(usize, 1), parent.exclusions.items.len);
    try t.expectEqual(@as(usize, 0), page.exclusions.capacity);
    try t.expectEqual(first.exclusionRef().?, second.exclusionRef().?);
    const saved = second.exclusionRef().?;
    try placement.before(&page, second.index, first);
    try t.expectEqual(saved, second.exclusionRef().?);
    var more = try Path.rectangle(a, .{ .x = 4, .y = 4 }, 1, 1);
    defer more.deinit();
    try placement.exclude(&parent, 0, &.{ first, first }, more);
    try t.expectEqual(saved, second.exclusionRef().?);
    try t.expect(first.exclusionRef().?.first != saved.first);
    var copy = try parent.copy(a, null, 0);
    defer copy.deinit();
    var cloned = try copy.children(0);
    const mask = cloned.next().?.exclusionRef().?;
    try t.expect((try copy.storage.range(mask)).eql(try parent.storage.range(saved)));
    try placement.remove(&page, first.index);
    try t.expect(first.exclusionRef() == null);
    const box = page.object(try placement.enclose(&page, second.index));
    try t.expectEqual(saved, box.exclusionRef().?);
    try t.expect(second.exclusionRef() == null);
    try placement.place(&page, 0, box, null);
    try t.expect(box.exclusionRef() == null);
}

test "nested cross-scene sparse exclusions resolve snap copy and move independently" {
    const t = std.testing;
    const a = t.allocator;
    var root = try Scene.init(a);
    defer root.deinit();
    var mid = try Scene.init(a);
    defer mid.deinit();
    var leaf = try Scene.init(a);
    defer leaf.deinit();
    var other = try Scene.init(a);
    defer other.deinit();
    var square = try Path.rectangle(a, .zero, 10, 10);
    defer square.deinit();
    var outer_hole = try Path.rectangle(a, .zero, 3, 10);
    defer outer_hole.deinit();
    var inner_hole = try Path.rectangle(a, .{ .x = 7, .y = 0 }, 3, 10);
    defer inner_hole.deinit();

    const group = mid.object(try mid.addPicture(null, .{}, null));
    const item = leaf.object(try leaf.addPath(null, &square, &.{ .fill = .black }, .{}));
    try placement.place(&root, 0, group, null);
    try placement.place(&mid, group.index, item, null);
    try placement.exclude(&root, 0, &.{group}, outer_hole);
    try placement.exclude(&mid, group.index, &.{item}, inner_hole);
    try t.expectEqual(@as(Index, 0), group.link().exclusion_id);
    try t.expectEqual(@as(Index, 0), item.link().exclusion_id);
    try t.expect((try root.storage.range(group.exclusionRef().?)).eql(outer_hole.segments.view()));
    try t.expect((try mid.storage.range(item.exclusionRef().?)).eql(inner_hole.segments.view()));

    var from_root = try snapshots.snapshot(&root, a, 0, null);
    defer from_root.deinit();
    var from_leaf = try snapshots.snapshot(&leaf, a, item.index, null);
    defer from_leaf.deinit();
    try t.expectEqualDeep(try from_root.picture.bounds(), try from_leaf.picture.bounds());

    var copied = try root.copy(a, null, 0);
    defer copied.deinit();
    try t.expectEqual(@as(usize, 2), copied.exclusions.items.len);
    var copied_view = try snapshots.snapshot(&copied, a, 0, null);
    defer copied_view.deinit();
    try t.expectEqualDeep(try from_root.picture.bounds(), try copied_view.picture.bounds());

    const outer_saved = group.exclusionRef().?;
    const inner_saved = item.exclusionRef().?;
    try placement.place(&root, 0, group, .translation(2, 0));
    try t.expectEqual(outer_saved, group.exclusionRef().?);
    try placement.place(&other, 0, group, null);
    try t.expect(group.exclusionRef() == null);
    try t.expectEqual(inner_saved, item.exclusionRef().?);
}

fn sparseExcludeFailure(a: std.mem.Allocator) !void {
    const t = std.testing;
    var scene = try Scene.init(a);
    defer scene.deinit();
    var rect = try Path.rectangle(a, .zero, 3, 2);
    defer rect.deinit();
    const first = scene.object(try scene.addPath(0, &rect, &.{ .fill = .black }, .{}));
    const second = scene.object(try scene.addPath(0, &rect, &.{ .fill = .black }, .{}));
    const n = scene.storage.segments.len;
    placement.exclude(&scene, 0, &.{ first, second, first }, rect) catch |err| {
        try t.expect(first.exclusionRef() == null);
        try t.expect(second.exclusionRef() == null);
        try t.expectEqual(@as(usize, 0), scene.exclusions.items.len);
        try t.expectEqual(n, scene.storage.segments.len);
        return err;
    };
    const mask = first.exclusionRef().?;
    try t.expectEqual(mask, second.exclusionRef().?);
    const bytes = scene.storage.segments.len;
    _ = Scene.cloning.clone(&scene, null, &scene, 0, .{}) catch |err| {
        try t.expectEqual(mask, first.exclusionRef().?);
        try t.expectEqual(@as(usize, 1), scene.exclusions.items.len);
        try t.expectEqual(bytes, scene.storage.segments.len);
        return err;
    };
}

fn sparseCloneFailure(a: std.mem.Allocator, source: *const Scene) !void {
    const t = std.testing;
    var dest = try Scene.init(a);
    defer dest.deinit();
    _ = Scene.cloning.clone(&dest, 0, source, 0, .{}) catch |err| {
        try t.expectEqual(@as(usize, 0), dest.exclusions.items.len);
        try t.expectEqual(@as(usize, 1), dest.links.items.len);
        try t.expectEqual(Scene.none, dest.object(0).container().first.index);
        try t.expectEqual(Scene.none, dest.object(0).container().last.index);
        return err;
    };
    try t.expectEqual(@as(usize, 2), dest.exclusions.items.len);
}

test "failed sparse mask publication rolls back geometry and placement together" {
    const a = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(a, sparseExcludeFailure, .{});
    var source = try Scene.init(a);
    defer source.deinit();
    var rect = try Path.rectangle(a, .zero, 3, 2);
    defer rect.deinit();
    var other = try Path.rectangle(a, .{ .x = 5, .y = 0 }, 2, 2);
    defer other.deinit();
    const first = source.object(try source.addPath(0, &rect, &.{ .fill = .black }, .{}));
    const second = source.object(try source.addPath(0, &rect, &.{ .pen = .{ .dash = &.{ 2, 1 } } }, .{}));
    try placement.exclude(&source, 0, &.{first}, rect);
    try placement.exclude(&source, 0, &.{second}, other);
    try std.testing.checkAllAllocationFailures(a, sparseCloneFailure, .{&source});
}
