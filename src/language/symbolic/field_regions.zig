//! Predicate-driven 2D region decomposition for piecewise-smooth ColorFunction(2).
//! Smooth fields and single-patch covers bypass this module completely.
//! Each predicate is extracted once on the full box and combined via
//! `region.combine` so adjacent regions share watertight boundaries.
const std = @import("std");
const g = @import("../../drawing/geometry.zig");
const Path = @import("../../drawing/path/Path.zig");
const region_ops = @import("../../drawing/region/root.zig");
const implicit = @import("../../drawing/implicit.zig");
const expr = @import("../../drawing/expr.zig");
const subdivision = @import("../../drawing/subdivision.zig");
const linear = @import("../../drawing/style/linearize.zig");
const Field = @import("../../drawing/style/linearize/Field.zig");
const blocks = @import("blocks.zig");
const logic = @import("boolean.zig");
const box_guards = @import("box_guards.zig");
const leaf_query = @import("leaf_query.zig");
const thin_zero = @import("thin_zero.zig");
const Allocator = std.mem.Allocator;

const Box = Field.Patch.Box;

/// Build a piecewise-smooth 2D field over closed rectangle `box`.
/// Smooth fields and single-patch covers take the zero-clip fast path.
pub fn build(
    allocator: Allocator,
    function: anytype,
    options: Field.Options,
    proof: *linear.Proof,
    points: anytype,
    boxes: anytype,
    box: Box,
) !Field {
    if (options.max_patches == 0) return error.PatchLimit;
    if (!(options.boundary_tolerance > 0) or !std.math.isFinite(options.boundary_tolerance)) return error.InvalidTolerance;
    const mid_u = subdivision.midpoint(box[0].lo, box[0].hi);
    const mid_v = subdivision.midpoint(box[1].lo, box[1].hi);
    if (!(box[0].lo < mid_u and mid_u < box[0].hi) or !(box[1].lo < mid_v and mid_v < box[1].hi)) {
        return Field.build(allocator, options, proof, points, boxes, box);
    }

    const plan = &function.source.program.plan;
    if (plan.blocks.len == 1 and plan.blocks[0].exit == .returned) {
        return Field.build(allocator, options, proof, points, boxes, box);
    }
    var fork: blocks.Branch = undefined;
    try boxes.state.start(box);
    const definite = plan.follow(&boxes.state, boxes.predicates, &boxes.ip, &fork) catch |err| switch (err) {
        error.Subdivide => null,
        else => return err,
    };
    if (definite != null) {
        return Field.build(allocator, options, proof, points, boxes, box);
    }

    if (try singlePatchFastPath(allocator, proof, points, boxes, box)) |flat| {
        return flat;
    }
    return buildPiecewise(allocator, function, options, proof, points, boxes, box);
}

fn singlePatchFastPath(
    allocator: Allocator,
    proof: *linear.Proof,
    points: anytype,
    boxes: anytype,
    box: Box,
) !?Field {
    var colors: Field.Patch.Corners = undefined;
    const u = [2]f64{ box[0].lo, box[0].hi };
    const v = [2]f64{ box[1].lo, box[1].hi };
    inline for (subdivision.corners, &colors) |p, *slot| {
        try proof.charge();
        slot.* = points.evaluate(.{ u[p[0]], v[p[1]] }) catch |err| switch (err) {
            error.InvalidColor, error.DivisionByZero, error.NonFinite => return null,
            else => return err,
        };
    }
    const patch: Field.Patch = .{ .domain = box, .colors = colors };
    const bound = (try proof.testBox(2, boxes, &patch, box)) orelse return null;
    const out = try allocator.alloc(Field.Patch, 1);
    out[0] = patch;
    return .{ .patches = out, .max_error = bound, .estimated = proof.estimated };
}

