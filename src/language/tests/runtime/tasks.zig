//! Tests of task snapshots, picture adoption, checkpoints and rollback.
const std = @import("std");
const typst = @import("libtypst");
const Runtime = @import("../../Runtime.zig");
const types = @import("../../types.zig");
const Scene = @import("drawing").Scene;
const testing = @import("testing.zig");

/// These builtins return handles, so nothing lands in the result allocator.
fn invoke(owner: *Runtime, id: @import("../../builtin.zig").Id, arguments: []const types.Value) !types.Value {
    const host = owner.host();
    return host.callBuiltin(owner.gpa, id, arguments, null);
}

test "expression handles expire with the runtime and tasks borrow a read-only graph" {
    const t = std.testing;
    const a = t.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(a, a, &unused_library, .{});
    const stale = blk: {
        defer parent.deinit();
        break :blk try invoke(&parent, .expr_symbol, &.{});
    };
    parent = try Runtime.init(a, a, &unused_library, .{ .max_expression_nodes = 2 });
    defer parent.deinit();
    const x = try invoke(&parent, .expr_symbol, &.{});
    try t.expectEqual(stale.handle.index, x.handle.index);
    try t.expect(!stale.handle.eql(x.handle));
    try t.expectError(error.ForeignExpression, parent.host().binary(a, .add, stale, x));
    var invalid = x;
    invalid.handle.index += 1;
    try t.expectError(error.InvalidExpression, parent.host().binary(a, .add, .{ .int = 1 }, invalid));
    const square = try parent.host().binary(a, .multiply, x, x);
    try t.expectError(error.ExpressionLimit, invoke(&parent, .expr_symbol, &.{}));

    try parent.prepareTasks(false);
    var child = try parent.forkTask(.serial);
    defer child.deinit();
    try t.expectEqual(parent.expressionProgram().nodes.ptr, child.expressionProgram().nodes.ptr);
    try t.expectError(error.TaskSideEffect, invoke(&child, .expr_symbol, &.{}));
    try t.expectError(error.TaskSideEffect, invoke(&child, .expr_equal, &.{ x, square }));
    try t.expectError(error.TaskSideEffect, child.host().binary(a, .add, x, x));
    const ink = try invoke(&child, .rgb, &.{ .{ .int = 1 }, .{ .int = 0 }, .{ .int = 0 } });
    const track = types.listView(&.{ .{ .string = "scale" }, square });
    var args = @import("../../builtin.zig").arguments(.pen, &.{ink});
    args.motion = types.listView(&.{track});
    const nib = try @import("../../runtime/pen.zig").invoke(&child, a, .pen, args);
    const motion = child.pens.items[nib.handle.index].motion.?;
    try t.expectEqual(3, motion.keys.len);
    try t.expectEqual(0.25, motion.at(0.5).a);
    try t.expectEqual(2, parent.expressionProgram().nodes.len);
}

test "task snapshots isolate metadata and prohibit writes through borrowed owners" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.initWithBackends(a, a, .{ .typst = &unused_library, .workers = .init(std.testing.io, 4) }, .{ .inputs = &.{.{ .key = "title", .value = "retained" }} });
    defer parent.deinit();
    const curve = try invoke(&parent, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    const picture = try invoke(&parent, .picture, &.{});
    _ = try invoke(&parent, .append, &.{ picture, try invoke(&parent, .draw, &.{curve}) });
    const solver = try invoke(&parent, .solver, &.{});
    try parent.prepareTasks(false);
    var child = try parent.forkTask(parent.backends.workers.nested(4));
    defer child.deinit();
    try std.testing.expectEqual(@as(?std.Io, null), child.backends.workers.io);
    try std.testing.expect(parent.backends.workers.io != null);
    try std.testing.expect(child.host().vtable.typstBatch == null);
    try std.testing.expect(parent.host().vtable.typstBatch != null);
    try std.testing.expect(child.path_values.items.ptr != parent.path_values.items.ptr);
    try std.testing.expect(parent.path_values.items[0].segments.sameStart(child.path_values.items[0].segments.view()));
    try std.testing.expectEqual(parent.scene_values.items[0], child.scene_values.items[0]);
    try std.testing.expectEqual(parent.options.inputs.ptr, child.options.inputs.ptr);
    try std.testing.expectError(error.TaskCannotMutateBorrowedPicture, invoke(&child, .append, &.{ picture, try invoke(&child, .draw, &.{curve}) }));
    try std.testing.expectError(error.TaskCannotMutateBorrowedSolver, invoke(&child, .unknown, &.{solver}));
    try std.testing.expectError(error.TaskSideEffect, invoke(&child, .print, &.{.{ .string = "not observable" }}));
    try std.testing.expectError(error.InvalidTaskResult, parent.adoptTask(&child, picture));
    const child_host = child.host();
    try std.testing.expectError(error.TaskTypographyNotPrepared, child_host.typeset(child.gpa, .{ .source = "hello" }));
    var original = try Scene.snapshots.snapshot(&parent.scene_values.items[0].scene, a, 0, null);
    defer original.deinit();
    try std.testing.expectEqual(@as(usize, 3), original.picture.commands.items.len);
    try std.testing.expectEqualStrings("", parent.nativeDiagnostic());
}

