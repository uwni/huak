//! Requirements carried by initial types, optional proofs and returned values.
const std = @import("std");
const t = std.testing;
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");

fn verify(input: []const u8, comptime used: bool) !void {
    for ([_]bool{ false, true }) |optimize| {
        const options: compiler.CompileOptions = .{ .optimize = optimize };
        var diagnostic: ?compiler.Diagnostic = null;
        errdefer std.debug.print("{s} in {s}\n", .{ if (diagnostic) |d| d.text() else "unexpected result", input });
        if (used) {
            try t.expectError(error.LanguageError, compiler.check(t.allocator, input, "result.huak", options, &diagnostic));
            const d = diagnostic.?;
            try t.expectEqualStrings("cannot take type(...) of 'n' before its type is known; add an explicit type annotation", d.text());
            try t.expectEqualStrings("n", input[d.span.start..d.span.end]);
            continue;
        }
        var program = try compiler.compile(t.allocator, input, "result.huak", options, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(2, vm.getGlobal("answer").?.int);
    }
}

test "inferred results track definitions and surviving optional proofs" {
    const prefix = "expand_block wrap()->int; ...; end; expand_block tail(); ...; end; fn take(a:int)->int; a; end; ";
    const tail = "):=2; n:=1; answer:=y";
    inline for (.{ false, true }) |used| {
        const bodies = if (used) [_][]const u8{
            "a:=n; a=1; a",
            "a:=1; a=block return n end; 1",
            "a:int? :=none; b:=1; b=block a=n; 1 end; a",
            "wrap() do return n end",
            "tail() do n end",
            "take(n)",
            "if false then a:type(n):=1 end; 1",
            "for i in 1:n do return i end; 1",
            "if false then n=1 end; n",
        } else [_][]const u8{
            "a:=1; if false then a=n end; a",
            "a:int:=1; a=block b:=n; b end; a",
            "if false then n=2 end; 1",
            "a:int? :=none; a=n; a=1; a",
            "wrap() do n end",
            "wrap() do a:=1; a=n; a end",
            "tail() do a:=1; a=n; a end",
        };
        for (bodies) |body| inline for (.{ false, true }) |template| {
            const head = if (template) "fn f(v)->_; " else "fn f()->_; ";
            const query = if (template) "; end; y:type(f(1)" else "; end; y:type(f()";
            const input = try std.mem.concat(t.allocator, u8, &.{ prefix, head, body, query, tail });
            defer t.allocator.free(input);
            try verify(input, used);
        };
    }
}

test "script projection and ordinary stores agree on the enclosing result" {
    const head = "fn read()->_; if false then n else 1 end; end; x:=block a:=1; a=read(); a end; ";
    const tail = "y:type(x):=2; n:=1; answer:=y";
    try verify(head ++ tail, false);
    try verify("if false then y end; " ++ head ++ tail, false);
    try verify("param p:type(y)=1; " ++ head ++ tail, false);
    try verify("fn f()->_; if false then n+=1; n[0]=2 end; for i in n do return i end; 1; end; y:type(f()):=2; n:=[1]; answer:=y", false);
    try verify("fn f(v)->_; a:=n; a+=v; for i in n do end; 1; end; y:type(f(1)):=2; n:=[1]; answer:=y", false);
}

test "an already lowered global carries requirements only when its type is consumed" {
    const head = "fn read()->_; if false then n else 1 end; end; g:=read(); ";
    const tail = " end; y:type(x):=2; n:=1; answer:=y";
    const early = "if false then y end; ";
    inline for (.{ head, early ++ head, head ++ early }) |prefix| {
        try verify(prefix ++ "x:=block g; a:=1; a=g; a" ++ tail, false);
        try verify(prefix ++ "x:=block t:int? :=none; t=g; t=1; t" ++ tail, false);
        try verify(prefix ++ "x:=block t:int? :=none; t=g; t" ++ tail, true);
        try verify(prefix ++ "x:=block a:=g; a" ++ tail, true);
    }
    const alias = "fn read(a:int)->_; n; end; fn base()->int; 1; end; g:=read; ";
    inline for (.{ alias, early ++ alias, alias ++ early }) |prefix|
        try verify(prefix ++ "x:=block mixfix(g) see _ in unary; base()" ++ tail, false);
}