const PartitionCache = struct {
    allocator: Allocator,
    entries: std.AutoHashMapUnmanaged(u32, implicit.Partition) = .empty,

    fn deinit(self: *PartitionCache) void {
        var it = self.entries.valueIterator();
        while (it.next()) |p| p.deinit();
        self.entries.deinit(self.allocator);
    }

    fn get(
        self: *PartitionCache,
        bindings: expr.Bindings(2),
        rel_id: expr.Id,
        box: Box,
        options: implicit.Options,
        remaining: *usize,
    ) !*const implicit.Partition {
        const gop = try self.entries.getOrPut(self.allocator, rel_id.index);
        if (!gop.found_existing) {
            errdefer _ = self.entries.remove(rel_id.index);
            gop.value_ptr.* = try implicit.partition(self.allocator, bindings, rel_id, box, options, remaining);
        }
        return gop.value_ptr;
    }
};

const WorkItem = struct {
    clip: Path,
    bbox: g.BBox,
    edge: blocks.Transfer,
    facts: []?bool,
    guards: box_guards.GuardSet = .{},
    closed_boundary: bool = true,

    fn deinit(self: *WorkItem, allocator: Allocator) void {
        self.clip.deinit();
        allocator.free(self.facts);
    }
};

const LeafPiece = struct {
    clip: Path,
    bbox: g.BBox,
    facts: []?bool,
    guards: box_guards.GuardSet,
    closed_boundary: bool,

    fn deinit(self: *LeafPiece, allocator: Allocator) void {
        self.clip.deinit();
        allocator.free(self.facts);
    }
};

fn buildPiecewise(
    allocator: Allocator,
    function: anytype,
    options: Field.Options,
    proof: *linear.Proof,
    points: anytype,
    boxes: anytype,
    box: Box,
) !Field {
    const plan = &function.source.program.plan;
    const bindings = function.source.program.graph.bindings;
    const defs = plan.definitions;

    const relations = try allocator.alloc(?expr.Id, defs);
    defer allocator.free(relations);
    plan.fillRelations(relations);

    var cache: PartitionCache = .{ .allocator = allocator };
    defer cache.deinit();

    var work: std.ArrayList(WorkItem) = .empty;
    defer {
        for (work.items) |*item| item.deinit(allocator);
        work.deinit(allocator);
    }

    var leaves: std.ArrayList(LeafPiece) = .empty;
    defer {
        for (leaves.items) |*leaf| leaf.deinit(allocator);
        leaves.deinit(allocator);
    }

    {
        const root_facts = try allocator.alloc(?bool, defs);
        errdefer allocator.free(root_facts);
        @memset(root_facts, null);
        var root_clip = try thin_zero.rectPath(allocator, box);
        errdefer root_clip.deinit();
        try work.append(allocator, .{
            .clip = root_clip,
            .bbox = .{ .min = .{ .x = box[0].lo, .y = box[1].lo }, .max = .{ .x = box[0].hi, .y = box[1].hi } },
            .edge = .{ .target = 0, .ordinal = 0 },
            .facts = root_facts,
        });
    }

    const implicit_opts: implicit.Options = .{
        .tolerance = options.boundary_tolerance,
        .max_depth = @intCast(@min(options.max_depth, 14)),
        .max_work = proof.remaining,
        .allow_estimates = options.allow_estimates,
    };
    const region_opts: region_ops.Options = .{
        .tolerance = @min(g.curve_tolerance, options.boundary_tolerance * 0.25),
        .fill_rule = .nonzero,
    };
    const full_area = (box[0].hi - box[0].lo) * (box[1].hi - box[1].lo);
    const min_area = full_area * 1e-14;
    var max_boundary_error: f64 = 0;

    while (work.pop()) |raw_item| {
        var item = raw_item;
        var owned = true;
        defer if (owned) item.deinit(allocator);

        if (item.clip.segments.len == 0 or item.clip.signedArea() <= min_area) continue;
        try proof.charge();

        const item_box: Box = .{
            .{ .lo = item.bbox.min.x, .hi = item.bbox.max.x },
            .{ .lo = item.bbox.min.y, .hi = item.bbox.max.y },
        };
        try boxes.state.start(item_box);
        switch (try leaf_query.advanceItem(plan, &item, boxes, relations)) {
            .returned => {
                if (leaves.items.len >= options.max_regions) return error.RegionLimit;
                try leaves.append(allocator, .{
                    .clip = item.clip,
                    .bbox = item.bbox,
                    .facts = item.facts,
                    .guards = item.guards,
                    .closed_boundary = item.closed_boundary,
                });
                owned = false;
            },
            .failure => |err| {
                if ((try thin_zero.findInteriorPoint(&item.clip, item.bbox)) != null) return err;
            },
            .branch => |b| {
                if (relations[b.test_id]) |rel_id| {
                    const part = try cache.get(bindings, rel_id, box, implicit_opts, &proof.remaining);
                    if (part.estimated) try proof.noteEstimate();
                    max_boundary_error = @max(max_boundary_error, part.max_boundary_error);
                    const r = try bindings.program.relation(rel_id);
                    try splitByRelation(allocator, &work, &item, b.test_id, b.yes, b.no, r, part, region_opts, min_area, options, function, points, relations, box);
                } else if (leaf_query.resolveUndecidedRelation(plan, item.facts, relations, b.test_id)) |rel_test_id| {
                    const rel_id = relations[rel_test_id].?;
                    const part = try cache.get(bindings, rel_id, box, implicit_opts, &proof.remaining);
                    if (part.estimated) try proof.noteEstimate();
                    max_boundary_error = @max(max_boundary_error, part.max_boundary_error);
                    const r = try bindings.program.relation(rel_id);
                    // Re-enter the current block once the underlying relation is fixed.
                    try splitByRelation(allocator, &work, &item, rel_test_id, item.edge, item.edge, r, part, region_opts, min_area, options, function, points, relations, box);
                } else {
                    if (leaves.items.len >= options.max_regions) return error.RegionLimit;
                    try leaves.append(allocator, .{
                        .clip = item.clip,
                        .bbox = item.bbox,
                        .facts = item.facts,
                        .guards = item.guards,
                        .closed_boundary = item.closed_boundary,
                    });
                    owned = false;
                }
            },
        }
    }

    if (leaves.items.len == 0) return error.InvalidDomain;
    return assembleField(allocator, function, options, proof, points, boxes, leaves.items, relations, full_area, max_boundary_error);
}

