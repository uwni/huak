//! Tests of specialized defaults, bindings and diagnostics.
const std = @import("std");
const compilation = @import("../../compiler.zig");
const compile = compilation.compile;
const Diagnostic = compilation.Diagnostic;

test "an incompatible specialized default requires its positional prefix only" {
    const input =
        \\fn pair(a=1, b=2) -> _; [a, b]; end
        \\p := pair(3, "x")
        \\events := []
        \\fn mark(n:int) -> int; events += n; n; end
        \\fn collect(a=mark(1), b=mark(2), c=mark(3); d=mark(4), e=5) -> list
        \\    [a,b,c,d,e]
        \\end
        \\x := collect(mark(6), "x", e:"named")
        \\f: fn(int, string; e:string) -> list := collect
        \\y := f(7, "y", e:"indirect")
        \\z := collect()
        \\g := pair.with(8, "bound")
        \\q := g()
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "specialized-defaults.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try std.testing.expectEqualStrings("x", vm.getGlobal("p").?.list.get(1).string);
        try std.testing.expectEqualStrings("bound", vm.getGlobal("q").?.list.get(1).string);
        try std.testing.expectEqualStrings("indirect", vm.getGlobal("y").?.list.get(4).string);
        try std.testing.expectEqual(5, vm.getGlobal("z").?.list.get(4).int);
        const expected = [_]i64{ 6, 3, 4, 3, 4, 1, 2, 3, 4 };
        const events = vm.getGlobal("events").?.list;
        try std.testing.expectEqual(expected.len, events.len());
        for (expected, 0..) |n, i| try std.testing.expectEqual(n, events.get(i).int);
        var generated: usize = 0;
        for (program.functions) |function| {
            if (std.mem.eql(u8, function.name, "<collect.a default>")) generated += 1;
            if (std.mem.eql(u8, function.name, "collect") and function.parameters[1].is(.string)) {
                try std.testing.expectEqual(2, function.requiredPositionalCount());
                try std.testing.expectEqualStrings("e", function.requiredNamedParameter().?);
            }
        }
        try std.testing.expectEqual(1, generated);
        diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator,
            \\fn bad() -> string; "x"; end
            \\fn f(a:int=bad(), b=1) -> int; a; end
            \\answer := f(1, "x")
        , "unused-default.huak", .{ .optimize = optimize }, &diagnostic));
        try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), "expected int") != null);
    }
}

test "a hidden annotated default can refer to a global before inference" {
    const declaration = "fn f(a:int=n, b=0) -> int; a; end; ";
    const inputs = [_][]const u8{
        declaration ++ "g := f.with(4, \"x\"); n := 6; answer := g()",
        declaration ++ "g:fn(int, string) -> int := f; n := 6; answer := g(4, \"x\")",
    };
    for ([_]bool{ false, true }) |optimize| for (inputs) |input| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "forward-default.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        for (program.functions) |function| try std.testing.expect(!std.mem.eql(u8, function.name, "<f.a default>"));
        var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try std.testing.expectEqual(4, vm.getGlobal("answer").?.int);
    };

    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.LanguageError, compilation.check(std.testing.allocator,
        \\fn f(a:int=block x:type(n) := 1; x end, b=0) -> int; a; end
        \\g := f.with(4, "x")
        \\n := 6
    , "type-query.huak", .{}, &diagnostic));
    try std.testing.expect(std.mem.startsWith(u8, diagnostic.?.text(), "cannot take type(...) of 'n' before its type is known"));
}

test "specialized default diagnostics follow declaration order across expressions and literals" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "fn f(a:int=nope(), b:string=7, c=0) -> int; a; end\nx := f(2, \"a\", 4)", .message = "unknown function 'nope'" },
        .{ .input = "fn f(a:int=missing1(), b=missing2()) -> int; a; end\nx := f(2, \"a\")", .message = "unknown function 'missing1'" },
        .{ .input = "fn f(a:int=missing(), b=1/0) -> int; a; end\nx := f(2, \"a\")", .message = "unknown function 'missing'" },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.input, "bad-defaults.huak", .{}, &diagnostic));
        try std.testing.expectEqual(11, diagnostic.?.span.start);
        try std.testing.expect(std.mem.startsWith(u8, diagnostic.?.text(), case.message));
    }
}

