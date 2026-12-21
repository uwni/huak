//! Exercise the three coefficient representations through their public APIs.
//! Track one operation separately so instrumentation never enters the timing.
const std = @import("std");
const core = @import("huak").core;
const run = @import("support/measure.zig").run;
const Allocator = std.mem.Allocator;

// The nonlinear terms cancel only after compositing all three gradients.
noinline fn ramp(a: Allocator, _: usize) !u64 {
    var path = try core.Path.rectangle(a, .{ .x = -10, .y = -10 }, 30, 30);
    defer path.deinit();
    var source = core.DisplayList.init(a);
    defer source.deinit();
    const layers = [_]core.DisplayList.Gradient{
        .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .black, .white } } },
        .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{
            .{ .a = 0.1 },
            .{ .r = 0.375, .g = 0.375, .b = 0.375, .a = 0.8 },
            .{ .r = 1, .g = 1, .b = 1, .a = 0.3 },
        }, .offsets = &.{ 0, 0.375, 1 } } },
        .{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &.{ .{ .a = 0.25 }, .{ .r = 1, .g = 1, .b = 1, .a = 0.75 } } } },
    };
    for (&layers) |*g| try source.addPath(path, .{ .fill = .{ .gradient = g } }, .{});
    var report: core.transparency.Approximations = .{};
    var flat = try core.transparency.flatten(a, &source, .{ .approximations = &report }, null);
    defer flat.deinit();
    if (report.gradient) return error.UnexpectedApproximation;
    for (flat.commands.items) |cmd| {
        if (cmd != .path) continue;
        const gradient = cmd.path.style.gradientFor(.fill) orelse continue;
        const v = core.transparency.rampOf(gradient) orelse continue;
        if (!std.mem.eql(f64, v.offsets, &.{ 0, 0.375, 1 })) continue;
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.sliceAsBytes(v.offsets));
        for (v.colors) |c| inline for (.{ c.r, c.g, c.b, c.a }) |ch| hash.update(std.mem.asBytes(&ch));
        return hash.final();
    }
    return error.MissingRamp;
}

noinline fn tensor(_: Allocator, i: usize) !u64 {
    const E = core.enclosure.Enclosure;
    const u = @as(f64, @floatFromInt(i % 97)) / 100;
    const p = E.bilinear(.{ u, 0.9, -0.4, 0.5 });
    const q = E.bilinear(.{ 1, 0.3, 0.7, -0.6 });
    const r = E.linear(0.25, 2);
    const b = p.mul(q).add(r.mul(p)).sub(E.constant(0.5)).scale(-3);
    const result = b.mul(b).add(p);
    std.mem.doNotOptimizeAway(&result);
    return @bitCast(result.interpolationError());
}

noinline fn bernstein(_: Allocator, i: usize) !u64 {
    const P = core.algebra.bernstein.Polynomial(12);
    var term = P.identity();
    try term.combine(.add, try P.constant(@as(f64, @floatFromInt(i % 67)) / 100));
    const pair = try term.mul(&term);
    const cube = try pair.mul(&term);
    const sixth = try cube.mul(&cube);
    const full = try sixth.mul(&sixth);
    if (full.degree != 12) return error.WrongDegree;
    return std.hash.Wyhash.hash(@bitCast(full.uncertainty), std.mem.asBytes(&full.coeff));
}

pub fn main(init: std.process.Init) !void {
    try run(init, "ramp", 128, ramp);
    try run(init, "tensor", 40000, tensor);
    try run(init, "bernstein", 40000, bernstein);
}
