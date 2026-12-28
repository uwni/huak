//! Tests of diagnostics, dynamic types, ranges, unary operators, string ordering, depth limits and drawing instances.
const std = @import("std");
const source = @import("../../source.zig");
const bc = @import("../../bytecode.zig");
const Type = bc.Type;
const Diagnostic = source.Diagnostic;
const compilation = @import("../../compiler.zig");
const testing = @import("testing.zig");
const compile = compilation.compile;
const testGlobalType = testing.testGlobalType;

test "compile errors identify invalid symbols types and control flow" {
    const cases = [_][]const u8{ "x:=missing\n", "x:wrong:=1\n", "break\n", "return 1\n", "param n:int=2\nn=3\n", "fn f(x:int)->int;return true;end\n", "x:=sin(1,2)\n", "fn f()->int;x:=2;end\n" };
    for (cases) |input| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "invalid.huak", .{}, &diagnostic));
        try std.testing.expect(diagnostic != null);
        try std.testing.expect(diagnostic.?.text().len != 0);
    }
}

test "scalar exponents must be dimensionless" {
    for ([_][]const u8{
        "if false then (2mm*2mm)^1mm end",
        "fn f(x:expr)->expr; x^1mm; end",
        "fn f(x:expr,k:quantity)->expr; x^k; end",
    }) |input| for ([_]bool{ false, true }) |optimize| {
        var d: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "power.huak", .{ .optimize = optimize }, &d));
        try std.testing.expectEqualStrings("an exponent must be dimensionless", d.?.text());
    };
}

test "explicit and dynamic any values do not acquire a later incidental type" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator,
        \\a:any:=1
        \\a="later"
        \\b:=[1][0]
        \\b="later"
        \\result:=echo(1)
        \\fn echo(x:any)->any
        \\  x="changed"
        \\  return x
        \\end
    , "dynamic.huak", .{}, &diagnostic);
    defer program.deinit();
    for (program.global_types) |kind| try std.testing.expectEqual(Type.any, kind);
    try std.testing.expectEqual(Type.any, program.functions[1].local_types[0]);
}

test "range inference preserves dynamic bounds and known integer or floating types" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator,
        \\values:=[1,2,1]
        \\for a in values[0]:2 do; end
        \\for b in 1:values[1] do; end
        \\for c in 1:values[2]:2 do; end
        \\for d in 1.0:values[1] do; end
        \\for e in 1:2 do; end
        \\for f in 1:0.5:2 do; end
    , "range-types.huak", .{}, &diagnostic);
    defer program.deinit();
    try std.testing.expectEqualSlices(Type, &.{.list}, program.global_types);
    try std.testing.expectEqualSlices(Type, &.{ .any, .any, .any, .any, .int, .number }, program.functions[program.entry].local_types[0..6]);
}

test "unary positive preserves variable handles while negation produces linear expressions" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, "import solver.{solver, unknown}\ns:=solver(); x:=unknown(s); positive:=+x; negative:=-x", "sign.huak", .{}, &diagnostic);
    defer program.deinit();
    try std.testing.expectEqual(Type.variable, testGlobalType(&program, "positive"));
    try std.testing.expectEqual(Type.linear, testGlobalType(&program, "negative"));
}

test "string ordering agrees with the VM typed comparison surface" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, "ordered:=\"a\"<\"b\"\n", "strings.huak", .{}, &diagnostic);
    defer program.deinit();
    try std.testing.expectEqual(Type.boolean, program.global_types[0]);
    try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, "ordered:=\"a\"<1\n", "strings.huak", .{}, &diagnostic));
}

test "long left associative trees report a compilation limit instead of exhausting the stack" {
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(std.testing.allocator);
    try input.appendSlice(std.testing.allocator, "value:=1");
    for (0..2000) |_| try input.appendSlice(std.testing.allocator, "+1");
    try input.append(std.testing.allocator, '\n');
    var diagnostic: ?Diagnostic = null;
    try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input.items, "long.huak", .{}, &diagnostic));
    try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), "compilation depth") != null);
}

