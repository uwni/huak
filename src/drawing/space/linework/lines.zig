//! Writing each image arc by arc, in runs behind as many layers.
const std = @import("std");
const c = @import("space_c");
const Model = @import("../Model.zig");
const Work = @import("Work.zig");
const Drawn = Work.Drawn;
const Run = Work.Run;

/// OCCT's tolerances: points closer than `confusion` coincide, and curve
/// parameters closer than `parametric`.
const confusion = 1e-7;
const parametric = 1e-9;

const CellMatch = union(enum) {
    none,
    exact: usize,
    ambiguous,
};

const PendingSighting = struct {
    tool: usize,
    piece: usize,
    arc: usize,
    slot: u1,
    origin: c.HuakArcOrigin,
};

const PendingRay = struct {
    tool: usize,
    piece: usize,
    origin: c.HuakArcOrigin,
};

/// Finds an incident face sheet in one cell's layer stack when that stack
/// identifies the sheet unambiguously without a single-face sighting query.
fn matchCell(layers: []const c.HuakLayer, src: usize, fc: usize, want_facing: c_int) CellMatch {
    var total_face: usize = 0;
    var matching: usize = 0;
    var first_match: ?usize = null;
    var saw_pos = false;
    var saw_neg = false;
    for (layers, 0..) |layer, rank| {
        if (layer.source != src or layer.face != fc) continue;
        total_face += 1;
        if (layer.facing > 0) saw_pos = true else saw_neg = true;
        if (want_facing == 0 or layer.facing == want_facing) {
            if (first_match == null) first_match = rank;
            matching += 1;
        }
    }
    if (matching == 0) return .none;
    if (want_facing != 0) return if (matching == 1) .{ .exact = first_match.? } else .ambiguous;
    if (total_face == 1 or (total_face == 2 and saw_pos and saw_neg)) return .{ .exact = first_match.? };
    return .ambiguous;
}

/// Finds the first sheet of `(src, fc)` matching `want_facing` at or past
/// ordinal `ahead` in a cell's layer stack.
fn matchCellWithAhead(layers: []const c.HuakLayer, src: usize, fc: usize, want_facing: c_int, ahead: usize) ?usize {
    var ord: usize = 0;
    for (layers, 0..) |layer, rank| {
        if (layer.source != src or layer.face != fc) continue;
        if (ord >= ahead and (want_facing == 0 or layer.facing == want_facing)) return rank;
        ord += 1;
    }
    return null;
}

fn ownsFace(origin: c.HuakArcOrigin, source: usize, face: usize) bool {
    return (origin.source[0] == source and origin.face[0] == face) or
        (origin.source[1] == source and origin.face[1] == face);
}

fn mergeRank(current: ?usize, next: ?usize) ?usize {
    const r = next orelse return current;
    return if (current) |c_rank| @min(c_rank, r) else r;
}

