//! The same source runs with and without constant propagation.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const l = huak.language;
const typst = @import("libtypst");
const options = @import("test_options");
const harness = @import("harness.zig");

test "block equality dispatches known structures, linear equations and symbolic relations" {
    var lib = try typst.Library.open(options.library_path);
    defer lib.deinit();
    const source =
        \\import pen_motion.*
        \\import solving.solving
        \\import solver.{unknown, value}
        \\import assertions.assert
        \\import std.expr as symbolic
        \\s := solver()
        \\x := unknown(s)
        \\u := symbolic.symbol()
        \\answer := solving s do
        \\    if [1, 2] == [1, 2] then 2*x == 6 end
        \\    assert(not (9007199254740993 == 9007199254740992.0))
        \\    assert(1cm == 10mm)
        \\    1 == 2
        \\    u == 7
        \\end
        \\assert(value(answer,x) == 3 and answer.rank == 1)
        \\fn preserve(r:relation) -> relation return r end
        \\r := moving() do
        \\    if 4 == 5 then return t == (1/0) end
        \\    return t == 9007199254740993
        \\end
        \\assert(preserve(r) == r and u == u and u != symbolic.symbol())
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&lib, source, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &lib, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
        const graph = runtime.expressionProgram();
        const relation = try graph.relation(try machine.getGlobal("r").?.handle.expressionId());
        try t.expectEqual(.equal, relation.op);
        try t.expect((try graph.scalar(relation.left)).op == .symbol);
        try t.expectEqual(@as(i64, 9007199254740993), (try graph.scalar(relation.right)).data.integer);
        try t.expectEqual(1, runtime.solvers.items[0].equations.items.len);
    }
}

test "bound expr arguments retain their inputs and independent moving blocks compose" {
    var lib = try typst.Library.open(options.library_path);
    defer lib.deinit();
    const source =
        \\import paint.*
        \\import pen_motion.*
        \\import expr
        \\fn offset(x:expr, k:float) -> expr return +x + k end
        \\u := expr.symbol()
        \\shift := offset.with(u)
        \\stretch := scaling x shift(1) y shift(2)
        \\turn := moving() do return rotation by (-(90deg*t)) end
        \\nib := pen(rgb(0,0,0), motion:(stretch followed by turn))
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&lib, source, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &lib, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        try harness.execute(&machine);
        const motion = runtime.pens.items[0].motion.?;
        try t.expectEqual(3, motion.tracks.len);
        try t.expectEqual(6, motion.keys.len);
        for (motion.keys, [_]f64{ 1, 2, 2, 3, 0, -std.math.pi / 2.0 }) |key, expected| {
            try t.expectApproxEqAbs(expected, key.value, 1e-14);
        }
    }
}

test "invalid symbolic programs fail at the responsible layer" {
    var lib = try typst.Library.open(options.library_path);
    defer lib.deinit();
    const prelude =
        \\import paint.*
        \\import pen_motion.*
        \\import expr
        \\import solver.unknown
        \\ink := rgb(0,0,0)
        \\u := expr.symbol()
        \\
    ;
    const cases = [_]struct { body: []const u8, reason: []const u8 }{
        .{ .body = "bad:=u+1mm", .reason = "DimensionMismatch" },
        .{ .body = "bad:=expr.equal(u,90deg)", .reason = "DimensionMismatch" },
        .{ .body = "bad:=expr.equal(u,unknown(solver()))", .reason = "MixedExpressionDomains" },
        .{ .body = "fn f(x:any)->any return x+u end; bad:=f(unknown(solver()))", .reason = "MixedExpressionDomains" },
        .{ .body = "p:=pen(ink,motion:scaling x (1/u) y 1)", .reason = "MotionNeedsPolynomial" },
        .{ .body = "p:=pen(ink,motion:scaling x (u%2) y 1)", .reason = "MotionNeedsPolynomial" },
        .{ .body = "p:=pen(ink,motion:scaling x (u^2) y 1)", .reason = "MotionNeedsPolynomial" },
        .{ .body = "p:=pen(ink,motion:scaling x (u/0) y 1)", .reason = "DivisionByZero" },
        .{ .body = "p:=pen(ink,motion:scaling x (u*1mm) y 1)", .reason = "DimensionMismatch" },
        .{ .body = "p:=pen(ink,motion:scaling x (u+expr.symbol()) y 1)", .reason = "MultipleSymbols" },
        .{ .body = "a:=u*u; b:=a*a; c:=b*b; p:=pen(ink,motion:scaling x (c*c) y 1)", .reason = "MotionExpressionLimit" },
        .{ .body = "p:=pen(ink,motion:[[\"scale\",[\"progress\"]]])", .reason = "TypeMismatch" },
    };
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?l.compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, l.compiler.compile(t.allocator, prelude ++ "bad:=u+unknown(solver())", "mixed.huak", .{ .source_parser = .init(&lib), .optimize = optimize }, &diagnostic));
        try t.expect(std.mem.find(u8, diagnostic.?.text(), "symbolic") != null);
        for (cases) |case| {
            const source = try std.mem.concat(t.allocator, u8, &.{ prelude, case.body });
            defer t.allocator.free(source);
            var program = try harness.compile(&lib, source, optimize);
            defer program.deinit();
            var runtime = try l.Runtime.init(t.allocator, t.allocator, &lib, .{});
            defer runtime.deinit();
            var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
            defer machine.deinit();
            try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
            if (std.mem.find(u8, machine.failure.?.text(), case.reason) == null) {
                std.debug.print("expected {s} for {s}, got {s}\n", .{ case.reason, case.body, machine.failure.?.text() });
                return error.UnexpectedDiagnostic;
            }
        }
    }
}
