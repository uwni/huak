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
