//! Produces a covering sequence of color roots. Branches and shared eager
//! checks live in the result arena. Solver state and endpoint caches do not.
const std = @import("std");
const partition = @import("color_partition.zig");
const graphs = @import("color_graph.zig");
const Intervals = @import("analysis.zig").Intervals;
const Colors = @import("color_expressions.zig").Colors(Intervals);
const Interpreter = Colors.Interpreter;
const Interval = Intervals.Domain;
const Color = @import("../../drawing/style.zig").Color;
const Piece = partition.Piece;
const IntervalPlan = @This();

branches: []const Branch,

/// The caller checks membership in the function domain. The collector
/// proves exact coverage including ownership of every boundary.
pub fn at(self: IntervalPlan, x: f64) *const Branch {
    const i = std.sort.partitionPoint(Branch, self.branches, x, Branch.before);
    std.debug.assert(i < self.branches.len and self.branches[i].piece.domain.contains(x));
    return &self.branches[i];
}

pub const Branch = struct {
    piece: Piece,
    root: graphs.Id,
    checks: ?*const Check,

    fn before(x: f64, branch: Branch) bool {
        const d = branch.piece.domain;
        return d.high < x or (d.high == x and !d.right_closed);
    }

    /// Endpoint and constant colors can stand in for the whole computation
    /// only if no eager observation can fail at this coordinate.
    pub fn known(branch: *const Branch, x: f64) ?*const Color {
        if (branch.checks != null) return null;
        const p = &branch.piece;
        if (x == p.domain.low or p.kind == .constant) return &p.first;
        if (x == p.domain.high) return &p.last;
        return null;
    }

    /// As with a block plan, the caller starts the pass. An interval
    /// already has a unique result root, leaving only eager observations.
    pub fn run(branch: *const Branch, pass: anytype) !graphs.Id {
        var checks = branch.checks;
        while (checks) |c| : (checks = c.previous) try c.value.check(pass);
        return branch.root;
    }
};

// A nonlinear local can fail inside a branch even if it is unused by
// the return. Share the prefix of eager computations at each fork.
const Check = struct {
    previous: ?*const Check,
    value: Colors.Observation,

    fn inspect(analysis: *partition.Analysis, graph: partition.View, domain: Interval, v: Colors.Observation) !bool {
        return switch (v) {
            .scalar => |id| (try analysis.scalars.describe(graph.program, graph.variable, .{ .ref = id }, domain)).kind == .curve,
            .ink => |id| (try analysis.describe(graph, id, domain)).kind == .curve,
        };
    }
};

pub fn collect(interpreter: *Interpreter, domain: Interval, ip: *usize) !IntervalPlan {
    const solver = interpreter.terms.analysis.solver;
    var result: Collector = .{
        .colors = &interpreter.extra,
        .analysis = .{ .scalars = .{ .allocator = solver.scratch, .remaining = Interpreter.max_work, .radicals = &solver.radicals } },
    };
    defer result.analysis.deinit();
    try interpreter.walk(domain, ip, &result);
    const branches = result.branches.items;
    if (branches.len == 0) return error.InvalidDomain;
    const first = branches[0].piece.domain;
    const last = branches[branches.len - 1].piece.domain;
    if (first.low != domain.low or last.high != domain.high or first.left_closed != domain.left_closed or last.right_closed != domain.right_closed) return error.InvalidDomain;
    return .{ .branches = branches };
}

const Collector = struct {
    colors: *Colors,
    analysis: partition.Analysis,
    branches: Branches = .empty,

    const Branches = std.ArrayList(Branch);
    pub const Facts = struct { checks: ?*const Check = null };

    pub fn count(self: *const Collector) usize {
        return self.branches.items.len;
    }

    /// A complete function must cover every pending nonempty interval.
    /// Grow at least as for the next append, or directly to that known
    /// lower bound when a single operation has many successors.
    pub fn reserve(self: *Collector, pending: usize) !void {
        const need = self.count() + pending;
        if (need <= self.branches.capacity) return;
        const next = Branches.growCapacity(self.branches.capacity + 1);
        try self.branches.ensureTotalCapacityPrecise(self.colors.output, @min(Interpreter.max_pieces, @max(next, need)));
    }

    fn graph(self: *const Collector, view: Interpreter.View) partition.View {
        return .{ .program = view.program, .variable = view.variables[0], .nodes = self.colors.graph.nodes.items };
    }

    pub fn observe(self: *Collector, facts: *Facts, view: Interpreter.View, value: Colors.Observation) !void {
        if (!try Check.inspect(&self.analysis, self.graph(view), view.domain, value)) return;
        const next = try self.colors.output.create(Check);
        next.* = .{ .previous = facts.checks, .value = value };
        facts.checks = next;
    }

    pub fn emit(self: *Collector, facts: Facts, view: Interpreter.View, root: Interpreter.Root) !void {
        if (self.count() == Interpreter.max_pieces) return error.ExpressionLimit;
        if (self.branches.getLastOrNull()) |prev| {
            const before = prev.piece.domain;
            if (before.high != view.domain.low or before.right_closed == view.domain.left_closed) return error.InvalidDomain;
        }
        var piece = try self.analysis.describe(self.graph(view), root, view.domain);
        if (facts.checks != null and piece.kind != .point) piece.kind = .curve;
        try self.branches.append(self.colors.output, .{ .piece = piece, .root = root, .checks = facts.checks });
    }
};
