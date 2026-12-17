//! Bivariate power basis. Each coefficient is an exact rational and
//! all allocations belong to the current proof's scratch arena.
const std = @import("std");
const Q = @import("Rational.zig");
const Allocator = std.mem.Allocator;

pub const Polynomial = struct {
    nx: usize,
    ny: usize,
    c: []Q,

    pub fn arena(p: Polynomial) Allocator {
        return p.c[0].arena();
    }

    pub fn init(a: Allocator, nx: usize, ny: usize) !Polynomial {
        // Bound proof work by the number of coefficients, not layers.
        if (nx > @import("../outline.zig").max_items / ny) return error.GeometryWorkLimit;
        const c = try a.alloc(Q, nx * ny);
        @memset(c, try Q.from(a, 0));
        return .{ .nx = nx, .ny = ny, .c = c };
    }

    pub fn scalar(q: Q) !Polynomial {
        const c = try q.arena().alloc(Q, 1);
        c[0] = q;
        return .{ .nx = 1, .ny = 1, .c = c };
    }

    pub fn constant(a: Allocator, value: f64) !Polynomial {
        return scalar(try Q.from(a, value));
    }

    pub fn get(p: Polynomial, x: usize, y: usize) Q {
        return p.c[y * p.nx + x];
    }

    pub fn atMost(p: Polynomial, max_x: usize, max_y: usize, total: usize) bool {
        for (p.c, 0..) |v, i| {
            const x = i % p.nx;
            const y = i / p.nx;
            if ((x > max_x or y > max_y or x + y > total) and !v.zero()) return false;
        }
        return true;
    }

    // Operators consume immutable operands in one proof arena. Reuse
    // identities and discard zero high rows after cancellations.
    fn compact(p: Polynomial) Polynomial {
        var nx: usize = 1;
        var ny: usize = 1;
        for (p.c, 0..) |q, i| {
            if (q.zero()) continue;
            nx = @max(nx, i % p.nx + 1);
            ny = @max(ny, i / p.nx + 1);
        }
        if (nx != p.nx) for (1..ny) |j| {
            std.mem.copyForwards(Q, p.c[j * nx ..][0..nx], p.c[j * p.nx ..][0..nx]);
        };
        return .{ .nx = nx, .ny = ny, .c = p.c[0 .. nx * ny] };
    }

    pub fn add(x: Polynomial, y: Polynomial) !Polynomial {
        if (x.c.len == 1 and x.c[0].zero()) return y;
        if (y.c.len == 1 and y.c[0].zero()) return x;
        const p = try init(x.arena(), @max(x.nx, y.nx), @max(x.ny, y.ny));
        for ([_]Polynomial{ x, y }) |v| for (v.c, 0..) |q, i| {
            const dst = &p.c[i / v.nx * p.nx + i % v.nx];
            dst.* = try dst.add(q);
        };
        return p.compact();
    }

    pub fn mul(x: Polynomial, y: Polynomial) !Polynomial {
        if (x.c.len == 1) {
            if (x.c[0].zero()) return x;
            if (x.c[0].one()) return y;
        }
        if (y.c.len == 1) {
            if (y.c[0].zero()) return y;
            if (y.c[0].one()) return x;
        }
        const p = try init(x.arena(), x.nx + y.nx - 1, x.ny + y.ny - 1);
        for (x.c, 0..) |a, i| {
            if (a.zero()) continue;
            for (y.c, 0..) |b, j| {
                if (b.zero()) continue;
                const dst = &p.c[(i / x.nx + j / y.nx) * p.nx + i % x.nx + j % y.nx];
                dst.* = try dst.add(try a.mul(b));
            }
        }
        return p.compact();
    }

    /// Color channel on a single source span, expressed in t's coordinates.
    pub fn interpolate(t: Polynomial, lo: Q, hi: Q, a: f64, b: f64) !Polynomial {
        const start = try Q.from(t.arena(), a);
        if (a == b) return scalar(start);
        const slope = try (try (try Q.from(t.arena(), b)).sub(start)).div(try hi.sub(lo));
        const intercept = try start.sub(try slope.mul(lo));
        const p = try init(t.arena(), t.nx, t.ny);
        for (t.c, p.c) |q, *out| out.* = try q.mul(slope);
        p.c[0] = try p.c[0].add(intercept);
        return p.compact();
    }
};
