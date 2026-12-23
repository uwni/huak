//! Comprehensive tests for 2D predicate region decomposition, curved and
//! multi-branch boundaries, poles outside active regions, strict vs non-strict
//! boundary ownership, measure-zero branches, plateaus, singularities and OOM.
const std = @import("std");
const t = std.testing;
const withVm = @import("../symbolic/test_vm.zig").withVm;
const Field = @import("../../color/function.zig").ColorFunction(2);
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const unit: Field.Domain = @splat(.{ .low = 0, .high = 1 });
const centered: Field.Domain = @splat(.{ .low = -0.5, .high = 0.5 });

const source =
    \\fn disk_fn(x:float,y:float)->color
    \\    if x*x+y*y<=0.25 then return color.rgb(1,0,0) end
    \\    return color.rgb(0,0,1)
    \\end
    \\fn hole_fn(x:float,y:float)->color
    \\    dx:=x-0.5
    \\    dy:=y-0.5
    \\    if dx*dx+dy*dy<=0.09 then return color.rgb(0,1,0) end
    \\    return color.rgb(0,0,1)
    \\end
    \\fn quadrants_fn(x:float,y:float)->color
    \\    if x<0.5 then
    \\        if y<0.5 then return color.rgb(1,0,0) end
    \\        return color.rgb(0,1,0)
    \\    end
    \\    if y<0.5 then return color.rgb(0,0,1) end
    \\    return color.rgb(1,1,0)
    \\end
    \\fn disk_half_fn(x:float,y:float)->color
    \\    if x*x+y*y<=0.36 then
    \\        if y<x then return color.rgb(1,0,0) end
    \\        return color.rgb(0,1,0)
    \\    end
    \\    if y<x then return color.rgb(0,0,1) end
    \\    return color.rgb(1,1,1)
    \\end
    \\fn logic_fn(x:float,y:float)->color
    \\    p:=x<0.5 and y<0.75
    \\    if p then return color.rgb(x,0,0.5) end
    \\    return color.rgb(0,y,0)
    \\end
    \\fn pole_outside_fn(x:float,y:float)->color
    \\    r2:=x*x+y*y
    \\    if r2>0.25 then return color.rgb(0.25/r2,0,0) end
    \\    return color.rgb(0,0,0)
    \\end
    \\fn guarded_diff_fn(x:float,y:float)->color
    \\    if x<y then return color.rgb(y-x,0,0) end
    \\    return color.rgb(x-y,0,0)
    \\end
    \\fn strict_lt_fn(x:float,y:float)->color
    \\    if x<0.5 then return color.rgb(1,0,0) end
    \\    return color.rgb(0,0,1)
    \\end
    \\fn nonstrict_le_fn(x:float,y:float)->color
    \\    if x<=0.5 then return color.rgb(1,0,0) end
    \\    return color.rgb(0,0,1)
    \\end
    \\fn thin_eq_fn(x:float,y:float)->color
    \\    if x==y then return color.rgb(0,1,0) end
    \\    return color.rgb(1,0,0)
    \\end
    \\fn thin_ne_fn(x:float,y:float)->color
    \\    if x!=y then return color.rgb(1,0,0) end
    \\    return color.rgb(0,1,0)
    \\end
    \\fn thin_same_fn(x:float,y:float)->color
    \\    if x==y then return color.rgb(1,0,0) end
    \\    return color.rgb(1,0,0)
    \\end
    \\fn plateau_fn(x:float,y:float)->color
    \\    if math.floor(2*x)==0 then return color.rgb(1,0,0) end
    \\    return color.rgb(0,0,1)
    \\end
    \\fn singular_cross_fn(x:float,y:float)->color
    \\    if x*x<y*y then return color.rgb(1,0,0) end
    \\    return color.rgb(0,0,1)
    \\end
    \\fn abs_crease_fn(x:float,y:float)->color
    \\    return color.rgb(math.abs(x-y),0,0)
    \\end
    \\disk:=disk_fn
    \\hole:=hole_fn
    \\quadrants:=quadrants_fn
    \\disk_half:=disk_half_fn
    \\logic:=logic_fn
    \\pole_outside:=pole_outside_fn
    \\guarded_diff:=guarded_diff_fn
    \\strict_lt:=strict_lt_fn
    \\nonstrict_le:=nonstrict_le_fn
    \\thin_eq:=thin_eq_fn
    \\thin_ne:=thin_ne_fn
    \\thin_same:=thin_same_fn
    \\plateau:=plateau_fn
    \\singular_cross:=singular_cross_fn
    \\abs_crease:=abs_crease_fn
;

fn bind(a: std.mem.Allocator, rt: *Runtime, vm: *Machine, name: []const u8, domain: Field.Domain) !Field {
    var ip: usize = 0;
    return Field.bind(a, rt, vm, vm.getGlobal(name).?.function, domain, &ip);
}

