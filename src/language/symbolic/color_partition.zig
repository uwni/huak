//! One-sided limits and affinity on an interval of a solved branch.
//! The builder may still append nodes, so every observation uses a view
//! of the current prefixes. Frozen graphs no longer need this analysis.
const std = @import("std");
const ranges = @import("../../drawing/expr/range.zig");
const expr = @import("../../drawing/expr.zig");
const style = @import("../../drawing/style.zig");
const memo = @import("../../drawing/expr/memo.zig");
const Color = style.Color;
const Coordinate = style.Gradient.Coordinate;
const Operand = expr.Operand;
const Interval = expr.partition.Interval;

const colors = @import("color_graph.zig");
const Id = colors.Id;

/// At an open end the color belongs to this formula, not its neighbour.
/// Affinity refers to output RGBA, never to an intermediate color space.
pub const Piece = struct {
    domain: Interval,
    first: Color,
    last: Color,
    kind: Kind,
    uncertainty: f64 = 0,

    pub const Kind = enum { point, constant, affine, curve };
};

const Ends = struct {
    first: Color,
    last: Color,
    kind: Piece.Kind = .constant,
    // A valid output need not imply valid operands, even at weight zero.
    check_inputs: bool = false,
    uncertainty: f64 = 0,
};

/// Compare original stops, since clipping a narrow interval may round its
/// two endpoint colors to the same value. Lab conversion can also clip.
pub fn spanKind(a: Color, b: Color, space: Color.Space) Piece.Kind {
    if (space != .rgb) return .curve;
    return if (std.meta.eql(a, b)) .constant else .affine;
}

pub const View = struct {
    program: expr.Program,
    variable: expr.Id,
    nodes: []const colors.Resolved.Node,
};

