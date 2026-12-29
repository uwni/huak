//! Tests of optional types `T?`, `none`, `??` coalescing, and control-flow narrowing.
const std = @import("std");
const units = @import("drawing").units;
const source = @import("../../source.zig");
const compilation = @import("../../compiler.zig");
const effects = @import("../../tasks/effects.zig");
const Machine = @import("../../Machine.zig");
const Diagnostic = source.Diagnostic;
const compile = compilation.compile;

test "optional types, none defaults, equality, coercion and struct fields" {
    const input =
        \\struct Config
        \\    radius: length? = none
        \\    tag: string?
        \\    scale: number? = none
        \\end
        \\fn unwrap_or(x: length?, fallback: length = 5pt) -> length
        \\    return x ?? fallback
        \\end
        \\fn make_maybe(flag: bool) -> Config?
        \\    if flag then return Config(radius: 4pt, tag: "ok", scale: 3) end
        \\    return none
        \\end
        \\a := unwrap_or(none)
        \\b := unwrap_or(12pt)
        \\c1 := make_maybe(false)
        \\c2 := make_maybe(true)
        \\eq_none := c1 == none
        \\neq_none := c2 != none
        \\eq_both := none == none
        \\neq_val := none != 0
        \\cfg_default := Config(tag: none)
        \\cfg_set := Config(radius: 0, tag: "hi", scale: 2)
        \\r_default := cfg_default.radius ?? 9pt
        \\r_set := cfg_set.radius ?? 9pt
        \\s_set := cfg_set.scale ?? 0.5
        \\copied := copy(cfg_default).radius == none
        \\x: length? := 10pt
        \\x = none
        \\x_after := x ?? 3pt
        \\from_block := block
        \\    if eq_none then 7pt else none end
        \\end
        \\block_val := from_block ?? 1pt
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = compile(std.testing.allocator, input, "optional-core.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (diagnostic) |d| std.debug.print("optional-core compile error: {s}\n", .{d.text()});
            return err;
        };
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = machine.execute(&.{}) catch |err| {
            if (machine.failure) |f| std.debug.print("optional-core runtime error: {s}\n", .{f.text()});
            return err;
        };
        try std.testing.expectApproxEqAbs(@as(f64, 5), try units.toPoints(machine.getGlobal("a").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 12), try units.toPoints(machine.getGlobal("b").?.quantity), 1e-9);
        try std.testing.expect(machine.getGlobal("eq_none").?.boolean);
        try std.testing.expect(machine.getGlobal("neq_none").?.boolean);
        try std.testing.expect(machine.getGlobal("eq_both").?.boolean);
        try std.testing.expect(machine.getGlobal("neq_val").?.boolean);
        try std.testing.expectApproxEqAbs(@as(f64, 9), try units.toPoints(machine.getGlobal("r_default").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0), try units.toPoints(machine.getGlobal("r_set").?.quantity), 1e-9);
        try std.testing.expectEqual(@as(f64, 2.0), machine.getGlobal("s_set").?.number);
        try std.testing.expect(machine.getGlobal("copied").?.boolean);
        try std.testing.expectApproxEqAbs(@as(f64, 3), try units.toPoints(machine.getGlobal("x_after").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 7), try units.toPoints(machine.getGlobal("block_val").?.quantity), 1e-9);
    }
}

test "coalesce short-circuits right operand, associates right, and has proper precedence" {
    const input =
        \\hits := []
        \\fn bump(v: int) -> int
        \\    hits += v
        \\    return v
        \\end
        \\a: int? := 10
        \\b: int? := none
        \\c: int? := 20
        \\v1 := a ?? bump(1)
        \\v2 := b ?? bump(2)
        \\v3 := b ?? c ?? bump(3)
        \\v4 := b ?? b ?? bump(4)
        \\v5 := b ?? 2 + 3 * 4
        \\cmp1 := a ?? 0 > 5
        \\cmp2 := b ?? 0 == 0
        \\logic := b == none or a ?? 0 > 100
        \\f1 := a ?? 1.5
        \\f2 := b ?? 1.5
        \\opt_chain: int? := b ?? c
        \\opt_val := opt_chain ?? 99
        \\hit_count := len(hits)
        \\hit0 := hits[0]
        \\hit1 := hits[1]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "optional-coalesce.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(i64, 10), machine.getGlobal("v1").?.int);
        try std.testing.expectEqual(@as(i64, 2), machine.getGlobal("v2").?.int);
        try std.testing.expectEqual(@as(i64, 20), machine.getGlobal("v3").?.int);
        try std.testing.expectEqual(@as(i64, 4), machine.getGlobal("v4").?.int);
        try std.testing.expectEqual(@as(i64, 14), machine.getGlobal("v5").?.int);
        try std.testing.expect(machine.getGlobal("cmp1").?.boolean);
        try std.testing.expect(machine.getGlobal("cmp2").?.boolean);
        try std.testing.expect(machine.getGlobal("logic").?.boolean);
        try std.testing.expectEqual(@as(f64, 10.0), machine.getGlobal("f1").?.number);
        try std.testing.expectEqual(@as(f64, 1.5), machine.getGlobal("f2").?.number);
        try std.testing.expectEqual(@as(i64, 20), machine.getGlobal("opt_val").?.int);
        // Only bump(2) and bump(4) executed; bump(1) and bump(3) were skipped.
        try std.testing.expectEqual(@as(i64, 2), machine.getGlobal("hit_count").?.int);
        try std.testing.expectEqual(@as(i64, 2), machine.getGlobal("hit0").?.int);
        try std.testing.expectEqual(@as(i64, 4), machine.getGlobal("hit1").?.int);
    }
}

