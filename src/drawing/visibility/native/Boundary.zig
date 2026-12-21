//! Directed half-edges of the visible arrangement. A split is crossed
//! by one ordered stream of vertices, each with a bundle of incidences.
//! Once matched, the two temporary lists become the global path links.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const B = @import("../../algebra.zig").Bounds;
const Boundary = @This();
const Allocator = std.mem.Allocator;
const Point = g.Point;
const none = std.math.maxInt(u32);

pub const Ports = struct {
    incoming: u32 = none,
    outgoing: u32 = none,

    pub fn empty(self: Ports) bool {
        return self.incoming == none and self.outgoing == none;
    }

    pub fn shifted(self: Ports, base: u32) Ports {
        return .{
            .incoming = if (self.incoming == none) none else self.incoming + base,
            .outgoing = if (self.outgoing == none) none else self.outgoing + base,
        };
    }
};

pub const Exit = struct {
    side: u2,
    /// A group shares one certified transition of the final labels.
    /// Within it either exact incidence or monotonicity is required.
    grouped: bool = false,
    simultaneous: bool = false,
    deferred: bool = false,
    /// For a disjoint graph, the two exits delimit its own run of
    /// interior vertices. Opposite owners read the same run in reverse.
    offset: u32 = 0,
    root: B,
    cut: usize,
    witness: ?u32 = null,
    ports: Ports = .{},

    pub fn fixedCoordinate(box: g.BBox, side: u2) f64 {
        return switch (side) {
            0 => box.min.y,
            1 => box.max.x,
            2 => box.max.y,
            3 => box.min.x,
        };
    }

    pub fn position(self: Exit, box: g.BBox) @import("Chart.zig").Vec {
        const fixed = B.point(fixedCoordinate(box, self.side));
        return if (self.side % 2 == 0) .{ .x = self.root, .y = fixed } else .{ .x = fixed, .y = self.root };
    }

    pub fn before(_: void, x: Exit, y: Exit) bool {
        if (x.side != y.side) return x.side < y.side;
        return if (x.side < 2) x.root.low < y.root.low else x.root.high > y.root.high;
    }
};

/// Interior vertices are shared by both owners of a visible interface.
/// Every owner at a matched vertex uses the same coordinate.
pub const Span = struct {
    first: u32,
    end: u32,
    pub fn reversed(self: Span) Span {
        return .{ .first = self.end, .end = self.first };
    }
};

const Edge = struct {
    path: u32,
    point: Point = undefined,
    span: Span,
    next: u32,
    prev: u32,
};

edges: std.ArrayList(Edge) = .empty,
interior: std.ArrayList(Point) = .empty,
vertices: usize = 0,
linked: usize = 0,

pub fn deinit(self: *Boundary, a: Allocator) void {
    self.edges.deinit(a);
    self.interior.deinit(a);
}

pub fn append(self: *Boundary, a: Allocator, p: Point, max: usize) !void {
    if (self.interior.items.len >= @min(max, std.math.maxInt(u32))) return error.GeometryWorkLimit;
    try self.interior.append(a, p);
}

/// Concatenate the right subtree in traversal order. Only its
/// relative edge and interior indices need relocation.
pub fn merge(self: *Boundary, a: Allocator, right: *const Boundary, max: usize) !u32 {
    const base = self.edges.items.len;
    const points = self.interior.items.len;
    if (right.vertices > max - self.vertices or right.edges.items.len > none - base or right.interior.items.len > none - points) return error.GeometryWorkLimit;
    try self.interior.appendSlice(a, right.interior.items);
    try self.edges.ensureUnusedCapacity(a, right.edges.items.len);
    const offset: u32 = @intCast(points);
    const origin: u32 = @intCast(base);
    for (right.edges.items) |e| {
        var moved = e;
        moved.span.first += offset;
        moved.span.end += offset;
        if (e.prev != none) moved.prev += origin;
        if (e.next != none) moved.next += origin;
        self.edges.appendAssumeCapacity(moved);
    }
    self.vertices += right.vertices;
    self.linked += right.linked;
    return origin;
}

pub fn add(self: *Boundary, a: Allocator, path: u32, from: *Ports, to: *Ports, span: Span, max_vertices: usize) !void {
    const n: usize = @max(span.first, span.end) - @min(span.first, span.end);
    if (n >= max_vertices - self.vertices or self.edges.items.len >= std.math.maxInt(u32)) return error.GeometryWorkLimit;
    self.vertices += 1 + n;
    const index: u32 = @intCast(self.edges.items.len);
    try self.edges.append(a, .{ .path = path, .span = span, .prev = from.outgoing, .next = to.incoming });
    from.outgoing = index;
    to.incoming = index;
}

/// Owners are emitted in path order. Match both directions separately.
/// A layer can end where a different one starts, or both can continue.
pub fn join(self: *Boundary, x: Ports, y: Ports, point: Point) !void {
    for ([_]u32{ x.incoming, y.incoming }, [_]u32{ y.outgoing, x.outgoing }) |end, start| {
        var i = end;
        var j = start;
        while (i != none and j != none) {
            const a = &self.edges.items[i];
            const b = &self.edges.items[j];
            if (a.path != b.path) return error.UnresolvedTopology;
            const next = a.next;
            const prev = b.prev;
            a.next = j;
            b.prev = i;
            b.point = point;
            self.linked += 1;
            i = next;
            j = prev;
        }
        if (i != j) return error.UnresolvedTopology;
    }
}

pub fn paths(self: *Boundary, a: Allocator, count: usize) ![]Path {
    if (self.linked != self.edges.items.len) return error.UnresolvedTopology;
    const result = try a.alloc(Path, count);
    errdefer a.free(result);
    for (result) |*path| path.* = Path.init(a);
    errdefer for (result) |*p| p.deinit();
    for (self.edges.items, 0..) |*edge, start| {
        if (edge.prev == none) continue;
        const path = &result[edge.path];
        try path.moveTo(edge.point);
        var item = edge;
        while (true) {
            if (item.prev == none) return error.UnresolvedTopology;
            item.prev = none;
            var i = item.span.first;
            while (i < item.span.end) : (i += 1) try path.lineTo(self.interior.items[i]);
            while (i > item.span.end) {
                i -= 1;
                try path.lineTo(self.interior.items[i]);
            }
            if (item.next == start) break;
            if (item.next == none) return error.UnresolvedTopology;
            item = &self.edges.items[item.next];
            try path.lineTo(item.point);
        }
        try path.close();
    }
    return result;
}
