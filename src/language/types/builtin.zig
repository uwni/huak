//! Builtin Huak value and constraint types.
const std = @import("std");
const units = @import("drawing").units;
const Type = @import("kind.zig").Type;

pub const Builtin = enum(u8) {
    any,
    unit,
    int,
    number,
    length,
    angle,
    quantity,
    scalar,
    boolean,
    string,
    vec2,
    list,
    path,
    color,
    pen,
    transform,
    solver,
    variable,
    linear,
    solution,
    expr,
    relation,
    text,
    picture,
    dict,
    function,
    measure,
    object,
    vec3,
    /// Builtin argument constraint accepting either vector dimension.
    vector,
    shape,
    path_or_shape,
    /// A Typst module made from a typ.module[…] block, written typ.module.
    typst_module,
    /// Where a labeled element of typeset content lies.
    anchor,
    /// Color as a function of a spatial or centerline coordinate.
    gradient,
    /// Builtin argument constraint: what paints a fill or a stroke, a color
    /// or a gradient.
    paint,
    /// The metrics of the font that typ content starts in, from typ.metrics.
    font_metrics,
    /// An unplaced animation track value, committed to a picture's timeline.
    clip,
    /// Absence of a value, written `none`, assignable to any optional type `T?`.
    none,
    /// Input constraint for a scalar palette or a callable color law.
    list_or_function,

    pub fn name(self: Builtin) []const u8 {
        return switch (self) {
            .path_or_shape => "path | shape",
            .list_or_function => "list | function",
            .paint => "color | gradient",
            .typst_module => "typ.module",
            else => @tagName(self),
        };
    }

    pub fn optionalName(self: Builtin) []const u8 {
        if (self == .path_or_shape) return "(path | shape)?";
        if (self == .list_or_function) return "(list | function)?";
        if (self == .paint) return "(color | gradient)?";
        if (self == .typst_module) return "typ.module?";
        inline for (std.enums.values(Builtin)) |value| {
            if (self == value) return @tagName(value) ++ "?";
        }
        unreachable;
    }

    pub fn parse(raw: []const u8) ?Builtin {
        if (std.mem.eql(u8, raw, "typ.module")) return .typst_module;
        if (std.mem.eql(u8, raw, "float") or std.mem.eql(u8, raw, "numeric")) return .number;
        if (std.mem.eql(u8, raw, "bool")) return .boolean;
        if (std.mem.eql(u8, raw, "void")) return .unit;
        const kind = std.meta.stringToEnum(Builtin, raw) orelse return null;
        return switch (kind) {
            .vector, .path_or_shape, .list_or_function, .paint, .typst_module, .none => null,
            else => kind,
        };
    }

    pub fn isVector(self: Builtin) bool {
        return self == .vec2 or self == .vec3;
    }

    pub fn isScalar(self: Builtin) bool {
        return switch (self) {
            .int, .number, .length, .angle, .quantity, .scalar => true,
            else => false,
        };
    }

    pub fn isObject(self: Builtin) bool {
        return self == .object or self == .picture;
    }

    pub fn isTypstPassable(self: Builtin) bool {
        return switch (self) {
            .any, .scalar, .quantity, .int, .number, .boolean, .string, .length, .color, .typst_module => true,
            else => false,
        };
    }

    pub fn isCliParameter(self: Builtin) bool {
        return switch (self) {
            .int, .number, .boolean, .string, .length, .angle => true,
            else => false,
        };
    }

    pub fn scalarDimension(self: Builtin) ?units.Dimension {
        return switch (self) {
            .int, .number => .scalar,
            .length => .distance,
            .angle => .rotation,
            else => null,
        };
    }

    pub const Field = enum {
        color_r,
        color_g,
        color_b,
        color_a,
        shape_kind,
        shape_arguments,
        vec2_x,
        vec2_y,
        vec3_x,
        vec3_y,
        vec3_z,
        text_width,
        text_height,
        text_baseline,
        text_anchors,
        anchor_position,
        anchor_min,
        anchor_max,
        anchor_center,
        font_metrics_size,
        font_metrics_x_height,
        font_metrics_cap_height,
        font_metrics_ascender,
        font_metrics_descender,
        picture_width,
        picture_height,
        object_kind,
        object_paths,
        object_children,
        object_animated,
        object_visible,
        object_transform,
        object_parent,
        object_fill,
        object_pen,
        pen_paint,
        pen_uses_source,
        solution_status,
        solution_rank,
        measure_length,
        measure_contours,
        measure_curves,
    };

    pub const FieldSpec = struct { id: Field, owner: Builtin, name: []const u8, kind: Type };

    /// Read-only native fields shared by type checking, worker analysis, and runtime dispatch.
    pub fn lookupField(self: Builtin, field: []const u8) ?FieldSpec {
        const fields = [_]FieldSpec{
            .{ .id = .color_r, .owner = .color, .name = "r", .kind = .number },
            .{ .id = .color_g, .owner = .color, .name = "g", .kind = .number },
            .{ .id = .color_b, .owner = .color, .name = "b", .kind = .number },
            .{ .id = .color_a, .owner = .color, .name = "a", .kind = .number },
            .{ .id = .shape_kind, .owner = .shape, .name = "kind", .kind = .string },
            .{ .id = .shape_arguments, .owner = .shape, .name = "arguments", .kind = .list },
            .{ .id = .vec2_x, .owner = .vec2, .name = "x", .kind = .scalar },
            .{ .id = .vec2_y, .owner = .vec2, .name = "y", .kind = .scalar },
            .{ .id = .vec3_x, .owner = .vec3, .name = "x", .kind = .scalar },
            .{ .id = .vec3_y, .owner = .vec3, .name = "y", .kind = .scalar },
            .{ .id = .vec3_z, .owner = .vec3, .name = "z", .kind = .scalar },
            .{ .id = .text_width, .owner = .text, .name = "width", .kind = .length },
            .{ .id = .text_height, .owner = .text, .name = "height", .kind = .length },
            .{ .id = .text_baseline, .owner = .text, .name = "baseline", .kind = .length },
            .{ .id = .text_anchors, .owner = .text, .name = "anchors", .kind = .dict },
            .{ .id = .anchor_position, .owner = .anchor, .name = "position", .kind = .vec2 },
            .{ .id = .anchor_min, .owner = .anchor, .name = "min", .kind = .vec2 },
            .{ .id = .anchor_max, .owner = .anchor, .name = "max", .kind = .vec2 },
            .{ .id = .anchor_center, .owner = .anchor, .name = "center", .kind = .vec2 },
            .{ .id = .font_metrics_size, .owner = .font_metrics, .name = "size", .kind = .length },
            .{ .id = .font_metrics_x_height, .owner = .font_metrics, .name = "x_height", .kind = .length },
            .{ .id = .font_metrics_cap_height, .owner = .font_metrics, .name = "cap_height", .kind = .length },
            .{ .id = .font_metrics_ascender, .owner = .font_metrics, .name = "ascender", .kind = .length },
            .{ .id = .font_metrics_descender, .owner = .font_metrics, .name = "descender", .kind = .length },
            .{ .id = .picture_width, .owner = .picture, .name = "width", .kind = .length },
            .{ .id = .picture_height, .owner = .picture, .name = "height", .kind = .length },
            .{ .id = .object_kind, .owner = .object, .name = "kind", .kind = .string },
            .{ .id = .object_paths, .owner = .object, .name = "paths", .kind = .list },
            .{ .id = .object_children, .owner = .object, .name = "children", .kind = .list },
            .{ .id = .object_animated, .owner = .object, .name = "animated", .kind = .boolean },
            .{ .id = .object_visible, .owner = .object, .name = "visible", .kind = .boolean },
            .{ .id = .object_transform, .owner = .object, .name = "transform", .kind = .transform },
            .{ .id = .object_parent, .owner = .object, .name = "parent", .kind = .any },
            .{ .id = .object_fill, .owner = .object, .name = "fill", .kind = .any },
            .{ .id = .object_pen, .owner = .object, .name = "pen", .kind = .any },
            .{ .id = .pen_paint, .owner = .pen, .name = "paint", .kind = .any },
            .{ .id = .pen_uses_source, .owner = .pen, .name = "uses_source", .kind = .boolean },
            .{ .id = .solution_status, .owner = .solution, .name = "status", .kind = .string },
            .{ .id = .solution_rank, .owner = .solution, .name = "rank", .kind = .int },
            .{ .id = .measure_length, .owner = .measure, .name = "length", .kind = .length },
            .{ .id = .measure_contours, .owner = .measure, .name = "contours", .kind = .int },
            .{ .id = .measure_curves, .owner = .measure, .name = "curves", .kind = .list },
        };
        for (fields) |entry| if ((self == entry.owner or (self == .picture and entry.owner == .object)) and std.mem.eql(u8, field, entry.name)) return entry;
        return null;
    }

    pub fn fieldType(self: Builtin, field: []const u8) ?Type {
        return if (self.lookupField(field)) |spec| spec.kind else null;
    }

    pub fn accepts(expected: Builtin, actual: Builtin) bool {
        return expected == .any or actual == .any or expected == actual or
            (expected == .vector and actual.isVector()) or
            (expected == .list_or_function and (actual == .list or actual == .function)) or
            (expected == .path_or_shape and (actual == .path or actual == .shape)) or
            (actual == .path_or_shape and (expected == .path or expected == .shape)) or
            (expected == .paint and (actual == .color or actual == .gradient)) or
            (actual == .paint and (expected == .color or expected == .gradient)) or
            (expected == .object and actual == .picture) or
            (expected == .number and actual == .int) or
            (expected == .scalar and actual.isScalar()) or
            (actual == .scalar and expected.isScalar()) or
            (expected == .quantity and (actual == .length or actual == .angle)) or
            ((expected == .length or expected == .angle) and (actual == .number or actual == .int));
    }

    pub fn common(a: Builtin, b: Builtin) ?Builtin {
        if (a == b) return a;
        if ((a == .number and b == .int) or (a == .int and b == .number)) return .number;
        if ((a == .object and b == .picture) or (a == .picture and b == .object)) return .object;
        if (a == .path_or_shape and (b == .path or b == .shape)) return .path_or_shape;
        if (b == .path_or_shape and (a == .path or a == .shape)) return .path_or_shape;
        if (a == .paint and (b == .color or b == .gradient)) return .paint;
        if (b == .paint and (a == .color or a == .gradient)) return .paint;
        if (a == .quantity and (b == .length or b == .angle)) return .quantity;
        if (b == .quantity and (a == .length or a == .angle)) return .quantity;
        if (a == .scalar and b.isScalar()) return .scalar;
        if (b == .scalar and a.isScalar()) return .scalar;
        return null;
    }
};
