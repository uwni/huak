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

test "only a surviving presence proof needs the sources of a conversion" {
    const head = "fn read()->_; if false then n else 1 end; end; ";
    inline for (.{ "", "if false then y end; ", "param p:type(block y;1 end)=1; " }) |prefix| {
        try verify("fn maybe()->_; if false then n else none end; end; " ++ prefix ++
            "t:int? :=none; t=maybe(); y:type(t):=none; n:=1; answer:=2", false);
        const integer = head ++ prefix ++ "t:int? :=none; t=int(read()); ";
        try verify(integer ++ "y:type(t):=2; n:=1; answer:=2", true);
        try verify(head ++ prefix ++ "t:bool? :=none; t=read()>0; t=true; y:type(t):=true; n:=1; answer:=2", false);
        try verify(head ++ prefix ++ "t:bool? :=none; t=read()>0; y:type(t):=true; n:=1; answer:=2", true);
    }
}

test "a callback invalidates a global before the callback signature is needed" {
    const head = "fn watch(p:vec2,n:type(y)=none)->vec2; p; end; t:int? :=none; t=1; ";
    try verify(head ++ "if false then transform.mapped(path((0,0)),watch) end; y:type(t):=none; answer:=2", false);
}

test "one optional branch disproves narrowing in either order" {
    const head = "fn opt()->_; block v:int? :=none; v end; end; fn watch(a:type(y))->int; 4; end; ";
    const init = "x:int? :=none; ";
    try verify(head ++ "fn read()->_; if false then n else 1 end; end; if false then y end; " ++
        init ++ "t:=block if false then x=read() else x=opt() end; x end; y:type(t):=none; n:=1; answer:=2", false);
    try verify(head ++ init ++ "t:=block if false then if true then x=watch(1) else x=watch(2) end else x=opt() end; x end; y:type(t):=none; answer:=2", false);
    const tail = "y:type(t):=none; answer:=2";
    inline for (.{ "", "if false then y end; ", "param p:type(y ?? 1)=1; " }) |prefix| {
        inline for (.{ "if false then x=watch(2) else x=opt() end; ", "if true then x=opt() else x=watch(2) end; " }) |branch| {
            try verify(head ++ prefix ++ init ++ branch ++ "t:=x; " ++ tail, false);
            try verify(head ++ prefix ++ "t:=block " ++ init ++ branch ++ "x end; " ++ tail, false);
        }
    }
}

test "a declaration starts its own expression tree" {
    const terms = comptime blk: {
        var tail: []const u8 = "";
        for (0..128) |_| tail = tail ++ "+1";
        break :blk tail;
    };
    const deep = "1" ++ terms;
    const suffix = terms ++ "; answer:=2";
    try verify("fn g()->type(" ++ deep ++ "); 1; end; value:=g()" ++ suffix, false);
    try verify("fn g()->_; " ++ deep ++ "; end; value:=g()" ++ suffix, false);
    try verify("fn g(x,y:type(" ++ deep ++ "))->int; y; end; value:=g(1,1)" ++ suffix, false);
    try verify("fn g(x)->_; " ++ deep ++ "; end; value:=g(1)" ++ suffix, false);
    try verify("struct R(v:type(" ++ deep ++ ")) end; value:=R(1).v" ++ suffix, false);
}

test "forward writes retain the first store and surrounding evidence" {
    const prefix = "param p:type(y)=1; fn both(a:int,b:int)->int; a+b; end; ";
    const suffix = "x:=1; z:=1; y:type(both(x,z)):=2; answer:=y";
    try verify(prefix ++ "s:=1; if false then x=s; z=x end; " ++ suffix, false);
    try verify(prefix ++ "s:int? :=none; if s!=none then x=s; z=x end; " ++ suffix, false);
    try verify(prefix ++ "s:int? :=none; if false then s:=1; x=s; z=x end; " ++ suffix, false);
    try verify(prefix ++ "if false then x=n; z=x end; " ++ suffix ++ "; n:=1", true);
}

