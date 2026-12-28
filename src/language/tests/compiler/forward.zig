//! A forward use cannot change the scope in which an annotation is read.
const std = @import("std");
const t = std.testing;
const compiler = @import("../../compiler.zig");
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const global = @import("testing.zig").testGlobalType;
const modes = [_]bool{ false, true };

fn compile(input: []const u8, options: compiler.CompileOptions) !bc.Program {
    var diagnostic: ?compiler.Diagnostic = null;
    errdefer if (diagnostic) |d| std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, input });
    return compiler.compile(t.allocator, input, "forward.huak", options, &diagnostic);
}

fn expectAnswer(program: *const bc.Program, answer: i64) !void {
    var vm = try Machine.init(t.allocator, program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try t.expectEqual(answer, vm.getGlobal("answer").?.int);
}

const narrowed = "x:int? := none; x=1; y:type(x):=2; ";
const watch = "fn watch(v:type(y)) -> type(v); v; end; ";
const early = "if false then watch(1) end; ";

test "declaration points remain visible through inferred calls and function values" {
    const prefix = "param p:type(y)=2; ";
    const use = "x:=1; y:type(read()):=2; answer:int:=p+y";
    const cases = [_][]const u8{
        prefix ++ "fn read()->_; x; end; " ++ use,
        prefix ++ "fn source()->_; x; end; fn read()->_; source(); end; " ++ use,
        prefix ++ "fn source(v)->_; x; end; fn read()->_; source(1); end; " ++ use,
        prefix ++ "fn read(v)->_; x; end; x:=1; y:type(read(1)):=2; answer:int:=p+y",
        prefix ++ "fn source()->_; x; end; fn read()->_; f:=source; f(); end; " ++ use,
        prefix ++ "fn read()->_; x; end; x:=1; f:=read; y:type(f()):=2; answer:int:=p+y",
        prefix ++ "fn read()->_; x; end; x:=1; r:=read(); y:type(r):=2; answer:int:=p+y",
        prefix ++ "fn read(a=x)->_; a; end; " ++ use,
        prefix ++ "fn read()->_; x; end; x:type(z):=1; y:type(read()):=2; z:type(0):=1; answer:int:=p+y",
        "fn read()->_; x; end; if false then read() end; " ++ watch ++ early ++ "x:=1; y:type(read()):=2; answer:int:=watch(y)+2",
        "fn read(a)->_; x; end; if false then read(0) end; " ++ watch ++ early ++ "x:=1; y:type(read(1)):=2; answer:int:=watch(y)+2",
    };
    for (modes) |optimize| for (cases) |input| {
        var program = try compile(input, .{ .optimize = optimize });
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        try expectAnswer(&program, 4);
    };
}

test "a pending assignment target can narrow only after its declaration type resolves" {
    const cases = [_][]const u8{
        "x:type(z)? := none; x=1; y:type(x):=2; z:type(0):=1; ",
        "seed:int? := none; x:type(z):=none; x=1; y:type(x):=2; z:type(seed):=none; ",
        "seed:int? := none; x:type(z):=none; while x==none do x=1 end; y:type(x):=2; z:type(seed):=none; ",
        "seed:int? := none; fn get()->type(z); none; end; x:=get(); x=1; y:type(x):=2; z:type(seed):=none; ",
        "seed:int? := none; x:type(z):=none; if true then x=1 else x=2 end; y:type(x):=2; z:type(seed):=none; ",
    };
    for (modes) |optimize| for ([_][]const u8{ "", early, "param p:type(y)=1; " }) |prefix| for (cases) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ watch, prefix, body, "answer:int:=watch(y)" });
        defer t.allocator.free(input);
        var program = try compile(input, .{ .optimize = optimize });
        defer program.deinit();
        try t.expect(global(&program, "x").isOptional());
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        try expectAnswer(&program, 2);
    };
}

