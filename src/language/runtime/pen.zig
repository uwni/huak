//! Builtins for pens, pen paths and offsets, envelopes, stroke outlines and sections; pen motion and pen storage.
const std = @import("std");
const typst = @import("libtypst");
const g = @import("../../drawing/geometry.zig");
const DisplayList = @import("../../drawing/DisplayList.zig");
const pen_geometry = @import("../../drawing/pen/root.zig");
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const conversions = @import("conversions.zig");
const builtin_calls = @import("builtin_calls.zig");
const lengthPoints = conversions.lengthPoints;
const string = conversions.string;
const numeric = conversions.numeric;
const lengths = conversions.lengths;
const sequence = conversions.sequence;
const point = conversions.point;
const angular = conversions.angular;

/// The same value key and deep ownership rules apply to a queried stroke
/// and a new pen. Publishing a handle cannot fail once the pool owns it.
pub fn storePen(self: *Runtime, value: DisplayList.Pen) !Value {
    try self.pens.ensureUnusedCapacity(self.gpa, 1);
    const style = try self.pen_styles.intern(&.{ .pen = value });
    const index = self.pens.items.len;
    self.pens.appendAssumeCapacity(&style.pen.?);
    return conversions.handle(.pen, index);
}

/// Pens, pen paths and offsets, envelopes, stroke outlines and sections.
pub fn invoke(self: *Runtime, a: std.mem.Allocator, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    switch (id) {
        .pen => {
            // Dash and motion are parsed into scratch memory released with
            // this call; the stored pen keeps its own copy.
            var temporary: std.heap.ArenaAllocator = .init(self.gpa);
            defer temporary.deinit();
            const scratch = temporary.allocator();
            var value = DisplayList.Pen{ .paint = try conversions.paint(self, arg.paint), .width = if (arg.width) |width| try lengthPoints(width) else 1 };
            if (arg.cap) |cap| value.cap = std.meta.stringToEnum(DisplayList.Cap, try string(cap)) orelse return error.InvalidPen;
            if (arg.join) |join| value.join = std.meta.stringToEnum(DisplayList.Join, try string(join)) orelse return error.InvalidPen;
            if (arg.miter_limit) |limit| value.miter_limit = try numeric(limit);
            if (arg.dash) |dash| value.dash = try lengths(scratch, try sequence(dash));
            if (arg.dash_phase) |phase| value.dash_phase = try lengthPoints(phase);
            if (arg.nib) |nib| {
                // The source contributes only immutable nib geometry;
                // this constructor independently specifies all paint state.
                value.nib = try (try conversions.penValue(self, nib)).fixedNib();
            }
            const legacy = arg.profile != null;
            var motion: pen_geometry.Motion = undefined;
            var buffer: pen_geometry.Motion.Buffer = undefined;
            if (legacy or arg.motion != null) {
                if (legacy and (arg.width != null or value.nib != null or arg.motion != null) or value.dash.len != 0) {
                    self.native_message = "profile supplies the full width of a solid circular pen; motion uses a solid base nib";
                    return error.InvalidPen;
                }
                if ((arg.cap != null and (!legacy or value.cap != .round)) or
                    (arg.join != null and (!legacy or value.join != .round)) or arg.miter_limit != null)
                {
                    self.native_message = "the moving nib defines its own ends and corners";
                    return error.InvalidPen;
                }
                value.cap = .round;
                value.join = .round;
                const tolerance = if (arg.tolerance) |given| try lengthPoints(given) else g.curve_tolerance;
                motion = readMotion(self, &buffer, scratch, if (legacy) arg.profile.? else arg.motion.?, legacy, tolerance) catch |err| {
                    self.native_message = switch (err) {
                        error.InvalidFrameCorner => "frame corner must be strict, rotate, or overlap",
                        error.ConflictingFrameCorners => "path frames in one motion must use the same corner policy",
                        error.MotionNeedsPolynomial => "motion accepts +, -, * and division by a nonzero constant",
                        error.DivisionByZero => "the constant divisor of a motion expression must be nonzero",
                        error.MotionExpressionLimit => "motion exceeds the polynomial degree or expression work limit",
                        error.MultipleSymbols => "one motion track cannot combine different progress variables",
                        error.DimensionMismatch => "scaling requires a dimensionless expression and rotation requires an angle or radians",
                        else => "motion requires a bounded polynomial or ordered [fraction,value] keys, nonnegative scale controls, and a positive physical tolerance",
                    };
                    if (legacy and err == error.InvalidMotion) return error.InvalidProfile;
                    return err;
                };
                value.motion = &motion;
            } else if (arg.tolerance != null) return error.InvalidMotion;
            try DisplayList.validateStyle(&.{ .pen = value });
            return storePen(self, value);
        },
        .pencircle, .pensquare => {
            const size = if (id == .pencircle) arg.diameter else arg.width;
            const width = if (size) |given| try lengthPoints(given) else 1;
            if (!std.math.isFinite(width) or width < 0) return error.InvalidPen;
            const source = if (id == .pencircle) pen_geometry.Nib.circle() else pen_geometry.Nib.square();
            var transformed_nib = try source.transformed(self.gpa, .scaling(width, width));
            defer transformed_nib.deinit();
            return storePen(self, .{ .nib = transformed_nib.nib, .paint = if (arg.paint) |given| try conversions.paint(self, given) else .black, .cap = .round, .join = .round });
        },
        .makepen => {
            var retained = try pen_geometry.makePen(self.gpa, try self.path(arg.outline));
            defer retained.deinit();
            return storePen(self, .{ .nib = retained.nib, .paint = if (arg.paint) |given| try conversions.paint(self, given) else .black, .cap = .round, .join = .round });
        },
        .makepath, .penoffset => {
            const nib = try (try conversions.penValue(self, arg.pen)).fixedNib();
            if (id == .makepath) return self.pathResult(try nib.makePath(self.gpa));
            return .{ .vec2 = types.Vec2.fromPoint(try nib.offset(try point(arg.direction))) };
        },
        .envelope => {
            const brush = try conversions.penValue(self, arg.pen);
            var config: pen_geometry.EnvelopeOptions = .{ .cap = brush.cap, .join = brush.join, .miter_limit = brush.miter_limit };
            if (arg.tolerance) |given| config.tolerance = try lengthPoints(given);
            const result = pen_geometry.envelope(self.gpa, try brush.fixedNib(), try self.path(arg.curve), config) catch |err| {
                if (err == error.EllipticalPen) self.native_message = "envelope requires a polygonal pen; use pensquare or makepen";
                return err;
            };
            return self.pathResult(result);
        },
        .stroke_outline => {
            const tolerance = if (arg.tolerance) |given| try lengthPoints(given) else null;
            const brush = try conversions.penValue(self, arg.pen);
            return self.pathResult(try Runtime.StrokeCache.footprint(self.backends.stroke_cache, self.gpa, try self.path(arg.curve), &brush, tolerance));
        },
        .stroke_sections => {
            const values = try sequence(arg.ranges);
            var options: pen_geometry.StrokeOptions = .{};
            if (arg.tolerance) |given| options.tolerance = try lengthPoints(given);
            if (values.len() > options.max_segments) return error.GeometryWorkLimit;
            const ranges = try self.gpa.alloc(pen_geometry.sections.Range, values.len());
            defer self.gpa.free(ranges);
            for (ranges, 0..) |*range, i| {
                const fields = try sequence(values.get(i));
                if (fields.len() != 3 or fields.get(0) != .int) return error.TypeMismatch;
                range.* = .{
                    .contour = std.math.cast(usize, fields.get(0).int) orelse return error.InvalidParameter,
                    .begin = try numeric(fields.get(1)),
                    .end = try numeric(fields.get(2)),
                };
            }
            const sections = try pen_geometry.sections.extract(self.gpa, try self.path(arg.curve), try conversions.penValue(self, arg.pen), ranges, options);
            defer self.gpa.free(sections);
            var moved = false;
            defer if (!moved) for (sections) |*section| section.deinit();
            const rows = try a.alloc(Value, sections.len);
            errdefer a.free(rows);
            try conversions.pathResults(self, sections, rows);
            moved = true;
            return types.listView(rows);
        },
        else => comptime unreachable,
    }
}

