//! Tests for package documentation extraction and Typst template rendering:
//! export order, mixfix slot expansion, `_field` hiding, strict preorder example
//! cursor alignment across structs/fields/commands/submodules, and deduplicated
//! submodule `//!` docs.
const std = @import("std");
const source = @import("../../../language/source.zig");
const Frontend = @import("../../Frontend.zig");
const extract = @import("../../doc/extract.zig").extract;
const renderTypst = @import("../../doc/render_typst.zig").renderTypst;
const model = @import("../../doc/model.zig");
const Fixture = @import("../definition/testing.zig").Fixture;

test "extract preserves export order, expands mixfix slots, hides _fields, and collects examples" {
    const source_text =
        \\//! Demo package for geometry helpers.
        \\//!
        \\//! ```example
        \\//! default picture(40pt, 40pt)
        \\//! ```
        \\
        \\/// A styled circle.
        \\export struct Dot(
        \\    /// Radius of the dot.
        \\    radius: length = 3pt,
        \\)
        \\    /// Fill color.
        \\    fill: color? = none
        \\    /// Internal discriminant.
        \\    _kind: string = "dot"
        \\end
        \\
        \\mixfix(Dot) dot radius _ in unary
        \\
        \\/// Default spacing constant.
        \\export GAP := 4pt
        \\
        \\fn make_dot(radius: length, label: string = "") -> Dot
        \\    Dot(radius)
        \\end
        \\
        \\/// Quick small dot.
        \\export tiny_dot := make_dot.with(1pt)
        \\
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var diagnostic: ?source.Diagnostic = null;
    const pkg = try extract(&frontend, arena.allocator(), source_text, "/tmp/demo.huak", .{ .name = "demo", .version = "0.1.0" }, &diagnostic);
    try std.testing.expectEqual(@as(usize, 3), pkg.root.items.len);
    try std.testing.expectEqualStrings("Dot", pkg.root.items[0].name);
    try std.testing.expectEqual(@as(usize, 2), pkg.root.items[0].fields.len);
    try std.testing.expectEqualStrings("dot radius <radius>", pkg.root.items[0].mixfix[0]);
    try std.testing.expectEqualStrings("GAP", pkg.root.items[1].name);
    try std.testing.expectEqualStrings("GAP: length = 4pt", pkg.root.items[1].signature);
    try std.testing.expectEqualStrings("tiny_dot", pkg.root.items[2].name);
    try std.testing.expectEqualStrings("fn tiny_dot(label: string = \"\") -> Dot", pkg.root.items[2].signature);
    try std.testing.expectEqual(@as(usize, 1), pkg.examples.len);
    try std.testing.expectEqual(model.ExampleKind.render, pkg.examples[0].kind);
}

test "example cursors stay in strict preorder across struct, field, expand_block command, and submodule docs" {
    const sub_src =
        \\//! Submodule overview (rendered once).
        \\//!
        \\//! ```example
        \\//! default picture(50pt, 50pt)
        \\//! ```
        \\
        \\/// Submodule helper.
        \\export fn helper(x: int) -> int x + 1 end
        \\
    ;
    const root_src =
        \\//! Root overview.
        \\
        \\/// Struct overview example.
        \\///
        \\/// ```example
        \\/// default picture(10pt, 10pt)
        \\/// ```
        \\export struct Box(
        \\    /// Field example.
        \\    ///
        \\    /// ```example
        \\    /// default picture(20pt, 20pt)
        \\    /// ```
        \\    w: length = 1cm,
        \\)
        \\end
        \\
        \\fn put_item(target: picture, x: int) end
        \\
        \\/// Block overview example.
        \\///
        \\/// ```example
        \\/// default picture(30pt, 30pt)
        \\/// ```
        \\export expand_block canvas(target: picture)
        \\    /// Command example.
        \\    ///
        \\    /// ```example
        \\    /// default picture(40pt, 40pt)
        \\    /// ```
        \\    put := put_item.with(target)
        \\    mixfix(put) + _ in logical_or
        \\    ...
        \\    target
        \\end
        \\
        \\export import "/tmp/doc_sub.huak" as sub
        \\
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fixture: Fixture = .{
        .source = root_src,
        .files = &.{.{ .name = "/tmp/doc_sub.huak", .source = sub_src }},
    };
    const frontend: Frontend = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .overlay = .{ .ptr = @constCast(&fixture), .vtable = &.{ .resolve = Fixture.resolve } },
    };
    var diagnostic: ?source.Diagnostic = null;
    const pkg = try extract(&frontend, a, root_src, "/tmp/doc_root.huak", .{ .name = "root" }, &diagnostic);

    // Submodule `//!` is not duplicated onto the namespace item itself.
    const sub_item = pkg.root.items[2];
    try std.testing.expectEqualStrings("sub", sub_item.name);
    try std.testing.expect(sub_item.doc == null);
    try std.testing.expect(sub_item.submodule != null);
    try std.testing.expect(std.mem.find(u8, sub_item.submodule.?.doc.?, "Submodule overview") != null);

    // Exactly 5 examples in strict preorder: 10pt (struct), 20pt (field), 30pt (block), 40pt (command), 50pt (submodule).
    try std.testing.expectEqual(@as(usize, 5), pkg.examples.len);
    const expected_codes = [_][]const u8{
        "default picture(10pt, 10pt)",
        "default picture(20pt, 20pt)",
        "default picture(30pt, 30pt)",
        "default picture(40pt, 40pt)",
        "default picture(50pt, 50pt)",
    };
    for (pkg.examples, expected_codes) |ex, expected| {
        try std.testing.expectEqualStrings(expected, ex.code);
    }

    const flags = [_]bool{ true, true, true, true, true };
    const rendered = try renderTypst(a, pkg, &flags);

    // Each code snippet maps to its exact matching asset ID, and submodule overview appears once.
    try std.testing.expect(std.mem.find(u8, rendered, "#huak_example(\"default picture(10pt, 10pt)\", \"assets/example-001.svg\")") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "#huak_example(\"default picture(20pt, 20pt)\", \"assets/example-002.svg\")") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "#huak_example(\"default picture(30pt, 30pt)\", \"assets/example-003.svg\")") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "#huak_example(\"default picture(40pt, 40pt)\", \"assets/example-004.svg\")") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "#huak_example(\"default picture(50pt, 50pt)\", \"assets/example-005.svg\")") != null);
    const first_sub = std.mem.find(u8, rendered, "Submodule overview (rendered once).").?;
    try std.testing.expect(std.mem.findPos(u8, rendered, first_sub + 1, "Submodule overview (rendered once).") == null);
}
