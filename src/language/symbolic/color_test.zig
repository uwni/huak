const std = @import("std");
const t = std.testing;
const compiler = @import("../compiler.zig");
const Machine = @import("../Machine.zig");
const Runtime = @import("../Runtime.zig");
const Function = @import("../color_function.zig").ColorFunction(1);
const Interval = @import("../../drawing/expr.zig").partition.Interval;
const Color = @import("../../drawing/style.zig").Color;
const conversions = @import("../runtime/conversions.zig");
const unit: Interval = .{ .low = 0, .high = 1 };

const Pieces = struct {
    parts: std.ArrayList(Function.Piece) = .empty,

    pub fn emit(self: *Pieces, piece: Function.Piece) !void {
        if (self.parts.getLastOrNull()) |prev| {
            try t.expectEqual(prev.domain.high, piece.domain.low);
            try t.expect(prev.domain.right_closed != piece.domain.left_closed);
        }
        try self.parts.append(t.allocator, piece);
    }
};

fn check(source: []const u8, comptime verify: anytype) !void {
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = compiler.compile(t.allocator, source, "colors.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var unused_library: @import("libtypst").Library = undefined;
        var runtime = try Runtime.init(t.allocator, t.allocator, &unused_library, .{});
        defer runtime.deinit();
        var machine = try Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const f = machine.getGlobal("ink").?;
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var ip: usize = 0;
        const size = runtime.colors.items.len;
        const prepared = Function.bind(arena.allocator(), &runtime, &machine, f.function, unit, &ip) catch |err| {
            if (f.function.target() == .bytecode) {
                const code = program.functions[f.function.target().bytecode].code;
                std.debug.print("color analysis at {d} {any}\n", .{ ip, code[ip] });
            }
            return err;
        };
        var pieces: Pieces = .{};
        defer pieces.parts.deinit(t.allocator);
        try prepared.visit(&pieces);
        try verify(&prepared, pieces.parts.items);
        try t.expectEqual(size, runtime.colors.items.len);
        try t.expectError(error.InvalidDomain, prepared.sample(-1));
        for (0..65) |i| {
            const x = @as(f64, @floatFromInt(i)) / 64;
            const actual = try prepared.sample(x);
            const expected = try conversions.color(&runtime, try machine.invokeFunction(f, &.{.{ .number = x }}));
            try t.expectEqual(expected, actual);
        }
    }
}

test "color function reuses the parameter binder and scalar DAG across RGBA" {
    try check(
        \\fn make(a:float,t:float;alpha:float=0.5)->color
        \\    x:=a*t
        \\    return color.rgb(1-x, x, x*x, alpha)
        \\end
        \\ink := make.with(1.0)
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(1, pieces.len);
            try t.expectEqual(.curve, pieces[0].kind);
            try t.expectEqual(Color{ .r = 0.5, .g = 0.5, .b = 0.25, .a = 0.5 }, try f.sample(0.5));
        }
    }.verify);
}

test "color function retains an isolated point independent of both limits" {
    try check(
        \\red:=color.hex("f00")
        \\fn pick(t:float)->color
        \\    if t < 0.5 then return red end
        \\    if t == 0.5 then return color.rgb(0,1,0) end
        \\    return color.rgb(0,0,1)
        \\end
        \\ink:=pick
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(3, pieces.len);
            try t.expectEqual(.point, pieces[1].kind);
            try t.expectEqual(1, pieces[0].last.r);
            try t.expectEqual(1, pieces[2].first.b);
            try t.expectEqual(1, (try f.sample(0.5)).g);
            try t.expectError(error.UnrepresentablePoint, f.linearize(t.allocator, .{}));
        }
    }.verify);
}

const steps =
    \\c := [color.rgb(0,0,0),color.rgb(1,0,0),color.rgb(0,0,1),color.rgb(1,1,1)]
    \\S := color.sample.with(gradient.source(c,levels:[0,0.25,0.25,1]))
    \\
;

test "color function locates every preimage of a hard stop in either direction" {
    try check(steps ++
        \\fn fold(t:float)->color return S((2*t-1)^2) end
        \\ink:=fold
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(3, pieces.len);
            try t.expectEqual(0.25, pieces[0].domain.high);
            try t.expectEqual(0.75, pieces[2].domain.low);
            try t.expectEqual(1, pieces[0].last.b);
            try t.expectEqual(1, pieces[1].first.r);
            try t.expectEqual(1, pieces[1].last.r);
            try t.expectEqual(1, pieces[2].first.b);
            try t.expectEqual(1, (try f.sample(0.25)).b);
            try t.expectEqual(1, (try f.sample(0.75)).b);
            try t.expectError(error.UnrepresentablePoint, f.linearize(t.allocator, .{ .allow_estimates = true }));
        }
    }.verify);
}

