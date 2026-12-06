//! Values exchanged between the bytecode VM and the drawing runtime.
const std = @import("std");
const g = @import("../drawing/geometry.zig");
pub const units = @import("../drawing/units.zig");

pub const Type = enum(u32) {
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
    _,

    const record_base: u32 = 0x10000;
    const optional_bit: u32 = 0x8000_0000;

    pub fn canBeOptional(self: Type) bool {
        return !self.isOptional() and self != .any and self != .unit and self != .none;
    }

    pub fn optional(self: Type) Type {
        std.debug.assert(self.canBeOptional());
        return @fromBackingInt(@backingInt(self) | optional_bit);
    }

    pub fn isOptional(self: Type) bool {
        return (@backingInt(self) & optional_bit) != 0;
    }

    /// Strips the optional bit, returning non-optional types unchanged.
    pub fn unwrap(self: Type) Type {
        return @fromBackingInt(@backingInt(self) & ~optional_bit);
    }

    pub fn record(index: u32) Type {
        return @fromBackingInt(@intCast(record_base + index));
    }

    pub fn isRecord(self: Type) bool {
        return !self.isOptional() and @backingInt(self) >= record_base;
    }

    pub fn recordIndex(self: Type) ?u32 {
        return if (self.isRecord()) @backingInt(self) - record_base else null;
    }

    pub fn name(self: Type) []const u8 {
        return if (self.isOptional()) baseName(self.unwrap(), true) else baseName(self, false);
    }

    fn baseName(kind: Type, comptime is_optional: bool) []const u8 {
        const suffix = if (is_optional) "?" else "";
        if (kind == .path_or_shape) return if (is_optional) "(path | shape)?" else "path | shape";
        if (kind == .paint) return if (is_optional) "(color | gradient)?" else "color | gradient";
        if (kind == .typst_module) return "typ.module" ++ suffix;
        const info = @typeInfo(Type).@"enum";
        inline for (info.field_names, info.field_values) |field_name, value| {
            if (@backingInt(kind) == value) return field_name ++ suffix;
        }
        return if (kind.isRecord()) "struct" ++ suffix else "unknown" ++ suffix;
    }

    pub fn parse(text: []const u8) ?Type {
        if (std.mem.eql(u8, text, "vector") or std.mem.eql(u8, text, "path_or_shape") or std.mem.eql(u8, text, "paint") or std.mem.eql(u8, text, "typst_module") or std.mem.eql(u8, text, "none")) return null;
        if (std.mem.eql(u8, text, "typ.module")) return .typst_module;
        if (std.mem.eql(u8, text, "float") or std.mem.eql(u8, text, "numeric")) return .number;
        if (std.mem.eql(u8, text, "bool")) return .boolean;
        if (std.mem.eql(u8, text, "void")) return .unit;
        return std.meta.stringToEnum(Type, text);
    }

    /// Read-only native fields shared by type checking and worker analysis.
    pub fn fieldType(self: Type, field: []const u8) ?Type {
        const Field = struct { owner: Type, name: []const u8, kind: Type };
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

    pub fn accepts(expected: Type, actual: Type) bool {
        if (expected == .any or actual == .any) return true;
        if (expected.isOptional()) {
            if (actual == .none) return true;
            return Type.accepts(expected.unwrap(), actual.unwrap());
        }
        if (actual.isOptional() or actual == .none) return expected == .none and actual == .none;
        return expected == actual or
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

    /// Strictest shared non-optional supertype without unitless-to-quantity coercion.
    pub fn commonBase(a: Type, b: Type) ?Type {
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

    /// Whether storing a value of `actual` into a slot of `expected` converts its representation.
    pub fn convertsOnStore(expected: Type, actual: Type) bool {
        if (actual == .none) return false;
        const target = expected.unwrap();
        return (target == .number and actual == .int) or
            ((target == .length or target == .angle) and (actual == .int or actual == .number));
    }
    pub fn isVector(self: Type) bool {
        return self == .vec2 or self == .vec3;
    }
    pub fn isScalar(self: Type) bool {
        return switch (self) {
            .int, .number, .length, .angle, .quantity, .scalar => true,
            else => false,
        };
    }

    pub fn isObject(self: Type) bool {
        return self == .object or self == .picture;
    }
};

pub const Vec2 = struct {
    x: f64,
    y: f64,
    dimension: units.Dimension = .scalar,
    pub const zero: Vec2 = .{ .x = 0, .y = 0 };
    pub fn isFinite(self: Vec2) bool {
        return std.math.isFinite(self.x) and std.math.isFinite(self.y);
    }
    pub fn scale(self: Vec2, value: f64) Vec2 {
        return .{ .x = self.x * value, .y = self.y * value, .dimension = self.dimension };
    }
    pub fn component(self: Vec2, value: f64) Value {
        return fromQuantity(.{ .value = value, .dimension = self.dimension });
    }
    pub fn nativePoint(self: Vec2) units.Error!g.Point {
        if (!self.isFinite()) return error.NonFinite;
        if (self.dimension.eql(.scalar)) return .{ .x = self.x, .y = self.y };
        return .{ .x = try units.toPoints(.{ .value = self.x, .dimension = self.dimension }), .y = try units.toPoints(.{ .value = self.y, .dimension = self.dimension }) };
    }
    pub fn fromPoint(point: g.Point) Vec2 {
        return .{ .x = units.fromPoints(point.x).value, .y = units.fromPoints(point.y).value, .dimension = .distance };
    }
};

pub const Vec3 = struct {
    x: f64,
    y: f64,
    z: f64,
    dimension: units.Dimension = .scalar,

    pub fn isFinite(self: Vec3) bool {
        return std.math.isFinite(self.x) and std.math.isFinite(self.y) and std.math.isFinite(self.z);
    }
    pub fn scale(self: Vec3, factor: f64) Vec3 {
        return .{ .x = self.x * factor, .y = self.y * factor, .z = self.z * factor, .dimension = self.dimension };
    }
    pub fn component(self: Vec3, value: f64) Value {
        return fromQuantity(.{ .value = value, .dimension = self.dimension });
    }
    pub fn points(self: Vec3) units.Error![3]f64 {
        if (!self.isFinite()) return error.NonFinite;
        if (self.dimension.eql(.scalar)) return .{ self.x, self.y, self.z };
        var result: [3]f64 = undefined;
        for (&result, [3]f64{ self.x, self.y, self.z }) |*v, c| v.* = try units.toPoints(.{ .value = c, .dimension = self.dimension });
        return result;
    }
    pub fn fromPoints(values: [3]f64, dim: units.Dimension) !Vec3 {
        var v = values;
        for (&v) |*c| {
            if (!std.math.isFinite(c.*)) return error.NonFinite;
            if (dim.eql(.distance)) c.* = units.fromPoints(c.*).value;
        }
        return .{ .x = v[0], .y = v[1], .z = v[2], .dimension = dim };
    }
};

/// A drawing instance in a stable scene owner, valid for its execution lifetime.
/// Command storage can grow without changing this identity. No allocation is needed.
pub const Object = struct { owner: *const anyopaque, index: u32, kind: enum(u32) { object = @backingInt(Type.object), picture = @backingInt(Type.picture) } = .object };
pub const Handle = struct { kind: Type, index: usize };
/// Explicit partial application stores values, never a captured lexical scope.
pub const Function = union(enum) {
    bytecode: u32,
    native: u32,
    bound: *Bound,

    pub const Target = union(enum) { bytecode: u32, native: u32 };
    pub const Bound = struct {
        owner: ?*const Ownership = null,
        target: Target,
        arguments: []Value,
        names: []const ?[]const u8,
    };
    pub fn target(self: Function) Target {
        return switch (self) {
            .bytecode => |index| .{ .bytecode = index },
            .native => |index| .{ .native = index },
            .bound => |value| value.target,
        };
    }
};
/// Stable VM ownership identity. The byte gives each allocation a distinct address.
pub const Ownership = struct { marker: u8 = 0 };
/// One list value. Read-only views borrow their contents; mutable storage has
/// a stable execution owner and is shared by reference when the value is copied.
pub const List = union(enum) {
    view: []const Value,
    owned: *Owned,

    pub const Owned = struct {
        owner: ?*const Ownership = null,
        values: std.ArrayList(Value) = .empty,
    };

    pub fn items(self: List) []const Value {
        return switch (self) {
            .view => |values| values,
            .owned => |storage| storage.values.items,
        };
    }
};
/// Immutable templates have no owner. The VM copies their complete graph at
/// script ownership boundaries; runtime copies share the same mutable node.
pub const Dict = struct {
    owner: ?*const Ownership = null,
    entries: std.array_hash_map.String(Value) = .empty,
};
pub const Record = struct {
    owner: ?*const Ownership = null,
    kind: Type,
    fields: []Value,
};
pub const Value = union(enum) {
    unit,
    none,
    /// Compiler-only missing optional builtin slot. It must never escape into
    /// script data; unit remains an explicit, distinct argument value.
    omitted,
    int: i64,
    number: f64,
    quantity: units.Quantity,
    boolean: bool,
    string: []const u8,
    vec2: Vec2,
    vec3: Vec3,
    list: List,
    dict: *Dict,
    record: *Record,
    handle: Handle,
    function: Function,
    object: Object,

    pub fn vectorField(self: Value, name: []const u8) ?Value {
        switch (self) {
            inline .vec2, .vec3 => |v| {
                inline for (.{ "x", "y", "z" }) |axis| {
                    if (@hasField(@TypeOf(v), axis) and std.mem.eql(u8, name, axis))
                        return v.component(@field(v, axis));
                }
            },
            else => {},
        }
        return null;
    }

    pub fn valueType(self: Value) Type {
        return switch (self) {
            .unit => .unit,
            .none => .none,
            .omitted => .unit,
            .int => .int,
            .number => .number,
            .quantity => |q| if (q.dimension.eql(.distance)) .length else if (q.dimension.eql(.rotation)) .angle else .quantity,
            .boolean => .boolean,
            .string => .string,
            .vec2 => .vec2,
            .vec3 => .vec3,
            .list => .list,
            .dict => .dict,
            .record => |record_value| record_value.kind,
            .handle => |h| h.kind,
            .function => .function,
            .object => |object| @fromBackingInt(@backingInt(object.kind)),
        };
    }
};

/// Borrowed contiguous contents for native adapters and read-only consumers.
pub fn sequence(value: Value) ?[]const Value {
    return switch (value) {
        .list => |list| list.items(),
        else => null,
    };
}

/// Native adapters and Program constants borrow immutable list contents until
/// the VM gives the list execution-owned storage at a script ownership boundary.
pub fn listView(items: []const Value) Value {
    return .{ .list = .{ .view = items } };
}

test "list storage fits the existing geometry value payload" {
    try std.testing.expect(@sizeOf(Object) <= @sizeOf(Vec2));
    try std.testing.expect(@sizeOf(List) <= @sizeOf(Vec2));
    try std.testing.expect(@sizeOf(*Dict) <= @sizeOf(Vec2));
    try std.testing.expect(@sizeOf(*Record) <= @sizeOf(Vec2));
}

test "nominal struct types preserve builtin IDs and safe names" {
    try std.testing.expectEqual(@as(u32, 21), @backingInt(Type.picture));
    try std.testing.expectEqual(@as(u32, 22), @backingInt(Type.dict));
    const first = Type.record(0);
    const second = Type.record(1);
    try std.testing.expectEqual(@as(u32, 0x10000), @backingInt(first));
    try std.testing.expect(first.isRecord());
    try std.testing.expectEqual(@as(?u32, 1), second.recordIndex());
    try std.testing.expect(Type.int.recordIndex() == null);
    try std.testing.expect(Type.accepts(first, first));
    try std.testing.expect(!Type.accepts(first, second));
    try std.testing.expectEqualStrings("struct", first.name());
    try std.testing.expectEqualStrings("dict", Type.dict.name());
    try std.testing.expectEqualStrings("unknown", @as(Type, @fromBackingInt(@intCast(0xffff))).name());
}

pub fn fromQuantity(quantity: units.Quantity) Value {
    return if (quantity.dimension.eql(.scalar)) .{ .number = quantity.value } else .{ .quantity = quantity };
}
pub fn asQuantity(value: Value) error{TypeMismatch}!units.Quantity {
    return switch (value) {
        .int => |v| .{ .value = @floatFromInt(v) },
        .number => |v| .{ .value = v },
        .quantity => |v| v,
        else => error.TypeMismatch,
    };
}
