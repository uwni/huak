//! LSP hover and completion tests for doc comments (`///`/`//!`), chained
//! `.with(...)` partial applications, builtin `.doc`, and `_field` hiding.
const std = @import("std");
const Frontend = @import("../../Frontend.zig");
const hover = @import("../../definition/hover.zig");
const completion = @import("../../definition/completion.zig");
const Fixture = @import("testing.zig").Fixture;
const complete = completion.complete;

test "doc comments, partial .with hover, and underscore hidden field completions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib =
        \\//! Library overview.
        \\
        \\/// A styled box.
        \\export struct Box(
        \\    /// Width in length units.
        \\    width: length,
        \\)
        \\    /// Optional fill color.
        \\    fill: color? = none
        \\    /// Internal tag.
        \\    _kind: string = "box"
        \\end
        \\
        \\/// Construct a named component.
        \\export fn make(kind: string, at: int = 0; label: string = "") -> Box
        \\    Box(1cm)
        \\end
        \\
        \\/// A resistor shortcut.
        \\export resistor := make.with("resistor")
        \\
        \\/// Chained partial application.
        \\export fixed_resistor := resistor.with(5)
        \\
    ;
    const main =
        \\import "/tmp/doc_lib.huak" as lib
        \\b := lib.Box(2cm)
        \\r := lib.resistor(1)
        \\f := lib.fixed_resistor()
        \\n := len([1, 2])
        \\x := b.width
    ;
    const fixture: Fixture = .{ .source = main, .files = &.{.{ .name = "/tmp/doc_lib.huak", .source = lib }} };
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io, .overlay = .{ .ptr = @constCast(&fixture), .vtable = &.{ .resolve = Fixture.resolve } } };
    // Hover on module namespace shows module `//!` doc.
    const mod_info = (try hover.inspect(&frontend, a, main, fixture.name, std.mem.find(u8, main, "lib.Box").?)).?;
    try std.testing.expectEqualStrings("Library overview.", mod_info.doc.?);
    // Hover on struct hides `_kind` across modules and includes `///` doc.
    const box_info = (try hover.inspect(&frontend, a, main, fixture.name, std.mem.find(u8, main, "Box(2cm").?)).?;
    try std.testing.expectEqualStrings("struct Box(width: length)\n    fill: color? = none\nend", box_info.signature);
    try std.testing.expectEqualStrings("A styled box.", box_info.doc.?);
    // Hover on `.with` export shows remaining parameters with original names and defaults.
    const res_info = (try hover.inspect(&frontend, a, main, fixture.name, std.mem.find(u8, main, "resistor(1)").?)).?;
    try std.testing.expectEqualStrings("fn resistor(at: int = 0; label: string = \"\") -> Box", res_info.signature);
    try std.testing.expectEqualStrings("A resistor shortcut.", res_info.doc.?);
    // Chained `.with` across bindings accumulates bound arguments without losing outer bindings.
    const fixed_info = (try hover.inspect(&frontend, a, main, fixture.name, std.mem.find(u8, main, "fixed_resistor()").?)).?;
    try std.testing.expectEqualStrings("fn fixed_resistor(; label: string = \"\") -> Box", fixed_info.signature);
    try std.testing.expectEqualStrings("Chained partial application.", fixed_info.doc.?);
    // Builtin hover surfaces Signature.doc.
    const len_info = (try hover.inspect(&frontend, a, main, fixture.name, std.mem.find(u8, main, "len([1").?)).?;
    try std.testing.expect(len_info.doc != null and len_info.doc.?.len > 0);
    // Constructor completion hides `_kind` by default.
    const ctor_src = main ++ "\nc := lib.Box(2cm, )";
    const ctor_items = try complete(&frontend, a, ctor_src, fixture.name, ctor_src.len - 1);
    try std.testing.expectEqual(@as(usize, 1), ctor_items.len);
    try std.testing.expectEqualStrings("fill", ctor_items[0].label);
    // Cross-module member completion hides `_kind` by default, but shows it when `_` is typed.
    const mem_src = main ++ "\ny := b.";
    const mem_items = try complete(&frontend, a, mem_src, fixture.name, mem_src.len);
    try std.testing.expectEqual(@as(usize, 2), mem_items.len);
    const underscore_main = mem_src ++ "_";
    const underscore_items = try complete(&frontend, a, underscore_main, fixture.name, underscore_main.len);
    try std.testing.expectEqual(@as(usize, 3), underscore_items.len);
}
