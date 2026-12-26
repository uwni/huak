//! Static Huak type system: builtins, nominal structs, and single-layer optionals `T?`.
const std = @import("std");
const units = @import("drawing").units;
pub const Builtin = @import("builtin.zig").Builtin;

/// A non-optional value type: a builtin, a nominal struct, or an interned
/// function signature. Carrying this as the payload of `Type.optional` makes
/// nested `T??` unrepresentable.
pub const NonOptional = union(enum) {
    builtin: Builtin,
    nominal: u32,
    function_signature: u32,

    pub fn eql(a: NonOptional, b: NonOptional) bool {
        return switch (a) {
            .builtin => |left| switch (b) {
                .builtin => |right| left == right,
                .nominal, .function_signature => false,
            },
            .nominal => |left| switch (b) {
                .nominal => |right| left == right,
                .builtin, .function_signature => false,
            },
            .function_signature => |left| switch (b) {
                .function_signature => |right| left == right,
                .builtin, .nominal => false,
            },
        };
    }

    pub fn asType(self: NonOptional) Type {
        return switch (self) {
            .builtin => |b| .{ .builtin = b },
            .nominal => |index| .{ .nominal = index },
            .function_signature => |index| .{ .function_signature = index },
        };
    }

    fn isOptionalable(self: NonOptional) bool {
        return switch (self) {
            .builtin => |b| b != .any and b != .unit and b != .none,
            .nominal, .function_signature => true,
        };
    }
};

