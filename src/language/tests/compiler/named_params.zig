//! Tests of named function parameters: strict positional/named split, required named params,
//! variadic coexistence, punning, .with, UFCS, mixfix, expand_block and worker planning.
const std = @import("std");
const source = @import("../../source.zig");
const compilation = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const Diagnostic = source.Diagnostic;
const compile = compilation.compile;

test "parameter slots preserve fixed order and put the variadic argument last" {
    const ast = @import("../../ast.zig");
    const t = std.testing;
    var params: [8]ast.Parameter = undefined;
    for (0..params.len + 1) |rest| {
        var fixed: usize = 0;
        for (&params, 0..) |*param, i| {
            param.* = .{
                .name = "p",
                .annotation = null,
                .span = .{ .start = i, .end = i + 1 },
                .variadic = i == rest,
                .named = i > rest,
            };
        }
        const layout = ast.ParameterLayout.init(&params);
        try t.expectEqual(rest, layout.positional);
        for (params, 0..) |param, i| {
            const expected = if (param.variadic) params.len - 1 else fixed;
            try t.expectEqual(expected, layout.slot(i));
            try t.expectEqual(param.span, layout.at(expected).span);
            fixed += @intFromBool(!param.variadic);
        }
        try t.expectEqual(fixed, layout.fixed());
    }
}

test "required and optional named parameters work in any order with punning and fresh defaults" {
    const input =
        \\events := []
        \\fn mark(tag:int) -> int; events += tag; return tag; end
        \\fn calc(base:int, extra:int = mark(10); opt:int = mark(20), req:int, bucket:list = []) -> list
        \\    bucket += base + extra + opt + req
        \\    return bucket
        \\end
        \\req := 5
        \\first := calc(1, req:)
        \\opt := 30
        \\second := calc(2, 3, req: mark(4), opt:)
        \\fn pure(; a:int, b:int = 7) -> int; return a * 10 + b; end
        \\a := 6
        \\third := pure(a:)
        \\struct Pair; x:int; y:int = 9; end
        \\struct Box(w:int, h:int = 5); pad:int = 1; tag:list = []; end
        \\mixfix(Box) box _ by _ in unary
        \\x := 4; y := 8
        \\p := Pair(x:, y:)
        \\pad := 2
        \\b1 := Box(3, pad:)
        \\b2 := Box(2, 7, pad: 4)
        \\b_mix := box 6 by 1
        \\b_ufcs := 3.Box(4, pad: 0)
        \\first_val := first[0]
        \\first_len := len(first)
        \\second_val := second[0]
        \\second_len := len(second)
        \\pair_sum := p.x * 10 + p.y + b1.w + b1.h + b1.pad + b2.w + b2.h + b2.pad + b_mix.w + b_mix.h + b_mix.pad + b_ufcs.w + b_ufcs.h + len(b1.tag)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "named-core.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(i64, 36), machine.getGlobal("first_val").?.int);
        try std.testing.expectEqual(@as(i64, 1), machine.getGlobal("first_len").?.int);
        try std.testing.expectEqual(@as(i64, 39), machine.getGlobal("second_val").?.int);
        try std.testing.expectEqual(@as(i64, 1), machine.getGlobal("second_len").?.int);
        try std.testing.expectEqual(@as(i64, 67), machine.getGlobal("third").?.int);
        try std.testing.expectEqual(@as(i64, 86), machine.getGlobal("pair_sum").?.int);
        // First call evaluates explicit args before missing defaults (10 then 20);
        // second call evaluates mark(4) and skips defaults.
        const events = machine.getGlobal("events").?.list;
        try std.testing.expectEqual(@as(usize, 3), events.len());
        for (0..events.len(), [_]i64{ 10, 20, 4 }) |i, expected| try std.testing.expectEqual(expected, events.get(i).int);
    }
}

