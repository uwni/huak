//! End-to-end adaptive fields, including the frozen decision program.
const std = @import("std");
const t = std.testing;
const withVm = @import("../symbolic/test_vm.zig").withVm;
const Field = @import("../../color/function.zig").ColorFunction(2);
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const unit: Field.Domain = @splat(.{ .low = 0, .high = 1 });

const Case = struct { body: []const u8, failure: error{ DivisionByZero, InvalidColor } };

fn checkPack(case: Case, rt: *Runtime, vm: *Machine) !void {
    const Color = @import("drawing").style.Color;
    const Formula = @import("../../color/program.zig").Program(@import("../../symbolic/analysis.zig").Formula(2, .scalar));
    const Graph = @import("../../color/graph.zig").ColorGraph(2);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = vm.getGlobal("paint").?;
    var ip: usize = 0;
    const field = try Field.bind(a, rt, vm, f.function, unit, &ip);
    const formula = try Formula.bind(a, rt, vm, f.function, &ip);
    var work: usize = 512;
    var pass = Graph.Values.init(t.allocator, formula.graph, &work);
    defer pass.deinit();
    try pass.start(.{ 1, 0 });
    try t.expectEqual(Color.black, try formula.evaluate(&pass));
    try t.expectEqual(Color.black, try field.sample(.{ 1, 0 }));
    try pass.start(.{ 0, 1 });
    try t.expectError(case.failure, formula.evaluate(&pass));
    try t.expectError(case.failure, field.sample(.{ 0, 1 }));
    try t.expectError(error.RuntimeFailed, vm.invokeFunction(f, &.{ .{ .number = 0 }, .{ .number = 1 } }));
    const message = if (case.failure == error.InvalidColor) "InvalidColor" else "division by zero";
    try t.expect(std.mem.find(u8, vm.failure.?.text(), message) != null);
}

test "symbolic pack preserves eager scalar and color errors" {
    const head =
        \\expand_block pass(values:float...)->color; ...; end
        \\expand_block mixed(head:float,values:any...)->color; ...; end
        \\expand_block ink(values:color...)->color; ...; end
        \\expand_block named(values:float...; c:color)->color; ...; end
        \\fn f(x:float,y:float)->color;
    ;
    const tail = "; end; paint:=f";
    for ([_]bool{ false, true }) |opt| for ([_]Case{
        .{ .body = "pass(1/x) do color.rgb(0,0,0) end", .failure = error.DivisionByZero },
        .{ .body = "pass(y,1/x) do color.rgb(0,0,0) end", .failure = error.DivisionByZero },
        .{ .body = "ink(color.rgb(2*y,0,0)) do color.rgb(0,0,0) end", .failure = error.InvalidColor },
        .{ .body = "mixed(y,color.rgb(2*y,0,0),1/x) do color.rgb(0,0,0) end", .failure = error.InvalidColor },
        .{ .body = "mixed(1/x,color.rgb(2*y,0,0)) do color.rgb(0,0,0) end", .failure = error.DivisionByZero },
        .{ .body = "[y,1/x]; color.rgb(0,0,0)", .failure = error.DivisionByZero },
        .{ .body = "unused:=[[x,color.rgb(2*y,0,0)]]; color.rgb(0,0,0)", .failure = error.InvalidColor },
        .{ .body = "[1/x,[color.rgb(2*y,0,0)]]; color.rgb(0,0,0)", .failure = error.DivisionByZero },
        .{ .body = "named(1/x,c:color.rgb(2*y,0,0)) do color.rgb(0,0,0) end", .failure = error.DivisionByZero },
        .{ .body = "pass(1/x,block return color.rgb(0,0,0) end) do color.rgb(1,1,1) end", .failure = error.DivisionByZero },
    }) |case| {
        const script = try std.mem.concat(t.allocator, u8, &.{ head, case.body, tail });
        defer t.allocator.free(script);
        try withVm(script, opt, case, checkPack);
    };
}