fn verifyRegionField(f: *const Field, options: Field.Options, boundary_margin: f64, nearBoundary: *const fn (f64, f64, f64) bool) !Field.Linearization {
    var result = try f.linearize(t.allocator, options);
    errdefer result.deinit(t.allocator);
    try t.expect(result.max_error <= options.tolerance);
    try t.expect(result.max_boundary_error <= options.boundary_tolerance);
    try t.expectEqual(options.allow_estimates, result.estimated);
    const a, const b = f.domain;
    const expected_area = (a.high - a.low) * (b.high - b.low);
    var area: f64 = 0;
    for (result.regions) |*r| area += r.clip.signedArea();
    if (result.regions.len != 0) {
        try t.expectApproxEqAbs(expected_area, area, 1e-6 + result.max_boundary_error * 12);
    }
    var work: usize = 1 << 24;
    var points = try Field.Points.init(f, &work);
    defer points.deinit();
    const n: usize = 24;
    for (1..n) |i| for (1..n) |j| {
        const x = std.math.lerp(a.low, a.high, @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
        const y = std.math.lerp(b.low, b.high, @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(n)));
        if (nearBoundary(x, y, boundary_margin)) continue;
        const approx = (try result.colorAt(.{ x, y })) orelse return error.MissingCoverage;
        const exact = try points.evaluate(.{ x, y });
        try t.expect(approx.maxDiff(exact) <= result.max_error + 1e-12);
    };
    return result;
}

fn nearCircle05(x: f64, y: f64, m: f64) bool {
    return @abs(@sqrt(x * x + y * y) - 0.5) <= m;
}
fn nearCenteredCircle03(x: f64, y: f64, m: f64) bool {
    return @abs(@sqrt((x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5)) - 0.3) <= m;
}
fn nearQuadrants(x: f64, y: f64, m: f64) bool {
    return @abs(x - 0.5) <= m or @abs(y - 0.5) <= m;
}
fn nearDiskHalf(x: f64, y: f64, m: f64) bool {
    return @abs(@sqrt(x * x + y * y) - 0.6) <= m or @abs(x - y) <= m;
}
fn nearLogic(x: f64, y: f64, m: f64) bool {
    return @abs(x - 0.5) <= m or @abs(y - 0.75) <= m;
}
fn nearDiagonal(x: f64, y: f64, m: f64) bool {
    return @abs(x - y) <= m;
}
fn nearNone(_: f64, _: f64, _: f64) bool {
    return false;
}

fn testCurvedAndMultiBranch(_: void, rt: *Runtime, vm: *Machine) !void {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    // 1. Curved disk jump -> 2 solid regions, 0 patches.
    {
        const f = try bind(a, rt, vm, "disk", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 1e-6, .boundary_tolerance = 5e-4 }, 2e-3, nearCircle05);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), res.regions.len);
        try t.expectEqual(@as(usize, 0), res.patches.len);
        try t.expect(res.max_boundary_error <= 5e-4);
    }

    // 2. Interior disk with holed outer region -> 2 solid regions, 0 patches.
    {
        const f = try bind(a, rt, vm, "hole", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 1e-6, .boundary_tolerance = 5e-4 }, 2e-3, nearCenteredCircle03);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), res.regions.len);
        try t.expectEqual(@as(usize, 0), res.patches.len);
        // Verify center is green and corners are blue.
        try t.expect((try res.colorAt(.{ 0.5, 0.5 })).?.maxDiff(.{ .g = 1 }) <= 1e-12);
        try t.expect((try res.colorAt(.{ 0.05, 0.05 })).?.maxDiff(.{ .b = 1 }) <= 1e-12);
    }

    // 3. Quadrants -> 4 exact solid regions, 0 patches, 0 boundary error.
    {
        const f = try bind(a, rt, vm, "quadrants", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 1e-6 }, 1e-9, nearQuadrants);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 4), res.regions.len);
        try t.expectEqual(@as(usize, 0), res.patches.len);
        try t.expectEqual(@as(f64, 0), res.max_boundary_error);
    }

    // 4. Transverse junction: disk intersected with diagonal half-plane -> 4 regions, 0 patches.
    {
        const f = try bind(a, rt, vm, "disk_half", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 1e-6, .boundary_tolerance = 5e-4 }, 3e-3, nearDiskHalf);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 4), res.regions.len);
        try t.expectEqual(@as(usize, 0), res.patches.len);
    }

    // 5. Boolean `and` composition with smooth gradients inside each branch.
    {
        const f = try bind(a, rt, vm, "logic", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 1e-6 }, 1e-9, nearLogic);
        defer res.deinit(t.allocator);
        try t.expect(res.regions.len >= 2);
        try t.expectEqual(@as(f64, 0), res.max_boundary_error);
    }
}

test "field regions decompose curved jumps, holes, multi-branch junctions and boolean logic" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, testCurvedAndMultiBranch);
}