test "task picture adoption moves geometry and supports continued drawing" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(a, a, &unused_library, .{});
    defer parent.deinit();
    const curve = try invoke(&parent, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    const earlier = try invoke(&parent, .picture, &.{});
    _ = try invoke(&parent, .append, &.{ earlier, try invoke(&parent, .draw, &.{curve}) });
    var child = try parent.forkTask(.serial);
    var child_alive = true;
    defer if (child_alive) child.deinit();
    const result = try invoke(&child, .picture, &.{});
    const object = try invoke(&child, .append, &.{ result, try invoke(&child, .draw, &.{curve}) });
    _ = try invoke(&child, .picture, &.{}); // Unreturned child scratch owner.
    const source = testing.testOwner(result);
    const object_owner: *Runtime.SceneOwner = @ptrCast(@alignCast(@constCast(object.object.owner)));
    const segments = object_owner.scene.storage.segments.view();
    const adopted = try parent.adoptTask(&child, result);
    try std.testing.expectEqual(source, testing.testOwner(adopted));
    try std.testing.expect(segments.sameStart(object_owner.scene.storage.segments.view()));
    try std.testing.expectError(error.InvalidTaskRuntime, parent.adoptTask(&child, result));
    child.deinit();
    child_alive = false;
    _ = try invoke(&parent, .append, &.{ adopted, try invoke(&parent, .draw, &.{curve}) });
    _ = try invoke(&parent, .append, &.{ earlier, adopted });
    const keys = types.listView(&.{
        types.listView(&.{ .{ .int = 0 }, .{ .int = 0 } }),
        types.listView(&.{ .{ .int = 1 }, .{ .int = 1 } }),
    });
    const clip = try invoke(&parent, .animate, &.{ object, .{ .string = "opacity" }, keys, .{ .int = 1 } });
    _ = try invoke(&parent, .animation_append, &.{ earlier, clip });
    var tracks = testing.testOwner(earlier).animation_state.iterator();
    const entry = tracks.next().?;
    try std.testing.expectEqual(&object_owner.scene, entry.target_scene);
    try std.testing.expectEqual(object.object.index, entry.target_index);
    var selected = try testing.testOwner(earlier).view(a, earlier.object.index);
    defer selected.deinit();
    try std.testing.expectEqual(@as(usize, 7), selected.snapshot.picture.commands.items.len);
    try std.testing.expectEqual(@as(usize, 1), selected.tracks.items.len);
}

test "task checkpoint rollback releases unpublished owners without changing serial identity" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(a, a, &unused_library, .{});
    defer parent.deinit();
    const curve = try invoke(&parent, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    const marker = parent.checkpointTasks();
    var child = try parent.forkTask(.serial);
    defer child.deinit();
    const result = try invoke(&child, .picture, &.{});
    _ = try invoke(&child, .append, &.{ result, try invoke(&child, .draw, &.{curve}) });
    child.emit(.flatten_gradient_approximation);
    try std.testing.expect(!parent.diagnostics.contains(.flatten_gradient_approximation));
    _ = try parent.adoptTask(&child, result);
    try std.testing.expect(parent.diagnostics.contains(.flatten_gradient_approximation));
    parent.rollbackTasks(marker);
    try std.testing.expect(!parent.diagnostics.contains(.flatten_gradient_approximation));
    try std.testing.expectEqual(marker, parent.checkpointTasks());
    const fallback = try invoke(&parent, .picture, &.{});
    const object = try invoke(&parent, .append, &.{ fallback, try invoke(&parent, .draw, &.{curve}) });
    const object_owner: *Runtime.SceneOwner = @ptrCast(@alignCast(@constCast(object.object.owner)));
    try std.testing.expectEqual(marker.scenes, testing.testOwner(fallback).owner_index);
    try std.testing.expectEqual(marker.scenes + 1, object_owner.owner_index);
    try std.testing.expectEqual(@as(u32, 0), fallback.object.index);
    try std.testing.expectEqual(@as(u32, 0), object.object.index);
}

