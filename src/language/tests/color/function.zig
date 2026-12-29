const std = @import("std");
const t = std.testing;
const withVm = @import("../symbolic/test_vm.zig").withVm;
const ColorFunction = @import("../../color/function.zig").ColorFunction;
const Curve = ColorFunction(1);
const Field = ColorFunction(2);
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const Color = @import("drawing").style.Color;

const unit: Curve.Domain = .{ .low = 0, .high = 1 };
const square: Field.Domain = @splat(unit);
const full: Curve.Box = .{ .lo = 0, .hi = 1 };
const lower: Curve.Box = .{ .lo = 0.125, .hi = 0.25 };
const upper: Curve.Box = .{ .lo = 0.5, .hi = 0.75 };

fn checkGuard(_: void, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ip: usize = 0;
    const field = try Field.bind(arena.allocator(), rt, vm, vm.getGlobal("paint").?.function, square, &ip);
    try t.expectEqual(Color.black, try field.sample(.{ 0, 1 }));
    try t.expectError(error.InvalidColor, field.sample(.{ 1, 1 }));
    try t.expectError(error.InvalidColor, Curve.bind(arena.allocator(), rt, vm, vm.getGlobal("line").?.function, unit, &ip));
    const curve = try Curve.bind(arena.allocator(), rt, vm, vm.getGlobal("split").?.function, unit, &ip);
    const branches = curve.source.formula.program.plan.branches;
    try t.expect(branches.len >= 2);
    for (branches) |branch| try t.expect(branch.checks != null and branch.checks.?.previous == null);

    const joined = try Field.bind(arena.allocator(), rt, vm, vm.getGlobal("joined").?.function, square, &ip);
    try t.expectError(error.DivisionByZero, joined.sample(.{ 0, 1 }));
    try t.expectError(error.DivisionByZero, joined.sample(.{ 0, 0 }));
    try t.expectError(error.InvalidColor, joined.sample(.{ 1, 1 }));
    try t.expectEqual(Color.black, try joined.sample(.{ 1, 0 }));
    // The outer argument precedes the test and is not replayed after the join.
    const ops = joined.source.program.plan.operations;
    try t.expectEqual(3, ops.len);
    try t.expect(ops[0].kind.eager == .scalar and ops[1].kind == .relation and ops[2].kind.eager == .ink);
}

test "symbolic pack observes colors only on the active branch" {
    const script =
        \\expand_block shade(cs:color...)->color; ...; end
        \\fn paint_at(x:float,y:float)->color
        \\    if x==0 then return color.rgb(0,0,0) end
        \\    shade(color.rgb(y,0,0),color.rgb(2*y,0,0)) do color.rgb(0,0,0) end
        \\end
        \\paint:=paint_at
        \\line:=paint_at.with(1)
        \\fn curve(t:float)->color
        \\    shade(color.rgb(t*t,0,0),if t<0.5 then color.rgb(0,0,0) else color.rgb(1,1,1) end) do color.rgb(0,0,0) end
        \\end
        \\split:=curve
        \\expand_block pass(args:float...)->color; ...; end
        \\fn choose(x:float,y:float)->color
        \\    pass(1/x, if y>0.5 then block [color.rgb(2*y,0,0)]; 1 end else 1 end) do color.rgb(0,0,0) end
        \\end
        \\joined:=choose
    ;
    for ([_]bool{ false, true }) |opt| try withVm(script, opt, {}, checkGuard);
}

fn contains(channels: anytype, color: Color) !void {
    for (channels, color.values()) |*c, v| try t.expect(c.range.lo <= v and v <= c.range.hi);
}