test "a forward assignment or argument specializes function values at the real target type" {
    const prefix = "param p:type(y)=2; fn id(a)->_; a; end; fn typed(a:int)->int; a; end; ";
    const cases = [_][]const u8{
        prefix ++ "x:type(z):=id; y:type(x(1)):=2; z:type(typed):=typed; answer:int:=y",
        prefix ++ "x:type(z)? :=none; x=id; y:type(x(1)):=2; z:type(typed):=typed; answer:int:=y",
        prefix ++ "fn apply(f:type(typed))->int; f(1); end; x:=apply(id); y:type(x):=2; answer:int:=y",
        prefix ++ "fn apply(f:type(typed),z)->int; f(z); end; x:=apply(id,1); y:type(x):=2; answer:int:=y",
        prefix ++ "x:int? :=none; if true then f:type(typed):=id; x=f(1) else x=2 end; y:type(x):=2; answer:int:=y",
    };
    for (modes) |optimize| for (cases) |input| {
        var program = try compile(input, .{ .optimize = optimize });
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        try expectAnswer(&program, 2);
    };
}

test "a type query preserves lexical bindings even when an outer local is only assigned" {
    const prefix = "param p:type(y)=1; if true then r:=3; x=block ";
    const suffix = "; 1 end end; x:=1; y:type(x):=2; answer:=p+y";
    for (modes) |optimize| for ([_][]const u8{ prefix ++ "r=1" ++ suffix, prefix ++ "r=r+1" ++ suffix }) |input| {
        var program = try compile(input, .{ .optimize = optimize });
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        try expectAnswer(&program, 3);
    };
}

test "early calls, function values and notations see the declaration's narrowed type" {
    const same = "answer:int:=watch(y)";
    const next = "fn watch(v:type(y))->int; v+1; end; answer:=watch(y)";
    const cases = [_]struct { input: []const u8, answer: i64 = 2 }{
        .{ .input = watch ++ narrowed ++ same },
        .{ .input = watch ++ early ++ narrowed ++ same },
        .{ .input = watch ++ "if false then c:fn(int)->int:=watch; c(1) end; " ++ narrowed ++ same },
        .{ .input = watch ++ "mixfix(watch) see _ in unary; if false then see 1 end; " ++ narrowed ++ "answer:=see y" },
        .{ .input = watch ++ early ++ "x:=1; y:type(x):=2; " ++ same },
        .{ .input = watch ++ early ++ "x:=1; z:=x+1; y:type(z):=2; " ++ same },
        .{ .input = watch ++ early ++ "x:int? := none; if true then x=1 else x=2 end; y:type(x):=2; " ++ same },
        .{ .input = watch ++ early ++ "x:int? := none; while x == none do x=1 end; y:type(x):=2; " ++ same },
        .{ .input = narrowed ++ next, .answer = 3 },
        .{ .input = early ++ narrowed ++ next, .answer = 3 },
        .{ .input = "fn read()->_; watch(1); end; if false then read() end; " ++ narrowed ++ next, .answer = 3 },
        .{ .input = "param p:type(z)=3; " ++ narrowed ++ "x=none; z:type(y):=3; answer:=p+y", .answer = 5 },
        .{ .input = "struct Box(v:type(y)) end; mixfix(Box) box _ in unary; if false then box 1 end; " ++ narrowed ++ "answer:=Box(y).v" },
        .{ .input = "fn add(a,b:type(y))->int; a+b; end; if false then add(1,2) end; " ++ narrowed ++ "answer:=add(1,y)", .answer = 3 },
    };
    for (modes) |optimize| for (cases) |case| {
        var program = try compile(case.input, .{ .optimize = optimize });
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        for (program.functions) |function| {
            if (std.mem.eql(u8, function.name, "watch")) try t.expectEqual(bc.Type.int, function.parameters[0]);
        }
        try expectAnswer(&program, case.answer);
    };
}

