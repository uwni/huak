//! Boundary events have a topological order and a drawing enclosure.
//! Equal rounding is not incidence. Sort disjoint intervals directly,
//! and compare exact edge restrictions in each connected overlap.
const std = @import("std");
const Cell = @import("Cell.zig");
const Cut = @import("Cut.zig");
const Chart = @import("Chart.zig");
const Exit = @import("Boundary.zig").Exit;
const g = @import("../../geometry.zig");
const Surd = @import("../../algebra.zig").Surd;
const locus = @import("locus.zig");
const Q = @import("../../algebra.zig").Rational;
const Root = @import("../../algebra.zig").RootValue;
const pb = @import("pullback.zig");
const fiber = @import("fiber.zig");

/// A divided graph already has its domain union certified and each
/// active piece is clipped by Cut.pieces. For a single clipped chart
/// the entire exit enclosure must satisfy its original gates.
fn covers(cell: *Cell, cut: *const Cut, id: u32, edge: Chart.Vec) bool {
    if (cut.divided(cell)) return true;
    const view = &cell.views.items[cell.levels.items[id].view];
    if (view.domain == .clipped) for (view.gates()) |gate| {
        if (gate) |p| if (p.field(edge).value.low < 0) return false;
    };
    return true;
}

/// For a trimmed union only the pieces active on the edge contribute.
/// At a shared endpoint they must all select exactly the same root.
fn restrict(a: std.mem.Allocator, cell: *Cell, e: Exit, box: g.BBox) !?Surd {
    const cut = &cell.cuts.items[e.cut];
    const fixed = Exit.fixedCoordinate(box, e.side);
    if (!cut.divided(cell)) {
        const eq = try @import("implicit.zig").piece(a, cell, cut.support) orelse return null;
        if (eq == .radial and !covers(cell, cut, cut.support.lateral, e.position(box))) return null;
        return eq.restrict(try Q.from(a, fixed), e);
    }
    if (cut.support != .lateral) return null;
    var pieces = Cut.pieces(cut.support, cell, e.position(box));
    var root: ?Surd = null;
    while (try pieces.next()) |part| {
        const eq = try locus.level(a, cell, part.support.lateral) orelse return null;
        const r = try eq.restrict(try Q.from(a, fixed), e) orelse return null;
        if (root != null and try root.?.order(r) != .eq) return null;
        root = r;
    }
    return root;
}

const Order = std.math.Order;

fn against(cell: *Cell, e: Exit, key: Surd, box: g.BBox) !?Order {
    const cut = &cell.cuts.items[e.cut];
    if (cut.support != .lateral) return null;
    var pieces = Cut.pieces(cut.support, cell, e.position(box));
    var result: ?Order = null;
    const a = key.arena();
    while (try pieces.next()) |piece| {
        const id = piece.support.lateral;
        if (!covers(cell, cut, id, pieces.box)) return null;
        const comparison = if (try locus.level(a, cell, id)) |eq| blk: {
            const fixed = try Q.from(a, Exit.fixedCoordinate(box, e.side));
            const point = try eq.restrict(fixed, e) orelse return null;
            break :blk try point.order(key);
        } else blk: {
            const rail = try pb.Rail.init(a, cell, id) orelse return null;
            break :blk try rail.boundaryOrder(cell, e, box, key) orelse return null;
        };
        if (result != null and result.? != comparison) return null;
        result = comparison;
    }
    return result;
}

/// Two non-elementary exits are roots on the same oriented section.
/// At a trim the contributing pieces must identify the same root there.
fn sectionRoot(a: std.mem.Allocator, cell: *Cell, section: pb.Rail, e: Exit, box: g.BBox) !?Root {
    const cut = &cell.cuts.items[e.cut];
    var pieces = Cut.pieces(cut.support, cell, e.position(box));
    var root: ?Root = null;
    while (try pieces.next()) |piece| {
        const id = piece.support.lateral;
        if (!covers(cell, cut, id, pieces.box)) return null;
        const support: fiber.Support = if (try locus.level(a, cell, id)) |eq|
            .{ .equation = eq }
        else
            .{ .rail = pb.Source.read(cell, id) orelse return null };
        const hit = try fiber.restrict(cell, section, support, .{ .edge = .{ .exit = e, .box = box } }) orelse return null;
        var t = hit.root orelse return null;
        if (root != null and try t.order(&root.?) != .eq) return null;
        root = t;
    }
    return root;
}

