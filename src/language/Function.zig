//! One bytecode function owns a frame layout, a physical code range and
//! the correspondence between that range and its logical source locations.
const std = @import("std");
const bc = @import("bytecode.zig");
const builtin = @import("builtin.zig");
const Type = bc.Type;
const Value = bc.Value;
const Instruction = bc.Instruction;
const SourceMap = bc.SourceMap;
const Location = bc.Location;
const Span = bc.Span;
const Function = @This();
const UnitPlan = @import("numeric.zig").UnitPlan;

module: u32 = 0,
/// Total frame slots. Parameters and other locals occupy the prefix
/// [0, local_types.len). Temporaries may be reused after their last read.
frame_len: u32 = 0,
name: []const u8,
code: []const Instruction,
unit_plans: []const UnitPlan = &.{},
/// Sorted PC numbers of extra events, empty for one-to-one code.
extra_pcs: []const u8 = &.{},
locations: SourceMap = .{ .compact = &.{} },
parameters: []const Type,
parameter_names: []const []const u8 = &.{},
/// Fixed positional parameters at the start of `parameters`; named-only
/// parameters occupy `positionalCount()..fixedCount()`.
positional_count: ?usize = null,
/// Constant default templates, aligned with parameters when nonempty.
/// Rest slots have no default; a call materializes its missing values.
defaults: []const ?Value = &.{},
default_functions: []const ?u32 = &.{},
/// A variadic function stores its remaining arguments in the final list
/// parameter. This is the element type used to check each actual argument.
variadic: ?Type = null,
result: Type,
local_types: []const Type,
span: Span = .{ .start = 0, .end = 0 },

pub fn unitPlan(self: *const Function, pc: usize) ?UnitPlan {
    if (pc >= self.code.len) return null;
    const id = self.code[pc].hints.unit;
    if (id == 0) return null;
    const i = if (id == Instruction.Hints.overflow)
        std.sort.binarySearch(UnitPlan, self.unit_plans, pc, UnitPlan.order) orelse return null
    else
        id - 1;
    if (i >= self.unit_plans.len or self.unit_plans[i].pc != pc) return null;
    return self.unit_plans[i];
}

/// Store one PC per additional event, in physical code order.
/// The repeated PC numbers are monotone. The i-th extra event occurs at
/// logical step pc[i] + i + 1, which is strictly increasing.
fn indexWidth(count: usize) usize {
    if (count <= 1 + std.math.maxInt(u8)) return 1;
    return if (count <= 1 + std.math.maxInt(u16)) 2 else 4;
}

pub fn indexSteps(storage: std.mem.Allocator, code: []const Instruction, logical: usize) ![]const u8 {
    if (code.len == logical) return &.{};
    if (logical < code.len) return error.InvalidBytecode;
    if (logical > std.math.maxInt(u32)) return error.BytecodeCapacity;
    const width = indexWidth(code.len);
    const size = std.math.mul(usize, width, logical - code.len) catch return error.BytecodeCapacity;
    const bytes = try storage.alloc(u8, size);
    errdefer storage.free(bytes);
    var rest = bytes;
    for (code, 0..) |ins, pc| {
        for (1..ins.address.steps()) |_| {
            if (rest.len < width) return error.InvalidBytecode;
            switch (width) {
                inline 1, 2, 4 => |n| std.mem.writeInt(@Int(.unsigned, n * 8), rest[0..n], @intCast(pc), .little),
                else => unreachable,
            }
            rest = rest[width..];
        }
    }
    if (rest.len != 0) return error.InvalidBytecode;
    return bytes;
}

fn completeIndex(self: *const Function) bool {
    const width = indexWidth(self.code.len);
    return self.extra_pcs.len % width == 0 and self.locations.len() >= self.code.len and
        self.extra_pcs.len / width == self.locations.len() - self.code.len;
}

fn extraPc(self: *const Function, index: usize) u32 {
    return switch (indexWidth(self.code.len)) {
        inline 1, 2, 4 => |n| std.mem.readInt(@Int(.unsigned, n * 8), self.extra_pcs[index * n ..][0..n], .little),
        else => unreachable,
    };
}

