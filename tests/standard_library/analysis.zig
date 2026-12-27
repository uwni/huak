const run = @import("partition.zig").run;

test "expr analysis - all queries bind one free slot without executing defaults" {
    try run(
        \\import expr
        \\import assertions.assert
        \\calls := []
        \\fn next_bias()->float calls += [1]; return 2 end
        \\fn line(a:float,b:float,x:float; gain:float=1,bias:float=next_bias())->float
        \\    return (x-a)*gain+b-bias
        \\end
        \\fn above(a:float,b:float,x:float; gain:float=1,bias:float=next_bias())->bool
        \\    return (x-a)*gain+b>bias
        \\end
        \\f := line.with(1,gain:4).with(2,gain:2)
        \\g := above.with(1,gain:4).with(2,gain:2)
        \\assert(expr.partition(f,0,4)["status"]=="unsupported")
        \\assert(expr.roots(f,0,4)["status"]=="unsupported")
        \\assert(expr.solve(g,0,4)["status"]=="unsupported")
        \\h := f.with(bias:4)
        \\p := expr.partition(h,0,4)["pieces"]
        \\assert(len(p)==1 and p[0]["first"]==h(0) and p[0]["last"]==h(4))
        \\r := expr.roots(h,0,4)["intervals"]
        \\assert(len(r)==1 and r[0]["kind"]=="point" and r[0]["low"]==2)
        \\s := expr.solve(g.with(bias:4),0,4)["intervals"]
        \\assert(len(s)==1 and s[0]["low"]==2 and not s[0]["left_closed"] and s[0]["high"]==4)
        \\assert(len(calls)==0 and f(1)==0 and len(calls)==1)
    , null);
}

test "expr analysis - suspended operands, locals and eager checks are branch local" {
    try run(
        \\import expr
        \\import assertions.assert
        \\fn f(x:float)->float
        \\    a:=x+1
        \\    b:=a+math.floor(x)
        \\    if x<1 then unused:=x*x; return b end
        \\    if x<2 then return math.sqrt(x-3) end
        \\    return b+math.max(0,x-2.5)
        \\end
        \\p:=expr.partition(f,0,3)
        \\s:=p["pieces"]
        \\assert(p["status"]=="partial" and len(s)==4)
        \\assert(s[0]["kind"]=="curve" and s[0]["first"]==f(0) and s[0]["high"]==1)
        \\assert(s[1]["kind"]=="linear" and s[1]["low"]==2 and s[1]["first"]==f(2))
        \\assert(s[2]["kind"]=="linear" and s[2]["low"]==2.5 and s[2]["last"]==6.5)
        \\assert(s[3]["kind"]=="point" and s[3]["first"]==f(3))
    , null);
}

test "expr analysis - every suspended frame counts towards the logical slot budget" {
    const std = @import("std");
    const a = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "import expr.partition\nimport assertions.assert\nfn steps(x:float");
    // 37 locals and one result per sibling. Both calls fit the separate
    // instruction and piece limits, but only the first fits 32,768 slots.
    for (0..36) |i| try text.print(a, ",a{d}:float=0", .{i});
    try text.appendSlice(a,
        \\)->float
        \\    if x<0 then return x end
        \\    return math.floor(x)
        \\end
        \\p:=partition(steps,-1,800)
        \\assert(p["status"]=="complete" and len(p["pieces"])==802)
        \\q:=partition(steps,-1,900)
        \\assert(q["status"]=="limit" and len(q["pieces"])==0)
        \\assert(partition(steps,-1,1)["status"]=="complete")
    );
    try run(text.items, null);
}

test "expr analysis - result columns survive later queries and remain mutable" {
    try run(
        \\import expr
        \\import assertions.assert
        \\fn f(x:float)->float return 2*x-1 end
        \\fn positive(x:float)->bool return x>0 end
        \\p:=expr.partition(f,0,1)
        \\pieces:=p["pieces"]
        \\roots:=expr.roots(f,0,1)["intervals"]
        \\empty:=expr.solve(positive,-1,0)["intervals"]
        \\fresh:=expr.partition(f,0,1)["pieces"]
        \\pieces[0]["first"]=7
        \\pieces += [fresh[0]]
        \\empty += [roots[0]]
        \\roots[0]=42
        \\assert(p["pieces"][0]["first"]==7 and pieces[1]["first"]==-1)
        \\assert(len(empty)==1 and empty[0]["low"]==0.5 and roots[0]==42)
    , null);
}