test "effects preserve callable bindings until the signature is needed" {
    const call = "fn add(a:int,b:int)->int; a+b; end; ";
    const result = "y:type(x):=2; answer:=y";
    inline for (.{ "if false then y end; ", "param p:type(y)=1; " }) |early| {
        try verify(call ++ early ++ "f:fn(int)->int:=add.with(1); x:=f(1); " ++ result, false);
        try verify(call ++ early ++ "x:=block a:=add; b:fn(int,int)->int:=a; b(1,1) end; " ++ result, false);
    }
}

test "an early query preserves argument errors and their source order" {
    const h = "fn f(a:int,b:int)->int; a+b; end; ";
    for ([_][]const u8{ "if false then y end; ", "param p:type(y)=1; " }) |early| for ([_][]const u8{ "; y:type(1):=2", "; y:type(x):=2" }) |y| for ([_]struct { text: []const u8, at: []const u8, message: []const u8 }{
        .{ .text = "x:=f(\"x\",missing)", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "x:=f(\"x\",1); b:bool:=2", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "x:=f(\"x\",1); a:=1; a[0]=2", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "x:=block f(\"x\",missing); 1 end", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "x:=block a:int:=\"x\"; 1+false end", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "f(\"x\",missing); x:=1+false", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "if false then a:=f(\"x\",missing); x=1+false end; x:=1", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "x:=block z:=block f(\"x\",missing); 1+false end; z end", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "fn g(a:Bad)->int; 1; end; x:=g(1)", .at = "Bad", .message = "unknown type 'Bad'" },
        .{ .text = "struct R(v:Bad) end; x:=R(1).v", .at = "Bad", .message = "unknown type 'Bad'" },
        .{ .text = "fn g(a,b:int=\"x\")->int; 1; end; x:=g(1)", .at = "\"x\"", .message = "expected int, found string" },
        .{ .text = "x:=f(1,missing)", .at = "missing", .message = "unknown name 'missing'" },
    }) |case| {
        const input = try std.mem.concat(t.allocator, u8, &.{ h, early, case.text, y });
        defer t.allocator.free(input);
        var diagnostic: ?compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, compiler.check(t.allocator, input, "arguments.huak", .{}, &diagnostic));
        const d = diagnostic.?;
        try t.expectEqualStrings(case.message, d.text());
        try t.expectEqualStrings(case.at, input[d.span.start..d.span.end]);
    };
}

test "scalar constraints survive optional joins and default specialization" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "fn f(q:quantity)->angle; none ?? (q+1mm); end", .message = "expected angle, found length" },
        .{ .input = "fn f(q:quantity)->angle?; if true then q+1mm else none end; end", .message = "expected angle?, found length?" },
        .{ .input = "fn f(q:quantity)->angle; v:length? :=none; v ?? (q+1mm); end", .message = "expected angle, found length" },
        .{ .input = "fn f(q:scalar)->int; q+1.0; end", .message = "expected int, found number" },
        .{ .input = "fn f(q:scalar); (q+1.0)+1mm; end", .message = "incompatible dimensions: number and length" },
        .{ .input = "fn f(q:quantity)->angle; math.min(q,1mm); end", .message = "expected angle, found length" },
        .{ .input = "q:quantity:=1mm; fn f(x=q+1mm)->_; x; end; g:fn(angle=_)->angle:=f", .message = "expected fn(angle = _) -> angle, found fn(angle) -> angle" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, compiler.check(t.allocator, case.input, "scalar.huak", .{ .optimize = optimize }, &diagnostic));
        try t.expectEqualStrings(case.message, diagnostic.?.text());
    };
    try verify("fn f(q:scalar)->int; (q+1)+1; end; answer:=f(0)", false);
    try verify("fn f(q:scalar)->int; (if true then 1 else 1.0 end)+q; end; answer:=f(1)", false);
    try verify("q:quantity:=1mm; fn f(x=q+1mm)->_; x; end; g:fn(angle)->angle:=f; c:=g(1rad); answer:=2", false);
}
