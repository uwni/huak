//! LSP definition, hover, and completion tests for list comprehensions.
const std = @import("std");
const Frontend = @import("../../Frontend.zig");
const hover = @import("../../definition/hover.zig");
const completion = @import("../../definition/completion.zig");
const testing = @import("testing.zig");
const Fixture = testing.Fixture;
const describe = hover.describe;

test "list comprehensions navigate, hover, and complete loop variables across element and clauses" {
    const source =
        \\xs := [1, 2, 3]
        \\ys := [i * j for i in xs if i > 0 for j in 1:i]
        \\dup := [k for k in 1:3 for k in 1:k]
    ;
    const fixture: Fixture = .{ .source = source };
    try fixture.expect("i * j", "file:///tmp/definition.huak", source, "i in xs");
    try fixture.expect("j for i", "file:///tmp/definition.huak", source, "j in 1:i");
    try fixture.expect("xs if", "file:///tmp/definition.huak", source, "xs :=");
    try fixture.expect("i > 0", "file:///tmp/definition.huak", source, "i in xs");
    try fixture.expect("i]\ndup", "file:///tmp/definition.huak", source, "i in xs");
    // Same-name shadowing: element `k` targets second `k`, while second iterable `1:k` targets first `k`.
    try fixture.expect("k for k", "file:///tmp/definition.huak", source, "k in 1:k");
    try fixture.expect("k]", "file:///tmp/definition.huak", source, "k in 1:3");

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const detail = (try describe(&frontend, arena.allocator(), source, fixture.name, std.mem.find(u8, source, "i * j").?)).?;
    try std.testing.expectEqualStrings("for i", detail);
    const decl_detail = (try describe(&frontend, arena.allocator(), source, fixture.name, std.mem.find(u8, source, "i in xs").?)).?;
    try std.testing.expectEqualStrings("for i", decl_detail);

    // Completions in element include both `i` and `j`; in first iterable `xs`, neither is in scope.
    const in_element = try completion.complete(&frontend, arena.allocator(), source, fixture.name, std.mem.find(u8, source, "i * j").?);
    var has_i = false;
    var has_j = false;
    for (in_element) |item| {
        if (std.mem.eql(u8, item.label, "i")) has_i = true;
        if (std.mem.eql(u8, item.label, "j")) has_j = true;
    }
    try std.testing.expect(has_i and has_j);

    const in_first_iter = try completion.complete(&frontend, arena.allocator(), source, fixture.name, std.mem.find(u8, source, "xs if").?);
    for (in_first_iter) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.label, "i"));
        try std.testing.expect(!std.mem.eql(u8, item.label, "j"));
    }
}
