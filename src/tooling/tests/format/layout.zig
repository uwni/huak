//! Trailing-comma multiline layout, single-line collapsing, parameter semicolon
//! placement, nested calls/blocks, comments, and non-list preservation.
const std = @import("std");
const source = @import("../../../language/source.zig");
const Frontend = @import("../../Frontend.zig");
const format = @import("../../format.zig");

fn expectFormat(input: []const u8, expected: []const u8) !void {
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var diagnostic: ?source.Diagnostic = null;
    const result = try format.format(&frontend, input, "/tmp/layout.huak", &diagnostic);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings(expected, result);
    const again = try format.format(&frontend, result, "/tmp/layout.huak", &diagnostic);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(result, again);
}

test "trailing comma expands formal parameters and removing it collapses back to one line" {
    try expectFormat(
        \\fn add(a:int, b:int = 1,) -> int
        \\return a+b
        \\end
        \\
    ,
        \\fn add(
        \\    a:int,
        \\    b:int = 1,
        \\) -> int
        \\    return a+b
        \\end
        \\
    );
    try expectFormat(
        \\fn add(
        \\    a:int,
        \\    b:int = 1
        \\) -> int
        \\    return a+b
        \\end
        \\
    ,
        \\fn add(a:int, b:int = 1) -> int
        \\    return a+b
        \\end
        \\
    );
    try expectFormat(
        \\fn single(x:int,) -> int return x end
        \\
    ,
        \\fn single(
        \\    x:int,
        \\) -> int return x end
        \\
    );
    try expectFormat(
        \\fn empty(
        \\) -> int return 0 end
        \\
    ,
        \\fn empty() -> int return 0 end
        \\
    );
}

test "parameter semicolon attaches to last positional param or takes its own line when pure named or after comma" {
    try expectFormat(
        \\export fn project(shapes:list, view:int; tolerance:float = 0.01, faces:bool = true,) -> list
        \\return shapes
        \\end
        \\
    ,
        \\export fn project(
        \\    shapes:list,
        \\    view:int;
        \\    tolerance:float = 0.01,
        \\    faces:bool = true,
        \\) -> list
        \\    return shapes
        \\end
        \\
    );
    try expectFormat(
        \\fn separated(a:int, b:int,; c:int, d:int = 2,) -> int
        \\return a+b+c+d
        \\end
        \\
    ,
        \\fn separated(
        \\    a:int,
        \\    b:int,
        \\    ;
        \\    c:int,
        \\    d:int = 2,
        \\) -> int
        \\    return a+b+c+d
        \\end
        \\
    );
    try expectFormat(
        \\fn pure(; a:int, b:bool = false,) -> int
        \\return a
        \\end
        \\
    ,
        \\fn pure(
        \\    ;
        \\    a:int,
        \\    b:bool = false,
        \\) -> int
        \\    return a
        \\end
        \\
    );
    try expectFormat(
        \\fn spread(head:int, rest:int...; sep:string = ",",) -> int
        \\return head
        \\end
        \\
    ,
        \\fn spread(
        \\    head:int,
        \\    rest:int...;
        \\    sep:string = ",",
        \\) -> int
        \\    return head
        \\end
        \\
    );
    try expectFormat(
        \\fn collapsed(
        \\    shapes:list,
        \\    view:int;
        \\    tolerance:float = 0.01
        \\) -> list return shapes end
        \\fn pure_collapsed(
        \\    ;
        \\    a:int,
        \\    b:bool = false
        \\) -> int return a end
        \\
    ,
        \\fn collapsed(shapes:list, view:int; tolerance:float = 0.01) -> list return shapes end
        \\fn pure_collapsed(; a:int, b:bool = false) -> int return a end
        \\
    );
}