test "control-flow narrowing works across if, else, elseif, guards, logical ops, structs and while" {
    const input =
        \\struct Box
        \\    size: length
        \\end
        \\fn side_effect() -> int; return 1; end
        \\fn from_if(x: length?) -> length
        \\    if x != none then
        \\        _ := side_effect()
        \\        return x + 1pt
        \\    else
        \\        return 0pt
        \\    end
        \\end
        \\fn from_else(x: length?) -> length
        \\    if x == none then return 0pt else return x + 2pt end
        \\end
        \\fn from_guard(x: Box?) -> length
        \\    if none == x then return 0pt end
        \\    return x.size + 3pt
        \\end
        \\fn from_assign(x: length?) -> length
        \\    if x == none then x = 4pt end
        \\    return x + 1pt
        \\end
        \\fn from_elseif(x: length?) -> int
        \\    if x == none then return 0
        \\    elseif x > 10pt then return 2
        \\    else return 1
        \\    end
        \\end
        \\fn from_logical(x: length?, y: length?) -> bool
        \\    a := x != none and x > 0pt
        \\    b := y == none or y > 0pt
        \\    return a and b
        \\end
        \\fn from_not(x: length?) -> length
        \\    if not (x == none) then return x + 5pt end
        \\    return 0pt
        \\end
        \\fn from_while(start: int?) -> int
        \\    cur: int? := start
        \\    total := 0
        \\    while cur != none do
        \\        total = total + cur
        \\        if cur > 1 then cur = cur - 1 else cur = none end
        \\    end
        \\    return total
        \\end
        \\fn double_it(v: int) -> int; return v * 2; end
        \\fn from_fn(f: function?, x: int) -> int
        \\    if f != none then return f(x) end
        \\    return x
        \\end
        \\fn from_copy(b: Box?) -> length
        \\    if b != none then return copy(b).size end
        \\    return 0pt
        \\end
        \\fn from_copy_coalesce(b: Box?) -> length
        \\    return copy(b ?? Box(size: 2pt)).size
        \\end
        \\fn mixed_block(flag: bool) -> any
        \\    block
        \\        if flag then none else end
        \\    end
        \\end
        \\g: length? := 8pt
        \\g_res := 0pt
        \\if g != none then g_res = g + 2pt end
        \\r1 := from_if(10pt)
        \\r2 := from_if(none)
        \\r3 := from_else(10pt)
        \\r4 := from_guard(Box(size: 6pt))
        \\r5 := from_guard(none)
        \\r6 := from_assign(none)
        \\r7 := from_assign(10pt)
        \\r8 := from_elseif(none) * 100 + from_elseif(5pt) * 10 + from_elseif(20pt)
        \\r9 := from_logical(5pt, none)
        \\r10 := from_logical(none, -1pt)
        \\r11 := from_not(3pt)
        \\r12 := from_while(4)
        \\r13 := from_fn(double_it, 7)
        \\r14 := from_copy(Box(size: 4pt))
        \\r14b := from_copy_coalesce(none)
        \\r14c := from_copy_coalesce(Box(size: 9pt))
        \\r15 := mixed_block(true) == none
        \\r16 := mixed_block(false) != none
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "optional-narrowing.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectApproxEqAbs(@as(f64, 10), try units.toPoints(machine.getGlobal("g_res").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 11), try units.toPoints(machine.getGlobal("r1").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0), try units.toPoints(machine.getGlobal("r2").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 12), try units.toPoints(machine.getGlobal("r3").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 9), try units.toPoints(machine.getGlobal("r4").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 0), try units.toPoints(machine.getGlobal("r5").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 5), try units.toPoints(machine.getGlobal("r6").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 11), try units.toPoints(machine.getGlobal("r7").?.quantity), 1e-9);
        try std.testing.expectEqual(@as(i64, 12), machine.getGlobal("r8").?.int);
        try std.testing.expect(machine.getGlobal("r9").?.boolean);
        try std.testing.expect(!machine.getGlobal("r10").?.boolean);
        try std.testing.expectApproxEqAbs(@as(f64, 8), try units.toPoints(machine.getGlobal("r11").?.quantity), 1e-9);
        try std.testing.expectEqual(@as(i64, 10), machine.getGlobal("r12").?.int);
        try std.testing.expectEqual(@as(i64, 14), machine.getGlobal("r13").?.int);
        try std.testing.expectApproxEqAbs(@as(f64, 4), try units.toPoints(machine.getGlobal("r14").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 2), try units.toPoints(machine.getGlobal("r14b").?.quantity), 1e-9);
        try std.testing.expectApproxEqAbs(@as(f64, 9), try units.toPoints(machine.getGlobal("r14c").?.quantity), 1e-9);
        try std.testing.expect(machine.getGlobal("r15").?.boolean);
        try std.testing.expect(machine.getGlobal("r16").?.boolean);
    }
}