/// Structured Huak type: a builtin, a nominal struct, an interned function
/// signature, or a single-layer optional `T?`.
pub const Type = union(enum) {
    builtin: Builtin,
    nominal: u32,
    function_signature: u32,
    optional: NonOptional,

    pub const any: Type = .{ .builtin = .any };
    pub const unit: Type = .{ .builtin = .unit };
    pub const int: Type = .{ .builtin = .int };
    pub const number: Type = .{ .builtin = .number };
    pub const length: Type = .{ .builtin = .length };
    pub const angle: Type = .{ .builtin = .angle };
    pub const quantity: Type = .{ .builtin = .quantity };
    pub const scalar: Type = .{ .builtin = .scalar };
    pub const boolean: Type = .{ .builtin = .boolean };
    pub const string: Type = .{ .builtin = .string };
    pub const vec2: Type = .{ .builtin = .vec2 };
    pub const list: Type = .{ .builtin = .list };
    pub const path: Type = .{ .builtin = .path };
    pub const color: Type = .{ .builtin = .color };
    pub const pen: Type = .{ .builtin = .pen };
    pub const transform: Type = .{ .builtin = .transform };
    pub const solver: Type = .{ .builtin = .solver };
    pub const variable: Type = .{ .builtin = .variable };
    pub const linear: Type = .{ .builtin = .linear };
    pub const expr: Type = .{ .builtin = .expr };
    pub const relation: Type = .{ .builtin = .relation };
    pub const solution: Type = .{ .builtin = .solution };
    pub const text: Type = .{ .builtin = .text };
    pub const picture: Type = .{ .builtin = .picture };
    pub const dict: Type = .{ .builtin = .dict };
    pub const function: Type = .{ .builtin = .function };
    pub const measure: Type = .{ .builtin = .measure };
    pub const object: Type = .{ .builtin = .object };
    pub const vec3: Type = .{ .builtin = .vec3 };
    pub const vector: Type = .{ .builtin = .vector };
    pub const shape: Type = .{ .builtin = .shape };
    pub const path_or_shape: Type = .{ .builtin = .path_or_shape };
    pub const typst_module: Type = .{ .builtin = .typst_module };
    pub const anchor: Type = .{ .builtin = .anchor };
    pub const gradient: Type = .{ .builtin = .gradient };
    pub const paint: Type = .{ .builtin = .paint };
    pub const font_metrics: Type = .{ .builtin = .font_metrics };
    pub const clip: Type = .{ .builtin = .clip };
    pub const none: Type = .{ .builtin = .none };

    pub fn fromBuiltin(b: Builtin) Type {
        return .{ .builtin = b };
    }

    pub fn record(index: u32) Type {
        return .{ .nominal = index };
    }

    pub fn functionSignature(index: u32) Type {
        return .{ .function_signature = index };
    }

    pub fn optionalOf(self: Type) ?Type {
        const inner: NonOptional = switch (self) {
            .builtin => |b| .{ .builtin = b },
            .nominal => |index| .{ .nominal = index },
            .function_signature => |index| .{ .function_signature = index },
            .optional => return null,
        };
        if (!inner.isOptionalable()) return null;
        return .{ .optional = inner };
    }

    pub fn eql(a: Type, b: Type) bool {
        return switch (a) {
            .builtin => |left| switch (b) {
                .builtin => |right| left == right,
                else => false,
            },
            .nominal => |left| switch (b) {
                .nominal => |right| left == right,
                else => false,
            },
            .function_signature => |left| switch (b) {
                .function_signature => |right| left == right,
                else => false,
            },
            .optional => |left| switch (b) {
                .optional => |right| left.eql(right),
                else => false,
            },
        };
    }

    pub fn is(self: Type, b: Builtin) bool {
        return switch (self) {
            .builtin => |actual| actual == b,
            else => false,
        };
    }

    pub fn isCallable(self: Type) bool {
        return switch (self) {
            .builtin => |b| b == .function,
            .function_signature => true,
            else => false,
        };
    }

    pub fn builtinKind(self: Type) ?Builtin {
        return switch (self) {
            .builtin => |b| b,
            .nominal, .function_signature, .optional => null,
        };
    }

    pub fn isOptional(self: Type) bool {
        return self == .optional;
    }

    pub fn unwrap(self: Type) Type {
        return switch (self) {
            .optional => |inner| inner.asType(),
            else => self,
        };
    }

    pub fn recordIndex(self: Type) ?u32 {
        return switch (self) {
            .nominal => |index| index,
            else => null,
        };
    }

    pub fn functionIndex(self: Type) ?u32 {
        return switch (self) {
            .function_signature => |index| index,
            else => null,
        };
    }

    pub fn name(self: Type) []const u8 {
        return switch (self) {
            .builtin => |b| b.name(),
            .nominal => "struct",
            .function_signature => "function",
            .optional => |inner| switch (inner) {
                .builtin => |b| b.optionalName(),
                .nominal => "struct?",
                .function_signature => "function?",
            },
        };
    }

    pub fn parse(raw: []const u8) ?Type {
        return if (Builtin.parse(raw)) |b| .{ .builtin = b } else null;
    }

    pub fn fieldType(self: Type, field: []const u8) ?Type {
        return switch (self) {
            .builtin => |b| b.fieldType(field),
            .nominal, .function_signature, .optional => null,
        };
    }

    /// Exact runtime/compile-time assignability rule (single source of truth
    /// when no function-signature table is needed). Structural function
    /// subtyping lives in `function_types.acceptsType`.
    pub fn accepts(expected: Type, actual: Type) bool {
        if (expected.is(.any) or actual.is(.any)) return true;
        return switch (expected) {
            .optional => |exp| switch (actual) {
                .builtin => |act| act == .none or accepts(exp.asType(), .{ .builtin = act }),
                .nominal => |act| accepts(exp.asType(), .{ .nominal = act }),
                .function_signature => |act| accepts(exp.asType(), .{ .function_signature = act }),
                .optional => |act| accepts(exp.asType(), act.asType()),
            },
            .builtin => |exp| switch (actual) {
                .builtin => |act| exp.accepts(act),
                .function_signature => exp.accepts(.function),
                .nominal, .optional => false,
            },
            .nominal => |exp| switch (actual) {
                .nominal => |act| exp == act,
                .builtin, .function_signature, .optional => false,
            },
            .function_signature => |exp| switch (actual) {
                .function_signature => |act| exp == act,
                .builtin, .nominal, .optional => false,
            },
        };
    }

    /// Compile-time assignability: allows `object` (or `object?`) where `picture`
    /// (or `picture?`) is expected; the VM validates the concrete object kind.
    pub fn acceptsStatic(expected: Type, actual: Type) bool {
        if (accepts(expected, actual)) return true;
        return expected.unwrap().is(.picture) and actual.unwrap().is(.object) and (expected.isOptional() or !actual.isOptional());
    }

    /// Strictest shared non-optional supertype without unitless-to-quantity coercion.
    pub fn common(a: Type, b: Type) ?Type {
        if (a.eql(b)) return a;
        if (a.isCallable() and b.isCallable()) return .function;
        return switch (a) {
            .builtin => |left| switch (b) {
                .builtin => |right| if (left.common(right)) |merged| .{ .builtin = merged } else null,
                .nominal, .function_signature, .optional => null,
            },
            .nominal, .function_signature, .optional => null,
        };
    }

    /// Result type of `left ?? right`. Returns null if `left` is non-optional
    /// or the two operands cannot be combined.
    pub fn coalesce(left: Type, right: Type) ?Type {
        return switch (left) {
            .builtin => |b| switch (b) {
                .none => right,
                .any => .any,
                else => null,
            },
            .nominal, .function_signature => null,
            .optional => |inner| {
                if (right.is(.any)) return .any;
                if (right.is(.none)) return left;
                const base = common(inner.asType(), right.unwrap()) orelse return null;
                return if (right.isOptional()) base.optionalOf() orelse .any else base;
            },
        };
    }

    /// Least upper bound across control-flow, block, and worker-effect joins.
    pub fn join(a: Type, b: Type) Type {
        if (a.eql(b)) return a;
        if (a.is(.any) or b.is(.any)) return .any;
        if (a.is(.none)) return if (b.isOptional()) b else b.optionalOf() orelse .any;
        if (b.is(.none)) return if (a.isOptional()) a else a.optionalOf() orelse .any;
        const opt = a.isOptional() or b.isOptional();
        const left = a.unwrap();
        const right = b.unwrap();
        const merged = common(left, right) orelse if (left.isScalar() and right.isScalar()) Type.scalar else return .any;
        return if (opt) merged.optionalOf() orelse .any else merged;
    }

    /// Whether storing a value of `actual` into a slot of `expected` converts its representation.
    pub fn convertsOnStore(expected: Type, actual: Type) bool {
        if (actual.is(.none)) return false;
        const target = expected.unwrap();
        return (target.is(.number) and actual.is(.int)) or
            ((target.is(.length) or target.is(.angle)) and (actual.is(.int) or actual.is(.number)));
    }

    pub fn isVector(self: Type) bool {
        return switch (self) {
            .builtin => |b| b.isVector(),
            else => false,
        };
    }

    pub fn isScalar(self: Type) bool {
        return switch (self) {
            .builtin => |b| b.isScalar(),
            else => false,
        };
    }

    pub fn isObject(self: Type) bool {
        return switch (self) {
            .builtin => |b| b.isObject(),
            else => false,
        };
    }

    pub fn isTypstPassable(self: Type) bool {
        return switch (self) {
            .builtin => |b| b.isTypstPassable(),
            .nominal, .function_signature, .optional => false,
        };
    }

    pub fn isCliParameter(self: Type) bool {
        return switch (self) {
            .builtin => |b| b.isCliParameter(),
            .nominal, .function_signature, .optional => false,
        };
    }

    pub fn fromDimension(dimension: units.Dimension) Type {
        if (dimension.eql(.scalar)) return .number;
        if (dimension.eql(.distance)) return .length;
        if (dimension.eql(.rotation)) return .angle;
        return .quantity;
    }

    pub fn scalarDimension(self: Type) ?units.Dimension {
        return switch (self) {
            .builtin => |b| b.scalarDimension(),
            else => null,
        };
    }
};

