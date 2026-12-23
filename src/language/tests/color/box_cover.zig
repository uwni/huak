const std = @import("std");
const t = std.testing;
const withVm = @import("../symbolic/test_vm.zig").withVm;
const Field = @import("../../color/function.zig").ColorFunction(2);
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const Proof = @import("drawing").style.linearize.Proof;
const Patch = @import("drawing").style.color_bounds.Interpolant(2);
const square: Field.Domain = @splat(.{ .low = 0, .high = 1 });
const full: Field.Box = @splat(.{ .lo = 0, .hi = 1 });
const black: Patch = .{ .domain = full, .colors = @splat(.black) };

const source =
    \\fn seam(x:float,y:float)->color
    \\    if x<y then return color.rgb(x,y,x*y) end
    \\    return color.rgb(x,y,y*x)
    \\end
    \\fn jump(x:float,y:float)->color
    \\    if x<y then return color.rgb(0,0,0) end
    \\    return color.rgb(0.25,0,0)
    \\end
    \\fn line(x:float,y:float)->color
    \\    if x==y then return color.rgb(0,0,0,0) end
    \\    return color.rgb(0,0,0)
    \\end
    \\fn safe(x:float,y:float)->color
    \\    if x<y then return color.rgb(y-x,0,0) end
    \\    return color.rgb(x-y,0,0)
    \\end
    \\fn failure(x:float,y:float)->color
    \\    if x<y then return color.rgb(0,0,0) end
    \\    discarded:=color.rgb(2,0,0)
    \\    return color.rgb(0,0,0)
    \\end
    \\fn coupled(x:float,y:float)->color
    \\    a:=block
    \\        if x<y then return 1.0 end
    \\        return 0.0
    \\    end
    \\    return color.rgb(a*(1-a),0,0)
    \\end
    \\fn crease(x:float,y:float)->color
    \\    if x<y then return color.rgb(x,0,0) end
    \\    return color.rgb(y,0,0)
    \\end
    \\fn joined(x:float,y:float)->color
    \\    a:=block
    \\        if x<y then return 0.125 end
    \\        return 0.25
    \\    end
    \\    p:=x<0.5 and y<0.75
    \\    if p then return color.rgb(a,0,0.5) end
    \\    return color.rgb(a,0,0)
    \\end
    \\fn trig(x:float,y:float)->color
    \\    if x<y then
    \\        unused:=math.sin(x)
    \\        return color.rgb(0,0,0)
    \\    end
    \\    return color.rgb(0,0,0)
    \\end
    \\fn exponent(x:float,y:float)->color
    \\    n:=block
    \\        if x<y then return 2.0 end
    \\        return 3.0
    \\    end
    \\    v:=x^n
    \\    if y<0.5 then return color.rgb(v,0,0) end
    \\    return color.rgb(0,v,0)
    \\end
    \\fn merged_guarded(x:float,y:float)->color
    \\    d:=block
    \\        if x<y then return y-x end
    \\        return x-y
    \\    end
    \\    return color.rgb(d,0,0)
    \\end
    \\fn guarded_root(x:float,y:float)->color
    \\    if x<y then return color.rgb(math.sqrt(y-x),0,0) end
    \\    return color.rgb(math.sqrt(x-y),0,0)
    \\end
    \\fn disk_guarded(x:float,y:float)->color
    \\    if x*x+y*y<=0.25 then return color.rgb(0.1+(0.25-x*x-y*y),0,0) end
    \\    return color.rgb(0,0,0)
    \\end
    \\fn precomputed_guarded(x:float,y:float)->color
    \\    d:=y-x
    \\    if x<y then return color.rgb(d,0,0) end
    \\    return color.rgb(-d,0,0)
    \\end
    \\smooth:=seam
    \\step:=jump
    \\isolated:=line
    \\guarded:=safe
    \\bad:=failure
    \\joint:=coupled
    \\bent:=crease
    \\multiple:=joined
    \\wave:=trig
    \\powers:=exponent
    \\merged_safe:=merged_guarded
    \\root_safe:=guarded_root
    \\disk_safe:=disk_guarded
    \\pre_safe:=precomputed_guarded
;

fn bind(a: std.mem.Allocator, rt: *Runtime, vm: *Machine, name: []const u8) !Field {
    var ip: usize = 0;
    return Field.bind(a, rt, vm, vm.getGlobal(name).?.function, square, &ip);
}