pub const Analysis = struct {
    scalars: expr.partition.Analysis,
    cache: memo.Local(Ends) = .{},
    domain_key: ?Interval = null,

    pub fn deinit(self: *Analysis) void {
        self.cache.deinit(self.scalars.allocator);
        self.scalars.deinit();
    }

    fn analyze(self: *Analysis, graph: View, root: Id, domain: Interval, proof: ?*ranges.Evaluator) !Ends {
        // Like the scalar graph, nodes only append. Locals, mix operands
        // and the return can therefore reuse values in this domain.
        if (self.domain_key == null or !std.meta.eql(self.domain_key.?, domain)) {
            self.cache.clearRetainingCapacity();
            self.domain_key = domain;
        }
        return self.visit(graph, root, domain, proof, 0);
    }

    pub fn needsCheck(self: *Analysis, graph: View, root: Id, domain: Interval) !bool {
        var estimated = false;
        var proof: ranges.Evaluator = .{
            .program = graph.program,
            .variable = graph.variable.index,
            .estimated = &estimated,
            .remaining = &self.scalars.remaining,
        };
        proof.start(.{ .lo = domain.low, .hi = domain.high });
        const value = try self.analyze(graph, root, domain, &proof);
        return domain.low != domain.high and (value.kind == .curve or value.check_inputs);
    }

    pub fn describe(self: *Analysis, graph: View, root: Id, domain: Interval) !Piece {
        const value = try self.analyze(graph, root, domain, null);
        return .{
            .domain = domain,
            .first = value.first,
            .last = value.last,
            .kind = if (domain.low == domain.high) .point else value.kind,
            .uncertainty = value.uncertainty,
        };
    }

    fn scalar(self: *Analysis, graph: View, input: Operand, domain: Interval) !expr.partition.Piece {
        return self.scalars.describe(graph.program, graph.variable, input, domain);
    }

    // For an exact affine input the checked endpoints bound its image.
    // Otherwise enclose the rounded operations in the VM's original order.
    // A failed proof keeps the observation in the plan.
    fn needsUnitCheck(proof: ?*ranges.Evaluator, input: Operand, p: *const expr.partition.Piece) !bool {
        if (p.kind != .linear or p.uncertainty == 0) return false;
        const ev = proof orelse return true;
        const r = ev.visit(input.ref.index) catch |err| switch (err) {
            error.ExpressionLimit => return err,
            else => return true,
        };
        if (ev.estimated.*) return true;
        const limits = expr.Bounds(1).Value.interval(r, false);
        Color.Bounds(1).unit(&limits) catch return true;
        return false;
    }

    fn visit(self: *Analysis, graph: View, id: Id, d: Interval, proof: ?*ranges.Evaluator, depth: usize) !Ends {
        if (self.cache.get(id)) |result| return result;
        if (depth > 64 or self.scalars.remaining == 0) return error.ExpressionLimit;
        self.scalars.remaining -= 1;
        const result: Ends = switch (graph.nodes[id]) {
            .fixed => |c| .{ .first = c, .last = c },
            .channels => |channels| blk: {
                var a: [4]f64 = undefined;
                var b: [4]f64 = undefined;
                var kind: Piece.Kind = .constant;
                var check_inputs = false;
                var uncertainty: f64 = 0;
                for (channels.inputs, 0..) |input, i| {
                    const p = try self.scalar(graph, input, d);
                    a[i] = p.first;
                    b[i] = p.last;
                    uncertainty = @max(uncertainty, p.uncertainty);
                    if (p.kind == .curve) kind = .curve;
                    if (p.kind == .linear and kind == .constant) kind = .affine;
                    if (channels.model == .rgb) check_inputs = check_inputs or try needsUnitCheck(proof, input, &p);
                }
                if (kind != .constant and channels.model != .rgb) kind = .curve;
                break :blk .{ .first = try Color.make(channels.model, a), .last = try Color.make(channels.model, b), .kind = kind, .check_inputs = check_inputs, .uncertainty = uncertainty };
            },
            .mix => |mix| blk: {
                const a = try self.visit(graph, mix.a, d, proof, depth + 1);
                const b = try self.visit(graph, mix.b, d, proof, depth + 1);
                const w = try self.scalar(graph, mix.weight, d);
                const fixed = a.kind == .constant and b.kind == .constant;
                const constant_weight = w.kind == .constant;
                // A product of two varying linear expressions may be quadratic.
                const affine = mix.space == .rgb and ((fixed and w.kind == .linear) or
                    (constant_weight and a.kind != .curve and b.kind != .curve));
                break :blk .{
                    .first = try Color.mix(a.first, b.first, w.first, mix.space),
                    .last = try Color.mix(a.last, b.last, w.last, mix.space),
                    .kind = if (fixed and constant_weight) .constant else if (affine) .affine else .curve,
                    .check_inputs = a.check_inputs or b.check_inputs or try needsUnitCheck(proof, mix.weight, &w),
                    .uncertainty = @max(a.uncertainty, b.uncertainty) + w.uncertainty,
                };
            },
            .sample => |span| blk: {
                const p = try self.scalar(graph, span.coordinate, d);
                const low, const high = span.stops.positions;
                const a, const b = span.stops.colors;
                // A finite pair of positions can be wider than floatMax.
                // Only a nonzero input error on a line needs propagation.
                const uncertainty: f64 = if (p.kind == .linear and p.uncertainty != 0)
                    @floatCast(@as(f128, p.uncertainty) * a.maxDiff(b) / (@as(f128, high) - low))
                else
                    0;
                const affine = p.kind == .linear and std.math.isFinite(uncertainty) and
                    p.first >= low and p.first <= high and p.last >= low and p.last <= high;
                break :blk .{
                    .first = span.stops.sample(try Coordinate.scalar(p.first), span.space),
                    .last = span.stops.sample(try Coordinate.scalar(p.last), span.space),
                    .kind = if (p.kind == .constant) .constant else if (affine) spanKind(a, b, span.space) else .curve,
                    .uncertainty = if (affine) uncertainty else 0,
                };
            },
        };
        if (!result.first.valid() or !result.last.valid()) return error.InvalidColor;
        try self.cache.put(self.scalars.allocator, id, result);
        return result;
    }
};
