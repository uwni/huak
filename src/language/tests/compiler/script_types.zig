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

test "calls and function values use the final inferred signature at the first consumer" {
    const read = "fn read()->_; n; end; ";
    const bad = "n:=\"bad\"; ";
    const call = "if false then t:int:=read() end; ";
    const assign = "cb:fn()->int:=read; ";
    const callback = "fn use(f:fn()->int)->int; f(); end; if false then use(read) end; ";
    const kind = "expected int, found string";
    const signature = "expected fn() -> int, found fn() -> string";
    try reject(read ++ call ++ bad, kind, "read()");
    try reject(read ++ bad ++ call, kind, "read()");
    try reject(read ++ assign ++ bad, signature, "read");
    try reject(read ++ callback ++ bad, signature, "read");
    try reject(read ++ "answer:int:=read(); " ++ bad, kind, "read()");
    try reject("fn read(x)->_; n; end; if false then t:int:=read(0) end; " ++ bad, kind, "read(0)");
    try reject("x=1; z:=x; x:type(1):=2; y:type(z):=\"bad\"", kind, "\"bad\"");
    try reject("if false then x=\"bad\" end; x:type(1):=1", kind, "\"bad\"");
    try check(read ++ assign ++ call ++ "n:=2; y:type(cb()):=cb(); answer:=y", 2);
    try check(read ++ call ++ "n:any:=\"bad\"; y:=1; answer:=y", 1);
}

test "a forward type is available before value initialization without moving a load" {
    const source = "fn read()->_; n; end; answer:int:=read(); n:=5";
    for (modes) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, source, "read.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try t.expectEqualStrings("variable 'n' is used before initialization", machine.failure.?.text());
        const span = machine.failure.?.diagnostic.span;
        try t.expectEqualStrings("n", source[span.start..span.end]);
    }
}

