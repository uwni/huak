//! Reuse one bound two-parameter expression across a grid. Include cache
//! resets, misses and growth, with allocator accounting outside the timer.
const std = @import("std");
const huak = @import("huak");
const metrics = @import("metrics");
const expr = huak.core.expr;
const Graph = huak.language.ColorGraph(2);
const Counter = @import("support/Counter.zig");
const Color = huak.core.DisplayList.Color;
const Job = enum { point, single, crossing, mixed };
const side = 16;

noinline fn batch(comptime job: Job, g: Graph, allocator: std.mem.Allocator) !u64 {
    var work: usize = 1 << 20;
    const Pass = if (job == .point) Graph.Values else Graph.Bounds;
    var pass = Pass.init(allocator, g, &work);
    defer pass.deinit();
    var hash = std.hash.Wyhash.init(0);
    for (0..side) |j| for (0..side) |i| {
        const x = @as(f64, @floatFromInt(i)) / side;
        const y = @as(f64, @floatFromInt(j)) / side;
        if (job == .point) {
            try pass.start(.{ x, y });
            const v = (try pass.evaluate(2)).values();
            hash.update(std.mem.asBytes(&v));
        } else {
            const lo = if (job == .crossing) x / 8 else x;
            const bottom = if (job == .crossing) y / 8 else y;
            const width = if (job == .crossing) 0.875 else @as(f64, 1) / side;
            try pass.start(.{ .{ .lo = lo, .hi = lo + width }, .{ .lo = bottom, .hi = bottom + width } });
            const channels = try pass.evaluate(if (job == .mixed) 2 else 1);
            for (&channels) |*v| {
                if (v.estimated) return error.Uncertified;
                hash.update(std.mem.asBytes(&[3]f64{ v.range.lo, v.range.hi, v.poly.uncertainty }));
            }
        }
    };
    return hash.final();
}

pub fn main(init: std.process.Init) !void {
    var b: expr.Builder = .{};
    defer b.deinit(init.gpa);
    const x = try b.symbol(init.gpa, .scalar);
    const y = try b.symbol(init.gpa, .scalar);
    const u: expr.Operand = .{ .ref = x };
    const v: expr.Operand = .{ .ref = y };
    const xy = try b.binary(init.gpa, .multiply, u, v);
    const colors = [_]Color{ .black, .{ .r = 1 }, .{ .b = 1 }, .white };
    const single = colors[0..2];
    const full = &colors;
    std.debug.print("node_bytes={d} values_bytes={d} bounds_bytes={d}\n", .{ @sizeOf(Graph.Node), @sizeOf(Graph.Values), @sizeOf(Graph.Bounds) });
    inline for (std.enums.values(Job)) |job| {
        const nodes = [_]Graph.Node{
            .{ .channels = .{ .model = .rgb, .inputs = .{ u, v, .{ .integer = 0 }, v } } },
            .{ .sample = .{ .stops = .{ .colors = if (job == .single) single else full }, .coordinate = .{ .ref = xy }, .space = .oklab } },
            .{ .mix = .{ .a = 0, .b = 1, .weight = u, .space = .rgb } },
        };
        const g = try Graph.bind(b.program(), .{ x, y }, &nodes);
        var ctr: Counter = .{ .backing = init.gpa };
        const expected = try batch(job, g, ctr.allocator());
        if (ctr.live != 0) return error.Leak;
        const count = if (job == .point) 64 else 4;
        var times: [7]u64 = undefined;
        for (&times) |*ns| {
            const start = std.Io.Clock.awake.now(init.io);
            for (0..count) |_| if (try batch(job, g, init.gpa) != expected) return error.Unstable;
            ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        std.debug.print("graph_{s} operations={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
            @tagName(job), side * side, times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), expected,
        });
    }
    try audit(init.gpa, b.program(), .{ x, y }, xy);
}

// Independent of timing. Dyadic coordinates put the tested samples exactly
// at the stated normalized parameters, including both edges and corners.
fn audit(allocator: std.mem.Allocator, program: expr.Program, variables: [2]expr.Id, xy: expr.Id) !void {
    var rng = std.Random.DefaultPrng.init(3297);
    const random = rng.random();
    const trials = 512;
    var checked: usize = 0;
    for (0..trials) |trial| {
        var colors: [7]Color = undefined;
        var levels: [7]f64 = undefined;
        for (&colors, &levels) |*c, *p| {
            c.* = .{ .r = random.float(f64), .g = random.float(f64), .b = random.float(f64), .a = random.float(f64) };
            p.* = @as(f64, @floatFromInt(random.int(u4))) / 16;
        }
        std.mem.sort(f64, &levels, {}, std.sort.asc(f64));
        const space: Color.Space = if (trial % 2 == 0) .rgb else .oklab;
        const scale: huak.core.DisplayList.Gradient.Scale = .{
            .colors = &colors,
            .positions = if (trial % 4 < 2) &levels else &.{},
        };
        const node: Graph.Node = .{ .sample = .{ .stops = scale, .coordinate = .{ .ref = xy }, .space = space } };
        const g = try Graph.bind(program, variables, &.{node});
        var work: usize = 1024;
        var pass = Graph.Bounds.init(allocator, g, &work);
        defer pass.deinit();
        const width: f64 = switch (trial / 4 % 3) {
            0 => 1,
            1 => 0.5,
            else => 0.0625,
        };
        const x = @as(f64, @floatFromInt(random.int(u4))) / 16 * (1 - width);
        const y = @as(f64, @floatFromInt(random.int(u4))) / 16 * (1 - width);
        try pass.start(.{ .{ .lo = x, .hi = x + width }, .{ .lo = y, .hi = y + width } });
        const channels = try pass.evaluate(0);
        for (0..17) |i| for (0..17) |j| {
            const u = @as(f64, @floatFromInt(i)) / 16;
            const v = @as(f64, @floatFromInt(j)) / 16;
            const value = scale.sample(.{ .value = (x + u * width) * (y + v * width) }, space);
            for (&channels, value.values()) |*c, actual| {
                if (c.estimated) return error.Uncertified;
                if (actual < c.range.lo or actual > c.range.hi) return error.MissedRange;
                const model = c.poly.net.evaluate(f128, .{ u, v });
                if (@abs(model - actual) > c.poly.uncertainty) return error.MissedResidual;
            }
            checked += 1;
        };
    }
    std.debug.print("audit palettes={d} samples={d}\n", .{ trials, checked });
}
