//! Checking values against declared types: finite and ownership validation of graphs, coercion, typed reads and parameter text.
const std = @import("std");
const units = @import("drawing").units;
const bytecode = @import("../bytecode.zig");
const function_types = @import("../function_types.zig");
const numeric = @import("../numeric.zig");
const types = @import("../types.zig");
const Value = types.Value;
const Type = types.Type;
const Machine = @import("../Machine.zig");
const aggregates = @import("aggregates.zig");
const templates = @import("templates.zig");
const Error = Machine.Error;
const SequenceKey = templates.SequenceKey;

pub fn parseParameter(self: *Machine, parameter: bytecode.Parameter, text: []const u8) Error!Value {
    if (!parameter.kind.isCliParameter()) return self.fail("parameter '{s}' has an unsupported CLI type", .{parameter.name});
    return switch (parameter.kind.builtinKind().?) {
        .int => .{ .int = std.fmt.parseInt(i64, text, 10) catch return self.fail("parameter '{s}' must be int", .{parameter.name}) },
        .number => blk: {
            const numeric_value = std.fmt.parseFloat(f64, text) catch return self.fail("parameter '{s}' must be float", .{parameter.name});
            if (!std.math.isFinite(numeric_value)) return self.fail("parameter '{s}' must be finite", .{parameter.name});
            break :blk .{ .number = numeric_value };
        },
        .length, .angle => .{ .quantity = units.parseLiteral(text) catch return self.fail("parameter '{s}' requires a finite quantity with a unit", .{parameter.name}) },
        .boolean => if (std.mem.eql(u8, text, "true")) .{ .boolean = true } else if (std.mem.eql(u8, text, "false")) .{ .boolean = false } else return self.fail("parameter '{s}' must be true or false", .{parameter.name}),
        .string => blk: {
            if (!std.unicode.utf8ValidateSlice(text)) return self.fail("parameter '{s}' must be valid UTF-8", .{parameter.name});
            break :blk .{ .string = try self.arena.allocator().dupe(u8, text) };
        },
        else => unreachable,
    };
}

fn acceptsRuntimeValue(self: *Machine, expected: Type, value: Value) Error!bool {
    if (Type.accepts(expected, value.valueType())) return true;
    if (value != .function) return false;
    const sig_id = expected.unwrap().functionIndex() orelse return false;
    if (sig_id >= self.program.function_types.len) return false;
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const actual_sig = (try function_types.fromRuntimeValue(arena.allocator(), self.program, value.function)) orelse return false;
    return function_types.acceptsSignature(self.program.function_types, self.program.function_types[sig_id], actual_sig, false);
}

pub fn coerce(self: *Machine, value: Value, expected: Type) Error!Value {
    return coerceValue(self, value, expected, false);
}

/// Coerces a value whose reachable graph has already been validated.
pub fn coerceValidated(self: *Machine, value: Value, expected: Type) Error!Value {
    return coerceValue(self, value, expected, true);
}

fn coerceValue(self: *Machine, value: Value, expected: Type, comptime validated: bool) Error!Value {
    const unchanged = expected.is(.any) or expected.eql(value.valueType());
    if (!unchanged and !try acceptsRuntimeValue(self, expected, value))
        return self.fail("expected {f}, received {f}", .{ self.program.fmtType(expected), self.program.fmtType(value.valueType()) });
    if (!validated) try checkFinite(self, value);
    return if (unchanged) value else convert(self, value, numeric.conversionMode(expected, value.valueType()));
}

/// Host results have no ownership-based validation shortcut.
pub fn coerceExternal(self: *Machine, value: Value, expected: Type) Error!Value {
    try checkFiniteExternal(self, value);
    return coerceValidated(self, value, expected);
}

fn convert(self: *Machine, value: Value, mode: bytecode.Instruction.Mode) Error!Value {
    return switch (mode) {
        .tagged => value,
        .to_number => .{ .number = @floatFromInt(value.int) },
        .to_length, .to_angle => blk: {
            // The conversion rule accepts a unitless value. A host can
            // represent that value using a quantity with no dimensions.
            const x = if (value == .quantity) value.quantity.value else try magnitude(self, value);
            break :blk .{ .quantity = if (mode == .to_length) units.fromPoints(x) else .{ .value = x, .dimension = .rotation } };
        },
        else => unreachable,
    };
}

/// A register can contain a value from a preloaded global or a host
/// collection. Respect the original assignment PC for its first use.
pub fn assign(self: *Machine, mode: bytecode.Instruction.Mode, value: Value, expected: Type) Error!Value {
    if (mode == .tagged and try exactScalar(self, &value, expected)) return value;
    return assignOther(self, mode, value, expected);
}