test "drawing instances have a dedicated type and no last-object query" {
    const invalid = [_][]const u8{
        "picture.object_id(picture(640, 480))",
        "import picture.object_id",
        "animation.animate(picture(640, 480),1,\"opacity\",[[0,0],[1,1]])",
        "animation.motion(picture(640, 480),1,path((0,0),(10,0)),1)",
        "p:=picture(640, 480); n:int:=object.append(p, object.draw(path((0,0),(10,0))))",
        "p:=picture(640, 480); o:=object.append(p, object.draw(path((0,0),(10,0)))); n:=o+1",
    };
    for ([_]bool{ false, true }) |optimize| for (invalid) |input| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "object-type.huak", .{ .optimize = optimize }, &diagnostic));
        try std.testing.expect(diagnostic != null);
    };
}

test "native callback effects use the actual declaration through aliases and projections" {
    const project = "projection.project_scene([],0deg,0deg,0pt,1pt,false,false,0deg,[],false,";
    const map = "transform.mapped(path((0,0)),";
    const cases = [_][]const u8{
        "while false do " ++ project ++ "not true,0.1) end",
        "while false do " ++ project ++ "3>4,0.1) end",
        "while false do " ++ project ++ "true and false,0.1) end",
        "a:=false; z:=a; if false then " ++ project ++ "z,0.1) end",
        "a:=false; z:=a; while false do " ++ project ++ "z,0.1) end",
        "z:type(false):=false; while false do " ++ project ++ "z,0.1) end",
        "z:type(false):=false; block " ++ project ++ "if true then z else false end,0.1); 1 end",
        "block z:type(transform.scale(2)):=transform.scale(2); " ++ map ++ "z); 1 end",
        "block z:type(transform.scale(2)):=transform.scale(2); while false do " ++ map ++ "z) end; 1 end",
        "block z:type(false):=false; " ++ project ++ "block u:=z; u end,0.1); 1 end",
        "a:=transform.scale(2); z:=a; " ++ map ++ "z)",
    };
    const options = [_][]const u8{ "", "if false then y end; ", "param p:type(y)=1; " };
    for ([_]bool{ false, true }) |optimize| for (options) |early| for (cases) |body| for ([_]bool{ true, false }) |valid| {
        const suffix = if (valid) "2; answer:int:=y" else "none; answer:=y";
        const input = try std.testing.allocator.print("{s}t:int? :=none; t=2; {s}; y:type(t):={s}", .{ early, body, suffix });
        defer std.testing.allocator.free(input);
        var diagnostic: ?Diagnostic = null;
        errdefer std.debug.print("failed {s} {s}\n", .{ input, if (diagnostic) |d| d.text() else "" });
        var program = compile(std.testing.allocator, input, "effects.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
            if (valid) return err;
            try std.testing.expectEqual(error.LanguageError, err);
            try std.testing.expectEqualStrings("expected int, found none", diagnostic.?.text());
            continue;
        };
        defer program.deinit();
        try std.testing.expect(valid);
    };
}

