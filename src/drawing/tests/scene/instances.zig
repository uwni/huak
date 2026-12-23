//! Immutable shared path ranges and the per-instance state around them.
const std = @import("std");
const t = std.testing;
const Scene = @import("../../Scene.zig");
const Path = @import("../../path/Path.zig");
const DisplayList = @import("../../DisplayList.zig");
const TestIds = @import("testing.zig").TestIds;

test "instances keep distinct identities, transforms and paint through edits and bank relocation" {
    const a = t.allocator;
    var scene = try Scene.init(a);
    defer scene.deinit();
    var shape = try Path.rectangle(a, .zero, 6, 8);
    defer shape.deinit();
    const first = try scene.addPath(0, &shape, &.{ .fill = .black }, .translation(1, 2));
    const second = try scene.addPath(0, &shape, &.{ .fill = .black }, .translation(9, 3));
    const original = (try scene.getNode(first)).path;
    try t.expectEqual(original.path, (try scene.getNode(second)).path.path);
    try t.expectEqual(shape.segments.len, scene.storage.segments.len);
    try scene.setStyle(second, &.{ .pen = .{ .width = 7 } });
    try scene.applyTransform(second, .translation(2, 3));
    try t.expectEqual(original, (try scene.getNode(first)).path);
    try t.expectEqual(original.path, (try scene.getNode(second)).path.path);
    {
        var view = try Scene.snapshots.snapshot(&scene, a, 0, TestIds{ .scene = &scene });
        defer view.deinit();
        try t.expectEqualSlices(u64, &.{ 1, 2, 3, 0 }, view.ids.items);
        const commands = view.picture.commands.items;
        try t.expectEqual(commands[1].path.path, commands[2].path.path);
        try t.expectEqual(11, commands[2].path.transform.e);
        try t.expectEqual(6, commands[2].path.transform.f);
        try t.expectEqual(7, commands[2].path.style.pen.?.width);
        try t.expect(commands[1].path.style.pen == null);
    }
    // Mutating caller-owned storage must not turn a pointer hit into a
    // content hit, even when the path and both allocations stay put.
    try shape.transform(.translation(45, 90));
    try scene.setPath(second, &shape);
    const changed = (try scene.getNode(second)).path;
    try t.expect(changed.path.first != original.path.first);
    try t.expectEqual(7, changed.style.pen.?.width);
    try t.expectEqual(11, changed.transform.e);
    const clone = try Scene.cloning.clone(&scene, 0, &scene, first, .translation(3, 4));
    try t.expectEqual(original.path, (try scene.getNode(clone)).path.path);
    try t.expectEqual(4, (try scene.getNode(clone)).path.transform.e);
    for (0..24) |_| {
        try shape.transform(.translation(3, 4));
        _ = try scene.addPath(0, &shape, &.{ .fill = .black }, .{});
    }
    try t.expectEqual(0, (try scene.storage.range(original.path)).get(0).move.x);
    try t.expectEqual(45, (try scene.storage.range(changed.path)).get(0).move.x);
}

test "runs from two owners import a single local shape and preserve their placements" {
    const a = t.allocator;
    var shape = try Path.circle(a, .zero, 2);
    defer shape.deinit();
    var parent = try Scene.init(a);
    defer parent.deinit();
    var other = try Scene.init(a);
    defer other.deinit();
    for (0..256) |i| {
        const owner = if (i % 2 == 0) &parent else &other;
        const id = try owner.addPath(null, &shape, &.{ .fill = .black }, .translation(@floatFromInt(i), 0));
        try Scene.placement.place(&parent, 0, owner.object(id), null);
    }
    try t.expectEqual(shape.segments.len, parent.storage.segments.len);
    try t.expectEqual(shape.segments.len, other.storage.segments.len);
    var view = try Scene.snapshots.snapshot(&parent, a, 0, null);
    defer view.deinit();
    try t.expectEqual(1, view.picture.sources.items.len);
    var owned = try view.picture.copy(a);
    defer owned.deinit();
    var cloned = try parent.copy(a, null, 0);
    defer cloned.deinit();
    for ([_]*const @TypeOf(parent.storage){ &owned.storage, &cloned.storage }) |storage| {
        try t.expectEqual(shape.segments.byteSize(), storage.segments.allocatedBytes());
        try t.expect(!storage.segments.overlaps(parent.storage.segments.view()));
        try t.expect(!storage.segments.overlaps(other.storage.segments.view()));
    }
    try t.expectEqualDeep(try view.picture.bounds(), try owned.bounds());
    for (owned.commands.items[1..257], 1..) |command, id| {
        const copy = (try cloned.getNode(@intCast(id))).path;
        try t.expectEqual(0, command.path.path.first);
        try t.expectEqual(command.path.path, copy.path);
        try t.expectEqual(@as(f64, @floatFromInt(id - 1)), copy.transform.e);
        try t.expectEqual(command.path.transform, copy.transform);
    }
}

