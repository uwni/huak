//! Entering bytecode functions and module entries: argument binding, defaults, variadic lists and function values.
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
    if (!function.moduleEntered(self.module_states)) return self.fail("function module is not initialized", .{});
    return function;
}

/// A checked private window in a caller frame, or an independent buffer
/// owned by a native invocation. Only offsets survive growth of the file.
pub const Args = union(enum) {
    window: struct { base: usize, count: usize },
    external: []const Value,

    pub const empty: Args = .{ .external = &.{} };

    pub fn values(self: Args, vm: *Machine) []const Value {
        return switch (self) {
            .window => |w| vm.registers.values.items[w.base..][0..w.count],
            .external => |args| args,
        };
    }
};

/// A native call or partial application returns immediately. A null result
/// transfers control to a new bytecode frame with the same destination.
pub fn callValue(self: *Machine, value: Value, args: Args, destination: Machine.Return) Error!?Value {
    if (value != .function) return self.fail("expected function, received {f}", .{self.program.fmtType(value.valueType())});
    switch (value.function) {
        .bytecode => |index| {
            const function = try callable(self, index);
            if (!function.hasNamedParameters()) {
                try enter(self, index, args, destination);
                return null;
            }
        },
        .native => |index| {
            const id = builtin.idAt(index) orelse return self.fail("invalid native function reference", .{});
            if (!builtin.signature(id).hasNamedParameters()) return try callNative(self, id, args.values(self), destination);
        },
        .bound => {},
    }
    return applyFunction(self, value.function, args.values(self), &.{}, false, destination);
}

/// A synchronous Callback has validated the bound function, context and
/// fresh arguments. Ordering a native call cannot run script defaults.
fn callNative(self: *Machine, id: builtin.Id, args: []const Value, destination: Machine.Return) Error!Value {
    if (destination == .external) return builtin_calls.callback(self, id, args);
    return builtin_calls.callBuiltin(self, id, args);
}

pub fn direct(self: *Machine, ins: bytecode.Instruction, base: usize, end: usize) Error!void {
    if (ins.address.transfer) return transferWindow(self, ins.a, base, ins.b, end);
    return enter(self, ins.a, .{ .window = .{ .base = base, .count = ins.b } }, .{ .register = base });
}

pub fn indirect(self: *Machine, ins: bytecode.Instruction, base: usize, callee: Value) Error!?Value {
    const args: Args = .{ .window = .{ .base = base + 1, .count = ins.b } };
    const destination: Machine.Return = .{ .register = base };
    if (ins.op == .call_value and ins.a == 0) return callValue(self, callee, args, destination);
    if (callee != .function) return self.fail("expected function", .{});
    if (ins.a > self.program.argument_names.len) return self.fail("invalid function argument names", .{});
    const names = if (ins.a == 0) &.{} else self.program.argument_names[ins.a - 1];
    if (ins.a != 0 and names.len != ins.b) return self.fail("invalid function argument names", .{});
    return applyFunction(self, callee.function, args.values(self), names, ins.op == .bind_function, destination);
}