test "independent later signatures contribute to the same flow proof on every surviving branch" {
    const definitions = watch ++
        "fn via(v:type(z))->type(v); v; end; " ++
        "fn fixed(v:int)->type(z); v; end; " ++
        "fn infer(v:type(z))->_; v; end; ";
    const writes = [_][]const u8{
        "x=via(1)",
        "x=fixed(1)",
        "r:=infer(1); x=r",
        "x=via(infer(1))",
        "if true then r:=via(1); x=r else x=1 end",
        "if true then r:=3; x=block r=1; via(1) end else x=2 end",
        "if true then r:=3; x=block r=r+1; via(1) end else x=2 end",
        "if true then r:=3; s:type(r):=via(1); x=s else x=2 end",
        "if true then r:type(z)? := none; r=1; x=r else x=1 end",
        "if true then r:type(z)? := none; r=1; t:type(r):=1; x=t else x=1 end",
        "if true then r:=via(1); x=r else r:=fixed(1); x=r end",
        "if true then r:=via(1); if false then x=r else t:=r; x=t end else x=infer(1) end",
        comptime blk: {
            var text: []const u8 = "x=via(1); ";
            for (0..28) |_| text = text ++ "if true then 1 else 2 end; ";
            break :blk text ++ "x=x";
        },
    };
    for (modes) |optimize| for ([_][]const u8{ "", early, "param p:type(y)=1; " }) |prefix| for (writes) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{
            definitions, prefix, "x:int? := none; ", body, "; y:type(x):=2; z:type(1):=1; answer:int:=watch(y)",
        });
        defer t.allocator.free(input);
        var program = try compile(input, .{ .optimize = optimize });
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        try expectAnswer(&program, 2);
    };
}

test "forward types preserve assignment and call diagnostics, declaration cycles and precise source positions" {
    const bad = "answer:=watch(none)";
    const message = "expected int, found none";
    const cases = [_]struct { input: []const u8, message: []const u8, at: []const u8 }{
        .{ .input = watch ++ narrowed ++ bad, .message = message, .at = "none" },
        .{ .input = watch ++ early ++ narrowed ++ bad, .message = message, .at = "none" },
        .{ .input = watch ++ "if false then watch(none) end; " ++ narrowed, .message = message, .at = "none" },
        .{ .input = watch ++ early ++ "y:type(x):=2; x:=1", .message = "cannot take type(...) of 'x'", .at = "x" },
        .{ .input = "param p:type(y)=2; fn read()->_; x; end; y:type(read()):=2; x:=1", .message = "cannot take type(...) of 'x'", .at = "x" },
        .{ .input = "param p:type(y)=2; fn read(a)->_; x; end; y:type(read(1)):=2; x:=1", .message = "cannot take type(...) of 'x'", .at = "x" },
        .{ .input = "param p:type(y)=2; fn read()->_; x; end; x:int? :=none; x=1; y:type(read()):=2", .message = "command-line parameters support", .at = "type(y)" },
        .{ .input = "param p:type(y)=2; fn empty(); end; x:int? :=none; x=1; empty(); y:type(x):=2", .message = "command-line parameters support", .at = "type(y)" },
        .{ .input = watch ++ early ++ "x:type(z)? :=none; x=1; y:type(x):=2; z:any:=1", .message = "type 'any' cannot be optional", .at = "type(z)?" },
        .{ .input = watch ++ early ++ "x:int? := none; x=1; y:type(watch(1)):=2", .message = "cyclic type dependency", .at = "watch(1)" },
        .{ .input = watch ++ early ++ "x:int? := none; x=watch(1); y:type(x):=2", .message = "cyclic type dependency", .at = "watch(1)" },
        .{ .input = watch ++ early ++ "x:int? := none; d:any:=1; x=d; y:type(x):=2; answer:int:=watch(y)", .message = "expected int, found int?", .at = "watch(y)" },
        .{ .input = watch ++ early ++ "x:int? := none; if true then x=1 else x=none end; y:type(x):=2; answer:int:=watch(y)", .message = "expected int, found int?", .at = "watch(y)" },
        .{ .input = "param p:type(y)=2; x:int? := none; x=1; y:type(z):=2; z:type(y):=2", .message = "cyclic type dependency", .at = "y" },
    };
    for (modes) |optimize| for (cases) |case| {
        var diagnostic: ?compiler.Diagnostic = null;
        const options: compiler.CompileOptions = .{ .optimize = optimize };
        try t.expectError(error.LanguageError, compiler.compile(t.allocator, case.input, "cycle.huak", options, &diagnostic));
        const d = diagnostic.?;
        errdefer std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, case.input });
        try t.expect(std.mem.startsWith(u8, d.text(), case.message));
        try t.expectEqualStrings(case.at, case.input[d.span.start..d.span.end]);
        var checked: ?compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, compiler.check(t.allocator, case.input, "cycle.huak", options, &checked));
        try t.expectEqualStrings(d.text(), checked.?.text());
        try t.expectEqualDeep(d.span, checked.?.span);
    };
}

