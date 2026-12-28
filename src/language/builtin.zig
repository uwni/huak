//! Builtin names and signatures shared by the compiler and native runtime.
const std = @import("std");
const Type = @import("types.zig").Type;
const ParameterSlot = @import("types.zig").ParameterSlot;
const Value = @import("types.zig").Value;
const Unary = @import("types.zig").units.Unary;

/// Native API ownership. These namespaces do not load source standard modules.
pub const Namespace = enum {
    math,
    geometry,
    projection,
    color,
    gradient,
    pen,
    transform,
    picture,
    object,
    text,
    animation,
    solver,
    expr,

    pub fn parse(value: []const u8) ?Namespace {
        return std.meta.stringToEnum(Namespace, value);
    }

    pub fn name(self: Namespace) []const u8 {
        return @tagName(self);
    }

    pub fn moduleName(self: Namespace) []const u8 {
        inline for (std.enums.values(Namespace)) |namespace| {
            if (self == namespace) return "<native:" ++ @tagName(namespace) ++ ">";
        }
        unreachable;
    }
};

/// The builtin tables, by domain. A table is named after its namespace
/// (`prelude` for builtins outside every namespace) and declared in exactly
/// one of these files; the table an entry is in is its namespace.
const domains = .{ @import("builtin/values.zig"), @import("builtin/geometry.zig"), @import("builtin/drawing.zig") };

/// The prelude, then each namespace in declaration order.
const order = order: {
    const namespaces = std.enums.values(Namespace);
    var result: [1 + namespaces.len]?Namespace = undefined;
    result[0] = null;
    for (namespaces, 1..) |namespace, index| result[index] = namespace;
    break :order result;
};

fn tableName(comptime namespace: ?Namespace) [:0]const u8 {
    return if (namespace) |value| @tagName(value) else "prelude";
}

fn Domain(comptime namespace: ?Namespace) type {
    var Found: ?type = null;
    inline for (domains) |domain| if (@hasDecl(domain, tableName(namespace))) {
        if (Found != null) @compileError("two builtin tables named " ++ tableName(namespace));
        Found = domain;
    };
    return Found orelse @compileError("no builtin table named " ++ tableName(namespace));
}

fn table(comptime namespace: ?Namespace) @TypeOf(@field(Domain(namespace), tableName(namespace))) {
    return @field(Domain(namespace), tableName(namespace));
}

/// Entry names in table order: the order of `Id` and `signatures`.
const entry_names = collect: {
    @setEvalBranchQuota(10000);
    var count = 0;
    for (order) |namespace| count += @typeInfo(@TypeOf(table(namespace))).@"struct".field_names.len;
    var result: [count][:0]const u8 = undefined;
    var index = 0;
    for (order) |namespace| for (@typeInfo(@TypeOf(table(namespace))).@"struct".field_names) |name| {
        result[index] = name;
        index += 1;
    };
    break :collect result;
};

pub const Id = @Enum(std.math.IntFittingRange(0, entry_names.len - 1), .exhaustive, &entry_names, &std.simd.iota(std.math.IntFittingRange(0, entry_names.len - 1), entry_names.len));
pub const Signature = struct {
    id: Id,
    name: []const u8,
    args: []const Type,
    /// Fixed positional parameters: `args[0..positional_count]`.
    /// Optional named-only parameters: `args[positional_count..args.len]`.
    positional_count: usize,
    minimum: usize,
    variadic: ?Type = null,
    parameter_names: []const []const u8 = &.{},
    result: Type,
    namespace: ?Namespace = null,
    implicit: bool = false,
    doc: []const u8,

    pub fn hasNamedParameters(self: Signature) bool {
        return self.positional_count < self.args.len;
    }

    pub fn acceptsPositionalCount(self: Signature, count: usize) bool {
        return count >= self.minimum and (self.variadic != null or count <= self.positional_count);
    }

    pub fn acceptsCount(self: Signature, count: usize) bool {
        return count >= self.minimum and (self.variadic != null or count <= self.args.len);
    }

    pub fn parameter(self: *const Signature, slot: usize) ?ParameterSlot {
        return ParameterSlot.resolve(self.args, self.variadic, self.minimum, slot);
    }
};

fn entryType(comptime value: anytype) Type {
    return if (@TypeOf(value) == Type) value else Type.fromBuiltin(value);
}