const source =
    \\ramp:=color.sample.with([color.rgb(0.2,0.7,0.4),color.rgb(0.8,0.3,0.6)],space:"oklab")
    \\fn mapped(x:float,y:float)->color return ramp(x*y) end
    \\palette:=mapped
    \\fn flat(x:float,y:float)->color
    \\    if x < y then return color.rgb(x,y,x*y) end
    \\    return color.rgb(x,y,y*x)
    \\end
    \\fn row(x:float,y:float)->color return color.rgb(x*x,y,0) end
    \\fn col(x:float,y:float)->color return color.rgb(x,y*y,0) end
    \\fn both(x:float,y:float)->color return color.rgb(x*x,y*y,x*y,1-x*x) end
    \\fn peak(x:float,y:float)->color return color.rgb(x*(1-x),0,0) end
    \\fn top(x:float,y:float)->color return color.rgb(4*x*(1-x),0,0) end
    \\fn crease(x:float,y:float)->color
    \\    if x<y then return color.rgb(x,0,0) end
    \\    return color.rgb(y,0,0)
    \\end
    \\fn jump(x:float,y:float)->color
    \\    if x<y then return color.rgb(1,0,0) end
    \\    return color.rgb(0,0,0)
    \\end
    \\fn wave(x:float,y:float)->color return color.rgb(0.5+0.5*math.sin(x),y,0) end
    \\fn bad(x:float,y:float)->color
    \\    if x<0.4 then return color.rgb(x,y,0) end
    \\    return color.rgb(x*2,y,0)
    \\end
    \\plane:=flat
    \\horizontal:=row
    \\vertical:=col
    \\quad:=both
    \\hidden:=peak
    \\saturated:=top
    \\bent:=crease
    \\step:=jump
    \\trig:=wave
    \\invalid:=bad
;

fn bind(a: std.mem.Allocator, rt: *Runtime, vm: *Machine, name: []const u8, domain: Field.Domain) !Field {
    var ip: usize = 0;
    return Field.bind(a, rt, vm, vm.getGlobal(name).?.function, domain, &ip);
}

fn verify(f: *const Field, options: Field.Options) !usize {
    var result = try f.linearize(t.allocator, options);
    defer result.deinit(t.allocator);
    try t.expect(result.max_error <= options.tolerance);
    try t.expect(result.max_boundary_error <= options.boundary_tolerance);
    try t.expectEqual(options.allow_estimates, result.estimated);
    var work: usize = 1 << 24;
    var points = try Field.Points.init(f, &work);
    defer points.deinit();
    const a, const b = f.domain;
    const expected_area = (a.high - a.low) * (b.high - b.low);
    if (result.regions.len == 0) {
        var area: f64 = 0;
        for (result.patches, 0..) |*patch, index| {
            const u, const v = patch.domain;
            for (result.patches[0..index]) |*other| {
                const x, const y = other.domain;
                try t.expect(u.hi <= x.lo or x.hi <= u.lo or v.hi <= y.lo or y.hi <= v.lo);
            }
            area += (u.hi - u.lo) * (v.hi - v.lo);
            inline for (f.domain, patch.domain) |d, p| {
                try t.expect(d.low <= p.lo and p.lo <= p.hi and p.hi <= d.high);
            }
            for (0..9) |i| for (0..9) |j| {
                const xy: Field.Point = .{
                    std.math.lerp(u.lo, u.hi, @as(f64, @floatFromInt(i)) / 8),
                    std.math.lerp(v.lo, v.hi, @as(f64, @floatFromInt(j)) / 8),
                };
                try t.expect(patch.at(xy).maxDiff(try points.evaluate(xy)) <= result.max_error);
            };
        }
        try t.expectEqual(expected_area, area);
        return result.patches.len;
    }

    var area: f64 = 0;
    for (result.regions) |*r| {
        area += r.clip.signedArea();
    }
    try t.expectApproxEqAbs(expected_area, area, 1e-9 + result.max_boundary_error * 8);
    // Verify interior grid points against exact samples.
    for (1..16) |i| for (1..16) |j| {
        const xy: Field.Point = .{
            std.math.lerp(a.low, a.high, @as(f64, @floatFromInt(i)) / 16),
            std.math.lerp(b.low, b.high, @as(f64, @floatFromInt(j)) / 16),
        };
        // Skip points lying exactly on the diagonal for strict/open comparisons
        // when max_boundary_error == 0 is checked at exact boundary elsewhere.
        if (@abs(xy[0] - xy[1]) < 1e-12) continue;
        const approx = (try result.colorAt(xy)) orelse return error.MissingCoverage;
        try t.expect(approx.maxDiff(try points.evaluate(xy)) <= result.max_error + 1e-12);
    };
    return result.patches.len;
}