test "color function bound native sampling and explicit scales agree" {
    try check(steps ++ "ink:=S", struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            const direct = try Function.fromScale(.{
                .colors = &.{ .black, .{ .r = 1 }, .{ .b = 1 }, .white },
                .positions = &.{ 0, 0.25, 0.25, 1 },
            }, .rgb, unit);
            var other: Pieces = .{};
            defer other.parts.deinit(t.allocator);
            try direct.visit(&other);
            try t.expectEqual(2, pieces.len);
            try t.expectEqualDeep(other.parts.items, pieces);
            try t.expectEqual(try direct.sample(0.25), try f.sample(0.25));
        }
    }.verify);
}

test "color function chirplet frequency uses the original scale units" {
    try check(
        \\ramp := [color.hex("bc3023"),color.hex("df4565"),color.hex("9850a4"),color.hex("475bcd"),color.hex("0045ea")]
        \\S := color.sample.with(ramp, levels: [4,12,20,28,36])
        \\fn frequency(t:float)->color return S(4+32*t) end
        \\ink:=frequency
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(4, pieces.len);
            for (pieces, 0..) |p, i| {
                try t.expectEqual(.affine, p.kind);
                const x = @as(f64, @floatFromInt(i)) / 4;
                try t.expectApproxEqAbs(x, p.domain.low, 2e-16);
                try t.expectEqual(try f.sample(x), p.first);
                try t.expectEqual(try f.sample(x + 0.25), p.last);
            }
        }
    }.verify);
}

test "color function sampled literal lists, alpha and OKLab stay nonlinear" {
    try check(
        \\fn gradient_color(t:float)->color
        \\    return color.sample([color.rgb(1,0,0,0.25),color.hex("00f")],t,space:"oklab",levels:[0,1])
        \\end
        \\ink:=gradient_color
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(1, pieces.len);
            try t.expectEqual(.curve, pieces[0].kind);
            try t.expectEqual(0.625, (try f.sample(0.5)).a);
            try t.expect((try f.sample(0.5)).r != 0.5);
            const direct = try Function.fromScale(.{ .colors = &.{ .{ .r = 1, .a = 0.25 }, .{ .b = 1 } } }, .oklab, unit);
            var a = try direct.linearize(t.allocator, .{});
            defer a.deinit(t.allocator);
            var b = try f.linearize(t.allocator, .{});
            defer b.deinit(t.allocator);
            try t.expectEqualSlices(f64, a.scale.positions, b.scale.positions);
            try t.expectEqualSlices(Color, a.scale.colors, b.scale.colors);
        }
    }.verify);
}

test "color function composes mix and the selected scalar branches" {
    try check(
        \\fn interpolate(t:float)->color
        \\    c:=color.rgb(t,0,0,0.5)
        \\    return color.mix(c,color.rgb(0,t,0),math.abs(2*t-1))
        \\end
        \\ink:=interpolate
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(2, pieces.len);
            for (pieces) |p| try t.expectEqual(.curve, p.kind);
            try t.expect(try compare(f, .{}) > 2);
        }
    }.verify);
}

test "color function converts color models consistently with ordinary calls" {
    try check(
        \\fn tones(t:float)->color
        \\    if t < 0.25 then return color.hsl(120deg,t,0.5) end
        \\    if t < 0.5 then return color.hsv(90deg,t,0.5) end
        \\    if t < 0.75 then return color.oklab(t,0,0) end
        \\    return color.oklch(t,0.1,120deg)
        \\end
        \\ink:=tones
    , struct {
        fn verify(_: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(4, pieces.len);
            for (pieces) |p| try t.expectEqual(.curve, p.kind);
        }
    }.verify);
}

test "color function explicit upper endpoint retains an independent point" {
    const scale = try Function.fromScale(.{ .colors = &.{ .black, .white, .black }, .positions = &.{ 0, 1, 1 } }, .rgb, unit);
    var out: Pieces = .{};
    defer out.parts.deinit(t.allocator);
    try scale.visit(&out);
    const pieces = out.parts.items;
    try t.expectEqual(2, pieces.len);
    try t.expectEqual(Color.white, pieces[0].last);
    try t.expect(!pieces[0].domain.right_closed);
    try t.expectEqual(.point, pieces[1].kind);
    try t.expectEqual(Color.black, try scale.sample(1));
}

fn prepare(allocator: std.mem.Allocator, runtime: *Runtime, vm: *Machine, name: []const u8) !Function {
    var ip: usize = 0;
    return Function.bind(allocator, runtime, vm, vm.getGlobal(name).?.function, unit, &ip);
}

