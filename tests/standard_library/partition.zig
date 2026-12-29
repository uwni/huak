const std = @import("std");
const t = std.testing;
const l = @import("huak").language;
const typst = @import("libtypst");
const options = @import("test_options");
const harness = @import("harness.zig");

const Failure = struct { message: []const u8, site: ?[]const u8 = null };

pub fn run(source: []const u8, failure: ?Failure) !void {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library, source, optimize);
        defer program.deinit();
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        if (failure) |expected| {
            try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
            const detail = machine.failure.?;
            try t.expect(std.mem.find(u8, detail.text(), expected.message) != null);
            if (expected.site) |site| {
                const span = detail.diagnostic.span;
                try t.expectEqualStrings(site, source[span.start..span.end]);
            }
        } else try harness.execute(&machine);
        try t.expectEqual(0, runtime.expressionProgram().nodes.len);
    }
}

test "expr.partition respects branch order, open endpoints, defaults and .with bindings" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn wave(a:float,x:float; width:float=2) -> float
        \\    last := a+width
        \\    if x < a then return 0 elseif x < a-1 then return 1/0 end
        \\    if last >= x then
        \\        if x == a then return 7 end
        \\        return (x-a)/width
        \\    end
        \\    return x*x
        \\end
        \\p := partition(wave.with(1),0,5)
        \\assert(p["status"] == "partial")
        \\s := p["pieces"]
        \\assert(len(s) == 4 and s[0]["high"] == 1 and not s[0]["right_closed"])
        \\assert(s[1]["kind"] == "point" and s[1]["first"] == 7)
        \\assert(s[2]["kind"] == "linear" and not s[2]["left_closed"] and s[2]["right_closed"])
        \\assert(s[2]["first"] == 0 and s[2]["last"] == 1)
        \\assert(s[3]["kind"] == "curve" and s[3]["first"] == 9 and s[3]["last"] == 25)
        \\q := partition(wave.with(2,width:3),0,5)
        \\assert(q["status"] == "complete" and q["pieces"][0]["high"] == 2)
        \\assert(s[0]["high"] == 1)
        \\fn needle(x:float) -> float
        \\    if x != 1 and x < 1.0000000000000002 then return -1 else return 3 end
        \\end
        \\r := partition(needle,0,2)["pieces"]
        \\assert(len(r)==4 and r[1]["kind"]=="point" and r[1]["first"]==3)
        \\assert(r[2]["low"]==1 and r[2]["high"]==1.0000000000000002)
        \\assert(not r[2]["left_closed"] and not r[2]["right_closed"])
        \\assert(partition(needle,1,1)["pieces"][0]["first"]==3)
    , null);
}

test "expr.partition never runs callbacks and preserves the rounded comparison boundary" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\events := []
        \\fn log(x:float) -> float events += [x]; return 0 end
        \\fn call(x:float) -> float return log(x) end
        \\fn step(x:int) -> float events += [x]; return x%3 end
        \\fn shifted(x:float) -> float if 2*x+1 < 3 then return 1 end; return 0 end
        \\fn large(x:float) -> float if x < 9007199254740993 then return 1 end; return 0 end
        \\fn cancel(x:float) -> float return (1e30+x)-1e30 end
        \\for f in [log,call,large] do
        \\    p := partition(f,0,2)
        \\    assert(p["status"]=="unsupported" and len(p["pieces"])==0)
        \\end
        \\assert(partition(step,-2,7)["status"]=="integer" and len(events)==0)
        \\s := partition(shifted,0,2)["pieces"]
        \\assert(len(s)==2 and s[0]["high"]==0.9999999999999999 and s[1]["left"]=="jump")
        \\c := partition(cancel,0,1)
        \\assert(c["status"]=="partial" and c["pieces"][0]["last"]==cancel(1))
    , null);
}

test "expr.partition surfaces reachable errors separately from unsupported code" {
    try run(
        \\import expr
        \\import assertions.assert
        \\fn eager(x:float) -> float unused := math.sqrt(x); return 0 end
        \\p := expr.partition(eager,-1,1)
        \\assert(p["pieces"][0]["low"]==0 and p["pieces"][0]["left_closed"])
        \\assert(expr.partition(eager,-2,-1)["status"]=="empty")
    , null);
    try run(
        \\import expr
        \\fn bad(x:float) -> float if x == 0.001 then return 1/0 end; return 0 end
        \\p := expr.partition(bad,0,1)
    , .{ .message = "division by zero", .site = "1/0" });
    try run(
        \\import expr
        \\fn f(x:float) -> float return x end
        \\p := expr.partition(f,1,0)
    , .{ .message = "low <= high" });
}