/// Both .with and named function-value calls use this binding path. Bound
/// arguments are evaluated at .with; only explicit values are retained.
fn applyFunction(self: *Machine, function: types.Function, args: []const Value, names: []const ?[]const u8, partial: bool, destination: Machine.Return) Error!?Value {
    const target = function.target();
    if (!partial and target == .bytecode) _ = try callable(self, target.bytecode);
    const parameters = arguments.Parameters.init(self.program, target) catch |err| switch (err) {
        error.InvalidFunction => return self.fail("invalid function reference", .{}),
        error.InvalidNativeFunction => return self.fail("invalid native function reference", .{}),
        error.InvalidPositionalCount => return self.fail("invalid positional parameter count for '{s}'", .{self.program.functions[target.bytecode].name}),
        error.InvalidParameterNames => return self.fail("invalid function parameter names", .{}),
    };
    const prior = if (function == .bound) function.bound else null;
    const binding = arguments.Binding(Value).order(self.gpa, parameters, if (prior) |p| p.arguments else &.{}, if (prior) |p| p.names else &.{}, args, names) catch |err| switch (err) {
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
            values[next] = try validation.bind(self, item, parameters.kind(i));
            labels[next] = parameters.name(i);
            next += 1;
        };
        const bound = try self.arena.allocator().create(types.Function.Bound);
        bound.* = .{ .target = target, .arguments = values, .names = labels, .owner = self.identity };
        return .{ .function = .{ .bound = bound } };
    }
    switch (target) {
        .bytecode => |index| {
            const f = &self.program.functions[index];
            try checkParameters(self, f, ordered.len);
            const base = try self.registers.reserve(self, f, ordered.len, null);
            errdefer self.registers.release(base);
            for (ordered, 0..) |slot, i| if (slot.value()) |item| self.registers.put(base + i, item);
            try complete(self, .{ .function = index, .base = base, .destination = destination, .count = ordered.len });
            return null;
        },
        .native => |index| {
            const values = try self.gpa.alloc(Value, ordered.len);
            defer self.gpa.free(values);
            for (ordered, values, 0..) |slot, *out, i| out.* = slot.value() orelse switch (parameters.missing(i)) {
                .omitted => .omitted,
                else => return self.fail("missing function argument '{s}'", .{parameters.names[i]}),
            };
            return try callNative(self, builtin.idAt(index).?, values, destination);
        },
    }
}

/// Runs a module entry once: later imports of an initialized module do nothing.
pub fn importModule(self: *Machine, instruction: bytecode.Instruction) Error!void {
    if (instruction.a >= self.module_states.len) return self.fail("invalid bytecode module index", .{});
    if (self.module_states[instruction.a] == 1) return self.fail("cyclic module initialization", .{});
    if (self.module_states[instruction.a] == 2) return;
    self.module_states[instruction.a] = 1;
    try enter(self, self.program.modules[instruction.a].entry, .empty, .{ .module_init = instruction.a });
}

/// A module export is used only after the module has been initialized.
pub fn checkModule(self: *Machine, instruction: bytecode.Instruction) Error!void {
    if (!instruction.moduleReady(self.module_states))
        return self.fail("module is not initialized; execute its import before using its exports", .{});
}

pub fn bindArguments(self: *Machine, index: u32, args: []Value) Error!void {
    if (index >= self.program.argument_bindings.len) return self.fail("invalid bytecode argument binding", .{});
    const binding = self.program.argument_bindings[index];
    binding.apply(Value, self.gpa, args) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBindingCount => return self.fail("invalid bytecode argument binding count", .{}),
        error.InvalidBindingSlot => return self.fail("invalid bytecode argument binding slot", .{}),
    };
}

pub fn checkDepth(self: *Machine) Error!void {
    if (self.frames.items.len >= self.limits.call_depth -| self.outer_call_depth)
        return self.fail("call depth limit ({d}) exceeded", .{self.limits.call_depth});
}

inline fn checkParameters(self: *Machine, f: *const bytecode.Function, count: usize) Error!void {
    // A complete prefix is the shape checked at entry. Other counts
    // still need the actual declaration's default and variadic rules.
    if (self.program_state == .verified and count == f.fixedCount()) return;
    return checkSignature(self, f, count);
}

fn checkSignature(self: *Machine, f: *const bytecode.Function, count: usize) Error!void {
    if (self.program_state == .verified and f.acceptsCount(count)) return;
    if (f.parameterError(count)) |problem| return switch (problem) {
        .count => self.fail("invalid argument count for '{s}'", .{f.name}),
        .variadic => self.fail("invalid variadic parameter for '{s}'", .{f.name}),
        .conflicting_defaults => self.fail("invalid function defaults", .{}),
        .rest_default => self.fail("variadic parameter cannot have a default for '{s}'", .{f.name}),
        .order => self.fail("invalid default parameter order for '{s}'", .{f.name}),
    };
}

fn entry(self: *Machine, index: u32) Error!*const bytecode.Function {
    if (index >= self.program.functions.len) return self.fail("invalid bytecode function index", .{});
    try checkDepth(self);
    return &self.program.functions[index];
}