fn check(_: void, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const f = try bind(a, rt, vm, "smooth");
    const plane: Patch = .{ .domain = full, .colors = .{ .black, .{ .g = 1 }, .white, .{ .r = 1 } } };
    var proof = try Proof.init(.{ .tolerance = 1e-12 });
    var boxes = try Field.Boxes.init(&f, &proof.remaining);
    defer boxes.deinit();
    try t.expectError(error.Subdivide, boxes.evaluate(full));
    const lower: Field.Box = .{ .{ .lo = 0, .hi = 0.5 }, .{ .lo = 0.5, .hi = 1 } };
    const upper: Field.Box = .{ lower[1], lower[0] };
    for ([_]Field.Box{ full, lower, upper, .{ .point(0.25), full[0] }, full }) |box| {
        const limit = (try proof.testBox(2, &boxes, &plane, box)) orelse return error.MissingProof;
        try t.expect(limit <= proof.tolerance);
        for (0..17) |i| for (0..17) |j| {
            const p: Field.Point = .{ std.math.lerp(box[0].lo, box[0].hi, @as(f64, @floatFromInt(i)) / 16), std.math.lerp(box[1].lo, box[1].hi, @as(f64, @floatFromInt(j)) / 16) };
            try t.expect(plane.at(p).maxDiff(try f.sample(p)) <= limit);
        };
    }
    const step = try bind(a, rt, vm, "step");
    var mixed = try Field.Boxes.init(&step, &proof.remaining);
    defer mixed.deinit();
    const middle: Patch = .{ .domain = full, .colors = @splat(.{ .r = 0.125 }) };
    proof.tolerance = 0.124;
    try t.expectEqual(null, try proof.testBox(2, &mixed, &middle, full));
    proof.tolerance = 0.126;
    const delta = (try proof.testBox(2, &mixed, &middle, full)).?;
    try t.expect(delta >= 0.125 and delta <= proof.tolerance);
    // A single corner belongs to the other branch. A cover of the
    // open interiors alone would wrongly certify the black candidate.
    try t.expectEqual(null, try proof.testBox(2, &mixed, &black, lower));
    const isolated = try bind(a, rt, vm, "isolated");
    var thin = try Field.Boxes.init(&isolated, &proof.remaining);
    defer thin.deinit();
    try t.expectEqual(null, try proof.testBox(2, &thin, &black, full));
    const guarded = try bind(a, rt, vm, "guarded");
    var safe = try Field.Boxes.init(&guarded, &proof.remaining);
    defer safe.deinit();
    try t.expectEqual(null, try proof.testBox(2, &safe, &black, full));
    const bad = try bind(a, rt, vm, "bad");
    var fail = try Field.Boxes.init(&bad, &proof.remaining);
    defer fail.deinit();
    try t.expectEqual(null, try proof.testBox(2, &fail, &black, full));
    try t.expectError(error.InvalidColor, proof.testBox(2, &fail, &black, upper));
    try t.expect(try proof.testBox(2, &fail, &black, .{ .point(0), .point(1) }) != null);
}

test "box cover compares every reachable return to the original patch and respects boundary ownership" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, check);
}

fn correlation(_: void, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const field = try bind(memory.allocator(), rt, vm, "joint");
    var proof = try Proof.init(.{ .tolerance = 1e-12 });
    var boxes = try Field.Boxes.init(&field, &proof.remaining);
    defer boxes.deinit();
    try t.expect(try proof.testBox(2, &boxes, &black, full) != null);
}

test "box cover preserves correlated arguments of a returning block" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, correlation);
}

fn checkCrease(_: void, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const field = try bind(memory.allocator(), rt, vm, "bent");
    var proof = try Proof.init(.{ .tolerance = 0.001 });
    var boxes = try Field.Boxes.init(&field, &proof.remaining);
    defer boxes.deinit();
    for ([_]f64{ 0.25, 1.0 / 200.0, 1.0 / 256.0, 1.0 / 1024.0 }) |width| {
        const low = 0.25;
        const high = low + width;
        const patch: Patch = .{ .domain = @splat(.{ .lo = low, .hi = high }), .colors = .{
            .{ .r = low }, .{ .r = low }, .{ .r = high }, .{ .r = low },
        } };
        const bound = try proof.testBox(2, &boxes, &patch, patch.domain);
        // Along the diagonal min(x,y) differs from its bilinear fit
        // by width*u*(1-u). The center witnesses the maximum width/4.
        // Guard-aware Lagrangian certificates prove width = 1/256 directly.
        if (width / 4 > proof.tolerance) {
            try t.expectEqual(null, bound);
        } else {
            try t.expect(bound.? >= width / 4 and bound.? <= proof.tolerance);
        }
    }
    const trig = try bind(memory.allocator(), rt, vm, "wave");
    var estimates = try Field.Boxes.init(&trig, &proof.remaining);
    defer estimates.deinit();
    try t.expectError(error.Uncertified, proof.testBox(2, &estimates, &black, full));
    try t.expect(try proof.testBox(2, &estimates, &black, .{ .point(1), full[1] }) != null);
    try t.expect(!proof.estimated);
    proof.allow_estimates = true;
    try t.expect(try proof.testBox(2, &estimates, &black, full) != null);
    try t.expect(proof.estimated);
}

test "box cover proves small continuous creases and propagates speculative estimates" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkCrease);
}

