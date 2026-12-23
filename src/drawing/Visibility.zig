//! Vector visibility on a finite-width ribbon. Native certification
//! borrows the ribbon and lift for a single solve. The preview compiles
//! their geometry and depths into independent reusable facets.
const std = @import("std");
const takeWork = @import("algebra.zig").takeWork;
const g = @import("geometry.zig");
const Path = @import("path/Path.zig");
const Lift = @import("path/Lift.zig");
const Ribbon = @import("pen/Ribbon.zig");
const mesh = @import("visibility/mesh.zig");
const Facet = @import("visibility/Facet.zig");
const Allocator = std.mem.Allocator;
const Visibility = @This();

pub const Options = struct {
    /// A parallel caller supplies a thread-safe allocator.
    workers: @import("workers") = .serial,
    tolerance: f64 = g.curve_tolerance,
    /// When the original ink will be painted, only the part removed
    /// from it needs a boundary. Return its complement as the clip.
    output: enum { regions, stroke_clips } = .regions,
    depth_tolerance: f64 = 0.001,
    max_depth: usize = 30,
    max_facets: usize = 262144,
    /// Independent of preview tessellation and the output vertex limit.
    max_branches: usize = 262144,
    max_work: usize = 16 * 1024 * 1024,
    max_vertices: usize = 1048576,
};

pub const Stats = struct {
    intervals: usize = 0,
    facets: usize = 0,
    candidates: usize = 0,
    comparisons: usize = 0,
    cuts: usize = 0,
    fragments: usize = 0,
    /// Fresh regular sheets and contractions of a joint slab.
    initial_charts: usize = 0,
    joint_steps: usize = 0,
    /// Bracketed exits, including those from cells later subdivided.
    section_exits: usize = 0,
    lateral_exits: usize = 0,
    seam_exits: usize = 0,
    fold_exits: usize = 0,
    joint_fold_exits: usize = 0,
    depth_exits: usize = 0,
    joint_exits: usize = 0,
    /// Partitions of a stalled parameter slab.
    slab_splits: usize = 0,
    /// Accepted native seam roots read from an adjacent cell.
    reused_exits: usize = 0,
    /// Geometric vertices shared by all participating boundary walks.
    joins: usize = 0,
    native_joins: usize = 0,
    peak_frontier: usize = 0,
    /// Bounds or differentials obtained with one anchored normal row.
    row_queries: usize = 0,
    /// A child restricted its parent's certified normal equation once.
    transported: usize = 0,
    /// Visible support intervals refined after sector labels are known.
    native_arcs: usize = 0,
    arc_splits: usize = 0,
};

/// Each grant authorizes an auxiliary band against the indicated ink.
/// Optional patch IDs further restrict the two material preimages.
/// Null grants share clearance across the entire group. An empty list
/// gives no band permission to cut ink.
pub const Grant = struct {
    from: usize,
    to: usize,
    from_patch: ?usize = null,
    to_patch: ?usize = null,
};

pub const Source = struct {
    path: u32,
    patch: u32,
    band: Ribbon.Band,

    /// Stable painter order. Ink wins a tie against a halo.
    pub fn winsTie(self: Source, other: Source) bool {
        if (self.band != .ink or other.band != .ink) return self.band == .ink;
        return self.path > other.path or (self.path == other.path and self.patch > other.patch);
    }
};

pub const Policy = struct {
    grants: ?[]const Grant = null,
    mode: enum { front, layers } = .front,

    pub fn allows(self: Policy, from: Source, to: Source, work: *usize) !bool {
        const list = self.grants orelse return true;
        for (list) |grant| {
            if (!takeWork(work, 1)) return error.GeometryWorkLimit;
            if (grant.from != from.path or grant.to != to.path) continue;
            if (grant.from_patch) |id| if (id != from.patch) continue;
            if (grant.to_patch) |id| if (id != to.patch) continue;
            return true;
        }
        return false;
    }
};

pub const Hit = struct {
    path: usize,
    patch: usize,
    depth: f64,
};

allocator: Allocator,
facets: []const Facet,
paths: usize,
patches: usize,
options: Options,
stats: Stats,

