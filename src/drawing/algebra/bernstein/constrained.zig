//! Certified bounds of a Bernstein polynomial on the subset of [0,1]^dim
//! where polynomial guards hold. Every certificate combines the original
//! polynomials with full rounding bounds; heuristics only pick candidate
//! multipliers or subboxes and never relax soundness.
const std = @import("std");
const bernstein = @import("root.zig");
const inf = std.math.inf(f64);

pub const max_guards = 8;

/// A guard g_true(x) <= 0 (or < 0 when `strict` is set) enclosed by `poly`
/// on the unit box: |g_true(x) - poly.net(x)| <= poly.uncertainty.
pub fn Guard(comptime dim: usize, comptime max_degree: usize) type {
    const P = bernstein.Polynomial(dim, max_degree);
    return struct {
        const Self = @This();
        poly: P,
        strict: bool = false,

        /// True iff the guard proves no point of the unit box is feasible.
        pub fn impossible(self: *const Self) bool {
            const lo, _ = self.poly.net.hull();
            const lower = if (self.poly.uncertainty == 0) lo else std.math.nextAfter(f64, lo - self.poly.uncertainty, -inf);
            return if (self.strict) lower >= 0 else lower > 0;
        }

        /// True iff the guard holds at every point of the unit box, so it
        /// carries no further restriction on this box.
        pub fn redundant(self: *const Self) bool {
            _, const hi = self.poly.net.hull();
            const upper = if (self.poly.uncertainty == 0) hi else std.math.nextAfter(f64, hi + self.poly.uncertainty, inf);
            return if (self.strict) upper < 0 else upper <= 0;
        }

        /// Restrict this guard to a subbox along `axis`.
        pub fn restrict(self: *const Self, comptime axis: usize, lo: f64, hi: f64) !Self {
            return .{ .poly = try self.poly.restrict(axis, lo, hi, 0), .strict = self.strict };
        }
    };
}

/// Certified scalar range on the feasible subset of the unit box.
/// `empty == true` proves that no point in the unit box satisfies all guards.
pub const Extremes = struct {
    lo: f64,
    hi: f64,
    empty: bool = false,
};

