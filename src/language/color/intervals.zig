//! Resolve palette preimages only when executing on ordered intervals.
//! Each surviving interval owns the pair approached from its interior.
const std = @import("std");
const expr = @import("drawing").expr;
const Intervals = @import("../symbolic/analysis.zig").Intervals;
const Terms = @import("../symbolic/scalar.zig").Terms(Intervals);
const Interval = Intervals.Domain;

pub fn Cuts(comptime Colors: type) type {
    return struct {
        const Search = @This();

        pub fn sample(owner: *Colors, terms: *Terms, palette: Colors.Palette, input: expr.Operand, domain: Interval) !Colors.Outcome {
            try terms.analysis.solver.checkFinite(terms.builder.program(), terms.variables[0], input, domain);
            if (palette.scale.colors.len == 1) return .{ .value = try owner.add(.{ .fixed = palette.scale.colors[0] }) };
            var cuts: Search = .{ .owner = owner, .terms = terms, .palette = palette, .input = input };
            try cuts.partition(domain, 0, palette.scale.colors.len);
            return .{ .regions = .{ .ink = cuts.parts.items } };
        }

        /// Binary search in palette order, branching over the *preimages* in
        /// parameter order. No monotonicity assumption. Equal positions are passed
        /// together by the strict comparison, retaining the last color at equality.
        owner: *Colors,
        terms: *Terms,
        palette: Colors.Palette,
        input: expr.Operand,
        parts: std.ArrayList(Colors.Parts.Stop) = .empty,

        fn partition(self: *Search, d: Interval, low: usize, high: usize) !void {
            const table = self.palette.scale;
            const solver = self.terms.analysis.solver;
            if (low != high) {
                const mid = low + (high - low) / 2;
                const level = table.position(mid);
                const end = mid + 1 == table.colors.len and table.position(mid - 1) != level;
                const pieces = try solver.solve(self.terms.builder.program(), self.terms.variables[0], self.input, if (end) .less_equal else .less, .{ .quantity = .{ .value = level } }, d);
                for (pieces) |part| {
                    if (part.result.truth) try self.partition(part.domain, low, mid) else try self.partition(part.domain, mid + 1, high);
                }
                return;
            }
            if (self.parts.items.len == solver.max_regions) return error.ExpressionLimit;
            const last = table.colors.len;
            const v = try self.owner.add(if (low == 0 or low == last)
                .{ .fixed = table.colors[low -| 1] }
            else
                .{ .sample = .{
                    .stops = .from(table, low - 1),
                    .coordinate = self.input,
                    .space = self.palette.space,
                } });
            try self.parts.append(self.owner.arena, .{ .domain = d, .id = v.ink });
        }
    };
}