fn check(ribbon: *const Ribbon, lift: *const Lift, options: Options) !void {
    if (ribbon.layout != lift.layout) return error.InvalidParameter;
    if (!(options.tolerance > 0 and std.math.isFinite(options.tolerance) and
        options.depth_tolerance > 0 and std.math.isFinite(options.depth_tolerance))) return error.InvalidTolerance;
    if (options.max_depth > 64 or options.max_facets > std.math.maxInt(u32)) return error.GeometryWorkLimit;
}

pub fn init(a: Allocator, ribbon: *const Ribbon, lift: *const Lift, options: Options) !Visibility {
    try check(ribbon, lift, options);
    var stats: Stats = .{};
    const facets = try mesh.compile(a, ribbon, lift, options, &stats);
    return .{ .allocator = a, .facets = facets, .paths = ribbon.widths.len, .patches = ribbon.patches.len, .options = options, .stats = stats };
}

pub fn deinit(self: *Visibility) void {
    self.allocator.free(self.facets);
    self.* = undefined;
}

fn validate(paths: usize, patches: usize, policy: Policy) !void {
    if (policy.grants) |list| for (list) |grant| {
        if (grant.from >= paths or grant.to >= paths) return error.InvalidParameter;
        if (grant.from_patch) |id| if (id >= patches) return error.InvalidParameter;
        if (grant.to_patch) |id| if (id >= patches) return error.InvalidParameter;
    };
}

/// The upper envelope of surviving ink. Strict comparison gives ink
/// ownership of an equal-depth halo boundary. Retain the source even
/// when several projected sheets belong to the same input path.
pub fn front(self: *const Visibility, q: g.Point, policy: Policy) !?Hit {
    if (!q.isFinite()) return error.NonFinite;
    try validate(self.paths, self.patches, policy);
    var best: ?*const Facet = null;
    var erasing: ?*const Facet = null;
    var remaining = self.options.max_work;
    outer: for (self.facets) |*ink| {
        if (!ink.contains(q)) continue;
        // With common permissions two independent maxima suffice.
        if (ink.band != .ink) {
            if (policy.grants == null and (erasing == null or try ink.above(erasing.?, q))) erasing = ink;
            continue;
        }
        if (best) |prior| if (!try ink.above(prior, q)) continue;
        if (policy.grants != null and policy.grants.?.len != 0) for (self.facets) |*halo| {
            if (!takeWork(&remaining, 1)) return error.GeometryWorkLimit;
            if (halo.band == .ink or halo.high() <= ink.low() or !halo.contains(q)) continue;
            if (try policy.allows(halo.source(), ink.source(), &remaining) and try halo.above(ink, q)) continue :outer;
        };
        best = ink;
    }
    const hit = best orelse return null;
    if (erasing) |halo| if (try halo.above(hit, q)) return null;
    return .{ .path = hit.path, .patch = hit.patch, .depth = try hit.depth(q) };
}

pub const Result = struct {
    allocator: Allocator,
    paths: []Path,
    stats: Stats,

    pub fn deinit(self: *Result) void {
        for (self.paths) |*path| path.deinit();
        self.allocator.free(self.paths);
        self.* = undefined;
    }
};

/// One nonzero-fill region per original input path, including empty
/// paths. In layers mode independent surviving strokes may overlap.
pub fn solve(self: *const Visibility, a: Allocator, policy: Policy) !Result {
    try validate(self.paths, self.patches, policy);
    return @import("visibility/solve.zig").run(a, self, policy);
}

/// Solve the native parameter domains before tessellation. Only return
/// closed contours after all local arrangements and adjacencies agree.
/// A failed proof never falls back to approximate clipping.
pub fn certify(a: Allocator, ribbon: *const Ribbon, lift: *const Lift, options: Options, policy: Policy) !Result {
    try check(ribbon, lift, options);
    try validate(ribbon.widths.len, ribbon.patches.len, policy);
    return @import("visibility/native.zig").solve(a, ribbon, lift, options, policy);
}

test {
    _ = @import("tests/visibility.zig");
    _ = @import("visibility/native.zig");
}
