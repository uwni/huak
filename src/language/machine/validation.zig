//! Graph validation, coercion, typed reads and parameter text.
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

pub const ProgramState = enum { unchecked, verified, check_on_use };

/// Internal helpers may receive unchecked numbers. Check raw host writes
/// at the consuming instruction so copies and reads cannot move a diagnostic.
pub const Inputs = enum {
    internal,
    finite,
    borrowed,
    external,

    pub fn numericInputs(self: Inputs) numeric.Inputs {
        return if (self == .finite) .finite else .unchecked;
    }

    pub fn entry(self: *Machine) Error!Inputs {
        var inputs: Inputs = .finite;
        for (self.initialized, self.globals) |present, value| {
            if (!present) continue;
            switch (value) {
                .number, .quantity, .vec2, .vec3 => numeric.checkFinite(value) catch {
                    inputs = .borrowed;
                },
                else => if (isContainer(value)) {
                    // A host can preload any node, including one carrying
                    // our preparation identity. Do not walk it before use.
                    const active = try self.arena.allocator().create(types.Ownership);
                    active.* = .{ .prepared = self.identity };
                    self.identity = active;
                    return .borrowed;
                },
            }
        }
        return inputs;
    }
};

/// Immutable bytecode, including numeric constants, is checked once per
/// execution. A malformed constant can be unreachable. In that case leave
/// the error at the original charged load, including in a fused instruction.
pub fn checkProgram(self: *Machine) Error!void {
    if (self.program_state != .unchecked) return;
    const program = self.program;
    if (program.global_names.len != self.globals.len or program.readonly_globals.len != self.globals.len)
        return self.fail("invalid bytecode global metadata", .{});
    var verified = true;
    for (program.functions) |*function| {
        switch (function.inspectSteps()) {
            .invalid => return self.fail("invalid bytecode instruction addressing", .{}),
            .check_calls => verified = false,
            .verified => {},
        }
        for (function.defaults) |item| {
            numeric.checkFinite(item orelse continue) catch {
                verified = false;
                break;
            };
        }
        for (function.unit_plans) |plan| {
            if (plan.pc >= function.code.len or !plan.valid(function.code[plan.pc].op)) verified = false;
        }
    }
    for (program.constants) |value| numeric.checkFinite(value) catch {
        self.program_state = .check_on_use;
        return;
    };
    self.program_state = if (verified) .verified else .check_on_use;
}

pub fn parameterValue(self: *Machine, parameter: bytecode.Parameter, supplied: ?[]const u8) Error!Value {
    if (supplied) |text| return coerceValidated(self, try parseParameter(self, parameter, text), parameter.kind);
    const value = parameter.default orelse return self.fail("required parameter '{s}' is missing", .{parameter.name});
    return coerceExternal(self, value, parameter.kind);
}