test "type query in a defaulted template grows only its temporary local tables" {
    // The query clones the parameter and grows both the type list and symbol
    // map. The only local in either executable body is the parameter itself.
    const input =
        \\fn keep(x=4) -> type(block
        \\    a1:=x; a2:=a1; a3:=a2; a4:=a3; a5:=a4
        \\    a6:=a5; a7:=a6; a8:=a7; a9:=a8; a10:=a9
        \\    a11:=a10; a12:=a11; a13:=a12; a14:=a13; a15:=a14
        \\    a16:=a15; a17:=a16; a18:=a17; a19:=a18; a20:=a19
        \\    a20
        \\end)
        \\    x
        \\end
        \\first := keep()
        \\second := keep("ok")
    ;
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, input, "query-locals.huak", .{}, &diagnostic);
    defer program.deinit();
    for (program.functions) |function| {
        if (!std.mem.eql(u8, function.name, "keep")) continue;
        try std.testing.expectEqual(1, function.local_types.len);
        try std.testing.expect(function.result.eql(function.local_types[0]));
    }
    var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try std.testing.expectEqual(4, vm.getGlobal("first").?.int);
    try std.testing.expectEqualStrings("ok", vm.getGlobal("second").?.string);
}

test "nested specializations preserve default indices, locals and source locations across modules" {
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !compilation.ResolvedSource {
            return .{ .name = "library.huak", .source =
            \\fn identity(x) -> type(x); x; end
            \\export fn pick(a:int=identity(1), b=0, c:int=block tmp:=identity(5); tmp+1 end; d:string=identity("ok")) -> list
            \\    [a,b,c,d]
            \\end
            };
        }
    };
    var marker: u8 = 0;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator,
            \\import "library" as lib
            \\g := lib.pick.with(4, "x")
            \\bound := g()
            \\direct := lib.pick()
        , "nested-defaults.huak", .{ .optimize = optimize, .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = Resolver.resolve } } }, &diagnostic);
        defer program.deinit();
        var count: usize = 0;
        for (program.functions) |function| {
            if (!std.mem.eql(u8, function.name, "pick")) continue;
            count += 1;
            try std.testing.expectEqualStrings("library.huak", program.modules[function.module].name);
            const defaults = function.default_functions;
            try std.testing.expectEqual(4, defaults.len);
            try std.testing.expectEqual(function.parameters[1].is(.string), defaults[0] == null);
            if (defaults[0]) |id| try std.testing.expectEqualStrings("<pick.a default>", program.functions[id].name);
            try std.testing.expectEqual(null, defaults[1]);
            const c = program.functions[defaults[2].?];
            try std.testing.expectEqualStrings("<pick.c default>", c.name);
            try std.testing.expectEqualStrings("<pick.d default>", program.functions[defaults[3].?].name);
            try std.testing.expectEqual(function.module, c.module);
            try std.testing.expect(c.local_types.len > 0);
            const location = c.location(0);
            try std.testing.expectEqual(c.module, location.module);
            try std.testing.expect(location.span.start >= c.span.start and location.span.end <= c.span.end);
        }
        try std.testing.expectEqual(2, count);
        var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const bound = vm.getGlobal("bound").?.list;
        const direct = vm.getGlobal("direct").?.list;
        try std.testing.expectEqual(4, bound.get(0).int);
        try std.testing.expectEqualStrings("x", bound.get(1).string);
        try std.testing.expectEqual(1, direct.get(0).int);
        try std.testing.expectEqual(0, direct.get(1).int);
        for ([_]@TypeOf(bound){ bound, direct }) |values| {
            try std.testing.expectEqual(6, values.get(2).int);
            try std.testing.expectEqualStrings("ok", values.get(3).string);
        }
    }
}

test "unavailable defaults retain neither payload arrays nor expression immediates" {
    const input =
        \\fn choose(; a:int, b:int) -> int; a+b; end
        \\fn discard(a:dict={"unused":["literal"]}, b:int=block
        \\    hidden := "hidden body"
        \\    cb := choose
        \\    cb(b:231, a:45)+choose(b:7, a:5)
        \\end, c=["rejected"]; d={"hidden":[0]}) -> int; b; end
        \\answer := discard({}, 12, true, d:1)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        errdefer if (diagnostic) |d| std.debug.print("{s} at {d}\n", .{ d.text(), d.span.start });
        var program = try compile(std.testing.allocator, input, "discarded.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try std.testing.expectEqual(0, program.argument_names.len);
        try std.testing.expectEqual(0, program.argument_bindings.len);
        for (program.constants) |value| switch (value) {
            .string, .list, .dict, .function => return error.UnusedConstant,
            .int => |n| try std.testing.expect(n == 12 or n == 1),
            else => {},
        };
        for (program.functions) |function| {
            try std.testing.expectEqual(0, function.defaults.len);
            try std.testing.expectEqual(0, function.default_functions.len);
            try std.testing.expect(!std.mem.endsWith(u8, function.name, " default>"));
        }
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(12, machine.getGlobal("answer").?.int);
    }
}