fn assembleField(
    allocator: Allocator,
    function: anytype,
    options: Field.Options,
    proof: *linear.Proof,
    points: anytype,
    boxes: anytype,
    leaves: []LeafPiece,
    relations: []const ?expr.Id,
    full_area: f64,
    max_boundary_error: f64,
) !Field {
    var all_patches: std.ArrayList(Field.Patch) = .empty;
    errdefer all_patches.deinit(allocator);
    var out_regions: std.ArrayList(Field.Region) = .empty;
    errdefer {
        for (out_regions.items) |*r| {
            var c = r.clip;
            c.deinit();
        }
        out_regions.deinit(allocator);
    }

    var worst_error: f64 = 0;
    for (leaves) |*leaf| {
        var leaf_points: leaf_query.LeafPoints(@TypeOf(function), @TypeOf(points)) = .{
            .function = function,
            .points = points,
            .facts = leaf.facts,
            .relations = relations,
        };
        var leaf_boxes: leaf_query.LeafBoxes(@TypeOf(function), @TypeOf(boxes)) = .{
            .function = function,
            .boxes = boxes,
            .facts = leaf.facts,
            .guards = leaf.guards,
            .relations = relations,
        };
        if (try thin_zero.findInteriorPoint(&leaf.clip, leaf.bbox)) |pt| {
            try proof.charge();
            _ = try points.evaluate(.{ pt.x, pt.y });
        }
        const fill = try Field.buildInRegion(
            allocator,
            options,
            proof,
            &leaf_points,
            &leaf_boxes,
            &leaf.clip,
            leaf.bbox,
            &all_patches,
            &worst_error,
        );
        try out_regions.ensureUnusedCapacity(allocator, 1);
        const moved_clip = leaf.clip;
        leaf.clip = Path.init(allocator);
        out_regions.appendAssumeCapacity(.{
            .clip = moved_clip,
            .fill = fill,
            .bbox = leaf.bbox,
            .closed_boundary = leaf.closed_boundary,
        });
    }

    if (out_regions.items.len == 1 and out_regions.items[0].fill == .patches and
        @abs(out_regions.items[0].clip.signedArea() - full_area) <= full_area * 1e-12)
    {
        var only = out_regions.items[0].clip;
        only.deinit();
        out_regions.deinit(allocator);
        return .{
            .patches = try all_patches.toOwnedSlice(allocator),
            .regions = &.{},
            .max_error = worst_error,
            .max_boundary_error = max_boundary_error,
            .estimated = proof.estimated,
        };
    }

    const owned_patches = try all_patches.toOwnedSlice(allocator);
    errdefer allocator.free(owned_patches);
    const owned_regions = try out_regions.toOwnedSlice(allocator);
    return .{
        .patches = owned_patches,
        .regions = owned_regions,
        .max_error = worst_error,
        .max_boundary_error = max_boundary_error,
        .estimated = proof.estimated,
    };
}

