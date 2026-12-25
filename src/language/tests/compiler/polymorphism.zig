const std = @import("std");
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const compile = compiler.compile;
const Diagnostic = compiler.Diagnostic;
const ModuleTestSources = testing.ModuleTestSources;

fn run(source: []const u8, optimize: bool) !struct { program: @import("../../bytecode.zig").Program, machine: Machine } {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, source, "poly.huak", .{ .optimize = optimize }, &diagnostic);
    errdefer program.deinit();
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    errdefer machine.deinit();
    _ = try machine.execute(&.{});
    return .{ .program = program, .machine = machine };
}

test "typed function signatures enforce callability subtyping, optionality, and .with deduction" {
    const source =
        \\fn twice(x:int) -> int; x * 2; end
        \\fn with_extra(x:float, scale:float = 2.0; bias:float = 1.0) -> float
        \\    x * scale + bias
        \\end
        \\fn int_result(x:float) -> int; if x > 0 then 5 else 0 end; end
        \\fn takes_named(a:int; b:int = 10, c:int) -> int; a + b + c; end
        \\
        \\fn takes_angle(a:angle) -> float; a / 1rad; end
        \\fn apply(f:fn(float) -> float, x:float) -> float; f(x); end
        \\fn maybe_apply(f:(fn(int) -> int?)?, x:int) -> int?
        \\    if f != none then f(x) else none end
        \\end
        \\fn opt_out(x:int) -> int?; if x > 0 then x else none end; end
        \\
        \\// Exact, extra-defaulted, contravariant angle<-float, and covariant int->float return.
        \\r1 := apply(with_extra, 3.0)
        \\r2 := apply(takes_angle, 0.5)
        \\sin_fn: fn(float) -> float := math.sin
        \\r3 := apply(int_result, 4.0)
        \\r4 := maybe_apply(opt_out, 5) ?? -1
        \\r5 := maybe_apply(none, 5) ?? -1
        \\
        \\// .with computes remaining typed signature and preserves named optionality.
        \\bound_pos: fn(; b:int = _, c:int) -> int := takes_named.with(1)
        \\bound_both: fn(; b:int = _, c:int = _) -> int := bound_pos.with(c: 2)
        \\r6 := bound_pos(c: 3)
        \\r7 := bound_both()
        \\r8 := bound_both(b: 20, c: 30)
        \\
        \\// Direct reference infers typed signature, so calls return exact static types.
        \\f := twice
        \\r9: int := f(21)
        \\// Bare `function` remains the top callable type.
        \\top: function := f
        \\r10 := top(4)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var res = try run(source, optimize);
        defer res.program.deinit();
        defer res.machine.deinit();
        try std.testing.expectEqual(@as(f64, 7.0), res.machine.getGlobal("r1").?.number);
        try std.testing.expectEqual(@as(f64, 0.5), res.machine.getGlobal("r2").?.number);
        try std.testing.expectEqual(@as(f64, 5.0), res.machine.getGlobal("r3").?.number);
        try std.testing.expectEqual(@as(i64, 5), res.machine.getGlobal("r4").?.int);
        try std.testing.expectEqual(@as(i64, -1), res.machine.getGlobal("r5").?.int);
        try std.testing.expectEqual(@as(i64, 14), res.machine.getGlobal("r6").?.int);
        try std.testing.expectEqual(@as(i64, 13), res.machine.getGlobal("r7").?.int);
        try std.testing.expectEqual(@as(i64, 51), res.machine.getGlobal("r8").?.int);
        try std.testing.expectEqual(@as(i64, 42), res.machine.getGlobal("r9").?.int);
        try std.testing.expectEqual(@as(i64, 8), res.machine.getGlobal("r10").?.int);
    }
}

test "typed function signatures validate runtime any coercion including .with-bound functions" {
    const valid =
        \\fn add(a:int, b:int; bias:int = 0) -> int; a + b + bias; end
        \\items := [add.with(10)]
        \\f: fn(int; bias:int = _) -> int := items[0]
        \\ans := f(5, bias: 2)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var res = try run(valid, optimize);
        defer res.program.deinit();
        defer res.machine.deinit();
        try std.testing.expectEqual(@as(i64, 17), res.machine.getGlobal("ans").?.int);
    }

    const bad_runtime =
        \\fn wrong(x:string) -> string; x; end
        \\items := [wrong]
        \\f: fn(int) -> int := items[0]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, bad_runtime, "bad-rt-fn.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "expected fn(int) -> int") != null);
    }
}