fn exercisePublishedDefaults(allocator: std.mem.Allocator, optimize: bool) !void {
    const input =
        \\fn mark(; a:int, b:int) -> int; a+b; end
        \\fn id(x) -> type(x); x; end
        \\fn read(a:dict={"key":["kept"]}, b=block
        \\    cb := mark
        \\    bound := id.with(17)
        \\    cb(b:1,a:2) + mark(b:3,a:4) + bound()
        \\end, c=0) -> list; [a,b,c]; end
        \\hidden := read({}, 9, "rejected")
        \\as_int := read()
        \\other := read()
        \\as_float:fn(dict=_, float=_, int=_) -> list := read
        \\converted := as_float()
        \\nested := as_int[0]["key"]
        \\nested += "unique"
    ;
    var diagnostic: ?Diagnostic = null;
    errdefer if (diagnostic) |d| std.debug.print("{s} at {d}\n", .{ d.text(), d.span.start });
    var program = try compile(allocator, input, "kept.huak", .{ .optimize = optimize }, &diagnostic);
    defer program.deinit();
    try std.testing.expectEqual(1, program.argument_names.len);
    try std.testing.expectEqual(1, program.argument_bindings.len);
    var machine = try @import("../../Machine.zig").init(allocator, &program, .{}, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    try std.testing.expectEqual(9, machine.getGlobal("hidden").?.list.get(1).int);
    try std.testing.expectEqual(27, machine.getGlobal("as_int").?.list.get(1).int);
    try std.testing.expectEqual(27.0, machine.getGlobal("converted").?.list.get(1).number);
    const other = machine.getGlobal("other").?.list.get(0).dict.entries.get("key").?.list;
    try std.testing.expectEqual(1, other.len());
    try std.testing.expectEqualStrings("kept", other.get(0).string);
    try std.testing.expectEqual(2, machine.getGlobal("nested").?.list.len());
}

test "deferred defaults publish only accepted bodies and share immutable slots across result conversions" {
    for ([_]bool{ false, true }) |optimize| try exercisePublishedDefaults(std.testing.allocator, optimize);
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), exercisePublishedDefaults, .{false});
}

test "unary constant failures retain their arithmetic cause and exact source" {
    const expression = "-(-9223372036854775808)";
    const cases = [_][]const u8{
        "param n=" ++ expression,
        "fn f(n:int=" ++ expression ++ ") -> int; n; end",
        "fn f(n=" ++ expression ++ ") -> int; 1; end; f(2)",
    };
    for (cases) |input| for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "sign.huak", .{ .optimize = optimize }, &diagnostic));
        const detail = diagnostic.?;
        try std.testing.expectEqualStrings("invalid constant parameter default: Overflow", detail.text());
        try std.testing.expectEqualStrings(expression, input[detail.span.start..detail.span.end]);
    };
}

test "an executable dependency can reenter another specialization's default during publication" {
    const inputs = [_][]const u8{
        "fn b(z) -> int; if z==0 then 7 else a() end; end; fn a(x=b(0)) -> int; x; end; q:type(b(1)):=0; answer:=a()",
        "fn b(z) -> int; if z==0 then 7 else a(1) end; end; fn a(q,x=b(0)) -> int; x; end; t:type(b(1)):=0; answer:=a(\"s\")",
    };
    for ([_]bool{ false, true }) |optimize| for (inputs) |input| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "cycle.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var target: ?u32 = null;
        var bodies: usize = 0;
        for (program.functions) |f| {
            if (std.mem.eql(u8, f.name, "<a.x default>")) bodies += 1;
            if (!std.mem.eql(u8, f.name, "a")) continue;
            const index = f.default_functions[f.parameters.len - 1].?;
            if (target) |id| try std.testing.expectEqual(id, index);
            target = index;
        }
        try std.testing.expectEqual(1, bodies);
        try std.testing.expectEqualStrings("<a.x default>", program.functions[target.?].name);
        var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try std.testing.expectEqual(7, vm.getGlobal("answer").?.int);
    };
}

