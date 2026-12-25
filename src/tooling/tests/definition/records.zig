//! Tests of record navigation and record completions.
const std = @import("std");
const Frontend = @import("../../Frontend.zig");
const testing = @import("testing.zig");
const hover = @import("../../definition/hover.zig");
const completion = @import("../../definition/completion.zig");
const Fixture = testing.Fixture;
const describe = hover.describe;
const complete = completion.complete;

test "record navigation follows type annotations constructors aliases fields and named arguments" {
    const input =
        \\struct Widget
        \\    width:int
        \\    options:dict={"key": 1}
        \\end
        \\item:Widget:=Widget(width:3)
        \\alias:=item
        \\value:=alias.width
        \\fn measure(; target:Widget)->int
        \\    return target.width
        \\end
        \\answer:=measure(target:alias)
    ;
    const fixture: Fixture = .{ .source = input };
    try fixture.expect("Widget:=Widget", "file:///tmp/definition.huak", input, "Widget");
    try fixture.expect("Widget(width", "file:///tmp/definition.huak", input, "Widget");
    try fixture.expect("width:3", "file:///tmp/definition.huak", input, "width");
    try fixture.expect("width\n", "file:///tmp/definition.huak", input, "width");
    try fixture.expect("target:alias", "file:///tmp/definition.huak", input, "target");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const offset = std.mem.find(u8, input, "width:3").?;
    const detail = (try describe(&frontend, arena.allocator(), input, fixture.name, offset)).?;
    try std.testing.expectEqualStrings("Widget.width: int", detail);
}

test "record navigation preserves imported reexported type identities and field annotations" {
    const library = "export struct Settings\nsize:int=2\nend\n";
    const facade = "import \"/tmp/settings.huak\".Settings as Options\nexport Options\n";
    const input = "import \"/tmp/facade.huak\" as config\nitem:config.Options:=config.Options(size:3)\nvalue:=item.size\n";
    const fixture: Fixture = .{ .source = input, .files = &.{ .{ .name = "/tmp/settings.huak", .source = library }, .{ .name = "/tmp/facade.huak", .source = facade } } };
    try fixture.expect("Options:=config", "file:///tmp/settings.huak", library, "Settings");
    try fixture.expect("Options(size", "file:///tmp/settings.huak", library, "Settings");
    try fixture.expect("size:3", "file:///tmp/settings.huak", library, "size");
    try fixture.expect("size\n", "file:///tmp/settings.huak", library, "size");
}

test "record completions infer member receivers and offer unsupplied constructor labels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const prefix = "struct Widget\nwidth:int\nheight:int=2\nend\nitem:=Widget(width:1)\n";
    const source = prefix ++ "value:=item.";
    const fields = try complete(&frontend, arena.allocator(), source, "/tmp/completion.huak", source.len);
    try std.testing.expectEqual(@as(usize, 2), fields.len);
    try std.testing.expectEqualStrings("width", fields[0].label);
    try std.testing.expectEqualStrings("height", fields[1].label);
    const named = prefix ++ "value:=Widget(width:1,)";
    const arguments = try complete(&frontend, arena.allocator(), named, "/tmp/completion.huak", named.len - 1);
    try std.testing.expectEqual(@as(usize, 1), arguments.len);
    try std.testing.expectEqualStrings("height", arguments[0].label);
    try std.testing.expectEqualStrings("height: ", arguments[0].insertText.?);
    // Named-only struct offers every unsupplied field.
    const empty_call = prefix ++ "value:=Widget()";
    const all_fields = try complete(&frontend, arena.allocator(), empty_call, "/tmp/completion.huak", empty_call.len - 1);
    try std.testing.expectEqual(@as(usize, 2), all_fields.len);
    try std.testing.expectEqualStrings("width", all_fields[0].label);
    try std.testing.expectEqualStrings("height", all_fields[1].label);
    // Positional header fields appear on member completion, hover, and definition,
    // while constructor completion only offers body (named-only) fields.
    const pos_src = "struct Box(width:int, height:int = 2)\n    label:string = \"\"\n    pad:int = 0\nend\nb := Box(4, label: \"hi\")\nw := b.width\n";
    const pos_fixture: Fixture = .{ .source = pos_src };
    try pos_fixture.expect("label: \"hi\"", "file:///tmp/definition.huak", pos_src, "label:string");
    try pos_fixture.expect("width\n", "file:///tmp/definition.huak", pos_src, "width:int");
    const box_hover = (try describe(&frontend, arena.allocator(), pos_src, pos_fixture.name, std.mem.find(u8, pos_src, "Box(4").?)).?;
    try std.testing.expectEqualStrings("struct Box(width: int, height: int = 2)\n    label: string = \"\"\n    pad: int = 0\nend", box_hover);
    const pos_member = pos_src ++ "v := b.";
    const pos_member_items = try complete(&frontend, arena.allocator(), pos_member, "/tmp/completion.huak", pos_member.len);
    try std.testing.expectEqual(@as(usize, 4), pos_member_items.len);
    const pos_call = pos_src ++ "c := Box(4, )";
    const pos_call_items = try complete(&frontend, arena.allocator(), pos_call, "/tmp/completion.huak", pos_call.len - 1);
    try std.testing.expectEqual(@as(usize, 2), pos_call_items.len);
    try std.testing.expectEqualStrings("label", pos_call_items[0].label);
    try std.testing.expectEqualStrings("pad", pos_call_items[1].label);
}

