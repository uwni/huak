//! Paints: what a leaf paints, composites of paints, the paints in a
//! composite that vary across the page, and a composite as one color or as
//! one gradient on the geometry its varying paints share.
const std = @import("std");
const style = @import("../style.zig");
const enclosure = @import("../enclosure.zig");
const Color = style.Color;
const Gradient = style.Gradient;
const Real = enclosure.Real;
const Derivative = @import("Derivative.zig");
const Rgba = enclosure.Rgba;
const transparency = @import("../transparency.zig");
const meshes = @import("meshes.zig");
const Field = @import("coordinates.zig").Field;
const axis = @import("axis.zig");
const linearity = @import("linearity.zig");
const visibility = @import("visibility.zig");
const Expr = transparency.Expr;
const Unit = transparency.Unit;
const Piece = transparency.Piece;
const Varying = transparency.Varying;
const Scale = Gradient.Scale;
const premultipliedInto = transparency.premultipliedInto;
const overInto = transparency.overInto;
const scaledInto = transparency.scaledInto;
const opaqueColor = transparency.opaqueColor;
const rampOf = transparency.rampOf;
const netsOf = transparency.netsOf;
const sameBits = transparency.sameBits;
const Where = visibility.Where;

const Paint = style.Paint;

pub fn paintOf(self: anytype, id: u32) Paint {
    const leaf = self.leaves.items[id];
    const draw = leaf.draw();
    const paint = switch (leaf.component) {
        .fill => draw.style.fill.?,
        .stroke => draw.style.pen.?.paint,
        .text => unreachable,
    };
    // A constant ramp paints everywhere, independently of its axis. Do
    // not impose that axis on another paint or count it as varying.
    if (paint == .gradient) if (rampOf(paint.gradient)) |r| {
        const first = r.colors[0];
        for (r.colors[1..]) |c| {
            if (c.a != first.a or (c.a != 0 and !std.meta.eql(first, c))) return paint;
        }
        return .{ .color = first };
    };
    return paint;
}

pub fn isOpaque(self: anytype, id: u32) bool {
    if (self.leaves.items[id].component == .text) return true;
    const paint = paintOf(self, id);
    return paint.isOpaque();
}

pub fn expr(self: anytype, value: Expr) !*const Expr {
    const result = try self.arena.create(Expr);
    result.* = value;
    return result;
}

/// `context`, outermost first, over `bottom`.
pub fn fold(self: anytype, context: []const *const Expr, bottom: *const Expr) !*const Expr {
    var result = bottom;
    var index = context.len;
    while (index > 0) {
        index -= 1;
        result = try expr(self, .{ .over = .{ .top = context[index], .bottom = result } });
    }
    return result;
}

/// The paints in `value` that vary across the page, each once. They
/// must share their geometry (see `shares`).
pub fn varying(self: anytype, value: *const Expr) !Varying {
    var result: Varying = .{};
    try gather(self, value, &result);
    return result;
}

fn gather(self: anytype, value: *const Expr, result: *Varying) !void {
    switch (value.*) {
        .leaf => |id| {
            if (self.leaves.items[id].component == .text or paintOf(self, id) == .color) return;
            if (std.mem.findScalar(u32, result.slice(), id) != null) return;
            if (result.slice().len != 0 and !shares(self, result.slice()[0], id)) return error.OverlappingVaryingPaints;
            try result.append(self.arena, id);
        },
        .over => |pair| {
            try gather(self, pair.top, result);
            try gather(self, pair.bottom, result);
        },
        .group => |group| try gather(self, group.inner, result),
        .empty, .paper => {},
    }
}

/// Candidate paint family. Ramp compatibility is decided after mapping
/// to the actual output frame and restricting to the visible domain.
pub fn shares(self: anytype, a: u32, b: u32) bool {
    const first = paintOf(self, a).gradient;
    const second = paintOf(self, b).gradient;
    if (rampOf(first) != null) return rampOf(second) != null;
    if (!std.meta.eql(self.leaves.items[a].transform, self.leaves.items[b].transform)) return false;
    return switch (first.*) {
        .linear, .radial, .path => unreachable,
        .patches, .color_patches => if (netsOf(second)) |nets| sameBits(netsOf(first).?, nets) else false,
        .fan => |conic| second.* == .fan and conic.center.eql(second.fan.center) and sameBits(conic.points, second.fan.points),
        .field => false,
    };
}