test "default inference propagates pending global reads through headers, wrappers and function values" {
    const forms = [_][]const u8{
        "fn read(i:int)->_; n; end; fn f(a:int=read(0),b=0)->int; a; end; ",
        "fn read(i)->_; n; end; fn f(a:int=read(0),b=0)->int; a; end; ",
        "fn read(i)->int; n; end; fn f(a:int=read(0),b=0)->int; a; end; ",
        "fn read(i:int)->_; n; end; fn f(a:int=block cb:=read; cb(0) end,b=0)->int; a; end; ",
        "fn read(i)->_; n; end; fn f(a:int=block cb:=read.with(0); cb() end,b=0)->int; a; end; ",
        "fn read(i)->_; n; end; fn ask(i:int)->_; read(i); end; fn f(a:int=ask(0),b=0)->int; a; end; ",
        "fn read(i)->_; n; end; fn ask(i)->type(read(i)); read(i); end; fn f(a:int=ask(0),b=0)->int; a; end; ",
    };
    const hidden = "g:=f.with(4,\"x\"); ";
    for ([_]bool{ false, true }) |optimize| for (forms) |defs| {
        var reference: ?Diagnostic = null;
        for ([_][]const u8{
            "n:=\"bad\"; answer:=f()",
            hidden ++ "n:=\"bad\"; answer:=f()",
            "cb:fn(int=_,int=_)->int:=f; n:=\"bad\"; answer:=cb()",
        }) |tail| {
            const source = try std.mem.concat(std.testing.allocator, u8, &.{ defs, tail });
            defer std.testing.allocator.free(source);
            var diagnostic: ?Diagnostic = null;
            try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, source, "probe.huak", .{ .optimize = optimize }, &diagnostic));
            try std.testing.expectEqualStrings("expected int, found string", diagnostic.?.text());
            if (reference) |d| try std.testing.expectEqualDeep(d.span, diagnostic.?.span);
            reference = diagnostic;
        }
        for ([_][]const u8{ "n:=6", "n:any:=\"bad\"", "n:=[\"bad\"][0]" }, 0..) |decl, i| {
            const source = try std.mem.concat(std.testing.allocator, u8, &.{ defs, hidden, decl, "; answer:=f()" });
            defer std.testing.allocator.free(source);
            var diagnostic: ?Diagnostic = null;
            var program = try compile(std.testing.allocator, source, "dynamic.huak", .{ .optimize = optimize }, &diagnostic);
            defer program.deinit();
            var vm = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
            defer vm.deinit();
            if (i == 0) {
                _ = try vm.execute(&.{});
                try std.testing.expectEqual(6, vm.getGlobal("answer").?.int);
            } else try std.testing.expectError(error.RuntimeFailed, vm.execute(&.{}));
        }
    };
}

test "postponing a typed default still checks the expression before later parameters" {
    const head = "fn f(a:int=block ";
    const tail = " end,b:int=true,c=0)->int; a; end; answer:=f(4,5,1); n:=6";
    const direct = head ++ "n; \"bad\"" ++ tail;
    const cases = [_][]const u8{
        direct,
        head ++ "t:=n; x:int:=\"bad\"; t" ++ tail,
        "fn read()->_; n; end; " ++ head ++ "read(); \"bad\"" ++ tail,
        head ++ "n; x:type(n):=1; x" ++ tail,
        "fn read(i:int)->_; n; end; " ++ head ++ "read(\"bad\")" ++ tail,
        "fn read(i:int)->_; n; end; " ++ head ++ "cb:=read; cb(\"bad\")" ++ tail,
    };
    for ([_]bool{ false, true }) |optimize| for (cases, 0..) |input, i| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "default.huak", .{ .optimize = optimize }, &diagnostic));
        const d = diagnostic.?;
        const message = if (i == 3) "cannot take type(...) of 'n'" else "expected int, found string";
        try std.testing.expect(std.mem.startsWith(u8, d.text(), message));
        if (i == 3) try std.testing.expectEqualStrings("n", input[d.span.start..d.span.end]);
    };
}
