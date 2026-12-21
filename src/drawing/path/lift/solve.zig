//! Convex height optimization on a single connected set of contours.
//! Pair i owns two consecutive slots. All active equalities therefore
//! have disjoint support and contraction needs no matrix factorization.
const std = @import("std");
const algebra = @import("../../algebra.zig");
const Forest = @import("../../Forest.zig");
const Allocator = std.mem.Allocator;

pub const Edge = struct { from: u32, to: u32, weight: f64 };
pub const Member = struct { pair: u32, contour: [2]u32 = undefined };
pub const Stats = struct { components: usize = 0, upgrades: usize = 0, passes: usize = 0, iterations: usize = 0, work: usize = 0 };
const Constraint = struct {
    first_over: bool,
    active: bool = true,
    fn upper(self: Constraint, i: usize) usize {
        return 2 * i + @as(usize, @intFromBool(!self.first_over));
    }
};
const tolerance = 0x1p-42;
const Check = error{ GeometryWorkLimit, ResolutionLimit };

pub const Workspace = struct {
    rows: []Constraint,
    scratch: Allocator,
    storage: []f64,
    extended: std.ArrayList(f128) = .empty,
    trees: []Tree,
    parents: []i32,
    remaining: usize,
    stats: Stats = .{},

    /// The caller owns the scratch arena. Size the normal path once
    /// and grow wide storage only for components that actually need it.
    pub fn init(a: Allocator, pairs: usize, tracks: usize, limit: usize) !Workspace {
        return .{ .rows = try a.alloc(Constraint, pairs), .scratch = a, .storage = try a.alloc(f64, 12 * pairs), .trees = try a.alloc(Tree, tracks), .parents = try a.alloc(i32, tracks), .remaining = limit };
    }

    pub fn solve(self: *Workspace, members: []const Member, edges: []const Edge, tracks: usize, first_over: []const bool, output: []f64) !void {
        self.stats.components += 1;
        // Weights are normalized by the largest conductance. Compare
        // equilibrium residuals to the *weakest* conductance: a unit
        // error on a long arc may otherwise disappear beside a short arc.
        var weakest: f64 = 1;
        for (edges) |e| weakest = @min(weakest, e.weight);
        const data: Component = .{ .members = members, .edges = edges, .tracks = tracks, .first_over = first_over, .output = output, .weakest = weakest };
        if (@as(f128, weakest) * tolerance >= std.math.floatEps(f64)) {
            if (System(f64).run(self, data, self.storage)) |_| return else |err| switch (err) {
                error.ResolutionLimit => {},
                else => return err,
            }
        }
        if (@as(f128, weakest) * tolerance < std.math.floatEps(f128)) return error.ResolutionLimit;
        self.stats.upgrades += 1;
        try self.extended.resize(self.scratch, 12 * members.len);
        try System(f128).run(self, data, self.extended.items);
    }
};

const Component = struct {
    members: []const Member,
    edges: []const Edge,
    tracks: usize,
    first_over: []const bool,
    output: []f64,
    weakest: f64,
};