test "struct positional headers expand_block headers and calls follow the same trailing comma rule" {
    try expectFormat(
        \\export struct Node(body:string, position:vec2,)
        \\name:string = ""
        \\end
        \\export struct Compact(
        \\    a:int,
        \\    b:int
        \\)
        \\    c:int = 0
        \\end
        \\expand_block panel(x:int; flag:bool = false,)
        \\...
        \\end
        \\flag := true
        \\n := Node("A", (0, 0), name: "a",)
        \\c := Compact(
        \\    1,
        \\    2,
        \\    c: 3
        \\)
        \\p := panel(1, flag:,) do end
        \\
    ,
        \\export struct Node(
        \\    body:string,
        \\    position:vec2,
        \\)
        \\    name:string = ""
        \\end
        \\export struct Compact(a:int, b:int)
        \\    c:int = 0
        \\end
        \\expand_block panel(
        \\    x:int;
        \\    flag:bool = false,
        \\)
        \\    ...
        \\end
        \\flag := true
        \\n := Node(
        \\    "A",
        \\    (0, 0),
        \\    name: "a",
        \\)
        \\c := Compact(1, 2, c: 3)
        \\p := panel(
        \\    1,
        \\    flag:,
        \\) do end
        \\
    );
}

test "calls with UFCS chains parenthesized callees lists dicts and imports expand and collapse" {
    try expectFormat(
        \\import math.{sin, cos,}
        \\import paint.{
        \\    rgb,
        \\    circle
        \\}
        \\fn add(a:int, b:int) -> int return a+b end
        \\fn step(a:int, b:int, c:int) -> int return a+b+c end
        \\chained := 1.add(2,).step(3, 4,)
        \\parens := ((add))(1, 2,)
        \\items := [1, 2, 3,]
        \\compact_items := [
        \\    1,
        \\    2
        \\]
        \\table := {"a": 1, "b": 2,}
        \\compact_table := {
        \\    "a": 1,
        \\    "b": 2
        \\}
        \\s := sin(0deg) + cos(0deg)
        \\c := rgb(0, 0, 0)
        \\p := circle((0, 0), 1)
        \\
    ,
        \\import math.{
        \\    sin,
        \\    cos,
        \\}
        \\import paint.{rgb, circle}
        \\fn add(a:int, b:int) -> int return a+b end
        \\fn step(a:int, b:int, c:int) -> int return a+b+c end
        \\chained := 1.add(
        \\    2,
        \\).step(
        \\    3,
        \\    4,
        \\)
        \\parens := ((add))(
        \\    1,
        \\    2,
        \\)
        \\items := [
        \\    1,
        \\    2,
        \\    3,
        \\]
        \\compact_items := [1, 2]
        \\table := {
        \\    "a": 1,
        \\    "b": 2,
        \\}
        \\compact_table := {"a": 1, "b": 2}
        \\s := sin(0deg) + cos(0deg)
        \\c := rgb(0, 0, 0)
        \\p := circle((0, 0), 1)
        \\
    );
}

test "nested compact and expanded lists compose like zig fmt" {
    try expectFormat(
        \\fn inner(a:int, b:int) -> int return a+b end
        \\fn outer(x:int, y:int) -> int return x+y end
        \\a := outer(1, inner(2, 3,))
        \\b := outer(
        \\    1,
        \\    inner(
        \\        2,
        \\        3,
        \\    )
        \\)
        \\c := outer(1, inner(2, 3,),)
        \\d := outer(inner(2, 3,), 4)
        \\e := outer(
        \\    inner(
        \\        2,
        \\        3
        \\    ),
        \\    4,
        \\)
        \\
    ,
        \\fn inner(a:int, b:int) -> int return a+b end
        \\fn outer(x:int, y:int) -> int return x+y end
        \\a := outer(1, inner(
        \\    2,
        \\    3,
        \\))
        \\b := outer(1, inner(
        \\    2,
        \\    3,
        \\))
        \\c := outer(
        \\    1,
        \\    inner(
        \\        2,
        \\        3,
        \\    ),
        \\)
        \\d := outer(inner(
        \\    2,
        \\    3,
        \\), 4)
        \\e := outer(
        \\    inner(2, 3),
        \\    4,
        \\)
        \\
    );
}

test "nested block expressions and loop headers inside expanded lists indent accurately" {
    try expectFormat(
        \\fn with_block(a:int = block;x := 1;x;end; b:int = 2,) -> int return a+b end
        \\fn take(x:int, y:int) -> int return x+y end
        \\fn run() -> int
        \\v := take(
        \\block
        \\if true then
        \\1
        \\else
        \\2
        \\end
        \\end,
        \\1 +
        \\2,
        \\)
        \\total := 0
        \\for x in [1, 2,] do
        \\total = total + x
        \\end
        \\return v + total
        \\end
        \\
    ,
        \\fn with_block(
        \\    a:int = block;x := 1;x;end;
        \\    b:int = 2,
        \\) -> int return a+b end
        \\fn take(x:int, y:int) -> int return x+y end
        \\fn run() -> int
        \\    v := take(
        \\        block
        \\            if true then
        \\                1
        \\            else
        \\                2
        \\            end
        \\        end,
        \\        1 +
        \\            2,
        \\    )
        \\    total := 0
        \\    for x in [
        \\        1,
        \\        2,
        \\    ] do
        \\        total = total + x
        \\    end
        \\    return v + total
        \\end
        \\
    );
}

