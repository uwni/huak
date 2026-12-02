//! Several mixfix templates per callable and per head word: each call keeps the group of the template it was read with, templates sharing a head part at a word, and overlapping templates are refused where they are declared.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const l = huak.language;
const options = @import("test_options");
const ModuleSource = @import("../support/modules.zig").ModuleSource;
const harness = @import("harness.zig");

/// Runs the program and reads its integer globals.
fn globals(library: *typst.Library, program: *const l.bytecode.Program, names: []const []const u8, values: []i64) !void {
    var runtime = try l.Runtime.init(t.allocator, t.allocator, library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, program, runtime.host(), .{});
    defer machine.deinit();
    try harness.execute(&machine);
    for (names, values) |name, *value| value.* = machine.getGlobal(name).?.int;
}

const where_templates =
    \\precedence attributes below logical_or; associativity left end
    \\export fn above(layer:int, high:int, low:int)->int return 100*layer+10*high+low end
    \\export fn below(layer:int, low:int, high:int)->int return 0-(100*layer+10*high+low) end
    \\mixfix(above) _ where _ > _ in attributes
    \\mixfix(below) _ where _ < _ in attributes
;

test "a callable keeps several templates and each call takes its template's group" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\fn joined(a:int, b:int)->int return 10*a+b end
        \\mixfix(joined) _ loosely _ in addition
        \\mixfix(joined) _ tightly _ in multiplication
        \\mixfix(joined) joined _ with _ in unary
        \\loose:=1+2 loosely 3
        \\tight:=1+2 tightly 3
        \\spelled:=joined 4 with 5
        \\ordinary:=joined(6, 7)
    );
    defer program.deinit();
    var values: [4]i64 = undefined;
    try globals(&library, &program, &.{ "loose", "tight", "spelled", "ordinary" }, &values);
    // Addition groups to the left: (1+2) loosely 3. Multiplication binds
    // tighter than addition: 1+(2 tightly 3).
    try t.expectEqualSlices(i64, &.{ 33, 24, 45, 67 }, &values);
}

test "templates sharing a head part at a word and call different functions" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source = where_templates ++
        \\
        \\fn counted(yes:bool)->int
        \\    if yes then return 1 end
        \\    return 0
        \\end
        \\first:=1 where 2 > 3
        \\second:=1 where 2 < 3
        \\summed:=1 where 2+3 > 4
        \\nested:=1 where counted(2 > 1) > 0
        \\compared:=0
        \\if 2 > 1 and 1 < 2 then compared=1 end
    ;
    var program = try harness.compile(&library, source);
    defer program.deinit();
    var values: [5]i64 = undefined;
    try globals(&library, &program, &.{ "first", "second", "summed", "nested", "compared" }, &values);
    try t.expectEqualSlices(i64, &.{ 123, -132, 154, 110, 1 }, &values);
}

test "templates sharing a head travel through exports and re-exports" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const modules = [_]ModuleSource{
        .{ .name = "/native/where.huak", .source = where_templates ++ "\nexport attributes" },
        .{ .name = "/native/bridge.huak", .source = "import \"where.huak\".{above as over, below as under}\nexport over, under" },
    };
    const sources = [_][]const u8{
        "import \"where.huak\".*\nfirst:=1 where 2 > 3\nsecond:=1 where 2 < 3\n",
        "import \"bridge.huak\".*\nfirst:=1 where 2 > 3\nsecond:=1 where 2 < 3\n",
        // A namespace import reaches the templates through its name.
        "import \"where.huak\" as w\nfirst:=1 w.where 2 > 3\nsecond:=1 w.where 2 < 3\n",
    };
    for (sources) |source| {
        var program = try harness.compileModules(&library, source, &modules);
        defer program.deinit();
        var values: [2]i64 = undefined;
        try globals(&library, &program, &.{ "first", "second" }, &values);
        try t.expectEqualSlices(i64, &.{ 123, -132 }, &values);
        for (program.modules) |module| {
            if (!std.mem.eql(u8, module.name, "/native/where.huak")) continue;
            for (module.exports) |exposed| if (exposed.target == .function) {
                try t.expectEqual(@as(usize, 0), exposed.mixfix[0].len);
                try t.expectEqual(@as(usize, 1), exposed.mixfix[1].len);
                try t.expectEqualStrings("where", exposed.mixfix[1][0].head);
            };
        }
    }
}

test "overlapping templates are refused where they are declared" {
    const functions = "fn f(a:int, b:int)->int return a end\nfn g(a:int, b:int, c:int)->int return a end\n";
    const cases = [_]struct { source: []const u8, message: []const u8 }{
        // One template ends where the other goes on.
        .{ .source = functions ++ "mixfix(f) _ w _ in addition\nmixfix(g) _ w _ x _ in addition", .message = "must part at a word" },
        // An argument where the other has a word.
        .{ .source = functions ++ "mixfix(g) h _ x _ in unary\nmixfix(f) h y _ in unary", .message = "must part at a word" },
        .{ .source = functions ++ "mixfix(f) _ w _ in addition\nmixfix(g) _ w _ in addition", .message = "conflicting mixfix operator 'w'" },
        .{ .source = functions ++ "mixfix(f) _ w _ in addition\nmixfix(f) _ w _ in multiplication", .message = "duplicate mixfix binding 'f'" },
        // With several templates in play, no word names none of them.
        .{ .source = where_templates ++ "\nfirst:=1 where 2\n", .message = "expected mixfix word '>' or '<'" },
        .{ .source = where_templates ++ "\nfirst:=1 where 2 >= 3\n", .message = "expected mixfix word '>' or '<'" },
    };
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for (cases) |case| {
        var diagnostic: ?l.compiler.Diagnostic = null;
        try t.expectError(error.LanguageError, l.compiler.compile(t.allocator, case.source, "/native/main.huak", .{ .source_parser = .init(&library) }, &diagnostic));
        const text = diagnostic.?.text();
        if (std.mem.find(u8, text, case.message) == null) {
            std.debug.print("for:\n{s}\nexpected '{s}', got '{s}'\n", .{ case.source, case.message, text });
            return error.UnexpectedDiagnostic;
        }
    }
}