fn System(comptime Real: type) type {
    return struct {
        const Self = @This();
        rows: []Constraint,
        edges: []const Edge,
        z: []Real,
        vectors: []Real,
        residual_limit: Real,
        members: []const Member,
        work: *Workspace,

        fn run(work: *Workspace, data: Component, storage: []Real) Check!void {
            const n = data.members.len;
            const self: Self = .{ .rows = work.rows[0..n], .edges = data.edges, .z = storage[0 .. 2 * n], .vectors = storage[2 * n .. 12 * n], .members = data.members, .work = work, .residual_limit = tolerance * @as(Real, data.weakest) };
            for (data.members, 0..) |m, i| {
                const above = data.first_over[m.pair];
                self.rows[i] = .{ .first_over = above };
                self.z[2 * i] = if (above) 0.5 else -0.5;
                self.z[2 * i + 1] = -self.z[2 * i];
            }
            try self.minimumEnergy();
            try self.center(data.tracks);
            try self.checkGaps();
            for (data.members, 0..) |m, i| {
                const first: f64 = @floatCast(self.z[2 * i]);
                const second: f64 = @floatCast(self.z[2 * i + 1]);
                if (!std.math.isFinite(first) or !std.math.isFinite(second) or @abs(first - second) < 1 - 16 * tolerance) return error.ResolutionLimit;
                data.output[2 * m.pair] = first;
                data.output[2 * m.pair + 1] = second;
            }
        }
        fn charge(self: Self) Check!void {
            const cost = self.z.len + self.edges.len;
            if (!algebra.takeWork(&self.work.remaining, cost)) return error.GeometryWorkLimit;
            self.work.stats.work += cost;
        }

        fn group(self: Self, i: usize) usize {
            return if (self.rows[i / 2].active) i & ~@as(usize, 1) else i;
        }

        // Solve for a displacement in the tangent space of the current
        // equalities. Apply the contracted graph Laplacian as an edge scan.
        // A translation is a null vector. Only differences enter the right
        // hand side, so no artificial anchoring or diagonal penalty is needed.
        fn displacement(self: Self) Check![]Real {
            const n = self.z.len;
            const v = self.vectors;
            const step = v[0..n];
            const diag = v[n .. 2 * n];
            const r = v[2 * n .. 3 * n];
            const p = v[3 * n .. 4 * n];
            const hp = v[4 * n .. 5 * n];
            @memset(v[0 .. 4 * n], 0);
            for (self.edges) |edge| {
                const i = self.group(edge.from);
                const j = self.group(edge.to);
                if (i == j) continue;
                const flux = edge.weight * (self.z[edge.to] - self.z[edge.from]);
                r[i] += flux;
                r[j] -= flux;
                diag[i] += edge.weight;
                diag[j] += edge.weight;
            }
            var last: Real = 0;
            var iterations: usize = 0;
            while (true) {
                try self.charge();
                var norm: Real = 0;
                var max: Real = 0;
                for (r, diag, hp) |res, d, *q| {
                    q.* = if (d == 0) 0 else res / d;
                    if (!std.math.isFinite(q.*)) return error.ResolutionLimit;
                    norm += q.* * res;
                    max = @max(max, @abs(res));
                }
                if (max <= self.residual_limit) break;
                // Exact conjugate gradients need at most the dimension.
                // Two additional sweeps allow lost conjugacy before retrying
                // at higher precision instead of spinning on a null direction.
                if (iterations >= 3 * n) return error.ResolutionLimit;
                iterations += 1;
                if (!(norm > 0 and std.math.isFinite(norm))) return error.ResolutionLimit;
                const beta = if (last == 0) 0 else norm / last;
                last = norm;
                for (p, hp) |*dir, q| dir.* = @mulAdd(Real, beta, dir.*, q);
                @memset(hp, 0);
                var energy: Real = 0;
                for (self.edges) |edge| {
                    const i = self.group(edge.from);
                    const j = self.group(edge.to);
                    if (i == j) continue;
                    const delta = p[i] - p[j];
                    const flux = edge.weight * delta;
                    hp[i] += flux;
                    hp[j] -= flux;
                    energy += flux * delta;
                }
                if (!(energy > 0 and std.math.isFinite(energy))) return error.ResolutionLimit;
                const alpha = norm / energy;
                for (step, r, p, hp) |*d, *res, dir, q| {
                    d.* = @mulAdd(Real, alpha, dir, d.*);
                    res.* = @mulAdd(Real, -alpha, q, res.*);
                }
                self.work.stats.iterations += 1;
            }
            for (self.rows, 0..) |row, i| if (row.active) {
                step[2 * i + 1] = step[2 * i];
            };
            return step;
        }

        /// Take the largest feasible fraction of a proposed displacement.
        /// The first blocking inequality joins the active set.
        fn advance(self: Self, step: []const Real) Check!?usize {
            var fraction: Real = 1;
            var blocked: ?usize = null;
            for (self.rows, 0..) |row, i| {
                if (row.active) continue;
                const a = row.upper(i);
                const b = a ^ 1;
                const closing = step[b] - step[a];
                const room = self.z[a] - self.z[b] - 1;
                if (closing > 0 and closing * fraction > room + tolerance) {
                    fraction = @max(0, room) / closing;
                    blocked = i;
                }
            }
            for (self.z, step) |*z, d| {
                z.* = @mulAdd(Real, fraction, d, z.*);
                if (!std.math.isFinite(z.*)) return error.ResolutionLimit;
            }
            return blocked;
        }

        fn checkGaps(self: Self) Check!void {
            for (self.rows, 0..) |row, i| {
                const a = row.upper(i);
                const gap = self.z[a] - self.z[a ^ 1];
                if (!std.math.isFinite(gap) or gap < 1 - 16 * tolerance) return error.ResolutionLimit;
            }
        }

        fn minimumEnergy(self: Self) Check!void {
            const n = self.z.len;
            while (true) {
                try self.charge();
                self.work.stats.passes += 1;
                const step = try self.displacement();
                if (try self.advance(step)) |i| {
                    self.rows[i].active = true;
                    continue;
                }
                // Recompute stationarity on the original graph, independently
                // of the recurrence. Negative contact force frees a constraint.
                const gradient = self.vectors[0..n];
                @memset(gradient, 0);
                for (self.edges) |e| {
                    const flux = e.weight * (self.z[e.from] - self.z[e.to]);
                    gradient[e.from] += flux;
                    gradient[e.to] -= flux;
                }
                var released = false;
                for (self.rows, 0..) |row, i| {
                    const a = row.upper(i);
                    const b = a ^ 1;
                    const limit = 16 * self.residual_limit;
                    if (row.active) {
                        if (@abs(self.z[a] - self.z[b] - 1) > 16 * tolerance or @abs(gradient[a] + gradient[b]) > limit) return error.ResolutionLimit;
                        const force = (gradient[a] - gradient[b]) * 0.5;
                        // Each contact owns its two slots. Freeing all negative
                        // multipliers retains the individual descent directions
                        // and avoids a fresh Laplacian solve per slack contact.
                        // A coupled step may close a gap again, so always clip
                        // against every inactive constraint in advance().
                        if (force < -limit) {
                            self.rows[i].active = false;
                            released = true;
                        }
                    } else if (@abs(gradient[a]) + @abs(gradient[b]) > limit) return error.ResolutionLimit;
                }
                if (!released) break;
            }
            try self.checkGaps();
        }

        fn track(self: Self, slot: usize) u32 {
            return self.members[slot / 2].contour[slot % 2];
        }

        // Equal energy fixes all along-contour differences. Only a scalar
        // translation per contour remains. Project the origin onto those
        // difference inequalities, weighted by the number of visits. An
        // independent set of active constraints is a forest of contours.
        fn center(self: Self, count: usize) Check!void {
            const trees = self.work.trees[0..count];
            const step = self.vectors[0..self.z.len];
            const totals = self.vectors[self.z.len..][0..count];
            var initial = true;
            while (true) {
                try self.charge();
                self.work.stats.passes += 1;
                const sets = Forest.init(self.work.parents[0..count]);
                @memset(trees, .{});
                for (self.rows, 0..) |*row, i| {
                    if (!row.active) continue;
                    const a = self.track(2 * i);
                    const b = self.track(2 * i + 1);
                    if (!sets.join(a, b)) {
                        if (!initial) return error.ResolutionLimit;
                        row.active = false;
                        continue;
                    }
                    trees[a].toggle(i, 1);
                    trees[b].toggle(i, 1);
                }
                initial = false;
                @memset(totals, 0);
                for (self.z, 0..) |z, i| {
                    const root = sets.root(self.track(i));
                    totals[root] += z;
                    trees[root].visits += 1;
                }
                for (step, 0..) |*s, i| {
                    const root = sets.root(self.track(i));
                    s.* = -totals[root] / @as(Real, @floatFromInt(trees[root].visits));
                }
                if (try self.advance(step)) |i| {
                    self.rows[i].active = true;
                    continue;
                }
                @memset(totals, 0);
                for (self.z, 0..) |z, i| totals[self.track(i)] += z;
                // Peel leaves. The signed sum in a subtree is the multiplier
                // of its only remaining incident edge. XOR retrieves that edge
                // without an adjacency allocation or recursive walk.
                var release: ?usize = null;
                var worst: Real = -16 * tolerance;
                for (0..count) |start| {
                    var leaf: usize = start;
                    while (trees[leaf].degree == 1) {
                        const i = trees[leaf].index;
                        const a = self.rows[i].upper(i);
                        const upper = self.track(a);
                        const other = if (upper == leaf) self.track(a ^ 1) else upper;
                        const force = if (upper == leaf) totals[leaf] else -totals[leaf];
                        if (force < worst) {
                            worst = force;
                            release = i;
                        }
                        totals[other] += totals[leaf];
                        trees[leaf].toggle(i, -1);
                        trees[other].toggle(i, -1);
                        leaf = other;
                    }
                }
                if (release) |i| self.rows[i].active = false else break;
            }
        }
    };
}
const Tree = struct {
    visits: u32 = 0,
    index: u32 = 0,
    degree: u32 = 0,
    fn toggle(self: *Tree, i: usize, comptime change: comptime_int) void {
        self.index ^= @intCast(i);
        if (change > 0) self.degree += 1 else self.degree -= 1;
    }
};
