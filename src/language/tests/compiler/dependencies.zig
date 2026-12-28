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

test "long sequences of branches narrow from both directions without recursive resolution" {
    const allocator = t.allocator;
    for ([_][]const u8{ "if false then x=d end; ", "if true then 1 else x=d end; " }) |branch| {
        var source: std.ArrayList(u8) = .empty;
        defer source.deinit(allocator);
        try source.appendSlice(allocator, "if false then y end; x:int? :=none; x=1; c:=2; d:=c; ");
        for (0..22000) |_| try source.appendSlice(allocator, branch);
        try source.appendSlice(allocator, "y:type(x):=2; answer:int:=y");
        var program = try compile(source.items, false);
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
    }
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

fn resolveTemplate(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !compilation.ResolvedSource {
    return .{ .name = "library.huak", .source = library };
}

const library =
    \\export fn id(x) -> int; if x==0 then 771 else id(x-1)+1 end; end
    \\export fn discard(a=id(12), b=0) -> int; a; end
    \\export fn bound(a=block cb:=id.with(12); cb() end, b=0) -> int; a; end
    \\export fn typed(a=block cb:fn(int)->int:=id; cb(12) end, b=0) -> int; a; end
;

test "nested template bodies publish exactly once on the first executable dependency" {
    const cases = [_]struct { body: []const u8, defaults: usize, ids: usize, answer: i64 }{
        .{ .body = "answer:=discard(5,\"x\")", .defaults = 0, .ids = 0, .answer = 5 },
        .{ .body = "answer:=discard(); later:=discard()", .defaults = 1, .ids = 1, .answer = 783 },
        .{ .body = "hidden:=discard(5,\"x\"); answer:=discard()", .defaults = 1, .ids = 1, .answer = 783 },
        .{ .body = "hidden:=discard(5,\"x\"); answer:=id(2)", .defaults = 0, .ids = 1, .answer = 773 },
        .{ .body = "answer:=bound(5,\"x\")+typed(4,\"x\")", .defaults = 0, .ids = 0, .answer = 9 },
        .{ .body = "hidden:=bound(5,\"x\")+typed(4,\"x\"); answer:=bound()+typed()", .defaults = 2, .ids = 1, .answer = 1566 },
        .{ .body = "answer:type(discard()) := 4", .defaults = 0, .ids = 0, .answer = 4 },
        .{ .body = "n:type(discard()) := 4; answer:=discard()", .defaults = 1, .ids = 1, .answer = 783 },
    };
    var marker: u8 = 0;
    for (modes) |optimize| for ([_]bool{ false, true }) |imported| for (cases) |case| {
        const source = try std.mem.concat(t.allocator, u8, &.{
            if (imported) "import \"library\".*" else library, "\n", case.body,
        });
        defer t.allocator.free(source);
        var diagnostic: ?compilation.Diagnostic = null;
        errdefer if (diagnostic) |d| std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, source });
        var program = try compilation.compile(t.allocator, source, "nested.huak", .{ .optimize = optimize, .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = resolveTemplate } } }, &diagnostic);
        defer program.deinit();
        var ids: usize = 0;
        var defaults: usize = 0;
        var constants: usize = 0;
        for (program.functions) |fn_| {
            if (std.mem.eql(u8, fn_.name, "id")) ids += 1;
            if (std.mem.endsWith(u8, fn_.name, " default>")) defaults += 1;
            if (!std.mem.eql(u8, fn_.name, "<script>")) {
                try t.expectEqualStrings(if (imported) "library.huak" else "nested.huak", program.modules[fn_.module].name);
            }
        }
        for (program.constants) |v| if (v == .int and v.int == 771) {
            constants += 1;
        };
        try t.expectEqual(case.ids, ids);
        try t.expectEqual(case.defaults, defaults);
        try t.expectEqual(case.ids, constants);
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(case.answer, vm.getGlobal("answer").?.int);
    };
}

test "a specialization resolving foreign fields enters the declaration's module" {
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !compilation.ResolvedSource {
            return .{ .name = "library.huak", .source = "export fn get(x) -> _; x.v; end" };
        }
    };
    const prefix =
        \\import "lib" as lib
        \\param n:type(lib.get(b))=2
        \\struct B(v:type(seed())=seed()) end
        \\b:B := B()
        \\answer:=n+lib.get(b)
    ;
    var marker: u8 = 0;
    for (modes) |optimize| {
        const options: compilation.CompileOptions = .{ .optimize = optimize, .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = Resolver.resolve } } };
        var diagnostic: ?compilation.Diagnostic = null;
        errdefer if (diagnostic) |d| std.debug.print("{s} at {d}\n", .{ d.text(), d.span.start });
        var program = try compilation.compile(t.allocator, prefix ++ "\nfn seed() -> int; 1; end", "owner.huak", options, &diagnostic);
        defer program.deinit();
        const field_default = program.functions[program.records[0].fields[0].default_function.?];
        try t.expectEqualStrings("owner.huak", program.modules[field_default.module].name);
        try t.expectEqual(field_default.module, field_default.location(0).module);
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(3, vm.getGlobal("answer").?.int);

        try t.expectError(error.LanguageError, compilation.check(t.allocator, prefix, "owner.huak", options, &diagnostic));
        const d = diagnostic.?;
        try t.expectEqualStrings("owner.huak", d.fileName().?);
        try t.expectEqualStrings("seed()", prefix[d.span.start..d.span.end]);
    }
}

