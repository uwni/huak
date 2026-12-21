//! Intersections of two regular material graphs, including a graph
//! against a cell edge. Eliminate the second clock s with a Bézout
//! matrix, retaining its subresultants for window and branch tests.
//! For round offsets use the distance and perpendicularity equations
//! of Alcázar et al. (https://arxiv.org/abs/1509.01036).
const std = @import("std");
const algebra = @import("../../algebra.zig");
const g = @import("../../geometry.zig");
const Cell = @import("Cell.zig");
const Exit = @import("Boundary.zig").Exit;
const Chart = @import("Chart.zig");
const pb = @import("pullback.zig");
const Z = pb.Z;
const Q = algebra.Rational;
const Root = algebra.RootValue;
const Family = algebra.bezout.Family(Z);
const Allocator = std.mem.Allocator;

fn at(h: []const Z, x: Q, t: *Root) !std.math.Order {
    const k = try pb.scalar(x);
    var j = h.len - 1;
    var y = h[j];
    while (j > 0) {
        j -= 1;
        y = try (try y.mul(k)).add(h[j]);
    }
    return y.signAt(t);
}

fn scale(v: pb.Vec, k: Z) !pb.Vec {
    return .{ .x = try v.x.mul(k), .y = try v.y.mul(k) };
}

const System = struct {
    family: Family,
    side: []const Z,
};

fn copyRow(a: Allocator, row: []const Z) ![]const Z {
    const result = try a.alloc(Z, row.len);
    for (row, result) |x, *y| y.* = try x.copy(a);
    return result;
}

fn equations(cell: *Cell, p: pb.Rail, q: pb.Source, check_side: bool) !?System {
    const a = p.w.arena();
    const c = try pb.coefficients(a, q.curve, q.chord, q.limit);
    var n: usize = c.len - 1;
    while (n > 0 and c[n].x.zero() and c[n].y.zero()) n -= 1;
    if (n == 0) return null;
    const zero = try pb.scalar(try Q.fromInt(a, 0));
    const one = try pb.scalar(try Q.fromInt(a, 1));
    var d: [4]pb.Vec = undefined;
    for (d[0 .. n + 1], c[0 .. n + 1], 0..) |*v, z, j| {
        const b = pb.Vec{ .x = try pb.scalar(z.x), .y = try pb.scalar(z.y) };
        v.* = try (if (j == 0) p.c else pb.Vec{ .x = zero, .y = zero }).sub(b);
    }
    const translated = q.chord != null or q.limit == 0;
    const degree = if (translated) n else n * 2;
    const f = try a.alloc(Z, degree + 1);
    const h = try a.alloc(Z, degree + 1);
    if (translated) {
        // A polynomial offset has two coordinate equations. Use a
        // coordinate whose leading coefficient cannot vanish first.
        const y = c[n].x.zero();
        for (f, h, d[0..f.len], 0..) |*u, *v, delta, j| {
            var w = try scale(delta, p.w);
            if (j == 0) w = try w.add(p.n);
            u.* = if (y) w.y else w.x;
            v.* = if (y) w.x else w.y;
        }
    } else {
        // F = Wp (|Cp-Cq|² + rp² - rq²) + 2(Cp-Cq)·Np.
        // F_s is -2 Wp (P-Cq)·Cq'. Wp is strictly positive.
        @memset(f, zero);
        f[0] = try p.offset2.sub(try pb.scalar(try (try Q.from(a, q.limit)).square()));
        for (0..n + 1) |i| for (0..i + 1) |j| {
            const dot = try d[i].dot(d[j]);
            f[i + j] = try f[i + j].add(if (i == j) dot else try dot.add(dot));
        };
        for (f, 0..) |*v, j| {
            v.* = try v.mul(p.w);
            if (j <= n) {
                const k = try d[j].dot(p.n);
                v.* = try v.add(try k.add(k));
            }
            if (j > 0) h[j - 1] = try v.mul(try pb.scalar(try Q.fromInt(a, @intCast(j))));
        }
        h[degree] = zero;
    }
    // The distance equation contains both normal offsets. At a
    // regular foot the signed area Cq' × (P-Cq) selects the sheet.
    const side = try a.alloc(Z, if (check_side) 2 * n else 0);
    if (check_side) {
        @memset(side, zero);
        for (1..n + 1) |i| {
            const tangent = try scale(d[i], try pb.scalar(try Q.fromInt(a, @intCast(i))));
            for (0..n + 1) |j| {
                var value = try (try d[j].cross(tangent)).mul(p.w);
                if (j == 0) value = try value.add(try p.n.cross(tangent));
                side[i + j - 1] = try side[i + j - 1].add(value);
            }
        }
    }
    return .{ .family = try Family.init(a, cell.a, f, h, one, &cell.ctx.remaining), .side = side };
}

