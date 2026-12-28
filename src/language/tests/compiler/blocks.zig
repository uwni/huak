//! Tests of block values, expanded blocks, drawing targets, lowered control flow and conditional declarations.
const std = @import("std");
const source = @import("../../source.zig");
const bc = @import("../../bytecode.zig");
const Type = bc.Type;
const Value = bc.Value;
const Diagnostic = source.Diagnostic;
const compilation = @import("../../compiler.zig");
const compile = compilation.compile;

test "block values keep lexical bindings and evaluate to their tail expression" {
    const input =
        \\a := 2
        \\value := block
        \\    a := 1
        \\    b := block; 2; end
        \\    a + b
        \\end
        \\fn compute() -> int
        \\    x := 10 + block
        \\        found := 0
        \\        for i in 1:4 do
        \\            if i == 2 then; found = i; break; end
        \\        end
        \\        found
        \\    end
        \\    return x + 1
        \\end
        \\result := compute()
        \\sum := 0
        \\for i in 1:4 do
        \\    x := block
        \\        if i == 2 then; continue; end
        \\        if i == 4 then; break; end
        \\        i
        \\    end
        \\    sum = sum + x
        \\end
        \\empty := block; x := 1; end
        \\shadow := block
        \\    a := block; a+1; end
        \\    a
        \\end
        \\fn combine(a:int, b:int) -> int; a+b; end
        \\mixfix(combine) combine _ with _ in unary
        \\continued := block
        \\    a := combine 10
        \\        with a
        \\    a
        \\end
        \\for i in 1:2 do
        \\    a := a+1
        \\    sum = sum+a
        \\end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "block-values.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        inline for (.{ "a", "value", "result", "sum", "shadow", "continued" }, .{ 2, 3, 13, 10, 3, 12 }) |name, expected|
            try std.testing.expectEqual(@as(i64, expected), machine.getGlobal(name).?.int);
        try std.testing.expectEqual(Value.unit, machine.getGlobal("empty").?);
        try std.testing.expect(machine.getGlobal("b") == null);
    }
}

test "expanded blocks bind arguments once and expose local commands without captures" {
    const input =
        \\fn put(target:dict, value:int)
        \\    target["sum"] = target["sum"] + value
        \\end
        \\fn next(target:dict) -> dict
        \\    target["calls"] = target["calls"] + 1
        \\    return target
        \\end
        \\expand_block accumulate(target:dict)
        \\    place := put.with(target)
        \\    mixfix(place) place _ in unary
        \\    ...
        \\    target["finished"] = target["finished"] + 1
        \\    target["sum"]
        \\end
        \\state := {"sum":0,"calls":0,"finished":0}
        \\first := accumulate next(state) do
        \\    place 3
        \\    place(4)
        \\end
        \\fn early_exit(s:dict) -> int
        \\    accumulate(s) do
        \\        place 2
        \\        return 99
        \\    end
        \\    return 0
        \\end
        \\second := early_exit(state)
        \\third := accumulate state do; end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "expanded.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |detail| std.debug.print("{s} at {d}\n", .{ detail.text(), detail.span.start });
            return err;
        };
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = machine.execute(&.{}) catch |err| {
            if (machine.failure) |failure| std.debug.print("{s}\n", .{failure.diagnostic.text()});
            return err;
        };
        inline for (.{ "first", "second", "third" }, .{ 7, 99, 9 }) |name, expected|
            try std.testing.expectEqual(@as(i64, expected), machine.getGlobal(name).?.int);
        const state = machine.getGlobal("state").?.dict;
        try std.testing.expectEqual(@as(i64, 1), state.entries.get("calls").?.int);
        try std.testing.expectEqual(@as(i64, 2), state.entries.get("finished").?.int);
    }
    for ([_][]const u8{
        "expand_block invalid(); end",
        "expand_block invalid(); ...; ...; end",
        "expand_block invalid(); ...; block ... end; end",
        "expand_block scope(); import math.abs; ...; end; scope do abs:=1 end",
    }) |invalid| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, invalid, "invalid-block.huak", .{}, &diagnostic));
    }
}