pub fn Constrained(comptime dim: usize, comptime max_degree: usize) type {
    const P = bernstein.Polynomial(dim, max_degree);
    const G = Guard(dim, max_degree);
    const Grid = P.Corners;
    _ = Grid;
    return struct {
        /// Proves emptiness if any guard is impossible, or if Projected
        /// Polyhedron contraction collapses any axis to an empty interval.
        pub fn isEmpty(guards: []const G) bool {
            for (guards) |*g| if (g.impossible()) return true;
            var box: [dim][2]f64 = @splat(.{ 0, 1 });
            return !contractBox(guards, &box);
        }

        /// Certify lower and upper bounds of `poly` on the feasible subset
        /// defined by `guards`. Always sound; returns `empty = true` only when
        /// infeasibility is proved.
        pub fn extremes(poly: *const P, guards: []const G) Extremes {
            const raw_lo, const raw_hi = poly.net.hull();
            var lo = std.math.nextAfter(f64, raw_lo - poly.uncertainty, -inf);
            var hi = std.math.nextAfter(f64, raw_hi + poly.uncertainty, inf);
            if (guards.len == 0) return .{ .lo = lo, .hi = hi };

            for (guards) |*g| if (g.impossible()) return .{ .lo = inf, .hi = -inf, .empty = true };

            var sub: [dim][2]f64 = @splat(.{ 0, 1 });
            if (!contractBox(guards, &sub)) return .{ .lo = inf, .hi = -inf, .empty = true };

            var restricted_poly: P = undefined;
            var restricted_guards: [max_guards]G = undefined;
            const active = restrictAll(poly, guards, sub, &restricted_poly, &restricted_guards);
            const target = if (active.restricted) &restricted_poly else poly;
            const active_guards = if (active.restricted) restricted_guards[0..active.len] else guards;

            for (active_guards) |*g| if (g.impossible()) return .{ .lo = inf, .hi = -inf, .empty = true };

            const t_lo, const t_hi = target.net.hull();
            lo = @max(lo, std.math.nextAfter(f64, t_lo - target.uncertainty, -inf));
            hi = @min(hi, std.math.nextAfter(f64, t_hi + target.uncertainty, inf));

            if (lagrangianUpper(target, active_guards)) |u| hi = @min(hi, u);
            if (lagrangianLower(target, active_guards)) |l| lo = @max(lo, l);
            if (lo > hi) return .{ .lo = inf, .hi = -inf, .empty = true };
            return .{ .lo = lo, .hi = hi };
        }

        /// Certified upper bound on |poly(x)| over the feasible subset defined
        /// by `guards`, refining at most once per nonlinear or guarded axis
        /// when the top-level certificate exceeds `tolerance`.
        pub fn maxAbs(poly: *const P, guards: []const G, tolerance: f64) f64 {
            const unconstrained = poly.absoluteBound();
            if (unconstrained <= tolerance or guards.len == 0) return unconstrained;
            return @min(unconstrained, refineAbs(poly, guards, 0, tolerance));
        }

        fn refineAbs(poly: *const P, guards: []const G, comptime axis: usize, tolerance: f64) f64 {
            const ext = extremes(poly, guards);
            if (ext.empty) return 0;
            const bound = @max(@abs(ext.lo), @abs(ext.hi));
            if (bound <= tolerance or axis == dim) return bound;
            if (poly.uncertainty >= tolerance) return bound;
            var left_g: [max_guards]G = undefined;
            var right_g: [max_guards]G = undefined;
            var l_len: usize = 0;
            var r_len: usize = 0;
            const parts = poly.split(axis, 0.5) catch return bound;
            for (guards) |*g| {
                const halves = g.poly.split(axis, 0.5) catch return bound;
                const lg: G = .{ .poly = halves[0], .strict = g.strict };
                const rg: G = .{ .poly = halves[1], .strict = g.strict };
                if (l_len < max_guards) {
                    left_g[l_len] = lg;
                    l_len += 1;
                }
                if (r_len < max_guards) {
                    right_g[r_len] = rg;
                    r_len += 1;
                }
            }
            const a = refineAbs(&parts[0], left_g[0..l_len], axis + 1, tolerance);
            if (a > tolerance) return @min(bound, a);
            const b = refineAbs(&parts[1], right_g[0..r_len], axis + 1, tolerance);
            return @min(bound, @max(a, b));
        }

        /// Bernstein Projected Polyhedron contraction along each axis.
        /// For g_true <= 0, let l_i = min_j g_{i,j} - uncertainty. The 1D
        /// Bernstein polynomial L(t) = sum l_i B_i^m(t) satisfies L(t) <= g_true.
        /// Its lower convex hull's zero crossings bound the feasible interval of t.
        /// Returns false iff infeasibility is strictly proved.
        pub fn contractBox(guards: []const G, box: *[dim][2]f64) bool {
            for (guards) |*g| {
                if (g.impossible()) return false;
                if (g.redundant()) continue;
                inline for (0..dim) |axis| {
                    var lo_t: f64 = 0;
                    var hi_t: f64 = 1;
                    if (!projectAxis(g, axis, &lo_t, &hi_t)) return false;
                    box[axis][0] = @max(box[axis][0], lo_t);
                    box[axis][1] = @min(box[axis][1], hi_t);
                    if (box[axis][0] > box[axis][1]) return false;
                }
            }
            return true;
        }

        fn projectAxis(g: *const G, comptime axis: usize, out_lo: *f64, out_hi: *f64) bool {
            const n = g.poly.net.degree[axis];
            if (n == 0) return !g.impossible();
            var mins: [max_degree + 1]f64 = undefined;
            const err = g.poly.uncertainty;
            if (dim == 1) {
                for (0..n + 1) |i| {
                    const m = g.poly.net.coeff[i];
                    mins[i] = if (err == 0) m else std.math.nextAfter(f64, m - err, -inf);
                }
            } else if (axis == 0) {
                for (0..n + 1) |i| {
                    const row = g.poly.net.row(i);
                    var m = row[0];
                    for (row[1..]) |v| m = @min(m, v);
                    mins[i] = if (err == 0) m else std.math.nextAfter(f64, m - err, -inf);
                }
            } else {
                for (0..n + 1) |j| {
                    var m = g.poly.net.coeff[j];
                    for (1..g.poly.net.rows()) |i| m = @min(m, g.poly.net.row(i)[j]);
                    mins[j] = if (err == 0) m else std.math.nextAfter(f64, m - err, -inf);
                }
            }

            // All lower ordinates positive => empty feasible set.
            var any_feasible = false;
            for (0..n + 1) |i| {
                if (if (g.strict) mins[i] < 0 else mins[i] <= 0) {
                    any_feasible = true;
                    break;
                }
            }
            if (!any_feasible) return false;

            const inv_n = 1.0 / @as(f64, @floatFromInt(n));
            // Lower bound on t: for every i with mins[i] <= 0 and every j < i
            // with mins[j] > 0, the chord (j/n, mins[j]) -> (i/n, mins[i]) lies
            // on or above the lower convex hull, so its zero crossing is a valid
            // lower bound for any root to the right of j/n. Specifically, the
            // leftmost zero crossing of the lower convex hull is the minimum
            // crossing over all chords joining (0, mins[0]) (or any positive left
            // prefix) to a non-positive point, minimized over i!
            var lo: f64 = 0;
            if (mins[0] > 0) {
                var best: f64 = 1;
                for (1..n + 1) |i| {
                    if (mins[i] > 0) continue;
                    const ti = @as(f64, @floatFromInt(i)) * inv_n;
                    for (0..i) |j| {
                        if (mins[j] <= 0) continue;
                        const tj = @as(f64, @floatFromInt(j)) * inv_n;
                        const denom = mins[j] - mins[i];
                        if (!(denom > 0) or !std.math.isFinite(denom)) continue;
                        const cross = tj + (ti - tj) * (mins[j] / denom);
                        best = @min(best, cross);
                    }
                }
                // Round conservatively outward so no feasible point is excluded.
                lo = @max(0, std.math.nextAfter(f64, std.math.nextAfter(f64, best, -inf), -inf));
            }

            var hi: f64 = 1;
            if (mins[n] > 0) {
                var best: f64 = 0;
                for (0..n) |i| {
                    if (mins[i] > 0) continue;
                    const ti = @as(f64, @floatFromInt(i)) * inv_n;
                    for (i + 1..n + 1) |j| {
                        if (mins[j] <= 0) continue;
                        const tj = @as(f64, @floatFromInt(j)) * inv_n;
                        const denom = mins[j] - mins[i];
                        if (!(denom > 0) or !std.math.isFinite(denom)) continue;
                        const cross = ti + (tj - ti) * (-mins[i] / denom);
                        best = @max(best, cross);
                    }
                }
                hi = @min(1, std.math.nextAfter(f64, std.math.nextAfter(f64, best, inf), inf));
            }
            if (lo > hi) return false;
            out_lo.* = lo;
            out_hi.* = hi;
            return true;
        }

        const Restricted = struct { restricted: bool, len: usize };

        fn restrictAll(poly: *const P, guards: []const G, sub: [dim][2]f64, out_poly: *P, out_guards: *[max_guards]G) Restricted {
            // Only pay for de Casteljau restriction when contraction meaningfully
            // shrinks at least one axis.
            var shrinks = false;
            inline for (sub) |span| {
                if (span[0] > 1.0 / 64.0 or span[1] < 63.0 / 64.0) shrinks = true;
            }
            if (!shrinks) return .{ .restricted = false, .len = guards.len };

            var cur: P = undefined;
            poly.copyInto(&cur);
            inline for (0..dim) |axis| {
                if (sub[axis][0] > 0 or sub[axis][1] < 1) {
                    cur = cur.restrict(axis, sub[axis][0], sub[axis][1], 0) catch return .{ .restricted = false, .len = guards.len };
                }
            }
            var count: usize = 0;
            for (guards) |*g| {
                if (count >= max_guards) break;
                var rg = g.*;
                inline for (0..dim) |axis| {
                    if (sub[axis][0] > 0 or sub[axis][1] < 1) {
                        rg = rg.restrict(axis, sub[axis][0], sub[axis][1]) catch return .{ .restricted = false, .len = guards.len };
                    }
                }
                if (!rg.redundant()) {
                    out_guards[count] = rg;
                    count += 1;
                }
            }
            out_poly.* = cur;
            return .{ .restricted = true, .len = count };
        }

        /// Certify upper bound on `poly` via f(x) <= f(x) - sum lambda_k g_k(x)
        /// with lambda_k >= 0. Uses coordinate descent (up to 2 passes) to pick
        /// candidate multipliers, then certifies every combination with full
        /// Bernstein rounding bounds.
        fn lagrangianUpper(poly: *const P, guards: []const G) ?f64 {
            var cur: P = undefined;
            poly.copyInto(&cur);
            var changed = false;
            const passes: usize = if (guards.len > 1) 2 else 1;
            for (0..passes) |_| {
                var improved = false;
                for (guards) |*g| {
                    const lambda = optimalMultiplier(&cur, &g.poly, true) orelse continue;
                    if (!(lambda > 0) or !std.math.isFinite(lambda)) continue;
                    var next: P = undefined;
                    cur.copyInto(&next);
                    const scaled = g.poly.scaled(lambda) catch continue;
                    next.combine(.subtract, &scaled) catch continue;
                    _, const old_hi = cur.net.hull();
                    _, const new_hi = next.net.hull();
                    if (new_hi + next.uncertainty < old_hi + cur.uncertainty) {
                        next.copyInto(&cur);
                        changed = true;
                        improved = true;
                    }
                }
                if (!improved) break;
            }
            if (!changed) return null;
            _, const hi = cur.net.hull();
            return std.math.nextAfter(f64, hi + cur.uncertainty, inf);
        }

        /// Certify lower bound on `poly` via f(x) >= f(x) + sum lambda_k g_k(x)
        /// with lambda_k >= 0.
        fn lagrangianLower(poly: *const P, guards: []const G) ?f64 {
            var cur: P = undefined;
            poly.copyInto(&cur);
            var changed = false;
            const passes: usize = if (guards.len > 1) 2 else 1;
            for (0..passes) |_| {
                var improved = false;
                for (guards) |*g| {
                    const lambda = optimalMultiplier(&cur, &g.poly, false) orelse continue;
                    if (!(lambda > 0) or !std.math.isFinite(lambda)) continue;
                    var next: P = undefined;
                    cur.copyInto(&next);
                    const scaled = g.poly.scaled(lambda) catch continue;
                    next.combine(.add, &scaled) catch continue;
                    const old_lo, _ = cur.net.hull();
                    const new_lo, _ = next.net.hull();
                    if (new_lo - next.uncertainty > old_lo - cur.uncertainty) {
                        next.copyInto(&cur);
                        changed = true;
                        improved = true;
                    }
                }
                if (!improved) break;
            }
            if (!changed) return null;
            const lo, _ = cur.net.hull();
            return std.math.nextAfter(f64, lo - cur.uncertainty, -inf);
        }

        /// Exact 1D convex minimax over the aligned Bernstein ordinates:
        ///   upper: min_{lambda >= 0} max_k ( f_k + lambda * (delta_g - g_k) )
        ///   lower: min_{lambda >= 0} max_k (-f_k + lambda * (delta_g - g_k) )
        /// Walks breakpoints of the upper envelope starting from lambda = 0.
        /// At most capacity (<= 49) steps; typically 1-2 steps.
        fn optimalMultiplier(f: *const P, g: *const P, comptime upper: bool) ?f64 {
            var f_aligned: P = undefined;
            var g_aligned: P = undefined;
            f.copyInto(&f_aligned);
            g.copyInto(&g_aligned);
            inline for (0..dim) |axis| {
                const deg = @max(f_aligned.net.degree[axis], g_aligned.net.degree[axis]);
                f_aligned.elevate(axis, deg) catch return null;
                g_aligned.elevate(axis, deg) catch return null;
            }

            const cap = @TypeOf(f.net).capacity;
            var intercepts: [cap]f64 = undefined;
            var slopes: [cap]f64 = undefined;
            var n: usize = 0;
            const dg = g_aligned.uncertainty;
            for (0..f_aligned.net.rows()) |i| {
                const frow = f_aligned.net.row(i);
                const grow = g_aligned.net.row(i);
                for (frow, grow) |fv, gv| {
                    intercepts[n] = if (upper) fv else -fv;
                    slopes[n] = dg - gv;
                    n += 1;
                }
            }
            if (n == 0) return null;

            var lambda: f64 = 0;
            for (0..n) |_| {
                var max_val: f64 = -inf;
                var min_slope: f64 = inf;
                var max_slope: f64 = -inf;
                var active_i: usize = 0;
                for (0..n) |k| {
                    const v = intercepts[k] + slopes[k] * lambda;
                    if (v > max_val) {
                        max_val = v;
                        min_slope = slopes[k];
                        max_slope = slopes[k];
                        active_i = k;
                    } else if (v == max_val) {
                        if (slopes[k] < min_slope) min_slope = slopes[k];
                        if (slopes[k] > max_slope) {
                            max_slope = slopes[k];
                            active_i = k;
                        }
                    }
                }
                // Subdifferential contains 0 or is strictly increasing => optimal.
                if (max_slope >= 0) return lambda;

                // All active lines have negative slope; move right to the first
                // intersection with a line of strictly larger slope.
                var next_lambda: f64 = inf;
                const ai = intercepts[active_i];
                const si = slopes[active_i];
                for (0..n) |k| {
                    if (slopes[k] <= si) continue;
                    const denom = slopes[k] - si;
                    const cross = (ai - intercepts[k]) / denom;
                    if (cross > lambda and cross < next_lambda) next_lambda = cross;
                }
                if (!std.math.isFinite(next_lambda)) return null;
                lambda = next_lambda;
            }
            return lambda;
        }
    };
}

test {
    _ = @import("../../tests/algebra/bernstein/constrained.zig");
}