test "comments prevent collapsing and preserve inline comments and section blank lines" {
    try expectFormat(
        \\fn f(
        \\    // first group
        \\    a:int,
        \\
        \\    // second group
        \\    b:int; // named below
        \\    c:int = 1, // last
        \\) -> int
        \\    return a+b+c
        \\end
        \\fn empty_note(
        \\    // none yet
        \\) -> int return 0 end
        \\x := f(
        \\    1, // keep multiline without trailing comma
        \\    2
        \\)
        \\y := f(
        \\
        \\    1,
        \\    2,
        \\
        \\)
        \\
    ,
        \\fn f(
        \\    // first group
        \\    a:int,
        \\
        \\    // second group
        \\    b:int; // named below
        \\    c:int = 1, // last
        \\) -> int
        \\    return a+b+c
        \\end
        \\fn empty_note(
        \\    // none yet
        \\) -> int return 0 end
        \\x := f(
        \\    1, // keep multiline without trailing comma
        \\    2
        \\)
        \\y := f(
        \\    1,
        \\    2,
        \\)
        \\
    );
}

test "comment before semicolon keeps semicolon on its own line without swallowing it" {
    try expectFormat(
        \\fn f(
        \\    a:int // positional
        \\    ;
        \\    b:int = 1,
        \\) -> int return a+b end
        \\
    ,
        \\fn f(
        \\    a:int // positional
        \\    ;
        \\    b:int = 1,
        \\) -> int return a+b end
        \\
    );
}

test "non-list parens vectors slices and prefix mixfix keep manual line breaks" {
    try expectFormat(
        \\fn wrap(v:vec2) -> vec2 return v end
        \\mixfix(wrap) wrap _ in unary
        \\pt := (
        \\1,
        \\2
        \\)
        \\wrapped := wrap (
        \\3,
        \\4
        \\)
        \\xs := [10, 20, 30]
        \\indexed := xs[
        \\0:1
        \\]
        \\
    ,
        \\fn wrap(v:vec2) -> vec2 return v end
        \\mixfix(wrap) wrap _ in unary
        \\pt := (
        \\    1,
        \\    2
        \\)
        \\wrapped := wrap (
        \\    3,
        \\    4
        \\)
        \\xs := [10, 20, 30]
        \\indexed := xs[
        \\    0:1
        \\]
        \\
    );
}

test "expanded lists inherit CRLF endings from CRLF files" {
    try expectFormat(
        "fn f(a:int,b:int,)->int\r\nreturn a+b\r\nend\r\nx:=f(1,2,)\r\n",
        "fn f(\r\n    a:int,\r\n    b:int,\r\n)->int\r\n    return a+b\r\nend\r\nx := f(\r\n    1,\r\n    2,\r\n)\r\n",
    );
}

test "nested expanded defaults control headers and multiline value colons indent accurately" {
    try expectFormat(
        \\fn check(a:bool, b:bool) -> bool return a and b end
        \\export fn project(shapes:list, view:int; isophotes:list = [0, 0.25, 0.5,],) -> list
        \\if check(true, false,) then
        \\return shapes
        \\elseif check(false, true,) then
        \\return isophotes
        \\end
        \\return shapes
        \\end
        \\struct Box
        \\width:int = 1
        \\height:int = 2
        \\end
        \\b := Box(
        \\width:
        \\10,
        \\height: // explicit
        \\20,
        \\)
        \\
    ,
        \\fn check(a:bool, b:bool) -> bool return a and b end
        \\export fn project(
        \\    shapes:list,
        \\    view:int;
        \\    isophotes:list = [
        \\        0,
        \\        0.25,
        \\        0.5,
        \\    ],
        \\) -> list
        \\    if check(
        \\        true,
        \\        false,
        \\    ) then
        \\        return shapes
        \\    elseif check(
        \\        false,
        \\        true,
        \\    ) then
        \\        return isophotes
        \\    end
        \\    return shapes
        \\end
        \\struct Box
        \\    width:int = 1
        \\    height:int = 2
        \\end
        \\b := Box(
        \\    width:
        \\        10,
        \\    height: // explicit
        \\        20,
        \\)
        \\
    );
}