test "optional types reject invalid annotations, unnarrowed uses, unsound mutations and bad coalescing" {
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "x: int?? := none\n", .expected = "nested optional type is not allowed" },
        .{ .source = "x: int? ? := none\n", .expected = "nested optional type is not allowed" },
        .{ .source = "x: any? := none\n", .expected = "type 'any' cannot be optional" },
        .{ .source = "x: void? := none\n", .expected = "type 'void' cannot be optional" },
        .{ .source = "x: unit? := none\n", .expected = "type 'unit' cannot be optional" },
        .{ .source = "x: none? := none\n", .expected = "type 'none' cannot be optional" },
        .{ .source = "x: none := none\n", .expected = "'none' is a value, not a type" },
        .{ .source = "x: int := none\n", .expected = "expected int, found none" },
        .{ .source = "x: int? := 1; y: int := x\n", .expected = "expected int, found int?" },
        .{ .source = "x: length? := 1pt; y := x + 1pt\n", .expected = "does not accept length? and length" },
        .{ .source = "struct S; a: int; end\ns: S? := none; y := s.a\n", .expected = "S? has no member 'a'" },
        .{ .source = "struct S; a: int?; end\ns := S()\n", .expected = "missing required named argument 'a'" },
        .{ .source = "fn f(x: int?) -> int; return x ?? 0; end\ny := f()\n", .expected = "expects" },
        .{ .source = "x := 5 ?? 1\n", .expected = "expects an optional left operand" },
        .{ .source = "x: int? := none; y := x ?? \"bad\"\n", .expected = "cannot combine int? and string" },
        .{ .source = "x: length? := none; y := x ?? 0\n", .expected = "cannot combine length? and int" },
        .{ .source = "if none then x := 1 end\n", .expected = "expected boolean, found none" },
        .{ .source = "x: int? := 1; if x != none then x = none; y := x + 1 end\n", .expected = "does not accept int? and int" },
        .{ .source = "g: int? := 1\nfn clear(); g = none; end\nif g != none then clear(); y := g + 1 end\n", .expected = "does not accept int? and int" },
        .{ .source = "x: int? := 1\nif x != none then\n    for i in 0:1 do\n        y := x + 1\n        x = none\n    end\nend\n", .expected = "does not accept int? and int" },
        .{ .source = "g: int? := 1\nfn clear() -> bool; g = none; return true; end\nif g != none then _ := true and clear(); y := g + 1 end\n", .expected = "does not accept int? and int" },
        .{ .source = "g: int? := 1\nfn clear() -> int; g = none; return 1; end\nif g != none then\n    for i in 0:clear() do _ := i end\n    y := g + 1\nend\n", .expected = "does not accept int? and int" },
        .{ .source = "x: int? := 1\ny: int? := none\n_ := x ?? (block; y = 2; 0; end)\nz := y + 1\n", .expected = "does not accept int? and int" },
        .{ .source = "f: function? := none\ny := f(1)\n", .expected = "binding 'f' is not callable" },
        .{ .source = "g: int? := 1\nfn clear() -> int; g = none; return 0; end\nx: int? := none\nif g != none then _ := x ?? clear(); y := g + 1 end\n", .expected = "does not accept int? and int" },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.source, "optional-bad.huak", .{}, &diagnostic));
        try std.testing.expect(diagnostic != null);
        if (std.mem.find(u8, diagnostic.?.text(), case.expected) == null) {
            std.debug.print("Source:\n{s}\nExpected '{s}', got: {s}\n", .{ case.source, case.expected, diagnostic.?.text() });
            return error.TestExpectedEqual;
        }
    }
}