/// Keep graph materialization, dynamic type tests and conversions out
/// of the frame for a matching scalar store.
noinline fn assignOther(self: *Machine, mode: bytecode.Instruction.Mode, value: Value, expected: Type) Error!Value {
    if (mode != .tagged) {
        if ((value != .int and value != .number and value != .quantity) or
            mode != numeric.conversionMode(expected, value.valueType()))
            return self.fail("invalid bytecode numeric conversion", .{});
        try checkScalar(self, value);
        return convert(self, value, mode);
    }
    if (expected.is(.any)) return element(self, value);
    return coerce(self, try templates.materialize(self, value), expected);
}

/// A list or dictionary accepts any value. There is no conversion in
/// this case, but a template must still become a private graph and a
/// borrowed graph must still be validated.
pub fn element(self: *Machine, value: Value) Error!Value {
    if (!isContainer(value)) {
        try checkFiniteLeaf(self, value);
        return value;
    }
    if (templates.isTemplate(value)) return templates.materialize(self, value);
    try checkFinite(self, value);
    return value;
}

/// A matching scalar in an argument slot needs neither reboxing nor a
/// write. Preloaded globals can still supply a nonfinite payload.
pub inline fn exactScalar(self: *Machine, value: *const Value, expected: Type) Error!bool {
    switch (value.*) {
        .int => return expected.is(.int) or expected.is(.scalar),
        .boolean => return expected.is(.boolean),
        .number => if (!expected.is(.number) and !expected.is(.scalar)) return false,
        .quantity => if (!expected.is(.scalar) and !expected.eql(value.valueType())) return false,
        else => return false,
    }
    try checkScalar(self, value.*);
    return true;
}

/// A resolved scalar signature determines the conversion for each real
/// representation. Quantities still need their actual dimension, and a
/// mismatched type keeps coerce's diagnostic order.
pub inline fn scalarArgument(self: *Machine, value: Value, comptime expected: Type) Error!Value {
    switch (value) {
        inline .int, .number => |_, tag| {
            const kind: Type = comptime @field(Type, @tagName(tag));
            if (comptime expected.accepts(kind)) {
                try checkScalar(self, value);
                return convert(self, value, comptime numeric.conversionMode(expected, kind));
            }
        },
        .quantity => if (try exactScalar(self, &value, expected)) return value,
        else => {},
    }
    return coerce(self, value, expected);
}

pub fn checkFinite(self: *Machine, value: Value) Error!void {
    return checkFiniteGraph(self, value, false);
}

/// Ownership is a validation invariant, not a shortcut at an FFI boundary.
/// Validate Host results and Program descriptors regardless of their owner.
pub fn checkFiniteExternal(self: *Machine, value: Value) Error!void {
    return checkFiniteGraph(self, value, true);
}

fn ownsValidated(self: *const Machine, value: Value) bool {
    return switch (value) {
        .list => |list| list == .owned and list.owned.owner == self.identity,
        .dict => |dict| dict.owner == self.identity,
        .record => |record_value| record_value.owner == self.identity,
        .function => |function| function == .bound and function.bound.owner == self.identity,
        else => false,
    };
}

fn isContainer(value: Value) bool {
    return switch (value) {
        .list, .dict, .record => true,
        .function => |function| function == .bound,
        else => false,
    };
}

fn listNeedsVisit(list: types.List) bool {
    if (list.len() == 0) return false;
    if (list.storage()) |stored| {
        return switch (stored.column) {
            .unit, .none, .int, .boolean, .string, .object => false,
            else => true,
        };
    }
    return true;
}

fn checkChildren(self: *Machine, pending: *std.ArrayList(Value), items: types.List, external: bool) Error!void {
    if (items.storage()) |stored| return checkStorageChildren(self, pending, stored, external);
    for (items.view) |child| {
        if (isContainer(child)) {
            if (child == .list and !listNeedsVisit(child.list)) continue;
            if (external or !ownsValidated(self, child)) try pending.append(self.gpa, child);
        } else try checkFiniteLeaf(self, child);
    }
}

fn checkStorageChildren(self: *Machine, pending: *std.ArrayList(Value), stored: *const types.List.Storage, external: bool) Error!void {
    switch (stored.column) {
        .unit, .none, .int, .boolean, .string, .object => {},
        .omitted => |items| if (items.items.len != 0) return checkFiniteLeaf(self, .omitted),
        .number => |items| for (items.items) |numeric_value| if (!std.math.isFinite(numeric_value)) {
            return self.fail("arithmetic produced a non-finite value", .{});
        },
        .quantity => |items| for (items.items) |quantity| if (!std.math.isFinite(quantity.value)) {
            return self.fail("arithmetic produced a non-finite quantity", .{});
        },
        inline .vec2, .vec3 => |items| for (items.items) |pair| if (!pair.isFinite()) {
            return self.fail("arithmetic produced a non-finite vector", .{});
        },
        .list => |items| for (items.items) |child| {
            if (!listNeedsVisit(child)) continue;
            const value: Value = .{ .list = child };
            if (external or !ownsValidated(self, value)) try pending.append(self.gpa, value);
        },
        .dict => |items| for (items.items) |dict| {
            const value: Value = .{ .dict = dict };
            if (external or !ownsValidated(self, value)) try pending.append(self.gpa, value);
        },
        .record => |items| for (items.items) |record_value| {
            const value: Value = .{ .record = record_value };
            if (external or !ownsValidated(self, value)) try pending.append(self.gpa, value);
        },
        .handle => |items| for (items.items) |handle| if (!isValidHandleKind(handle.kind)) {
            return self.fail("host returned an invalid native handle type", .{});
        },
        .function => |items| for (items.items) |function| if (function == .bound) {
            const value: Value = .{ .function = function };
            if (external or !ownsValidated(self, value)) try pending.append(self.gpa, value);
        },
        .mixed => |items| for (items.items) |child| {
            if (isContainer(child)) {
                if (child == .list and !listNeedsVisit(child.list)) continue;
                if (external or !ownsValidated(self, child)) try pending.append(self.gpa, child);
            } else try checkFiniteLeaf(self, child);
        },
    }
}

