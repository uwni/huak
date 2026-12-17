//! Certify a tensor patch by testing the composed polynomial, including
//! interior Bernstein controls. Four samples alone cannot certify a field.
const std = @import("std");
const proof = @import("linearity.zig");
const P = proof.Polynomial;
const Q = @import("Rational.zig");
const Allocator = std.mem.Allocator;
const mesh = @import("../color_patches.zig");
const Rgba = @import("../enclosure.zig").Rgba;
const Expr = @import("../transparency.zig").Expr;
const Channel = proof.Channel;

fn corners(a: Allocator, c: [4]f64) !P {
    const p = try P.init(a, 2, 2);
    p.c[0] = try Q.from(a, c[0]);
    p.c[1] = try (try Q.from(a, c[3])).sub(p.c[0]);
    p.c[2] = try (try Q.from(a, c[1])).sub(p.c[0]);
    p.c[3] = try (try (try Q.from(a, c[2])).sub(try Q.from(a, c[1]))).sub(p.c[1]);
    return p;
}

// kth power coefficient of a cubic is binomial(3,k) times the
// kth forward difference at the first control. Apply along both axes.
fn cubic(line: [4]Q) ![4]Q {
    var d = line;
    var out: [4]Q = undefined;
    const three = try Q.from(line[0].arena(), 3);
    for (0..4) |k| {
        out[k] = if (k == 1 or k == 2) try d[0].mul(three) else d[0];
        for (0..3 - k) |i| d[i] = try d[i + 1].sub(d[i]);
    }
    return out;
}

fn field(a: Allocator, controls: [16]f64) !P {
    const p = try P.init(a, 4, 4);
    var tmp: [4][4]Q = undefined;
    for (0..4) |i| {
        var row: [4]Q = undefined;
        for (&row, 0..) |*q, j| q.* = try Q.from(a, controls[4 * i + j]);
        for (try cubic(row), 0..) |v, j| tmp[j][i] = v;
    }
    for (tmp, 0..) |row, j| @memcpy(p.c[4 * j ..][0..4], &try cubic(row));
    return p;
}

fn leaf(a: Allocator, paint: mesh.Coloring, k: usize, out: *Rgba(Channel)) !bool {
    switch (paint) {
        .corners => |values| {
            inline for (.{ "r", "g", "b", "a" }) |name| {
                var c: [4]f64 = undefined;
                for (values[k], &c) |v, *q| q.* = @field(v, name);
                @field(out.*, name).poly = if (c[0] == c[1] and c[0] == c[2] and c[0] == c[3]) try P.constant(a, c[0]) else try corners(a, c);
            }
        },
        .field => |src| {
            const controls = src.values[k];
            const scale = src.stops.scale();
            const low = std.mem.min(f64, &controls);
            const high = std.mem.max(f64, &controls);
            const i, const j = scale.spanAfter(low);
            const t = try field(a, controls);
            if (high > scale.position(j) and (i != j or low < scale.position(0))) {
                if (low < scale.position(0) or high > scale.position(scale.colors.len - 1)) return false;
                return proof.onRange(t, scale, .{ .low = try Q.from(a, low), .high = try Q.from(a, high) }, out);
            }
            const lo = try Q.from(a, scale.position(i));
            const hi = try Q.from(a, scale.position(j));
            try proof.interpolate(t, lo, hi, scale.colors[i], scale.colors[j], out);
        },
    }
    return true;
}

// A cubic is affine exactly when its first differences agree. Check
// both the rounded difference and its residual, including subnormals.
fn linear(c: *const [16]f64, start: usize, step: usize) bool {
    const sum = @import("../geometry.zig").twoSum;
    const first = sum(c[start + step], -c[start]);
    if (!std.math.isFinite(first.hi) or !std.math.isFinite(first.lo)) return false;
    for (1..3) |i| {
        const k = start + i * step;
        if (!std.meta.eql(first, sum(c[k + step], -c[k]))) return false;
    }
    return true;
}

// Constant alpha makes source-over a linear combination of its inputs,
// including through groups. This certificate needs no polynomial storage.
fn closed(paint: mesh.Coloring, k: usize) bool {
    switch (paint) {
        .corners => |colors| {
            for (colors[k][1..]) |c| if (c.a != colors[k][0].a) return false;
        },
        .field => |src| {
            const net = &src.values[k];
            const scale = src.stops.scale();
            const low = std.mem.min(f64, net);
            const high = std.mem.max(f64, net);
            if (low == high) return true;
            const i, const j = scale.spanAfter(low);
            if (i == j) return high <= scale.position(0) or low >= scale.position(scale.colors.len - 1);
            if (high > scale.position(j) or scale.colors[i].a != scale.colors[j].a) return false;
            for (0..4) |d| if (!linear(net, 4 * d, 1) or !linear(net, d, 4)) return false;
        },
    }
    return true;
}

fn unchanged(paints: []const mesh.Coloring, k: usize) bool {
    for (paints) |paint| {
        const same = switch (paint) {
            .field => |src| std.meta.eql(src.values[k], src.values[k - 1]),
            .corners => |colors| std.meta.eql(colors[k], colors[k - 1]),
        };
        if (!same) return false;
    }
    return true;
}

pub fn exact(scratch: *std.heap.ArenaAllocator, self: anytype, value: *const Expr, ids: []const u32, paints: []const mesh.Coloring, count: usize) !bool {
    if (ids.len == 1 and paints[0] == .corners) return true;
    const a = scratch.allocator();
    for (0..count) |k| {
        // Expression and stop tables are invariant within this call.
        // The prior patch was certified, independent of its geometry.
        if (k > 0 and unchanged(paints, k)) continue;
        for (paints) |paint| {
            if (!closed(paint, k)) break;
        } else continue;
        defer _ = scratch.reset(.retain_capacity);
        const leaves = try a.alloc(Rgba(Channel), ids.len);
        for (paints, leaves) |paint, *out| if (!try leaf(a, paint, k, out)) return false;
        if (!(try proof.compose(self, value, ids, leaves)).fits(.bilinear)) return false;
    }
    return true;
}
