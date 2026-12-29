//! Structure-aware source formatting. Native Typst, strings, comments and
//! unnormalized expression spacing keep their original bytes; trailing-comma
//! delimited lists expand one element per line and collapse when the trailing
//! comma is removed.
const std = @import("std");
const Lexer = @import("../language/Lexer.zig");
const Parser = @import("../language/Parser.zig");
const ast = @import("../language/ast.zig");
const source = @import("../language/source.zig");
const Frontend = @import("Frontend.zig");
const structure = @import("format/structure.zig");
const renderer = @import("format/render.zig");

pub const Options = struct {
    pub const min_tab_size: usize = 1;
    pub const max_tab_size: usize = 16;
    tab_size: usize = 4,
    insert_spaces: bool = true,
};

/// The words that open a block, and the one that closes it; and the words
/// that put their line one level out from the block it is in, the block's
/// end and the parts that follow its head. Editors indent by these too.
pub const opens_block = [_]Lexer.Kind{ .kw_fn, .kw_expand_block, .kw_block, .kw_struct, .kw_if, .kw_do, .kw_precedence };
pub const closes_block: Lexer.Kind = .kw_end;
pub const leads_out = [_]Lexer.Kind{ closes_block, .kw_else, .kw_elseif, .kw_then };

pub fn format(frontend: *const Frontend, input: []const u8, path: []const u8, diagnostic: *?source.Diagnostic) ![]u8 {
    return formatWithOptions(frontend, input, path, diagnostic, .{});
}

pub fn formatWithOptions(frontend: *const Frontend, input: []const u8, path: []const u8, diagnostic: *?source.Diagnostic, options: Options) ![]u8 {
    if (options.tab_size < Options.min_tab_size or options.tab_size > Options.max_tab_size) return error.InvalidIndentation;
    var arena = std.heap.ArenaAllocator.init(frontend.allocator);
    defer arena.deinit();
    const graph = try frontend.graph(arena.allocator(), input, path, diagnostic);
    try @import("../language/compiler.zig").checkGraph(frontend.allocator, &graph);
    const unit = graph.units.items[0];
    return formatUnit(frontend.allocator, unit.source_text, unit.script, unit.headers.source_blocks, diagnostic, options);
}

fn formatUnit(
    allocator: std.mem.Allocator,
    input: []const u8,
    script: ast.Script,
    source_blocks: []const source.Span,
    diagnostic: *?source.Diagnostic,
    options: Options,
) ![]u8 {
    const tokens = try structure.analyze(allocator, input, script, source_blocks, diagnostic);
    defer allocator.free(tokens);
    return renderer.render(allocator, input, tokens, options);
}

fn expectFormat(input: []const u8, expected: []const u8, options: Options) !void {
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var diagnostic: ?source.Diagnostic = null;
    const result = try formatWithOptions(&frontend, input, "/tmp/format.huak", &diagnostic, options);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings(expected, result);
    const again = try formatWithOptions(&frontend, result, "/tmp/format.huak", &diagnostic, options);
    defer std.testing.allocator.free(again);
    try std.testing.expectEqualStrings(result, again);
}

test "formatter normalizes assignment comparisons and comma gaps without changing expressions" {
    try expectFormat("param count:int=2\nfn f(a:int,b:int=3)->list\n xs := [a ,b]\nxs+=1\nif a>=b then return xs end\nreturn [1,2] // x = y,z   \nend\nx:=f(count,3)\n", "param count:int = 2\nfn f(a:int, b:int = 3)->list\n    xs := [a, b]\n    xs += 1\n    if a >= b then return xs end\n    return [1, 2] // x = y,z   \nend\nx := f(count, 3)\n", .{});
    try expectFormat("import math.PI as pi\ns:=\"a=b,c\"\nx:=-1\ny:=2*pi\na:=x!=y\nb:=x<y\nc:=x<=y\nd:=x>y\ne:=x==y", "import math.PI as pi\ns := \"a=b,c\"\nx := -1\ny := 2*pi\na := x != y\nb := x < y\nc := x <= y\nd := x > y\ne := x == y\n", .{});
    try expectFormat("fn opt(x:length ? =none)->length ?\nreturn x??5pt\nend\nv:length?:=opt(none)\n", "fn opt(x:length? = none)->length?\n    return x ?? 5pt\nend\nv:length? := opt(none)\n", .{});
}

test "formatter retains semantic validation without executing the checked script" {
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var diagnostic: ?source.Diagnostic = null;
    try std.testing.expectError(error.LanguageError, format(&frontend, "value:int:=\"wrong\"", "/tmp/invalid-format.huak", &diagnostic));
    const formatted = try format(&frontend, "panic(\"formatting must not execute\")", "/tmp/checked-format.huak", &diagnostic);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("panic(\"formatting must not execute\")\n", formatted);
}

