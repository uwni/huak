//! Tests of the header pre-pass: block ranges, import forms, lexical scopes, record headers and scope ordering.
const std = @import("std");
const source = @import("../../source.zig");
const Parser = @import("../../Parser.zig");
const Options = Parser.Options;
const scanHeaders = Parser.scanHeaders;
const ScopeId = Parser.ScopeId;

test "header scans reuse native Typst block ranges and ignore embedded declarations" {
    const Blocks = struct {
        fn block(_: *anyopaque, input: []const u8) !usize {
            const fixture = if (std.mem.startsWith(u8, input, "[\nimport")) "[\nimport \"ignored\" as ignored\nmixfix(hidden) hidden _ in addition\n]" else "[\n#let prefix = \"@\"\n]";
            try std.testing.expect(std.mem.startsWith(u8, input, fixture));
            return fixture.len;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?source.Diagnostic = null;
    var context: u8 = 0;
    const options: Options = .{ .source_parser = .{ .ptr = &context, .vtable = &.{ .block = Blocks.block } } };
    const headers = try scanHeaders(arena.allocator(),
        \\mixfix(visible) visible _ in addition
        \\theme:=typ.module[
        \\import "ignored" as ignored
        \\mixfix(hidden) hidden _ in addition
        \\]
        \\text:=typ[
        \\#let prefix = "@"
        \\]
        \\import "actual" as actual
        \\block
        \\    mixfix(nested) nested _ in addition
        \\end
    , options, &diagnostic);
    try std.testing.expectEqual(@as(usize, 1), headers.imports.len);
    try std.testing.expectEqualStrings("actual", headers.imports[0].statement.value.imported.path);
    try std.testing.expectEqual(@as(usize, 2), headers.operators.len);
    try std.testing.expectEqual(@as(ScopeId, 0), headers.operators[0].scope);
    try std.testing.expectEqualStrings("visible", headers.operators[0].statement.value.mixfix_binding.target.name);
    try std.testing.expect(headers.operators[1].scope != 0);
}

test "header scans share import forms and keep exported function bodies scoped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?source.Diagnostic = null;
    const headers = try scanHeaders(arena.allocator(),
        \\import paint.{stroke as line, fill}
        \\export fn render()->int
        \\    import hidden.*
        \\    mixfix(nested) nested _ in addition
        \\    return 1
        \\end
        \\import "helpers.huak".*
        \\mixfix(visible) visible _ in addition
    , .{}, &diagnostic);
    try std.testing.expectEqual(@as(usize, 3), headers.imports.len);
    try std.testing.expectEqualStrings("line", headers.imports[0].statement.value.imported.form.selected[0].alias);
    try std.testing.expect(headers.imports[1].statement.value.imported.form == .all);
    try std.testing.expectEqualStrings("hidden", headers.imports[1].statement.value.imported.path);
    try std.testing.expectEqual(@as(ScopeId, 1), headers.imports[1].scope);
    try std.testing.expect(headers.imports[2].statement.value.imported.form == .all);
    try std.testing.expectEqual(@as(ScopeId, 0), headers.imports[2].scope);
    try std.testing.expectEqual(@as(usize, 2), headers.operators.len);
    try std.testing.expectEqual(@as(ScopeId, 1), headers.operators[0].scope);
    try std.testing.expectEqualStrings("nested", headers.operators[0].statement.value.mixfix_binding.target.name);
    try std.testing.expectEqual(@as(ScopeId, 0), headers.operators[1].scope);
    try std.testing.expectEqualStrings("visible", headers.operators[1].statement.value.mixfix_binding.target.name);
}

test "header scopes separate sibling branches and leave control headers in their parent" {
    const input =
        \\import paint
        \\fn render(argument:int,remaining...)
        \\    if condition then
        \\        import first.*
        \\        mixfix(decorate) decorate _ in unary
        \\        branch_value:=1
        \\    elseif alternative then
        \\        import second.*
        \\    else
        \\        import third.*
        \\    end
        \\    for index in lower:upper do
        \\        while ready do
        \\            block
        \\                import nested.*
        \\                mixfix(decorate) _ decorate _ in addition
        \\            end
        \\        end
        \\    end
        \\    later:=2
        \\end
        \\root_value:=3
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?source.Diagnostic = null;
    const headers = try scanHeaders(arena.allocator(), input, .{}, &diagnostic);
    try std.testing.expectEqual(@as(usize, 8), headers.scopes.len);
    try std.testing.expectEqual(@as(usize, 5), headers.imports.len);
    const function: ScopeId = 1;
    try std.testing.expect(headers.scopes[function].kind == .function);
    const first = headers.imports[1].scope;
    const second = headers.imports[2].scope;
    const third = headers.imports[3].scope;
    try std.testing.expect(first != second and second != third and first != third);
    for ([_]ScopeId{ first, second, third }) |branch| {
        try std.testing.expect(headers.scopes[branch].kind == .branch);
        try std.testing.expectEqual(function, headers.scopes[branch].parent.?);
    }
    try std.testing.expectEqual(function, headers.scopeAt(std.mem.find(u8, input, "condition").?));
    try std.testing.expectEqual(function, headers.scopeAt(std.mem.find(u8, input, "alternative").?));
    try std.testing.expectEqual(function, headers.scopeAt(std.mem.find(u8, input, "lower").?));
    const loop = headers.scopeAt(std.mem.find(u8, input, "ready").?);
    try std.testing.expect(headers.scopes[loop].kind == .loop);
    try std.testing.expectEqual(function, headers.scopes[loop].parent.?);
    const while_body = headers.scopeAt(std.mem.find(u8, input, "block").?);
    try std.testing.expect(headers.scopes[while_body].kind == .loop);
    try std.testing.expectEqual(loop, headers.scopes[while_body].parent.?);
    const drawing = headers.imports[4].scope;
    try std.testing.expect(headers.scopes[drawing].kind == .block);
    try std.testing.expectEqual(while_body, headers.scopes[drawing].parent.?);
    try std.testing.expectEqual(first, headers.operators[0].scope);
    try std.testing.expectEqual(drawing, headers.operators[1].scope);
    try std.testing.expectEqual(@as(usize, 2), headers.operators.len);
    try std.testing.expectEqualStrings("branch_value", headers.scopes[first].ordinary_names.keys()[0]);
    const names = headers.scopes[function].ordinary_names;
    try std.testing.expectEqual(@as(usize, 3), names.count());
    for (names.keys(), names.values(), [_][]const u8{ "argument", "remaining", "later" }) |name, local, expected| {
        try std.testing.expectEqualStrings(expected, name);
        try std.testing.expectEqualStrings(expected, input[local.span.start..local.span.end]);
    }
    try std.testing.expectEqualStrings("root_value", headers.scopes[0].ordinary_names.keys()[0]);
    var parser = try Parser.init(arena.allocator(), input, .{}, &diagnostic);
    parser.headers = headers;
    const script = try parser.parse();
    const function_statement = script.statements[1];
    try std.testing.expectEqual(function, headers.scopeAt(function_statement.span.end - 1));
    try std.testing.expectEqual(@as(ScopeId, 0), headers.scopeAt(script.statements[2].span.start));
}

test "header ordinary names belong to their lexical blocks without reading expression ranges" {
    const input =
        \\param size=1
        \\export image :=picture(640, 480)
        \\default image
        \\if flag then assigned:int:=1 end
        \\for index in start:step:stop do
        \\    other:=2
        \\end
        \\fn f(argument:int)
        \\    return argument
        \\    later:=1
        \\end
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?source.Diagnostic = null;
    const headers = try scanHeaders(arena.allocator(), input, .{}, &diagnostic);
    const names = headers.scopes[0].ordinary_names;
    try std.testing.expectEqual(@as(usize, 2), names.count());
    for (names.keys(), [_][]const u8{ "size", "image" }) |name, expected|
        try std.testing.expectEqualStrings(expected, name);
    const function = headers.scopeAt(std.mem.find(u8, input, "return argument").?);
    try std.testing.expect(headers.scopes[function].kind == .function);
    try std.testing.expectEqual(@as(usize, 2), headers.scopes[function].ordinary_names.count());
    try std.testing.expectEqualStrings("argument", headers.scopes[function].ordinary_names.keys()[0]);
    try std.testing.expectEqualStrings("later", headers.scopes[function].ordinary_names.keys()[1]);
}

test "record headers ignore fields and opaque Typst while retaining their containing scope" {
    const Blocks = struct {
        fn block(_: *anyopaque, input: []const u8) !usize {
            const fixture = "[end struct Bogus import fake typ.show field]";
            try std.testing.expect(std.mem.startsWith(u8, input, fixture));
            return fixture.len;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic: ?source.Diagnostic = null;
    var context: u8 = 0;
    const options: Options = .{ .source_parser = .{ .ptr = &context, .vtable = &.{ .block = Blocks.block } } };
    const input =
        \\export struct Style
        \\    field:int=1
        \\    label:text=typ[end struct Bogus import fake typ.show field]
        \\end
        \\fn f()
        \\    struct Local local:int=2 end
        \\    value:=3
        \\end
        \\after:=4
    ;
    const headers = try scanHeaders(arena.allocator(), input, options, &diagnostic);
    try std.testing.expectEqual(@as(usize, 2), headers.records.len);
    try std.testing.expectEqual(@as(ScopeId, 0), headers.records[0].scope);
    try std.testing.expect(headers.records[0].statement.value.structure.exported);
    try std.testing.expect(headers.scopes[headers.records[1].scope].kind == .function);
    try std.testing.expectEqual(@as(usize, 1), headers.scopes[0].ordinary_names.count());
    try std.testing.expectEqualStrings("after", headers.scopes[0].ordinary_names.keys()[0]);
    try std.testing.expectEqual(@as(usize, 1), headers.scopes[headers.records[1].scope].ordinary_names.count());
    try std.testing.expectEqualStrings("value", headers.scopes[headers.records[1].scope].ordinary_names.keys()[0]);
    try std.testing.expectEqual(@as(usize, 0), headers.imports.len);
    try std.testing.expectEqual(@as(usize, 0), headers.typst_declarations.len);
    var frontend = try Parser.init(arena.allocator(), input, options, &diagnostic);
    const script = try frontend.parse();
    try std.testing.expectEqualStrings("[end struct Bogus import fake typ.show field]", script.statements[0].value.structure.fields[1].default.?.value.typst.code);

    const pos_input =
        \\export struct Node(body:int = block; inner := 1; inner; end, rank:int = 2)
        \\    tag:int = block; other := 3; other; end
        \\end
        \\outer := 4
    ;
    const pos_headers = try scanHeaders(arena.allocator(), pos_input, options, &diagnostic);
    try std.testing.expectEqual(@as(usize, 1), pos_headers.records.len);
    try std.testing.expectEqual(@as(usize, 2), pos_headers.records[0].statement.value.structure.positional_count);
    try std.testing.expectEqual(@as(usize, 1), pos_headers.scopes[0].ordinary_names.count());
    try std.testing.expectEqualStrings("outer", pos_headers.scopes[0].ordinary_names.keys()[0]);
}

test "scanner scope ordering supports indexed lookup at every source byte" {
    const cases = [_][]const u8{
        "",
        "fn empty() end\nif true then else end\nfor i in 0:1 do end",
        "fn outer(a:int) if a>0 then for i in 0:2 do drawing p do end end elseif a<0 then while false do end else end return a end",
        "if true then if false then else end elseif false then else drawing p do if true then end end end\nfn sibling() return 1 end",
        "xs := [i * j for i in 1:3 if i > 0 for j in 1:i if j < 3]\nfn after() return 1 end",
        "m := [[i + j for j in 1:i] for i in 1:3]\ns := [block for k in 1:i do if k == 1 then end end; i end for i in 1:3]",
        "dup := [i for i in 1:3 for i in 1:i]\nnext := [y for y in [x * 2 for x in 1:3]]",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |input| {
        var diagnostic: ?source.Diagnostic = null;
        const headers = try scanHeaders(arena.allocator(), input, .{}, &diagnostic);
        try std.testing.expect(headers.scopes.len != 0);
        try std.testing.expectEqual(@as(?ScopeId, null), headers.scopes[0].parent);
        try std.testing.expect(headers.scopes[0].kind == .module);
        for (headers.scopes, 0..) |scope, id| {
            if (id != 0) try std.testing.expect(scope.parent != null);
            if (id != 0) try std.testing.expect(headers.scopes[id - 1].body.start <= scope.body.start);
            if (scope.parent) |parent| {
                try std.testing.expect(parent < id);
                try std.testing.expect(headers.scopes[parent].body.start <= scope.body.start);
                try std.testing.expect(scope.body.end <= headers.scopes[parent].body.end);
                for (headers.scopes[0..id]) |earlier| if (earlier.parent == scope.parent) {
                    try std.testing.expect(earlier.body.end <= scope.body.start);
                };
            }
        }
        for (0..input.len + 2) |offset| {
            var reference: ScopeId = 0;
            for (headers.scopes, 0..) |scope, id| if (scope.body.start <= offset and offset < scope.body.end) {
                reference = @intCast(id);
            };
            try std.testing.expectEqual(reference, headers.scopeAt(offset));
        }
        try std.testing.expectEqual(@as(ScopeId, 0), headers.scopeAt(std.math.maxInt(usize)));
    }
}

test "comprehension header pre-pass caches Typst blocks once and isolates malformed comprehensions" {
    const Counter = struct {
        calls: usize = 0,
        fn block(ctx: *anyopaque, input: []const u8) !usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            const end = std.mem.findScalar(u8, input, ']') orelse return error.InvalidBlock;
            return end + 1;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    // Nested comprehensions containing Typst blocks must invoke provider.block once per block.
    var counter: Counter = .{};
    var diagnostic: ?source.Diagnostic = null;
    const options: Options = .{ .source_parser = .{ .ptr = &counter, .vtable = &.{ .block = Counter.block } } };
    const nested = "rows := [[typ[#huak.i, #huak.j] for j in 1:2] for i in 1:2]\nmod := [typ.module[#let x = huak.i] for i in 1:2]\n";
    const headers = try scanHeaders(arena.allocator(), nested, options, &diagnostic);
    try std.testing.expectEqual(@as(usize, 2), counter.calls);
    try std.testing.expectEqual(@as(usize, 2), headers.source_blocks.len);

    // Malformed comprehension inside a function must not push stray frames or corrupt outer scopes.
    const broken = "fn first() -> list\n    xs := [1, 2 for i in 1:3]\n    return xs\nend\nfn second() -> int\n    return 1\nend\n";
    const broken_headers = try scanHeaders(arena.allocator(), broken, .{}, &diagnostic);
    const second_pos = std.mem.find(u8, broken, "return 1").?;
    const second_scope = broken_headers.scopeAt(second_pos);
    try std.testing.expect(broken_headers.scopes[second_scope].kind == .function);
    try std.testing.expectEqual(@as(?ScopeId, 0), broken_headers.scopes[second_scope].parent);
}