fn allocationFailureAdoption(allocator: std.mem.Allocator, object_result: bool) !void {
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(allocator, allocator, &unused_library, .{});
    defer parent.deinit();
    const curve = try invoke(&parent, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    var child = try parent.forkTask(.serial);
    defer child.deinit();
    const result = try invoke(&child, .picture, &.{});
    const group = result;
    const item = try invoke(&child, .append, &.{ group, try invoke(&child, .draw, &.{curve}) });
    const extra = try invoke(&child, .picture, &.{});
    _ = try invoke(&child, .append, &.{ extra, try invoke(&child, .draw, &.{curve}) });
    const destination: *Runtime.SceneOwner = @ptrCast(@alignCast(@constCast(group.object.owner)));
    const extra_owner: *Runtime.SceneOwner = @ptrCast(@alignCast(@constCast(extra.object.owner)));
    try Scene.placement.place(&destination.scene, group.object.index, extra_owner.scene.object(extra.object.index), null);
    const adopted = try parent.adoptTask(&child, if (object_result) item else result);
    if (object_result) {
        try std.testing.expectEqual(item.object, adopted.object);
        const host = parent.host();
        try std.testing.expectEqual(group.object, (try host.field(parent.gpa, adopted, "parent")).object);
    }
}

test "task adoption moves the connected storage graph and preserves foreign handles" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(a, a, &unused_library, .{});
    defer parent.deinit();
    const curve = try invoke(&parent, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    var child = try parent.forkTask(.serial);
    var child_alive = true;
    defer if (child_alive) child.deinit();
    const output = try invoke(&child, .picture, &.{});
    const group = try invoke(&child, .picture, &.{});
    const item = try invoke(&child, .append, &.{ group, try invoke(&child, .draw, &.{curve}) });
    const canvas = testing.testOwner(output);
    const owner: *Runtime.SceneOwner = @ptrCast(@alignCast(@constCast(group.object.owner)));
    const item_owner: *Runtime.SceneOwner = @ptrCast(@alignCast(@constCast(item.object.owner)));
    const geometry = item_owner.scene.storage.segments.view();
    try Scene.placement.place(&canvas.scene, output.object.index, owner.scene.object(group.object.index), null);
    const unused = try invoke(&child, .picture, &.{});
    const unused_owner = testing.testOwner(unused);
    var expected = try Scene.ownership.storageClosure(&canvas.scene, a);
    defer expected.deinit(a);
    const result = try parent.adoptTask(&child, output);
    try std.testing.expectEqual(expected.count(), parent.scene_values.items.len);
    for (parent.scene_values.items) |retained| {
        try std.testing.expect(retained != unused_owner);
        try std.testing.expect(expected.contains(&retained.scene));
    }
    child.deinit();
    child_alive = false;
    try std.testing.expect(geometry.sameStart(item_owner.scene.storage.segments.view()));
    try std.testing.expectEqual(canvas, testing.testOwner(result));
    const host = parent.host();
    try std.testing.expectEqual(group.object, (try host.field(parent.gpa, item, "parent")).object);
    var view = try Scene.snapshots.snapshot(&canvas.scene, a, output.object.index, null);
    defer view.deinit();
    try std.testing.expectEqual(expected.count(), view.owners.count());
    try std.testing.expect(geometry.sameStart(try view.picture.range(view.picture.commands.items[2].path.path)));
}

test "task adoption rejects animation tracks without moving owners" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(a, a, &unused_library, .{});
    defer parent.deinit();
    const curve = try invoke(&parent, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    var child = try parent.forkTask(.serial);
    defer child.deinit();
    const picture = try invoke(&child, .picture, &.{});
    const token = try invoke(&child, .append, &.{ picture, try invoke(&child, .draw, &.{curve}) });
    const marker = parent.checkpointTasks();
    const keys = types.listView(&.{
        types.listView(&.{ .{ .int = 0 }, .{ .number = 0.25 } }),
        types.listView(&.{ .{ .int = 1 }, .{ .int = 1 } }),
    });
    const clip = try invoke(&child, .animate, &.{ token, .{ .string = "opacity" }, keys, .{ .int = 1 } });
    _ = try invoke(&child, .animation_append, &.{ picture, clip });
    try std.testing.expectError(error.TaskAnimationNotSupported, parent.adoptTask(&child, picture));
    try std.testing.expectEqual(marker, parent.checkpointTasks());
    try std.testing.expect(child.task_borrow.?.adopted == null);
}

test "task fork and adoption preserve ownership on allocation failure" {
    for ([_]bool{ false, true }) |object_result|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationFailureAdoption, .{object_result});
}

test "aggregate runtime task adoption rejects containers wrapping pictures" {
    const a = std.testing.allocator;
    var unused_library: typst.Library = undefined;
    var parent = try Runtime.init(a, a, &unused_library, .{});
    defer parent.deinit();
    var child = try parent.forkTask(.serial);
    defer child.deinit();
    const picture = try invoke(&child, .picture, &.{});
    var dict: types.Dict = .{};
    defer dict.entries.deinit(a);
    try dict.entries.put(a, "picture", picture);
    var fields = [_]types.Value{picture};
    var record_value: types.Record = .{ .kind = types.Type.record(0), .fields = &fields };
    const marker = parent.checkpointTasks();
    for ([_]types.Value{ .{ .dict = &dict }, .{ .record = &record_value }, types.listView(&.{picture}) }) |value| {
        try std.testing.expectError(error.InvalidTaskResult, parent.adoptTask(&child, value));
        try std.testing.expectEqual(marker, parent.checkpointTasks());
        try std.testing.expect(child.task_borrow.?.adopted == null);
    }
}