fn parseParameter(self: *Machine, parameter: bytecode.Parameter, text: []const u8) Error!Value {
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

fn acceptsRuntimeValue(self: *Machine, expected: Type, actual: Type, value: Value) Error!bool {
    if (Type.accepts(expected, actual)) return true;
    if (value != .function) return false;
    const sig_id = expected.unwrap().functionIndex() orelse return false;
    if (sig_id >= self.program.function_types.len) return false;
    var arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena.deinit();
    const actual_sig = (try function_types.fromRuntimeValue(arena.allocator(), self.program, value.function)) orelse return false;
    return function_types.acceptsSignature(self.program.function_types, self.program.function_types[sig_id], actual_sig, false);
}

pub fn coerce(self: *Machine, value: Value, expected: Type) Error!Value {
    const mode = try conversion(self, value, expected);
    try checkInput(self, value);
    return convert(self, value, mode);
}

/// Coerces a value whose reachable graph has already been validated.
pub fn coerceValidated(self: *Machine, value: Value, expected: Type) Error!Value {
    return convert(self, value, try conversion(self, value, expected));
}

/// Select a type conversion independently of input graph validation.
pub fn conversion(self: *Machine, value: Value, expected: Type) Error!bytecode.Instruction.Mode {
    if (expected.is(.any)) return .tagged;
    const actual = value.valueType();
    if (expected.eql(actual)) return .tagged;
    if (!try acceptsRuntimeValue(self, expected, actual, value))
        return self.fail("expected {f}, received {f}", .{ self.program.fmtType(expected), self.program.fmtType(actual) });
    return numeric.conversionMode(expected, actual);
}

/// Host results have no ownership-based validation shortcut.
pub fn coerceExternal(self: *Machine, value: Value, expected: Type) Error!Value {
    try checkFiniteExternal(self, value);
    return coerceValidated(self, value, expected);
}

pub fn convert(self: *Machine, value: Value, mode: bytecode.Instruction.Mode) Error!Value {
    return switch (mode) {
        .tagged => value,
        .to_number => .{ .number = @floatFromInt(value.int) },
        .to_length, .to_angle => blk: {
            // The conversion rule accepts a unitless value. A host can
            // represent that value using a quantity with no dimensions.
            const x = try magnitude(self, value);
            break :blk .{ .quantity = if (mode == .to_length) units.fromPoints(x) else .{ .value = x, .dimension = .rotation } };
        },
        else => unreachable,
    };
}

/// A register can contain a value from a preloaded global or a host
/// collection. Respect the original assignment PC for its first use.
pub fn assign(self: *Machine, mode: bytecode.Instruction.Mode, value: Value, expected: Type) Error!Value {
    if (mode == .tagged and try exactPrimitive(self, &value, expected, self.inputs)) return value;
    return assignOther(self, mode, value, expected);
}

/// Keep graph materialization, dynamic type tests and conversions out
/// of the frame for a matching scalar store.
noinline fn assignOther(self: *Machine, mode: bytecode.Instruction.Mode, value: Value, expected: Type) Error!Value {
    if (mode != .tagged) {
        if ((value != .int and value != .number and value != .quantity) or
            mode != numeric.conversionMode(expected, value.valueType()))
            return self.fail("invalid bytecode numeric conversion", .{});
        if (self.inputs != .finite) try checkScalar(self, value);
        return convert(self, value, mode);
    }
    return bind(self, value, expected);
}

pub fn bind(self: *Machine, value: Value, expected: Type) Error!Value {
    // A validated runtime node is already materialized. Binding its exact
    // type or any preserves both the representation and the shared identity.
    if (ownsValidated(self, value) and (expected.is(.any) or expected.eql(value.valueType()))) return value;
    if (templates.isTemplate(value)) return coerceValidated(self, try templates.materialize(self, value), expected);
    return coerce(self, value, expected);
}

/// Collection elements have no declared conversion.
pub fn element(self: *Machine, value: Value) Error!Value {
    if (templates.isTemplate(value)) return templates.materialize(self, value);
    try checkInput(self, value);
    return value;
}

/// A primitive can stay in its slot. Only real payloads outside
/// a closed execution still require a finite check.
pub inline fn exactPrimitive(self: *Machine, value: *const Value, expected: Type, inputs: Inputs) Error!bool {
    switch (value.*) {
        .int => return expected.is(.int) or expected.is(.scalar) or expected.is(.any),
        inline .string, .boolean, .unit, .none => |_, tag| return expected.is(@field(types.Builtin, @tagName(tag))) or expected.is(.any),
        .number => if (!expected.is(.number) and !expected.is(.scalar) and !expected.is(.any)) return false,
        .quantity => if (!expected.is(.scalar) and !expected.eql(value.valueType()) and !expected.is(.any)) return false,
        inline .vec2, .vec3 => |_, tag| {
            if (!expected.is(@field(types.Builtin, @tagName(tag))) and !expected.is(.any)) return false;
            if (inputs != .finite) try checkFiniteLeaf(self, value.*);
            return true;
        },
        else => return false,
    }
    if (inputs != .finite) try checkScalar(self, value.*);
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
                if (self.inputs != .finite) try checkScalar(self, value);
                return convert(self, value, comptime numeric.conversionMode(expected, kind));
            }
        },
        .quantity => if (try exactPrimitive(self, &value, expected, self.inputs)) return value,
        else => {},
    }
    return coerce(self, value, expected);
}