/// Whether a translucent unit paints all it covers, so that what is
/// under it shows there only through it. A unit painted with
/// patches or a conic paint paints only those, and claims nothing.
pub fn claims(self: anytype, unit: Unit) !bool {
    if (unit.opaque_) return false;
    const paints = try varying(self, unit.expr);
    for (paints.slice()) |id| {
        if (paintOf(self, id).gradient.isMesh()) return false;
    }
    return true;
}

fn solidInto(comptime T: type, colors: []const Rgba(T), c: Color, out: *Rgba(T)) void {
    if (T == linearity.Channel) return T.solidInto(&colors[0].a, c, out);
    enclosure.constantsInto(T, Color{ .r = c.r * c.a, .g = c.g * c.a, .b = c.b * c.a, .a = c.a }, out);
}

/// The composite `value`, premultiplied, computed in T: `colors[i]`
/// is the color of the varying paint `ids[i]`.
pub fn composedInto(self: anytype, comptime T: type, value: *const Expr, ids: []const u32, colors: []const Rgba(T), out: *Rgba(T)) void {
    switch (value.*) {
        .leaf => |id| {
            if (std.mem.findScalar(u32, ids, id)) |index| {
                premultipliedInto(T, &colors[index], out);
            } else {
                solidInto(T, colors, paintOf(self, id).color, out);
            }
        },
        .over => |pair| {
            var top: Rgba(T) = undefined;
            var bottom: Rgba(T) = undefined;
            composedInto(self, T, pair.top, ids, colors, &top);
            composedInto(self, T, pair.bottom, ids, colors, &bottom);
            overInto(T, &top, &bottom, out);
        },
        .group => |group| {
            var inner: Rgba(T) = undefined;
            composedInto(self, T, group.inner, ids, colors, &inner);
            scaledInto(T, &inner, group.opacity, out);
        },
        .empty => solidInto(T, colors, .{ .a = 0 }, out),
        .paper => solidInto(T, colors, self.options.paper, out),
    }
}

/// The color of a composite of solid paints over the paper.
pub fn solidColor(self: anytype, value: *const Expr) Color {
    var result: Rgba(Real) = undefined;
    composedInto(self, Real, value, &.{}, &.{}, &result);
    return opaqueColor(result);
}

/// Identical local axes need neither projection nor a change of basis.
/// Constant opacity makes every open interval affine, even outside the
/// visible box. Otherwise restrict the proof to its visible part.
fn aligned(self: anytype, a: std.mem.Allocator, ids: []const u32, geometry: u32, maps: []axis.Mapping, where: Where) !?enum { fixed, varying } {
    const first = paintOf(self, ids[0]).gradient;
    const radial = first.* == .radial;
    const r = rampOf(first).?;
    var constant_alpha = true;
    for (ids, maps) |id, *m| {
        if (!std.meta.eql(self.leaves.items[id].transform, self.leaves.items[geometry].transform)) return null;
        const grad = paintOf(self, id).gradient;
        const src = rampOf(grad).?;
        if ((grad.* == .radial) != radial or !src.start.eql(r.start) or !src.end.eql(r.end)) return null;
        m.* = .{ .scale = src.scale() };
        for (src.colors[1..]) |c| if (c.a != src.colors[0].a) {
            constant_alpha = false;
            break;
        };
    }
    if (!constant_alpha) {
        const f = try Field.init(a, r, radial, .{}, .{});
        const bounds = try where.range(self.gpa, f);
        for (ids, maps) |id, *m| {
            const src = rampOf(paintOf(self, id).gradient).?;
            m.scale = (try axis.Input.visible(a, f, src, bounds)).source.scale();
        }
    }
    return if (constant_alpha) .fixed else .varying;
}

/// A constant-opacity source-over of piecewise affine tables is affine
/// between their union of knots. If the finest implicit grid contains
/// all the others, its indices already enumerate that union exactly.
/// Explicit offsets (including jumps) still go through the ordered sweep.
fn fixedGrid(self: anytype, a: std.mem.Allocator, value: *const Expr, ids: []const u32, maps: []const axis.Mapping) !?Scale {
    var grid = maps[0].scale;
    for (maps) |m| {
        if (m.scale.positions.len != 0) return null;
        if (m.scale.colors.len > grid.colors.len) grid = m.scale;
    }
    for (maps) |m| if ((grid.colors.len - 1) % (m.scale.colors.len - 1) != 0) return null;
    const offsets = try self.arena.alloc(f64, grid.colors.len);
    const colors = try self.arena.alloc(Color, grid.colors.len);
    const inks = try a.alloc(Rgba(Real), ids.len);
    for (offsets, colors, 0..) |*t, *color, i| {
        t.* = grid.position(i);
        for (maps, inks) |m, *ink| {
            const table = m.scale;
            const c = if (table.colors.len == grid.colors.len) table.colors[i] else table.sample(.{ .value = t.* }, .rgb);
            enclosure.constantsInto(Real, c, ink);
        }
        var result: Rgba(Real) = undefined;
        composedInto(self, Real, value, ids, inks, &result);
        color.* = opaqueColor(result);
    }
    return .{ .positions = offsets, .colors = colors };
}