test "solved and unannotated instances retain their own knot witnesses and page budget" {
    const a = t.allocator;
    var curve = try @import("../../path/construct.zig").construct(a, &.{ .zero, .{ .x = 4, .y = 7 }, .{ .x = 9, .y = 2 } }, &.{ .smooth, .smooth }, .{});
    defer curve.deinit();
    var same = try curve.clone(a);
    defer same.deinit();
    var scene: Scene = .{ .storage = .init(a) };
    defer scene.deinit();
    const first = try scene.addPath(null, &curve, &.{ .fill = .black }, .{});
    const original = (try scene.getNode(first)).path.path;
    try t.expect(original.annotation != 0);
    try scene.nodes.ensureUnusedCapacity(a, 1);
    try scene.links.ensureUnusedCapacity(a, 1);
    const bytes = scene.allocatedBytes();
    try t.expect(try Scene.ownership.reserveNode(&scene, &same, false, bytes));
    const second = try scene.addPath(null, &same, &.{ .fill = .black }, .translation(15, 0));
    try t.expectEqual(bytes, scene.allocatedBytes());
    try t.expectEqual(original, (try scene.getNode(second)).path.path);
    const bare = Path.borrowed(a, same.segments.view());
    const plain = try scene.addPath(null, &bare, &.{ .fill = .black }, .{});
    const unannotated = (try scene.getNode(plain)).path.path;
    try t.expectEqual(original.first, unannotated.first);
    try t.expectEqual(0, unannotated.annotation);
    same.knots.?.entries.items[0].tangent = .{ .x = 1, .y = -0.0 };
    const third = try scene.addPath(null, &same, &.{ .fill = .black }, .{});
    const changed = (try scene.getNode(third)).path.path;
    try t.expect(changed.annotation != original.annotation);
    const geometry = scene.storage.asGeometry();
    try t.expectEqualDeep(curve.knotRecords(), (try geometry.view(a, original)).knotRecords());
    try t.expectEqualDeep(same.knotRecords(), (try geometry.view(a, changed)).knotRecords());
    try t.expectEqual(0, (try geometry.view(a, unannotated)).knotRecords().len);
}

test "runs compare command kinds and signed zero even for equal-sized payloads" {
    const a = t.allocator;
    var picture = DisplayList.init(a);
    defer picture.deinit();
    var shape = Path.init(a);
    defer shape.deinit();
    try shape.moveTo(.zero);
    try shape.lineTo(.{ .x = 1, .y = 0.0 });
    try picture.fill(shape, .black, .{});
    shape.segments.set(1, .{ .line = .{ .x = 1, .y = -0.0 } });
    try picture.fill(shape, .black, .{});
    const different_tag = Path.View.literal(&.{ .{ .move = .zero }, .{ .move = .{ .x = 1, .y = -0.0 } } });
    try picture.fill(Path.borrowed(a, different_tag), .black, .{});
    try t.expectEqual(6, picture.storage.segments.len);
    try t.expect(!std.math.signbit(picture.storage.segments.get(1).line.y));
    try t.expect(std.math.signbit(picture.storage.segments.get(3).line.y));
    try t.expectEqual(.move, picture.storage.segments.tag(5));
}