fn transferWindow(self: *Machine, index: u32, base: usize, count: usize, end: usize) Error!void {
    const f = try entry(self, index);
    // Only a complete non-variadic window is already the parameter prefix
    // checked by inspectSteps. Every actual value still needs binding.
    const fixed = f.variadic == null and count == f.parameters.len;
    if (!fixed or self.program_state != .verified) try checkSignature(self, f, count);
    _ = try self.registers.reserve(self, f, count, base);
    errdefer self.registers.restore(base, end);
    const args = self.registers.values.items[base..][0..count];
    const destination: Machine.Return = .{ .transfer = end };
    if (!fixed) return bindPositional(self, f, index, base, destination, args);
    for (f.parameters, args, base..) |expected, *arg, slot| {
        try bindSupplied(self, slot, arg, expected, true, false);
    }
    return self.frames.append(self.gpa, .{ .function = index, .base = base, .destination = destination });
}

pub fn enter(self: *Machine, index: u32, source: Args, destination: Machine.Return) Error!void {
    @import("std").debug.assert(destination != .transfer);
    const f = try entry(self, index);
    const count = source.values(self).len;
    try checkParameters(self, f, count);
    const base = try self.registers.reserve(self, f, count, null);
    errdefer self.registers.release(base);
    return bindPositional(self, f, index, base, destination, source.values(self));
}

fn bindPositional(self: *Machine, f: *const bytecode.Function, index: u32, base: usize, destination: Machine.Return, args: []const Value) Error!void {
    const count = args.len;
    if (count < f.fixedCount() and f.default_functions.len != 0) {
        if (destination != .transfer) {
            @memcpy(self.registers.values.items[base..][0..count], args);
            @memset(self.registers.status.items[base..][0..count], .value);
        }
        return complete(self, .{ .function = index, .base = base, .destination = destination, .count = f.fixedCount(), .next = count });
    }
    try bind(self, f, index, base, destination, args, null);
}

/// Defaults execute in the caller's scope before coercion and before the
/// callee enters the trace. Suspend only indices; a recursive default uses
/// the ordinary VM loop and call limit rather than native recursion.
pub const Pending = struct {
    function: u32,
    base: usize,
    destination: Machine.Return,
    count: usize,
    next: usize = 0,
    // Save only while evaluating defaults. The outer invocation may
    // have no caller frame, e.g. a host calling a script directly.
    site: Machine.Cursor = .initial,
};

pub fn resumeDefault(self: *Machine, value: Value) Error!void {
    const call = self.pending.pop().?;
    self.cursor = call.site;
    errdefer if (call.destination == .transfer) self.registers.restore(call.base, call.destination.transfer) else self.registers.release(call.base);
    self.registers.put(call.base + call.next - 1, value);
    try complete(self, call);
}

fn complete(self: *Machine, call: Pending) Error!void {
    const f = &self.program.functions[call.function];
    for (call.next..f.fixedCount()) |i| {
        const slot = call.base + i;
        if (self.registers.status.items[slot] == .value) continue;
        if (f.default_functions.len != 0) if (f.default_functions[i]) |index| {
            const expression = try callable(self, index);
            if (expression.parameters.len != 0) return self.fail("invalid function defaults", .{});
            var pending = call;
            pending.next = i + 1;
            pending.site = self.cursor;
            try self.pending.append(self.gpa, pending);
            errdefer _ = self.pending.pop();
            return enter(self, index, .empty, .default);
        };
        // Leave constant defaults absent until bind. Their Program graphs
        // need external validation after all default expressions have run.
        if (f.defaults.len != 0 and f.defaults[i] != null) continue;
        // Only a call by name can leave required slots empty. Its binding
        // step checked the names. Positional calls passed acceptsCount.
        const name = f.parameter_names[i];
        if (i >= f.positionalCount()) return self.fail("missing required named argument '{s}'", .{name});
        return self.fail("missing function argument '{s}'", .{name});
    }
    // A function-value call resolves names and defaults before entry, so
    // a missing required argument takes precedence over the depth limit.
    try checkDepth(self);
    const args = self.registers.values.items[call.base..][0..call.count];
    try bind(self, f, call.function, call.base, call.destination, args, self.registers.status.items[call.base..][0..f.fixedCount()]);
}

