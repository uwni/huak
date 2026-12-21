//! Time the same six comparisons on a scalar graph. Hash every cut,
//! including its endpoint ownership, separately from the point/box results.
const std = @import("std");
const expr = @import("huak").core.expr;
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Allocator = std.mem.Allocator;
const ops = std.enums.values(expr.Comparison);
const Result = struct { hash: u64, work: usize };
const Mode = enum { search, point, box };

fn number(value: f64) expr.Operand {
    return .{ .quantity = .{ .value = value } };
}

fn Graph(comptime dim: usize) type {
    return struct {
        axes: expr.Bindings(dim),
        roots: [ops.len]expr.Id,
    };
}

fn build(comptime dim: usize, b: *expr.Builder, a: Allocator) !Graph(dim) {
    const x: expr.Operand = .{ .ref = try b.symbol(a, .scalar) };
    const y: expr.Operand = if (dim == 1) x else .{ .ref = try b.symbol(a, .scalar) };
    const xy: expr.Operand = .{ .ref = try b.binary(a, .multiply, x, y) };
    const line: expr.Operand = .{ .ref = try b.binary(a, .add, x, number(0.25)) };
    var roots: [ops.len]expr.Id = undefined;
    for (ops, &roots) |op, *id| id.* = try b.relate(a, op, xy, line);
    return .{
        .axes = try b.program().bind(dim, if (dim == 1) .{x.ref} else .{ x.ref, y.ref }),
        .roots = roots,
    };
}

noinline fn solve(graph: Graph(1), a: Allocator, count: usize) !Result {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const p = graph.axes.program;
    const x: expr.Id = .{ .owner = p.owner, .index = graph.axes.indices[0] };
    var hash = std.hash.Wyhash.init(0);
    var work: usize = 0;
    for (0..count) |i| {
        _ = arena.reset(.retain_capacity);
        var solver: expr.Solver = .{ .arena = arena.allocator(), .scratch = a };
        const before = solver.remaining;
        const r = try p.relation(graph.roots[i % ops.len]);
        const regions = try solver.solve(p, x, .{ .ref = r.left }, r.op, .{ .ref = r.right }, .{ .low = -2, .high = 2 });
        for (regions) |part| {
            const d = part.domain;
            hash.update(std.mem.asBytes(&d.low));
            hash.update(std.mem.asBytes(&d.high));
            hash.update(&.{ @intFromBool(d.left_closed), @intFromBool(d.right_closed), @intFromBool(part.result.truth) });
        }
        work += before - solver.remaining;
    }
    return .{ .hash = hash.final(), .work = work };
}

noinline fn sweep(comptime dim: usize, comptime mode: Mode, graph: Graph(dim), a: Allocator, count: usize) !Result {
    if (mode == .search) return solve(graph, a, count);
    const Pass = if (mode == .point) expr.PointValues(dim) else expr.Bounds(dim);
    const budget = std.math.maxInt(usize);
    var remaining: usize = budget;
    var pass = Pass.init(a, graph.axes, &remaining);
    defer pass.deinit();
    var hash = std.hash.Wyhash.init(0);
    for (0..count) |i| {
        var input: [dim]Pass.Input = undefined;
        const sample = i / ops.len;
        inline for (0..dim) |axis| {
            const j = if (axis == 0) sample % 64 else sample / 64 % 64;
            const u = @as(f64, @floatFromInt(j)) / 16 - 2;
            input[axis] = if (mode == .point) u else .{ .lo = u, .hi = u + 0.0625 };
        }
        try pass.start(input);
        const result: ?bool = try pass.compare(graph.roots[i % ops.len]);
        hash.update(&.{if (result) |v| @intFromBool(v) else 2});
    }
    return .{ .hash = hash.final(), .work = budget - remaining };
}

fn run(init: std.process.Init, comptime dim: usize, comptime mode: Mode, count: usize) !void {
    var builder: expr.Builder = .{};
    defer builder.deinit(init.gpa);
    const graph = try build(dim, &builder, init.gpa);
    var ctr: Counter = .{ .backing = init.gpa };
    const reference = try sweep(dim, mode, graph, ctr.allocator(), count);
    if (ctr.live != 0) return error.Leak;
    var times: [7]u64 = undefined;
    for (&times) |*ns| {
        const start = std.Io.Clock.awake.now(init.io);
        const result = try sweep(dim, mode, graph, init.gpa, count);
        ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
        if (!std.meta.eql(reference, result)) return error.Unstable;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("compare_{s}{d} samples={d} work={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
        @tagName(mode), dim, count, reference.work, times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference.hash,
    });
}

pub fn main(init: std.process.Init) !void {
    try run(init, 1, .search, 120);
    inline for (.{ 1, 2 }) |dim| {
        try run(init, dim, .point, 4096 * ops.len);
        try run(init, dim, .box, 4096 * ops.len);
    }
}