const source =
    \\fn surface(a:float,x:float,y:float;alpha:float=0.75)->color
    \\    if x<y then return color.rgb(x,y,a,alpha) end
    \\    return color.rgb(a,x,y,alpha)
    \\end
    \\paint:=surface.with(0.125,alpha:0.5)
    \\fn bindSurface(a:float) -> function; return surface.with(a,alpha:0.5); end
    \\binder:=bindSurface
    \\slice:=paint.with(0.5)
    \\fn safe(x:float,y:float)->color
    \\    unused:=x<y
    \\    if x<0.5 then
    \\        discarded:=math.sin(y)
    \\        return color.rgb(0,0,0)
    \\    end
    \\    checked:=color.rgb(2*y,0,0)
    \\    return color.rgb(1,1,1)
    \\end
    \\checked:=safe
    \\fn pole(x:float,y:float)->color
    \\    if x<0.5 then return color.rgb(0,0,0) end
    \\    z:=1/(y-0.5)
    \\    return color.rgb(1,1,1)
    \\end
    \\guarded:=pole
    \\fn wave(t:float)->color
    \\    v:=math.sin(t)
    \\    return color.rgb(v*v,0,0)
    \\end
    \\varying:=wave
    \\fn test_wave(x:float,y:float)->color
    \\    if math.sin(x)<y then return color.rgb(0,0,0) end
    \\    return color.rgb(1,1,1)
    \\end
    \\uncertain:=test_wave
;

fn checkSurface(_: void, rt: *Runtime, vm: *Machine) !void {
    var out = std.heap.ArenaAllocator.init(t.allocator);
    defer out.deinit();
    const a = out.allocator();
    var ip: usize = 0;
    const paint = vm.getGlobal("paint").?;
    const slice = vm.getGlobal("slice").?.function;
    try t.expectError(error.Unsupported, Field.bind(a, rt, vm, slice, square, &ip));
    try t.expectError(error.Unsupported, Curve.bind(a, rt, vm, paint.function, unit, &ip));
    const field = try Field.bind(a, rt, vm, paint.function, square, &ip);
    const captured = try vm.invokeFunction(vm.getGlobal("binder").?, &.{.{ .quantity = .{ .value = 0.125 } }});
    const same = try Field.bind(a, rt, vm, captured.function, square, &ip);
    try t.expectEqual(try field.sample(.{ 0.25, 0.5 }), try same.sample(.{ 0.25, 0.5 }));
    const curve = try Curve.bind(a, rt, vm, slice, unit, &ip);
    try t.expectError(error.Subdivide, field.bounds(.{ full, full }));
    // x < y is false throughout the first rectangle, including the
    // shared corner. On the second rectangle only that corner is false.
    const half: Curve.Box = .{ .lo = 0, .hi = 0.5 };
    const right = try field.bounds(.{ upper, half });
    try t.expectError(error.Subdivide, field.bounds(.{ half, upper }));
    const left = try field.bounds(.{ lower, upper });
    const diagonal = try field.bounds(.{ .point(0.5), .point(0.5) });
    try contains(&diagonal, try field.sample(.{ 0.5, 0.5 }));
    try t.expectError(error.Subdivide, curve.bounds(full));
    const segment = try curve.bounds(half);
    try t.expectEqual(right[0].range, segment[0].range);

    var work: usize = 16384;
    var points = try Curve.Points.init(&curve, &work);
    defer points.deinit();
    for (0..17) |i| {
        const x = @as(f64, @floatFromInt(i)) / 16;
        for (0..17) |j| {
            const y = @as(f64, @floatFromInt(j)) / 16;
            const expected = try rt.color(try vm.invokeFunction(paint, &.{ .{ .number = x }, .{ .number = y } }));
            try t.expectEqual(expected, try field.sample(.{ x, y }));
            if (x == 0.5) {
                try t.expectEqual(expected, try curve.sample(y));
                try t.expectEqual(expected, try points.evaluate(y));
                if (y <= 0.5) try contains(&segment, expected);
            }
            if (x >= upper.lo and x <= upper.hi and y <= half.hi) try contains(&right, expected);
            if (x >= lower.lo and x <= lower.hi and y >= upper.lo and y <= upper.hi) try contains(&left, expected);
        }
    }
}

test "symbolic color functions agree with the VM and the one-axis slice at strict boundaries" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkSurface);
}