test "formatter anchors nested delimiter continuation and closes to the opening line" {
    const input = "fn f(a:int,b:int=2,)->list\nxs:=[a,[b,3,],]\nreturn xs\nend\ny:=f(1,2,)\n";
    const expected = "fn f(\n  a:int,\n  b:int = 2,\n)->list\n  xs := [\n    a,\n    [\n      b,\n      3,\n    ],\n  ]\n  return xs\nend\ny := f(\n  1,\n  2,\n)\n";
    try expectFormat(input, expected, .{ .tab_size = 2 });
    try expectFormat("x:=[[1,2,],]\n", "x := [\n\t[\n\t\t1,\n\t\t2,\n\t],\n]\n", .{ .insert_spaces = false });
}

test "formatter preserves prefix adjacency units unary signs and statement separators" {
    try expectFormat("import math.PI as pi\nfn wrap(x:int)->int return 2*x end\nmixfix(wrap) wrap _ in addition\na:=wrap (2)+3\nb:=wrap(2)+3\npoints:=(1cm,2mm)--(-2cm,+4mm); turn:=2 pi rad\n", "import math.PI as pi\nfn wrap(x:int)->int return 2*x end\nmixfix(wrap) wrap _ in addition\na := wrap (2)+3\nb := wrap(2)+3\npoints := (1cm, 2mm)--(-2cm, +4mm); turn := 2 pi rad\n", .{});
}

