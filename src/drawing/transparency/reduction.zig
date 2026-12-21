//! Discard uniform subexpressions before rejecting incompatible coordinates.
//! The ordered tree is unchanged: replace its inputs by one simultaneous
//! sample on the proven constant extension. This preserves premultiplication,
//! group boundaries and exact source coefficients for subsequent proofs.
const std = @import("std");
const axis = @import("axis.zig");
const paints = @import("paints.zig");
const proof = @import("linearity.zig");
const Expr = @import("../transparency.zig").Expr;
const Color = @import("../style.zig").Color;
const Allocator = std.mem.Allocator;

// Gather visits distinct varying leaves in draw-expression order. Record
// their contiguous ranges once, bottom up. A repeated leaf cannot be
// replaced in just one subtree, so keep it for the full planar proof.
const Span = struct { node: *const Expr, start: usize, end: usize };
const Scan = struct {
    next: usize = 0,
    spans: std.ArrayList(Span) = .empty,

    fn visit(scan: *Scan, a: Allocator, self: anytype, node: *const Expr) Allocator.Error!void {
        const start = scan.next;
        switch (node.*) {
            .over => |pair| {
                try scan.visit(a, self, pair.top);
                try scan.visit(a, self, pair.bottom);
                if (scan.next > start) try scan.spans.append(a, .{ .node = node, .start = start, .end = scan.next });
            },
            .group => |g| try scan.visit(a, self, g.inner),
            .leaf => |id| if (self.leaves.items[id].component != .text and paints.paintOf(self, id) == .gradient) {
                scan.next += 1;
            },
            .empty, .paper => {},
        }
    }
};

pub fn simplify(a: Allocator, self: anytype, root: *const Expr, ids: []const u32, inputs: []axis.Input) !bool {
    if (root.* == .over and root.over.top.* == .leaf and root.over.bottom.* == .leaf) return false;
    var scan: Scan = .{};
    defer scan.spans.deinit(self.gpa);
    try scan.visit(self.gpa, self, root);
    if (scan.next != ids.len) return false;
    var changed = false;
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    for (scan.spans.items) |span| {
        const keys = ids[span.start..span.end];
        if (keys.len == ids.len) continue;
        const selected = inputs[span.start..span.end];
        for (selected) |input| {
            if (!input.constant) break;
        } else continue;
        defer _ = scratch.reset(.retain_capacity);
        const mappings = try tmp.alloc(axis.Mapping, keys.len);
        _ = try axis.project(tmp, selected, mappings) orelse continue;
        if (!try @import("proof_budget.zig").prove(self.gpa, proof.uniform, .{ self, span.node, keys, mappings })) continue;
        for (selected, mappings) |*input, m| {
            if (input.constant) continue;
            const colors = try a.alloc(Color, 2);
            @memset(colors, m.scale.colors[0]);
            input.source.colors = colors;
            input.source.offsets = &.{};
            input.constant = true;
        }
        changed = true;
    }
    return changed;
}