test "forward results choose conversions and template arguments before lowering numeric operations" {
    const read = "fn read()->_; n; end; ";
    const later = "n:=1.5; y:type(a):=1.2";
    const cases = [_]struct { source: []const u8, bits: u64 }{
        .{ .source = read ++ "fn plus(x)->_; x+1; end; a:=plus(if false then read() else 9223372036854775807 end); " ++ later, .bits = 0x43e0000000000000 },
        .{ .source = read ++ "a:=block t:=if false then read() else 9007199254740993 end; t+1 end; " ++ later, .bits = 0x4340000000000000 },
        .{ .source = "x=1; z:=x; x:type(1.0):=2; y:type(z):=9007199254740993; a:=y", .bits = 0x4340000000000000 },
    };
    for (modes) |optimize| for ([_][]const u8{ "", param }) |prefix| for (cases) |case| {
        const source = try std.mem.concat(t.allocator, u8, &.{ prefix, case.source });
        defer t.allocator.free(source);
        var diagnostic: ?compiler.Diagnostic = null;
        errdefer std.debug.print("numeric conversion in {s}\n", .{source});
        var program = try compiler.compile(t.allocator, source, "numbers.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try t.expectEqual(bc.Type.number, global(&program, "a"));
        var machine = try Machine.init(t.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try t.expectEqual(case.bits, @as(u64, @bitCast(machine.getGlobal("a").?.number)));
    };
}

test "discarded reads cannot impose a lexical requirement on a later result" {
    const body = "fn read()->_; n; end; x:=block if false then t:=read() end; 1 end; y:type(x):=2; n:=1; answer:=y";
    try check(body, 2);
    try check(param ++ body, 2);
    const used = "fn read()->_; n; end; x:=block f:=read; f end; y:type(x()):=2; n:=1";
    const message = "cannot take type(...) of 'n' before its type is known; add an explicit type annotation";
    try reject(used, message, "n");
    try check("fn f()->_; if false then n end; a:=n; 1 end; y:type(f()):=2; n:=1; answer:=y", 2);
    try reject("fn f(x)->_; block a:=n; if false then return a end; 1 end; 1 end; y:type(f(0)):=2; n:=1", message, "n");
    const head = "fn read()->_; n; end; ";
    try reject(head ++ "z:=block f:=read; t:type(f()):=1; t end; n:=1", message, "n");
    try reject(head ++ "for i in 1:(if false then read() else 2 end) do t:type(i):=2 end; n:=1", message, "n");
    try check(head ++ "z:=block x:=block read; 1 end; t:type(x):=2; t end; n:=1; y:=2; answer:=z", 2);
    try reject(param ++ used, message, "n");
    try reject("fn read()->_; n; end; n:=read()", "recursive function 'read' with inferred return type '_' requires an explicit return type", "read()");
}

test "record fields are demanded by uses of the constructed value" {
    const box = "struct Box(v:type(y)) end; ";
    const tail = " end; y:type(x):=2; answer:=y";
    try check(box ++ "x:=block t:=Box(2); 1" ++ tail, 2);
    try check(box ++ "x:=block Box(2); 1" ++ tail, 2);
    try reject(box ++ "x:=block Box(\"bad\"); 1" ++ tail, "expected int, found string", "\"bad\"");
    try reject(box ++ "x:=block t:=Box(2); t.v" ++ tail, "cyclic type dependency in fields of 'Box'", "Box(2)");
}

test "the binding at a write belongs to its expansion and insertion" {
    const cases = [_][]const u8{
        "expand_block wrap(a:int); ...; 0; end; wrap(1) do x=a end; x:=1; ",
        "expand_block set(a:type(1)); ...; x=a; end; x:int? := none; set(5) do end; ",
        "fn via(n:int)->int; n; end; expand_block set(a:type(1)?); ...; a=via(1); x=a; end; x:int? :=none; set(none) do end; ",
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

test "writes reach a query through surviving branches and reads before overwrite" {
    const definitions = watch ++ "fn via(v:int)->int; v; end; ";
    const cases = [_][]const u8{
        "x:int? := none; block x=watch(2); x=via(1) end; ",
        "x:int? := none; if true then x=watch(2); x=via(1) else x=2 end; ",
        "x:int? := none; if true then x=watch(2); if true then x=via(1) else x=via(2) end else x=1 end; ",
        "x:=block t:=1; t=watch(2); t=1; t end; ",
        "x:=block t:=via(1); t=watch(2); t end; ",
        "x:=block t:=via(1); t=block v:=watch(2); v end; t end; ",
        "a:int? :=none; a=watch(2); x:=block a; 1 end; ",
        "x:=block a:int? :=none; a=watch(2); a=via(1); a end; ",
        "x:=block a:type(1)? :=none; a=watch(2); a=via(1); a end; ",
        "x:=block l:=[0]; l+=watch(1); 1 end; ",
        "x:=block l:=[0]; l[0]=watch(1); 1 end; ",
    };
    for ([_][]const u8{ "", early, param }) |prefix| for (cases) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ definitions, prefix, body, "y:type(x):=2; answer:int:=y" });
        defer t.allocator.free(input);
        try check(input, 2);
    };
    const cycles = [_][]const u8{
        "x:int? :=none; block x=via(1); x=watch(2) end; ",
        "x:int? :=none; if true then x=watch(2); x=via(x) else x=1 end; ",
        "x:int? :=none; if true then x=watch(2); if true then x=via(1) end else x=1 end; ",
        "x:=block t:=watch(2); t=via(1); t end; ",
        "x:=block t:int? :=none; t=watch(2); t=via(t); t end; ",
    };
    for (cycles) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ definitions, early, body, "y:type(x):=2; answer:int:=y" });
        defer t.allocator.free(input);
        try reject(input, "cyclic type dependency in signature of 'watch'", "watch(2)");
    }
}

test "a nested type query inherits only previously established globals" {
    const good = "z:=block x=1; t:type(x):=1; t end; x:=1; y:type(z):=2; answer:int:=y";
    const bad = "z:=block t:type(x):=1; x=1; t end; x:=1; y:type(z):=2";
    try check(good, 2);
    try check(param ++ good, 2);
    try check(param ++ "x:int? :=none; x=1; z:=block t:type(x):=2; t end; y:type(z):=2; answer:int:=y", 2);
    try reject(watch ++ early ++ "x:int? :=none; x=1; z:=block t:type(x):=2; t end; y:type(z):=none; answer:=y", "expected int, found none", "none");
    try check(param ++ "fn read()->_; x; end; z:=block x=1; read() end; x:=1; y:type(z):=2; answer:int:=y", 2);
    try check(param ++ "fn read()->_; x; end; fn via(v)->_; v; end; z:=block x=via(1); read() end; x:=1; y:type(z):=2; answer:int:=y", 2);
    const message = "cannot take type(...) of 'x' before its type is known; add an explicit type annotation";
    try reject(bad, message, "x");
    try reject(param ++ bad, message, "x");
}