test "formatter leaves the distinct execution results of spaced prefixes and adjacent calls intact" {
    const input = "fn wrap(x:int)->int return 2*x end\nmixfix(wrap) wrap _ in addition\na:=wrap (2)+3\nb:=wrap(2)+3\n";
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var diagnostic: ?source.Diagnostic = null;
    const result = try format(&frontend, input, "/tmp/format.huak", &diagnostic);
    defer std.testing.allocator.free(result);
    var before: [2]i64 = undefined;
    for ([_][]const u8{ input, result }, 0..) |text, pass| {
        var program = try frontend.compile(text, "/tmp/format.huak", &diagnostic);
        defer program.deinit();
        var machine = try @import("../language/Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const values: [2]i64 = .{ machine.getGlobal("a").?.int, machine.getGlobal("b").?.int };
        if (pass == 0) before = values else try std.testing.expectEqualDeep(before, values);
        try std.testing.expect(values[0] != values[1]);
    }
}

test "formatter indents branches and explicit header delimiters without changing line boundaries" {
    try expectFormat("fn f(x:int)->int\nif x>0\nthen\nreturn x\nelseif x<0 then\nreturn -x\nelse\nreturn 0\nend\nend\n", "fn f(x:int)->int\n    if x > 0\n    then\n        return x\n    elseif x < 0 then\n        return -x\n    else\n        return 0\n    end\nend\n", .{});
    try expectFormat("x:=(1,2)\n\n// a=b,c  \n", "x := (1, 2)\n\n// a=b,c  \n", .{});
}

test "formatter preserves CRLF endings and comments between multiline arguments" {
    try expectFormat("fn f(a:int,b:int)->int return a+b end\r\nx:=f(\r\n1,  // a=b,c  \r\n2\r\n)\r\n", "fn f(a:int, b:int)->int return a+b end\r\nx := f(\r\n    1, // a=b,c  \r\n    2\r\n)\r\n", .{});
}

test "formatter distinguishes wildcard imports from multiplication continuation" {
    try expectFormat("import paint.*\n// next declaration\nfn foo()->path\nreturn circle with center (0mm,0mm) radius 4cm\nend\nvalue:=(2*\n3)\n", "import paint.*\n// next declaration\nfn foo()->path\n    return circle with center (0mm, 0mm) radius 4cm\nend\nvalue := (2*\n    3)\n", .{});
    try expectFormat("fn foo()->path\nimport \"std/paint.huak\".*\nvalue:=(2*\n3)\nreturn circle with center (0mm,0mm) radius 4cm\nend\n", "fn foo()->path\n    import \"std/paint.huak\".*\n    value := (2*\n        3)\n    return circle with center (0mm, 0mm) radius 4cm\nend\n", .{});
}

test "formatter expands trailing list and import commas to one element per line" {
    try expectFormat("import paint.{circle,}\npoints:=[1,2 , ]\n", "import paint.{\n    circle,\n}\npoints := [\n    1,\n    2,\n]\n", .{});
}

test "formatter releases structure and renderer owners on allocation failures" {
    const input =
        \\fn f(a:int, b:int; c:int = 1,) -> list
        \\    return [a, b, c,]
        \\end
        \\x := f(1, 2, c: 3,)
        \\
    ;
    var parse_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer parse_arena.deinit();
    var parse_diag: ?source.Diagnostic = null;
    var parser = try Parser.init(parse_arena.allocator(), input, .{}, &parse_diag);
    const script = try parser.parse();
    const Check = struct {
        fn run(allocator: std.mem.Allocator, parsed: ast.Script) !void {
            var diagnostic: ?source.Diagnostic = null;
            const result = try formatUnit(allocator, input, parsed, &.{}, &diagnostic, .{});
            allocator.free(result);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{script});
}

test "formatter indents structs and distinguishes value colons from types and slices" {
    const input = "export struct Options\nwidth:int=2\nvalues:list=[1,2]\nend\nvalue:=Options(width :3,values:[1,2])\nvalue.width=4\nvalue.values+=5\nsettings:={\"label\" :\"Ω\",\"range\":value.values[0:1]}\n";
    const expected = "export struct Options\n    width:int = 2\n    values:list = [1, 2]\nend\nvalue := Options(width: 3, values: [1, 2])\nvalue.width = 4\nvalue.values += 5\nsettings := {\"label\": \"Ω\", \"range\": value.values[0:1]}\n";
    try expectFormat(input, expected, .{});
}

test "formatter preserves doc comments, multiline documented positional fields, and symmetric exports" {
    const input =
        \\//! Module header
        \\
        \\/// A box.
        \\export struct Box(
        \\/// Width.
        \\w:length=1cm,
        \\/// Height.
        \\h:length=2cm,
        \\)
        \\/// Hidden kind tag.
        \\_kind:string="box"
        \\end
        \\/// Exported constant.
        \\export UNIT:length:=10mm
        \\/// Exported precedence.
        \\export precedence styling
        \\below addition
        \\associativity left
        \\end
        \\export import math.{sin,cos,}
        \\
    ;
    const expected =
        \\//! Module header
        \\
        \\/// A box.
        \\export struct Box(
        \\    /// Width.
        \\    w:length = 1cm,
        \\    /// Height.
        \\    h:length = 2cm,
        \\)
        \\    /// Hidden kind tag.
        \\    _kind:string = "box"
        \\end
        \\/// Exported constant.
        \\export UNIT:length := 10mm
        \\/// Exported precedence.
        \\export precedence styling
        \\    below addition
        \\    associativity left
        \\end
        \\export import math.{
        \\    sin,
        \\    cos,
        \\}
        \\
    ;
    try expectFormat(input, expected, .{});
}

test "formatter preserves a compound word before an omitted clause" {
    try expectFormat(
        \\fn f(a:int,b:int=1)->int; a+b; end
        \\mixfix(f) tag _ <> with _ in unary
        \\x:=[tag 1 <>,tag 2 <> with 1]
        \\y:=tag 1 <>
        \\print(y)
    ,
        \\fn f(a:int, b:int = 1)->int; a+b; end
        \\mixfix(f) tag _ <> with _ in unary
        \\x := [tag 1 <>, tag 2 <> with 1]
        \\y := tag 1 <>
        \\print(y)
        \\
    , .{});
}

test "formatter keeps compound symbolic mixfix operators intact while spacing comparisons" {
    const input =
        \\fn op(a:int,b:int)->int; a+b; end
        \\fn tag(a:int)->int; a; end
        \\mixfix(op) _ |> _ in path
        \\mixfix(op) _ <-> _ in path
        \\mixfix(op) _ |- _ in path
        \\mixfix(op) _ -| _ in path
        \\mixfix(op) |- _ -| _ in unary
        \\mixfix(tag) tag |> _ in unary
        \\x:=1 |> 2 <-> 3
        \\u:=1|>2<->3
        \\y:=4 |- 5 -| 6
        \\w:=tag |> 1
        \\v:=|- 1 -| 2
        \\m:=1 <->
        \\2
        \\z:=x<=-1
    ;
    const expected =
        \\fn op(a:int, b:int)->int; a+b; end
        \\fn tag(a:int)->int; a; end
        \\mixfix(op) _ |> _ in path
        \\mixfix(op) _ <-> _ in path
        \\mixfix(op) _ |- _ in path
        \\mixfix(op) _ -| _ in path
        \\mixfix(op) |- _ -| _ in unary
        \\mixfix(tag) tag |> _ in unary
        \\x := 1 |> 2 <-> 3
        \\u := 1|>2<->3
        \\y := 4 |- 5 -| 6
        \\w := tag |> 1
        \\v := |- 1 -| 2
        \\m := 1 <->
        \\    2
        \\z := x <= -1
        \\
    ;
    try expectFormat(input, expected, .{});
}

test {
    _ = @import("tests/format/layout.zig");
}