test "dynamic drawing picture targets retain typed runtime validation" {
    var diagnostic: ?Diagnostic = null;
    var valid = try compile(std.testing.allocator, "expand_block drawing(target:picture); ...; target; end\npictures:=[picture(640, 480)]\ndrawing pictures[0] do end", "dynamic-picture.huak", .{}, &diagnostic);
    defer valid.deinit();
    try std.testing.expectEqual(Type.picture, valid.functions[valid.entry].local_types[0]);
    var invalid = try compile(std.testing.allocator, "expand_block drawing(target:picture); ...; target; end\ndrawing [3][0] do end", "invalid-dynamic-picture.huak", .{}, &diagnostic);
    defer invalid.deinit();
    var machine = try @import("../../Machine.zig").init(std.testing.allocator, &invalid, .{}, .{});
    defer machine.deinit();
    try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
    try std.testing.expectEqualStrings("expected picture, received int", machine.failure.?.text());
}

test "lowered loops and short circuit contain bounded explicit jumps" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator,
        \\n:=0
        \\for i in 1:2:7 do
        \\  if i==3 then; continue; end
        \\  n=n+i
        \\  if n>8 then; break; end
        \\end
        \\while n<20 do
        \\  n=n+1
        \\end
        \\a := false and (1/0 > 0)
        \\b := true or (1/0 > 0)
    , "loops.huak", .{}, &diagnostic);
    defer program.deinit();
    var range_tests: usize = 0;
    var range_advances: usize = 0;
    for (program.functions[0].code) |instruction| {
        if (instruction.op.info().flow.hasTarget()) try std.testing.expect(instruction.a < program.functions[0].code.len);
        if (instruction.op == .iterate_test) range_tests += 1;
        if (instruction.op == .iterate_advance) range_advances += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), range_tests);
    try std.testing.expectEqual(@as(usize, 1), range_advances);
}

test "declarations cannot hide in conditional scopes and annotations remain stable" {
    const cases = [_][]const u8{
        "if true then; param n:int=1; end\n",
        "if true then; fn f(); end; end\n",
        "x:int:=1\nx=1.5\n",
        "for i in 1:0.5:2 do; end\ni=true\n",
        "fn f(x:int)->int;return x;end\ny:=f(false)\n",
        "p:=(1,2)\nx:=p.width\n",
    };
    for (cases) |input| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "types.huak", .{}, &diagnostic));
        try std.testing.expect(diagnostic != null);
    }
}