pub inline fn verifiedInput(self: *Machine, value: Value) bool {
    return switch (value) {
        .int, .string, .boolean, .unit, .none => true,
        .number, .quantity, .vec2, .vec3 => self.inputs == .finite,
        .omitted, .handle => false,
        else => self.inputs == .finite or ownsValidated(self, value),
    };
}

pub inline fn checkInput(self: *Machine, value: Value) Error!void {
    if (!verifiedInput(self, value)) try checkFinite(self, value);
}

pub fn checkFinite(self: *Machine, value: Value) Error!void {
    return checkFiniteGraph(self, value, false);
}

/// Ownership is a validation invariant, not a shortcut at an FFI boundary.
/// Validate Host results and Program descriptors regardless of their owner.
pub fn checkFiniteExternal(self: *Machine, value: Value) Error!void {
    return checkFiniteGraph(self, value, true);
}

/// Ownership proves validity only while all writes go through VM stores.
pub fn ownsValidated(self: *const Machine, value: Value) bool {
    if (self.inputs == .external) return false;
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
        inline .number, .quantity, .vec2, .vec3, .handle => |items, tag| for (items.items) |item| {
            const value = @unionInit(Value, @tagName(tag), item);
            if (leafProblem(value)) |problem| return self.fail("{s}", .{problem});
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

/// Field reads never perform an assignment conversion.
pub fn checkStoredField(self: *Machine, name: []const u8, kind: Type, value: Value) Error!void {
    const actual = value.valueType();
    if (kind.convertsOnStore(actual) or !try acceptsRuntimeValue(self, kind, actual, value))
        return self.fail("field '{s}' expects {f}, received {f}", .{ name, self.program.fmtType(kind), self.program.fmtType(actual) });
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
                for (descriptor.fields, record_value.fields) |field, field_value|
                    try checkStoredField(self, field.name, field.kind, field_value);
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

fn isValidHandleKind(kind: types.Builtin) bool {
    return switch (kind) {
        .path, .shape, .color, .gradient, .pen, .transform, .solver, .variable, .linear, .solution, .expr, .relation, .text, .measure, .typst_module, .anchor, .font_metrics, .clip => true,
        else => false,
    };
}

inline fn scalarProblem(value: Value) ?[]const u8 {
    @call(.always_inline, numeric.checkScalar, .{value}) catch return if (value == .quantity)
        "arithmetic produced a non-finite quantity"
    else
        "arithmetic produced a non-finite value";
    return null;
}

/// Typed columns provide a static tag. Report only after the caller has
/// charged the selected prefix, including the first invalid element.
pub inline fn leafProblem(value: Value) ?[]const u8 {
    switch (value) {
        .omitted => return "omitted argument marker cannot be used as a value",
        .number, .quantity => return scalarProblem(value),
        .vec2, .vec3 => @call(.always_inline, numeric.checkFinite, .{value}) catch return "arithmetic produced a non-finite vector",
        .handle => |handle| if (!isValidHandleKind(handle.kind)) return "host returned an invalid native handle type",
        else => {},
    }
    return null;
}

pub inline fn checkScalar(self: *Machine, value: Value) Error!void {
    if (scalarProblem(value)) |problem| return self.fail("{s}", .{problem});
}

pub fn checkFiniteLeaf(self: *Machine, value: Value) Error!void {
    if (leafProblem(value)) |problem| return self.fail("{s}", .{problem});
}

fn magnitude(self: *Machine, value: Value) Error!f64 {
    return types.asNumber(value) catch self.fail("expected a number, received {f}", .{self.program.fmtType(value.valueType())});
}

pub fn number(self: *Machine, value: Value) Error!f64 {
    const result = try magnitude(self, value);
    if (self.inputs != .finite and !std.math.isFinite(result)) return self.fail("number must be finite", .{});
    return result;
}

pub fn boolean(self: *Machine, value: Value) Error!bool {
    return switch (value) {
        .boolean => |result| result,
        else => self.fail("condition must be bool", .{}),
    };
}