test "variadic positional parameters coexist with named parameters across calls UFCS and .with" {
    const input =
        \\events := []
        \\fn log(v:int) -> int; events += v; return v; end
        \\fn weighted(head:int, rest:int...; scale:int = 1, bias:int = log(5), tag:list = []) -> int
        \\    total := head
        \\    for i in 0:len(rest)-1 do total = total + rest[i] end
        \\    tag += total
        \\    return total * scale + bias + len(tag)
        \\end
        \\a := weighted(1)
        \\b := weighted(1, 2, 3)
        \\c := weighted(log(2), log(3), bias: log(7), scale: log(10))
        \\d := 4.weighted(5, 6, scale: 2, bias: 0)
        \\fn req_var(items:int...; factor:int) -> int
        \\    s := 0
        \\    for i in 0:len(items)-1 do s = s + items[i] end
        \\    return s * factor
        \\end
        \\e := req_var(factor: 3)
        \\f := req_var(2, 4, factor: 5)
        \\g := 10.req_var(20, factor: 2)
        \\bound := weighted.with(1, 2, scale: 3)
        \\h := bound(3, bias: 4)
        \\bound2 := bound.with(4, scale: 10)
        \\i := bound2(bias: 0)
        \\dyn := req_var
        \\j := dyn(1, 2, factor: 4)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "variadic-named.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        inline for (.{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" }, .{ 7, 12, 58, 31, 0, 30, 60, 23, 71, 12 }) |name, expected|
            try std.testing.expectEqual(@as(i64, expected), machine.getGlobal(name).?.int);
        // a calls log(5), b calls log(5), c evaluates 2, 3, 7, 10 left-to-right (skipping default log(5)).
        const events = machine.getGlobal("events").?.list;
        try std.testing.expectEqual(@as(usize, 6), events.len());
        for (0..events.len(), [_]i64{ 5, 5, 2, 3, 7, 10 }) |i, expected| try std.testing.expectEqual(expected, events.get(i).int);
    }
}

test "mixfix and expand_block enforce named parameter rules and punning" {
    const input =
        \\fn combine(a:int, b:int; bonus:int = 5) -> int; return a * 10 + b + bonus; end
        \\mixfix(combine) _ join _ in addition
        \\mixed := 2 join 3
        \\expand_block tally(seed:int, extra:int...; mult:int = 1, offset:int)
        \\    sum := seed
        \\    for i in 0:len(extra)-1 do sum = sum + extra[i] end
        \\    ...
        \\    sum * mult + offset
        \\end
        \\offset := 4
        \\first := tally(1, 2, 3, offset:) do
        \\    sum = sum + 10
        \\end
        \\mult := 2
        \\second := tally(5, mult:, offset: 1) do end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "mixfix-expand-named.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(i64, 28), machine.getGlobal("mixed").?.int);
        try std.testing.expectEqual(@as(i64, 20), machine.getGlobal("first").?.int);
        try std.testing.expectEqual(@as(i64, 11), machine.getGlobal("second").?.int);
    }
}

