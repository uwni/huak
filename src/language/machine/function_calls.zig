//! Entering bytecode functions and module entries: argument binding, defaults, variadic lists and function values.
const std = @import("std");
const bytecode = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const types = @import("../types.zig");
const Value = types.Value;
const arguments = @import("../arguments.zig");
const Machine = @import("../Machine.zig");
const validation = @import("validation.zig");
const builtin_calls = @import("builtin_calls.zig");
const templates = @import("templates.zig");
const lists = @import("lists.zig");
const Error = Machine.Error;

/// A function value can be inspected or invoked only after its module
/// has entered initialization, including functions bound through .with.
pub fn callable(self: *Machine, index: u32) Error!*const bytecode.Function {
    if (index >= self.program.functions.len) return self.fail("invalid function reference", .{});
    const function = &self.program.functions[index];
    const module = function.module;
    if (module >= self.module_states.len or self.module_states[module] == 0) return self.fail("function module is not initialized", .{});
    return function;
}

pub fn callValue(self: *Machine, value: Value, count: usize) Error!void {
    if (value != .function) return self.fail("expected function, received {f}", .{self.program.fmtType(value.valueType())});
    if (value.function == .bound) return applyFunction(self, value.function, count, &.{}, false);
    switch (value.function) {
        .bytecode => |index| {
            const function = try callable(self, index);
            // `.call` enters in bound slot order; `.call_value` receives call-site
            // positional arguments and must bind when named parameters exist.
            if (function.hasNamedParameters()) return applyFunction(self, value.function, count, &.{}, false);
            try enter(self, index, count);
        },
        .native => |index| {
            const id = std.enums.fromInt(builtin.Id, index) orelse return self.fail("invalid native function reference", .{});
            if (builtin.signature(id).hasNamedParameters()) return applyFunction(self, value.function, count, &.{}, false);
            try builtin_calls.callBuiltin(self, index, count);
        },
        .bound => unreachable,
    }
}

/// Both .with and named function-value calls use this binding path. Bound
/// arguments are evaluated at .with; only explicit values are retained.
fn applyFunction(self: *Machine, function: types.Function, count: usize, names: []const ?[]const u8, partial: bool) Error!void {
    if (names.len != 0 and names.len != count) return self.fail("invalid function argument names", .{});
    const target = function.target();
    if (!partial and target == .bytecode) _ = try callable(self, target.bytecode);
    const parameters = arguments.Parameters.init(self.program, target) catch |err| switch (err) {
        error.InvalidFunction => return self.fail("invalid function reference", .{}),
        error.InvalidNativeFunction => return self.fail("invalid native function reference", .{}),
        error.InvalidPositionalCount => return self.fail("invalid positional parameter count for '{s}'", .{self.program.functions[target.bytecode].name}),
        error.InvalidParameterNames => return self.fail("invalid function parameter names", .{}),
    };
    const prior = if (function == .bound) function.bound else null;
    const binding = arguments.Binding(Value).order(self.gpa, parameters, if (prior) |p| p.arguments else &.{}, if (prior) |p| p.names else &.{}, try self.arguments(count), names) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PositionalOnlyArgument => return self.fail("positional-only parameter cannot be passed by name", .{}),
        else => return self.fail("invalid function arguments: {t}", .{err}),
    };
    defer self.gpa.free(binding.slots);
    const ordered = binding.slots[0..binding.count];
    if (partial) {
        const values = try self.arena.allocator().alloc(Value, binding.used);
        const labels = try self.arena.allocator().alloc(?[]const u8, binding.used);
        var next: usize = 0;
        for (ordered, 0..) |slot, i| if (slot.value()) |item| {
            values[next] = try validation.coerce(self, try templates.materialize(self, item), parameters.kind(i));
            labels[next] = parameters.name(i);
            next += 1;
        };
        const bound = try self.arena.allocator().create(types.Function.Bound);
        bound.* = .{ .target = target, .arguments = values, .names = labels, .owner = self.identity };
        self.stack.items.len -= count;
        return self.push(.{ .function = .{ .bound = bound } });
    }
    for (ordered, 0..) |*slot, i| if (slot.* == .empty) {
        const default: Value = switch (parameters.missing(i)) {
            .call => |index| try self.invokeFunction(.{ .function = .{ .bytecode = index } }, &.{}),
            .constant => |v| v,
            .omitted => .omitted,
            .required => if (parameters.native_minimum == null and i >= parameters.positional_count)
                return self.fail("missing required named argument '{s}'", .{parameters.names[i]})
            else
                return self.fail("missing function argument '{s}'", .{parameters.names[i]}),
        };
        slot.* = .{ .supplied = default };
    };
    self.stack.items.len -= count;
    for (ordered) |slot| try self.push(slot.value().?);
    switch (target) {
        .bytecode => |index| try enter(self, index, ordered.len),
        .native => |index| try builtin_calls.callBuiltin(self, index, ordered.len),
    }
}