test "unannotated parameters monomorphize across primitives, units, structs, mixfix, and any" {
    const source =
        \\struct Box(width:length)
        \\    tag:string = ""
        \\end
        \\struct Label(text:string)
        \\    tag:string = ""
        \\end
        \\fn inc(x) -> type(x)
        \\    tmp: type(x) := x + 1
        \\    tmp
        \\end
        \\fn midpoint(a, b) -> type(a)
        \\    (a + b) / 2
        \\end
        \\fn area(w, h) -> _
        \\    w * h
        \\end
        \\fn tagged(item, t:string) -> type(item)
        \\    out := copy(item)
        \\    out.tag = t
        \\    out
        \\end
        \\mixfix(tagged) _ tagged _ in addition
        \\fn fact(n) -> type(n)
        \\    if n <= 1 then 1 else n * fact(n - 1) end
        \\end
        \\fn forward_concrete(x:int) -> int; helper(x); end
        \\fn helper(x:int) -> _; x * 3 + 1; end
        \\
        \\a: int := inc(41)
        \\b: float := inc(1.5)
        \\c: length := midpoint(2mm, 6mm)
        \\d: vec2 := midpoint((0mm, 2mm), (4mm, 6mm))
        \\e := area(2mm, 3mm) / 1mm
        \\box: Box := Box(4mm) tagged "main"
        \\lbl: Label := Label("hi") tagged "note"
        \\// `any` from a list instantiates cleanly and preserves runtime behavior.
        \\xs := [10, 2.5]
        \\any_int := inc(xs[0])
        \\any_flt := inc(xs[1])
        \\f5: int := fact(5)
        \\fwd: int := forward_concrete(4)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var res = try run(source, optimize);
        defer res.program.deinit();
        defer res.machine.deinit();
        try std.testing.expectEqual(@as(i64, 42), res.machine.getGlobal("a").?.int);
        try std.testing.expectEqual(@as(f64, 2.5), res.machine.getGlobal("b").?.number);
        try std.testing.expectEqual(@as(f64, 4.0), res.machine.getGlobal("c").?.quantity.value);
        try std.testing.expectEqual(@as(f64, 2.0), res.machine.getGlobal("d").?.vec2.x);
        try std.testing.expectEqual(@as(f64, 6.0), res.machine.getGlobal("e").?.quantity.value);
        try std.testing.expectEqualStrings("main", res.machine.getGlobal("box").?.record.fields[1].string);
        try std.testing.expectEqualStrings("note", res.machine.getGlobal("lbl").?.record.fields[1].string);
        try std.testing.expectEqual(@as(i64, 11), res.machine.getGlobal("any_int").?.int);
        try std.testing.expectEqual(@as(f64, 3.5), res.machine.getGlobal("any_flt").?.number);
        try std.testing.expectEqual(@as(i64, 120), res.machine.getGlobal("f5").?.int);
        try std.testing.expectEqual(@as(i64, 13), res.machine.getGlobal("fwd").?.int);
    }
}

test "target function types drive template instantiation and template.with works across modules" {
    const sources: ModuleTestSources = .{};
    const CustomResolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8) !compiler.ResolvedSource {
            if (std.mem.eql(u8, path, "poly_lib.huak")) return .{
                .name = "poly_lib.huak",
                .source =
                \\export fn square(x) -> type(x)
                \\    x * x
                \\end
                \\export fn set_val(target, v:int)
                \\    target.v = v
                \\end
                ,
            };
            return error.FileNotFound;
        }
    };
    _ = sources;
    var marker: u8 = 0;
    const input =
        \\import "poly_lib.huak" as lib
        \\struct Box(v:int) end
        \\fn apply(f:fn(float) -> float, x:float) -> float; f(x); end
        \\r1 := apply(lib.square, 3.5)
        \\sq_int: fn(int) -> int := lib.square
        \\r2 := sq_int(6)
        \\b := Box(1)
        \\setter := lib.set_val.with(b)
        \\setter(99)
        \\r3 := b.v
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "root.huak", .{
            .optimize = optimize,
            .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = CustomResolver.resolve } },
        }, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(f64, 12.25), machine.getGlobal("r1").?.number);
        try std.testing.expectEqual(@as(i64, 36), machine.getGlobal("r2").?.int);
        try std.testing.expectEqual(@as(i64, 99), machine.getGlobal("r3").?.int);
    }
}

test "function types and monomorphization reject invalid signatures, missing targets, and recursion cycles" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        // `int + 1.0` produces float, violating `-> type(x)` for int.
        .{ .input = "fn bad(x) -> type(x); x + 1.0; end; a := bad(1)", .message = "expected int, found number" },
        // Invalid operator on call-site type fails statically.
        .{ .input = "fn inc(x) -> type(x); x + 1; end; a := inc(\"hi\")", .message = "does not accept string and int" },
        // Bare `function` cannot narrow to typed `fn(int) -> int`.
        .{ .input = "fn id(x:int) -> int; x; end; top:function := id; typed:fn(int) -> int := top", .message = "expected fn(int) -> int, found function" },
        // Polymorphic template cannot be used as a value without a target function type.
        .{ .input = "fn id(x) -> type(x); x; end; f := id", .message = "cannot be used as a value without a target function type" },
        // Required named param in actual cannot be omitted by expected type.
        .{ .input = "fn f(a:int; req:int) -> int; a + req; end; g:fn(int) -> int := f", .message = "expected fn(int) -> int" },
        // Return type `-> _` rejects direct recursion.
        .{ .input = "fn rec(n) -> _; if n <= 0 then 0 else rec(n - 1) end; end; x := rec(3)", .message = "inferred return type '_' requires an explicit return type" },
        // Concrete `-> _` also rejects direct recursion.
        .{ .input = "fn rec(n:int) -> _; if n <= 0 then 0 else rec(n - 1) end; end", .message = "inferred return type '_' requires an explicit return type" },
        // Polymorphic recursion with growing function types hits bounded instantiation depth cleanly.
        .{ .input = "fn sink(v) -> int; 0; end; fn grow(x) -> any; next: fn(type(x)) -> int := sink; grow(next); end; a := grow(1)", .message = "polymorphic instantiation depth" },
        // `_` cannot be used outside function return type.
        .{ .input = "x: _ := 1", .message = "'_' is only valid as an inferred function return type" },
        // Calling a typed function with wrong argument type fails at compile time.
        .{ .input = "fn f(x:int) -> int; x; end; g:fn(int) -> int := f; y := g(\"bad\")", .message = "expected int, found string" },
        // `.with` on polymorphic template requires binding unannotated params.
        .{ .input = "fn pair(a, b) -> _; [a, b]; end; g := pair.with(1)", .message = "unannotated parameter 'b' must be bound in '.with'" },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.input, "invalid-poly.huak", .{}, &diagnostic));
        try std.testing.expect(diagnostic != null);
        try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), case.message) != null);
    }
}