test "if expressions support value position, elseif, Type.join, narrowing, and diverging branches" {
    const input =
        \\fn abs_val(x:int) -> int
        \\    if x < 0 then -x else x end
        \\end
        \\fn classify(x:int) -> string
        \\    if x < 0 then "neg"
        \\    elseif x == 0 then "zero"
        \\    else "pos"
        \\    end
        \\end
        \\fn add_one(v:int) -> int; v + 1; end
        \\fn unwrap_or(x:length?, fallback:length) -> length
        \\    if x != none then x + 1pt else fallback end
        \\end
        \\fn unwrap_else(x:length?, fallback:length) -> length
        \\    if x == none then fallback else x + 2pt end
        \\end
        \\fn diverge_then(flag:bool) -> int
        \\    v:int := if flag then return 100 else 5 end
        \\    v + 1
        \\end
        \\fn diverge_block_branch(flag:bool) -> int
        \\    v:int := if flag then
        \\        block
        \\            return 200
        \\        end
        \\    else
        \\        7
        \\    end
        \\    v + 2
        \\end
        \\fn diverge_all(flag:bool) -> int
        \\    1 + (if flag then return 10 else return 20 end)
        \\end
        \\fn diverge_nested_expr(flag:bool) -> int
        \\    add_one(if flag then return 30 else 4 end)
        \\end
        \\fn narrow_surviving(x:int?, flag:bool) -> int
        \\    _ := if flag then
        \\        if x == none then return -1 end
        \\        x
        \\    else
        \\        if x == none then return -2 end
        \\        x + 1
        \\    end
        \\    x + 10
        \\end
        \\fn with_default(x:int = if true then a := 3; a + 4 else 0 end) -> int
        \\    x
        \\end
        \\struct Box
        \\    v:int = if false then 1 else k := 9; k * 2 end
        \\end
        \\fn prefix_fn(x:int) -> int; x * 3; end
        \\mixfix(prefix_fn) tri _ in unary
        \\a := abs_val(-7)
        \\b := classify(0)
        \\c := add_one(if a > 5 then
        \\    k := 10
        \\    k + 2
        \\else
        \\    0
        \\end)
        \\d := (if true then 1 else 2.5 end) + 0.5
        \\opt_join:int? := if false then 1 else none end
        \\opt_val := opt_join ?? 42
        \\e := unwrap_or(3pt, 9pt)
        \\f_val := unwrap_else(none, 4pt)
        \\g1 := diverge_then(true)
        \\g2 := diverge_then(false)
        \\h1 := diverge_block_branch(true)
        \\h2 := diverge_block_branch(false)
        \\i1 := diverge_all(true)
        \\i2 := diverge_all(false)
        \\j1 := diverge_nested_expr(true)
        \\j2 := diverge_nested_expr(false)
        \\k1 := narrow_surviving(5, true)
        \\k2 := narrow_surviving(none, false)
        \\l_val := with_default()
        \\m_val := Box().v
        \\n_val := tri if true then 4 else 5 end
        \\comp1 := [if x > 0 then x else -x end for x in [-2, 0, 3]]
        \\comp2 := [x for x in [-2, -1, 1, 2] if if a > 0 then x > 0 else x < 0 end]
        \\// Statement-position if without else and mismatched branch types stay valid.
        \\stmt_if := block
        \\    if true then 1 end
        \\end
        \\if true then 1 else "ok" end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "if-expr.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |detail| std.debug.print("{s}\n", .{detail.text()});
            return err;
        };
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        inline for (
            .{ "a", "c", "opt_val", "g1", "g2", "h1", "h2", "i1", "i2", "j1", "j2", "k1", "k2", "l_val", "m_val", "n_val" },
            .{ 7, 13, 42, 100, 6, 200, 9, 10, 20, 30, 5, 15, -2, 7, 18, 12 },
        ) |name, expected| {
            try std.testing.expectEqual(@as(i64, expected), machine.getGlobal(name).?.int);
        }
        try std.testing.expectEqualStrings("zero", machine.getGlobal("b").?.string);
        try std.testing.expectEqual(@as(f64, 1.5), machine.getGlobal("d").?.number);
        try std.testing.expectEqual(Value.unit, machine.getGlobal("stmt_if").?);
        const comp1 = machine.getGlobal("comp1").?.list;
        try std.testing.expectEqual(@as(usize, 3), comp1.len());
        try std.testing.expectEqual(@as(i64, 2), comp1.get(0).int);
        try std.testing.expectEqual(@as(i64, 3), comp1.get(2).int);
        const comp2 = machine.getGlobal("comp2").?.list;
        try std.testing.expectEqual(@as(usize, 2), comp2.len());
        try std.testing.expectEqual(@as(i64, 1), comp2.get(0).int);
        try std.testing.expectEqual(@as(i64, 2), comp2.get(1).int);
    }
}

test "unified return, tail-expression fn, expand_block, and task effects work together" {
    const input =
        \\expand_block pass_through(scale:int) -> int
        \\    factor := scale
        \\    ...
        \\end
        \\expand_block post_tail(seed:int) -> int
        \\    acc := seed
        \\    ...
        \\    acc * 2
        \\end
        \\fn return_from_block(flag:bool) -> int
        \\    v := 100 + block
        \\        if flag then return 42 end
        \\        5
        \\    end
        \\    v
        \\end
        \\fn return_from_comp(xs:list) -> int
        \\    ys := [if x < 0 then return x else x * 2 end for x in xs]
        \\    len(ys)
        \\end
        \\fn return_from_expand(flag:bool, log:list) -> int
        \\    post_tail(3) do
        \\        log += 1
        \\        if flag then return 77 end
        \\        acc = acc + 4
        \\    end
        \\end
        \\fn void_trailing(xs:list)
        \\    xs += 1
        \\    len(xs)
        \\end
        \\fn explicit_void_trailing(xs:list) -> void
        \\    xs += 2
        \\    len(xs)
        \\end
        \\p1 := pass_through(3) do factor + 7 end
        \\p2 := post_tail(5) do acc = acc + 1 end
        \\r1 := return_from_block(true)
        \\r2 := return_from_block(false)
        \\c1 := return_from_comp([1, -9, 3])
        \\c2 := return_from_comp([1, 2, 3])
        \\log := []
        \\e1 := return_from_expand(true, log)
        \\e2 := return_from_expand(false, log)
        \\void_trailing(log)
        \\explicit_void_trailing(log)
        \\log_len := len(log)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "unified-return.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |detail| std.debug.print("{s}\n", .{detail.text()});
            return err;
        };
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        inline for (
            .{ "p1", "p2", "r1", "r2", "c1", "c2", "e1", "e2", "log_len" },
            .{ 10, 12, 42, 105, -9, 3, 77, 14, 4 },
        ) |name, expected| {
            try std.testing.expectEqual(@as(i64, expected), machine.getGlobal(name).?.int);
        }
    }
    // Verify worker effect analysis accepts tail-expression and expression-return picture builders.
    const effects_input =
        \\fn make_pic(flag:bool) -> picture
        \\    p := picture(20, 20)
        \\    w := if flag then return p else 10 end
        \\    object.append(p, object.draw((0, 0)--(w, 0)))
        \\    p
        \\end
        \\pic_a := make_pic(true)
        \\pic_b := make_pic(false)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, effects_input, "effects-expr.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try std.testing.expectEqual(@as(usize, 1), program.task_regions.len);
        try std.testing.expectEqual(@as(usize, 2), program.task_regions[0].tasks.len);
    }
}