test "expr.partition composes shared expressions and checks unary domains at the selected ends" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn curve(x:float) -> float
        \\    if not (x >= 0) then return math.sqrt(-x) end
        \\    if x <= 1 then return math.sin(x)+math.cos(x^2) end
        \\    z := x-1
        \\    return math.abs(z)+math.pow(z,2)
        \\end
        \\p := partition(curve,-4,2)
        \\s := p["pieces"]
        \\assert(p["status"] == "partial" and len(s)==3)
        \\assert(s[0]["first"]==2 and s[0]["last"]==0 and not s[0]["right_closed"])
        \\assert(s[1]["first"]==1 and s[1]["last"]==curve(1))
        \\assert(s[2]["first"]==0 and s[2]["last"]==curve(2))
        \\fn multi(x:float) -> float return 1-(x-2)/3 end
        \\l := partition(multi,2,5)["pieces"][0]
        \\assert(l["kind"]=="linear" and l["first"]==1 and l["last"]==0)
        \\fn weighted(x:float) -> float
        \\    v := x/4
        \\    w := v+v
        \\    return w+w
        \\end
        \\assert(partition(weighted,-1,1)["pieces"][0]["kind"]=="linear")
    , null);
}

test "expr.partition limits return no prefix and do not affect a later call" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    try text.appendSlice(t.allocator, "import expr.partition\nimport assertions.assert\nfn deep(x:float)->float return x");
    for (0..65) |_| try text.appendSlice(t.allocator, "+1");
    try text.appendSlice(t.allocator,
        \\ end
        \\fn simple(x:float) -> float return -x end
        \\d := partition(deep,0,1)
        \\assert(d["status"]=="limit" and len(d["pieces"])==0)
        \\assert(partition(simple,0,1)["status"]=="complete")
    );
    try run(text.items, null);
}

test "expr.partition agrees with ordinary calls across reversed, coincident and exterior cuts" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn decision(m:int, x:float; a:float, b:float) -> float
        \\    if m == 0 then
        \\        if a < x and x <= b then return x+4 else return -1 end
        \\    elseif m == 1 then
        \\        if a == x or x == b then return 9 end
        \\        if not (x < a or x > b) then return 1-x end
        \\    elseif m == 2 then
        \\        if x != a then
        \\            if x < b then return -x end
        \\            if x == b then return 3 end
        \\            return 2*(x-b)
        \\        end
        \\    elseif m == 3 then
        \\        if x <= a then return 10 elseif x <= b then return 1-(x-a)/4 end
        \\    end
        \\    return 0
        \\end
        \\for m in 0:3 do
        \\    for k in -5:5 do
        \\        for j in -5:5 do
        \\            f := decision.with(m, a:k/2, b:j/2)
        \\            p := partition(f, -2, 2)
        \\            assert(p["status"] == "complete")
        \\            for i in -16:16 do
        \\                x := i/8
        \\                hits := 0
        \\                for q in p["pieces"] do
        \\                    lo:float := q["low"]; hi:float := q["high"]
        \\                    if (x > lo or (x == lo and q["left_closed"])) and (x < hi or (x == hi and q["right_closed"])) then
        \\                        hits = hits+1
        \\                        first:float := q["first"]; last:float := q["last"]
        \\                        y := first
        \\                        if lo != hi then y = first+(last-first)*((x-lo)/(hi-lo)) end
        \\                        assert(math.abs(f(x)-y) < 1e-12, "mismatched endpoint or slope")
        \\                    end
        \\                end
        \\                assert(hits == 1, "each argument must have one owner")
        \\            end
        \\        end
        \\    end
        \\end
    , null);
}

