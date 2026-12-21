//! First subtract authorized higher halo sheets. Then compare only the
//! surviving ink, so a hidden source cannot occlude another target when
//! the two have different permissions. Accumulate each source once.
const std = @import("std");
const takeWork = @import("../algebra.zig").takeWork;
const Visibility = @import("../Visibility.zig");
const Index = @import("Index.zig");
const Facet = @import("Facet.zig");
const clip = @import("clip.zig");
const Path = @import("../path/Path.zig");
const region = @import("../region/root.zig");
const Allocator = std.mem.Allocator;
const Pieces = std.ArrayList(Index.Piece);
const g = @import("../geometry.zig");

const Solver = struct {
    a: Allocator,
    surface: *const Visibility,
    policy: Visibility.Policy,
    work: usize,
    stats: Visibility.Stats,
    current: clip.Batch = .{},
    next: clip.Batch = .{},
    cutter: clip.Cutter = .{},

    fn pass(self: *Solver, ink: []const Index.Piece, index: *const Index, front: bool, result: *Pieces) !void {
        for (ink) |*target| {
            const under = &self.surface.facets[target.source];
            self.current.clear();
            try self.current.add(self.a, &target.points);
            var query = index.candidates(target, front);
            while (try query.next(&self.work)) |mask| {
                const over = &self.surface.facets[mask.source];
                if (front) {
                    if (under.path == over.path) continue;
                } else if (!try self.policy.allows(over.source(), under.source(), &self.work)) continue;
                const order = try over.dominates(under);
                if (order == false) continue;
                const ordered = clip.ordered(mask.points);
                self.stats.candidates += 1;
                self.next.clear();
                for (0..self.current.ends.items.len) |i| {
                    const poly = self.current.polygon(i);
                    if (!takeWork(&self.work, poly.len)) return error.GeometryWorkLimit;
                    const effect = try self.cutter.subtract(self.a, poly, under, ordered, over, order == true, &self.next);
                    if (effect != .unchanged) {
                        self.stats.cuts += 1;
                        if (effect == .compared) self.stats.comparisons += 1;
                    }
                    if (self.next.points.items.len > self.surface.options.max_vertices) return error.GeometryWorkLimit;
                }
                std.mem.swap(clip.Batch, &self.current, &self.next);
                if (self.current.ends.items.len == 0) break;
            }
            for (0..self.current.ends.items.len) |i| {
                const poly = self.current.polygon(i);
                if (poly.len - 2 > self.surface.options.max_vertices / 3 -| result.items.len) return error.GeometryWorkLimit;
                try result.ensureUnusedCapacity(self.a, poly.len - 2);
                for (2..poly.len) |j| {
                    const tr: Facet.Triangle = .{ poly[0], poly[j - 1], poly[j] };
                    if (g.orientation(tr[0], tr[1], tr[2]) == .gt)
                        result.appendAssumeCapacity(.{ .points = tr, .source = target.source });
                }
            }
        }
    }
};

pub fn run(a: Allocator, surface: *const Visibility, policy: Visibility.Policy) !Visibility.Result {
    var state = Solver{ .a = a, .surface = surface, .policy = policy, .work = surface.options.max_work, .stats = surface.stats };
    defer state.current.deinit(a);
    defer state.next.deinit(a);
    defer state.cutter.deinit(a);
    var ink: Pieces = .empty;
    defer ink.deinit(a);
    var masks: Pieces = .empty;
    defer masks.deinit(a);
    var spare: Pieces = .empty;
    defer spare.deinit(a);
    const use_masks = policy.grants == null or policy.grants.?.len != 0;
    for (surface.facets, 0..) |*face, i| {
        if (!use_masks and face.band != .ink) continue;
        const list = if (face.band == .ink) &ink else &masks;
        try list.append(a, .{ .points = face.p, .source = @intCast(i) });
    }
    if (masks.items.len > 0) {
        var index = try Index.init(a, surface.facets, masks.items);
        defer index.deinit(a);
        try state.pass(ink.items, &index, false, &spare);
        std.mem.swap(Pieces, &ink, &spare);
    }
    masks.clearAndFree(a);
    if (policy.mode == .front and surface.paths > 1) {
        var index = try Index.init(a, surface.facets, ink.items);
        defer index.deinit(a);
        spare.clearRetainingCapacity();
        try state.pass(ink.items, &index, true, &spare);
        std.mem.swap(Pieces, &ink, &spare);
    }
    spare.clearAndFree(a);
    state.stats.fragments = ink.items.len;
    const paths = try boundaries(a, surface, ink.items);
    return .{ .allocator = a, .paths = paths, .stats = state.stats };
}

fn boundaries(a: Allocator, surface: *const Visibility, pieces: []const Index.Piece) ![]Path {
    const paths = try a.alloc(Path, surface.paths);
    errdefer a.free(paths);
    for (paths) |*p| p.* = Path.init(a);
    errdefer for (paths) |*p| p.deinit();
    if (pieces.len > surface.options.max_vertices / 3) return error.GeometryWorkLimit;
    try @import("boundary.zig").assemble(a, surface.facets, pieces, paths);
    const opts: region.Options = .{ .tolerance = surface.options.tolerance, .max_vertices = surface.options.max_vertices, .max_segments = surface.options.max_vertices };
    for (paths) |*p| {
        if (p.segments.len == 0) continue;
        const result = try region.combine(a, p.*, Path.init(a), .unite, opts);
        p.deinit();
        p.* = result;
    }
    return paths;
}