test "query contexts validate declaration placement before suppressing publication" {
    try reject("x:type(block param p:int=1; 1 end):=2", "param declarations must be at script top level", "param p:int=1");
    try reject("x:type(block export import math.sin; 1 end):=2", "export declarations must be at script top level", "export import math.sin");
}

test "the first completed store determines the type of an inferred global" {
    for (modes) |optimize| for ([_][]const u8{
        "x=1.0; x=2; x:=3; answer:float:=x",
        "x=block x=1.0; 2 end; x:=3; answer:float:=x",
        "x=block x=1.0; 2 end; x:=3.0; answer:float:=x",
        "param p:type(y)=2; x=block x=1.0; 2 end; x:=3; y:type(x):=1.0; answer:float:=x",
    }) |input| {
        var diagnostic: ?compiler.Diagnostic = null;
        errdefer if (diagnostic) |d| std.debug.print("{s} at {d} in {s}\n", .{ d.text(), d.span.start, input });
        var program = try compiler.compile(t.allocator, input, "nested.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try t.expectEqual(bc.Type.number, global(&program, "x"));
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(3.0, vm.getGlobal("answer").?.number);
    };
}

test "stores and declarations invalidate proofs on the path where they execute" {
    const prefix = "fn f()->int; t:int? :=1; ";
    const suffix = "; end; answer:=f()";
    const bad = [_][]const u8{
        "if t!=none and block t=none; true end then t else 0 end",
        "if t==none or block t=none; false end then 0 else t end",
        "if not (t==none or block t=none; false end) then t else 0 end",
    };
    for (bad) |body| {
        const input = try std.mem.concat(t.allocator, u8, &.{ prefix, body, suffix });
        defer t.allocator.free(input);
        try reject(input, "expected int, found int?", body);
    }
    try check(prefix ++ "if t!=none and block a:=1; a!=0 end then t else 0 end; end; y:=1; answer:=f()+y", 2);
    try reject("x=1; x:int? :=none; answer:int:=x", "expected int, found int?", "x");
    for (modes) |optimize| for ([_][]const u8{ "", watch ++ early }) |before| {
        const input = try std.mem.concat(t.allocator, u8, &.{ before, "x=1; x:type(1)? :=none; y:type(x):=none; answer:=y" });
        defer t.allocator.free(input);
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, input, "clear.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try t.expect(global(&program, "y").isOptional());
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expect(vm.getGlobal("answer").? == .none);
    };
}

test "a forward optional guard records the binding before its declaration has a type" {
    const nested = "fn opt()->int?; none; end; x=block x=opt(); 2 end; y:type(x):=2; x:=none; answer:int:=y";
    try check(nested, 2);
    try check(param ++ nested, 2);
    const bodies = [_][]const u8{
        "x:type(1)? :=1; z:int? :=none; if x!=none then z=x else z=2 end; ",
        "fn seed()->int?; 1; end; x:=seed(); z:int? :=none; if none!=x and x>0 then z=x else z=2 end; ",
        "x:type(1)? :=1; z:int? :=none; if x==none or x<0 then z=2 else z=x end; ",
        "x:type(1)? :=1; z:int? :=none; if not (x==none) then a:=x; z=a else z=2 end; ",
        "x:type(1)? :=none; z:int? :=none; block x=1; z=x end; ",
    };
    for ([_][]const u8{ "", param, watch ++ early }) |prefix| for (bodies) |body| {
        const good = try std.mem.concat(t.allocator, u8, &.{ prefix, body, "y:type(z):=2; answer:int:=y" });
        defer t.allocator.free(good);
        try check(good, 2);
        const bad = try std.mem.concat(t.allocator, u8, &.{ prefix, body, "y:type(z):=none" });
        defer t.allocator.free(bad);
        try reject(bad, "expected int, found none", "none");
    };
}

test "a discarded result preserves calls and runtime writes" {
    try check("hits:=0; fn watch(n:type(y))->int; hits=hits+1; 4; end; " ++ early ++
        "x:=block t:=1; t=watch(2); t=1; t end; y:type(x):=1; answer:=hits+y", 2);
}