test "only callbacks after a narrowing on the same edge can cancel its proof" {
    const project = "projection.project_scene([],0deg,0deg,0pt,1pt,false,false,0deg,[],false,";
    const pure = project ++ "known,0.1)";
    const possible = project ++ "unknown,0.1)";
    const inputs = [_]struct { body: []const u8, narrowed: bool }{
        .{ .body = possible ++ "; t=2; " ++ pure, .narrowed = true },
        .{ .body = pure ++ "; t=2; " ++ possible, .narrowed = false },
        .{ .body = possible ++ "; if false then t=2 else t=3 end; " ++ pure, .narrowed = true },
        .{ .body = "if false then " ++ possible ++ "; t=2 else " ++ pure ++ " end", .narrowed = true },
        .{ .body = "if false then " ++ pure ++ " else " ++ possible ++ " end", .narrowed = false },
        .{ .body = "if false then " ++ pure ++ " else " ++ possible ++ "; t=2 end", .narrowed = true },
        .{ .body = "if false then " ++ possible ++ "; t=2 else " ++ pure ++ "; t=3 end; " ++ pure, .narrowed = true },
        .{ .body = "while false do " ++ possible ++ "; break end; t=2", .narrowed = true },
        .{ .body = "if t!=none and block " ++ possible ++ "; t=2; true end then x:int:=t end; t=3", .narrowed = true },
    };
    for (inputs) |case| for ([_][]const u8{ "", "if false then y end; " }) |prefix| {
        const input = try std.testing.allocator.print("{s}t:int? :=none; known:type(false):=false; unknown:any:=false; t=1; {s}; y:type(t):=2", .{ prefix, case.body });
        defer std.testing.allocator.free(input);
        var d: ?Diagnostic = null;
        errdefer std.debug.print("failed {s} {s}\n", .{ input, if (d) |diagnostic| diagnostic.text() else "" });
        var program = try compile(std.testing.allocator, input, "proof.huak", .{}, &d);
        defer program.deinit();
        try std.testing.expectEqual(!case.narrowed, testGlobalType(&program, "y").isOptional());
    };
}

test "forward chains of shallow statements do not consume one expression's depth" {
    const n = 1024;
    inline for ([_]bool{ false, true }) |explicit| {
        var input = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer input.deinit();
        const out = &input.writer;
        for (0..n) |i| try out.print(if (explicit) "v{d}:type(v{d}):=2;\n" else "v{d}:=if false then v{d} else 2 end;\n", .{ i, i + 1 });
        if (explicit) try out.print("v{d}:int:=2;", .{n}) else try out.print("v{d}:=2;", .{n});
        try out.writeAll("answer:=v0");
        for ([_]bool{ false, true }) |optimize| {
            var d: ?Diagnostic = null;
            errdefer if (d) |diagnostic| std.debug.print("{s} at {d}\n", .{ diagnostic.text(), diagnostic.span.start });
            var program = try compile(std.testing.allocator, input.written(), "chain.huak", .{ .optimize = optimize }, &d);
            defer program.deinit();
            try std.testing.expectEqual(Type.int, testGlobalType(&program, "answer"));
            var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
            defer machine.deinit();
            _ = try machine.execute(&.{});
            try std.testing.expectEqual(2, machine.getGlobal("answer").?.int);
        }
    }
}

test "forward chain indexing and projection have independent expression depth limits" {
    for ([_][]const u8{ "", "if false then b end; " }) |early| for ([_]usize{ 127, 254, 255 }) |depth| {
        var input = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer input.deinit();
        try input.writer.writeAll(early);
        try input.writer.writeAll("a:=if false then b");
        for (0..depth) |_| try input.writer.writeAll("+1");
        try input.writer.writeAll(" else 1 end; b:=2; answer:=a");
        var d: ?Diagnostic = null;
        const result = compile(std.testing.allocator, input.written(), "depth.huak", .{}, &d);
        if (depth == 255) {
            try std.testing.expectError(error.LanguageError, result);
            try std.testing.expectEqualStrings("expression tree exceeds compilation depth 256", d.?.text());
        } else {
            var program = try result;
            defer program.deinit();
            try std.testing.expectEqual(Type.int, testGlobalType(&program, "answer"));
        }
    };
}