test "strict positional-only and named-only rules are enforced at compile time and runtime" {
    const compile_errors = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "fn f(a:int; b:int = 1) end; f(a: 1)", .message = "positional-only and cannot be passed by name" },
        .{ .input = "fn f(a:int; b:int = 1) end; f(1, 2)", .message = "expects 1 arguments" },
        .{ .input = "fn f(a:int; b:int) end; f(1)", .message = "missing required named argument 'b'" },
        .{ .input = "fn f(; b:int) end; 1.f(b: 2)", .message = "too many positional arguments" },
        .{ .input = "fn f(a:int; b:int) -> int return a+b end; mixfix(f) f _ in unary", .message = "required named parameter 'b'" },
        .{ .input = "fn f(a:int; b:int = 1) -> int return a+b end; mixfix(f) _ f _ in addition", .message = "does not accept 2 arguments" },
        .{ .input = "expand_block g(a:int; b:int) ... end; g(a: 1, b: 2) do end", .message = "positional-only" },
        .{ .input = "expand_block g(a:int; b:int) ... end; g(false, bad: 2) do end", .message = "expected int" },
        .{ .input = "expand_block g(a:int; b:int) ... end; g(1, bad: 2) do end", .message = "unknown argument 'bad'" },
        .{ .input = "expand_block g(a:int; b:int) ... end; g(1) do end", .message = "missing required named argument 'b'" },
        .{ .input = "expand_block g(a:int; b:int = 1) ... end; g(1, 2) do end", .message = "too many positional arguments" },
        .{ .input = "fn f(; b:int) end; f(b:)", .message = "unknown name 'b'" },
        .{ .input = "p := picture(width: 10)", .message = "positional-only" },
        .{ .input = "import geometry.smooth; p := smooth([(0,0),(1,1)], true)", .message = "expects 1 arguments" },
        .{ .input = "struct Pair; x:int; y:int = 9; end; p := Pair(1, 2)", .message = "too many positional arguments for 'Pair'" },
        .{ .input = "struct Pair; x:int; y:int = 9; end; p := Pair(1, y: 2)", .message = "too many positional arguments for 'Pair'" },
        .{ .input = "struct Pair; x:int; y:int = 9; end; p := 1.Pair(y: 2)", .message = "too many positional arguments for 'Pair'" },
        .{ .input = "struct Pair; x:int; y:int = 9; end; mixfix(Pair) pair _ with _ in unary", .message = "mixfix struct 'Pair' has required named field 'x'" },
        .{ .input = "struct Pair; x:int = 1; y:int = 9; end; mixfix(Pair) pair _ with _ in unary", .message = "mixfix struct 'Pair' does not accept 2 arguments" },
        .{ .input = "struct Box(w:int, h:int = 5); pad:int = 1; end; b := Box(w: 1)", .message = "parameter 'w' of 'Box' is positional-only and cannot be passed by name" },
        .{ .input = "struct Box(w:int, h:int = 5); pad:int = 1; end; b := Box(1, 2, 3)", .message = "too many positional arguments for 'Box'" },
        .{ .input = "struct Box(w:int); pad:int; end; mixfix(Box) box _ in unary", .message = "mixfix struct 'Box' has required named field 'pad'" },
        .{ .input = "struct Box(w:int); pad:int = 1; end; mixfix(Box) box _ by _ in unary", .message = "mixfix struct 'Box' does not accept 2 arguments" },
    };
    for (compile_errors) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.input, "invalid-named.huak", .{}, &diagnostic));
        try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), case.message) != null);
    }

    const runtime_errors = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "fn f(a:int; b:int = 1) -> int return a+b end; g:function := f; x := g(a: 1)", .message = "positional-only" },
        .{ .input = "fn f(a:int; b:int = 1) -> int return a+b end; g:function := f; h := g.with(a: 1)", .message = "positional-only" },
        .{ .input = "fn f(a:int; b:int = 1) -> int return a+b end; g:function := f; x := g(1, 2)", .message = "TooManyArguments" },
        .{ .input = "fn f(a:int; b:int) -> int return a+b end; g:function := f; x := g(1)", .message = "missing required named argument 'b'" },
        .{ .input = "fn f(a:int; b:int) -> int return a+b end; g:function := f.with(1); x := g()", .message = "missing required named argument 'b'" },
        .{ .input = "p:function := picture; x := p(width: 10)", .message = "positional-only" },
        .{ .input = "import geometry.smooth; s:function := smooth; x := s([(0,0),(1,1)], true)", .message = "TooManyArguments" },
    };
    for (runtime_errors) |case| {
        for ([_]bool{ false, true }) |optimize| {
            var diagnostic: ?Diagnostic = null;
            var program = try compile(std.testing.allocator, case.input, "runtime-named.huak", .{ .optimize = optimize }, &diagnostic);
            defer program.deinit();
            var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer machine.deinit();
            try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
            try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), case.message) != null);
        }
    }
}