fn appendExercise(a: std.mem.Allocator, shape: Path, input: *const DisplayList) !void {
    var output = DisplayList.init(a);
    defer output.deinit();
    try output.fill(shape, .black, .{});
    const before = output.storage.mark();
    const original = output.commands.items[0].path.path;
    output.append(input, .{}) catch |err| {
        try t.expectEqual(1, output.commands.items.len);
        try t.expectEqual(before, output.storage.mark());
        try t.expectEqual(original, output.storage.instance(shape.segments.view(), null).?);
        try t.expectEqual(0, output.storage.annotation_bytes);
        return err;
    };
    try t.expectEqual(original, output.commands.items[2].path.path);
    try t.expectEqual(output.commands.items[3].path.path, output.commands.items[4].path.path);
    try t.expectEqual(1, output.storage.annotations.items.len);
}

test "failed copy restores the preceding run and solved blocks at every allocation" {
    const a = t.allocator;
    var shape = try Path.circle(a, .zero, 3);
    defer shape.deinit();
    var curve = try @import("../../path/construct.zig").construct(a, &.{ .zero, .{ .x = 4, .y = 7 }, .{ .x = 9, .y = 2 } }, &.{ .smooth, .smooth }, .{});
    defer curve.deinit();
    var source = DisplayList.init(a);
    defer source.deinit();
    try source.fill(shape, .black, .translation(1, 2));
    try source.fill(curve, .black, .{});
    try source.draw(curve, .{ .dash = &.{ 1, 2 } }, .translation(4, 5));
    try t.checkAllAllocationFailures(a, appendExercise, .{ shape, &source });
}

test "interleaved repeated shapes and unique bars keep markers instanced through build and copy" {
    const a = t.allocator;
    var marker = try Path.circle(a, .zero, 3);
    defer marker.deinit();
    var square = try Path.rectangle(a, .{ .x = -2, .y = -2 }, 4, 4);
    defer square.deinit();
    var bar = Path.init(a);
    defer bar.deinit();
    var scene = try Scene.init(a);
    defer scene.deinit();
    for (0..64) |i| {
        const x: f64 = @floatFromInt(i * 10);
        _ = try scene.addPath(0, &marker, &.{ .fill = .black }, .translation(x, 0));
        _ = try scene.addPath(0, &square, &.{ .fill = .black }, .translation(x, 5));
        bar.segments.clearRetainingCapacity();
        try bar.moveTo(.{ .x = x, .y = -4 });
        try bar.lineTo(.{ .x = x, .y = 4 });
        _ = try scene.addPath(0, &bar, &.{ .pen = .{ .width = 0.5 } }, .{});
    }
    // 1 circle (6) + 1 square (5) + 64 unique 2-segment bars (128).
    const expected_segs = marker.segments.len + square.segments.len + 64 * 2;
    try t.expectEqual(expected_segs, scene.storage.segments.len);
    var view = try Scene.snapshots.snapshot(&scene, a, 0, null);
    defer view.deinit();
    var owned = try view.picture.copy(a);
    defer owned.deinit();
    var cloned = try scene.copy(a, null, 0);
    defer cloned.deinit();
    try t.expectEqual(expected_segs, owned.storage.segments.len);
    try t.expectEqual(expected_segs, cloned.storage.segments.len);
    const first_marker = owned.commands.items[1].path.path;
    const first_square = owned.commands.items[2].path.path;
    for (0..64) |i| {
        try t.expectEqual(first_marker, owned.commands.items[1 + i * 3].path.path);
        try t.expectEqual(first_square, owned.commands.items[2 + i * 3].path.path);
    }
}

