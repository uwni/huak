//! Back-to-front 3D depth ordering of arranged arc pieces within one covering
//! layer. Pieces sharing a contiguous same-covering `run_id` form one initial
//! chain so non-weaving curves stay unbroken (including across micro-edges
//! absorbed into arrangement vertices). Only genuine 3D self-crossings or hard
//! depth cycles split chains; non-interleaved adjacent spans of a split run
//! re-merge after ordering.
const std = @import("std");
const dag = @import("order/dag.zig");

pub const confusion: f64 = 1e-7;
pub const parametric: f64 = 1e-9;
pub const none_id: usize = std.math.maxInt(usize);

pub const Piece = struct {
    tool: usize,
    source: usize,
    run_id: usize,
    ord: usize,
    arc: usize,
    first: f64,
    last: f64,
    first_vertex: usize,
    last_vertex: usize,
    first_depth: f64,
    mid_depth: f64,
    last_depth: f64,
    tolerance: f64,
    first_tol: f64,
    last_tol: f64,
};

pub const Span = struct { tool: usize, first: f64, last: f64 };

pub const Chain = struct {
    pieces: []const Piece,
    tool: usize,
    source: usize,
    run_id: usize,
    start_ord: usize,
    end_ord: usize,
    first: f64,
    last: f64,
    rep_depth: f64,
    /// False for midpoint-split halves that must only merge by exact parameter touch.
    whole_ords: bool = true,

    pub fn fromPieces(slice: []const Piece, whole_ords: bool) Chain {
        var sum: f64 = 0;
        for (slice) |p| sum += p.mid_depth;
        return .{
            .pieces = slice,
            .tool = slice[0].tool,
            .source = slice[0].source,
            .run_id = slice[0].run_id,
            .start_ord = slice[0].ord,
            .end_ord = slice[slice.len - 1].ord + 1,
            .first = slice[0].first,
            .last = slice[slice.len - 1].last,
            .rep_depth = sum / @as(f64, @floatFromInt(slice.len)),
            .whole_ords = whole_ords,
        };
    }
};

const VertexHit = struct { v: usize, piece: usize, depth: f64, tol: f64 };

/// Orders `input` pieces of one covering layer far-to-near, merging adjacent
/// non-interleaved spans of the same run.
pub fn orderLayer(allocator: std.mem.Allocator, input: []const Piece) std.mem.Allocator.Error![]Span {
    if (input.len == 0) return &.{};
    var clean: std.ArrayList(Piece) = .empty;
    try clean.ensureTotalCapacity(allocator, input.len);
    for (input) |p| {
        if (!(p.last - p.first > parametric)) continue;
        if (p.first_vertex != none_id and p.first_vertex == p.last_vertex and
            @abs(p.first_depth - p.last_depth) > p.first_tol + p.last_tol + confusion and
            p.last - p.first > 2.0 * parametric)
        {
            const halves = splitMid(p);
            try clean.appendSlice(allocator, &halves);
        } else try clean.append(allocator, p);
    }
    if (clean.items.len == 0) return &.{};

    std.mem.sort(Piece, clean.items, {}, struct {
        fn less(_: void, a: Piece, b: Piece) bool {
            if (a.run_id != b.run_id) return a.run_id < b.run_id;
            if (a.ord != b.ord) return a.ord < b.ord;
            return a.first < b.first;
        }
    }.less);

    var current: std.ArrayList(Chain) = .empty;
    var hits: std.ArrayList(VertexHit) = .empty;
    var start: usize = 0;
    while (start < clean.items.len) {
        var end = start + 1;
        while (end < clean.items.len and clean.items[end].run_id == clean.items[start].run_id) : (end += 1) {}
        try appendNoSelfCross(allocator, &current, &hits, clean.items[start..end]);
        start = end;
    }
    if (current.items.len <= 1) return mergeSpans(allocator, current.items);

    var ordered: std.ArrayList(Chain) = .empty;
    try ordered.ensureTotalCapacity(allocator, current.items.len);
    var scratch: dag.Scratch = .{};

    var splits_left: usize = 12;
    while (current.items.len > 0) {
        const pass = try dag.resolvePass(allocator, current.items, &scratch, splits_left == 0);
        for (pass.emitted) |idx| try ordered.append(allocator, current.items[idx]);
        if (pass.remaining.len == 0) break;

        var next_round: std.ArrayList(Chain) = .empty;
        var any_split = false;
        for (pass.remaining) |idx| {
            const ch = current.items[idx];
            if (splits_left > 0 and ch.pieces.len >= 2) {
                const mid = ch.pieces.len / 2;
                try next_round.append(allocator, Chain.fromPieces(ch.pieces[0..mid], ch.whole_ords));
                try next_round.append(allocator, Chain.fromPieces(ch.pieces[mid..], ch.whole_ords));
                any_split = true;
            } else if (splits_left > 0 and ch.pieces.len == 1) {
                const p = ch.pieces[0];
                if (p.first_vertex != none_id and p.last_vertex != none_id and p.last - p.first > 2.0 * parametric) {
                    const halves = try allocator.dupe(Piece, &splitMid(p));
                    try next_round.append(allocator, Chain.fromPieces(halves[0..1], false));
                    try next_round.append(allocator, Chain.fromPieces(halves[1..2], false));
                    any_split = true;
                } else try next_round.append(allocator, ch);
            } else try next_round.append(allocator, ch);
        }
        current = next_round;
        if (any_split) splits_left -= 1 else splits_left = 0;
    }
    return mergeSpans(allocator, ordered.items);
}

