//! Compare instance and unique geometry on identical final world paths.
//! Build this same driver against the two drawing roots under comparison.
const std = @import("std");
const drawing = @import("drawing");
const Scene = drawing.Scene;
const Path = drawing.Path;
const Clock = std.Io.Clock.awake;
const Case = enum { instances, unique };
const count = 100_000;

fn sample(io: std.Io, case: Case) !void {
    var tracker = std.testing.FailingAllocator.init(std.heap.smp_allocator, .{});
    const a = tracker.allocator();
    var shape = try Path.circle(a, .zero, 3);
    defer shape.deinit();
    var scene = try Scene.init(a);
    defer scene.deinit();
    const start = Clock.now(io);
    for (0..count) |i| {
        const x: f64 = @floatFromInt(i % 500);
        const y: f64 = @floatFromInt(i / 500);
        // Change the caller's original path in place for the unique case.
        // The compensating placement leaves identical world coordinates.
        const offset: f64 = if (case == .unique) @floatFromInt(i + 1) else 0;
        if (case == .unique) try shape.transform(.translation(1, 0));
        _ = try scene.addPath(0, &shape, &.{ .fill = .black, .pen = .{ .width = 0.7 } }, .translation(x - offset, y));
    }
    const built = Clock.now(io);
    const live = tracker.allocated_bytes - tracker.freed_bytes;
    var snapshot = try Scene.snapshots.snapshot(&scene, a, 0, null);
    defer snapshot.deinit();
    const selected = Clock.now(io);
    const borrowed = tracker.allocated_bytes - tracker.freed_bytes;
    var copied = try snapshot.picture.copy(a);
    defer copied.deinit();
    const cloned = Clock.now(io);
    const copied_live = tracker.allocated_bytes - tracker.freed_bytes;
    var checksum: f64 = 0;
    for (copied.commands.items[1 .. count + 1], 0..) |command, i| {
        const range = try copied.range(command.path.path);
        const first = command.path.transform.apply(range.get(0).move);
        const expected = shape.segments.get(0).move;
        const cx: f64 = @floatFromInt(i % 500);
        const cy: f64 = @floatFromInt(i / 500);
        const end: f64 = if (case == .unique) count else 0;
        if (first.x != expected.x - end + cx or first.y != expected.y + cy) return error.Placement;
        checksum += first.x + first.y;
    }
    const result = .{
        .kind = @tagName(case),
        .objects = count,
        .geometry_segments = scene.storage.segments.len,
        .geometry_bytes = scene.storage.segments.allocatedBytes(),
        .scene_live_bytes = live,
        .snapshot_live_bytes = borrowed - live,
        .copy_live_bytes = copied_live - borrowed,
        .copy_geometry_bytes = copied.storage.segments.allocatedBytes(),
        .build_ns = start.durationTo(built).toNanoseconds(),
        .snapshot_ns = built.durationTo(selected).toNanoseconds(),
        .copy_ns = selected.durationTo(cloned).toNanoseconds(),
        .checksum = checksum,
    };
    var buffer: [512]u8 = undefined;
    const row = try std.mem.print(&buffer, "{f}\n", .{std.json.fmt(result, .{})});
    try std.Io.File.stdout().writeStreamingAll(io, row);
}

pub fn main(init: std.process.Init) !void {
    for (std.enums.values(Case)) |case| try sample(init.io, case);
}