/// Runs a module entry once: later imports of an initialized module do nothing.
pub fn importModule(self: *Machine, instruction: bytecode.Instruction) Error!void {
    if (instruction.a >= self.module_states.len) return self.fail("invalid bytecode module index", .{});
    if (self.module_states[instruction.a] == 1) return self.fail("cyclic module initialization", .{});
    if (self.module_states[instruction.a] == 2) return;
    self.module_states[instruction.a] = 1;
    try enter(self, self.program.modules[instruction.a].entry, 0);
    self.frames.items[self.frames.items.len - 1].module_init = instruction.a;
}

/// A module export is used only after the module has been initialized.
pub fn checkModule(self: *Machine, instruction: bytecode.Instruction) Error!void {
    if (!instruction.moduleReady(self.module_states))
        return self.fail("module is not initialized; execute its import before using its exports", .{});
}

/// Calls or partially applies the function value below the arguments.
pub fn callFromStack(self: *Machine, instruction: bytecode.Instruction) Error!void {
    const count: usize = instruction.b;
    if (count >= self.stack.items.len) return self.fail("invalid function call operands", .{});
    const first = self.stack.items.len - count - 1;
    const callee = self.stack.items[first];
    @memmove(self.stack.items[first..][0..count], self.stack.items[first + 1 ..]);
    self.stack.items.len -= 1;
    if (instruction.op == .call_value and instruction.a == 0) {
        try callValue(self, callee, count);
    } else {
        if (callee != .function) return self.fail("expected function", .{});
        if (instruction.a > self.program.argument_names.len) return self.fail("invalid function argument names", .{});
        const names = if (instruction.a == 0) &.{} else self.program.argument_names[instruction.a - 1];
        try applyFunction(self, callee.function, count, names, instruction.op == .bind_function);
    }
}

pub fn bindArguments(self: *Machine, index: u32, count: u32) Error!void {
    if (index >= self.program.argument_bindings.len) return self.fail("invalid bytecode argument binding", .{});
    const binding = self.program.argument_bindings[index];
    const args = try self.arguments(count);
    binding.apply(Value, self.gpa, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBindingCount => return self.fail("invalid bytecode argument binding count", .{}),
        error.InvalidBindingSlot => return self.fail("invalid bytecode argument binding slot", .{}),
    };
}

pub fn enter(self: *Machine, function_index: u32, count: usize) Error!void {
    if (function_index >= self.program.functions.len) return self.fail("invalid bytecode function index", .{});
    if (self.frames.items.len + self.outer_call_depth >= self.limits.call_depth) return self.fail("call depth limit ({d}) exceeded", .{self.limits.call_depth});
    const function = self.program.functions[function_index];
    if (!function.acceptsCount(count) or function.parameters.len > function.local_types.len)
        return self.fail("invalid argument count for '{s}'", .{function.name});
    if (function.variadic != null and (function.parameters.len == 0 or !function.parameters[function.parameters.len - 1].is(.list)))
        return self.fail("invalid variadic parameter for '{s}'", .{function.name});
    const fixed = function.fixedCount();
    if (function.default_functions.len != 0 and function.default_functions.len != function.parameters.len) return self.fail("invalid function defaults", .{});
    if (function.defaults.len != 0) {
        var optional = false;
        for (function.defaults[0..function.positionalCount()], 0..) |value, i| {
            if (value != null or (function.default_functions.len != 0 and function.default_functions[i] != null)) optional = true else if (optional)
                return self.fail("invalid default parameter order for '{s}'", .{function.name});
        }
        if (function.variadic != null and function.defaults[fixed] != null)
            return self.fail("variadic parameter cannot have a default for '{s}'", .{function.name});
    }
    var supplied = count;
    if (function.default_functions.len != 0) while (supplied < fixed) : (supplied += 1) {
        const value = if (function.default_functions[supplied]) |default|
            try self.invokeFunction(.{ .function = .{ .bytecode = default } }, &.{})
        else
            function.defaults[supplied].?;
        try self.push(value);
    };
    const args = try self.arguments(supplied);
    const local_base = self.locals.items.len;
    const new_length = std.math.add(usize, local_base, function.local_types.len) catch return error.OutOfMemory;
    try self.locals.resize(self.gpa, new_length);
    try self.local_initialized.resize(self.gpa, new_length);
    @memset(self.locals.items[local_base..], .unit);
    @memset(self.local_initialized.items[local_base..], false);
    for (function.parameters[0..fixed], 0..) |expected, index| {
        const arg = if (index < args.len) args[index] else function.defaults[index].?;
        self.locals.items[local_base + index] = try validation.coerce(self, try templates.materialize(self, arg), expected);
        self.local_initialized.items[local_base + index] = true;
    }
    if (function.variadic) |element| {
        const remaining = args[@min(fixed, args.len)..];
        for (remaining) |*arg| arg.* = try validation.coerce(self, try templates.materialize(self, arg.*), element);
        self.locals.items[local_base + fixed] = try lists.makeList(self, remaining);
        self.local_initialized.items[local_base + fixed] = true;
    }
    self.stack.items.len -= supplied;
    try self.frames.append(self.gpa, .{ .function = function_index, .local_base = local_base, .stack_base = self.stack.items.len, .call_site = self.cursor });
}