test "named function and expand_block services render semicolons filter completions and follow labels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const input =
        \\fn mix(a:int; b:int = 1, c:int) -> int
        \\    return a + b + c
        \\end
        \\expand_block panel(target:int; pad:int = 0)
        \\    ...
        \\    return target + pad
        \\end
        \\c := 5
        \\first := mix(1, c: 2)
        \\second := mix(1, c:)
        \\third := panel(1, pad: 3) do end
    ;
    const fixture: Fixture = .{ .source = input };
    try fixture.expect("c: 2", "file:///tmp/definition.huak", input, "c:int");
    try fixture.expect("c:)", "file:///tmp/definition.huak", input, "c := 5");
    try fixture.expect("pad: 3", "file:///tmp/definition.huak", input, "pad:int");
    const mix_hover = (try describe(&frontend, a, input, fixture.name, std.mem.find(u8, input, "mix(1").?)).?;
    try std.testing.expectEqualStrings("fn mix(a: int; b: int = 1, c: int) -> int", mix_hover);
    const panel_hover = (try describe(&frontend, a, input, fixture.name, std.mem.find(u8, input, "panel(1").?)).?;
    try std.testing.expectEqualStrings("expand_block panel(target: int; pad: int = 0) -> unit", panel_hover);
    const call_source = input ++ "\nx := mix(1, )";
    const call_items = try complete(&frontend, a, call_source, fixture.name, call_source.len - 1);
    try std.testing.expectEqual(@as(usize, 2), call_items.len);
    try std.testing.expectEqualStrings("b", call_items[0].label);
    try std.testing.expectEqualStrings("c", call_items[1].label);
    const exp_source = input ++ "\ny := panel(1, ) do end";
    const exp_items = try complete(&frontend, a, exp_source, fixture.name, std.mem.findLast(u8, exp_source, ") do end").?);
    try std.testing.expectEqual(@as(usize, 1), exp_items.len);
    try std.testing.expectEqualStrings("pad", exp_items[0].label);
    const exp_str_source = "expand_block titled(label:string; pad:int = 0)\n...\nend\nz := titled(\"a)b\", ) do end";
    const exp_str_items = try complete(&frontend, a, exp_str_source, fixture.name, std.mem.findLast(u8, exp_str_source, ") do end").?);
    try std.testing.expectEqual(@as(usize, 1), exp_str_items.len);
    try std.testing.expectEqualStrings("pad", exp_str_items[0].label);
    const builtin_source = "p := pen(color.rgb(0,0,0), 1pt, )";
    const builtin_items = try complete(&frontend, a, builtin_source, fixture.name, builtin_source.len - 1);
    var saw_cap = false;
    for (builtin_items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.label, "paint") and !std.mem.eql(u8, item.label, "width"));
        saw_cap = saw_cap or std.mem.eql(u8, item.label, "cap");
    }
    try std.testing.expect(saw_cap);
}

