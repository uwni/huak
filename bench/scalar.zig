//! Evaluate two roots sharing a polynomial. Keep the graph and allocator
//! instrumentation out of the timed batches, and count cache misses as work.
const std = @import("std");
const expr = @import("huak").core.expr;
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Allocator = std.mem.Allocator;
const Mode = enum { point, box };
const Result = struct { hash: u64, work: usize };

fn Graph(comptime dim: usize) type {
    return struct {
        program: expr.Program,
        variables: [dim]expr.Id,
        roots: [2]expr.Operand,
    };
}

fn graph(comptime dim: usize, b: *expr.Builder, a: Allocator, depth: usize) !Graph(dim) {
    const x: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const y: expr.Operand = if (dim == 1) x else .{ .ref = try b.symbol(a, .scalar) };
    const t: expr.Operand = .{ .ref = try b.binary(a, .add, x, .{ .quantity = .{ .value = 0.125 } }) };
    const square: expr.Operand = .{ .ref = try b.binary(a, .multiply, t, t) };
    const f: expr.Operand = .{ .ref = try b.binary(a, .subtract, square, y) };
    const fx: expr.Operand = .{ .ref = try b.binary(a, .multiply, f, x) };
    var g: expr.Operand = .{ .ref = try b.binary(a, .add, fx, f) };
    if (depth > 0) {
        const half: expr.Operand = .{ .ref = try b.scalar(a, .{ .quantity = .{ .value = 0.5 } }) };
        for (0..depth) |_| {
            const scaled: expr.Operand = .{ .ref = try b.binary(a, .multiply, half, g) };
            g = .{ .ref = try b.binary(a, .add, scaled, f) };
        }
    }
    return .{
        .program = b.program(),
        .variables = if (dim == 1) .{x.ref} else .{ x.ref, y.ref },
        .roots = .{ f, g },
    };
}

fn Pass(comptime dim: usize, comptime mode: Mode) type {
    return if (mode == .point) expr.PointValues(dim) else expr.Bounds(dim);
}

noinline fn sweep(comptime dim: usize, comptime mode: Mode, scene: Graph(dim), a: Allocator, count: usize) !Result {
    const budget = std.math.maxInt(usize);
    var remaining: usize = budget;
    var pass = Pass(dim, mode).init(a, try scene.program.bind(dim, scene.variables), &remaining);
    defer pass.deinit();
    var hash = std.hash.Wyhash.init(0);
    const step = 1.0 / 1024.0;
    for (0..count) |i| {
        const x = @as(f64, @floatFromInt(i % 1024)) * step;
        const y = @as(f64, @floatFromInt((i * 31) % 1024)) * step;
        if (mode == .point) {
            try pass.start(if (dim == 1) .{x} else .{ x, y });
        } else {
            const dx: Pass(dim, mode).Input = .{ .lo = x, .hi = x + step };
            const dy: Pass(dim, mode).Input = .{ .lo = y, .hi = y + step };
            try pass.start(if (dim == 1) .{dx} else .{ dx, dy });
        }
        for (scene.roots) |root| {
            const v = try pass.evaluate(root);
            if (mode == .point) {
                hash.update(std.mem.asBytes(&v));
            } else {
                hash.update(std.mem.asBytes(&v.range));
                hash.update(std.mem.asBytes(&v.poly.uncertainty));
                hash.update(std.mem.asBytes(&v.poly.net.degree));
                for (0..v.poly.net.rows()) |r| hash.update(std.mem.sliceAsBytes(v.poly.net.row(r)));
            }
        }
    }
    return .{ .hash = hash.final(), .work = budget - remaining };
}

fn run(init: std.process.Init, comptime dim: usize, comptime mode: Mode, name: []const u8, depth: usize, count: usize) !void {
    var b: expr.Builder = .{};
    defer b.deinit(init.gpa);
    const scene = try graph(dim, &b, init.gpa, depth);
    var ctr: Counter = .{ .backing = init.gpa };
    const reference = try sweep(dim, mode, scene, ctr.allocator(), count);
    if (ctr.live != 0) return error.Leak;
    var times: [7]u64 = undefined;
    for (&times) |*ns| {
        const start = std.Io.Clock.awake.now(init.io);
        const result = try sweep(dim, mode, scene, init.gpa, count);
        ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
        if (!std.meta.eql(reference, result)) return error.Unstable;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("{s} samples={d} work={d} pass_bytes={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
        name, count, reference.work, @sizeOf(Pass(dim, mode)), times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference.hash,
    });
}

pub fn main(init: std.process.Init) !void {
    try run(init, 1, .point, "point1", 0, 8192);
    try run(init, 1, .box, "box1", 0, 4096);
    try run(init, 1, .point, "point1_deep", 16, 2048);
    try run(init, 1, .box, "box1_deep", 16, 1024);
    try run(init, 2, .point, "point2", 0, 8192);
    try run(init, 2, .box, "box2", 0, 2048);
}