fn checkFiniteGraph(self: *Machine, value: Value, external: bool) Error!void {
    if (!isContainer(value)) return checkFiniteLeaf(self, value);
    if (!external and ownsValidated(self, value)) return;
    if (value == .list and !listNeedsVisit(value.list)) return;
    var pending: std.ArrayList(Value) = .empty;
    defer pending.deinit(self.gpa);
    var seen: std.AutoHashMapUnmanaged(SequenceKey, void) = .empty;
    defer seen.deinit(self.gpa);
    try pending.append(self.gpa, value);
    while (pending.pop()) |item| {
        const key = SequenceKey.of(item);
        const visited = try seen.getOrPut(self.gpa, key);
        if (visited.found_existing) continue;
        switch (item) {
            .list => |list| try checkChildren(self, &pending, list, external),
            .dict => |dict| {
                for (dict.entries.keys()) |name| if (!std.unicode.utf8ValidateSlice(name)) return self.fail("dictionary key must be valid UTF-8", .{});
                try checkChildren(self, &pending, .{ .view = dict.entries.values() }, external);
            },
            .record => |record_value| {
                const descriptor = try aggregates.recordDescriptor(self, record_value);
                for (descriptor.fields, record_value.fields) |field, field_value| {
                    if (!try acceptsRuntimeValue(self, field.kind, field_value)) return self.fail("field '{s}' expects {f}, received {f}", .{ field.name, self.program.fmtType(field.kind), self.program.fmtType(field_value.valueType()) });
                }
                try checkChildren(self, &pending, .{ .view = record_value.fields }, external);
            },
            .function => |function| {
                const bound = function.bound;
                if (bound.names.len != bound.arguments.len) return self.fail("invalid bound function argument names", .{});
                try checkChildren(self, &pending, .{ .view = bound.arguments }, external);
            },
            else => unreachable,
        }
    }
}

pub fn isValidHandleKind(kind: types.Builtin) bool {
    return switch (kind) {
        .path, .shape, .color, .gradient, .pen, .transform, .solver, .variable, .linear, .solution, .expr, .relation, .text, .measure, .typst_module, .anchor, .font_metrics, .clip => true,
        else => false,
    };
}

pub inline fn checkScalar(self: *Machine, value: Value) Error!void {
    switch (value) {
        .number => |numeric_value| if (!std.math.isFinite(numeric_value)) {
            return self.fail("arithmetic produced a non-finite value", .{});
        },
        .quantity => |quantity| if (!std.math.isFinite(quantity.value)) {
            return self.fail("arithmetic produced a non-finite quantity", .{});
        },
        else => {},
    }
}

pub fn checkFiniteLeaf(self: *Machine, value: Value) Error!void {
    switch (value) {
        .omitted => return self.fail("omitted argument marker cannot be used as a value", .{}),
        .number, .quantity => try checkScalar(self, value),
        inline .vec2, .vec3 => |pair| if (!pair.isFinite()) {
            return self.fail("arithmetic produced a non-finite vector", .{});
        },
        .handle => |handle| if (!isValidHandleKind(handle.kind)) {
            return self.fail("host returned an invalid native handle type", .{});
        },
        else => {},
    }
}

fn magnitude(self: *Machine, value: Value) Error!f64 {
    return switch (value) {
        .int => |integer| @as(f64, @floatFromInt(integer)),
        .number => |float| float,
        else => return self.fail("expected a number, received {f}", .{self.program.fmtType(value.valueType())}),
    };
}

pub fn number(self: *Machine, value: Value) Error!f64 {
    const result = try magnitude(self, value);
    if (!std.math.isFinite(result)) return self.fail("number must be finite", .{});
    return result;
}

pub fn boolean(self: *Machine, value: Value) Error!bool {
    return switch (value) {
        .boolean => |result| result,
        else => self.fail("condition must be bool", .{}),
    };
}
