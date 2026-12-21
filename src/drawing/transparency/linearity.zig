//! A degree bound above one can hide cancellations. Re-evaluate the same
//! source-over expression in the power basis on the open stop interval.
//! Every binary64 input is rational. Testing a coefficient for zero needs no tolerance.
const std = @import("std");
const enclosure = @import("../enclosure.zig");
const style = @import("../style.zig");
const transparency = @import("../transparency.zig");
const paints = @import("paints.zig");
const Allocator = std.mem.Allocator;
const Q = @import("../algebra.zig").Rational;
pub const Polynomial = @import("../algebra.zig").power.Polynomial(@import("proof_budget.zig").max_coefficients);
const Rgba = enclosure.Rgba;
const Mapping = @import("axis.zig").Mapping;

const Expr = transparency.Expr;
pub const Channels = Rgba(Channel);

/// Compose before choosing a representation. xy is valid on a tensor
/// patch, but a single axial ramp also needs collinear RGB normals.
pub const Result = struct {
    rgb: [3]Polynomial,
    alpha: Polynomial,

    pub const Space = enum { constant, axial, affine, bilinear };
    pub fn fits(self: Result, space: Space) bool {
        for (self.rgb) |p| {
            const ok = switch (space) {
                .constant => p.atMost(0, 0, 0),
                .axial => p.atMost(1, 0, 1),
                .affine => p.atMost(1, 1, 1),
                .bilinear => p.atMost(1, 1, 2),
            };
            if (!ok) return false;
        }
        return true;
    }
};

pub fn compose(self: anytype, value: *const Expr, ids: []const u32, leaves: []const Channels) !Result {
    var out: Channels = undefined;
    paints.composedInto(self, Channel, value, ids, leaves, &out);
    return .{ .rgb = .{ try out.r.poly, try out.g.poly, try out.b.poly }, .alpha = try out.a.poly };
}

pub fn interpolate(t: Polynomial, lo: Q, hi: Q, left: style.Color, right: style.Color, out: *Channels) !void {
    const a = t.arena();
    var width: ?Q = null;
    inline for (.{ "r", "g", "b", "a" }) |name| {
        const start = try Q.from(a, @field(left, name));
        const target = &@field(out.*, name).poly;
        if (@field(left, name) == @field(right, name)) {
            target.* = try Polynomial.scalar(start);
        } else {
            if (width == null) width = try hi.sub(lo);
            const end = try Q.from(a, @field(right, name));
            const slope = try (try end.sub(start)).div(width.?);
            target.* = try t.affine(slope, try start.sub(try slope.mul(lo)));
        }
    }
}

fn interval(arena: Allocator, self: anytype, value: *const Expr, ids: []const u32, scales: []const Mapping, spans: []const [2]usize) !?Result {
    const leaves = try arena.alloc(Channels, ids.len);
    const t = try Polynomial.init(arena, 2, 1);
    t.c[1] = try Q.from(arena, 1);
    for (scales, spans, leaves) |m, span, *leaf| {
        const left, const right = span;
        if (m.irrational and left != right) return null;
        try interpolate(t, try m.coordinate(arena, left), try m.coordinate(arena, right), m.scale.colors[left], m.scale.colors[right], leaf);
    }
    return try compose(self, value, ids, leaves);
}

pub fn affine(scratch: *std.heap.ArenaAllocator, self: anytype, value: *const Expr, ids: []const u32, scales: []const Mapping, spans: []const [2]usize) !bool {
    const result = try interval(scratch.allocator(), self, value, ids, scales, spans) orelse return false;
    return result.fits(.axial);
}