test "template parameter visibility is independent of the first use" {
    const script = "x:=1; fn f(a,b:type(x))->type(b); b; end; ";
    const header = "fn g(w:type(f(1,2)))->int; w; end; answer:=g(2)";
    const good = [_][]const u8{
        script ++ "answer:=f(1,2)",
        "x:int:=1; fn f(a,b:type(x))->type(b); b; end; temp:=f(1,2); " ++ header,
    };
    const bad = [_][]const u8{
        script ++ header,
        script ++ "temp:=f(1,2); " ++ header,
        script ++ "if false then f(1,2) end; " ++ header,
        script ++ "v:=f.with(1); " ++ header,
        script ++ "v:fn(int,int)->int:=f; " ++ header,
        script ++ "fn h(a,b:type(f(1,2)))->int; b; end; temp:=h(1,2); fn g(w:type(h(1,2)))->int; w; end; answer:=g(2)",
    };
    for (modes) |optimize| {
        for (good) |input| {
            var program = try compile(input, .{ .optimize = optimize });
            defer program.deinit();
            try expectAnswer(&program, 2);
        }
        for (bad) |input| {
            var diagnostic: ?compiler.Diagnostic = null;
            const options: compiler.CompileOptions = .{ .optimize = optimize };
            try t.expectError(error.LanguageError, compiler.compile(t.allocator, input, "header.huak", options, &diagnostic));
            const d = diagnostic.?;
            errdefer std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, input });
            try t.expect(std.mem.startsWith(u8, d.text(), "cannot take type(...) of 'x'"));
            try t.expectEqualStrings("x", input[d.span.start..d.span.end]);
        }
    }
}

test "a later declaration cannot lend an early query its inferred globals" {
    const ordinary = "fn read()->_; x; end; ";
    const cases = [_][]const u8{
        "fn read()->_; t+x; end; if false then read() end; if true then t=1; z:type(read()):=1; x=1 end; t:=1; x:=1; y:type(read()):=2",
        "fn read()->_; x+t; end; if false then read() end; z:=block t=1; u:type(read()):=1; x=1; u end; t:=1; x:=1; y:type(read()):=2",
        ordinary ++ "z:type(read()):=1; x:=1; y:type(read()):=2",
        ordinary ++ "fn h(v:type(read()))->int; v; end; if false then h(2) end; x:=1; y:type(h(2)):=2",
        ordinary ++ "struct Box(v:type(read())) end; if false then Box(2) end; x:=1; y:type(Box(2).v):=2",
        ordinary ++ "fn f(a=read())->type(a); a; end; if false then f() end; x:=1; y:type(f()):=2",
        "fn f(a=x)->type(a); a; end; if false then f() end; x:=1; y:type(f()):=2",
        "fn f(a)->type(x); a; end; if false then f(1) end; x:=1; y:type(f(1)):=2",
        "fn f(a)->_; x; end; fn g(a)->_; f(a)+f(a); end; z:type(g(1)):=1; x:=1; y:type(g(1)):=2",
        "fn f(a,b:type(x))->type(b); b; end; if false then f(1,2) end; x:=1; y:type(f(1,2)):=2",
        "fn f(a,b:type(z),c:type(x))->type(b); b; end; z:=1; if false then f(1,2,3) end; x:=1; y:type(f(1,2,3)):=2",
    };
    for (modes) |optimize| for ([_][]const u8{ "", "param p:type(y)=2; " }) |prefix| for (cases) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ prefix, body });
        defer t.allocator.free(input);
        var diagnostic: ?compiler.Diagnostic = null;
        const options: compiler.CompileOptions = .{ .optimize = optimize };
        errdefer std.debug.print("query in {s}\n", .{input});
        try t.expectError(error.LanguageError, compiler.compile(t.allocator, input, "late.huak", options, &diagnostic));
        const d = diagnostic.?;
        try t.expect(std.mem.startsWith(u8, d.text(), "cannot take type(...) of 'x'"));
        try t.expectEqualStrings("x", input[d.span.start..d.span.end]);
    };
}

