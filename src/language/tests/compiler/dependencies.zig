//! Static dependencies must not change the identity of executable code or
//! the point where a dynamic error is observed.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const compilation = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const global = @import("testing.zig").testGlobalType;
const modes = [_]bool{ false, true };

fn compile(input: []const u8, optimize: bool) !bc.Program {
    var diagnostic: ?compilation.Diagnostic = null;
    errdefer if (diagnostic) |d| std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, input });
    return compilation.compile(t.allocator, input, "dependencies.huak", .{ .optimize = optimize }, &diagnostic);
}

test "declaration slots survive template instantiation in concrete parameter types" {
    const input =
        \\fn id(x) -> type(x)
        \\    x
        \\end
        \\fn f(x:type(id(1))) -> int
        \\    x+1
        \\end
        \\y := f(3)
    ;
    for (modes) |optimize| {
        var program = try compile(input, optimize);
        defer program.deinit();
        try t.expectEqualStrings("f", program.functions[1].name);
        for (program.functions) |function| try t.expect(function.code.len != 0);
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try t.expectEqual(4, machine.getGlobal("y").?.int);
    }
}

test "declaration dependencies cross forward return types, fields, defaults and CLI parameters" {
    const input =
        \\param start:type(fallback)=4
        \\param fallback:type(deep())=3
        \\base:type(identity(start)) := start
        \\fn first(x:type(base)) -> type(next(x)); next(x); end
        \\fn next(x:int) -> type(last(x)); last(x); end
        \\fn last(x:int) -> _; x+1; end
        \\fn deep() -> type(Box().v); 0; end
        \\struct Box(v:type(seed())=identity(11)) end
        \\fn seed(; n:int=identity(2)) -> _; n; end
        \\fn identity(x) -> type(x); x; end
        \\fn supplied(x:type(seed())=seed()) -> type(x); x; end
        \\fn even(n:int) -> bool; if n==0 then true else odd(n-1) end; end
        \\fn odd(n:int) -> bool; if n==0 then false else even(n-1) end; end
        \\answer := first(start)+supplied()+Box().v
        \\truth := even(answer)
    ;
    for (modes) |optimize| {
        var program = try compile(input, optimize);
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "answer"));
        try t.expectEqual(bc.Type.int, program.parameters[0].kind);
        try t.expectEqual(bc.Type.int, program.parameters[1].kind);
        try t.expectEqual(bc.Type.int, program.records[0].fields[0].kind);
        for (program.functions) |function| {
            try t.expect(function.code.len > 0);
            try t.expect(function.validSteps());
            for (function.default_functions) |index| if (index) |id| {
                try t.expect(id < program.functions.len);
                try t.expectEqual(bc.Type.int, program.functions[id].result);
            };
        }
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try t.expectEqual(18, machine.getGlobal("answer").?.int);
        try t.expect(machine.getGlobal("truth").?.boolean);
    }
}