/// The two constant extensions and all open spans must agree, including
/// alpha. The common orientation of hard stops fixes their endpoint values.
/// Keep only four numbers between events, never rounded output colors.
pub fn uniform(scratch: *std.heap.ArenaAllocator, self: anytype, value: *const Expr, ids: []const u32, scales: []const Mapping) !bool {
    const a = scratch.allocator();
    const sweep = try @import("stops.zig").Sweep.init(a, scales);
    var event = std.heap.ArenaAllocator.init(scratch.child_allocator);
    defer event.deinit();
    var reference: ?[4]Q = null;
    while (true) {
        defer _ = event.reset(.retain_capacity);
        const more = try sweep.next(event.allocator()) != null;
        if (!more) for (scales, sweep.spans) |m, *span| {
            span.* = @splat(m.scale.colors.len - 1);
        };
        const result = try interval(event.allocator(), self, value, ids, scales, sweep.spans) orelse return false;
        if (!result.fits(.constant) or !result.alpha.atMost(0, 0, 0)) return false;
        const rgba = [4]Q{ result.rgb[0].c[0], result.rgb[1].c[0], result.rgb[2].c[0], result.alpha.c[0] };
        if (reference) |base| {
            for (base, rgba) |x, y| if (!x.equal(y)) return false;
        } else {
            var first: [4]Q = undefined;
            for (&first, rgba) |*dst, x| dst.* = try x.copy(a);
            reference = first;
        }
        if (!more) return true;
    }
}

// Carry allocation errors through the infallible channel operations used
// by the common compositor. Constants are premultiplied in this arithmetic
// too, including solids in a group with varying opacity.
pub const Channel = struct {
    poly: Polynomial.Error!Polynomial,

    pub fn solidInto(seed: *const Channel, color: style.Color, out: *Rgba(Channel)) void {
        // The seed is a leaf constructed successfully before evaluation.
        const p = seed.poly catch unreachable;
        var raw: Rgba(Channel) = undefined;
        inline for (.{ "r", "g", "b", "a" }) |field|
            @field(raw, field).poly = Polynomial.constant(p.arena(), @field(color, field));
        transparency.premultipliedInto(Channel, &raw, out);
    }

    pub fn mulInto(x: *const Channel, y: *const Channel, out: *Channel) void {
        out.poly = product(x, y);
    }
    fn product(x: *const Channel, y: *const Channel) !Polynomial {
        return Polynomial.mul(try x.poly, try y.poly);
    }

    pub fn addInto(x: *const Channel, y: *const Channel, out: *Channel) void {
        out.poly = sum(x, y);
    }
    fn sum(x: *const Channel, y: *const Channel) !Polynomial {
        return Polynomial.add(try x.poly, try y.poly);
    }

    pub fn complementInto(x: *const Channel, out: *Channel) void {
        out.poly = complement(x);
    }
    fn complement(x: *const Channel) !Polynomial {
        const p = try x.poly;
        const one = try Q.from(p.arena(), 1);
        return p.affine(one.neg(), one);
    }

    pub fn scaleInto(x: *const Channel, k: f64, out: *Channel) void {
        out.poly = scaled(x, k);
    }
    fn scaled(x: *const Channel, k: f64) !Polynomial {
        const p = try x.poly;
        return p.affine(try Q.from(p.arena(), k), try Q.from(p.arena(), 0));
    }
};

/// All intersected segments must describe the very same polynomial.
/// Repeated stops use the right limit at the start of the visible range.
pub fn onRange(t: Polynomial, scale: style.Gradient.Scale, range: @import("coordinates.zig").Range, result: *Rgba(Channel)) !bool {
    const a = t.arena();
    var set = false;
    for (1..scale.colors.len) |i| {
        const lo = try Q.from(a, scale.position(i - 1));
        const hi = try Q.from(a, scale.position(i));
        if (!try range.low.less(hi) or try range.high.less(lo)) continue;
        if (lo.equal(hi)) {
            if (!std.meta.eql(scale.colors[i - 1], scale.colors[i])) return false;
            continue;
        }
        if (!try lo.less(range.high)) continue;
        var current: Channels = undefined;
        try interpolate(t, lo, hi, scale.colors[i - 1], scale.colors[i], &current);
        if (set) {
            inline for (.{ "r", "g", "b", "a" }) |name| {
                const prev = try @field(result.*, name).poly;
                const next = try @field(current, name).poly;
                if (prev.nx != next.nx or prev.ny != next.ny) return false;
                for (prev.c, next.c) |x, y| if (!x.equal(y)) return false;
            }
        }
        result.* = current;
        set = true;
    }
    return set;
}
