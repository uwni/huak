//! Resolve a symbolic call once, before any graph or frame exists. Each
//! slot refers to a free axis, a captured argument, or a declared default.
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