test "expr audit - selected values retain their type and ties choose the first argument" {
    try run(
        \\import expr
        \\import assertions.assert
        \\fn f(x:float)->float return math.min(x,1)+9007199254740992-9007199254740992 end
        \\fn g(x:float)->bool return math.min(x,1)+9007199254740992-9007199254740992==1 end
        \\fn h(x:float)->bool return math.min(1,x)+9007199254740992-9007199254740992==1 end
        \\fn k(x:float)->bool return math.max(x,1)+9007199254740992-9007199254740992==1 end
        \\fn c(x:float)->bool return math.min(1,1.0)+9007199254740992-9007199254740992==1 end
        \\p := expr.partition(f,2,3)
        \\s := p["pieces"][0]
        \\assert(p["status"]=="complete" and s["first"]==f(2) and s["last"]==f(3))
        \\assert(len(expr.solve(g,2,3)["intervals"])==1)
        \\for pred in [g,h,k,c] do
        \\    q := expr.solve(pred,0,2)
        \\    assert(q["status"]=="complete")
        \\    for x in [0.0,1.0,1.0000000000000002,2.0] do
        \\        found := false
        \\        for d in q["intervals"] do
        \\            if (x>d["low"] or (x==d["low"] and d["left_closed"])) and (x<d["high"] or (x==d["high"] and d["right_closed"])) then found=true end
        \\        end
        \\        assert(found==pred(x))
        \\    end
        \\end
    , null);
}

test "expr partition - equivalent branches share the certified brackets across parameter bindings" {
    try run(
        \\import expr
        \\import assertions.assert
        \\fn polynomial(c:float,x:float)->float return x*x-c end
        \\fn folded(c:float,x:float)->float return math.sqrt((x*x-c)*(x*x-c)) end
        \\fn absval(c:float,x:float)->float return math.abs(x*x-c) end
        \\fn gap(c:float,x:float)->float return math.sqrt(x*x-c) end
        \\fn cap(c:float,x:float)->float return math.sqrt(c-x*x) end
        \\fn lifted(c:float,x:float)->float return math.sqrt((x*x-c)^2+1e-30) end
        \\fn branch(a:float,x:float)->float return math.min(a,1/x) end
        \\fn nonneg(c:float,x:float)->bool return math.sin(c*x)<=1 and -1<=math.cos(x*c) end
        \\for i in 1:64 do
        \\    c:=i/8
        \\    s:=expr.partition(folded.with(c),-3,3)["pieces"]
        \\    t:=expr.partition(absval.with(c),-3,3)["pieces"]
        \\    assert(len(s)==3 and len(t)==3 and s[1]["left"]=="corner" and s[1]["right"]=="corner")
        \\    roots:=expr.roots(polynomial.with(c),-3,3)["intervals"]
        \\    for pieces in [s,t] do
        \\        assert(pieces[1]["low"]>=roots[0]["low"] and pieces[1]["low"]<=roots[0]["high"])
        \\        assert(pieces[1]["high"]>=roots[1]["low"] and pieces[1]["high"]<=roots[1]["high"])
        \\    end
        \\    assert(len(expr.partition(lifted.with(c),-3,3)["pieces"])==1)
        \\    outside:=expr.partition(gap.with(c),-3,3)["pieces"]
        \\    inside:=expr.partition(cap.with(c),-3,3)["pieces"]
        \\    assert(len(outside)==2 and outside[0]["right_vertical"] and outside[1]["left_vertical"])
        \\    assert(len(inside)==1 and inside[0]["left_vertical"] and inside[0]["right_vertical"])
        \\    assert(expr.partition(branch.with(c),-3,3)["pieces"][0]["last"]==none)
        \\    truth:=expr.solve(nonneg.with(c),-3,3)["intervals"]
        \\    assert(len(truth)==1 and truth[0]["low"]==-3 and truth[0]["high"]==3)
        \\end
    , null);
}

