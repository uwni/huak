//! Tests of list comprehensions: mapping, filtering, Cartesian/dependent clauses,
//! nesting, shadowing, TypeEnv narrowing, block isolation, defaults, and diagnostics.
const std = @import("std");
const units = @import("drawing").units;
const source = @import("../../source.zig");
const compilation = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const Diagnostic = source.Diagnostic;
const compile = compilation.compile;

fn expectCompileError(input: []const u8, expected_substring: []const u8) !void {
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "comp-error.huak", .{}, &diagnostic));
    try std.testing.expect(diagnostic != null);
    try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), expected_substring) != null);
}

test "list comprehensions cover mapping, filtering, ranges, Cartesian, dependent, and nested forms" {
    const input =
        \\squares := [i^2 for i in 1:5]
        \\xs := [-3, 0, 2, -1, 5]
        \\positive := [x for x in xs if x > 0]
        \\r := 10mm
        \\points := [
        \\    (r * (t / 90deg), r)
        \\    for t in 0deg:90deg:270deg
        \\]
        \\grid := [(x, y) for x in 1:2 for y in 1:3]
        \\triangle := [(i, j) for i in 1:3 for j in 1:i]
        \\flat := [i * j for i in 1:2 for j in 1:3]
        \\matrix := [[i * j for j in 1:3] for i in 1:2]
        \\empty := [i for i in 5:1]
        \\desc := [i for i in 5:-2:1]
        \\copied := copy([i + 1 for i in 1:3])
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "comp-core.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("comp-core compile error: {s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = machine.execute(&.{}) catch |err| {
            if (machine.failure) |f| std.debug.print("comp-core runtime error: {s}\n", .{f.text()});
            return err;
        };

        const squares = machine.getGlobal("squares").?.list;
        try std.testing.expectEqual(@as(usize, 5), squares.len());
        try std.testing.expectEqual(@as(f64, 1), squares.get(0).number);
        try std.testing.expectEqual(@as(f64, 25), squares.get(4).number);

        const positive = machine.getGlobal("positive").?.list;
        try std.testing.expectEqual(@as(usize, 2), positive.len());
        try std.testing.expectEqual(@as(i64, 2), positive.get(0).int);
        try std.testing.expectEqual(@as(i64, 5), positive.get(1).int);

        const points = machine.getGlobal("points").?.list;
        try std.testing.expectEqual(@as(usize, 4), points.len());
        try std.testing.expectApproxEqAbs(@as(f64, 0), points.get(0).vec2.x, 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 10), points.get(0).vec2.y, 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 10), points.get(1).vec2.x, 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 10), points.get(1).vec2.y, 1e-9);
        try std.testing.expect(points.get(0).vec2.dimension.eql(units.Dimension.distance));

        const grid = machine.getGlobal("grid").?.list;
        try std.testing.expectEqual(@as(usize, 6), grid.len());
        try std.testing.expectEqual(@as(f64, 1), grid.get(0).vec2.x);
        try std.testing.expectEqual(@as(f64, 3), grid.get(2).vec2.y);
        try std.testing.expectEqual(@as(f64, 2), grid.get(5).vec2.x);
        try std.testing.expectEqual(@as(f64, 3), grid.get(5).vec2.y);

        const triangle = machine.getGlobal("triangle").?.list;
        try std.testing.expectEqual(@as(usize, 6), triangle.len());
        try std.testing.expectEqual(@as(f64, 3), triangle.get(5).vec2.x);
        try std.testing.expectEqual(@as(f64, 3), triangle.get(5).vec2.y);

        const flat = machine.getGlobal("flat").?.list;
        try std.testing.expectEqual(@as(usize, 6), flat.len());
        for ([_]i64{ 1, 2, 3, 2, 4, 6 }, 0..) |expected, idx| {
            try std.testing.expectEqual(expected, flat.get(idx).int);
        }

        const matrix = machine.getGlobal("matrix").?.list;
        try std.testing.expectEqual(@as(usize, 2), matrix.len());
        const row0 = matrix.get(0).list;
        const row1 = matrix.get(1).list;
        try std.testing.expectEqual(@as(usize, 3), row0.len());
        try std.testing.expectEqual(@as(usize, 3), row1.len());
        for ([_]i64{ 1, 2, 3 }, 0..) |expected, idx| try std.testing.expectEqual(expected, row0.get(idx).int);
        for ([_]i64{ 2, 4, 6 }, 0..) |expected, idx| try std.testing.expectEqual(expected, row1.get(idx).int);

        try std.testing.expectEqual(@as(usize, 0), machine.getGlobal("empty").?.list.len());
        const desc = machine.getGlobal("desc").?.list;
        try std.testing.expectEqual(@as(usize, 3), desc.len());
        try std.testing.expectEqual(@as(i64, 5), desc.get(0).int);
        try std.testing.expectEqual(@as(i64, 1), desc.get(2).int);

        const copied = machine.getGlobal("copied").?.list;
        try std.testing.expectEqual(@as(usize, 3), copied.len());
        try std.testing.expectEqual(@as(i64, 4), copied.get(2).int);
    }
}

