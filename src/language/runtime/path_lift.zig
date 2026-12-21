//! Convert ordered branch pairs or signed traversal IDs to one lift.
//! The layout owns the canonical visit order for both representations.
const std = @import("std");
const Runtime = @import("../Runtime.zig");
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const convert = @import("conversions.zig");
const Path = @import("../../drawing/path/Path.zig");
const Measure = @import("../../drawing/path/Measure.zig");
const Lift = @import("../../drawing/path/Lift.zig");
const crossings = @import("../../drawing/path/crossings.zig");
const Budget = @import("../../drawing/algebra.zig").Budget;
const Visibility = @import("../../drawing/Visibility.zig");
const Ribbon = @import("../../drawing/pen/Ribbon.zig");
const Pen = @import("../../drawing/style.zig").Pen;
const Value = types.Value;
const Allocator = std.mem.Allocator;

fn index(v: Value) !usize {
    if (v != .int) return error.TypeMismatch;
    return std.math.cast(usize, v.int) orelse error.InvalidParameter;
}

fn location(v: Value) !Lift.Branch {
    const list = try convert.sequence(v);
    if (list.len() != 3) return error.InvalidParameter;
    return .{ .path = try index(list.get(0)), .contour = try index(list.get(1)), .time = try convert.numeric(list.get(2)) };
}

fn sourcePairs(self: *Runtime, a: Allocator, curves: types.List, orders: types.List, signed: bool, tolerance: f64) ![]Lift.Pair {
    if (signed) {
        if (orders.len() != 0 and orders.len() != curves.len()) {
            self.setMessage("weave expects one crossing list per path");
            return error.InvalidParameter;
        }
        const events = try @import("path_queries.zig").findCrossings(self, a, curves, tolerance);
        defer a.free(events);
        const pairs = try a.alloc(Lift.Pair, events.len);
        for (events, pairs) |event, *pair| pair.* = .{ event.first, event.second };
        return pairs;
    }
    const pairs = try a.alloc(Lift.Pair, orders.len());
    errdefer a.free(pairs);
    for (pairs, 0..) |*pair, i| {
        const row = try convert.sequence(orders.get(i));
        if (row.len() != 2) return error.InvalidParameter;
        pair.* = .{ try location(row.get(0)), try location(row.get(1)) };
    }
    return pairs;
}

/// The signed Gauss traversal is per source, across all its contours.
/// Every declaration fixes one pair orientation. A second declaration
/// must agree, even when both visits belong to the same path.
fn orient(self: *Runtime, layout: *const Lift.Layout, declarations: types.List, first_over: []bool) !void {
    @memset(first_over, false);
    if (declarations.len() == 0) return;
    const assigned = try layout.allocator.alloc(bool, first_over.len);
    defer layout.allocator.free(assigned);
    @memset(assigned, false);
    var track: usize = 0;
    var end: usize = 0;
    for (0..declarations.len()) |i| {
        const start = end;
        while (track < layout.tracks.len and layout.tracks[track].path == i) : (track += 1) {
            end = layout.tracks[track].end;
        }
        const row = try convert.sequence(declarations.get(i));
        if (row.len() == 0) continue;
        if (row.len() != end - start) {
            self.setMessageFormat("weave strand {d} needs one signed ID for each crossing passage", .{i + 1});
            return error.InvalidParameter;
        }
        for (layout.knots[start..end], 0..) |knot, j| {
            const id = knot.pair() + 1;
            const entry = row.get(j);
            if (entry != .int) {
                self.setMessageFormat("weave strand {d} expected int crossing ID at passage {d}", .{ i + 1, j + 1 });
                return error.TypeMismatch;
            }
            if (@abs(entry.int) != id) {
                self.setMessageFormat("weave strand {d} expected crossing {d} at passage {d}", .{ i + 1, id, j + 1 });
                return error.InvalidParameter;
            }
            const over = (entry.int > 0) == (knot.side() == 0);
            if (assigned[knot.pair()] and first_over[knot.pair()] != over) {
                self.setMessageFormat("weave crossing {d} needs one over passage and one under passage", .{id});
                return error.InvalidParameter;
            }
            assigned[knot.pair()] = true;
            first_over[knot.pair()] = over;
        }
    }
}

pub fn invoke(self: *Runtime, out: Allocator, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    var budget: Budget = .{ .child = self.gpa, .remaining = if (id == .lift_samples) 64 * 1024 * 1024 else 256 * 1024 * 1024 };
    if (id == .visible_regions and self.backends.workers.limit(2) > 1) budget.io = self.backends.workers.io;
    return evaluate(self, out, budget.allocator(), id, arg) catch |err| {
        if (err == error.OutOfMemory and budget.exhausted) return error.GeometryWorkLimit;
        return err;
    };
}