test "forward chain suspension preserves source order and every unfinished declaration" {
    const cases = [_]struct { body: []const u8, expected: []const u8 }{
        .{ .body = "y:type(f(\"bad\",z)):=2; z:type(z):=1; fn f(a:int,b:int)->int;a;end", .expected = "expected int, found string" },
        .{ .body = "y:type(f()):=1; fn f()->type(g());1;end; fn g()->type(z);1;end; z:type(f()):=1", .expected = "cyclic type dependency in signature of 'f'" },
        .{ .body = "y:type(f()):=1; fn f()->type(g());1;end; fn g()->type(z);1;end; z:type(g()):=1", .expected = "cyclic type dependency in signature of 'g'" },
        .{ .body = "y:=f(); fn f()->_; g(); end; fn g()->_; z; end; z:=f()", .expected = "recursive function 'f' with inferred return type '_' requires an explicit return type" },
        .{ .body = "y:type(R(1).v):=1; struct R(v:type(z)) end; z:type(R(1).v):=1", .expected = "cyclic type dependency in fields of 'R'" },
        .{ .body = "y:type(f(1,2)):=1; fn f(x,t:type(z))->int;2;end; z:type(f(1,2)):=1", .expected = "cyclic type dependency in signature of 'f'" },
        .{ .body = "y:type(f()):=1; fn f(x=z)->int;2;end; z:type(f()):=1", .expected = "cyclic type dependency in defaults of 'f'" },
        .{ .body = "fn read()->_; u:type(x):=2; u; end; if true then t=read(); x=1 end; x:=1; t:=2; y:type(t):=2", .expected = "cannot take type(...) of 'x' before its type is known; add an explicit type annotation" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |optimize| {
        const source_text = try std.mem.concat(std.testing.allocator, u8, &.{ "if false then y end; ", case.body });
        defer std.testing.allocator.free(source_text);
        var d: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, source_text, "cycle.huak", .{ .optimize = optimize }, &d));
        try std.testing.expectEqualStrings(case.expected, d.?.text());
        try std.testing.expect(d.?.span.end > d.?.span.start);
        try std.testing.expectEqualStrings("cycle.huak", d.?.fileName().?);
    };
}

test "forward chain retries publish only completed signatures, defaults and bodies" {
    const cases = [_]struct { body: []const u8, functions: usize, staged: usize = 0 }{
        .{ .body = "y:type(f()):=2; t:type(1):=2; fn seed()->int; 2; end; fn f(a:int=seed(); l:list=[\"ok\"])->type(t);a;end; answer:=f()", .functions = 4 },
        .{ .body = "y:type(R().v):=2; t:type(1):=2; fn seed()->int; 2; end; struct R(v:int=seed(),w:type(t)=seed()) end; answer:=R().v", .functions = 4 },
        .{ .body = "fn f()->_; block \"stage\"; z end; end; y:=if false then f() else 2 end; z:type(2):=2; answer:=y", .functions = 2, .staged = 1 },
        .{ .body = "fn read()->_; u:type(x):=2; u; end; if true then x=1; t=read() end; x:=1; t:=2; y:type(t):=2; answer:=y", .functions = 2 },
    };
    for (cases) |case| {
        const source_text = try std.mem.concat(std.testing.allocator, u8, &.{ "if false then y end; ", case.body });
        defer std.testing.allocator.free(source_text);
        var d: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, source_text, "slots.huak", .{ .optimize = false }, &d);
        defer program.deinit();
        try std.testing.expectEqual(case.functions, program.functions.len);
        var staged: usize = 0;
        for (program.constants) |literal| if (literal == .string and std.mem.eql(u8, literal.string, "stage")) {
            staged += 1;
        };
        try std.testing.expectEqual(case.staged, staged);
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(2, machine.getGlobal("answer").?.int);
    }
}