test "list comprehensions append nested lists without flattening and allocate fresh containers" {
    const input =
        \\row_a := [1, 2]
        \\row_b := [3, 4]
        \\rows := [row_a, row_b]
        \\kept := [r for r in rows]
        \\shared := same_ref(kept[0], row_a)
        \\buckets := [[] for i in 1:3]
        \\buckets[0] += 99
        \\distinct := not same_ref(buckets[0], buckets[1])
        \\b0_len := len(buckets[0])
        \\b1_len := len(buckets[1])
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "comp-lists.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const kept = machine.getGlobal("kept").?.list;
        try std.testing.expectEqual(@as(usize, 2), kept.len());
        try std.testing.expectEqual(@as(usize, 2), kept.get(0).list.len());
        try std.testing.expect(machine.getGlobal("shared").?.boolean);
        try std.testing.expect(machine.getGlobal("distinct").?.boolean);
        try std.testing.expectEqual(@as(i64, 1), machine.getGlobal("b0_len").?.int);
        try std.testing.expectEqual(@as(i64, 0), machine.getGlobal("b1_len").?.int);
    }
}

test "interleaved if clauses prune inner iterators and preserve left-to-right order" {
    const input =
        \\calls := []
        \\fn make_inner(n: int) -> list
        \\    calls += n
        \\    return [n * 10, n * 10 + 1]
        \\end
        \\out := [
        \\    i + j
        \\    for i in 1:4
        \\    if i % 2 == 0
        \\    for j in make_inner(i)
        \\    if j % 2 == 1
        \\]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "comp-prune.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const calls = machine.getGlobal("calls").?.list;
        try std.testing.expectEqual(@as(usize, 2), calls.len());
        try std.testing.expectEqual(@as(i64, 2), calls.get(0).int);
        try std.testing.expectEqual(@as(i64, 4), calls.get(1).int);
        const out = machine.getGlobal("out").?.list;
        try std.testing.expectEqual(@as(usize, 2), out.len());
        try std.testing.expectEqual(@as(i64, 23), out.get(0).int);
        try std.testing.expectEqual(@as(i64, 45), out.get(1).int);
    }
}