fn bindArgument(self: *Machine, arg: Value, expected: types.Type, validated: bool) Error!Value {
    if (validated) return validation.coerceValidated(self, try templates.materializeValidated(self, arg), expected);
    return validation.bind(self, arg, expected);
}

inline fn bindSupplied(self: *Machine, slot: usize, arg: *const Value, expected: types.Type, in_place: bool, external: bool) Error!void {
    if (in_place and try validation.exactPrimitive(self, arg, expected, if (external) .finite else self.inputs)) return;
    return storeArgument(self, slot, arg, expected, external);
}

fn storeArgument(self: *Machine, slot: usize, arg: *const Value, expected: types.Type, external: bool) Error!void {
    self.registers.put(slot, try bindArgument(self, arg.*, expected, external));
}

fn bindRest(self: *Machine, args: []const Value, tail: []Value, element: types.Type, source: enum { supplied, validated, prepared }) Error!Value {
    for (args, tail) |arg, *out| out.* = switch (source) {
        .prepared => try validation.coerceValidated(self, arg, element),
        .supplied, .validated => try bindArgument(self, arg, element, source == .validated),
    };
    return lists.fromValidated(self, tail);
}

/// A variadic parameter group uses the caller's private operand window.
/// Fetch pays for packing. Preserve the reversal and each store's tick,
/// checking earlier parameters before converting any trailing element.
pub fn bindParameters(frame: @import("RegisterFile.zig").View, f: *const bytecode.Function, ins: bytecode.Instruction) Error!void {
    const self = frame.machine;
    if (ins.a >= self.program.bindings.len) return frame.invalid();
    const decl = self.program.bindings[ins.a];
    if (!decl.valid(f.local_types, ins.b)) return frame.invalid();
    const window = try frame.writableInputs(ins);
    const args = window.values;
    const fixed = decl.fixed;
    // The original list construction materialized templates and checked
    // borrowed graphs before the fixed stores. Only conversion remains.
    const tail = args[fixed.len..];
    try lists.prepareListItems(self, tail, window.status[fixed.len..]);
    try self.charge(decl.reorder());
    for (args[0..fixed.len], fixed.base..) |arg, i| {
        try self.charge(1);
        frame.put(@intCast(i), try validation.assign(self, .tagged, arg, f.local_types[i]));
    }
    try self.charge(1);
    frame.put(fixed.base + fixed.len, try bindRest(self, tail, tail, decl.kind, .prepared));
}

fn bind(self: *Machine, f: *const bytecode.Function, index: u32, base: usize, destination: Machine.Return, args: []const Value, present: ?[]const @import("RegisterFile.zig").Status) Error!void {
    const fixed = f.fixedCount();
    // Only Machine.Callback supplies arguments to external entries. It has
    // already validated the samples, bound arguments and shared context.
    const external = destination == .external;
    const in_place = destination == .transfer or present != null;
    for (f.parameters[0..fixed], 0..) |expected, i| {
        const supplied = if (present) |slots| slots[i] == .value else i < args.len;
        if (supplied) {
            try bindSupplied(self, base + i, &args[i], expected, in_place, external);
        } else {
            const arg = f.defaults[i].?;
            try @import("operands.zig").checkConstant(self, &arg);
            self.registers.put(base + i, try bindArgument(self, arg, expected, true));
        }
    }
    if (f.variadic) |element| {
        const remaining = args[@min(fixed, args.len)..];
        // Even a hand-built caller can keep using its argument slots.
        // Stage conversions in the callee and hide that space after packing.
        const tail = self.registers.values.items[base + fixed ..][0..remaining.len];
        self.registers.put(base + fixed, try bindRest(self, remaining, tail, element, if (external) .validated else .supplied));
        if (args.len > f.parameters.len) {
            @memset(self.registers.status.items[base + f.parameters.len .. base + args.len], .empty);
            self.registers.release(base + f.frame_len);
        }
    }
    try self.frames.append(self.gpa, .{ .function = index, .base = base, .destination = destination });
}