test "a loop proof must hold on every back edge and at every break" {
    const run = "fn run()->int; t:int? :=none; i:=0; ";
    const start = run ++ "while block i=i+1; ";
    const narrowed = run ++ "t=2; while block i=i+1; ";
    const tail = "; end; answer:=run()";
    const read = "; w:int:=t; w" ++ tail;
    const unsafe = [_][]const u8{
        "i:=0; t:int? :=none; t=2; expand_block run(); while i<1 do i=i+1; ... end; 2; end; run() do t=none end; answer:int:=t",
        "struct Box(a:int=wipe()) end; fn wipe()->int; t=none; 1; end; t:int? :=none; t=2; while false do Box() end; answer:int:=t",
        narrowed ++ "w:int:=t; t=none; i<2 end do 0 end; i" ++ tail,
        narrowed ++ "w:int:=t; if i==1 then t=none; continue end; i<2 end do 0 end; i" ++ tail,
        start ++ "if i==1 then break end; t=2; i<2 end do 0 end" ++ read,
        start ++ "t=2; if i==1 then t=none; break end; t=2; i<3 end do break end" ++ read,
        start ++ "t=2; i<2 end do t=none; break end" ++ read,
        "t:int? :=none; fn wipe()->bool; t=none; false; end; t=2; i:=0; while block i=i+1; w:int:=t; wipe(); i<2 end do 0 end; answer:=i",
    };
    const safe = [_][]const u8{
        narrowed ++ "t=2; w:int:=t; t=none; i<2 end do 0 end; i" ++ tail,
        start ++ "t=2; if i==1 then t=none; continue end; w:int:=t; i<2 end do 0 end; i" ++ tail,
        start ++ "if i==1 then t=2; break end; t=2; i<3 end do break end" ++ read,
        start ++ "t=2; i<2 end do t=2; break end" ++ read,
        run ++ "while t==none do t=2; if i==0 then break end end" ++ read,
        "t:int? :=none; t=2; i:=0; while i<len([t+1]) do i=i+1 end; answer:int:=t",
        "struct Box(a:int) end; t:int? :=none; t=2; while false do Box(t) end; answer:int:=t",
        "struct Box(a:int=0) end; t:int? :=none; t=2; for i in 1:1 do Box(t) end; answer:int:=t",
        "struct Box(a:int) end; t:int? :=none; t=2; xs:=[Box(t) for i in 1:1]; answer:int:=t",
        "expand_block only(); ...; len([t]); end; t:int? :=none; t=2; while false do only() do end end; answer:int:=t",
        "fn id(v:int)->int; v; end; expand_block wrap(g:fn(int)->int); ...; g(2); end; t:int? :=none; t=2; while false do wrap(id) do end end; answer:=2",
    };
    for ([_]bool{ false, true }) |optimize| {
        const options: compilation.CompileOptions = .{ .optimize = optimize };
        for (unsafe) |input| {
            var diagnostic: ?Diagnostic = null;
            errdefer std.debug.print("expected unsafe read in {s}\n", .{input});
            try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "loop.huak", options, &diagnostic));
            const d = diagnostic.?;
            try std.testing.expectEqualStrings("expected int, found int?", d.text());
            try std.testing.expectEqualStrings("t", input[d.span.start..d.span.end]);
        }
        for (safe) |input| {
            var diagnostic: ?Diagnostic = null;
            errdefer std.debug.print("expected safe exit in {s}\n", .{input});
            var program = try compile(std.testing.allocator, input, "loop.huak", options, &diagnostic);
            defer program.deinit();
            var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer vm.deinit();
            _ = try vm.execute(&.{});
            try std.testing.expectEqual(2, vm.getGlobal("answer").?.int);
        }
    }
}

test "narrowed optional parameters permit isolated picture builders" {
    const t = std.testing;
    const input =
        \\import paint.circle
        \\fn draw_dot(offset: length? = none) -> picture
        \\    p := picture(100, 100)
        \\    shift := offset ?? 4pt
        \\    if offset != none then shift = offset + 1pt end
        \\    object.append(p, object.draw(circle((shift, 20pt), 5pt)))
        \\    return p
        \\end
        \\export a := draw_dot(none)
        \\export b := draw_dot(10pt)
    ;
    var diagnostic: ?Diagnostic = null;
    var program = try compile(t.allocator, input, "dot.huak", .{}, &diagnostic);
    defer program.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var logical = program;
    const functions = try a.dupe(@import("../../bytecode.zig").Function, program.functions);
    for (functions) |*f| f.* = try @import("../machine/testing.zig").logicalFunction(a, f);
    logical.functions = functions;
    logical.task_regions = &.{};
    const summaries = (try effects.analyze(a, t.allocator, &logical)).?;
    for (functions, summaries) |f, summary| {
        if (!std.mem.eql(u8, f.name, "draw_dot")) continue;
        try t.expect(summary.safe);
        break;
    } else return error.MissingBuilder;
    try t.expectEqual(1, program.task_regions.len);
    try t.expectEqual(2, program.task_regions[0].tasks.len);
}