test "comprehension scoping shadows outer variables, functions, mixfix, and earlier clauses" {
    const input =
        \\fn bump(x: int) -> list
        \\    return [x, x + 1]
        \\end
        \\mixfix(bump) bump _ in unary
        \\x := [2, 3, 4]
        \\scaled := [x * 10 for x in x]
        \\outer_x_len := len(x)
        \\shadowed_clauses := [i for i in 1:3 for i in 1:i]
        \\shadowed_fn := [bump + 1 for bump in bump(5)]
        \\still_callable := len(bump 10)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "comp-scope.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("comp-scope compile error: {s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});

        const scaled = machine.getGlobal("scaled").?.list;
        try std.testing.expectEqual(@as(usize, 3), scaled.len());
        try std.testing.expectEqual(@as(i64, 20), scaled.get(0).int);
        try std.testing.expectEqual(@as(i64, 40), scaled.get(2).int);
        try std.testing.expectEqual(@as(i64, 3), machine.getGlobal("outer_x_len").?.int);

        const shadowed_clauses = machine.getGlobal("shadowed_clauses").?.list;
        try std.testing.expectEqual(@as(usize, 6), shadowed_clauses.len());
        for ([_]i64{ 1, 1, 2, 1, 2, 3 }, 0..) |expected, idx| {
            try std.testing.expectEqual(expected, shadowed_clauses.get(idx).int);
        }

        const shadowed_fn = machine.getGlobal("shadowed_fn").?.list;
        try std.testing.expectEqual(@as(usize, 2), shadowed_fn.len());
        try std.testing.expectEqual(@as(i64, 6), shadowed_fn.get(0).int);
        try std.testing.expectEqual(@as(i64, 7), shadowed_fn.get(1).int);
        try std.testing.expectEqual(@as(i64, 2), machine.getGlobal("still_callable").?.int);
    }
    // Loop variable does not leak out of comprehension.
    try expectCompileError("xs := [k for k in 1:3]\ny := k\n", "unknown name 'k'");
    // First iterable cannot see its own loop variable.
    try expectCompileError("xs := [k for k in 1:k]\n", "unknown name 'k'");
}

test "comprehension if clauses narrow optional types in element and later clauses" {
    const input =
        \\fn run(offset: length?) -> list
        \\    a := [i * 1mm + offset for i in 1:3 if offset != none]
        \\    b := [i * 1mm + offset for i in 1:2 if offset != none for j in 1:2]
        \\    fallback := offset ?? 9mm
        \\    return [len(a), len(b), fallback]
        \\end
        \\with_val := run(2mm)
        \\with_none := run(none)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "comp-narrow.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("comp-narrow compile error: {s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const with_val = machine.getGlobal("with_val").?.list;
        try std.testing.expectEqual(@as(i64, 3), with_val.get(0).int);
        try std.testing.expectEqual(@as(i64, 4), with_val.get(1).int);
        try std.testing.expectApproxEqAbs(@as(f64, 2), with_val.get(2).quantity.value, 1e-9);
        const with_none = machine.getGlobal("with_none").?.list;
        try std.testing.expectEqual(@as(i64, 0), with_none.get(0).int);
        try std.testing.expectEqual(@as(i64, 0), with_none.get(1).int);
        try std.testing.expectApproxEqAbs(@as(f64, 9), with_none.get(2).quantity.value, 1e-9);
    }
    // Narrowing from `if` inside comprehension does not leak out.
    try expectCompileError(
        \\fn bad(offset: length?) -> length
        \\    xs := [i * 1mm + offset for i in 1:3 if offset != none]
        \\    return offset
        \\end
    , "expected length, found length?");
    // Reassigning an outer narrowed optional inside a block invalidates loop narrowing.
    try expectCompileError(
        \\fn bad_mut() -> list
        \\    x: int? := 5
        \\    if x != none then
        \\        return [block v := x + i; x = none; return v end for i in 1:3]
        \\    end
        \\    return []
        \\end
    , "does not accept int? and int");
}