test "optional annotations preserve hover types completions and qualified go-to-definition" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const library = "export struct Bridge\nradius:length? = none\nend\n";
    const cross =
        \\import "/tmp/bridge_lib.huak" as lib
        \\b: lib.Bridge? := none
        \\c: lib.Bridge ? := none
    ;
    const fixture: Fixture = .{ .source = cross, .files = &.{.{ .name = "/tmp/bridge_lib.huak", .source = library }} };
    try fixture.expect("Bridge? := none", "file:///tmp/bridge_lib.huak", library, "Bridge");
    try fixture.expect("Bridge ? := none", "file:///tmp/bridge_lib.huak", library, "Bridge");
    const ns_loc = (try fixture.lookup(a, "lib.Bridge ?")).?;
    try std.testing.expectEqualStrings("/tmp/bridge_lib.huak", ns_loc.path);
    try std.testing.expectEqual(@as(usize, 0), ns_loc.range.start.line);
    try std.testing.expectEqual(@as(usize, 0), ns_loc.range.start.character);
    const local =
        \\struct Bridge
        \\    radius: length? = none
        \\end
        \\fn make(; bridge: Bridge? = none) -> Bridge?
        \\    return bridge
        \\end
        \\b: Bridge? := make(bridge: none)
    ;
    const fn_hover = (try describe(&frontend, a, local, fixture.name, std.mem.find(u8, local, "make(bridge").?)).?;
    try std.testing.expectEqualStrings("fn make(; bridge: Bridge? = none) -> Bridge?", fn_hover);
    const call_source = local ++ "\nc := make()";
    const items = try complete(&frontend, a, call_source, fixture.name, call_source.len - 1);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings("bridge", items[0].label);
    try std.testing.expectEqualStrings("bridge: Bridge?", items[0].detail);
    // Unnarrowed optional record bindings do not falsely complete member fields.
    const unnarrowed = local ++ "\nx := b.";
    const unnarrowed_items = try complete(&frontend, a, unnarrowed, fixture.name, unnarrowed.len);
    try std.testing.expectEqual(@as(usize, 0), unnarrowed_items.len);
    const none_coalesced = local ++ "\nx := (b ?? none).";
    const none_items = try complete(&frontend, a, none_coalesced, fixture.name, none_coalesced.len);
    try std.testing.expectEqual(@as(usize, 0), none_items.len);
    // Coalescing an optional record with a concrete fallback restores field completion.
    const coalesced_ctor = local ++ "\nx := (b ?? Bridge()).";
    const ctor_items = try complete(&frontend, a, coalesced_ctor, fixture.name, coalesced_ctor.len);
    try std.testing.expectEqual(@as(usize, 1), ctor_items.len);
    try std.testing.expectEqualStrings("radius", ctor_items[0].label);
    const coalesced_var = local ++ "\nd := Bridge()\nx := (b ?? d).";
    const var_items = try complete(&frontend, a, coalesced_var, fixture.name, coalesced_var.len);
    try std.testing.expectEqual(@as(usize, 1), var_items.len);
    try std.testing.expectEqualStrings("radius", var_items[0].label);
}

test "record field navigation, completion, and inlay hints work through if and block expressions" {
    const input =
        \\struct Box
        \\    width:int = 1
        \\    height:int = 2
        \\end
        \\fn choose(flag:bool) -> Box
        \\    if flag then
        \\        Box(width: 10)
        \\    else
        \\        block
        \\            b := Box(height: 20)
        \\            b
        \\        end
        \\    end
        \\end
        \\chosen := if true then
        \\    Box(width: 3)
        \\else
        \\    Box(width: 4)
        \\end
        \\w := chosen.width
        \\
    ;
    const fixture: Fixture = .{ .source = input };
    try fixture.expect("width\n", "file:///tmp/definition.huak", input, "width:int");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const comp_src = input ++ "h := chosen.";
    const items = try complete(&frontend, arena.allocator(), comp_src, fixture.name, comp_src.len);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    var diagnostic: ?@import("../../../language/source.zig").Diagnostic = null;
    const graph = try frontend.graph(arena.allocator(), input, fixture.name, &diagnostic);
    const hints = try @import("../../inlay_hints.zig").collect(arena.allocator(), input, graph.units.items[0].script.statements, "file:///tmp/definition.huak", .{ .start = 0, .end = input.len });
    var saw_if = false;
    var saw_block = false;
    for (hints) |hint| {
        if (std.mem.eql(u8, hint.label[0].value, "if")) saw_if = true;
        if (std.mem.eql(u8, hint.label[0].value, "block")) saw_block = true;
    }
    try std.testing.expect(saw_if);
    try std.testing.expect(saw_block);
}

