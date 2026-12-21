//! Native color arithmetic on prepared inputs, without a VM or a graph.
//! Run one operator per batch, including all four output channels.
const std = @import("std");
const core = @import("huak").core;
const metrics = @import("metrics");
const Color = core.DisplayList.Color;
const Job = union(enum) { make: Color.Model, mix: Color.Space };

fn Inputs(comptime dim: usize) type {
    const T = if (dim == 0) f64 else core.expr.Bounds(dim).Value;
    const Value = if (dim == 0) Color else Color.Bounds(dim).Channels;
    return struct {
        inputs: [4]T,
        a: Value,
        b: Value,
        w: T,

        fn variable(comptime axis: usize, lo: f64) T {
            return if (dim == 0) lo else T.variable(axis, lo, lo + 0.0625);
        }

        fn init(i: usize) !@This() {
            const x = @as(f64, @floatFromInt(i)) / 64;
            const y = 0.5 - x;
            const a = variable(0, 0.25 + x);
            const b = variable(if (dim == 2) 1 else 0, y);
            const c = variable(0, 0.0625 + x);
            const d = variable(if (dim == 2) 1 else 0, 0.5 + x);
            const Math = if (dim == 0) Color else Color.Bounds(dim);
            return .{
                .inputs = .{ a, b, c, d },
                .a = try Math.make(.rgb, .{ a, b, c, d }),
                .b = try Math.make(.rgb, .{ d, c, a, b }),
                .w = a,
            };
        }
    };
}

noinline fn batch(comptime dim: usize, job: Job, items: []const Inputs(dim), repeats: usize) !u64 {
    const Math = if (dim == 0) Color else Color.Bounds(dim);
    var check: u64 = 0;
    for (0..repeats) |_| {
        for (items) |*item| {
            const result = switch (job) {
                .make => |model| try Math.make(model, item.inputs),
                .mix => |space| try Math.mix(item.a, item.b, item.w, space),
            };
            if (dim == 0) {
                for (result.values()) |x| check +%= @as(u64, @bitCast(x));
            } else {
                for (&result) |*v| {
                    check +%= @as(u64, @bitCast(v.range.lo));
                    check +%= @as(u64, @bitCast(v.range.hi));
                    check +%= @as(u64, @bitCast(v.poly.uncertainty));
                }
            }
        }
    }
    return check;
}

fn run(io: std.Io, comptime dim: usize, job: Job, items: []const Inputs(dim)) !void {
    const prefix = switch (dim) {
        0 => "point",
        1 => "box1",
        2 => "box2",
        else => unreachable,
    };
    const name = switch (job) {
        .make => |m| @tagName(m),
        .mix => |s| if (s == .rgb) "mix_rgb" else "mix_oklab",
    };
    const repeats: usize = switch (job) {
        .make => |model| if (model == .rgb) 1024 else if (dim == 0) 512 else 32,
        .mix => |space| if (space == .rgb) (if (dim == 0) 1024 else 128) else if (dim == 0) 128 else 16,
    };
    const check = try batch(dim, job, items, repeats);
    var times: [7]u64 = undefined;
    for (&times) |*ns| {
        const start = std.Io.Clock.awake.now(io);
        const result = try batch(dim, job, items, repeats);
        ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
        if (check != result) return error.Unstable;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("{s}_{s} operations={d} median_ns={d} peak_rss_bytes={d} hash={x}\n", .{
        prefix, name, items.len * repeats, times[3], metrics.peakRssBytes(), check,
    });
}

pub fn main(init: std.process.Init) !void {
    inline for (.{ 0, 1, 2 }) |dim| {
        var items: [16]Inputs(dim) = undefined;
        for (&items, 0..) |*v, i| v.* = try .init(i);
        for (std.enums.values(Color.Model)) |m| try run(init.io, dim, .{ .make = m }, &items);
        for (std.enums.values(Color.Space)) |s| try run(init.io, dim, .{ .mix = s }, &items);
    }
}
