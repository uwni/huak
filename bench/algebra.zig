//! Exercise the three coefficient representations through their public APIs.
//! Track one operation separately so instrumentation never enters the timing.
const std = @import("std");
const core = @import("huak").core;
const measure = @import("support/measure.zig");
const Allocator = std.mem.Allocator;

// Exact cancellation and a genuinely curved source-over composite take
// different paths through the proof and Bernstein curvature passes.
noinline fn ramp(a: Allocator, _: usize) !u64 {
    return composite(a, false);
}

noinline fn curved(a: Allocator, _: usize) !u64 {
    return composite(a, true);
}

fn composite(a: Allocator, comptime curved_ink: bool) !u64 {
    var path = try core.Path.rectangle(a, .{ .x = -10, .y = -10 }, 30, 30);
    defer path.deinit();
    var source = core.DisplayList.init(a);
    defer source.deinit();
    const cancelling = [_]core.DisplayList.Gradient{
        .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } },
        .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{
            .{ .a = 0.1 },
            .{ .r = 0.375, .g = 0.375, .b = 0.375, .a = 0.8 },
            .{ .r = 1, .g = 1, .b = 1, .a = 0.3 },
        }, .offsets = &.{ 0, 0.375, 1 } } },
        .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .{ .a = 0.25 }, .{ .r = 1, .g = 1, .b = 1, .a = 0.75 } } } },
    };
    // White of opacity t over gray t gives 2t-t^2.
    const nonlinear = [_]core.DisplayList.Gradient{ cancelling[0], .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .{ .r = 1, .g = 1, .b = 1, .a = 0 }, .white } } } };
    const layers = if (curved_ink) nonlinear else cancelling;
    for (&layers) |*g| try source.addPath(path, .{ .fill = .{ .gradient = g } }, .{});
    var report: core.transparency.Approximations = .{};
    var flat = try core.transparency.flatten(a, &source, .{ .approximations = &report }, null);
    defer flat.deinit();
    if (report.gradient != curved_ink) return error.UnexpectedApproximation;
    for (flat.commands.items) |cmd| {
        if (cmd != .path) continue;
        const gradient = cmd.path.style.gradientFor(.fill) orelse continue;
        const v = core.transparency.rampOf(gradient) orelse continue;
        if (curved_ink) {
            if (v.offsets.len <= 2) continue;
            for (1..v.colors.len) |k| {
                const t = (v.offsets[k - 1] + v.offsets[k]) * 0.5;
                const y = (v.colors[k - 1].r + v.colors[k].r) * 0.5;
                if (@abs((2 - t) * t - y) > core.DisplayList.Color.tolerance) return error.ColorMismatch;
            }
        } else if (!std.mem.eql(f64, v.offsets, &.{ 0, 0.375, 1 })) continue;
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.sliceAsBytes(v.offsets));
        for (v.colors) |c| inline for (.{ c.r, c.g, c.b, c.a }) |ch| hash.update(std.mem.asBytes(&ch));
        return hash.final();
    }
    return error.MissingRamp;
}

noinline fn tensor(_: Allocator, i: usize) !u64 {
    const E = core.enclosure.Enclosure(2);
    const u = @as(f64, @floatFromInt(i % 97)) / 100;
    const p = E.corners(.{ u, 0.9, -0.4, 0.5 });
    const q = E.corners(.{ 1, 0.3, 0.7, -0.6 });
    const r = E.variable(0, 0.25, 2);
    const b = p.mul(q).add(r.mul(p)).sub(E.constant(0.5)).scale(-3);
    const result = b.mul(b).add(p);
    std.mem.doNotOptimizeAway(&result);
    return @bitCast(result.interpolationError());
}

noinline fn bernstein(_: Allocator, i: usize) !u64 {
    const P = core.algebra.bernstein.Polynomial(1, 12);
    var term = P.variable(0, 0, 1);
    const offset = try P.constant(@as(f64, @floatFromInt(i % 67)) / 100);
    try term.combine(.add, &offset);
    const pair = try term.mul(&term);
    const cube = try pair.mul(&term);
    const sixth = try cube.mul(&cube);
    const full = try sixth.mul(&sixth);
    if (full.net.degree[0] != 12) return error.WrongDegree;
    return std.hash.Wyhash.hash(@bitCast(full.uncertainty), std.mem.asBytes(&full.net.coeff));
}

// Frozen alternatives share x/2 or xy/2, with offsets spaced by 2^-16.
// The optimal uniform radius is half the offset span, independent of degree.
fn joins(init: std.process.Init, comptime dim: usize, comptime count: usize, comptime form: enum { linear, elevated, mixed }, name: []const u8) !void {
    const B = core.expr.Bounds(dim).Value;
    const x = B.variable(0, 0, 0.5);
    const base = if (dim == 1) x else try x.binary(.multiply, &.variable(1, 0, 1));
    var inputs: [count]B = undefined;
    var refs: [count]*const B = undefined;
    for (&inputs, &refs, 0..) |*p, *ref, i| {
        p.* = try base.binary(.add, &.constant(@as(f64, @floatFromInt(i)) * 0x1p-16));
        if (form == .elevated or (form == .mixed and i % 2 != 0)) {
            inline for (0..dim) |axis| try p.poly.elevate(axis, 6);
        }
        ref.* = p;
    }
    const result = B.join(&refs).?;
    const radius = @as(f64, @floatFromInt(count - 1)) * 0x1p-17;
    if (result.estimated or result.poly.uncertainty < radius or result.poly.uncertainty > radius + 1e-12) return error.WrongHull;
    const Job = struct {
        noinline fn merge(_: Allocator, _: usize, alternatives: []const *const B) !u64 {
            const v = B.join(alternatives).?;
            std.mem.doNotOptimizeAway(&v);
            return @bitCast(v.poly.uncertainty);
        }
    };
    try measure.runWith(init, name, 65536 / count, Job.merge, .{@as([]const *const B, &refs)});
}

pub fn main(init: std.process.Init) !void {
    try measure.run(init, "ramp", 128, ramp);
    try measure.run(init, "curved", 128, curved);
    try measure.run(init, "tensor", 40000, tensor);
    try measure.run(init, "bernstein", 40000, bernstein);
    try joins(init, 1, 2, .linear, "join1_2");
    try joins(init, 2, 2, .linear, "join2_2");
    try joins(init, 2, 64, .linear, "join2_64");
    try joins(init, 2, 512, .linear, "join2_512");
    try joins(init, 2, 2, .elevated, "join2_elevated");
    try joins(init, 2, 2, .mixed, "join2_mixed");
}