test "a hidden annotated default cannot cache an unresolved global as explicit any" {
    const declaration = "fn f(a:int=n,b=0) -> int; a; end; ";
    const prefix = declaration ++ "g:=f.with(4,\"x\"); ";
    for (modes) |optimize| {
        for ([_][]const u8{
            prefix ++ "n:=\"bad\"; answer:=f()",
            declaration ++ "n:=\"bad\"; answer:=f()",
            prefix ++ "cb:fn(int=_,int=_)->int:=f; n:=\"bad\"; answer:=cb()",
        }) |source| {
            var diagnostic: ?compilation.Diagnostic = null;
            try t.expectError(error.LanguageError, compilation.compile(t.allocator, source, "deferred.huak", .{ .optimize = optimize }, &diagnostic));
            const d = diagnostic.?;
            try t.expectEqualStrings("expected int, found string", d.text());
            try t.expectEqualStrings("n", source[d.span.start..d.span.end]);
        }
        var hidden = try compile(prefix ++ "n:=\"bad\"; answer:=g()", optimize);
        defer hidden.deinit();
        var valid = try compile(prefix ++ "n:=6; answer:=f()", optimize);
        defer valid.deinit();
        var good = try Machine.init(t.allocator, &valid, .{}, .{});
        defer good.deinit();
        _ = try good.execute(&.{});
        try t.expectEqual(6, good.getGlobal("answer").?.int);
        var dynamic = try compile(prefix ++ "n:any:=\"bad\"; answer:=f()", optimize);
        defer dynamic.deinit();
        var bad = try Machine.init(t.allocator, &dynamic, .{}, .{});
        defer bad.deinit();
        try t.expectError(error.RuntimeFailed, bad.execute(&.{}));
        try t.expectEqualStrings("expected int, received string", bad.failure.?.text());
    }
}

test "an unavailable default does not depend on the value returned by its own bound call" {
    const cases = [_][]const u8{
        "fn read()->_; n; end; fn h(a:int=read(),b=0)->int; a; end; ",
        "fn read(i)->_; n; end; fn h(a:int=read(0),b=0)->int; a; end; ",
        "fn read(i)->int; n; end; fn h(a:int=read(0),b=0)->int; a; end; ",
    };
    for (modes) |optimize| for (cases) |declaration| for ([_][]const u8{ "", "param p:type(y)=1; " }) |prefix| {
        const source = try std.mem.concat(t.allocator, u8, &.{ prefix, declaration, "g:=h.with(4,\"x\"); n:=g(); y:type(n):=n; answer:=y" });
        defer t.allocator.free(source);
        var program = try compile(source, optimize);
        defer program.deinit();
        for (program.functions) |f| try t.expect(!std.mem.endsWith(u8, f.name, " default>"));
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(4, vm.getGlobal("answer").?.int);
    };
}

test "ordinary forward references preserve the narrowing at a global's declaration" {
    const input =
        \\x:int? := none
        \\x = 1
        \\y:type(x) := 2
        \\answer := y+1
    ;
    const watch = "\nfn watch(v:type(y)) -> type(v); v; end";
    const cases = [_][]const u8{
        input,
        input ++ watch,
        "if false then y end; x:=1; y:type(x):=2; answer:=y+1",
        "x:int? := none; x=1; if false then y end; y:type(x):=2; answer:=y+1",
        "x:int? := none; if false then y=9 end; x=1; y:type(x):=2; answer:=y+1" ++ watch,
        "fn get() -> _; y; end; if false then get() end; " ++ input,
        "fn get(i) -> _; y; end; if false then get(1) end; " ++ input,
        "fn f(a:int=y,b=0) -> int; a; end; g:=f.with(4,\"x\"); " ++ input,
    };
    for (modes) |optimize| for (cases) |source| {
        var program = try compile(source, optimize);
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        for (program.functions) |function| {
            if (std.mem.eql(u8, function.name, "watch")) try t.expectEqual(bc.Type.int, function.parameters[0]);
            if (std.mem.eql(u8, function.name, "get")) try t.expectEqual(bc.Type.int, function.result);
        }
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(3, vm.getGlobal("answer").?.int);
    };
}

test "first script writes retain their inferred types but tentative default writes never supply them" {
    for (modes) |optimize| {
        var program = try compile("x=1.5; x:=2; answer:=x", optimize);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(2.0, vm.getGlobal("answer").?.number);
        const declaration = "fn f(a:int=block n=1; 2 end,b=0) -> int; a; end; ";
        const cases = [_]struct { source: []const u8, message: []const u8, location: []const u8 }{
            .{ .source = "x=1; x:=\"bad\"", .message = "expected int, found string", .location = "\"bad\"" },
            .{ .source = declaration ++ "g:=f.with(4,\"x\"); n:=\"bad\"; answer:=f()", .message = "expected string, found int", .location = "1" },
            .{ .source = declaration ++ "n:=\"bad\"; answer:=f()", .message = "expected string, found int", .location = "1" },
            .{ .source = "fn read() -> _; n; end; fn helper(v:type(read())) -> int; 1; end; n:=\"bad\"; answer:int:=read()", .message = "expected int, found string", .location = "read()" },
        };
        for (cases) |case| {
            var diagnostic: ?compilation.Diagnostic = null;
            try t.expectError(error.LanguageError, compilation.compile(t.allocator, case.source, "forward.huak", .{ .optimize = optimize }, &diagnostic));
            const d = diagnostic.?;
            try t.expectEqualStrings(case.message, d.text());
            try t.expectEqualStrings(case.location, case.source[d.span.start..d.span.end]);
        }
    }
}