test "comprehensions support block bodies, isolate break and continue, and work in defaults" {
    const input =
        \\fn make_default(i: int = 0; xs: list = [i * 2 for i in 1:3]) -> list
        \\    return xs
        \\end
        \\struct Grid
        \\    cells: list = [[r + c for c in 1:2] for r in 1:2]
        \\end
        \\with_blocks := [
        \\    block
        \\        total := 0
        \\        for k in 1:i do
        \\            if k == 3 then break end
        \\            total = total + k
        \\        end
        \\        return total
        \\    end
        \\    for i in 1:4
        \\]
        \\d1 := make_default()
        \\d2 := make_default()
        \\d1 += 99
        \\defaults_isolated := not same_ref(d1, d2) and len(d2) == 3
        \\g := Grid()
        \\g_val := g.cells[1][1]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "comp-blocks.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("comp-blocks compile error: {s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const with_blocks = machine.getGlobal("with_blocks").?.list;
        try std.testing.expectEqual(@as(usize, 4), with_blocks.len());
        for ([_]i64{ 1, 3, 3, 3 }, 0..) |expected, idx| {
            try std.testing.expectEqual(expected, with_blocks.get(idx).int);
        }
        try std.testing.expect(machine.getGlobal("defaults_isolated").?.boolean);
        try std.testing.expectEqual(@as(i64, 4), machine.getGlobal("g_val").?.int);
    }

    // `break`/`continue` cannot target the comprehension or escape to an outer loop.
    try expectCompileError(
        \\for outer in 1:3 do
        \\    xs := [block break end for i in 1:3]
        \\end
    , "break is not allowed inside a list comprehension");
    try expectCompileError(
        \\for outer in 1:3 do
        \\    xs := [block continue end for i in 1:3]
        \\end
    , "continue is not allowed inside a list comprehension");
    try expectCompileError(
        \\xs := [block break end for i in 1:3]
    , "break is not allowed inside a list comprehension");
}

test "comprehension element blocks can reassign loop variables and use omitted-clause mixfix" {
    const input =
        \\fn scale_add(x: int, factor: int = 10) -> int
        \\    return x * factor
        \\end
        \\mixfix(scale_add) scaled _ by _ in unary
        \\
        \\fn make_list(n: int, extra: int = 0) -> list
        \\    return [n, n + extra]
        \\end
        \\mixfix(make_list) pair _ plus _ in unary
        \\
        \\// Reassigning the loop variable inside an element block does not corrupt iteration state.
        \\mutated := [block i = i * 10; return i + 1 end for i in 1:3]
        \\// Multi-clause mixfix with omitted optional trailing clause before `for` and `if`.
        \\with_omitted_for := [scaled i for i in 1:3]
        \\with_omitted_if := [x for x in pair 4 if x > 0]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "comp-regressions.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("comp-regressions compile error: {s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});

        const mutated = machine.getGlobal("mutated").?.list;
        try std.testing.expectEqual(@as(usize, 3), mutated.len());
        try std.testing.expectEqual(@as(i64, 11), mutated.get(0).int);
        try std.testing.expectEqual(@as(i64, 21), mutated.get(1).int);
        try std.testing.expectEqual(@as(i64, 31), mutated.get(2).int);

        const with_omitted_for = machine.getGlobal("with_omitted_for").?.list;
        try std.testing.expectEqual(@as(usize, 3), with_omitted_for.len());
        try std.testing.expectEqual(@as(i64, 10), with_omitted_for.get(0).int);
        try std.testing.expectEqual(@as(i64, 30), with_omitted_for.get(2).int);

        const with_omitted_if = machine.getGlobal("with_omitted_if").?.list;
        try std.testing.expectEqual(@as(usize, 2), with_omitted_if.len());
        try std.testing.expectEqual(@as(i64, 4), with_omitted_if.get(0).int);
        try std.testing.expectEqual(@as(i64, 4), with_omitted_if.get(1).int);
    }
}

test "comprehension syntax, type, and runtime errors are clearly diagnosed" {
    try expectCompileError("xs := [1, 2 for i in 1:3]\n", "cannot mix comma-separated list elements");
    try expectCompileError("xs := [i for i in 1:3,]\n", "trailing commas and comma-separated clauses are not allowed");
    try expectCompileError("xs := [i for i in 1:3, j in 1:2]\n", "trailing commas and comma-separated clauses are not allowed");
    try expectCompileError("xs := [for i in 1:3]\n", "expected an expression");
    try expectCompileError("xs := [i if i > 0]\n", "expected ']'");
    try expectCompileError("xs := [i for i in \"abc\"]\n", "for requires a list or numeric range");
    try expectCompileError("xs := [i for i in 1:3 if i]\n", "expected bool");

    // Zero step fails at runtime just like `for`.
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, "xs := [i for i in 1:0:5]\n", "comp-zero-step.huak", .{}, &diagnostic);
    defer program.deinit();
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();
    try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
    try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "step") != null);
}