fn buildSignature(comptime namespace: ?Namespace, comptime name: [:0]const u8) Signature {
    const entry = @field(table(namespace), name);
    const Parameters = struct {
        const pos_fields = @typeInfo(@TypeOf(entry.args)).@"struct".field_names;
        const has_named = @hasField(@TypeOf(entry), "named");
        const named_fields = if (has_named) @typeInfo(@TypeOf(entry.named)).@"struct".field_names else &[_][:0]const u8{};
        const total = pos_fields.len + named_fields.len;
        const data: struct { kinds: [total]Type, names: [total][]const u8 } = data: {
            if (!@hasField(@TypeOf(entry), "variadic") and entry.minimum > pos_fields.len) @compileError("builtin minimum exceeds positional count: " ++ name);
            var kinds: [total]Type = undefined;
            var names: [total][]const u8 = undefined;
            for (pos_fields, 0..) |parameter, i| {
                kinds[i] = entryType(@field(entry.args, parameter));
                names[i] = parameter;
            }
            if (has_named) {
                for (named_fields, 0..) |parameter, i| {
                    kinds[pos_fields.len + i] = entryType(@field(entry.named, parameter));
                    names[pos_fields.len + i] = parameter;
                }
            }
            break :data .{ .kinds = kinds, .names = names };
        };
    };
    return .{
        .id = @field(Id, name),
        .name = if (@hasField(@TypeOf(entry), "name")) entry.name else name,
        .args = &Parameters.data.kinds,
        .positional_count = Parameters.pos_fields.len,
        .minimum = entry.minimum,
        .variadic = if (@hasField(@TypeOf(entry), "variadic")) entryType(entry.variadic) else null,
        .parameter_names = &Parameters.data.names,
        .result = entryType(entry.result),
        .namespace = namespace,
        .implicit = if (@hasField(@TypeOf(entry), "implicit")) entry.implicit else false,
        .doc = if (entry.doc.len == 0) @compileError("empty builtin documentation: " ++ name) else entry.doc,
    };
}

/// Table order defines local bytecode IDs and public iteration order.
pub const signatures = build: {
    @setEvalBranchQuota(10000);
    var result: [entry_names.len]Signature = undefined;
    var index = 0;
    for (order) |namespace| for (@typeInfo(@TypeOf(table(namespace))).@"struct".field_names) |name| {
        result[index] = buildSignature(namespace, name);
        index += 1;
    };
    break :build result;
};

/// Only native entries that can re-enter the VM have callback slots.
/// Derive their callback slots from the same names the runtime receives.
pub const Callbacks = struct {
    mask: u16 = 0,

    pub fn of(id: Id) Callbacks {
        @setEvalBranchQuota(10000);
        inline for (signatures) |s| {
            const entry = comptime @field(table(s.namespace), @tagName(s.id));
            if (comptime @hasField(@TypeOf(entry), "callbacks")) {
                if (id == s.id) return comptime slots(s.id, entry.callbacks);
            }
        }
        return .{};
    }

    fn slots(comptime id: Id, comptime names: anytype) Callbacks {
        var result: Callbacks = .{};
        for (names) |name| {
            const slot = std.meta.fieldIndex(Arguments(id), name) orelse @compileError("unknown callback: " ++ name);
            result.mask |= 1 << slot;
        }
        return result;
    }

    pub fn mayInvoke(self: Callbacks, slot: usize, kind: Type) bool {
        if (slot >= @bitSizeOf(u16) or self.mask & (@as(u16, 1) << @intCast(slot)) == 0) return false;
        return callable(kind);
    }

    pub fn callable(kind: Type) bool {
        return kind.unwrap().isCallable() or kind.accepts(.function);
    }
};

pub fn lookup(name: []const u8) ?Signature {
    for (signatures) |item| if (std.mem.eql(u8, name, item.name)) return item;
    return null;
}

/// Canonical identities use registry IDs, independent of public names shared
/// by different native namespaces.
pub fn identity(name: []const u8) ?Signature {
    return signature(std.meta.stringToEnum(Id, name) orelse return null);
}

/// Data/diagnostic primitives and primary type constructors form the prelude.
pub fn implicit(name: []const u8) ?Signature {
    const found = lookup(name) orelse return null;
    return if (found.implicit) found else null;
}