test "worker task planning preserves parallelism for named parameters and partial application" {
    const input =
        \\import object.draw
        \\fn make(width:length; closed:bool = false, stroke_w:length = 1pt) -> picture
        \\    p := picture(width, 40pt)
        \\    if closed then
        \\        object.append(p, draw((0pt,0pt)--(width,0pt)--cycle, pen(color.rgb(0,0,0), stroke_w)))
        \\    else
        \\        object.append(p, draw((0pt,0pt)--(width,0pt), pen(color.rgb(0,0,0), stroke_w)))
        \\    end
        \\    return p
        \\end
        \\fn thin_make(width:length) -> picture
        \\    thin := make.with(stroke_w: 0.5pt)
        \\    return thin(width)
        \\end
        \\a := make(60pt, closed: true)
        \\b := thin_make(80pt)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "named-tasks.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try std.testing.expectEqual(@as(usize, 1), program.task_regions.len);
        try std.testing.expectEqual(@as(usize, 2), program.task_regions[0].tasks.len);
    }
}

test "expansion boundary converts typed rest elements as a function does" {
    const source_text =
        \\fn via_call(args:float...)->list; args; end
        \\expand_block take(args:float...); ...; args; end
        \\z:any:=2
        \\a:=via_call(1,z)
        \\b:=take(1,z) do end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, source_text, "rest.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        for ([_][]const u8{ "a", "b" }) |name| {
            const values = vm.getGlobal(name).?.list;
            try std.testing.expect(values.get(0) == .number);
            try std.testing.expectEqual(1.0, values.get(0).number);
            try std.testing.expect(values.get(1) == .number);
            try std.testing.expectEqual(2.0, values.get(1).number);
        }
    }
}

test "expansion boundary rejects dynamic incompatible rest elements and results" {
    const cases = [_][]const u8{
        "fn take(args:float...)->list; args; end; x:=take(z)",
        "expand_block take(args:float...); ...; args; end; x:=take(z) do end",
        "expand_block take()->float; ...; end; x:=take() do z end",
    };
    for ([_]bool{ false, true }) |optimize| for (cases) |body| {
        const input = try std.mem.concat(std.testing.allocator, u8, &.{ "z:any:=\"bad\"; ", body });
        defer std.testing.allocator.free(input);
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "bad.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        try std.testing.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try std.testing.expectEqualStrings("expected number, received string", vm.failure.?.text());
    };
}

test "expansion boundary returns its declared type" {
    const input = "expand_block take()->float; ...; end; x:=take() do 1 end";
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, input, "contract.huak", .{}, &diagnostic);
    defer program.deinit();
    try std.testing.expect(@import("testing.zig").testGlobalType(&program, "x").is(.number));
}

test "expansion boundary keeps argument evaluation order and checks fixed slots before rest" {
    const t = std.testing;
    for ([_]bool{ false, true }) |optimize| {
        const input =
            \\events:=[]
            \\fn mark(i:int)->any; events+=i; "bad"; end
            \\expand_block wrap(x:int, rest:float...; other:bool); ...; end
            \\wrap(mark(1),mark(2),other:mark(3)) do events+=4 end
        ;
        var diagnostic: ?Diagnostic = null;
        var program = try compile(t.allocator, input, "order.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("expected int, received string", vm.failure.?.text());
        const events = vm.getGlobal("events").?.list;
        try t.expectEqual(3, events.len());
        for (0..3) |i| try t.expectEqual(@as(i64, @intCast(i + 1)), events.get(i).int);
    }
}

test "expansion boundary returns respect nested joins, aliases and omitted variadic arguments" {
    const t = std.testing;
    const input =
        \\expand_block pack(items:list...); ...; items; end
        \\expand_block widen()->float; ...; end
        \\expand_block points()->length; ...; end
        \\fn via(x)->list; pack(x,x) do end; end
        \\z:=[1]
        \\v:=via(z); z[0]=2
        \\empty:=pack() do end
        \\n:=points() do widen() do if true then 3 else 1.5 end end end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(t.allocator, input, "joined.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(0, vm.getGlobal("empty").?.list.len());
        const v = vm.getGlobal("v").?.list;
        for (0..2) |i| try t.expectEqual(2, v.get(i).list.get(0).int);
        try t.expectEqual(@import("drawing").units.fromPoints(3), vm.getGlobal("n").?.quantity);
    }
}