test "expression blocks and unified return reject invalid forms with clear diagnostics" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "x := if true then 1 end\n", .expected = "if expression requires an else branch" },
        .{ .input = "x := (if true then 1 end)\n", .expected = "if expression requires an else branch" },
        .{ .input = "x := block return 1 end\n", .expected = "return is only valid inside a function" },
        .{ .input = "expand_block wrap(); ...; end; wrap() do return 1 end\n", .expected = "return is only valid inside a function" },
        .{ .input = "struct S; x:int = block return 1 end; end\n", .expected = "return is only valid inside a function" },
        .{ .input = "fn f(x:int = block return 1 end) -> int; x; end\n", .expected = "return is only valid inside a function" },
        .{ .input = "expand_block bad(x:int); ...; return x; end\n", .expected = "return is not allowed in an expand_block definition" },
        .{ .input = "expand_block bad(x:int); if true then return x end; ...; end\n", .expected = "return is not allowed in an expand_block definition" },
        .{ .input = "expand_block typed() -> int; ...; \"str\"; end; x := typed() do end\n", .expected = "expected int, found string" },
        .{ .input = "expand_block typed() -> int; ...; end; x := typed() do \"str\" end\n", .expected = "expected int, found string" },
        .{ .input = "fn f() -> any; x := 1; end\n", .expected = "may finish without returning any" },
        .{ .input = "fn f() -> any; if true then 1 end; end\n", .expected = "may finish without returning any" },
        .{ .input = "fn f() -> any; for i in 1:2 do i end; end\n", .expected = "may finish without returning any" },
        .{ .input = "fn f() -> int; x := 1; end\n", .expected = "may finish without returning int" },
        .{ .input = "fn f() -> int; \"str\"; end\n", .expected = "expected int, found string" },
        .{ .input = "fn f() -> int; block x := 1 end; end\n", .expected = "expected int, found unit" },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.input, "expr-blocks-bad.huak", .{}, &diagnostic));
        try std.testing.expect(diagnostic != null);
        if (std.mem.find(u8, diagnostic.?.text(), case.expected) == null) {
            std.debug.print("Source:\n{s}\nExpected '{s}', got: {s}\n", .{ case.input, case.expected, diagnostic.?.text() });
            return error.TestExpectedEqual;
        }
    }
}

test "an expansion checks its arguments after resolving the types needed by its stores" {
    const head = "expand_block wrap(a:type(y)); ...; 0; end; z:=block ";
    const tail = "; 1 end; y:type(z):=2; answer:int:=y";
    const valid = [_][]const u8{
        head ++ "t:=wrap(1) do 1 end" ++ tail,
        head ++ "if false then wrap(1) do 1 end end" ++ tail,
        "param p:type(y)=2; expand_block use(a:type(k)); ...; x=a; end; x:int? :=none; use(1) do end; y:type(x):=2; k:type(1):=1",
    };
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        const options: compilation.CompileOptions = .{ .optimize = optimize };
        for (valid) |input| {
            errdefer if (diagnostic) |d| std.debug.print("{s} in {s}\n", .{ d.text(), input });
            var program = try compile(std.testing.allocator, input, "expansion.huak", options, &diagnostic);
            defer program.deinit();
            try std.testing.expectEqual(Type.int, @import("testing.zig").testGlobalType(&program, "y"));
        }
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, head ++ "wrap(\"x\") do 1 end" ++ tail, "expansion.huak", options, &diagnostic));
        try std.testing.expectEqualStrings("expected int, found string", diagnostic.?.text());
    }
}