/// Choose an exact representation on this piece when possible; null
/// when none of its mesh can show.
pub fn composite(self: anytype, value: *const Expr, paints: Varying, geometry: u32, where: Where) !?*const Gradient {
    const ids = paints.slice();
    const first = paintOf(self, ids[0]).gradient;
    const result = try self.arena.create(Gradient);
    result.* = switch (first.*) {
        .path => unreachable,
        .linear, .radial => ramp: {
            var scratch = std.heap.ArenaAllocator.init(self.gpa);
            defer scratch.deinit();
            const a = scratch.allocator();
            const scales = try a.alloc(axis.Mapping, ids.len);
            if (try aligned(self, a, ids, geometry, scales, where)) |opacity| {
                var output = rampOf(first).?;
                const grid = if (opacity == .fixed) try fixedGrid(self, a, value, ids, scales) else null;
                const along = grid orelse (try compositeScale(self, value, ids, scales, .interpolate)).?;
                output.colors = along.colors;
                output.offsets = along.positions;
                break :ramp if (first.* == .radial) .{ .radial = output } else .{ .linear = output };
            }
            const inputs = try a.alloc(axis.Input, ids.len);
            for (ids, inputs) |id, *input| {
                const grad = paintOf(self, id).gradient;
                const f = try Field.init(a, rampOf(grad).?, grad.* == .radial, self.leaves.items[id].transform, self.leaves.items[geometry].transform);
                input.* = try axis.Input.visible(a, f, rampOf(grad).?, try where.range(self.gpa, f));
            }
            // Identity maps above avoid all arbitrary-precision projection.
            // Only conflicting axes need a proof of parameter independence.
            var frame = try axis.project(a, inputs, scales);
            if (frame == null) {
                if (try @import("reduction.zig").simplify(a, self, value, ids, inputs))
                    frame = try axis.project(a, inputs, scales);
                if (frame == null) break :ramp @import("planar.zig").reduce(self, value, ids, inputs, where.cover) catch |err| switch (err) {
                    error.CoefficientLimit => return error.GeometryWorkLimit,
                    else => return err,
                };
            }
            const along = (try compositeScale(self, value, ids, scales, .interpolate)).?;
            const output = try axis.ramp(frame.?, along);
            break :ramp if (frame.?.radial) .{ .radial = output } else .{ .linear = output };
        },
        .patches, .fan, .color_patches => try meshes.compositeMesh(self, value, ids, where) orelse return null,
        .field => try meshes.compositeField(self, value, ids, where) orelse return null,
    };
    return result;
}