/// For every fixed point of the cell the chart's normal row has
/// a strictly signed derivative. Every common root in its window
/// is thus simple and unique, even at a multiple projected root.
/// A common factor can contain further roots outside this window.
fn active(system: System, t: *Root, q: pb.Source) !bool {
    const a = t.isolation.arena;
    const gcd = try system.family.common(a, t);
    var low = try Q.from(a, q.window.low);
    var high = try Q.from(a, q.window.high);
    const left = try at(gcd, low, t);
    if (left == .eq) high = low else {
        const right = try at(gcd, high, t);
        if (left == right) return false;
        if (right == .eq) low = high;
    }
    if (system.side.len == 0) return true;
    // The limit and both speeds are nonzero, so the exact side
    // cannot vanish. Nested windows converge to the unique common
    // parameter, even when it is a repeated root of the distance.
    // Preserve just the two parameter brackets between successive
    // cuts. Coefficient arithmetic may borrow either input's limbs.
    const gpa = t.isolation.gpa;
    var buffers: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) };
    defer for (&buffers) |*buffer| buffer.deinit();
    var i: u1 = 0;
    var r = t.*;
    while (true) : (i ^= 1) {
        if (!algebra.takeWork(t.isolation.remaining, system.side.len + gcd.len)) return error.WorkLimit;
        const mid = try algebra.sturm.Local.midpoint(&buffers[i], &low, &high);
        const tmp = buffers[i].allocator();
        r.isolation.arena = tmp;
        r.bracket = .{ .low = try r.bracket.low.copy(tmp), .high = try r.bracket.high.copy(tmp) };
        const sign = try algebra.power.enclose(Z, try copyRow(tmp, system.side), try pb.scalar(low), try pb.scalar(high), &r);
        if (try sign.low.signAt(&r) == .gt) return q.limit > 0;
        if (try sign.high.signAt(&r) == .lt) return q.limit < 0;
        std.debug.assert(!low.equal(high));
        const cut = try at(try copyRow(tmp, gcd), mid, &r);
        if (cut == .eq) {
            low = mid;
            high = mid;
        } else if (cut == left) low = mid else high = mid;
    }
}

pub const Restriction = union(enum) {
    interior: g.BBox,
    edge: struct { exit: Exit, box: g.BBox },

    fn domain(r: Restriction) Chart.Vec {
        return switch (r) {
            .interior => |box| Chart.box(box),
            .edge => |e| e.exit.position(e.box),
        };
    }

    fn admits(r: Restriction, p: pb.Rail, t: *Root) !bool {
        switch (r) {
            .interior => |box| {
                for (0..2) |i| {
                    if (try p.compare(t, i, box.low(i)) != .gt or try p.compare(t, i, box.high(i)) != .lt) return false;
                }
                return true;
            },
            .edge => |e| return p.onExit(t, e.exit),
        }
    }
};

pub const Support = union(enum) {
    equation: @import("carrier.zig").Equation,
    rail: pb.Source,
};

/// P and Q are single graphs on this cell, including their original
/// parameter windows. Reject the opposite normal offset before using
/// any unsigned distance root as evidence. The chart may already
/// certify the side for every point of the domain.
pub fn restrict(cell: *Cell, p: pb.Rail, other: Support, domain: Restriction) !?pb.Hit {
    var system: ?System = null;
    const expression = switch (other) {
        .equation => |eq| try p.equation(eq),
        .rail => |q| blk: {
            var check_side = false;
            if (q.chord == null and q.limit != 0) {
                const basis = @import("../../pen/ribbon/range.zig").ruling(.{ .cubic = q.curve }, q.window);
                const u = domain.domain().sub(basis.origin).dot(basis.ray);
                if (u.finite() and !u.contains(q.limit)) return .{};
                check_side = !u.finite() or u.contains(-q.limit);
            }
            system = try equations(cell, p, q, check_side) orelse return null;
            break :blk system.?.family.resultant();
        },
    };
    var roots = try pb.Roots.init(cell, expression, p.window) orelse return null;
    var hit: pb.Hit = .{};
    while (try roots.next()) |candidate| {
        var t = candidate;
        if (!try domain.admits(p, &t)) continue;
        if (system) |b| if (!try active(b, &t, other.rail)) continue;
        if (hit.root != null) return null;
        hit.root = t;
    }
    return hit;
}