test "list comprehensions preserve handwritten line breaks and do not open block indentation" {
    try expectFormat(
        \\squares:=[i^2 for i in 1:10]
        \\positive:=[x for x in squares if x>0]
        \\
    ,
        \\squares := [i^2 for i in 1:10]
        \\positive := [x for x in squares if x > 0]
        \\
    );
    try expectFormat(
        \\import math.{cos, sin}
        \\r:=10mm
        \\points:=[
        \\(r * cos(t), r * sin(t))
        \\for t in 0deg:10deg:350deg
        \\if t<180deg
        \\]
        \\after:=1
        \\
    ,
        \\import math.{cos, sin}
        \\r := 10mm
        \\points := [
        \\    (r * cos(t), r * sin(t))
        \\    for t in 0deg:10deg:350deg
        \\    if t < 180deg
        \\]
        \\after := 1
        \\
    );
    try expectFormat(
        \\import paint.*
        \\xs:=[
        \\block
        \\if i>1 then
        \\i*2
        \\else
        \\i
        \\end
        \\end
        \\for i in 1:3
        \\if i!=2
        \\]
        \\pic:=drawing picture(10, 10) do
        \\+draw circle((0, 0), 2)
        \\end
        \\
    ,
        \\import paint.*
        \\xs := [
        \\    block
        \\        if i > 1 then
        \\            i*2
        \\        else
        \\            i
        \\        end
        \\    end
        \\    for i in 1:3
        \\    if i != 2
        \\]
        \\pic := drawing picture(10, 10) do
        \\    +draw circle((0, 0), 2)
        \\end
        \\
    );
}

test "if expressions in assignments, calls, and comprehensions format and indent cleanly" {
    try expectFormat(
        \\fn pick(x:int,y:int)->int
        \\if x>y then
        \\x
        \\else
        \\y
        \\end
        \\end
        \\a:=if true then
        \\1
        \\else
        \\2
        \\end
        \\b:=pick(
        \\if true then
        \\3
        \\else
        \\4
        \\end,
        \\5,
        \\)
        \\c:=[if i>1 then i*2 else i end for i in 1:3 if if true then i!=2 else true end]
        \\
    ,
        \\fn pick(x:int, y:int)->int
        \\    if x > y then
        \\        x
        \\    else
        \\        y
        \\    end
        \\end
        \\a := if true then
        \\    1
        \\else
        \\    2
        \\end
        \\b := pick(
        \\    if true then
        \\        3
        \\    else
        \\        4
        \\    end,
        \\    5,
        \\)
        \\c := [if i > 1 then i*2 else i end for i in 1:3 if if true then i != 2 else true end]
        \\
    );
}

test "function type annotations and polymorphic signatures preserve indentation and semicolon spacing" {
    try expectFormat(
        \\struct Hook
        \\f:(fn(int;tag:string=_)->string?)?=none
        \\end
        \\fn tagged(item, t:string)->type(item)
        \\out:=copy(item)
        \\out.tag=t
        \\out
        \\end
        \\fn id(x)->type(x)
        \\x
        \\end
        \\g:fn(int)->int:=id
        \\
    ,
        \\struct Hook
        \\    f:(fn(int; tag:string = _)->string?)? = none
        \\end
        \\fn tagged(item, t:string)->type(item)
        \\    out := copy(item)
        \\    out.tag = t
        \\    out
        \\end
        \\fn id(x)->type(x)
        \\    x
        \\end
        \\g:fn(int)->int := id
        \\
    );
    try expectFormat(
        \\fn from_comp()->type([i for i in 1:3])
        \\[1, 2, 3]
        \\end
        \\fn from_if(x)->type(if true then x else x end)
        \\x
        \\end
        \\
    ,
        \\fn from_comp()->type([i for i in 1:3])
        \\    [1, 2, 3]
        \\end
        \\fn from_if(x)->type(if true then x else x end)
        \\    x
        \\end
        \\
    );
}
