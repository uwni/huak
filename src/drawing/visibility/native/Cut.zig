//! One sign variable. Its native rows are streamed over the requested
//! interval, with the same restrictions for bounds and joint roots.
const Chart = @import("Chart.zig");
const Cell = @import("Cell.zig");
const Domain = @import("Domain.zig");
const Comparison = @import("Comparison.zig");
const Cut = @This();
pub const Level = @import("Level.zig");
pub const Support = union(enum) {
    uncertain,
    fold: usize,
    /// Borrows an immutable gate of a collected view. Cuts and all
    /// uses of their supports expire before the next collection.
    section: *const Chart.Plane,
    lateral: u32,
    depth: Comparison,
};

support: Support,
enclosure: Chart.Field,
positive: u64 = 0,
last: u32 = undefined,
active: bool = true,

pub fn divided(self: *const Cut, cell: *const Cell) bool {
    return switch (self.support) {
        .lateral => |i| cell.levels.items[i].domain.next != Domain.end,
        .depth => |d| d.interior[0] or d.interior[1],
        else => false,
    };
}

pub const Piece = struct {
    domain: Chart.Vec,
    support: union(enum) { lateral: u32, depth: Comparison.Rows },
    flip: bool = false,
};

pub const Pieces = struct {
    cell: *const Cell,
    box: Chart.Vec,
    first: u32,
    second: u32,
    begin: u32,
    interior: [2]bool,

    pub fn next(self: *Pieces) !?Piece {
        const cell = self.cell;
        while (self.first != Domain.end) {
            try cell.ctx.debit(1);
            const i = self.first;
            if (self.begin == Domain.end) {
                const row = &cell.levels.items[i];
                self.first = row.domain.next;
                const p = Domain.clip(cell, row.sections(), self.box) orelse continue;
                return .{ .domain = p, .support = .{ .lateral = i }, .flip = row.domain.reversed };
            }
            const j = self.second;
            const x = &cell.terms.items[i];
            const y = &cell.terms.items[j];
            self.second = if (self.interior[1]) y.domain.next else Domain.end;
            if (self.second == Domain.end) {
                self.first = if (self.interior[0]) x.domain.next else Domain.end;
                self.second = self.begin;
            }
            // Only open sectors need witnesses. Their closures also
            // cover common faces of mutually exclusive rows.
            if (self.interior[0] and self.interior[1] and Domain.disjoint(x.sections(), y.sections())) continue;
            var q = self.box;
            if (self.interior[0]) q = Domain.clip(cell, x.sections(), q) orelse continue;
            if (self.interior[1]) q = Domain.clip(cell, y.sections(), q) orelse continue;
            return .{ .domain = q, .support = .{ .depth = .{ .over = i, .under = j, .interior = self.interior } } };
        }
        return null;
    }
};

pub fn pieces(s: Support, cell: *const Cell, box: Chart.Vec) Pieces {
    return switch (s) {
        .lateral => |l| .{ .cell = cell, .box = box, .first = l, .second = Domain.end, .begin = Domain.end, .interior = .{ true, false } },
        .depth => |d| .{ .cell = cell, .box = box, .first = d.over, .second = d.under, .begin = d.under, .interior = d.interior },
        else => unreachable,
    };
}
