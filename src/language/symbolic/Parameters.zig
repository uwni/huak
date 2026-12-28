//! Bind free axes, captured arguments and defaults at entry. Expanded
//! calls initialize local slots in the same frame as their caller.
const std = @import("std");
const bc = @import("../bytecode.zig");
const arguments = @import("../arguments.zig");
const Binding = arguments.Binding(usize);

pub const max_slots = 32_768;
const Parameters = @This();

function: *const bc.Function,
slots: []const Binding.Slot,
captured: []const bc.Value,

/// Integer enumeration needs only the input type. Its defaults are
/// evaluated by ordinary calls, never by this interpreter.
pub inline fn bind(
    comptime dim: usize,
    arena: std.mem.Allocator,
    program: *const bc.Program,
    function: bc.types.Function,
    expected: bc.Type,
    required_modules: ?[]const u8,
) !?Parameters {
    const target = function.target();
    if (target != .bytecode) return error.Unsupported;
    const params = arguments.Parameters.init(program, target) catch return error.Unsupported;
    const f = &program.functions[target.bytecode];
    // The target has already been range-checked by Parameters.init. Check
    // availability before allocating slots or reading captured values.
    if (required_modules) |states| if (!f.moduleEntered(states)) return error.Unsupported;
    if (f.parameters.len != f.parameter_names.len or f.parameters.len > f.local_types.len or params.positional_count < dim) return error.Unsupported;
    if (f.local_types.len > max_slots or (function == .bound and function.bound.arguments.len > max_slots)) return error.ExpressionLimit;
    const prior = if (function == .bound) function.bound else null;
    const values: []const bc.Value = if (prior) |p| p.arguments else &.{};
    const names: []const ?[]const u8 = if (prior) |p| p.names else &.{};
    if (values.len != names.len) return error.Unsupported;
    var binding = Binding.init(arena, params, names, dim, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArguments => return error.Unsupported,
    };
    for (names, 0..) |name, i| binding.priorArgument(name, i) catch return error.Unsupported;
    inline for (0..dim) |axis| {
        const index = binding.supply(null, axis) catch return error.Unsupported;
        if (index >= params.positional_count) return error.Unsupported;
        if (dim == 1 and params.kinds[index].is(.int)) return null;
        if (!params.kinds[index].is(.number)) return error.Unsupported;
    }
    if (params.variadic != null or !expected.accepts(f.result)) return error.Unsupported;
    return .{ .function = f, .slots = binding.slots[0..binding.count], .captured = values };
}

pub inline fn default(self: *const Parameters, index: usize) !bc.Value {
    return switch (arguments.Parameters.bytecode(self.function.*).missing(index)) {
        .constant => |v| v,
        else => error.Unsupported,
    };
}

pub fn storeLocal(engine: anytype, context: anytype, slot: u32, value: anytype) !void {
    const f = engine.function;
    const direct = @TypeOf(context) == void;
    if (slot >= f.local_types.len or (if (direct) engine.frame.items[slot] != .unset else slot < f.parameters.len)) return error.Unsupported;
    const stored = try value.store(f.local_types[slot]);
    if (direct) engine.frame.items[slot] = stored else try context.locals.put(@intCast(slot), stored);
}

pub fn declaration(program: *const bc.Program, f: *const bc.Function, ins: bc.Instruction) !bc.Binding {
    if (ins.a >= program.bindings.len or !ins.validAddress()) return error.Unsupported;
    const decl = program.bindings[ins.a];
    if (!decl.valid(f.local_types, ins.b)) return error.Unsupported;
    return decl;
}

/// Only list-capable interpreters can pack a variadic argument. Each
/// fixed store can yield an eager observation. Resume at the next slot
/// without consuming the argument window or charging the prefix twice.
pub fn expand(engine: anytype, context: anytype, ins: bc.Instruction, args: []@TypeOf(engine.*).Value) !?@TypeOf(engine.*).Observation {
    const decl = try declaration(engine.program, engine.function, ins);
    const fixed = decl.fixed;
    if (engine.offset == 0) try engine.budget.charge(decl.reorder());
    while (engine.offset < fixed.len) {
        try engine.budget.charge(1);
        const value = args[engine.offset];
        try storeLocal(engine, context, fixed.base + engine.offset, value);
        engine.offset += 1;
        if (value.observation()) |term| return term;
    }
    try engine.budget.charge(1);
    const rest = args[fixed.len..];
    for (rest) |*v| v.* = try v.store(decl.kind);
    try storeLocal(engine, context, fixed.base + fixed.len, try engine.extra.makeList(rest));
    return null;
}