fn appendNoSelfCross(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(Chain),
    hits: *std.ArrayList(VertexHit),
    slice: []const Piece,
) !void {
    if (slice.len >= 2) {
        hits.clearRetainingCapacity();
        for (slice, 0..) |p, i| {
            if (p.first_vertex != none_id and (i == 0 or p.first_vertex != slice[i - 1].last_vertex))
                try hits.append(allocator, .{ .v = p.first_vertex, .piece = i, .depth = p.first_depth, .tol = p.first_tol });
            if (p.last_vertex != none_id and p.last_vertex != p.first_vertex)
                try hits.append(allocator, .{ .v = p.last_vertex, .piece = i, .depth = p.last_depth, .tol = p.last_tol });
        }
        std.mem.sort(VertexHit, hits.items, {}, struct {
            fn less(_: void, a: VertexHit, b: VertexHit) bool {
                return if (a.v != b.v) a.v < b.v else a.piece < b.piece;
            }
        }.less);
        var i: usize = 0;
        while (i < hits.items.len) {
            var j = i + 1;
            while (j < hits.items.len and hits.items[j].v == hits.items[i].v) : (j += 1) {
                const a = hits.items[i];
                const b = hits.items[j];
                if (@abs(a.depth - b.depth) > a.tol + b.tol + confusion) {
                    const cut = (a.piece + b.piece + 1) / 2;
                    try appendNoSelfCross(allocator, out, hits, slice[0..cut]);
                    try appendNoSelfCross(allocator, out, hits, slice[cut..]);
                    return;
                }
            }
            i = j;
        }
    }
    try out.append(allocator, Chain.fromPieces(slice, true));
}

fn splitMid(p: Piece) [2]Piece {
    const mid = 0.5 * (p.first + p.last);
    return .{
        .{ .tool = p.tool, .source = p.source, .run_id = p.run_id, .ord = p.ord, .arc = p.arc, .first = p.first, .last = mid, .first_vertex = p.first_vertex, .last_vertex = none_id, .first_depth = p.first_depth, .mid_depth = 0.5 * (p.first_depth + p.mid_depth), .last_depth = p.mid_depth, .tolerance = p.tolerance, .first_tol = p.first_tol, .last_tol = p.tolerance },
        .{ .tool = p.tool, .source = p.source, .run_id = p.run_id, .ord = p.ord, .arc = p.arc, .first = mid, .last = p.last, .first_vertex = none_id, .last_vertex = p.last_vertex, .first_depth = p.mid_depth, .mid_depth = 0.5 * (p.mid_depth + p.last_depth), .last_depth = p.last_depth, .tolerance = p.tolerance, .first_tol = p.tolerance, .last_tol = p.last_tol },
    };
}

fn mergeSpans(allocator: std.mem.Allocator, ordered: []const Chain) ![]Span {
    const Merged = struct {
        tool: usize,
        run_id: usize,
        start_ord: usize,
        end_ord: usize,
        first: f64,
        last: f64,
        whole_ords: bool,
    };
    var merged: std.ArrayList(Merged) = .empty;
    try merged.ensureTotalCapacity(allocator, ordered.len);
    for (ordered) |ch| {
        if (!(ch.last - ch.first > parametric)) continue;
        if (merged.items.len > 0) {
            const prev = &merged.items[merged.items.len - 1];
            if (prev.run_id == ch.run_id) {
                if (prev.whole_ords and ch.whole_ords and prev.end_ord == ch.start_ord) {
                    prev.end_ord = ch.end_ord;
                    prev.last = ch.last;
                    continue;
                }
                if (prev.whole_ords and ch.whole_ords and ch.end_ord == prev.start_ord) {
                    prev.start_ord = ch.start_ord;
                    prev.first = ch.first;
                    continue;
                }
                if (@abs(prev.last - ch.first) <= parametric) {
                    prev.last = ch.last;
                    prev.end_ord = @max(prev.end_ord, ch.end_ord);
                    prev.whole_ords = false;
                    continue;
                }
                if (@abs(ch.last - prev.first) <= parametric) {
                    prev.first = ch.first;
                    prev.start_ord = @min(prev.start_ord, ch.start_ord);
                    prev.whole_ords = false;
                    continue;
                }
            }
        }
        try merged.append(allocator, .{
            .tool = ch.tool,
            .run_id = ch.run_id,
            .start_ord = ch.start_ord,
            .end_ord = ch.end_ord,
            .first = ch.first,
            .last = ch.last,
            .whole_ords = ch.whole_ords,
        });
    }
    const spans = try allocator.alloc(Span, merged.items.len);
    for (spans, merged.items) |*dst, m| dst.* = .{ .tool = m.tool, .first = m.first, .last = m.last };
    return spans;
}