/// The composite `value` along one parameter, where varying paint
/// `ids[i]` has the colors `scales[i]`: at every position of every
/// scale, and between two often enough that interpolating linearly
/// strays at most `Color.tolerance`. Between two positions every
/// scale is linear, and linear interpolation of n equal steps strays
/// from the composite by at most its curvature / (8 n^2).
pub fn compositeScale(self: anytype, value: *const Expr, ids: []const u32, scales: []const axis.Mapping, mode: enum { interpolate, exact }) !?Scale {
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const sweep = try @import("stops.zig").Sweep.init(a, scales);
    var event = std.heap.ArenaAllocator.init(self.gpa);
    defer event.deinit();
    var at: std.ArrayList(f64) = .empty;
    var out: std.ArrayList(Color) = .empty;
    var capacity: usize = 0;
    for (scales) |m| capacity = @max(capacity, m.scale.colors.len);
    try at.ensureTotalCapacityPrecise(self.arena, capacity);
    try out.ensureTotalCapacityPrecise(self.arena, capacity);
    const previous = try a.alloc(Color, ids.len);
    const before = sweep.before;
    const after = sweep.after;
    var leaves: ?[]Rgba(Derivative) = null;
    // setSpans supplies affine data and the derivative pass checks the
    // degree before use. No second axis or noise symbols are needed.
    const Channel = @import("../algebra.zig").bernstein.Net(1, enclosure.max_degree);
    var tight: ?[]Rgba(Channel) = null;
    const inside = try a.alloc(Rgba(Real), ids.len);
    var last: ?f64 = null;
    while (try sweep.next(event.allocator())) |position| {
        defer _ = event.reset(.retain_capacity);
        const jumps = for (before, after) |l, r| {
            if (!std.meta.eql(l, r)) break true;
        } else false;
        if (last) |from| {
            if (position == from) self.approximations.stop_precision = true;
            if (!sweep.fixedOpacity()) {
                if (leaves == null) leaves = try a.alloc(Rgba(Derivative), ids.len);
                setSpans(Derivative, leaves.?, previous, before, scales, sweep.spans);
                var bound: Rgba(Derivative) = undefined;
                composedInto(self, Derivative, value, ids, leaves.?, &bound);
                const degree = @max(bound.r.degree, bound.g.degree, bound.b.degree);
                var curvature = @max(bound.r.second, bound.g.second, bound.b.second);
                var steps: usize = 1;
                const affine = degree <= 1 or try @import("proof_budget.zig").prove(self.gpa, linearity.affine, .{ self, value, ids, scales, sweep.spans });
                if (!affine) {
                    if (mode == .exact) return null;
                    self.approximations.gradient = true;
                    // Use the tighter Bernstein bound when its degree fits.
                    if (degree <= enclosure.max_degree and curvature > 8 * Color.tolerance) {
                        if (tight == null) tight = try a.alloc(Rgba(Channel), ids.len);
                        setSpans(Channel, tight.?, previous, before, scales, sweep.spans);
                        var poly: Rgba(Channel) = undefined;
                        composedInto(self, Channel, value, ids, tight.?, &poly);
                        curvature = @max(poly.r.curvature(0), poly.g.curvature(0), poly.b.curvature(0));
                    }
                    const n = @ceil(@sqrt(curvature / (8 * Color.tolerance)));
                    if (n > @as(f64, @floatFromInt(@import("../outline.zig").max_items -| at.items.len))) return error.GeometryWorkLimit;
                    if (position != from) steps = @max(1, @as(usize, @intFromFloat(n)));
                }
                for (1..steps) |step| {
                    const fraction = @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(steps));
                    for (inside, previous, before) |*color, start, end| enclosure.constantsInto(Real, start.lerp(end, fraction), color);
                    const offset = from + (position - from) * fraction;
                    if (offset <= at.items[at.items.len - 1] or offset >= position) {
                        self.approximations.stop_precision = true;
                        continue;
                    }
                    try at.append(self.arena, offset);
                    var step_color: Rgba(Real) = undefined;
                    composedInto(self, Real, value, ids, inside, &step_color);
                    try out.append(self.arena, opaqueColor(step_color));
                }
            }
            try at.append(self.arena, position);
            try out.append(self.arena, colorAt(self, value, ids, inside, before));
        }
        if (last == null or jumps) {
            try at.append(self.arena, position);
            try out.append(self.arena, colorAt(self, value, ids, inside, after));
        }
        @memcpy(previous, after);
        last = position;
    }
    return .{ .positions = at.items, .colors = out.items };
}

fn setSpans(comptime T: type, leaves: []Rgba(T), previous: []const Color, before: []const Color, scales: []const axis.Mapping, spans: []const [2]usize) void {
    for (leaves, previous, before, scales, spans) |*leaf, start, end, mapping, span| {
        const scale = mapping.scale;
        inline for (.{ "r", "g", "b", "a" }) |channel| {
            const dst = &@field(leaf.*, channel);
            if (@field(scale.colors[span[0]], channel) == @field(scale.colors[span[1]], channel)) {
                dst.setConstant(@field(scale.colors[span[0]], channel));
            } else {
                dst.setLinear(@field(start, channel), @field(end, channel));
            }
        }
    }
}

fn colorAt(self: anytype, value: *const Expr, ids: []const u32, reals: []Rgba(Real), colors: []const Color) Color {
    for (colors, reals[0..colors.len]) |color, *out| enclosure.constantsInto(Real, color, out);
    var result: Rgba(Real) = undefined;
    composedInto(self, Real, value, ids, reals[0..colors.len], &result);
    return opaqueColor(result);
}

/// A piece painting `value` where `natural` paints: with the curves of
/// a varying paint when there is one, within `natural`'s coverage.
pub fn piece(self: anytype, natural: u32, value: *const Expr) !Piece {
    const paints = try varying(self, value);
    if (paints.slice().len == 0 or std.mem.findScalar(u32, paints.slice(), natural) != null) return .{ .geometry = natural, .expr = value };
    return .{ .geometry = paints.slice()[0], .expr = value, .within = natural };
}
