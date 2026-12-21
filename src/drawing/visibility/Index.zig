//! Contiguous median tree. A depth-first query skips whole subtrees via
//! their end offsets, without retaining a list of overlapping pairs.
const std = @import("std");
const takeWork = @import("../algebra.zig").takeWork;
const g = @import("../geometry.zig");
const Facet = @import("Facet.zig");
const Index = @This();
const Allocator = std.mem.Allocator;
const leaf_size = 8;
pub const Piece = struct {
    points: Facet.Triangle,
    source: u32,

    fn box(self: *const Piece) g.BBox {
        return .fromSlice(&self.points);
    }
    fn less(axis: usize, a: Piece, b: Piece) bool {
        const x = a.box();
        const y = b.box();
        const k = x.low(axis) * 0.5 + x.high(axis) * 0.5;
        const l = y.low(axis) * 0.5 + y.high(axis) * 0.5;
        return k < l or (k == l and a.source < b.source);
    }
};

const Node = struct {
    box: g.BBox,
    high: f64,
    first: u32,
    last: u32,
    end: u32,
    owner: u32,
};

nodes: std.ArrayList(Node) = .empty,
pieces: []Piece,
facets: []const Facet,

pub fn init(a: Allocator, facets: []const Facet, pieces: []Piece) !Index {
    if (pieces.len > std.math.maxInt(u32)) return error.GeometryWorkLimit;
    var self: Index = .{ .pieces = pieces, .facets = facets };
    errdefer self.deinit(a);
    if (pieces.len != 0) try self.build(a, 0, pieces.len);
    return self;
}

pub fn deinit(self: *Index, a: Allocator) void {
    self.nodes.deinit(a);
    self.* = undefined;
}

fn build(self: *Index, a: Allocator, first: usize, last: usize) !void {
    const list = self.pieces[first..last];
    var bounds = list[0].box();
    var high = self.facets[list[0].source].high();
    var owner = self.facets[list[0].source].path;
    for (list[1..]) |*p| {
        bounds = bounds.unite(p.box());
        high = @max(high, self.facets[p.source].high());
        if (owner != self.facets[p.source].path) owner = std.math.maxInt(u32);
    }
    const id = self.nodes.items.len;
    try self.nodes.append(a, undefined);
    if (list.len > leaf_size) {
        const axis: usize = @intFromBool(bounds.height() > bounds.width());
        std.mem.sortUnstable(Piece, list, axis, Piece.less);
        const mid = first + list.len / 2;
        try self.build(a, first, mid);
        try self.build(a, mid, last);
    }
    self.nodes.items[id] = .{ .box = bounds, .first = @intCast(first), .last = @intCast(last), .end = @intCast(self.nodes.items.len), .high = high, .owner = owner };
}

fn overlaps(a: g.BBox, b: g.BBox) bool {
    return a.min.x < b.max.x and a.max.x > b.min.x and a.min.y < b.max.y and a.max.y > b.min.y;
}

pub const Cursor = struct {
    index: *const Index,
    box: g.BBox,
    low: f64,
    exclude: ?u32,
    i: usize = 0,
    start: usize = 0,
    stop: usize = 0,

    pub fn next(self: *Cursor, work: *usize) !?*const Piece {
        while (true) {
            while (self.start < self.stop) {
                const p = &self.index.pieces[self.start];
                self.start += 1;
                if (!takeWork(work, 1)) return error.GeometryWorkLimit;
                if (overlaps(self.box, p.box())) return p;
            }
            if (self.i == self.index.nodes.items.len) return null;
            if (!takeWork(work, 1)) return error.GeometryWorkLimit;
            const node = &self.index.nodes.items[self.i];
            if (node.high < self.low or self.exclude == node.owner or !overlaps(node.box, self.box)) {
                self.i = node.end;
                continue;
            }
            self.i += 1;
            if (node.last - node.first <= leaf_size) {
                self.start = node.first;
                self.stop = node.last;
            }
        }
    }
};

pub fn candidates(self: *const Index, target: *const Piece, front: bool) Cursor {
    const face = &self.facets[target.source];
    return .{ .index = self, .box = target.box(), .low = face.low(), .exclude = if (front) face.path else null };
}
