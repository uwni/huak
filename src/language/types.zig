//! Values exchanged between the bytecode VM and the drawing runtime.
const std = @import("std");
const g = @import("drawing").geometry;
pub const units = @import("drawing").units;
const kind = @import("types/kind.zig");

pub const Builtin = kind.Builtin;
pub const NonOptional = kind.NonOptional;
pub const Type = kind.Type;

/// A supplied argument addresses a fixed parameter or a variadic element.
/// Only native signatures use an omitted marker. A bytecode default fills
/// its slot with a real value before the function body starts.
pub const ParameterSlot = struct {
    kind: Type,
    allows_omitted: bool,

    pub fn resolve(fixed: []const Type, variadic: ?Type, native_minimum: ?usize, index: usize) ?ParameterSlot {
        const expected = if (index < fixed.len) fixed[index] else variadic orelse return null;
        return .{
            .kind = expected,
            .allows_omitted = if (native_minimum) |required| index >= required else false,
        };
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
pub const Object = struct { owner: *const anyopaque, index: u32, kind: enum(u8) { object, picture } = .object };
pub const Handle = struct {
    kind: Builtin,
    index: usize,
    /// Expression IDs carry the program identity even through lists and
    /// bound arguments. Other registries use their original local indices.
    owner: u32 = 0,

    pub fn eql(a: Handle, b: Handle) bool {
        return a.kind == b.kind and a.index == b.index and a.owner == b.owner;
    }

    /// The receiving program validates the owner, index and scalar/relationship kind.
    pub fn expressionId(self: Handle) !@import("drawing").expr.Id {
        if (self.kind != .expr and self.kind != .relation) return error.TypeMismatch;
        return .{ .owner = self.owner, .index = std.math.cast(u32, self.index) orelse return error.InvalidExpression };
    }
};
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
/// Preloaded nodes remain writable by the preparing VM. Only nodes
/// created after entry carry the current execution's validation proof.
pub const Ownership = struct {
    prepared: ?*const Ownership = null,

    pub fn owns(self: *const Ownership, owner: ?*const Ownership) bool {
        const id = owner orelse return false;
        return id == self or id == self.prepared;
    }
};
/// One list value. Read-only views borrow slices of Values; read-only
/// templates hold immutable columnar storage; mutable storage has a stable
/// execution owner and is shared by reference when the value is copied.
pub const List = union(enum) {
    view: []const Value,
    template: *const Storage,
    owned: *Owned,

    pub const Storage = @import("types/ListStorage.zig");
    pub const Owned = struct {
        owner: ?*const Ownership = null,
        values: Storage = .{},
    };

    pub fn len(self: List) usize {
        return switch (self) {
            .view => |values| values.len,
            .template => |stored| stored.len(),
            .owned => |owned| owned.values.len(),
        };
    }

    pub fn get(self: List, index: usize) Value {
        return switch (self) {
            .view => |values| values[index],
            .template => |stored| stored.get(index),
            .owned => |owned| owned.values.get(index),
        };
    }

    /// Borrow columnar storage when this list is backed by `List.Storage`.
    pub fn storage(self: List) ?*const Storage {
        return switch (self) {
            .view => null,
            .template => |stored| stored,
            .owned => |owned| &owned.values,
        };
    }

    /// Graph identity is independent of growth and representation changes.
    pub fn address(self: List) usize {
        return switch (self) {
            .view => |values| @intFromPtr(values.ptr),
            .template => |stored| @intFromPtr(stored),
            .owned => |owned| @intFromPtr(owned),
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

    pub fn expressionOperand(self: Value) !@import("drawing").expr.Operand {
        return switch (self) {
            .int => |i| .{ .integer = i },
            .number => |x| .{ .quantity = .{ .value = x } },
            .quantity => |q| .{ .quantity = q },
            .handle => |h| if (h.kind == .expr) .{ .ref = try h.expressionId() } else error.TypeMismatch,
            else => error.TypeMismatch,
        };
    }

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

    /// The native layout boundary accepts lengths in points and both
    /// runtime representations of a dimensionless float.
    pub const TypstInput = union(enum) {
        int: i64,
        number: f64,
        points: f64,
        boolean: bool,
        string: []const u8,
        color: usize,
        module: usize,
    };

    /// Adapters interpreting a scalar use the same representation as
    /// arithmetic results. The caller keeps its original tag and payload.
    pub fn canonicalScalar(self: Value) Value {
        return if (self == .quantity) fromQuantity(self.quantity) else self;
    }

    pub fn typstInput(self: Value) ?TypstInput {
        return switch (self.canonicalScalar()) {
            .int => |n| .{ .int = n },
            .boolean => |b| .{ .boolean = b },
            .number => |n| if (std.math.isFinite(n)) .{ .number = n } else null,
            .quantity => |q| .{ .points = units.toPoints(q) catch return null },
            .string => |s| if (std.unicode.utf8ValidateSlice(s)) .{ .string = s } else null,
            .handle => |h| switch (h.kind) {
                .color => .{ .color = h.index },
                .typst_module => .{ .module = h.index },
                else => null,
            },
            else => null,
        };
    }

    pub fn isTypstPassable(self: Value) bool {
        return self.typstInput() != null;
    }

    pub fn valueType(self: Value) Type {
        return switch (self) {
            .unit => .unit,
            .none => .none,
            .omitted => .unit,
            .int => .int,
            .number => .number,
            .quantity => |q| Type.fromDimension(q.dimension),
            .boolean => .boolean,
            .string => .string,
            .vec2 => .vec2,
            .vec3 => .vec3,
            .list => .list,
            .dict => .dict,
            .record => |record_value| record_value.kind,
            .handle => |h| Type.fromBuiltin(h.kind),
            .function => .function,
            .object => |object| switch (object.kind) {
                .object => .object,
                .picture => .picture,
            },
        };
    }
};

/// Read the underlying list directly, including homogeneous storage.
pub fn sequence(value: Value) ?List {
    return switch (value) {
        .list => |list| list,
        else => null,
    };
}

/// Native adapters and Program constants borrow immutable list contents until
/// the VM gives the list execution-owned storage at a script ownership boundary.
pub fn listView(items: []const Value) Value {
    return .{ .list = .{ .view = items } };
}

/// Store immutable columnar list storage in a Program arena. The VM clones
/// templates at script ownership boundaries and never mutates them in place.
pub fn templateList(arena: std.mem.Allocator, values: List.Storage) !Value {
    var copy = values;
    if (copy.len() == 0) {
        copy.deinit(arena);
        return listView(&.{});
    }
    const stored = try arena.create(List.Storage);
    stored.* = copy;
    return .{ .list = .{ .template = stored } };
}

/// Transfer a fresh allocation in the Host result arena to a list node.
/// The VM claims this storage after validating the complete graph.
pub fn ownedList(arena: std.mem.Allocator, comptime tag: ?std.meta.Tag(Value), items: []List.Storage.Payload(tag)) !Value {
    const list = try arena.create(List.Owned);
    list.* = .{ .values = .fromOwnedSlice(tag, items) };
    return .{ .list = .{ .owned = list } };
}

pub fn fromQuantity(quantity: units.Quantity) Value {
    return if (quantity.dimension.eql(.scalar)) .{ .number = quantity.value } else .{ .quantity = quantity };
}
/// A native consumer needs the magnitude. The original tag is observable
/// through script operators and callbacks and must survive in its slot.
pub fn asNumber(value: Value) error{TypeMismatch}!f64 {
    const q = try asQuantity(value);
    if (!q.dimension.eql(.scalar)) return error.TypeMismatch;
    return q.value;
}

pub fn asQuantity(value: Value) error{TypeMismatch}!units.Quantity {
    return switch (value) {
        inline .int, .number, .quantity => |v| scalarQuantity(v),
        else => error.TypeMismatch,
    };
}

pub fn scalarQuantity(x: anytype) units.Quantity {
    return switch (@TypeOf(x)) {
        i64 => .{ .value = @floatFromInt(x) },
        f64 => .{ .value = x },
        units.Quantity => x,
        else => @compileError("expected a scalar"),
    };
}

test "list storage fits the existing geometry value payload" {
    _ = List.Storage;
    try std.testing.expect(@sizeOf(Object) <= @sizeOf(Vec2));
    try std.testing.expect(@sizeOf(List) <= @sizeOf(Vec2));
    try std.testing.expect(@sizeOf(*Dict) <= @sizeOf(Vec2));
    try std.testing.expect(@sizeOf(*Record) <= @sizeOf(Vec2));
    _ = kind;
}