fn exercise(a: std.mem.Allocator, original: *const Field) !void {
    var field = original.*;
    field.source.scratch = a;
    var proof = try Proof.init(.{ .tolerance = 0.501 });
    var boxes = try Field.Boxes.init(&field, &proof.remaining);
    defer boxes.deinit();
    const bound = (try proof.testBox(2, &boxes, &black, full)) orelse return error.MissingProof;
    try t.expect(bound >= 0.5 and bound <= proof.tolerance);
    const no_blue: Field.Box = .{ .{ .lo = 0.5, .hi = 1 }, full[1] };
    proof.tolerance = 0.251;
    const red = (try proof.testBox(2, &boxes, &black, no_blue)) orelse return error.MissingProof;
    try t.expect(red >= 0.25 and red <= proof.tolerance);
    try t.expectEqual(null, try proof.testBox(2, &boxes, &black, full));
}

fn checkJoins(_: void, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const field = try bind(memory.allocator(), rt, vm, "multiple");
    try t.checkAllAllocationFailures(t.allocator, exercise, .{&field});
}

test "box cover joins scalar and short circuit arguments and releases partial allocations" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkJoins);
}

fn checkErrors(_: void, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    var proof = try Proof.init(.{ .tolerance = 1.01 });
    const field = try bind(memory.allocator(), rt, vm, "powers");
    var boxes = try Field.Boxes.init(&field, &proof.remaining);
    defer boxes.deinit();
    // Either integer exponent is supported, their interval hull is not.
    try t.expectEqual(null, try proof.testBox(2, &boxes, &black, full));
    const region: Field.Box = .{ .{ .lo = 0, .hi = 0.25 }, .{ .lo = 0.75, .hi = 1 } };
    try t.expect(try proof.testBox(2, &boxes, &black, region) != null);
    const Visitor = struct {
        pub fn include(_: @This(), _: *const Field.Channels) !void {
            return error.InvalidColor;
        }
    };
    const seam = try bind(memory.allocator(), rt, vm, "smooth");
    var query = try Field.Boxes.init(&seam, &proof.remaining);
    defer query.deinit();
    for ([_]Field.Box{ region, full }) |box| try t.expectError(error.InvalidColor, query.visit(box, Visitor{}));
}

test "box cover distinguishes coarse arithmetic from consumer failures" {
    try withVm(source, false, {}, checkErrors);
}

fn series(n: usize, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const f = try bind(memory.allocator(), rt, vm, "chain");
    const budget = 32 * n + 32;
    var proof = try Proof.init(.{ .tolerance = 1.01, .max_work = budget });
    var boxes = try Field.Boxes.init(&f, &proof.remaining);
    defer boxes.deinit();
    const limit = (try proof.testBox(2, &boxes, &black, full)) orelse return error.MissingProof;
    const consumed = budget - proof.remaining;
    try t.expect(consumed >= n and consumed <= budget);
    for ([_]Field.Point{ .{ 0, 0 }, .{ 0.5, 1 }, .{ 1, 0.5 } }) |p| {
        try t.expect(black.at(p).maxDiff(try f.sample(p)) <= limit);
    }
    proof.remaining = consumed - 1;
    try t.expectError(error.ExpressionLimit, proof.testBox(2, &boxes, &black, full));
    proof.remaining = consumed;
    try t.expectEqual(limit, (try proof.testBox(2, &boxes, &black, full)).?);
    try t.expectEqual(0, proof.remaining);
}

test "box cover consumes a linear budget on successive unresolved color diamonds" {
    for ([_]usize{ 8, 64, 512 }) |n| {
        var memory = std.heap.ArenaAllocator.init(t.allocator);
        defer memory.deinit();
        const a = memory.allocator();
        const body = try @import("../symbolic/block_parameters.zig").seriesBody(a, n, true);
        const code = try a.print("fn series(x:float,y:float)->color\n{s}end\nchain:=series\n", .{body});
        try withVm(code, false, n, series);
    }
}

fn checkGuardedValidity(_: void, rt: *Runtime, vm: *Machine) !void {
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const half: Patch = .{ .domain = full, .colors = @splat(.{ .r = 0.5 }) };
    for ([_][]const u8{ "guarded", "merged_safe", "root_safe", "pre_safe" }) |name| {
        const f = try bind(a, rt, vm, name);
        var proof = try Proof.init(.{ .tolerance = 0.501 });
        var boxes = try Field.Boxes.init(&f, &proof.remaining);
        defer boxes.deinit();
        const bound = (try proof.testBox(2, &boxes, &half, full)) orelse return error.MissingProof;
        try t.expect(bound >= 0.5 and bound <= proof.tolerance);
        proof.tolerance = 0.499;
        try t.expectEqual(null, try proof.testBox(2, &boxes, &half, full));
    }
    const disk = try bind(a, rt, vm, "disk_safe");
    var proof = try Proof.init(.{ .tolerance = 0.4 });
    var boxes = try Field.Boxes.init(&disk, &proof.remaining);
    defer boxes.deinit();
    const bound = (try proof.testBox(2, &boxes, &black, full)) orelse return error.MissingProof;
    try t.expect(bound >= 0.35 and bound <= proof.tolerance);
}

test "box cover certifies guarded validity across linear, merged, root and nonlinear guards" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkGuardedValidity);
}