test "expr.solve matches ordinary calls across multiple intervals and isolated roots" {
    try run(
        \\import expr
        \\import assertions.assert
        \\import math.{sin,abs}
        \\fn test_guard(mode:int, x:float; y:float) -> bool
        \\    if mode == 0 then return 2*x+1 < y
        \\    elseif mode == 1 then return x*x <= y
        \\    elseif mode == 2 then return abs(x-0.5) < y or x == -1
        \\    elseif mode == 3 then return not (x == 0 or (x-1)*(x+1) > y+0.125)
        \\    elseif mode == 4 then return math.floor(2*x) != y
        \\    elseif mode == 5 then return math.min(x,1-x) >= y
        \\    elseif mode == 6 then return abs(x) >= 1e-300 and 1/x < y
        \\    else return sin(x) > y/4 end
        \\end
        \\for m in 0:7 do
        \\    for j in -3:3 do
        \\        p := test_guard.with(m,y:j/2)
        \\        r := expr.solve(p,-4,4)
        \\        assert(r["status"]=="complete")
        \\        assert(r["estimated"]==(m==7))
        \\        for k in -256:256 do
        \\            x := k/64
        \\            hits := 0
        \\            for s in r["intervals"] do
        \\                if (x>s["low"] or (x==s["low"] and s["left_closed"])) and (x<s["high"] or (x==s["high"] and s["right_closed"])) then hits=hits+1 end
        \\            end
        \\            assert(hits<=1 and ((hits==1)==p(x)), "solution does not match original predicate")
        \\        end
        \\    end
        \\end
        \\fn e(x:float)->bool return 2*x+1==1 end
        \\s:=expr.solve(e,-1,1)["intervals"][0]
        \\assert(s["low"]==-1/36028797018963968 and s["high"]==1/18014398509481984)
        \\fn exact(x:float)->bool return x*x==2 end
        \\assert(len(expr.solve(exact,-2,2)["intervals"])==0)
        \\fn cancellation(x:float)->bool return (x-1)*(x+1)>-1 end
        \\uncertain:=expr.solve(cancellation,-4,4)
        \\assert(uncertain["status"]=="limit" and len(uncertain["intervals"])==0)
    , null);
}

test "expr.roots isolates a real polynomial with repeated and non-representable roots" {
    try run(
        \\import expr.roots
        \\import assertions.assert
        \\fn p(x:float)->float return (x*x-2)^2*(x-1)/3 end
        \\r:=roots(p,-2,2)
        \\s:=r["intervals"]
        \\assert(r["status"]=="complete" and len(s)==3)
        \\assert(s[0]["kind"]=="bracket" and not s[0]["left_closed"] and s[0]["low"]==-1.4142135623730951 and s[0]["high"]==-1.414213562373095)
        \\assert(s[1]["kind"]=="point" and s[1]["low"]==1 and s[1]["high"]==1)
        \\assert(s[2]["low"]==1.414213562373095 and s[2]["high"]==1.4142135623730951)
        \\fn large(x:float)->float return x-9007199254740993 end
        \\t := roots(large, 9007199254740992, 9007199254740994)["intervals"]
        \\assert(len(t)==1 and t[0]["kind"]=="bracket" and not t[0]["left_closed"])
        \\fn flat(x:float)->float return (x-1)^2-x*x+2*x-1 end
        \\assert(roots(flat,-2,2)["intervals"][0]["kind"]=="interval")
        \\fn high(x:float)->float return x^13 end
        \\assert(roots(high,-2,2)["status"]=="limit")
        \\fn unknown(x:float)->float return math.cos(x) end
        \\assert(roots(unknown,-2,2)["status"]=="unsupported")
    , null);
}

