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
