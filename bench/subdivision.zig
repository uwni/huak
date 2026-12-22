//! Patch fitting, composition and mesh refinement, including unsplit inputs.
const std = @import("std");
const core = @import("drawing");
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Color = core.DisplayList.Color;
const mesh = core.color_patches;
const Job = enum { lines, lines_split, compose, compose_split, triangles, triangles_split };
const Input = struct {
    nets: [64][16]core.geometry.Point = undefined,
    fields: [64][16]f64 = undefined,
    colors: [64][4]Color = undefined,

    fn init(job: Job) Input {
        var result: Input = .{};
        for (&result.nets, &result.fields, &result.colors, 0..) |*net, *field, *colors, i| {
            const x: f64 = @floatFromInt(i);
            net.* = mesh.plane(.{ .x = x, .y = 0 }, .{ .x = x + 1, .y = 1 });
            for (field, 0..) |*v, k| {
                const u = @as(f64, @floatFromInt(k / 4)) / 3;
                const w = @as(f64, @floatFromInt(k % 4)) / 3;
                v.* = switch (job) {
                    .triangles_split => u * w,
                    .compose => 0.1 + 0.2 * u,
                    else => 0.9 * u,
                };
            }
            colors.* = if (job == .lines_split)
                .{ .black, .{ .r = 1 }, .white, .{ .b = 1 } }
            else
                .{ .black, .black, .white, .white };
        }
        return result;
    }
};

const Result = struct { count: usize, hash: u64 };

fn run(a: std.mem.Allocator, job: Job, input: *const Input) !Result {
    var hash = std.hash.Wyhash.init(0);
    const n: usize = switch (job) {
        .lines_split, .triangles_split => 1,
        else => input.nets.len,
    };
    const points = input.nets[0..n];
    const values = input.fields[0..n];
    const count = switch (job) {
        .lines, .lines_split => blk: {
            const pieces = try mesh.scalar.lines(a, .{ .points = points, .colors = input.colors[0..n] }, 0.04, 65536);
            defer a.free(pieces);
            hash.update(std.mem.sliceAsBytes(pieces));
            break :blk pieces.len;
        },
        .compose, .compose_split => blk: {
            const patches = try mesh.fromField(a, .{
                .points = points,
                .values = values,
                .stops = .{ .levels = &.{ 0, 0.5, 1 }, .colors = &.{ .black, .{ .r = 1 }, .white } },
                .tolerance = 0.01,
            }, 0.01, 65536);
            defer patches.deinit(a);
            hash.update(std.mem.sliceAsBytes(patches.points));
            hash.update(std.mem.sliceAsBytes(patches.colors));
            break :blk patches.points.len;
        },
        .triangles, .triangles_split => blk: {
            const triangles = try core.patches.triangulate(a, points, values, .{ .tolerance = 0.002, .max_triangles = 65536 });
            defer triangles.deinit(a);
            hash.update(std.mem.sliceAsBytes(triangles.points));
            hash.update(std.mem.sliceAsBytes(triangles.values));
            hash.update(std.mem.sliceAsBytes(triangles.triangles));
            break :blk triangles.triangles.len;
        },
    };
    return .{ .count = count, .hash = hash.final() };
}

pub fn main(init: std.process.Init) !void {
    for (std.enums.values(Job)) |job| {
        const input = Input.init(job);
        var ctr: Counter = .{ .backing = init.gpa };
        const reference = try run(ctr.allocator(), job, &input);
        if (ctr.live != 0) return error.Leak;
        const count: u64 = switch (job) {
            .triangles_split, .compose_split, .lines_split => 8,
            else => 128,
        };
        var times: [7]u64 = undefined;
        for (&times) |*ns| {
            const start = std.Io.Clock.awake.now(init.io);
            for (0..count) |_| if (!std.meta.eql(reference, try run(init.gpa, job, &input))) return error.Unstable;
            ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        std.debug.print("{s} count={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
            @tagName(job), reference.count, times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference.hash,
        });
    }
}
