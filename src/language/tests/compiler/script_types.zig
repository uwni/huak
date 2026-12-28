//! Semantic dependencies cross scopes, expansions and script statements.
const std = @import("std");
const t = std.testing;
const compiler = @import("../../compiler.zig");
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const global = @import("testing.zig").testGlobalType;
const modes = [_]bool{ false, true };
const watch = "fn watch(n:type(y))->int; 4; end; ";
const early = "if false then watch(0) end; ";
const param = "param p:type(y)=1; ";

fn check(input: []const u8, answer: i64) !void {
    for (modes) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        errdefer if (diagnostic) |d| std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, input });
        var program = try compiler.compile(t.allocator, input, "script.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try t.expectEqual(bc.Type.int, global(&program, "y"));
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try t.expectEqual(answer, machine.getGlobal("answer").?.int);
    }
}

fn reject(input: []const u8, message: []const u8, location: []const u8) !void {
    for (modes) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        const options: compiler.CompileOptions = .{ .optimize = optimize };
        errdefer std.debug.print("expected failure in {s}\n", .{input});
        try t.expectError(error.LanguageError, compiler.compile(t.allocator, input, "bad.huak", options, &diagnostic));
        const d = diagnostic.?;
        errdefer std.debug.print("{s} at {d}\n", .{ d.text(), d.span.start });
        try t.expectEqualStrings(message, d.text());
        try t.expectEqualStrings(location, input[d.span.start..d.span.end]);
        var checked: ?compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, compiler.check(t.allocator, input, "bad.huak", options, &checked));
        try t.expectEqualStrings(checked.?.text(), d.text());
        try t.expectEqualDeep(checked.?.span, d.span);
    }
}

test "the binding at a write belongs to its expansion and insertion" {
    const cases = [_][]const u8{
        "expand_block wrap(a:int); ...; 0; end; wrap(1) do x=a end; x:=1; ",
        "expand_block set(a:type(1)); ...; x=a; end; x:int? := none; set(5) do end; ",
        "fn id(v:int)->int; v; end; expand_block wrap(a:fn(int)->int); ...; x=a(1); 0; end; wrap(id) do 2 end; x:=1; ",
        "expand_block wrap(); ...; x=k; 0; end; k:=1; wrap() do 2 end; x:=1; ",
        "k:=1; wrap() do 2 end; x:=1; expand_block wrap(); ...; x=k; 0; end; ",
        "expand_block wrap(a:type(1)); ...; x=tmp; 0; end; wrap(1) do tmp:=a end; x:=1; ",
    };
    for ([_][]const u8{ "", param, watch ++ early }) |prefix| for (cases) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ prefix, body, "y:type(x):=2; answer:int:=y" });
        defer t.allocator.free(input);
        try check(input, 2);
    };
}

test "script statements preserve first writes inside blocks and loop variable types" {
    const cases = [_][]const u8{
        "z:=block x=1; 1 end; x:=2; y:type(z):=2; answer:int:=y",
        "z:=block x=1; x end; x:=2; y:type(z):=2; answer:int:=y",
        "z:=block x=1; x=x+1; x end; x:=2; y:type(x):=2; answer:int:=y",
        "fn via(v:int)->type(v); v; end; for i in via(1):3 do x=i end; x:=1; y:type(x):=2; answer:int:=y",
        "fn via(v:int)->type(v); v; end; block for i in via(1):3 do x=i end end; x:=1; y:type(x):=2; answer:int:=y",
    };
    for ([_][]const u8{ "", param, watch ++ early }) |prefix| for (cases) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ prefix, body });
        defer t.allocator.free(input);
        try check(input, 2);
    };
    try reject(watch ++ early ++ "fn via(v:int)->type(v); v; end; for i in via(1):3 do x=i end; x:=1; y:type(x):=\"bad\"; answer:=y", "expected int, found string", "\"bad\"");
}

test "capturing a function does not freeze its unfinished inferred result" {
    const forms = [_][]const u8{
        "fn read()->_; x; end; f:=read; ",
        "fn read(n)->_; x; end; f:=read.with(1); ",
        "fn read(n:int)->_; x; end; f:=read.with(1); ",
        "fn read()->_; x; end; fn source()->_; read(); end; f:=source; ",
        "fn read()->_; x; end; a:=read; f:=a; ",
    };
    for (forms) |form| for ([_][]const u8{ "", early, param }) |prefix| {
        const input = try std.mem.concat(t.allocator, u8, &.{ watch, prefix, form, "x:=1; y:type(f()):=2; answer:=y" });
        defer t.allocator.free(input);
        try check(input, 2);
        const bad = try std.mem.concat(t.allocator, u8, &.{ watch, prefix, form, "x:=1; y:type(f()):=\"bad\"; answer:=y" });
        defer t.allocator.free(bad);
        try reject(bad, "expected int, found string", "\"bad\"");
    };
    try check(watch ++ "fn read()->_; x; end; f:=read; " ++ early ++ "x:=1; y:type(f()):=2; answer:=y", 2);
}

test "inferred function values preserve actual any and reject premature type queries" {
    const declaration = watch ++ "fn read()->_; x; end; f:=read; ";
    for (modes) |optimize| {
        const input = declaration ++ early ++ "x:any:=1; y:type(f()):=\"ok\"; answer:=y";
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, input, "any.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try t.expectEqual(bc.Type.any, global(&program, "y"));
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try t.expectEqualStrings("ok", machine.getGlobal("answer").?.string);
    }
    const message = "cannot take type(...) of 'x' before its type is known; add an explicit type annotation";
    try reject(declaration ++ "y:type(f()):=2; x:=1", message, "x");
    try reject(declaration ++ early ++ "y:type(f()):=2; x:=1", message, "x");
    try reject(declaration ++ early ++ "z:type(f()):=2; x:=1; y:type(f()):=2", message, "x");
}

test "only the values reaching a write contribute to its type" {
    const head = watch ++ early ++ "fn via(v:int)->type(v); v; end; x:int? := none; ";
    const bodies = [_][]const u8{
        "if true then watch(2); x=via(1) else x=1 end; ",
        "if true then t:=watch(2); x=via(1) else x=1 end; ",
        "if watch(2)>0 then x=via(1) else x=1 end; ",
        "if true then a:=watch(2); b:=a; if b>0 then x=via(1) else x=2 end else x=1 end; ",
        "x=block t:=watch(2); via(1) end; ",
        "x=block t:int:=watch(2); t end; ",
        "x=block t:=via(1); u:=t; u end; ",
        "x=block t:=via(1); u:type(t):=1; u end; ",
        "x=block t:=via(1); u:type(block q:=t; q end):=1; u end; ",
        "other:int? := none; if true then other=watch(2); x=via(1) else x=1 end; ",
        "if true then other=watch(2); x=via(1) else x=1 end; other:=0; ",
    };
    for (bodies) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ head, body, "y:type(x):=2; answer:int:=y" });
        defer t.allocator.free(input);
        try check(input, 2);
    }
    try reject(head ++ "x=block a:=watch(2); b:=a; b end; y:type(x):=2", "cyclic type dependency in signature of 'watch'", "watch(2)");
    try reject(param ++ "z:type(1):=block x=1; \"bad\" end; x:=2; y:type(x):=2", "expected int, found string", "block x=1; \"bad\" end");
}
