//! Enclose a field and sample its corners from the same restricted tensor.
//! The Bernstein convex hull bounds the field even for interior extrema.
const std = @import("std");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const mesh = @import("../color_patches.zig");
const enclosure = @import("../enclosure.zig");
const Gradient = style.Gradient;
const Color = style.Color;
const Enclosure = enclosure.Enclosure;
const Rgba = enclosure.Rgba;

pub fn variation(net: *const [16]f64) mesh.Split {
    var split: mesh.Split = .{ .u = false, .v = false };
    for (net, 0..) |x, k| {
        split.u = split.u or x != net[k % 4];
        split.v = split.v or x != net[k - k % 4];
    }
    return split;
}

pub fn restrict(net: *const [16]f64, u: [2]f64, v: [2]f64) [16]f64 {
    if (u[0] == 0 and u[1] == 1 and v[0] == 0 and v[1] == 1) return net.*;
    // Restriction commutes with projection onto either coordinate.
    var points: [16]g.Point = undefined;
    for (&points, net) |*p, x| p.* = .{ .x = x, .y = 0 };
    var values: [16]f64 = undefined;
    for (&values, mesh.subnet(&points, u, v)) |*x, p| x.* = p.x;
    return values;
}

fn setBilinearChannel(corners: [4]f64, out: *Enclosure) void {
    if (corners[0] == corners[1] and corners[0] == corners[2] and corners[0] == corners[3]) {
        out.setConstant(corners[0]);
    } else {
        out.setBilinear(corners);
    }
}

pub fn bilinearEnclosureInto(corners: [4]Color, out: *Rgba(Enclosure)) void {
    inline for (.{ "r", "g", "b", "a" }) |channel| {
        setBilinearChannel(.{ @field(corners[0], channel), @field(corners[1], channel), @field(corners[2], channel), @field(corners[3], channel) }, &@field(out.*, channel));
    }
}

/// An affine chord acts coefficient-wise on the entire restricted
/// polynomial. Enclose its residual at all intervening stop levels.
pub fn encloseInto(stops: Gradient.Stops, values: [16]f64, index: usize, out: *Rgba(Enclosure)) void {
    const range: [2]f64 = .{ std.mem.min(f64, &values), std.mem.max(f64, &values) };
    const ends: [2]Color = .{ stops.at(range[0]), stops.at(range[1]) };
    inline for (.{ "r", "g", "b", "a" }, 0..) |channel, offset| {
        const chord: [2]f64 = .{ @field(ends[0], channel), @field(ends[1], channel) };
        var below: f64 = 0;
        var above: f64 = 0;
        for (stops.levels, stops.colors) |level, color| {
            if (!(level > range[0] and level < range[1])) continue;
            const off = @field(color, channel) - onChord(chord, range, level);
            below = @min(below, off);
            above = @max(above, off);
        }
        const target = &@field(out.*, channel);
        target.setConstant(chord[0]);
        if (chord[0] != chord[1]) {
            target.degree = .{ 3, 3 };
            for (values, 0..) |value, k| target.b[k / 4][k % 4] = onChord(chord, range, value);
        }
        if (below != 0 or above != 0) target.addUncertainty(4 * index + offset, below, above);
    }
}

/// Linear from chord[0] at range[0] to chord[1] at range[1].
fn onChord(chord: [2]f64, range: [2]f64, value: f64) f64 {
    if (!(range[1] > range[0])) return chord[0];
    return chord[0] + (chord[1] - chord[0]) * (value - range[0]) / (range[1] - range[0]);
}
