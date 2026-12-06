//! Builtin Huak value and constraint types.
const std = @import("std");
const units = @import("../../drawing/units.zig");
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
    /// Colors that vary over the plane: a paint for fills and strokes.
    gradient,
    /// Builtin argument constraint: what paints a fill or a stroke, a color
    /// or a gradient.
    paint,
    /// The metrics of the font that typ content starts in, from typ.metrics.
    font_metrics,
    /// Absence of a value, written `none`, assignable to any optional type `T?`.
    none,

    pub fn name(self: Builtin) []const u8 {
        return switch (self) {
            .path_or_shape => "path | shape",
            .paint => "color | gradient",
            .typst_module => "typ.module",
            else => @tagName(self),
        };
    }

    pub fn optionalName(self: Builtin) []const u8 {
        if (self == .path_or_shape) return "(path | shape)?";
        if (self == .paint) return "(color | gradient)?";
        if (self == .typst_module) return "typ.module?";
        inline for (std.enums.values(Builtin)) |value| {
            if (self == value) return @tagName(value) ++ "?";
        }
        unreachable;
    }

    pub fn parse(raw: []const u8) ?Builtin {
        if (std.mem.eql(u8, raw, "vector") or std.mem.eql(u8, raw, "path_or_shape") or std.mem.eql(u8, raw, "paint") or std.mem.eql(u8, raw, "typst_module") or std.mem.eql(u8, raw, "none")) return null;
        if (std.mem.eql(u8, raw, "typ.module")) return .typst_module;
        if (std.mem.eql(u8, raw, "float") or std.mem.eql(u8, raw, "numeric")) return .number;
        if (std.mem.eql(u8, raw, "bool")) return .boolean;
        if (std.mem.eql(u8, raw, "void")) return .unit;
        return std.meta.stringToEnum(Builtin, raw);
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

    pub fn scalarDimension(self: Builtin) ?units.Dimension {
        return switch (self) {
            .int, .number => .scalar,
            .length => .distance,
            .angle => .rotation,
            else => null,
        };
    }

    /// Read-only native fields shared by type checking and worker analysis.
    pub fn fieldType(self: Builtin, field: []const u8) ?Type {
        const Field = struct { owner: Builtin, name: []const u8, kind: Type };
        const fields = [_]Field{
            .{ .owner = .path, .name = "linear_axis", .kind = .any },
            .{ .owner = .color, .name = "r", .kind = .number },
            .{ .owner = .color, .name = "g", .kind = .number },
            .{ .owner = .color, .name = "b", .kind = .number },
            .{ .owner = .color, .name = "a", .kind = .number },
            .{ .owner = .shape, .name = "kind", .kind = .string },
            .{ .owner = .shape, .name = "arguments", .kind = .list },
            .{ .owner = .vec2, .name = "x", .kind = .scalar },
            .{ .owner = .vec2, .name = "y", .kind = .scalar },
            .{ .owner = .vec3, .name = "x", .kind = .scalar },
            .{ .owner = .vec3, .name = "y", .kind = .scalar },
            .{ .owner = .vec3, .name = "z", .kind = .scalar },
            .{ .owner = .text, .name = "width", .kind = .length },
            .{ .owner = .text, .name = "height", .kind = .length },
            .{ .owner = .text, .name = "baseline", .kind = .length },
            .{ .owner = .text, .name = "anchors", .kind = .dict },
            .{ .owner = .anchor, .name = "position", .kind = .vec2 },
            .{ .owner = .anchor, .name = "min", .kind = .vec2 },
            .{ .owner = .anchor, .name = "max", .kind = .vec2 },
            .{ .owner = .anchor, .name = "center", .kind = .vec2 },
            .{ .owner = .font_metrics, .name = "size", .kind = .length },
            .{ .owner = .font_metrics, .name = "x_height", .kind = .length },
            .{ .owner = .font_metrics, .name = "cap_height", .kind = .length },
            .{ .owner = .font_metrics, .name = "ascender", .kind = .length },
            .{ .owner = .font_metrics, .name = "descender", .kind = .length },
            .{ .owner = .picture, .name = "width", .kind = .length },
            .{ .owner = .picture, .name = "height", .kind = .length },
            .{ .owner = .object, .name = "kind", .kind = .string },
            .{ .owner = .object, .name = "paths", .kind = .list },
            .{ .owner = .object, .name = "children", .kind = .list },
            .{ .owner = .object, .name = "animated", .kind = .boolean },
            .{ .owner = .object, .name = "visible", .kind = .boolean },
            .{ .owner = .object, .name = "transform", .kind = .transform },
            .{ .owner = .object, .name = "parent", .kind = .any },
            .{ .owner = .object, .name = "fill", .kind = .any },
            .{ .owner = .object, .name = "pen", .kind = .any },
            .{ .owner = .pen, .name = "paint", .kind = .any },
            .{ .owner = .solution, .name = "status", .kind = .string },
            .{ .owner = .solution, .name = "rank", .kind = .int },
            .{ .owner = .measure, .name = "length", .kind = .length },
            .{ .owner = .measure, .name = "contours", .kind = .int },
            .{ .owner = .measure, .name = "curves", .kind = .list },
        };
        for (fields) |entry| if ((self == entry.owner or (self == .picture and entry.owner == .object)) and std.mem.eql(u8, field, entry.name)) return entry.kind;
        return null;
    }

    pub fn accepts(expected: Builtin, actual: Builtin) bool {
        return expected == .any or actual == .any or expected == actual or
            (expected == .vector and actual.isVector()) or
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