test "function types and polymorphic type(x) results support hover, navigation, and member completion" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const input =
        \\struct Box
        \\    width:int
        \\    tag:string = ""
        \\end
        \\struct Hook
        \\    cb:(fn(Box; label:string = _) -> Box?)? = none
        \\end
        \\fn tagged(item, t:string) -> type(item)
        \\    out := copy(item)
        \\    out.tag = t
        \\    out
        \\end
        \\b := tagged(Box(width: 4), "ok")
        \\w := b.width
        \\
    ;
    const fixture: Fixture = .{ .source = input };
    try fixture.expect("Box; label", "file:///tmp/definition.huak", input, "Box\n");
    try fixture.expect("width\n", "file:///tmp/definition.huak", input, "width:int");
    const fn_hover = (try describe(&frontend, a, input, fixture.name, std.mem.find(u8, input, "tagged(Box").?)).?;
    try std.testing.expectEqualStrings("fn tagged(item, t: string) -> type(item)", fn_hover);
    const comp_src = input ++ "\nv := b.";
    const items = try complete(&frontend, a, comp_src, fixture.name, comp_src.len);
    try std.testing.expectEqual(@as(usize, 2), items.len);

    // Go-to-definition descends into expressions inside `-> type(...)`.
    const type_expr_src =
        \\struct Box
        \\    width:int
        \\end
        \\fn measure(x:Box) -> type(x.width)
        \\    x.width
        \\end
    ;
    const type_expr_fixture: Fixture = .{ .source = type_expr_src };
    try type_expr_fixture.expect("x.width)", "file:///tmp/definition.huak", type_expr_src, "x:Box");
    try type_expr_fixture.expect("width)", "file:///tmp/definition.huak", type_expr_src, "width:int");

    // Module-qualified and named-arg `-> type(param)` calls resolve record members.
    const poly_lib =
        \\export fn tagged(item, t:string) -> type(item)
        \\    item
        \\end
        \\export fn pick(; target) -> type(target)
        \\    target
        \\end
    ;
    const qual_src =
        \\import "/tmp/poly_rec_lib.huak" as lib
        \\struct Box
        \\    width:int
        \\    tag:string = ""
        \\end
        \\b := lib.tagged(Box(width: 4), "ok")
        \\c := lib.pick(target: Box(width: 5))
        \\w := b.width
    ;
    const qual_fixture: Fixture = .{ .source = qual_src, .files = &.{.{ .name = "/tmp/poly_rec_lib.huak", .source = poly_lib }} };
    try qual_fixture.expect("width", "file:///tmp/definition.huak", qual_src, "width:int");
    const qual_frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io, .overlay = .{ .ptr = @constCast(&qual_fixture), .vtable = &.{ .resolve = Fixture.resolve } } };
    const qual_comp_b = qual_src ++ "\nv := b.";
    const qual_items_b = try complete(&qual_frontend, a, qual_comp_b, qual_fixture.name, qual_comp_b.len);
    try std.testing.expectEqual(@as(usize, 2), qual_items_b.len);
    const qual_comp_c = qual_src ++ "\nv := c.";
    const qual_items_c = try complete(&qual_frontend, a, qual_comp_c, qual_fixture.name, qual_comp_c.len);
    try std.testing.expectEqual(@as(usize, 2), qual_items_c.len);
}