fn testPiece(tool: usize, source: usize, run_id: usize, ord: usize, arc: usize, first: f64, last: f64, fv: usize, lv: usize, fd: f64, md: f64, ld: f64) Piece {
    return .{
        .tool = tool,
        .source = source,
        .run_id = run_id,
        .ord = ord,
        .arc = arc,
        .first = first,
        .last = last,
        .first_vertex = fv,
        .last_vertex = lv,
        .first_depth = fd,
        .mid_depth = md,
        .last_depth = ld,
        .tolerance = 1e-6,
        .first_tol = 1e-6,
        .last_tol = 1e-6,
    };
}

test "crossing curves order far before near and stay unbroken" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cross = [_]Piece{
        testPiece(0, 0, 0, 0, 0, 0, 0.5, 0, 2, 5, 5, 5),
        testPiece(0, 0, 0, 1, 1, 0.5, 1.0, 2, 1, 5, 5, 5),
        testPiece(1, 1, 1, 0, 2, 0, 0.5, 3, 2, -5, -5, -5),
        testPiece(1, 1, 1, 1, 3, 0.5, 1.0, 2, 4, -5, -5, -5),
    };
    const spans = try orderLayer(arena.allocator(), &cross);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(@as(usize, 1), spans[0].tool);
    try std.testing.expectEqual(@as(usize, 0), spans[1].tool);
}

test "same run bridges absorbed micro-edge gap without fragmenting" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const pieces = [_]Piece{
        testPiece(0, 0, 0, 0, 0, 0.0, 0.4999, 0, 1, 2, 4, 6),
        testPiece(0, 0, 0, 1, 1, 0.5001, 1.0, 1, 2, 6, 4, 2),
        testPiece(0, 0, 1, 0, 2, 2.0, 2.5, 3, 4, 2, 4, 6),
        testPiece(0, 0, 1, 1, 3, 2.5, 3.0, 4, 5, 6, 4, 2),
    };
    const spans = try orderLayer(arena.allocator(), &pieces);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), spans[0].first, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), spans[0].last, 1e-12);
}

test "hard 3D depth overrides conflicting equal-depth source tie-break without splitting" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const pieces = [_]Piece{
        testPiece(0, 0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0),
        testPiece(1, 1, 1, 0, 1, 0, 1, 0, 1, 0, 0.05, 0.05),
    };
    const spans = try orderLayer(arena.allocator(), &pieces);
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expectEqual(@as(usize, 0), spans[0].tool);
    try std.testing.expectEqual(@as(usize, 1), spans[1].tool);
}

test "slanted endpoint depth and coplanar source tie-break" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const slanted = [_]Piece{
        testPiece(0, 0, 0, 0, 0, 0, 1, 0, 1, -30, -10, 10),
        testPiece(1, 1, 1, 0, 1, 0, 1, 1, 2, 0, 0, 0),
    };
    try std.testing.expectEqual(@as(usize, 1), (try orderLayer(a, &slanted))[0].tool);

    const coplanar = [_]Piece{
        testPiece(0, 0, 0, 0, 0, 0, 1, 0, 1, -10, -5, 0),
        testPiece(1, 10, 1, 0, 1, 0, 1, 1, 2, 0, 5, 10),
    };
    try std.testing.expectEqual(@as(usize, 1), (try orderLayer(a, &coplanar))[0].tool);
}

test "three-rod Penrose depth cycle breaks cleanly via midpoint split" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cycle = [_]Piece{
        testPiece(0, 0, 0, 0, 0, 0, 1, 2, 0, -1, 0, 1),
        testPiece(1, 1, 1, 0, 1, 0, 1, 0, 1, -1, 0, 1),
        testPiece(2, 2, 2, 0, 2, 0, 1, 1, 2, -1, 0, 1),
    };
    const sc = try orderLayer(arena.allocator(), &cycle);
    const Pos = struct {
        fn find(list: []const Span, tool: usize, t: f64) usize {
            for (list, 0..) |sp, i| if (sp.tool == tool and sp.first <= t + 1e-9 and t <= sp.last + 1e-9) return i;
            unreachable;
        }
    };
    try std.testing.expect(Pos.find(sc, 1, 0.1) < Pos.find(sc, 0, 0.9));
    try std.testing.expect(Pos.find(sc, 2, 0.1) < Pos.find(sc, 1, 0.9));
    try std.testing.expect(Pos.find(sc, 0, 0.1) < Pos.find(sc, 2, 0.9));
}