test "declaration cycles produce a source diagnostic instead of a placeholder type" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "fn a(x:type(b())) -> int; x; end; fn b() -> type(a(1)); 1; end", .message = "cyclic type dependency" },
        .{ .input = "fn a() -> type(b()); b(); end; fn b() -> type(a()); a(); end", .message = "cyclic type dependency" },
        .{ .input = "fn a(x, y:type(a(1,2))) -> int; 1; end; z:=a(3,4)", .message = "cyclic type dependency" },
        .{ .input = "fn a() -> _; b(); end; fn b() -> _; a(); end", .message = "inferred return type" },
        .{ .input = "fn a(x=b()) -> int; 1; end; fn b(x=a()) -> int; 2; end; z:=a()", .message = "cyclic type dependency" },
        .{ .input = "fn f(x=f()) -> int; 1; end; z:=f(3)", .message = "cyclic type dependency" },
        .{ .input = "struct A(v:type(B(3).v)) end; struct B(v:type(A(4).v)) end", .message = "cyclic type dependency" },
        .{ .input = "a:type(b):=1; b:type(a):=2", .message = "cyclic type dependency" },
        .{ .input = "fn f(x:type(bad())) -> int; x; end; fn bad() -> _; missing(); end", .message = "unknown function 'missing'" },
    };
    for (cases) |case| for (modes) |optimize| {
        var diagnostic: ?compilation.Diagnostic = null;
        errdefer if (diagnostic) |d| std.debug.print("{s} in {s}\n", .{ d.text(), case.input });
        try t.expectError(error.LanguageError, compilation.compile(t.allocator, case.input, "cycle.huak", .{ .optimize = optimize }, &diagnostic));
        const d = diagnostic.?;
        try t.expectEqualStrings("cycle.huak", d.fileName().?);
        try t.expect(d.span.end > d.span.start);
        try t.expect(std.mem.find(u8, d.text(), case.message) != null);
        var checked: ?compilation.Diagnostic = null;
        try t.expectError(error.LanguageError, compilation.check(t.allocator, case.input, "cycle.huak", .{}, &checked));
        try t.expectEqualStrings(d.text(), checked.?.text());
        try t.expectEqualDeep(d.span, checked.?.span);
    };
}

test "builtin result uses each checked argument including indirect calls, operators, narrowing and any" {
    const input =
        \\fn make() -> list; [1]; end
        \\fn identity(x) -> type(x); x; end
        \\fn dynamic() -> any; [(1,2)][0]; end
        \\fn narrow(v:vec2?) -> _
        \\    if v != none then math.lerp(v, dynamic(), 0.5) else (0,0) end
        \\end
        \\a := copy(block f:=make; f() end)
        \\b := copy(identity([1]))
        \\c := math.unit((1,2)+(3,4))
        \\d := geometry.circle((1,2,3)*2, 5pt)
        \\e := narrow(none)
        \\f := copy(if true then make() else [1][0] end)
        \\g := math.unit(dynamic())
        \\h := math.unit(identity((1,2,3)))
        \\i := geometry.region_union(geometry.circle(-(1,2), 1pt), geometry.circle((0,0), 1pt), tolerance:1pt)
    ;
    for (modes) |optimize| {
        var program = try compile(input, optimize);
        defer program.deinit();
        const expected = [_]bc.Type{ .list, .list, .vec2, .shape, .vec2, .any, .any, .vec3, .path };
        for ("abcdefghi", expected) |name, kind| try t.expectEqual(kind, global(&program, &.{name}));
        var diagnostic: ?compilation.Diagnostic = null;
        try t.expectError(error.LanguageError, compilation.compile(t.allocator,
            \\fn create() -> list; []; end
            \\fn bad(f:fn() -> list) -> int; copy(f()); end
        , "call.huak", .{ .optimize = optimize }, &diagnostic));
        try t.expectEqualStrings("expected int, found list", diagnostic.?.text());
    }
}

test "direct and exact analysis report their own first arithmetic failure with the source span" {
    const prefix =
        \\import expr
        \\fn f(x:float) -> float
        \\  a := x/0
        \\  b := 9223372036854775807+1
        \\  return x
        \\end
        \\result :=
    ;
    const cases = [_]struct { input: []const u8, expected: []const u8, source: []const u8 }{
        .{ .input = prefix ++ " f(1)", .expected = "division by zero", .source = "x/0" },
        .{ .input = prefix ++ " expr.roots(f,-1,1)", .expected = "integer overflow", .source = "9223372036854775807+1" },
    };
    for (cases) |case| for (modes) |optimize| {
        var program = try compile(case.input, optimize);
        defer program.deinit();
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
        const detail = machine.failure.?;
        try t.expectEqualStrings(case.expected, detail.text());
        try t.expectEqualStrings(case.source, case.input[detail.diagnostic.span.start..detail.diagnostic.span.end]);
    };
}
