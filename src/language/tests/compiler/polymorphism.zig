const std = @import("std");
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const compile = compiler.compile;
const Diagnostic = compiler.Diagnostic;

const Run = struct {
    program: @import("../../bytecode.zig").Program,
    machine: Machine,

    fn init(self: *Run, source: []const u8, optimize: bool) !void {
        var diagnostic: ?Diagnostic = null;
        self.program = try compile(std.testing.allocator, source, "poly.huak", .{ .optimize = optimize }, &diagnostic);
        errdefer self.program.deinit();
        self.machine = try Machine.init(std.testing.allocator, &self.program, .{}, .{});
        errdefer self.machine.deinit();
        _ = try self.machine.execute(&.{});
    }

    fn deinit(self: *Run) void {
        self.machine.deinit();
        self.program.deinit();
    }
};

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
        var res: Run = undefined;
        try res.init(source, optimize);
        defer res.deinit();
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

test "indirect arguments bind against the implementation even through a narrower function type" {
    const source =
        \\fn id(x:any)->any; x; end
        \\narrow:fn(int)->any := id
        \\x:any := "s"
        \\direct := narrow(x)
        \\g := narrow.with(x)
        \\bound := g()
        \\top:function := narrow
        \\erased := top(x)
        \\real:fn(float)->any := id
        \\actual := real(1)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var res: Run = undefined;
        try res.init(source, optimize);
        defer res.deinit();
        for ([_][]const u8{ "direct", "bound", "erased" }) |name|
            try std.testing.expectEqualStrings("s", res.machine.getGlobal(name).?.string);
        try std.testing.expectEqual(1, res.machine.getGlobal("actual").?.int);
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
        var res: Run = undefined;
        try res.init(valid, optimize);
        defer res.deinit();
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
        var res: Run = undefined;
        try res.init(source, optimize);
        defer res.deinit();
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
        // Variadic subtyping rejects incompatible leading positional parameter.
        .{ .input = "fn v_bad(a:string = \"x\", rest:int...) -> int; len(rest); end; vf: fn(int...) -> int := v_bad", .message = "expected fn(int...) -> int" },
        // Unannotated inferred global cannot be referenced inside `type(...)` before inference.
        .{ .input = "x := 1; fn f() -> type(x); x; end", .message = "cannot take type(...) of 'x' before its type is known" },
        // `type(block ...)` runs in non-entry context and rejects top-level-only `default`.
        .{ .input = "fn f() -> type(block default picture(1, 1) end); 1; end", .message = "default output must be at script top level" },
        // Defaulted unannotated param instantiated at incompatible type cannot be optional in target signature.
        .{ .input = "fn pick_b(a, b = 0) -> type(b); b; end; g: fn(int, string = _) -> string := pick_b", .message = "expected fn(int, string = _) -> string" },
    };
    for (cases) |case| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.input, "invalid-poly.huak", .{}, &diagnostic));
        try std.testing.expect(diagnostic != null);
        try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), case.message) != null);
    }
}