fn readMotion(self: *const Runtime, buffer: *pen_geometry.Motion.Buffer, arena: std.mem.Allocator, input: Value, legacy: bool, tolerance: f64) !pen_geometry.Motion {
    const Motion = pen_geometry.Motion;
    const values = try sequence(input);
    const tracks = try buffer.begin(arena, if (legacy) 1 else values.len());
    var compiler: Motion.Compiler = undefined;
    compiler.init(self.gpa, self.expressionProgram());
    defer compiler.deinit();
    var corner: ?Motion.Corner = null;
    for (tracks, 0..) |*track, i| {
        var stops = values;
        var kind: Motion.Kind = .scale;
        if (!legacy) {
            const op = try sequence(values.get(i));
            if (op.len() == 0) return error.InvalidMotion;
            kind = std.meta.stringToEnum(Motion.Kind, try string(op.get(0))) orelse return error.InvalidMotion;
            if (kind == .path_frame) {
                if (op.len() > 2) return error.InvalidMotion;
                const mode: Motion.Corner = if (op.len() == 1) .strict else std.meta.stringToEnum(Motion.Corner, try string(op.get(1))) orelse return error.InvalidFrameCorner;
                if (corner != null and corner.? != mode) return error.ConflictingFrameCorners;
                corner = mode;
                track.* = .{ .kind = kind, .first = buffer.keys.items.len, .len = 0 };
                continue;
            }
            if (op.len() != 2) return error.InvalidMotion;
            const operand = op.get(1);
            stops = types.sequence(operand) orelse {
                track.* = try compiler.append(buffer, kind, try operand.expressionOperand());
                continue;
            };
        }
        track.* = .{ .kind = kind, .first = buffer.keys.items.len, .len = stops.len() };
        for (try buffer.addKeys(stops.len()), 0..) |*key, j| {
            const pair = try sequence(stops.get(j));
            if (pair.len() != 2) return error.InvalidMotion;
            const v = if (legacy) try lengthPoints(pair.get(1)) else if (kind == .rotate) try angular(pair.get(1)) else try numeric(pair.get(1));
            key.* = .{ .t = try numeric(pair.get(0)), .value = v };
        }
    }
    const motion = Motion{ .tracks = tracks, .keys = buffer.keys.items, .tolerance = tolerance, .corner = corner orelse .strict };
    try motion.validate();
    return motion;
}