pub fn namespaceLookup(namespace: Namespace, name: []const u8) ?Signature {
    for (signatures) |item| if (item.namespace == namespace and std.mem.eql(u8, name, item.name)) return item;
    return null;
}

/// A primary type name can construct values and expose its native operations.
/// An unrelated module alias must never revive the default constructor.
pub fn namespaceConstructor(namespace: Namespace, name: []const u8) ?Signature {
    if (!std.mem.eql(u8, namespace.name(), name)) return null;
    const found = implicit(name) orelse return null;
    return if (found.namespace == namespace) found else null;
}

pub fn constantNames(namespace: Namespace) []const []const u8 {
    return if (namespace == .math) &.{ "PI", "TAU", "E" } else &.{};
}

pub fn namespaceConstant(namespace: Namespace, name: []const u8) ?@import("types.zig").Value {
    if (namespace != .math) return null;
    const value: f64 = if (std.mem.eql(u8, name, "PI")) std.math.pi else if (std.mem.eql(u8, name, "TAU")) 2 * std.math.pi else if (std.mem.eql(u8, name, "E")) std.math.e else return null;
    return .{ .number = value };
}

/// The registry generates dense, zero-based Id values in signature order.
/// Check the wide bytecode operand before narrowing to the enum tag.
pub fn idAt(index: usize) ?Id {
    if (index >= signatures.len) return null;
    return @as(Id, @fromBackingInt(@intCast(index)));
}

pub fn unary(id: Id) ?Unary {
    return switch (id) {
        inline .sin, .cos, .sqrt, .abs, .log, .log10, .floor, .ceil, .round => |tag| @field(Unary, @tagName(tag)),
        else => null,
    };
}

pub fn signature(id: Id) Signature {
    return signatures[@backingInt(id)];
}

/// A call's arguments by parameter name, one field per parameter of `id`:
/// a required one holds its value (`.omitted` if the call lacks it), an
/// optional one is null when the call leaves it out. Native code reads
/// arguments by these names, so positions stay in the registry.
pub fn Arguments(comptime id: Id) type {
    // Dispatch builds one of these for every builtin in a single evaluation.
    @setEvalBranchQuota(100_000);
    const parameters = signature(id);
    var kinds: [parameters.parameter_names.len]type = undefined;
    for (&kinds, 0..) |*kind, index| kind.* = if (parameters.parameter(index).?.allows_omitted) ?Value else Value;
    const attributes: [kinds.len]std.lang.Type.Struct.FieldAttributes = @splat(.{});
    return @Struct(.auto, null, parameters.parameter_names, &kinds, &attributes);
}

/// The positional values a call passes, as `Arguments(id)`.
pub fn arguments(comptime id: Id, values: []const Value) Arguments(id) {
    const parameters = comptime signature(id);
    var result: Arguments(id) = undefined;
    inline for (parameters.parameter_names, 0..) |name, index| {
        const given = index < values.len and values[index] != .omitted;
        @field(result, name) = if (comptime parameters.parameter(index).?.allows_omitted) (if (given) values[index] else null) else if (given) values[index] else .omitted;
    }
    return result;
}

test "arguments are read by parameter name" {
    const call = arguments(.pen, &.{ .{ .number = 1 }, .omitted, .{ .string = "round" } });
    try std.testing.expectEqual(@as(f64, 1), call.paint.number);
    try std.testing.expect(call.width == null and call.join == null and call.tolerance == null);
    try std.testing.expectEqualStrings("round", call.cap.?.string);
    try std.testing.expect(arguments(.pen, &.{}).paint == .omitted);
}

test "bytecode builtin indices cover the registry without truncation" {
    for (signatures, 0..) |item, i| try std.testing.expectEqual(item.id, idAt(i).?);
    try std.testing.expect(idAt(signatures.len) == null);
    try std.testing.expect(idAt(std.math.maxInt(u32)) == null);
}

test "native parameter names form a complete unique signature" {
    for (signatures) |item| {
        try std.testing.expectEqualDeep(item, signature(item.id));
        try std.testing.expectEqual(item.args.len, item.parameter_names.len);
        for (item.parameter_names, 0..) |name, index| {
            try std.testing.expect(name.len != 0);
            for (item.parameter_names[0..index]) |previous| try std.testing.expect(!std.mem.eql(u8, name, previous));
        }
    }
}