fn checkEager(_: void, rt: *Runtime, vm: *Machine) !void {
    var out = std.heap.ArenaAllocator.init(t.allocator);
    defer out.deinit();
    var ip: usize = 0;
    const checked = try Field.bind(out.allocator(), rt, vm, vm.getGlobal("checked").?.function, square, &ip);
    var work: usize = 4096;
    var boxes = try Field.Boxes.init(&checked, &work);
    defer boxes.deinit();
    // An unused uncertain comparison does not suspend. A discarded
    // operation on the executed path still affects the proof.
    const estimated = try boxes.evaluate(.{ lower, full });
    for (&estimated) |*c| try t.expect(c.estimated);
    try t.expectError(error.Subdivide, boxes.evaluate(.{ upper, full }));
    try t.expectError(error.InvalidColor, boxes.evaluate(.{ upper, .point(1) }));
    try t.expectError(error.InvalidColor, checked.sample(.{ 0.75, 1 }));
    const exact = try boxes.evaluate(.{ upper, lower });
    for (&exact) |*c| try t.expect(!c.estimated);
    try contains(&exact, Color.white);
    try t.expect(work < 4096);
    work = 0;
    try t.expectError(error.ExpressionLimit, boxes.evaluate(.{ upper, lower }));

    const guarded = try Field.bind(out.allocator(), rt, vm, vm.getGlobal("guarded").?.function, square, &ip);
    try t.expectEqual(Color.black, try guarded.sample(.{ 0, 0.5 }));
    try t.expectError(error.DivisionByZero, guarded.sample(.{ 1, 0.5 }));
    try contains(&(try guarded.bounds(.{ lower, full })), Color.black);
    try t.expectError(error.Subdivide, guarded.bounds(.{ upper, full }));

    const uncertain = try Field.bind(out.allocator(), rt, vm, vm.getGlobal("uncertain").?.function, square, &ip);
    try t.expectEqual(Color.black, try uncertain.sample(.{ 0.125, 0.75 }));
    try t.expectError(error.Subdivide, uncertain.bounds(.{ lower, upper }));
    const curve = try Curve.bind(out.allocator(), rt, vm, vm.getGlobal("varying").?.function, unit, &ip);
    const proof = try curve.bounds(lower);
    try t.expect(proof[0].estimated);
    try contains(&proof, try curve.sample(0.1875));
}

test "symbolic box proofs observe only executed locals and reset estimates without resetting work" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkEager);
}

fn checkDiscarded(_: void, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ip: usize = 0;
    const f = vm.getGlobal("paint").?;
    const c = try Curve.bind(a, rt, vm, f.function, unit, &ip);
    const d = try Field.bind(a, rt, vm, vm.getGlobal("field").?.function, square, &ip);
    // At 2^40 the spacing is 2^-12. Both ends are exact, but adding
    // x rounds to 2^40 + 1, so the observed input is 1 + 3 * 2^-14.
    const x = 1 - 0x1p-14;
    try t.expectEqual(Color.black, try c.sample(0.5));
    try t.expectError(error.InvalidColor, d.sample(.{ 0, x }));
    try t.expectError(error.InvalidColor, c.sample(x));
    try t.expectError(error.InvalidColor, c.bounds(.point(x)));
    try t.expectError(error.Subdivide, c.bounds(full));
    try t.expectError(error.InvalidColor, c.linearize(a, .{}));
    const safe = try Curve.bind(a, rt, vm, vm.getGlobal("safe").?.function, unit, &ip);
    const line = try safe.linearize(a, .{ .max_work = 0 });
    try t.expectEqual(0, line.max_error);
    try t.expectError(error.RuntimeFailed, vm.invokeFunction(f, &.{.{ .number = x }}));
}

test "symbolic color checks on discarded affine values include the interior" {
    inline for (.{
        "color.rgb(w,0,0)",
        "color.mix(k,k,w)",
        "color.mix(color.rgb(w,0,0),k,1.0)",
    }) |observation| {
        const input =
            \\fn surface(y:float,x:float)->color
            \\    k:=color.rgb(0,0,0)
            \\    w:=((1099511627776.0+x)-1099511627776.0-x)*4.0+x
            \\    discarded:=
        ++ observation ++ "\n" ++
            \\    return k
            \\end
            \\fn exact(x:float)->color
            \\    unused:=color.rgb(1.0-x,0,0)
            \\    return color.rgb(0,0,0)
            \\end
            \\field:=surface
            \\paint:=surface.with(0.0)
            \\safe:=exact
        ;
        for ([_]bool{ false, true }) |opt| try withVm(input, opt, {}, checkDiscarded);
    }
}