fn penSnapshotAllocationScenario(a: std.mem.Allocator) !void {
    var unused_library: typst.Library = undefined;
    var runtime = try Runtime.init(a, a, &unused_library, .{});
    defer runtime.deinit();
    const points = [_]g.Point{ .{ .x = -2, .y = -1 }, .{ .x = 2, .y = -1 }, .{ .x = 2, .y = 1 }, .{ .x = -2, .y = 1 } };
    const stops = [_]DisplayList.Color{ .black, .white };
    const grad = DisplayList.Gradient{ .linear = .{ .start = .zero, .end = .{ .x = 10, .y = 0 }, .colors = &stops } };
    const brush = try storePen(&runtime, .{ .paint = .{ .gradient = &grad }, .dash = &.{ 3, 2 }, .nib = .{ .polygon = &points } });
    const curve = try builtin_calls.invoke(&runtime, a, .path, &.{ .{ .vec2 = .zero }, .{ .vec2 = .{ .x = 20, .y = 10 } } });
    const item = try builtin_calls.invoke(&runtime, a, .draw, &.{ curve, brush });
    const host_value = runtime.host();
    const saved = try host_value.field(a, item, "pen");
    const replacement = try storePen(&runtime, .{});
    _ = try builtin_calls.invoke(&runtime, a, .object_style, &.{ item, .omitted, replacement });
    const pen = try conversions.penValue(&runtime, saved);
    try std.testing.expectEqualSlices(f64, &.{ 3, 2 }, pen.dash);
    try std.testing.expectEqualSlices(g.Point, &points, pen.nib.?.polygon);
    try std.testing.expectEqualSlices(DisplayList.Color, &stops, pen.paint.gradient.linear.colors);
    _ = try builtin_calls.invoke(&runtime, a, .draw, &.{ curve, saved });
}

test "queried pens retain dash nib and gradient snapshots after source style replacement across OOM" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, penSnapshotAllocationScenario, .{});
}

fn penSharingAndForkScenario(a: std.mem.Allocator) !void {
    const t = std.testing;
    const numeric_ops = @import("../numeric.zig");
    var library: typst.Library = undefined;
    var runtime = try Runtime.init(a, a, &library, .{});
    defer runtime.deinit();
    var cache: Runtime.StrokeCache = .{ .allocator = a, .budget = 4096 };
    defer cache.deinit();
    runtime.backends.stroke_cache = &cache;
    var dash = [_]f64{ 3, 2 };
    const first = try storePen(&runtime, .{ .dash = &dash });
    dash[0] = 8;
    const other = try storePen(&runtime, .{ .dash = &dash });
    const duplicate = try storePen(&runtime, .{ .dash = &.{ 3, 2 } });
    try t.expect(first.handle.index != duplicate.handle.index);
    try t.expectEqual(@as(?bool, true), try numeric_ops.primitiveEqual(first, first));
    try t.expectEqual(@as(?bool, false), try numeric_ops.primitiveEqual(first, duplicate));
    try t.expect(runtime.pens.items[0] == runtime.pens.items[2]);
    try t.expect(runtime.pens.items[0] != runtime.pens.items[1]);
    try t.expectEqual(@as(usize, 2), runtime.pen_styles.entries.count());
    {
        var child = try runtime.forkTask(.serial);
        defer child.deinit();
        try t.expect(child.backends.stroke_cache == null);
        try t.expect(child.pens.items[0] == runtime.pens.items[0]);
        const child_same = try storePen(&child, .{ .dash = &.{ 3, 2 } });
        const child_dup = try storePen(&child, .{ .dash = &.{ 3, 2 } });
        try t.expectEqual(@as(?bool, false), try numeric_ops.primitiveEqual(child_same, child_dup));
        try t.expect(child.pens.items[child_same.handle.index] == child.pens.items[child_dup.handle.index]);
        try t.expectEqual(@as(usize, 1), child.pen_styles.entries.count());
        try t.expectEqualSlices(f64, &.{ 8, 2 }, (try conversions.penValue(&child, other)).dash);
    }
    try t.expectEqualSlices(f64, &.{ 3, 2 }, (try conversions.penValue(&runtime, first)).dash);
    try t.expectEqual(@as(usize, 3), runtime.pens.items.len);
    try t.expectEqual(@as(usize, 2), runtime.pen_styles.entries.count());
}

test "distinct pen handles share immutable styles without borrowing scratch arrays" {
    try penSharingAndForkScenario(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, penSharingAndForkScenario, .{});
}