/// Writes each image that is a line arc by arc in order along it, in
/// runs behind as many layers.
pub fn drawArcs(self: *Work, drawn: Drawn) Model.Error!void {
    const s = self.scratch;
    var by_image: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    for (drawn.tools, 0..) |tool, t| try by_image.put(s, tool.image, t);

    const Piece = struct { first: f64, last: f64, covering: ?usize };
    const pieces = try s.alloc(std.ArrayList(Piece), drawn.tools.len);
    @memset(pieces, .empty);

    var pending_sightings: std.ArrayList(PendingSighting) = .empty;
    var pending_rays: std.ArrayList(PendingRay) = .empty;
    var ambiguous_pieces: std.ArrayList(PendingRay) = .empty;

    for (0..drawn.arcs.arcs.len) |k| {
        const left = drawn.left(k);
        const right = drawn.right(k);
        for (drawn.arcs.along(k)) |origin| {
            const t = by_image.get(origin.image) orelse return self.model.failWith("an arc shows an image that was not arranged");
            if (drawn.tools[t].kind == null) continue;
            const piece_idx = pieces[t].items.len;
            var best: ?usize = null;
            var any_ambiguous = false;
            for (0..2) |slot| {
                const src = origin.source[slot];
                const side = origin.side[slot];
                if (src == c.HUAK_NO_FACE or side == c.HUAK_SIDE_NONE) continue;
                const fc = origin.face[slot];
                const facing = origin.facing[slot];
                const lm: CellMatch = if (side & c.HUAK_SIDE_LEFT != 0) matchCell(left, src, fc, facing) else .none;
                const rm: CellMatch = if (side & c.HUAK_SIDE_RIGHT != 0) matchCell(right, src, fc, facing) else .none;
                if (lm == .ambiguous or rm == .ambiguous) {
                    try pending_sightings.append(s, .{ .tool = t, .piece = piece_idx, .arc = k, .slot = @intCast(slot), .origin = origin });
                    any_ambiguous = true;
                } else {
                    switch (lm) {
                        .exact => |r| best = mergeRank(best, r),
                        else => {},
                    }
                    switch (rm) {
                        .exact => |r| best = mergeRank(best, r),
                        else => {},
                    }
                }
            }
            try pieces[t].append(s, .{ .first = origin.first, .last = origin.last, .covering = best });
            if (any_ambiguous) {
                if (best == null) try ambiguous_pieces.append(s, .{ .tool = t, .piece = piece_idx, .origin = origin });
            } else if (best == null) {
                try pending_rays.append(s, .{ .tool = t, .piece = piece_idx, .origin = origin });
            }
        }
    }

    if (pending_sightings.items.len > 0) {
        std.mem.sort(PendingSighting, pending_sightings.items, {}, struct {
            fn before(_: void, a: PendingSighting, b: PendingSighting) bool {
                const sa = a.origin.source[a.slot];
                const sb = b.origin.source[b.slot];
                if (sa != sb) return sa < sb;
                return a.origin.face[a.slot] < b.origin.face[b.slot];
            }
        }.before);
        var points: std.ArrayList(c.HuakXY) = .empty;
        var start: usize = 0;
        while (start < pending_sightings.items.len) {
            const first = pending_sightings.items[start];
            const src = first.origin.source[first.slot];
            const fc = first.origin.face[first.slot];
            var end = start + 1;
            while (end < pending_sightings.items.len) : (end += 1) {
                const item = pending_sightings.items[end];
                if (item.origin.source[item.slot] != src or item.origin.face[item.slot] != fc) break;
            }
            points.clearRetainingCapacity();
            for (pending_sightings.items[start..end]) |item| try points.append(s, .{ .x = item.origin.x, .y = item.origin.y });
            const found = try self.view.sightings(src, fc, points.items);
            for (pending_sightings.items[start..end], 0..) |item, i| {
                var ahead: usize = 0;
                for (found.row(i)) |hit| {
                    if (hit.depth - item.origin.depth > item.origin.tolerance + confusion) ahead += 1;
                }
                const side = item.origin.side[item.slot];
                const facing = item.origin.facing[item.slot];
                var slot_rank: ?usize = null;
                if (side & c.HUAK_SIDE_LEFT != 0) slot_rank = mergeRank(slot_rank, matchCellWithAhead(drawn.left(item.arc), src, fc, facing, ahead));
                if (side & c.HUAK_SIDE_RIGHT != 0) slot_rank = mergeRank(slot_rank, matchCellWithAhead(drawn.right(item.arc), src, fc, facing, ahead));
                const slot_ptr = &pieces[item.tool].items[item.piece].covering;
                slot_ptr.* = mergeRank(slot_ptr.*, slot_rank);
            }
            start = end;
        }
        for (ambiguous_pieces.items) |item| {
            if (pieces[item.tool].items[item.piece].covering == null) try pending_rays.append(s, item);
        }
    }

    if (pending_rays.items.len > 0) {
        const points = try s.alloc(c.HuakXY, pending_rays.items.len);
        for (points, pending_rays.items) |*pt, item| pt.* = .{ .x = item.origin.x, .y = item.origin.y };
        const hits = try self.view.rays(points);
        for (pending_rays.items, 0..) |item, i| {
            var covering: usize = 0;
            for (hits.row(i)) |hit| {
                if (ownsFace(item.origin, hit.source, hit.face)) continue;
                if (hit.depth - item.origin.depth > item.origin.tolerance + confusion) covering += 1;
            }
            pieces[item.tool].items[item.piece].covering = covering;
        }
    }

    var written: std.ArrayList(c.HuakPiece) = .empty;
    var runs: std.ArrayList(Run) = .empty;
    for (drawn.tools, pieces) |tool, *list| {
        const kind = tool.kind orelse continue;
        for (list.items) |*piece| {
            const raw = piece.covering orelse 0;
            piece.covering = if (self.layered) raw else @min(raw, 1);
        }
        std.mem.sort(Piece, list.items, {}, struct {
            fn before(_: void, x: Piece, y: Piece) bool {
                return x.first < y.first;
            }
        }.before);
        var start: usize = 0;
        while (start < list.items.len) {
            var end = start + 1;
            while (end < list.items.len and list.items[end].covering == list.items[start].covering) end += 1;
            const first = list.items[start].first;
            const last = list.items[end - 1].last;
            if (last - first > parametric) {
                try written.append(s, .{ .image = tool.image, .whole = 0, .first = first, .last = last });
                try runs.append(s, .{ .source = tool.source, .kind = kind, .other = tool.other, .covering = list.items[start].covering.? });
            }
            start = end;
        }
    }
    try writeRuns(self, written.items, runs.items);
}

/// Writes each piece as a line of its run.
pub fn writeRuns(self: *Work, pieces: []const c.HuakPiece, runs: []const Run) Model.Error!void {
    std.debug.assert(pieces.len == runs.len);
    if (pieces.len == 0) return;
    const approximated = try self.view.approximate(pieces, self.tolerance);
    for (runs, 0..) |run, k| {
        const start = self.out.commands.items.len;
        try self.out.commands.appendSlice(self.allocator, approximated.row(k));
        try self.out.lines.append(self.allocator, .{ .source = run.source, .start = start, .count = self.out.commands.items.len - start, .covering = run.covering, .kind = run.kind, .other = run.other });
    }
}