fn testPolesGuardedAndCreases(_: void, rt: *Runtime, vm: *Machine) !void {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    // 6. Pole at (0,0) lies inside the outer region's bbox, outside its clip.
    {
        const f = try bind(a, rt, vm, "pole_outside", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 0.02, .boundary_tolerance = 1e-3, .max_depth = 10 }, 5e-3, nearCircle05);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), res.regions.len);
        try t.expect(res.patches.len >= 1);
    }

    // 7. Guarded channel validity across diagonal boundary (`y - x` under `x < y`).
    {
        const f = try bind(a, rt, vm, "guarded_diff", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 0.02, .max_depth = 8 }, 1e-9, nearDiagonal);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), res.regions.len);
        try t.expectEqual(@as(f64, 0), res.max_boundary_error);
    }

    // 8. In-expression crease without top-level `if` (`math.abs(x - y)`).
    {
        const f = try bind(a, rt, vm, "abs_crease", unit);
        var res = try verifyRegionField(&f, .{ .tolerance = 0.05, .max_depth = 10 }, 0, nearNone);
        defer res.deinit(t.allocator);
        try t.expectEqual(@as(usize, 0), res.regions.len);
        try t.expect(res.patches.len >= 1);
    }
}

test "field regions handle external poles, guarded validity and in-expression creases" {
    try withVm(source, false, {}, testPolesGuardedAndCreases);
}

fn testBoundarySemantics(_: void, rt: *Runtime, vm: *Machine) !void {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();

    // 9. Strict `<` vs non-strict `<=` boundary ownership.
    {
        const lt = try bind(a, rt, vm, "strict_lt", unit);
        var r_lt = try lt.linearize(t.allocator, .{ .tolerance = 1e-6 });
        defer r_lt.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), r_lt.regions.len);
        const on_lt = (try r_lt.colorAt(.{ 0.5, 0.5 })) orelse return error.MissingCoverage;
        try t.expect(on_lt.maxDiff(try lt.sample(.{ 0.5, 0.5 })) <= 1e-12);

        const le = try bind(a, rt, vm, "nonstrict_le", unit);
        var r_le = try le.linearize(t.allocator, .{ .tolerance = 1e-6 });
        defer r_le.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), r_le.regions.len);
        const on_le = (try r_le.colorAt(.{ 0.5, 0.5 })) orelse return error.MissingCoverage;
        try t.expect(on_le.maxDiff(try le.sample(.{ 0.5, 0.5 })) <= 1e-12);
        // The two fields must disagree on the exact boundary x = 0.5.
        try t.expect(on_lt.maxDiff(on_le) > 0.5);
    }

    // 10. Measure-zero distinct-color equality branches must error explicitly.
    {
        const eq = try bind(a, rt, vm, "thin_eq", unit);
        try t.expectError(error.UnrepresentablePoint, eq.linearize(t.allocator, .{}));
        const ne = try bind(a, rt, vm, "thin_ne", unit);
        try t.expectError(error.UnrepresentablePoint, ne.linearize(t.allocator, .{}));
        // Same color on the measure-zero line is representable.
        const same = try bind(a, rt, vm, "thin_same", unit);
        var r_same = try same.linearize(t.allocator, .{});
        defer r_same.deinit(t.allocator);
        try t.expectEqual(@as(usize, 1), r_same.patches.len);
    }

    // 11. Positive-measure equality plateau (`floor(2*x) == 0`).
    {
        const p = try bind(a, rt, vm, "plateau", unit);
        var r = try verifyRegionField(&p, .{ .tolerance = 1e-6 }, 1e-9, nearQuadrants);
        defer r.deinit(t.allocator);
        try t.expectEqual(@as(usize, 2), r.regions.len);
        try t.expectEqual(@as(usize, 0), r.patches.len);
        try t.expect((try r.colorAt(.{ 0.25, 0.5 })).?.maxDiff(.{ .r = 1 }) <= 1e-12);
        try t.expect((try r.colorAt(.{ 0.75, 0.5 })).?.maxDiff(.{ .b = 1 }) <= 1e-12);
    }

    // 12. Singular crossing `x^2 - y^2 = 0` at origin: reject without estimates,
    // succeed with `estimated = true` when explicitly opted in.
    {
        const s = try bind(a, rt, vm, "singular_cross", centered);
        try t.expectError(error.UncertifiedBoundary, s.linearize(t.allocator, .{ .max_depth = 6, .boundary_tolerance = 0.05 }));
        var r = try s.linearize(t.allocator, .{ .max_depth = 6, .boundary_tolerance = 0.05, .allow_estimates = true });
        defer r.deinit(t.allocator);
        try t.expect(r.estimated);
        try t.expect(r.regions.len >= 2);
    }
}

test "field regions enforce boundary ownership, thin-zero rejection, plateaus and singularities" {
    try withVm(source, false, {}, testBoundarySemantics);
}

fn allocDisk(a: std.mem.Allocator, f: *const Field) !void {
    var copy = f.*;
    copy.source.scratch = a;
    var res = try copy.linearize(a, .{ .tolerance = 0.01, .boundary_tolerance = 0.01, .max_depth = 6 });
    defer res.deinit(a);
}

fn testOom(_: void, rt: *Runtime, vm: *Machine) !void {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const disk = try bind(a, rt, vm, "disk", unit);
    try t.checkAllAllocationFailures(t.allocator, allocDisk, .{&disk});
    const quads = try bind(a, rt, vm, "quadrants", unit);
    try t.checkAllAllocationFailures(t.allocator, allocDisk, .{&quads});
}

test "field regions release all allocations cleanly on OOM" {
    try withVm(source, false, {}, testOom);
}