fn extrasBefore(self: *const Function, key: usize, comptime domain: enum { pc, step }) usize {
    var lo: usize = 0;
    var hi = self.extra_pcs.len / indexWidth(self.code.len);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const pc: usize = self.extraPc(mid);
        const before = if (domain == .pc) pc < key else pc +| mid < key;
        if (before) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// A physical half-open range maps to [firstStep(begin), firstStep(end)).
pub fn firstStep(self: *const Function, ip: usize) usize {
    if (self.extra_pcs.len == 0) return ip;
    if (ip >= self.code.len) return self.locations.len();
    return ip +| self.extrasBefore(ip, .pc);
}

const Step = struct { ip: usize, offset: u32 };

/// Invert a checked map, including the exclusive end of a range.
pub fn addressOf(self: *const Function, step: usize) ?Step {
    const end = self.firstStep(self.code.len);
    if (step > end) return null;
    if (step == end) return .{ .ip = self.code.len, .offset = 0 };
    if (self.extra_pcs.len == 0) return .{ .ip = step, .offset = 0 };
    const ip = step - self.extrasBefore(step, .step);
    if (ip >= self.code.len) return null;
    const first = self.firstStep(ip);
    if (first > step or step - first >= self.code[ip].address.steps()) return null;
    return .{ .ip = ip, .offset = @intCast(step - first) };
}

/// A diagnostic must identify an event, never a half-open range endpoint.
pub fn eventAddress(self: *const Function, step: usize) ?Step {
    const site = self.addressOf(step) orelse return null;
    return if (site.ip < self.code.len) site else null;
}

pub fn logicalEvent(self: *const Function, step: usize) ?Instruction {
    const site = self.eventAddress(step) orelse return null;
    return self.code[site.ip].event(site.offset);
}

/// Check once before walking indexed code. A missing column cannot
/// represent a direct read or binding, even when their origins coincide.
/// Ordinary hand-written programs may omit any suffix of their map.
pub fn validSteps(self: *const Function) bool {
    return self.inspectSteps() != .invalid;
}

/// A bad call, unlike a broken source map, is observable only if executed.
/// Check each function declaration once and native ID/arity pairs during
/// the same walk, without materializing defaults or reading registers.
pub fn inspectSteps(self: *const Function) enum { invalid, check_calls, verified } {
    if (self.code.len > std.math.maxInt(u32) or self.locations.len() > std.math.maxInt(u32)) return .invalid;
    if (self.extra_pcs.len != 0) {
        if (!self.completeIndex()) return .invalid;
    } else if (self.locations.len() > self.code.len) return .invalid;
    const count = self.extra_pcs.len / indexWidth(self.code.len);
    var extra: usize = 0;
    var verified = self.parameterError(self.fixedCount()) == null;
    for (self.code, 0..) |ins, ip| {
        if (!ins.validAddress()) return .invalid;
        if (ins.op == .finish_result and ip == 0) return .invalid;
        if (ins.target()) |to| if (to <= ip and self.code[to].op == .finish_result) return .invalid;
        for (1..ins.address.steps()) |_| {
            if (extra >= count or self.extraPc(extra) != ip) return .invalid;
            extra += 1;
        }
        if (ins.op == .call_builtin and (ins.a >= builtin.signatures.len or !builtin.signatures[ins.a].acceptsCount(ins.b)))
            verified = false;
    }
    if (extra != count) return .invalid;
    return if (verified) .verified else .check_calls;
}

pub fn eventLocation(self: *const Function, ip: usize, offset: u32) Location {
    const missing: Location = .{ .module = self.module };
    if (ip >= self.code.len) return missing;
    const count = self.code[ip].address.steps();
    if (offset >= count) return missing;
    const first = self.firstStep(ip);
    if (self.extra_pcs.len == 0) {
        if (count != 1 or self.locations.len() > self.code.len) return missing;
    } else {
        // Diagnostics can run while rejecting malformed bytecode. Do not
        // borrow a neighbouring instruction's location from a broken range.
        if (!self.completeIndex()) return missing;
        const expected = if (ip == 0) 0 else self.firstStep(ip - 1) +| self.code[ip - 1].address.steps();
        if (first != expected or first +| count != self.firstStep(ip + 1)) return missing;
    }
    var value = self.locations.get(first +| offset);
    if (value.module == std.math.maxInt(u32)) value.module = self.module;
    return value;
}

/// Operation itself, irrespective of direct sources or binding.
pub fn location(self: *const Function, ip: usize) Location {
    if (ip >= self.code.len) return .{ .module = self.module };
    return self.eventLocation(ip, self.code[ip].address.operationOffset());
}

/// Static register, binding and pool checks for inspection of a physical
/// instruction. Check validSteps once for the containing function. The VM
/// still checks each access, its initialized state and its value at the
/// event that actually observes it.
pub fn validateOperands(self: *const Function, program: *const bc.Program, ip: usize) !Instruction.Registers {
    const locals = self.local_types.len;
    if (ip >= self.code.len or locals > self.frame_len) return error.InvalidRegister;
    const ins = self.code[ip];
    var regs = try ins.registers(self.frame_len);
    if (ins.op.immediate() == .binding) {
        if (ins.a >= program.bindings.len) return error.InvalidBinding;
        if (ins.op == .bind_parameters) {
            const decl = program.bindings[ins.a];
            if (!decl.valid(self.local_types, ins.b)) return error.InvalidBinding;
            regs.updates = .{ .base = decl.fixed.base, .len = decl.fixed.len + 1 };
        }
    }
    if (regs.writable_inputs) |range| if (range.base < locals) return error.InvalidRegister;
    if (regs.writes.len != 0 and regs.writes.base < locals and ins.op != .store_local and ins.address.bind == .none)
        return error.InvalidRegister;
    if (ins.op.info().effect == .iteration and !ins.iterator().fits(locals)) return error.InvalidRegister;
    if (ins.target()) |to| if (to >= self.code.len) return error.InvalidTarget;
    var offset: u32 = 0;
    while (ins.event(offset)) |step| : (offset += 1) {
        const info = step.op.info();
        switch (info.effect) {
            .read_local, .write_local => if (step.a >= locals) return error.InvalidLocal,
            .read_global, .write_global => {
                if (step.a >= program.global_types.len or step.a >= program.global_names.len or step.a >= program.readonly_globals.len)
                    return error.InvalidGlobal;
                if (info.effect == .write_global and program.readonly_globals[step.a]) return error.InvalidGlobal;
            },
            else => {},
        }
        if (info.pool != .none) {
            if (step.a >= program.constants.len) return error.InvalidConstant;
            if (info.pool == .string and program.constants[step.a] != .string) return error.InvalidConstant;
        }
    }
    return regs;
}

/// A function is callable during its own module's initialization.
/// An explicit check_module instruction requires completed initialization.
pub fn moduleEntered(self: *const Function, states: []const u8) bool {
    return self.module < states.len and states[self.module] != 0;
}

pub fn fixedCount(self: Function) usize {
    return self.parameters.len -| @intFromBool(self.variadic != null);
}

pub fn hasValidPositionalCount(self: Function) bool {
    return if (self.positional_count) |count| count <= self.fixedCount() else true;
}

pub fn positionalCount(self: Function) usize {
    const fixed = self.fixedCount();
    return if (self.positional_count) |count| @min(count, fixed) else fixed;
}

fn hasDefault(self: Function, index: usize) bool {
    return (index < self.defaults.len and self.defaults[index] != null) or
        (index < self.default_functions.len and self.default_functions[index] != null);
}

pub fn hasNamedParameters(self: Function) bool {
    return self.positionalCount() < self.fixedCount();
}

pub fn requiredNamedParameter(self: Function) ?[]const u8 {
    for (self.positionalCount()..self.fixedCount()) |index| if (!self.hasDefault(index)) {
        return if (index < self.parameter_names.len) self.parameter_names[index] else "";
    };
    return null;
}

pub fn requiredPositionalCount(self: Function) usize {
    var count = self.positionalCount();
    while (count != 0 and self.hasDefault(count - 1)) count -= 1;
    return count;
}

/// Whether a positional-only call (such as a mixfix template) with `count`
/// positional arguments can invoke this function.
pub fn acceptsPositionalCount(self: Function, count: usize) bool {
    if (self.requiredNamedParameter() != null) return false;
    return count >= self.requiredPositionalCount() and (if (self.variadic != null)
        self.parameters.len != 0
    else
        count <= self.positionalCount());
}

pub fn acceptsCount(self: Function, count: usize) bool {
    if (!self.hasValidPositionalCount()) return false;
    if (self.defaults.len != 0 and self.defaults.len != self.parameters.len) return false;
    if (self.default_functions.len != 0 and self.default_functions.len != self.parameters.len) return false;
    const fixed = self.fixedCount();
    if (self.variadic != null) {
        if (self.parameters.len == 0) return false;
        if (self.hasNamedParameters()) return count >= fixed;
    } else if (count > fixed) return false;
    for (@min(count, fixed)..fixed) |index| if (!self.hasDefault(index)) return false;
    return true;
}

/// Static and dynamic entries share the same signature diagnostics.
pub fn parameterError(self: *const Function, count: usize) ?enum { count, variadic, conflicting_defaults, rest_default, order } {
    if (!self.acceptsCount(count) or self.parameters.len > self.local_types.len) return .count;
    const fixed = self.fixedCount();
    if (self.variadic != null and !self.parameters[fixed].is(.list)) return .variadic;
    if (self.defaults.len == 0 and self.default_functions.len == 0) return null;
    var optional = false;
    for (0..self.parameters.len) |i| {
        const constant = self.defaults.len != 0 and self.defaults[i] != null;
        const expression = self.default_functions.len != 0 and self.default_functions[i] != null;
        if (constant and expression) return .conflicting_defaults;
        if (constant or expression) {
            if (i == fixed) return .rest_default;
            optional = true;
        } else if (optional and i < self.positionalCount()) return .order;
    }
    return null;
}