test "color function rejects gaps, invalid colors, incomplete analysis and over-budget input" {
    const input =
        \\fn missing(x:float)->color return color.rgb(0,math.sqrt(x-0.5),0) end
        \\fn invalid(x:float)->color return color.rgb(x,0,0,2) end
        \\fn unsupported(x:float)->color return color.rgb(math.tan(x),0,0) end
        \\fn many(x:float)->color return color.rgb(math.floor(x*4096)/4096,0,0) end
        \\fn dead(x:float)->color
        \\    ignored:=color.rgb(8*x*(1-x),0,0)
        \\    return color.rgb(0,0,0)
        \\end
        \\gap:=missing
        \\bad:=invalid
        \\unknown:=unsupported
        \\limit:=many
        \\discard:=dead
    ;
    var diagnostic: ?compiler.Diagnostic = null;
    var program = try compiler.compile(t.allocator, input, "fail.huak", .{ .optimize = false }, &diagnostic);
    defer program.deinit();
    var unused_library: @import("libtypst").Library = undefined;
    var runtime = try Runtime.init(t.allocator, t.allocator, &unused_library, .{});
    defer runtime.deinit();
    var vm = try Machine.init(t.allocator, &program, runtime.host(), .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.InvalidDomain, prepare(a, &runtime, &vm, "gap"));
    try t.expectError(error.InvalidColor, prepare(a, &runtime, &vm, "bad"));
    try t.expectError(error.Unsupported, prepare(a, &runtime, &vm, "unknown"));
    try t.expectError(error.ExpressionLimit, prepare(a, &runtime, &vm, "limit"));
    const discard = try prepare(a, &runtime, &vm, "discard");
    try t.expectEqual(Color.black, try discard.sample(0));
    try t.expectError(error.InvalidColor, discard.sample(0.5));
    try t.expectError(error.InvalidColor, discard.linearize(t.allocator, .{}));
}

fn exercise(a: std.mem.Allocator, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const f = try prepare(arena.allocator(), rt, vm, "ink");
    try t.expectEqual(Color{ .b = 1 }, try f.sample(0.25));
    var result = try f.linearize(a, .{});
    defer result.deinit(a);
    try t.expectEqual(Color{ .b = 1 }, result.scale.sample(.{ .value = 0.25 }, .rgb));
}

test "color function binding survives allocation failures and owns no VM handles" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const prepared = blk: {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, steps ++
            \\fn pick(x:float)->color
            \\    if x<0.125 then return color.hex("fff") end
            \\    return S(x)
            \\end
            \\ink:=pick
        , "lifetime.huak", .{}, &diagnostic);
        defer program.deinit();
        var unused_library: @import("libtypst").Library = undefined;
        var runtime = try Runtime.init(t.allocator, t.allocator, &unused_library, .{});
        defer runtime.deinit();
        var vm = try Machine.init(t.allocator, &program, runtime.host(), .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.checkAllAllocationFailures(t.allocator, exercise, .{ &runtime, &vm });
        break :blk try prepare(arena.allocator(), &runtime, &vm, "ink");
    };
    try t.expectEqual(Color.white, try prepared.sample(0));
    try t.expectEqual(Color{ .r = 0.5, .g = 0.5, .b = 1 }, try prepared.sample(0.625));
}

test "color function scaled angles and named arguments share the VM units" {
    try check(
        \\fn wheel(t:float)->color
        \\    a:=t*360deg
        \\    return color.hsl(a,1,0.5,t)
        \\end
        \\ink:=wheel
    , struct {
        fn verify(f: *const Function, pieces: []const Function.Piece) !void {
            try t.expectEqual(1, pieces.len);
            try t.expectEqual(.curve, pieces[0].kind);
            try t.expectEqual(1, (try f.sample(0.5)).g);
        }
    }.verify);
}

test "color function streams clipped uniform, constant and point domains" {
    const s = try Function.fromScale(.{ .colors = &.{ .black, .black, .white } }, .rgb, .{ .low = -1, .high = 2, .left_closed = false, .right_closed = false });
    var out: Pieces = .{};
    defer out.parts.deinit(t.allocator);
    try s.visit(&out);
    const p = out.parts.items;
    try t.expectEqual(4, p.len);
    try t.expectEqual(.constant, p[0].kind);
    try t.expectEqual(.constant, p[1].kind);
    try t.expectEqual(.affine, p[2].kind);
    try t.expectEqual(.constant, p[3].kind);
    try t.expect(!p[0].domain.left_closed and !p[3].domain.right_closed);
    try t.expectError(error.InvalidDomain, s.sample(-1));
    const point = try Function.fromScale(.{ .colors = &.{.black} }, .oklab, .{ .low = 1, .high = 1 });
    out.parts.clearRetainingCapacity();
    try point.visit(&out);
    try t.expectEqual(1, out.parts.items.len);
    try t.expectEqual(.point, out.parts.items[0].kind);
    try t.expectError(error.InvalidDomain, Function.fromScale(.{ .colors = &.{.black} }, .rgb, .{ .low = 1, .high = 1, .right_closed = false }));
}