test "expr.partition differentiates the active arms through second order" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\import math.abs
        \\fn v(x:float)->float return abs(x-0.3) end
        \\fn touch(x:float)->float return math.sqrt(x*x) end
        \\fn c1(x:float)->float return x*abs(x) end
        \\fn c2(x:float)->float return x*x*abs(x) end
        \\fn jump(x:float)->float return math.floor(x) end
        \\fn hole(x:float)->float return x/x end
        \\fn pole(x:float)->float return 1/x end
        \\fn inverse(x:float)->float return x^(-1) end
        \\fn double_pole(x:float)->float return 1/((x*x-2)^2) end
        \\fn log_touch(x:float)->float return math.log((x*x-2)^2) end
        \\fn positive(x:float)->float return 1/((x*x-2)^2+1e-30) end
        \\fn logarithm(x:float)->float return math.log(x) end
        \\fn circle(x:float)->float return math.sqrt(1-x*x) end
        \\for f in [v,touch] do
        \\    s:=partition(f,-1,1)["pieces"]
        \\    assert(len(s)==2 and s[0]["right"]=="corner" and s[1]["left"]=="corner")
        \\end
        \\assert(partition(c1,-1,1)["pieces"][1]["left"]=="curvature")
        \\assert(partition(c2,-1,1)["pieces"][1]["left"]=="c2")
        \\assert(partition(jump,-1,1)["pieces"][0]["right"]=="jump")
        \\assert(partition(hole,-1,1)["pieces"][0]["right"]=="gap")
        \\a:=partition(pole,-1,1)["pieces"]
        \\assert(partition(inverse,-1,1)["pieces"][1]["left"]=="singular")
        \\for f in [double_pole,log_touch] do
        \\    parts := partition(f,-2,2)["pieces"]
        \\    assert(len(parts)==3 and parts[1]["left"]=="singular" and parts[1]["right"]=="singular")
        \\    assert(parts[1]["high"]==1.414213562373095 and parts[2]["low"]==1.4142135623730951)
        \\end
        \\assert(len(partition(positive,-2,2)["pieces"])==1)
        \\assert(len(a)==2 and a[0]["last"]==none and a[1]["first"]==none and not a[0]["right_closed"] and not a[1]["left_closed"])
        \\b:=partition(pole,-1,1,ymin:-8,ymax:8)["pieces"]
        \\assert(len(b)==2 and b[0]["high"]==-0.125 and b[1]["low"]==0.125)
        \\c:=partition(logarithm,-2,2)["pieces"][0]
        \\assert(c["low"]==0 and not c["left_closed"] and c["left"]=="singular")
        \\d:=partition(circle,-2,2)["pieces"][0]
        \\assert(d["low"]==-1 and d["high"]==1 and d["left"]=="vertical" and d["right"]=="vertical")
        \\assert(partition(jump,-1,2000)["status"]=="limit")
    , null);
}

test "symbolic expansion results convert before arithmetic in roots, partition and solve" {
    try run(
        \\import expr
        \\import assertions.assert
        \\expand_block as_float()->float; ...; end
        \\expand_block plain(); ...; end
        \\expand_block check()->bool; ...; end
        \\fn f(x:float)->float
        \\    n:=9007199254740993
        \\    a:=as_float() do n end - 9007199254740992
        \\    b:=plain() do n end - 9007199254740992
        \\    as_float() do x + a - b*0.5 end
        \\end
        \\fn band(x:float)->bool; check() do x<=0.5 end; end
        \\fn bad(x:float;v:any=true)->float; as_float() do v end; x; end
        \\r:=expr.roots(f,-1,1)["intervals"]
        \\p:=expr.partition(f,-1,1)["pieces"]
        \\s:=expr.solve(band,-1,1)["intervals"]
        \\assert(f(0.5)==0 and len(r)==1 and r[0]["low"]==0.5 and r[0]["high"]==0.5)
        \\assert(len(p)==1 and p[0]["first"]==f(-1) and p[0]["last"]==f(1))
        \\assert(len(s)==1 and s[0]["high"]==0.5 and s[0]["right_closed"]==band(0.5))
        \\assert(expr.partition(bad,-1,1)["status"]=="unsupported")
    , null);
    try run(
        \\import expr
        \\expand_block as_float()->float; ...; end
        \\fn bad(x:float)->float; as_float() do x/0 end; end
        \\r:=expr.roots(bad,-1,1)
    , .{ .message = "division by zero", .site = "x/0" });
}

test "expr.partition, expr.solve, and expr.roots support tail-expression and if-expression functions" {
    try run(
        \\import expr.{partition, solve, roots}
        \\import assertions.assert
        \\fn piecewise(x:float) -> float
        \\    if x < 0 then -x else x * x end
        \\end
        \\fn band(x:float) -> bool
        \\    y := if x < 0 then -x else x end
        \\    y < 1
        \\end
        \\fn poly(x:float) -> float
        \\    block
        \\        v := x * x - 4
        \\        v
        \\    end
        \\end
        \\parts := partition(piecewise, -2, 2)["pieces"]
        \\assert(len(parts) == 2 and parts[0]["right"] == "corner" and parts[1]["left"] == "corner")
        \\sol := solve(band, -3, 3)["intervals"]
        \\assert(len(sol) == 1 and sol[0]["low"] == -1 and sol[0]["high"] == 1)
        \\rts := roots(poly, -3, 3)["intervals"]
        \\assert(len(rts) == 2 and rts[0]["low"] == -2 and rts[1]["low"] == 2)
    , null);
}