test "algebraic types separate builtins, nominal structs, and single-layer optionals" {
    const first = Type.record(0);
    const second = Type.record(1);
    const opt_first = first.optionalOf().?;
    try std.testing.expectEqual(@as(?u32, 0), first.recordIndex());
    try std.testing.expectEqual(@as(?u32, 1), second.recordIndex());
    try std.testing.expect(Type.int.recordIndex() == null);
    try std.testing.expect(opt_first.recordIndex() == null);
    try std.testing.expect(opt_first.optionalOf() == null);
    try std.testing.expect(Type.any.optionalOf() == null);
    try std.testing.expect(Type.unit.optionalOf() == null);
    try std.testing.expect(Type.none.optionalOf() == null);
    try std.testing.expect(Type.accepts(first, first));
    try std.testing.expect(!Type.accepts(first, second));
    try std.testing.expect(Type.accepts(opt_first, first));
    try std.testing.expect(Type.accepts(opt_first, .none));
    try std.testing.expect(!Type.accepts(first, opt_first));
    try std.testing.expect(Type.acceptsStatic(Type.picture.optionalOf().?, Type.object.optionalOf().?));
    try std.testing.expect(!Type.acceptsStatic(.picture, Type.object.optionalOf().?));
    try std.testing.expect(Type.coalesce(Type.int.optionalOf().?, .number).?.eql(.number));
    try std.testing.expect(Type.coalesce(Type.length.optionalOf().?, .int) == null);
    try std.testing.expect(Type.join(.length, .none).eql(Type.length.optionalOf().?));
    try std.testing.expectEqualStrings("struct", first.name());
    try std.testing.expectEqualStrings("struct?", opt_first.name());
    try std.testing.expectEqualStrings("dict", Type.dict.name());
    try std.testing.expectEqualStrings("int?", Type.int.optionalOf().?.name());
}