fn compare(f: *const Function, options: Function.Options) !usize {
    var result = try f.linearize(t.allocator, options);
    defer result.deinit(t.allocator);
    try result.scale.validate();
    try t.expectEqual(options.allow_estimates, result.estimated);
    try t.expect(result.max_error <= options.tolerance);
    for (0..1025) |i| {
        const x = @as(f64, @floatFromInt(i)) / 1024;
        const expected = try f.sample(x);
        const actual = result.scale.sample(.{ .value = x }, .rgb);
        try t.expect(expected.maxDiff(actual) <= result.max_error);
    }
    return result.scale.colors.len;
}

test "color linearization tightens the polynomial proof before adding stops" {
    try check(
        \\fn ramp(x:float)->color return color.rgb(x,x*x,0,1-x*x) end
        \\ink:=ramp
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            try t.expectEqual(2, try compare(f, .{ .tolerance = 0.26, .max_depth = 0 }));
            try t.expectEqual(17, try compare(f, .{}));
            try t.expectError(error.DepthLimit, f.linearize(t.allocator, .{ .max_depth = 0 }));
            try t.expectError(error.SegmentLimit, f.linearize(t.allocator, .{ .max_segments = 3 }));
            try t.expectError(error.WorkLimit, f.linearize(t.allocator, .{ .max_work = 0 }));
        }
    }.verify);
}

test "color linearization detects oscillations hidden between quarter samples" {
    try check(
        \\fn waves(x:float)->color
        \\    v:=math.sin(12.566370614359172*x)
        \\    return color.rgb(v*v,0,0)
        \\end
        \\ink:=waves
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            try t.expectError(error.Uncertified, f.linearize(t.allocator, .{}));
            try t.expect(try compare(f, .{ .allow_estimates = true }) > 16);
        }
    }.verify);
}

test "color linearization of OKLab after a nonlinear coordinate follows the original parameter" {
    try check(
        \\fn paint(x:float)->color
        \\    return color.sample([color.rgb(1,0,0,0),color.hex("00f")],x*x,space:"oklab")
        \\end
        \\ink:=paint
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            try t.expect(try compare(f, .{}) > 2);
        }
    }.verify);
}

test "color linearization handles a singular derivative and an integer power" {
    try check(
        \\fn ramp(x:float)->color return color.rgb(math.sqrt(x),x^2,0) end
        \\ink:=ramp
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            try t.expect(try compare(f, .{}) > 2);
        }
    }.verify);
}

test "color linearization retains the one-sided colors and the value at a right-continuous cut" {
    try check(
        \\fn piece(x:float)->color
        \\    if x<0.5 then return color.rgb(x*x,0,0) end
        \\    return color.rgb(0,1-x,0)
        \\end
        \\ink:=piece
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            var fit = try f.linearize(t.allocator, .{});
            defer fit.deinit(t.allocator);
            const ends = fit.scale.sides(.{ .value = 0.5 }, .rgb);
            try t.expectEqual(Color{ .r = 0.25 }, ends[0]);
            try t.expectEqual(Color{ .g = 0.5 }, ends[1]);
            try t.expectEqual(ends[1], fit.scale.sample(.{ .value = 0.5 }, .rgb));
        }
    }.verify);
}

test "color linearization verifies direct Lab and varying RGB mixtures" {
    try check(
        \\fn tone(t:float)->color
        \\    c:=color.oklab(0.25+t/2,0.1,-0.08,0.5)
        \\    return color.mix(c,color.rgb(0,t,1),t)
        \\end
        \\ink:=tone
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            try t.expect(try compare(f, .{}) > 2);
        }
    }.verify);
}

test "color linearization tracks estimates in cylindrical and nested OKLab expressions" {
    try check(
        \\fn blend(t:float)->color
        \\    c:=color.hsv(240deg*t,0.8,0.9)
        \\    return color.mix(c,color.rgb(t,0,0),t,space:"oklab")
        \\end
        \\ink:=blend
    , struct {
        fn verify(f: *const Function, _: []const Function.Piece) !void {
            try t.expectError(error.Uncertified, f.linearize(t.allocator, .{}));
            try t.expect(try compare(f, .{ .allow_estimates = true, .tolerance = 0.01 }) > 2);
        }
    }.verify);
}
