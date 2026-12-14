//! Reading a field of a native value: the host field callback.
const std = @import("std");
const g = @import("../../drawing/geometry.zig");
const Path = @import("../../drawing/path/Path.zig");
const types = @import("../types.zig");
const renderer = @import("../../render/root.zig");
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const conversions = @import("conversions.zig");
const typeset_text = @import("typeset_text.zig");
const object_handles = @import("object_handles.zig");
const outlines = @import("outlines.zig");
const transforms = @import("transforms.zig");
const pen = @import("pen.zig");
const from = Runtime.from;
const lengthResult = conversions.lengthResult;
const checkedIndex = conversions.checkedIndex;
const objectHandle = object_handles.objectHandle;

pub fn field(ctx: ?*anyopaque, allocator: std.mem.Allocator, object: Value, name: []const u8) !Value {
    const self = from(ctx);
    if (self.outputs_taken) return error.InvalidState;
    const owner = object.valueType().builtinKind() orelse return error.UnknownField;
    const spec = owner.lookupField(name) orelse return error.UnknownField;
    return switch (spec.id) {
        .vec2_x, .vec2_y, .vec3_x, .vec3_y, .vec3_z => error.UnknownField,
        .shape_kind => .{ .string = @tagName((try self.model(object)).kind) },
        .shape_arguments => types.listView((try self.model(object)).arguments),
        .path_linear_axis => {
            const axis = Path.contours.linearAxis(try self.path(object)) orelse return .{ .boolean = false };
            return types.listView(try allocator.dupe(Value, &.{ .{ .vec2 = types.Vec2.fromPoint(axis[0]) }, .{ .vec2 = types.Vec2.fromPoint(axis[1]) } }));
        },
        .color_r, .color_g, .color_b, .color_a => {
            const rgba = try conversions.color(self, object);
            return .{ .number = switch (spec.id) {
                .color_r => rgba.r,
                .color_g => rgba.g,
                .color_b => rgba.b,
                .color_a => rgba.a,
                else => unreachable,
            } };
        },
        .pen_paint => conversions.paintResult(self, (try conversions.penValue(self, object)).paint),
        .text_width, .text_height, .text_baseline => {
            const metrics = (try conversions.textValue(self, object)).metrics;
            return lengthResult(switch (spec.id) {
                .text_width => metrics.width,
                .text_height => metrics.height,
                .text_baseline => metrics.baseline,
                else => unreachable,
            });
        },
        .text_anchors => typeset_text.textAnchors(self, object),
        .anchor_position, .anchor_min, .anchor_max, .anchor_center => {
            const anchor = self.anchors.items[try checkedIndex(object, .anchor, self.anchors.items.len)];
            const point_: g.Point = switch (spec.id) {
                .anchor_position => anchor.position,
                .anchor_min => anchor.min,
                .anchor_max => anchor.max,
                .anchor_center => anchor.min.add(anchor.max).scale(0.5),
                else => unreachable,
            };
            return .{ .vec2 = types.Vec2.fromPoint(point_) };
        },
        .font_metrics_size, .font_metrics_x_height, .font_metrics_cap_height, .font_metrics_ascender, .font_metrics_descender => {
            const metrics = self.font_metrics.items[try checkedIndex(object, .font_metrics, self.font_metrics.items.len)];
            return lengthResult(switch (spec.id) {
                .font_metrics_size => metrics.size,
                .font_metrics_x_height => metrics.x_height,
                .font_metrics_cap_height => metrics.cap_height,
                .font_metrics_ascender => metrics.ascender,
                .font_metrics_descender => metrics.descender,
                else => unreachable,
            });
        },
        .solution_status, .solution_rank => {
            const solved = self.solutions.items[try checkedIndex(object, .solution, self.solutions.items.len)].solution;
            return if (spec.id == .solution_status) .{ .string = @tagName(solved.status) } else .{ .int = @intCast(solved.rank) };
        },
        .picture_width, .picture_height => {
            const instance = try object_handles.objectValue(self, object, false);
            const settings = try instance.owner.scene.settings(instance.index);
            const size = settings.size orelse size: {
                var selected = try object_handles.objectSnapshot(self, object, false);
                defer selected.deinit();
                const viewport = try renderer.viewport(&selected.picture, null, self.frames.items);
                break :size viewport.max.sub(viewport.min);
            };
            return lengthResult(if (spec.id == .picture_width) size.x else size.y);
        },
        .object_paths => {
            _ = try object_handles.objectValue(self, object, false);
            return outlines.rawPaths(self, allocator, object);
        },
        .object_visible => {
            const instance = try object_handles.objectValue(self, object, false);
            return .{ .boolean = try instance.owner.scene.isVisible(instance.index) };
        },
        .object_parent => {
            const instance = try object_handles.objectValue(self, object, false);
            return if (try instance.owner.scene.parentObject(instance.index)) |parent| objectHandle(parent) else .{ .boolean = false };
        },
        .object_children => {
            const instance = try object_handles.objectValue(self, object, false);
            var iterator = try instance.owner.scene.children(instance.index);
            var values: std.ArrayList(Value) = .empty;
            errdefer values.deinit(allocator);
            while (iterator.next()) |child| try values.append(allocator, objectHandle(child));
            return types.listView(try values.toOwnedSlice(allocator));
        },
        .object_transform => {
            const instance = try object_handles.objectValue(self, object, false);
            const command = try instance.owner.scene.getNode(instance.index);
            return transforms.transformResult(self, switch (command.*) {
                .path => |draw| draw.transform,
                .label => |label| label.transform,
                .picture => |group| group.transform,
            }, 1);
        },
        .object_fill, .object_pen => {
            const instance = try object_handles.objectValue(self, object, false);
            const command = try instance.owner.scene.getNode(instance.index);
            if (command.* != .path) return error.ExpectedPathObject;
            if (spec.id == .object_fill) return if (command.path.style.fill) |value| conversions.paintResult(self, value) else .{ .boolean = false };
            return pen.storePen(self, command.path.style.pen orelse return .{ .boolean = false });
        },
        .object_animated => .{ .boolean = object_handles.hasAnimation(try object_handles.objectValue(self, object, false)) },
        .object_kind => {
            const instance = try object_handles.objectValue(self, object, false);
            return .{ .string = switch ((try instance.owner.scene.getNode(instance.index)).*) {
                .path => "path",
                .label => "text",
                .picture => "picture",
            } };
        },
        .measure_length => lengthResult(self.measures.items[try checkedIndex(object, .measure, self.measures.items.len)].length),
        .measure_contours => .{ .int = @intCast(self.measures.items[try checkedIndex(object, .measure, self.measures.items.len)].contours.len) },
        .measure_curves => {
            const measure = self.measures.items[try checkedIndex(object, .measure, self.measures.items.len)];
            const curves = try allocator.alloc(Value, measure.curves.len);
            for (curves, measure.curves) |*value, span| {
                const curve = span.toCubic();
                const points = try allocator.alloc(Value, 4);
                for (points, [_]g.Point{ curve.p0, curve.p1, curve.p2, curve.p3 }) |*point_, point_value| point_.* = .{ .vec2 = types.Vec2.fromPoint(point_value) };
                value.* = types.listView(points);
            }
            return types.listView(curves);
        },
    };
}