test "expr audit - extended bounds cannot certify a non-finite predicate" {
    // Excluding only zero still admits subnormal arguments whose
    // reciprocals overflow. This path must agree with a direct call.
    try run(
        \\import expr
        \\fn f(x:float)->bool return x!=0 and 1/x<1 end
        \\p:=expr.solve(f,-1,1)
    , .{ .message = "non-finite" });
    try run(
        \\import expr
        \\fn f(x:float)->bool return 1e308/x>0 end
        \\p:=expr.solve(f,0.25,0.5)
    , .{ .message = "non-finite" });
    try run(
        \\import expr
        \\fn f(x:float)->bool a:=1e308/x; return true end
        \\p:=expr.solve(f,0,1)
    , .{ .message = "non-finite" });
    try run(
        \\import expr
        \\fn f(x:float)->float if 1e308/x>0 then return 1 end; return 2 end
        \\p:=expr.partition(f,0.25,0.5)
    , .{ .message = "non-finite" });
    try run(
        \\import expr
        \\import assertions.assert
        \\fn f(x:float)->bool return x>=1 and 1e308/x>0 end
        \\assert(expr.solve(f,0.25,2)["intervals"][0]["low"]==1)
    , null);
}

test "expr audit - a log singularity can have a finite one-sided product or reciprocal" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn f(x:float)->float if x==0 then return 0 end; return x*math.log(x) end
        \\fn g(x:float)->float return 1/math.log(x) end
        \\fn h(x:float)->float return 1/(1/(x-0.5)) end
        \\fn scaled(x:float)->float return (2*math.log(x)+3)*x end
        \\fn quotient(x:float)->float return math.log10(x)/(1/x) end
        \\fn offset(x:float)->float return math.log(2-x)*(2-x) end
        \\fn slow(x:float)->float return (x*x)*math.log(x) end
        \\fn pole(x:float)->float return math.log(x)/x end
        \\fn removable(x:float)->float return x*x*x/x end
        \\fn cubic(x:float)->float return x^3*math.log(x) end
        \\s:=partition(f,0,2,ymin:-1,ymax:2)["pieces"]
        \\assert(s[1]["first"]==0 and s[1]["left_vertical"])
        \\assert(partition(g,0,0.5)["pieces"][0]["first"]==0)
        \\assert(partition(h,0,1)["pieces"][0]["last"]==0)
        \\for branch in [scaled,quotient] do
        \\    d:=partition(branch,0,2)["pieces"][0]
        \\    assert(d["first"]==0 and d["left_vertical"])
        \\end
        \\assert(partition(offset,0,2)["pieces"][0]["right_vertical"])
        \\assert(not partition(slow,0,2)["pieces"][0]["left_vertical"])
        \\assert(partition(pole,0,2)["pieces"][0]["first"]==none)
        \\for u in [removable,cubic] do assert(partition(u,0,1)["pieces"][0]["first"]==0) end
    , null);
}

test "expr audit - inactive extremum arm cannot hide a pole" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn a(x:float)->float return math.max(0,1/x) end
        \\fn b(x:float)->float return math.max(1/x,0) end
        \\fn c(x:float)->float return math.min(1,1/x) end
        \\fn d(x:float)->float return math.min(1/x,1) end
        \\fn branch(x:float)->float if x<0 then return 0 end; return 1/x end
        \\for f in [a,b,branch] do
        \\    s:=partition(f,-2,2)["pieces"]
        \\    assert(s[1]["first"]==none and s[1]["left"]=="singular")
        \\    assert(partition(f,-2,2,ymin:-1,ymax:2)["pieces"][1]["low"]==0.5)
        \\end
        \\for f in [c,d] do assert(partition(f,-2,2)["pieces"][0]["last"]==none) end
    , null);
}

test "expr audit - nonrepresentable polynomial zeros distinguish contacts from crossings" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn square(x:float)->float return math.sqrt((x*x-2)*(x*x-2)) end
        \\fn raised(x:float)->float return math.sqrt((x*x-2)^2+1e-30) end
        \\fn cap(x:float)->float return math.sqrt(1-2*x*x) end
        \\fn fourth(x:float)->float return math.sqrt((x*x-2)^4) end
        \\s:=partition(square,-2,2)["pieces"]
        \\assert(len(s)==3 and s[1]["left"]=="corner" and s[1]["right"]=="corner")
        \\assert(s[1]["first"]==square(s[1]["low"]) and s[1]["last"]==square(s[1]["high"]))
        \\assert(len(partition(raised,-2,2)["pieces"])==1)
        \\b:=partition(fourth,-2,2)["pieces"]
        \\assert(len(b)==3 and b[1]["left"]=="c1" and b[1]["right"]=="c1")
        \\a:=partition(cap,-1,1)["pieces"][0]
        \\assert(a["left"]=="vertical" and a["right"]=="vertical" and a["first"]==cap(a["low"]))
    , null);
}