fn splitByRelation(
    allocator: Allocator,
    work: *std.ArrayList(WorkItem),
    item: *const WorkItem,
    test_id: logic.Id,
    yes_edge: blocks.Transfer,
    no_edge: blocks.Transfer,
    r: expr.Relation,
    part: *const implicit.Partition,
    region_opts: region_ops.Options,
    min_area: f64,
    options: Field.Options,
    function: anytype,
    points: anytype,
    relations: []const ?expr.Id,
    domain_box: Box,
) !void {
    if ((r.op == .equal or r.op == .not_equal) and part.zero_is_thin and part.has_zero) {
        const eq_truth = (r.op == .equal);
        try thin_zero.checkThinZero(allocator, &item.clip, item.bbox, item.facts, test_id, r, part, eq_truth, options, function, points, relations, domain_box);
        const main_truth = !eq_truth;
        const main_edge = if (main_truth) yes_edge else no_edge;
        try pushChild(allocator, work, item, try item.clip.clone(allocator), main_edge, test_id, main_truth, item.closed_boundary, min_area);
        return;
    }

    var yes_mask = try thin_zero.maskFor(allocator, part, r.op, true, region_opts);
    defer yes_mask.deinit();
    var no_mask = try thin_zero.maskFor(allocator, part, r.op, false, region_opts);
    defer no_mask.deinit();

    const yes_closed = switch (r.op) {
        .less, .greater, .not_equal => false,
        .less_equal, .greater_equal, .equal => true,
    };
    const no_closed = !yes_closed;

    if (no_mask.segments.len != 0) {
        const clipped = try region_ops.combine(allocator, item.clip, no_mask, .intersect, region_opts);
        try pushChild(allocator, work, item, clipped, no_edge, test_id, false, item.closed_boundary and no_closed, min_area);
    }
    if (yes_mask.segments.len != 0) {
        const clipped = try region_ops.combine(allocator, item.clip, yes_mask, .intersect, region_opts);
        try pushChild(allocator, work, item, clipped, yes_edge, test_id, true, item.closed_boundary and yes_closed, min_area);
    }
}

fn pushChild(
    allocator: Allocator,
    work: *std.ArrayList(WorkItem),
    parent: *const WorkItem,
    clipped_in: Path,
    edge: blocks.Transfer,
    test_id: logic.Id,
    truth: bool,
    closed_boundary: bool,
    min_area: f64,
) !void {
    var clipped = clipped_in;
    errdefer clipped.deinit();
    if (clipped.segments.len == 0 or clipped.signedArea() <= min_area) {
        clipped.deinit();
        return;
    }
    const bbox = clipped.bounds() orelse {
        clipped.deinit();
        return;
    };
    const next_guards = parent.guards.with(test_id, truth) orelse {
        clipped.deinit();
        return;
    };
    const facts = try allocator.dupe(?bool, parent.facts);
    errdefer allocator.free(facts);
    facts[test_id] = truth;
    try work.append(allocator, .{
        .clip = clipped,
        .bbox = bbox,
        .edge = edge,
        .facts = facts,
        .guards = next_guards,
        .closed_boundary = closed_boundary,
    });
}