const Proof = @import("drawing").style.linearize.Proof;
const Interpolant = @import("drawing").style.color_bounds.Interpolant;

fn checkInterpolation(_: void, rt: *Runtime, vm: *Machine) !void {
    var out = std.heap.ArenaAllocator.init(t.allocator);
    defer out.deinit();
    var ip: usize = 0;
    const patch: Interpolant(2) = .{
        .domain = @splat(full),
        .colors = .{ .{ .a = 0 }, .{ .g = 1, .a = 0 }, .white, .{ .r = 1, .a = 0 } },
    };
    const field = try Field.bind(out.allocator(), rt, vm, vm.getGlobal("plane").?.function, square, &ip);
    var proof = try Proof.init(.{ .tolerance = 1e-12 });
    var bounds = try Field.Boxes.init(&field, &proof.remaining);
    defer bounds.deinit();
    const section: Field.Box = .{ .point(0.25), full };
    for ([_]Field.Box{ patch.domain, .{ lower, upper }, section, .{ .point(0.7), .point(0.4) } }) |box| {
        const limit = (try proof.testBox(2, &bounds, &patch, box)).?;
        try t.expect(limit <= proof.tolerance);
        for (0..17) |i| for (0..17) |j| {
            const point: Field.Point = .{
                std.math.lerp(box[0].lo, box[0].hi, @as(f64, @floatFromInt(i)) / 16),
                std.math.lerp(box[1].lo, box[1].hi, @as(f64, @floatFromInt(j)) / 16),
            };
            try t.expect(patch.at(point).maxDiff(try field.sample(point)) <= limit);
        };
    }
    try t.expect(!proof.estimated);

    // Only alpha changes. x^2 y - xy still attains -1/4 on the left half.
    // A new fit there would have error 1/16 and would wrongly pass at 0.1.
    const curved = try Field.bind(out.allocator(), rt, vm, vm.getGlobal("curved").?.function, square, &ip);
    var alpha = try Field.Boxes.init(&curved, &proof.remaining);
    defer alpha.deinit();
    const left: Field.Box = .{ .{ .lo = 0, .hi = 0.5 }, full };
    proof.tolerance = 0.1;
    try t.expectEqual(null, try proof.testBox(2, &alpha, &patch, left));
    proof.tolerance = 0.26;
    const limit = (try proof.testBox(2, &alpha, &patch, left)).?;
    try t.expect(limit >= 0.25 and limit < 0.25 + 1e-12);
}

test "color interpolation proves the same RGBA patch on full, restricted and collapsed boxes" {
    try withVm(
        \\fn exact(x:float,y:float)->color return color.rgb(x,y,x*y,x*y) end
        \\fn bend(x:float,y:float)->color return color.rgb(x,y,x*y,x*x*y) end
        \\plane:=exact
        \\curved:=bend
    , true, {}, checkInterpolation);
}

fn checkProofLimits(_: void, rt: *Runtime, vm: *Machine) !void {
    var out = std.heap.ArenaAllocator.init(t.allocator);
    defer out.deinit();
    var ip: usize = 0;
    const field = try Field.bind(out.allocator(), rt, vm, vm.getGlobal("checked").?.function, square, &ip);
    const patch: Interpolant(2) = .{ .domain = @splat(full), .colors = @splat(.black) };
    var proof = try Proof.init(.{});
    var bounds = try Field.Boxes.init(&field, &proof.remaining);
    defer bounds.deinit();
    // An undecided jump and a discarded invalid expression have different
    // outcomes. Neither can certify the patch from point samples.
    try t.expectEqual(null, try proof.testBox(2, &bounds, &patch, patch.domain));
    try t.expectError(error.InvalidColor, proof.testBox(2, &bounds, &patch, .{ upper, .point(1) }));
    try t.expectError(error.Uncertified, proof.testBox(2, &bounds, &patch, .{ lower, full }));
    proof.allow_estimates = true;
    try t.expect(try proof.testBox(2, &bounds, &patch, .{ lower, full }) != null);
    try t.expect(proof.estimated);
    proof.remaining = 1;
    try t.expectError(error.ExpressionLimit, proof.testBox(2, &bounds, &patch, .{ lower, full }));
    try t.expectError(error.WorkLimit, proof.testBox(2, &bounds, &patch, .{ lower, full }));
}