test "expr audit - equivalent syntax and non-strict enclosures avoid exhausting the solver" {
    try run(
        \\import expr
        \\import assertions.assert
        \\fn f(x:float)->float return math.min(x+1,x+1) end
        \\fn g(x:float)->float r:=x+1; return math.min(r,r) end
        \\fn bounded(x:float)->bool return math.sin(x)>1 end
        \\fn total(x:float)->bool return -1<=math.cos(x) end
        \\for h in [f,g] do
        \\    r:=expr.partition(h,-2,2)
        \\    assert(r["status"]=="complete" and len(r["pieces"])==1 and r["pieces"][0]["last"]==3)
        \\end
        \\a:=expr.solve(bounded,-2,2)
        \\assert(a["status"]=="complete" and len(a["intervals"])==0)
        \\b:=expr.solve(total,-2,2)
        \\assert(b["status"]=="complete" and len(b["intervals"])==1)
    , null);
}

test "expr audit - branch connectivity is independent of one-sided vertical tangents" {
    try run(
        \\import expr.partition
        \\import assertions.assert
        \\fn arcs(x:float)->float return math.sqrt(x*x-1) end
        \\fn jump(x:float)->float if x<0 then return 1 end; return math.sqrt(x) end
        \\s:=partition(arcs,-2,2)["pieces"]
        \\assert(s[0]["right"]=="gap" and s[1]["left"]=="gap")
        \\assert(s[0]["right_vertical"] and s[1]["left_vertical"])
        \\j:=partition(jump,-1,1)["pieces"]
        \\assert(j[1]["left"]=="jump" and j[1]["left_vertical"] and not j[0]["right_vertical"])
    , null);
}

test "expr audit - exact roots do not evaluate local polynomials at floating endpoints" {
    try run(
        \\import expr.roots
        \\import assertions.assert
        \\fn p(x:float)->float y:=x*x; return y-1 end
        \\fn q(x:float)->float return x*x-1 end
        \\for f in [p,q] do
        \\    r:=roots(f,-1e200,1e200)["intervals"]
        \\    assert(len(r)==2 and r[0]["low"]==-1 and r[1]["high"]==1)
        \\end
        \\fn big(x:float)->float return x/9007199254740993-1 end
        \\s:=roots(big,0,1e16)["intervals"][0]
        \\assert(s["kind"]=="bracket" and s["low"]==9007199254740992 and s["high"]==9007199254740994)
    , null);
    try run(
        \\import expr
        \\fn bad(x:float)->float a:=x/0; return x end
        \\r:=expr.roots(bad,-1,1)
    , .{ .message = "division by zero", .site = "x/0" });
    try run(
        \\import expr
        \\fn bad(x:float)->float a:=x+1; b:=a/0+1; return x end
        \\r:=expr.roots(bad,-1,1)
    , .{ .message = "division by zero", .site = "a/0" });
}

test "expr roots cannot expose several distinct roots as one binary64 bracket" {
    try run(
        \\import expr.roots
        \\import assertions.assert
        \\fn f(x:float)->float t:=3*x-1; return t*t-1e-40 end
        \\r:=roots(f,0,1)
        \\assert(r["status"]=="limit" and len(r["intervals"])==0)
    , null);
}

test "expr audit - unreachable open bins never execute in a machine predicate" {
    try run(
        \\import expr.solve
        \\import assertions.assert
        \\fn f(x:float)->bool return x>1 and x<1.0000000000000002 end
        \\fn g(x:float)->bool return x>1 and x<1.0000000000000002 and 2*x>0 end
        \\fn h(x:float)->bool if x>1 and x<1.0000000000000002 then return 1/0>0 end; return false end
        \\for p in [f,g,h] do
        \\    s:=solve(p,0,2)
        \\    assert(s["status"]=="complete" and len(s["intervals"])==0)
        \\end
    , null);
}