fn shapes(_: void, rt: *Runtime, vm: *Machine) !void {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const exact = try bind(a, rt, vm, "plane", unit);
    try t.expectEqual(1, try verify(&exact, .{ .max_depth = 0, .tolerance = 1e-12 }));
    for ([_][]const u8{ "horizontal", "vertical" }) |name| {
        const f = try bind(a, rt, vm, name, unit);
        // h²/4 <= 0.001 requires sixteen strips and no cut on the linear axis.
        try t.expectEqual(16, try verify(&f, .{ .max_patches = 16, .tolerance = 0.001 }));
    }
    const both = try bind(a, rt, vm, "quad", unit);
    try t.expectEqual(64, try verify(&both, .{ .tolerance = 0.005, .max_depth = 3 }));
    const peak = try bind(a, rt, vm, "hidden", unit);
    try t.expect(try verify(&peak, .{ .tolerance = 0.01 }) > 1);
    const crease = try bind(a, rt, vm, "bent", unit);
    // Predicate decomposition splits `if x < y` into two exact triangles,
    // each covered by a single exact bilinear patch.
    try t.expectEqual(2, try verify(&crease, .{ .tolerance = 0.05 }));
    const step = try bind(a, rt, vm, "step", unit);
    // Discontinuous step decomposes into two exact solid regions with zero patches.
    try t.expectEqual(0, try verify(&step, .{ .tolerance = 0.05 }));
    const palette = try bind(a, rt, vm, "palette", unit);
    try t.expect(try verify(&palette, .{ .tolerance = 0.02 }) > 1);
    const trig = try bind(a, rt, vm, "trig", unit);
    try t.expectError(error.Uncertified, trig.linearize(t.allocator, .{}));
    try t.expect(try verify(&trig, .{ .allow_estimates = true, .tolerance = 0.02 }) > 1);
}

test "adaptive field verifies RGBA, anisotropic cuts, equal corners, creases and steps" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, shapes);
}

fn allocate(a: std.mem.Allocator, f: *const Field) !void {
    var copy = f.*;
    copy.source.scratch = a;
    var result = try copy.linearize(a, .{ .tolerance = 0.02 });
    defer result.deinit(a);
}

fn limits(_: void, rt: *Runtime, vm: *Machine) !void {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const f = try bind(a, rt, vm, "quad", unit);
    try t.expectError(error.PatchLimit, f.linearize(t.allocator, .{ .max_patches = 3 }));
    try t.expectError(error.DepthLimit, f.linearize(t.allocator, .{ .max_depth = 1, .tolerance = 0.001 }));
    try t.expectError(error.WorkLimit, f.linearize(t.allocator, .{ .max_work = 0 }));
    try t.expectError(error.InvalidTolerance, f.linearize(t.allocator, .{ .tolerance = 0 }));
    const invalid = try bind(a, rt, vm, "invalid", unit);
    try t.expectError(error.InvalidColor, invalid.linearize(t.allocator, .{}));
    // Rounding may prevent a proof of channel validity at a touching maximum.
    // A stronger enclosure can also satisfy this test by certifying the result.
    const peak = try bind(a, rt, vm, "saturated", unit);
    _ = verify(&peak, .{ .max_depth = 4, .tolerance = 0.1 }) catch |err| switch (err) {
        error.DepthLimit => 0,
        else => return err,
    };
    var open = unit;
    open[0].left_closed = false;
    const partial = try bind(a, rt, vm, "plane", open);
    try t.expectError(error.InvalidDomain, partial.linearize(t.allocator, .{}));
    const point: Field.Domain = @splat(.{ .low = 0.5, .high = 0.5 });
    const fixed = try bind(a, rt, vm, "quad", point);
    try t.expectEqual(1, try verify(&fixed, .{}));
    for (0..2) |axis| {
        var line = point;
        line[axis] = unit[axis];
        const curve = try bind(a, rt, vm, "quad", line);
        try t.expectEqual(4, try verify(&curve, .{ .tolerance = 0.02 }));
    }
    const tiny = try bind(a, rt, vm, "plane", @splat(.{ .low = 0.5, .high = std.math.nextAfter(f64, 0.5, 1) }));
    try t.expectError(error.PrecisionRange, tiny.linearize(t.allocator, .{ .tolerance = std.math.floatEps(f64) }));
    try t.checkAllAllocationFailures(t.allocator, allocate, .{&f});
}

test "adaptive field handles closed degenerate boxes and releases partial output on failure" {
    try withVm(source, false, {}, limits);
}

fn checkCapturedGlobal(_: void, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ip: usize = 0;
    const f = vm.getGlobal("paint").?.function;
    const valid = try Field.bind(arena.allocator(), rt, vm, f, unit, &ip);
    _ = try valid.sample(.{ 0, 1 });
    const slot = for (vm.program.global_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, "u")) break &vm.globals[i];
    } else return error.MissingGlobal;
    for ([_]@import("../../types.zig").Value{ .{ .number = std.math.nan(f64) }, .{ .quantity = .{ .value = std.math.inf(f64) } } }) |bad| {
        slot.* = bad;
        const field = try Field.bind(arena.allocator(), rt, vm, f, unit, &ip);
        _ = try field.sample(.{ 1, 0 });
        try t.expectError(error.NonFinite, field.sample(.{ 0, 1 }));
    }
}

test "color fields report invalid captures only on the executed branch" {
    const script = "u:=0.0; fn draw(x:float,y:float)->color; if x<y then q:=u end; color.rgb(x,y,0); end; paint:=draw";
    for ([_]bool{ false, true }) |optimize| try withVm(script, optimize, {}, checkCapturedGlobal);
}