test "color interpolation distinguishes unresolved boxes, errors, estimates and shared work" {
    try withVm(source, true, {}, checkProofLimits);
}

fn checkDomain(_: void, rt: *Runtime, vm: *Machine) !void {
    var out = std.heap.ArenaAllocator.init(t.allocator);
    defer out.deinit();
    var ip: usize = 0;
    const f = vm.getGlobal("paint").?.function;
    const empty: Curve.Domain = .{ .low = 0, .high = 0, .left_closed = false };
    try t.expectError(error.InvalidDomain, Field.bind(t.failing_allocator, rt, vm, f, .{ unit, empty }, &ip));
    try t.expectError(error.InvalidDomain, Field.bind(t.failing_allocator, rt, vm, f, .{ .{ .low = 0, .high = std.math.inf(f64) }, unit }, &ip));
    const field = try Field.bind(out.allocator(), rt, vm, f, .{ .{ .low = 0.25, .high = 0.25 }, .{ .low = 0, .high = 1, .right_closed = false } }, &ip);
    const x: Curve.Box = .point(0.25);
    try t.expectError(error.NonFinite, field.sample(.{ 0.25, std.math.nan(f64) }));
    try t.expectError(error.InvalidDomain, field.sample(.{ 0.25, 1 }));
    try t.expectError(error.InvalidDomain, field.sample(.{ 0, 0.5 }));
    try t.expectError(error.InvalidDomain, field.bounds(.{ x, full }));
    try t.expectError(error.InvalidDomain, field.bounds(.{ x, .{ .lo = 0.5, .hi = 0 } }));
    try t.expectError(error.NonFinite, field.bounds(.{ .point(std.math.inf(f64)), lower }));
    try contains(&(try field.bounds(.{ x, upper })), try field.sample(.{ 0.25, 0.5 }));
}

test "symbolic domains preserve open ends, singleton axes and finite ordered boxes" {
    try withVm(source, true, {}, checkDomain);
}

test "symbolic RGB and OKLab table boxes include hard stops and obey the shared scan budget" {
    const colors = [_]Color{ .black, .{ .r = 1 }, .{ .g = 1 }, .{ .b = 1 }, .white };
    for ([_]Color.Space{ .rgb, .oklab }) |space| {
        const curve = try Curve.fromScale(.{ .colors = &colors, .positions = &.{ 0, 0.5, 0.5, 0.5, 1 } }, space, unit);
        var work: usize = 100;
        var boxes = try Curve.Boxes.init(&curve, &work);
        defer boxes.deinit();
        for ([_]Curve.Box{ full, .{ .lo = 0, .hi = 0.5 }, .point(0.5), upper, lower }) |span| {
            const proof = try boxes.evaluate(span);
            for (0..65) |i| {
                const x = span.lo + (span.hi - span.lo) * @as(f64, @floatFromInt(i)) / 64;
                try contains(&proof, try curve.sample(x));
            }
        }
        try t.expectEqual(Color{ .b = 1 }, try curve.sample(0.5));
        try t.expect(work < 100);
        work = 0;
        try t.expectError(error.ExpressionLimit, boxes.evaluate(full));
        try t.expectError(error.InvalidDomain, curve.bounds(.{ .lo = 0, .hi = 2 }));
    }
}

fn exercise(allocator: std.mem.Allocator, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const saved = rt.gpa;
    rt.gpa = allocator;
    defer rt.gpa = saved;
    var ip: usize = 0;
    const f = try Field.bind(arena.allocator(), rt, vm, vm.getGlobal("paint").?.function, square, &ip);
    const v = try f.sample(.{ 0.25, 0.625 });
    try contains(&(try f.bounds(.{ lower, upper })), v);
}

fn checkAllocations(_: void, rt: *Runtime, vm: *Machine) !void {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{ rt, vm });
}

test "symbolic field releases construction, decision and evaluation scratch on allocation failure" {
    try withVm(source, true, {}, checkAllocations);
}
