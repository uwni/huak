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