test "forward chain reads independent writes through a single wide result" {
    var input = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer input.deinit();
    const out = &input.writer;
    const n = 96;
    try out.writeAll("param p:type(y)=1; fn combine(a:int...)->int; 2; end; fn named(;v:int)->int;v;end; struct R(v:int) end;\n");
    for (0..n) |i| try out.print("t{d}:int? :=none; a{d}:type(1):=1;\n", .{ i, i });
    try out.writeAll("seed:=1; if false then\n");
    for (0..n) |i| try out.print("x{d}=named(v:seed);\n", .{i});
    try out.writeAll("end; block\n");
    for (0..n) |i| try out.print("t{d}=R(2).v;\n", .{i});
    try out.writeAll("end;\n");
    for (0..n) |i| try out.print("x{d}:=2;\n", .{i});
    try out.writeAll("y:type(combine(1");
    for (0..n) |i| try out.print(",x{d},a{d},t{d}", .{ i, i, i });
    try out.writeAll(")):=2; answer:=p+y");
    var d: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, input.written(), "outputs.huak", .{}, &d);
    defer program.deinit();
    try std.testing.expectEqual(Type.int, testGlobalType(&program, "answer"));
}

test "projected statements keep first-store types for effects and optional proofs" {
    const project = "projection.project_scene([],0deg,0deg,0pt,1pt,false,false,0deg,[],false,z,0.1)";
    const cases = [_]struct { body: []const u8, optional: bool = false }{
        .{ .body = "z:=1; x:=block u:int? :=none; u=z; u end" },
        .{ .body = "z:=1; x:=block if true then t=z+1 else t=z end; t end" },
        .{ .body = "z:=if false then 1 else none end; x:=block z=1; z end" },
        .{ .body = "a:=1; z:=if false then a else none end; x:=block z=1; z end" },
        .{ .body = "z:=[1][0]; x:=block t=z; t end", .optional = true },
        .{ .body = "z:=false; x:=block if false then " ++ project ++ " end; t end" },
        .{ .body = "z:type(false):=false; x:=block while false do " ++ project ++ " end; t end" },
        .{ .body = "x:=block while false do " ++ project ++ " end; t end; z:type(false):=false" },
        .{ .body = "while false do " ++ project ++ " end; z:type(false):=false; x:=t" },
        .{ .body = "while false do " ++ project ++ " end; z:any:=false; x:=t", .optional = true },
        .{ .body = "fn wipe(p:vec2)->vec2; t=none; p; end; while false do transform.mapped(path((0,0)),z) end; z:type(wipe):=wipe; x:=t", .optional = true },
    };
    for (cases) |case| for ([_][]const u8{ "", "if false then z end; ", "if false then y end; " }) |prefix| {
        const input = try std.testing.allocator.print("{s}t:int? :=none; t=2; {s}; y:type(x):=2", .{ prefix, case.body });
        defer std.testing.allocator.free(input);
        var d: ?Diagnostic = null;
        errdefer std.debug.print("failed {s} {s}\n", .{ input, if (d) |diagnostic| diagnostic.text() else "" });
        var program = try compile(std.testing.allocator, input, "flow.huak", .{}, &d);
        defer program.deinit();
        try std.testing.expectEqual(case.optional, testGlobalType(&program, "y").isOptional());
    };
}

test "loop effect inspection cannot report a later annotation before an earlier error" {
    const input = "t:int? :=none; t=2; while false do u:int:=\"bad\"; transform.mapped(path((0,0)),z) end; z:type(z):=false";
    var d: ?Diagnostic = null;
    try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "order.huak", .{}, &d));
    try std.testing.expectEqualStrings("expected int, found string", d.?.text());
}

test "a future callback type is available to loads but retains its lexical requirement" {
    const body = "t:int? :=none; t=2; while false do projection.project_scene([],0deg,0deg,0pt,1pt,false,false,0deg,[],false,z,0.1) end; ";
    inline for (.{ "", "if false then z end; " }) |prefix| {
        var d: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, prefix ++ body ++ "answer:int:=t; z:=false", "load.huak", .{}, &d);
        defer program.deinit();
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, prefix ++ body ++ "answer:type(t):=2; z:=false", "lexical.huak", .{}, &d));
        try std.testing.expectEqualStrings("cannot take type(...) of 'z' before its type is known; add an explicit type annotation", d.?.text());
    }
}