fn evaluate(self: *Runtime, out: Allocator, a: Allocator, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    const curves = try convert.sequence(arg.curves);
    const orders = try convert.sequence(arg.orders);
    var options: Measure.Options = .{};
    if (arg.tolerance) |given| options.tolerance = try convert.lengthPoints(given);
    if (!(std.math.isFinite(options.tolerance) and options.tolerance > 0)) return error.InvalidTolerance;
    const limits: crossings.Options = .{};
    if (curves.len() > Path.max_segments or orders.len() > limits.max_events) return error.GeometryWorkLimit;
    const signed = if (arg.signed_ids) |v| try convert.boolean(v) else false;
    const metrics = try a.alloc(Measure, curves.len());
    defer a.free(metrics);
    var initialized: usize = 0;
    defer for (metrics[0..initialized]) |*m| m.deinit();
    var remaining = limits.max_source_items;
    for (metrics, 0..) |*metric, i| {
        const curve = try self.path(curves.get(i));
        try crossings.consume(&remaining, 1 + curve.segments.len);
        metric.* = try Measure.init(a, curve, options);
        initialized += 1;
        try crossings.consume(&options.max_segments, metric.edges.len);
    }
    var layout = blk: {
        const pairs = try sourcePairs(self, a, curves, orders, signed, options.tolerance);
        defer a.free(pairs);
        break :blk try Lift.Layout.init(a, metrics, pairs);
    };
    defer layout.deinit();
    var lifted = blk: {
        const first_over = try a.alloc(bool, layout.knots.len / 2);
        defer a.free(first_over);
        if (signed) try orient(self, &layout, orders, first_over) else @memset(first_over, true);
        break :blk try layout.solve(first_over, .{});
    };
    defer lifted.deinit();
    if (id == .visible_regions) return regions(self, out, a, arg, &lifted, options.tolerance);
    const queries = try convert.sequence(arg.samples);
    const unit = try convert.lengthPoints(arg.height);
    if (!(std.math.isFinite(unit) and unit > 0)) return error.InvalidParameter;
    if (queries.len() > Path.max_segments) return error.GeometryWorkLimit;
    const result = try out.alloc(Value, queries.len());
    errdefer out.free(result);
    for (result, 0..) |*v, i| {
        const point = try lifted.sample(try location(queries.get(i)));
        v.* = .{ .vec3 = try types.Vec3.fromPoints(try point.position(unit), types.units.Dimension.distance) };
    }
    return types.listView(result);
}

fn regions(self: *Runtime, out: Allocator, a: Allocator, arg: builtin.Arguments(.visible_regions), lifted: *const Lift, tolerance: f64) !Value {
    const strokes = try convert.sequence(arg.strokes);
    if (strokes.len() != lifted.layout.measures.len) return error.InvalidParameter;
    const pens = try a.alloc(Pen, strokes.len());
    defer a.free(pens);
    for (pens, 0..) |*p, i| p.* = try convert.penValue(self, strokes.get(i));
    var options: Visibility.Options = .{ .tolerance = tolerance, .workers = self.backends.workers };
    if (arg.stroke_clips) |v| if (try convert.boolean(v)) {
        options.output = .stroke_clips;
    };
    if (arg.depth_tolerance) |v| options.depth_tolerance = try convert.numeric(v);
    var policy: Visibility.Policy = .{};
    if (arg.layers) |v| policy.mode = if (try convert.boolean(v)) .layers else .front;
    defer if (policy.grants) |list| a.free(list);
    if (arg.grants) |v| if (v != .none) {
        const values = try convert.sequence(v);
        if (values.len() > Path.max_segments) return error.GeometryWorkLimit;
        const grants = try a.alloc(Visibility.Grant, values.len());
        policy.grants = grants;
        for (grants, 0..) |*grant, i| {
            const pair = try convert.sequence(values.get(i));
            if (pair.len() != 2) return error.InvalidParameter;
            grant.* = .{ .from = try index(pair.get(0)), .to = try index(pair.get(1)) };
        }
    };
    var ribbon = try Ribbon.fromStrokes(a, lifted.layout, pens, try convert.lengthPoints(arg.gap), .{ .tolerance = tolerance });
    defer ribbon.deinit();
    const result = try Visibility.certify(a, &ribbon, lifted, options, policy);
    defer a.free(result.paths);
    errdefer for (result.paths) |*path| path.deinit();
    const values = try out.alloc(Value, result.paths.len);
    errdefer out.free(values);
    // Budget forwards blocks unchanged to self.gpa. Transfer the buffers
    // directly, detaching the call-local counter before publishing handles.
    for (result.paths) |*path| path.allocator = self.gpa;
    try convert.pathResults(self, result.paths, values);
    return types.listView(values);
}