fn relation(a: std.mem.Allocator, cell: *Cell, list: []Exit, keys: []const ?Surd, j: usize, box: g.BBox) !?Order {
    const x = if (keys.len != 0 and keys[j] != null) try keys[j].?.copy(a) else null;
    const y = if (keys.len != 0 and keys[j - 1] != null) try keys[j - 1].?.copy(a) else null;
    const cmp = if (x) |u|
        if (y) |v| try u.order(v) else (try against(cell, list[j - 1], u, box) orelse return null).invert()
    else if (y) |v|
        try against(cell, list[j], v, box) orelse return null
    else blk: {
        const p = cell.cuts.items[list[j].cut].support;
        const q = cell.cuts.items[list[j - 1].cut].support;
        if (p != .lateral or q != .lateral) return null;
        const edge = list[j].position(box);
        if (try @import("correspondence.zig").shared(cell, p.lateral, q.lateral, edge) != null) break :blk Order.eq;
        const section = try pb.Rail.section(a, box, list[j].side);
        var r = try sectionRoot(a, cell, section, list[j], box) orelse return null;
        var s = try sectionRoot(a, cell, section, list[j - 1], box) orelse return null;
        break :blk try r.order(&s);
    };
    return if (list[j].side < 2) cmp else cmp.invert();
}

fn unordered(list: []Exit) bool {
    // No order has been claimed. The final label must prove that
    // every linear extension gives the same transition.
    var root = list[0].root;
    for (list[1..]) |*p| {
        p.grouped = true;
        p.simultaneous = false;
        root = root.hull(p.root);
    }
    const event = &list[list.len - 1];
    event.root = root;
    event.witness = null;
    return true;
}

noinline fn compare(cell: *Cell, list: []Exit, box: g.BBox) !bool {
    var scratch = std.heap.ArenaAllocator.init(cell.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    // A non-polynomial depth row without an analytic restriction
    // admits no scalar comparison. Do not materialize the remaining
    // expressions when the order-independent proof is already needed.
    var keys: []?Surd = &.{};
    for (list, 0..) |e, i| {
        const key = try restrict(a, cell, e, box);
        if (key == null and cell.cuts.items[e.cut].support != .lateral) return unordered(list);
        if (key != null and keys.len == 0) {
            keys = try a.alloc(?Surd, list.len);
            @memset(keys[0..i], null);
        }
        if (keys.len != 0) keys[i] = key;
    }
    // Insertion moves a whole equal-key run together. A new key
    // equal to its predecessor joins the end of that run.
    var pair = std.heap.ArenaAllocator.init(cell.a);
    defer pair.deinit();
    const tmp = pair.allocator();
    var grouped = false;
    for (1..list.len) |i| {
        var j = i;
        while (j > 0) : (j -= 1) {
            try cell.ctx.debit(1);
            defer _ = pair.reset(.retain_capacity);
            const cmp = relation(tmp, cell, list, keys, j, box) catch |err| return if (err == error.WorkLimit) error.GeometryWorkLimit else err;
            if (cmp == null) return unordered(list);
            if (cmp.? == .eq) {
                list[j].grouped = true;
                list[j].simultaneous = true;
                grouped = true;
            }
            if (cmp.? != .lt) break;
            if (keys.len != 0) std.mem.swap(?Surd, &keys[j], &keys[j - 1]);
            std.mem.swap(Exit, &list[j], &list[j - 1]);
        }
    }
    return grouped;
}

/// Connected component in the interval overlap graph. The stream is
/// sorted by the endpoint encountered first around the boundary.
pub fn extentOf(exits: []const Exit) usize {
    var extent = exits[0].root;
    var end: usize = 1;
    while (end < exits.len and exits[end].side == exits[0].side) : (end += 1) {
        const interval = exits[end].root;
        if (interval.low > extent.high or interval.high < extent.low) break;
        extent = extent.hull(interval);
    }
    return end;
}

pub fn order(cell: *Cell, exits: []Exit, box: g.BBox) !bool {
    var first: usize = 0;
    var grouped = false;
    while (first < exits.len) {
        const end = first + extentOf(exits[first..]);
        if (first + 1 < end and try compare(cell, exits[first..end], box)) grouped = true;
        first = end;
    }
    return grouped;
}