test "empty clips preserve the active instance window across scene and display-list copies" {
    const a = t.allocator;
    var shape = try Path.circle(a, .zero, 4);
    defer shape.deinit();
    var scene = try Scene.init(a);
    defer scene.deinit();
    const first = try scene.addPath(0, &shape, &.{ .fill = .black }, .{});
    const hidden = try scene.addPicture(0, .{}, null);
    try scene.setEmptyClip(hidden);
    const second = try scene.addPath(0, &shape, &.{ .fill = .black }, .translation(12, 0));
    try t.expectEqual((try scene.getNode(first)).path.path, (try scene.getNode(second)).path.path);
    try t.expectEqual(shape.segments.len, scene.storage.segments.len);

    var cloned = try scene.copy(a, null, 0);
    defer cloned.deinit();
    try t.expectEqual(shape.segments.len, cloned.storage.segments.len);
    try t.expectEqual((try cloned.getNode(1)).path.path, (try cloned.getNode(3)).path.path);
    try t.expectEqual(@as(usize, 0), (try cloned.getNode(2)).picture.clip.?.count);

    var snap = try Scene.snapshots.snapshot(&scene, a, 0, null);
    defer snap.deinit();
    var copied = try snap.picture.copy(a);
    defer copied.deinit();
    try t.expectEqual(shape.segments.len, copied.storage.segments.len);
    try t.expectEqual(copied.commands.items[1].path.path, copied.commands.items[4].path.path);
}

fn foreignCloneExercise(a: std.mem.Allocator, shape: Path, curve: Path) !void {
    var host = try Scene.init(a);
    defer host.deinit();
    var foreign = try Scene.init(a);
    defer foreign.deinit();
    const local_id = try host.addPath(0, &shape, &.{ .fill = .black }, .{});
    const local_ref = (try host.getNode(local_id)).path.path;
    const group = try foreign.addPicture(0, .translation(5, 6), &shape);
    const foreign_child = try foreign.addPath(group, &curve, &.{ .fill = .black }, .translation(1, 2));
    try Scene.placement.exclude(&foreign, group, &.{foreign.object(foreign_child)}, shape);
    const before = host.storage.mark();
    _ = Scene.cloning.clone(&host, 0, &foreign, group, .translation(2, 3)) catch |err| {
        try t.expectEqual(before, host.storage.mark());
        try t.expectEqual(local_ref, host.storage.instance(shape.segments.view(), null).?);
        try t.expectEqual(@as(usize, 0), host.storage.annotation_bytes);
        return err;
    };
    try t.expectEqual(@as(usize, 1), host.storage.annotations.items.len);
}

test "failed cross-scene clone with clips, holes and solved curves restores recent instances" {
    const a = t.allocator;
    var shape = try Path.circle(a, .zero, 3);
    defer shape.deinit();
    var curve = try @import("../../path/construct.zig").construct(a, &.{ .zero, .{ .x = 4, .y = 7 }, .{ .x = 9, .y = 2 } }, &.{ .smooth, .smooth }, .{});
    defer curve.deinit();
    try t.checkAllAllocationFailures(a, foreignCloneExercise, .{ shape, curve });
}

test "removing an instance and replacing a sibling clip keep shared geometry intact" {
    const a = t.allocator;
    var shape = try Path.rectangle(a, .zero, 5, 5);
    defer shape.deinit();
    var clip = try Path.rectangle(a, .{ .x = 1, .y = 1 }, 2, 2);
    defer clip.deinit();
    var scene = try Scene.init(a);
    defer scene.deinit();
    const g1 = try scene.addPicture(0, .{}, &shape);
    const p1 = try scene.addPath(g1, &shape, &.{ .fill = .black }, .{});
    const p2 = try scene.addPath(0, &shape, &.{ .fill = .black }, .translation(10, 0));
    const shared = (try scene.getNode(p1)).path.path;
    try t.expectEqual(shared, (try scene.getNode(p2)).path.path);
    try t.expectEqual(shared.first, (try scene.getNode(g1)).picture.clip.?.first);
    try Scene.placement.remove(&scene, p1);
    try scene.setClip(g1, &clip);
    try t.expectEqual(shared, (try scene.getNode(p2)).path.path);
    try t.expect(shape.segments.eql(try scene.storage.range(shared)));
    try t.expect(clip.segments.eql(try scene.storage.range((try scene.getNode(g1)).picture.clip.?)));
}