test "type(expr) isolation, scope ordering, variadic subtyping, target propagation, and template defaults" {
    const source =
        \\base: float := 1.5
        \\fn scale_base(x: type(base)) -> type(base); x * base; end
        \\fn call_later(x:int) -> type(later(x)); later(x); end
        \\fn later(x:int) -> _; x + 100; end
        \\after_const := 999
        \\
        \\fn from_if(x) -> type(if true then x else x end); x; end
        \\fn from_block(x) -> type(block a := x; a end); x; end
        \\local_blk: type(block a := 1; a end) := 7
        \\
        \\expand_block wrap(x:int) -> type(x)
        \\    ...
        \\    x
        \\end
        \\
        \\struct Box(v:int) end
        \\fn copy_fwd() -> Box; copy(later_val()); end
        \\fn later_val() -> _; Box(42); end
        \\
        \\fn v_ok(a:int = 0, rest:int...) -> int; a + len(rest); end
        \\vf: fn(int...) -> int := v_ok
        \\vf_bound: fn(int...) -> int := v_ok.with(10)
        \\
        \\fn id(x) -> type(x); x; end
        \\fn neg(x:int) -> int; -x; end
        \\fn with_extra(x:int, k:int = 1) -> int; x + k; end
        \\f_if: fn(int) -> int := if true then id else neg end
        \\f_join := if true then with_extra else neg end
        \\f_blk: fn(int) -> int := block; id; end
        \\opt: (fn(int) -> int)? := none
        \\f_coal := opt ?? id
        \\f_coal2 := opt ?? with_extra
        \\
        \\fn pick_b(a, b = 0) -> type(b); b; end
        \\fn opt_def(x = none) -> type(x); x; end
        \\pick_str: fn(int, string) -> string := pick_b
        \\
        \\r_base: float := scale_base(2.0)
        \\r_later: int := call_later(1)
        \\r_if: int := from_if(5)
        \\r_blk: string := from_block("ok")
        \\r_wrap: int := wrap(9) do end
        \\r_copy: int := copy_fwd().v
        \\r_vf: int := vf(1, 2, 3)
        \\r_vfb: int := vf_bound(1, 2)
        \\r_fif: int := f_if(11)
        \\r_fjoin: int := f_join(5)
        \\r_fblk: int := f_blk(12)
        \\r_fcoal: int := f_coal(7)
        \\r_fcoal2: int := f_coal2(5)
        \\r_pb1: int := pick_b(1)
        \\r_pb2: string := pick_b(1, "hi")
        \\r_pb3: string := pick_str(1, "yo")
        \\r_odef: int := opt_def(42)
        \\ys := [block; g: fn(int) -> int := id; g(i); end for i in 1:3]
        \\r_comp := ys[0] + ys[1] + ys[2]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var res: Run = undefined;
        try res.init(source, optimize);
        defer res.deinit();
        try std.testing.expectEqual(@as(f64, 3.0), res.machine.getGlobal("r_base").?.number);
        try std.testing.expectEqual(@as(i64, 101), res.machine.getGlobal("r_later").?.int);
        try std.testing.expectEqual(@as(i64, 999), res.machine.getGlobal("after_const").?.int);
        try std.testing.expectEqual(@as(i64, 5), res.machine.getGlobal("r_if").?.int);
        try std.testing.expectEqualStrings("ok", res.machine.getGlobal("r_blk").?.string);
        try std.testing.expectEqual(@as(i64, 7), res.machine.getGlobal("local_blk").?.int);
        try std.testing.expectEqual(@as(i64, 9), res.machine.getGlobal("r_wrap").?.int);
        try std.testing.expectEqual(@as(i64, 42), res.machine.getGlobal("r_copy").?.int);
        try std.testing.expectEqual(@as(i64, 3), res.machine.getGlobal("r_vf").?.int);
        try std.testing.expectEqual(@as(i64, 12), res.machine.getGlobal("r_vfb").?.int);
        try std.testing.expectEqual(@as(i64, 11), res.machine.getGlobal("r_fif").?.int);
        try std.testing.expectEqual(@as(i64, 6), res.machine.getGlobal("r_fjoin").?.int);
        try std.testing.expectEqual(@as(i64, 12), res.machine.getGlobal("r_fblk").?.int);
        try std.testing.expectEqual(@as(i64, 7), res.machine.getGlobal("r_fcoal").?.int);
        try std.testing.expectEqual(@as(i64, 6), res.machine.getGlobal("r_fcoal2").?.int);
        try std.testing.expectEqual(@as(i64, 0), res.machine.getGlobal("r_pb1").?.int);
        try std.testing.expectEqualStrings("hi", res.machine.getGlobal("r_pb2").?.string);
        try std.testing.expectEqualStrings("yo", res.machine.getGlobal("r_pb3").?.string);
        try std.testing.expectEqual(@as(i64, 42), res.machine.getGlobal("r_odef").?.int);
        try std.testing.expectEqual(@as(i64, 6), res.machine.getGlobal("r_comp").?.int);
    }
}

test "indirect calls validate covariant non-numeric returns at runtime" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "fn lie() -> any; 1; end; f: fn() := lie; a := [f()]", .message = "expected unit, received int" },
        .{ .input = "fn lie() -> any; \"bad\"; end; f: fn() -> int := lie; a := [f()]", .message = "expected int" },
        .{ .input = "fn s(x:string) -> string; x; end; fn lie_fn() -> any; s; end; f: fn() -> fn(int) -> int := lie_fn; a := [f()]", .message = "expected fn(int) -> int" },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |optimize| {
            var diagnostic: ?Diagnostic = null;
            var program = try compile(std.testing.allocator, case.input, "rt-ret.huak", .{ .optimize = optimize }, &diagnostic);
            defer program.deinit();
            var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer machine.deinit();
            try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
            try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), case.message) != null);
        }
    }
}
