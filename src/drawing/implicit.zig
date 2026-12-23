//! Reusable 2D implicit region extractor over scalar expression relations.
//! Partitions an axis-aligned closed box into watertight CCW negative, positive,
//! and positive-measure zero regions with certified geometric error bounds.
const std = @import("std");
const expr = @import("expr.zig");
const gradient = @import("expr/gradient.zig");
const Path = @import("path/Path.zig");
const affine = @import("implicit/affine.zig");
const contour = @import("implicit/contour.zig");
const fit = @import("implicit/fit.zig");
const Allocator = std.mem.Allocator;

pub const Box = [2]expr.Bounds(2).Input;

pub const Options = struct {
    tolerance: f64 = 1e-4,
    max_depth: u5 = 12,
    max_work: usize = 1 << 19,
    allow_estimates: bool = false,
};

pub const Partition = struct {
    /// Closed CCW region where g(x, y) < 0 (empty Path if none).
    negative: Path,
    /// Closed CCW region where g(x, y) > 0 (empty Path if none).
    positive: Path,
    /// Closed CCW region where g(x, y) == 0 with positive 2D measure (e.g. constant 0 or floor plateau).
    /// Empty when zero_is_thin == true or !has_zero.
    zero: Path,
    /// True when {g = 0} has 2D measure zero (affine line, regular implicit curve, or isolated points).
    zero_is_thin: bool,
    /// True when {g = 0} intersects `box`.
    has_zero: bool,
    /// Certified geometric error bound on extracted curved boundaries (0 for trivial/affine cuts).
    max_boundary_error: f64,
    /// True when transcendental estimates or singular fallback were used.
    estimated: bool,
    /// Count of unresolved/singular cells at max_depth (always 0 when !allow_estimates).
    uncertain_cells: u32 = 0,

    pub fn deinit(self: *Partition) void {
        self.negative.deinit();
        self.positive.deinit();
        self.zero.deinit();
        self.* = undefined;
    }
};

pub fn partition(
    allocator: Allocator,
    bindings: expr.Bindings(2),
    relation_id: expr.Id,
    box: Box,
    options: Options,
    remaining: *usize,
) !Partition {
    try validateBox(box);
    if (!std.math.isFinite(options.tolerance) or options.tolerance <= 0) return error.InvalidTolerance;
    if (options.max_work == 0) return error.WorkLimit;

    const initial = @min(remaining.*, options.max_work);
    var work: usize = initial;
    defer remaining.* -= (initial - work);

    // Degenerate zero-area box cannot contain 2D regions.
    if (box[0].lo == box[0].hi or box[1].lo == box[1].hi) {
        var ge = gradient.Evaluator.init(allocator, bindings, &work);
        defer ge.deinit();
        try ge.start(box);
        const val = ge.difference(relation_id) catch |err| switch (err) {
            error.ExpressionLimit => return error.WorkLimit,
            error.InvalidDomain => return emptyPartition(allocator, false, false),
            else => return err,
        };
        const touches_zero = val.v.lo <= 0 and val.v.hi >= 0;
        return emptyPartition(allocator, touches_zero, val.estimated);
    }

    // Fast path 1: whole-box sign / constant-zero plateau via interval gradient AD.
    var ge = gradient.Evaluator.init(allocator, bindings, &work);
    defer ge.deinit();
    try ge.start(box);
    const whole = ge.difference(relation_id) catch |err| switch (err) {
        error.ExpressionLimit => return error.WorkLimit,
        error.InvalidDomain => return emptyPartition(allocator, false, false),
        else => return err,
    };

    if (whole.continuous) {
        if (whole.v.hi < 0) {
            return .{
                .negative = try affine.rectPath(allocator, box),
                .positive = Path.init(allocator),
                .zero = Path.init(allocator),
                .zero_is_thin = true,
                .has_zero = false,
                .max_boundary_error = 0,
                .estimated = whole.estimated,
            };
        }
        if (whole.v.lo > 0) {
            return .{
                .negative = Path.init(allocator),
                .positive = try affine.rectPath(allocator, box),
                .zero = Path.init(allocator),
                .zero_is_thin = true,
                .has_zero = false,
                .max_boundary_error = 0,
                .estimated = whole.estimated,
            };
        }
        if (whole.v.lo == 0 and whole.v.hi == 0) {
            return .{
                .negative = Path.init(allocator),
                .positive = Path.init(allocator),
                .zero = try affine.rectPath(allocator, box),
                .zero_is_thin = false,
                .has_zero = true,
                .max_boundary_error = 0,
                .estimated = whole.estimated,
            };
        }
    }

    // Fast path 2: exact affine cut using Bernstein model + PointValues verification.
    if (try affine.tryPartition(allocator, bindings, relation_id, box, &work)) |exact| {
        return exact;
    }

    // General path: adaptive 2:1 quadtree + certified cubic Bezier fitting.
    return contour.extract(allocator, bindings, relation_id, box, options, &work);
}

fn validateBox(box: Box) error{ NonFinite, InvalidDomain }!void {
    inline for (box) |axis| {
        if (!std.math.isFinite(axis.lo) or !std.math.isFinite(axis.hi)) return error.NonFinite;
        if (axis.lo > axis.hi) return error.InvalidDomain;
        if (!std.math.isFinite(axis.hi - axis.lo)) return error.NonFinite;
    }
}

fn emptyPartition(allocator: Allocator, has_zero: bool, estimated: bool) Partition {
    return .{
        .negative = Path.init(allocator),
        .positive = Path.init(allocator),
        .zero = Path.init(allocator),
        .zero_is_thin = true,
        .has_zero = has_zero,
        .max_boundary_error = 0,
        .estimated = estimated,
    };
}

test {
    _ = gradient;
    _ = fit;
    _ = @import("tests/implicit.zig");
}