test "global annotations sharing a forward dependency resolve once" {
    var buffer: [4096]u8 = undefined;
    var input: std.Io.Writer = .fixed(&buffer);
    try input.writeAll("param p:type(x0)=5; x24:int:=0; ");
    var i: usize = 24;
    while (i != 0) : (i -= 1) try input.print("x{d}:type(x{d}+x{d}):=0; ", .{ i - 1, i, i });
    try input.writeAll("answer:=p+x0");
    for (modes) |optimize| {
        var program = try compile(input.buffered(), .{ .optimize = optimize });
        defer program.deinit();
        for (program.global_types) |kind| try t.expectEqual(bc.Type.int, kind);
        try expectAnswer(&program, 5);
    }
}

test "a header query cannot publish a provisional specialization or its defaults into an imported module" {
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !compiler.ResolvedSource {
            return .{ .name = "lib.huak", .source =
            \\export fn seed(t) -> int; t+991; end
            \\export fn read(t=seed(1)) -> int; t; end
            };
        }
    };
    const input =
        \\import "lib" as lib
        \\param p:type(y)=2
        \\n:=lib.read()
        \\x:int? := none
        \\x=n
        \\y:type(x):=2
        \\answer:=p+n
    ;
    var marker: u8 = 0;
    for (modes) |optimize| {
        var program = try compile(input, .{ .optimize = optimize, .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = Resolver.resolve } } });
        defer program.deinit();
        try t.expectEqual(bc.Type.int, program.parameters[0].kind);
        for ([_][]const u8{ "seed", "read", "<read.t default>" }) |name| {
            var count: usize = 0;
            for (program.functions) |function| {
                if (!std.mem.eql(u8, function.name, name)) continue;
                count += 1;
                try t.expectEqualStrings("lib.huak", program.modules[function.module].name);
            }
            try t.expectEqual(1, count);
        }
        try expectAnswer(&program, 994);
    }
}

test "presence derived from an inferred call keeps its lexical dependencies on every use" {
    const read = "fn read()->_; if false then n else 1 end; end; ";
    const asserted = "fn read()->int; if false then n else 1 end; end; ";
    const y = "if false then y end; ";
    const z = "if false then z end; ";
    const start = "x:int? :=none; x=read(); ";
    const tail = "y:type(x):=2; n:=1; z:type(x):=2; answer:int:=y";
    for (modes) |optimize| for ([_][]const u8{ "", y ++ z, z ++ y }) |prefix| {
        const options: compiler.CompileOptions = .{ .optimize = optimize };
        for ([_][]const u8{
            start ++ tail,
            start ++ "a:=x; y:type(a):=2; n:=1; z:type(x):=2",
            "t:=block a:int? :=none; a=read(); v:type(a):=2; v end; n:=1; y:type(t):=2; z:type(t):=2",
        }) |body| {
            const source = try std.mem.concat(t.allocator, u8, &.{ prefix, read, body });
            defer t.allocator.free(source);
            var diagnostic: ?compiler.Diagnostic = null;
            try t.expectError(error.LanguageError, compiler.compile(t.allocator, source, "proof.huak", options, &diagnostic));
            const d = diagnostic.?;
            try t.expect(std.mem.startsWith(u8, d.text(), "cannot take type(...) of 'n'"));
            try t.expectEqualStrings("n", source[d.span.start..d.span.end]);
        }
        for ([_][]const u8{
            asserted ++ start ++ tail,
            read ++ start ++ "x=1; " ++ tail,
            read ++ "x:int? :=none; x=block t:=read(); 1 end; " ++ tail,
            read ++ "x:int:=read(); " ++ tail,
            read ++ start ++ "if x==none then x=1 end; " ++ tail,
        }) |clean| {
            const input = try std.mem.concat(t.allocator, u8, &.{ prefix, clean });
            defer t.allocator.free(input);
            var program = try compile(input, options);
            defer program.deinit();
            try expectAnswer(&program, 2);
        }
    };
}
