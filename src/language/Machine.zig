//! The bytecode executor. Runtime arithmetic checks remain enabled in every
//! build mode so a malformed drawing cannot invoke undefined behaviour.
const std = @import("std");

const bytecode = @import("bytecode.zig");
const types = @import("types.zig");
const Value = types.Value;
pub const Host = @import("machine/Host.zig");
const function_calls = @import("machine/function_calls.zig");
const interpreter = @import("machine/interpreter.zig");
const validation = @import("machine/validation.zig");
const failures = @import("machine/failures.zig");

/// Error payload for batch callbacks. The error union carries the category;
/// these fields identify its request and the successfully initialized prefix.
/// Fatal failures may identify a later request without a recoverable prefix.
/// message is borrowed until the callback's host is changed or destroyed.
pub const TypstBatchDiagnostic = struct {
    completed: usize = 0,
    request_index: ?usize = null,
    message: []const u8 = "",
};

/// Request-local immutable values. The host borrows the descriptor and values
/// only for the callback; no callback into Huak is needed during evaluation.
pub const TypstBinding = struct { name: []const u8, value: Value };
/// A member of a typ.module value applied as a show rule. `path` names the
/// member, with '.' between the names of nested members.
pub const TypstShow = struct { value: Value, path: []const u8 };
pub const TypstRequest = struct {
    source: []const u8,
    bindings: []const TypstBinding = &.{},
    /// Applied around the content, outermost first.
    shows: []const TypstShow = &.{},
    /// The code uses `huak` as a whole value, so the host binds it even when
    /// `bindings` is empty.
    whole: bool = false,
};
/// Where Typst code given to the host begins: its module's name and the
/// 0-based line and byte column of the code's first byte in that source.
pub const TypstOrigin = struct { name: []const u8, line: usize, column: usize };
/// Typst file content to make a typ.module from, borrowed for the callback.
/// `name` names the Typst module, as a file's stem would; `bindings` are
/// the Huak values its code reads; `whole` is as in a request; `origin`
/// locates the code.
pub const TypstModule = struct { code: []const u8, name: []const u8, bindings: []const TypstBinding, whole: bool = false, origin: TypstOrigin };

pub const Limits = struct {
    instructions: u64 = 100_000_000,
    call_depth: usize = 1024,
};
pub const Override = struct { name: []const u8, value: []const u8 };
pub const TraceEntry = failures.TraceEntry;
pub const RuntimeDiagnostic = failures.RuntimeDiagnostic;
pub const Error = error{ RuntimeFailed, OutOfMemory };
/// A transferred frame starts at the result register. Its continuation
/// saves the original end of the caller instead of a result index.
pub const Return = union(enum) { external, register: usize, transfer: usize, module_init: u32, default };
const Frame = struct {
    function: u32,
    /// While suspended for a call, this points immediately past its PC.
    ip: usize = 0,
    base: usize,
    destination: Return,
};

/// Keep the address of the charged instruction, independent of the next
/// address in the frame (jumps, returns and batching can all change it).
pub const Cursor = union(enum) {
    initial,
    parameter: *const bytecode.Parameter,
    instruction: Address,
    literal: Address,

    const Address = struct { function: u32, ip: usize, offset: u32 = 0 };

    pub fn location(self: Cursor, program: *const bytecode.Program) bytecode.Location {
        return switch (self) {
            .initial => .{ .module = 0 },
            .parameter => |parameter| .{ .module = parameter.module, .span = parameter.span },
            .instruction, .literal => |address| blk: {
                const function = &program.functions[address.function];
                var result = function.eventLocation(address.ip, address.offset);
                if (self == .literal) result.span.start = function.code[address.ip].b;
                break :blk result;
            },
        };
    }
};

/// One execution owns all mutable state and temporary values. Program is
/// immutable and may be executed by multiple independently created Machines.
/// Keep Program and Host alive until deinit; diagnostic borrows this Machine.
const Machine = @This();

const profile_vm = @import("build_options").profile_vm;
pub const InstructionProbe = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    pub const Kind = enum { dispatch, follow };
    pub const VTable = struct {
        visit: *const fn (*anyopaque, u32, usize, Kind, u64) void,
    };
};

// Dispatch updates the site and paid prefix together. Align the hot
// prefix once per machine so its placement within a cache line is
// independent of the caller's stack. Individual frames stay compact.
cursor: Cursor align(std.atomic.cache_line) = .initial,
steps: u64 = 0,
limits: Limits,
program: *const bytecode.Program,
globals: []Value,
initialized: []bool,
registers: @import("machine/RegisterFile.zig") = .{},
frames: std.ArrayList(Frame) = .empty,

gpa: std.mem.Allocator,
arena: @import("ValueArena.zig"),
host: Host,
module_states: []u8,
pending: std.ArrayList(function_calls.Pending) = .empty,
/// The arena owns both the preparation and execution identities.
identity: *const types.Ownership,
/// The first error ends execution. A diagnostic can be absent or only
/// partly captured if the allocator failed.
failure_cause: ?Error = null,
failure: ?RuntimeDiagnostic = null,
instruction_probe: if (profile_vm) ?InstructionProbe else void = if (profile_vm) null else {},
/// Frames retained by a suspended coordinating execution. They count
/// towards the same limit and keep diagnostic limits in user units.
outer_call_depth: usize = 0,
started: bool = false,
program_state: validation.ProgramState = .unchecked,
inputs: validation.Inputs = .internal,
parameters_prepared: bool = false,
/// Execution-local, reproducible stream; never shared with isolated tasks.
random: std.Random.Xoshiro256 = .init(0),

pub fn init(gpa: std.mem.Allocator, program: *const bytecode.Program, host: Host, limits: Limits) Error!Machine {
    var arena = @import("ValueArena.zig").init(gpa);
    errdefer arena.deinit();
    const globals = try arena.allocator().alloc(Value, program.global_types.len);
    const initialized = try arena.allocator().alloc(bool, globals.len);
    @memset(globals, .unit);
    @memset(initialized, false);
    const module_states = try arena.allocator().alloc(u8, program.modules.len);
    @memset(module_states, 0);
    const identity = try arena.allocator().create(types.Ownership);
    identity.* = .{};
    return .{ .gpa = gpa, .arena = arena, .identity = identity, .program = program, .host = host, .limits = limits, .globals = globals, .initialized = initialized, .module_states = module_states };
}

pub fn deinit(self: *Machine) void {
    self.pending.deinit(self.gpa);
    self.frames.deinit(self.gpa);
    self.registers.deinit(self.gpa);
    self.arena.deinit();
    self.* = undefined;
}

pub fn getGlobal(self: *const Machine, name: []const u8) ?Value {
    for (self.program.global_names, 0..) |candidate, index| {
        if (std.mem.eql(u8, candidate, name)) return self.getGlobalAt(index);
    }
    return null;
}

pub fn getGlobalAt(self: *const Machine, index: usize) ?Value {
    if (index >= self.globals.len or index >= self.initialized.len or !self.initialized[index]) return null;
    return self.globals[index];
}

/// A script failure ends this execution, even if a synchronous host
/// catches the callback error and attempts to resume or call again.
pub inline fn checkFailure(self: *const Machine) Error!void {
    if (self.failure_cause) |cause| return cause;
}

/// Structural comparison performed by a host consumes the same execution
/// budget as bytecode and can fail while traversing a borrowed graph.
pub fn valuesEqual(self: *Machine, left: Value, right: Value) Error!bool {
    try self.checkFailure();
    return @import("machine/operators.zig").valuesEqualExternal(self, left, right) catch |err| failures.record(self, err);
}

fn beginExecution(self: *Machine) Error!void {
    try self.checkFailure();
    if (self.started) return self.fail("an execution cannot be reused; create a new Machine", .{});
    self.started = true;
}

pub fn execute(self: *Machine, overrides: []const Override) Error!Value {
    try self.beginExecution();
    const preloaded = self.parameters_prepared or std.mem.findScalar(bool, self.initialized, true) != null;
    if (!self.parameters_prepared) {
        try self.prepareParameters(overrides);
    } else if (overrides.len != 0) return self.fail("parameters have already been prepared", .{});
    if (self.module_states.len != 0) self.module_states[0] = 1;
    return self.runEntry(null, preloaded) catch |err| failures.record(self, err);
}

/// Copy metadata while its owner is suspended. Proven read-only task
/// inputs borrow collection nodes until join; mutation checks their owner.
pub fn inherit(self: *Machine, parent: *const Machine) Error!void {
    if (self.started or self.program != parent.program) return error.RuntimeFailed;
    @memcpy(self.globals, parent.globals);
    @memcpy(self.initialized, parent.initialized);
    @memcpy(self.module_states, parent.module_states);
    self.program_state = parent.program_state;
    self.parameters_prepared = true;
}

/// Execute the RHS and charge and validate its final store in source order.
/// Only the coordinator publishes the checked value to other tasks.
pub fn executeTask(self: *Machine, task: bytecode.Task) Error!Value {
    try self.beginExecution();
    if (!task.valid(self.program)) return self.fail("invalid bytecode task", .{});
    self.cursor = .{ .instruction = .{ .function = task.function, .ip = task.start } };
    return self.runEntry(&task, true) catch |err| failures.record(self, err);
}

fn runEntry(self: *Machine, task: ?*const bytecode.Task, preloaded: bool) Error!Value {
    const function = if (task) |region| region.function else self.program.entry;
    try function_calls.enter(self, function, .empty, .external);
    if (task) |region| self.frames.items[0].ip = region.start;
    // Fresh parameters have just crossed the validation boundary. The host
    // can replace any slot before execute when it prepared values separately.
    self.inputs = if (preloaded) try .entry(self) else .finite;
    defer self.inputs = .internal;
    return self.runFrames(task);
}

/// Keep a worker failure independently of its temporary arena. The worker's
/// base frame replaces the current frame; enclosing imports/calls remain.
pub fn copyTaskFailure(self: *Machine, child: *const Machine) Error!void {
    try self.checkFailure();
    if (child.failure) |*detail| {
        self.failure = failures.copyTaskDiagnostic(self, detail) catch |err| return failures.record(self, err);
    }
    self.failure_cause = child.failure_cause;
}

/// Scheduling/ownership failures are reported on the coordinating thread.
pub fn taskFailure(self: *Machine, cause: anyerror) Error {
    if (cause == error.OutOfMemory) return failures.record(self, error.OutOfMemory);
    return self.fail("parallel construction failed: {s}", .{@errorName(cause)});
}

pub fn run(self: *Machine, task: ?*const bytecode.Task) Error!Value {
    try self.checkFailure();
    return self.runFrames(task) catch |err| failures.record(self, err);
}

fn runFrames(self: *Machine, task: ?*const bytecode.Task) Error!Value {
    // Tasks and native callbacks may enter without preparing parameters.
    try validation.checkProgram(self);
    const raw = self.inputs == .internal;
    if (raw) self.inputs = .external;
    defer if (raw) {
        self.inputs = .internal;
    };
    return interpreter.run(self, task);
}

pub fn native(self: *Machine) Host {
    self.host.vtable.globals.expose(self);
    return self.host;
}

/// Borrow the function and optional final argument for one synchronous
/// sampling operation. The host must not mutate either graph during the
/// borrow. Script writes go through the ordinary VM validation paths.
pub const Callback = struct {
    machine: *Machine,
    function: Value,
    context: ?Value,

    pub fn init(machine: *Machine, function: Value, context: ?Value) Error!Callback {
        try machine.checkFailure();
        try validate(machine, function);
        if (context) |value| try validate(machine, value);
        return .{ .machine = machine, .function = function, .context = context };
    }

    /// A parametric mapping shares its context with the parameter function.
    pub fn withFunction(self: Callback, function: Value) Error!Callback {
        try self.machine.checkFailure();
        try validate(self.machine, function);
        return .{ .machine = self.machine, .function = function, .context = self.context };
    }

    pub fn invoke(self: Callback, args: []const Value) Error!Value {
        try self.machine.checkFailure();
        for (args) |value| try validate(self.machine, value);
        return self.machine.invokeChecked(self.function, args, self.context) catch |err| failures.record(self.machine, err);
    }

    fn validate(machine: *Machine, value: Value) Error!void {
        return validation.checkFiniteExternal(machine, value) catch |err| failures.record(machine, err);
    }
};

/// Synchronous native-to-script callback; shares globals, limits and trace.
pub fn invokeFunction(self: *Machine, function: Value, args: []const Value) Error!Value {
    return (try Callback.init(self, function, null)).invoke(args);
}

fn invokeChecked(self: *Machine, function: Value, args: []const Value, context: ?Value) Error!Value {
    const depth = self.frames.items.len;
    const pending = self.pending.items.len;
    const base = self.registers.values.items.len;
    const cursor = self.cursor;
    // Host operators and field readers can enter here while the dispatch
    // loop still holds its local PC. Pin their call site through re-entry
    // just as for a bytecode call, then restore the original continuation.
    const saved_ip = if (depth != 0) self.frames.items[depth - 1].ip else 0;
    if (depth != 0 and cursor == .instruction) self.frames.items[depth - 1].ip = cursor.instruction.ip + 1;
    defer {
        self.frames.items.len = depth;
        if (depth != 0) self.frames.items[depth - 1].ip = saved_ip;
        self.pending.items.len = pending;
        self.registers.release(base);
        self.cursor = cursor;
    }
    // A host may pass part of the borrowed argument window straight back.
    // Copy before reserving any frame, even if a default makes the first call.
    // Mapping and projection callbacks take at most two arguments.
    var small: [2]Value = undefined;
    const count = args.len + @as(usize, @intFromBool(context != null));
    const copy = if (count <= small.len) small[0..count] else try self.gpa.alloc(Value, count);
    defer if (count > small.len) self.gpa.free(copy);
    @memcpy(copy[0..args.len], args);
    if (context) |value| copy[args.len] = value;
    return try function_calls.callValue(self, function, .{ .external = copy }, .external) orelse self.runFrames(null);
}

/// Validate/parse CLI values before the native host is constructed. Calling
/// execute(&.{}) subsequently reuses these values without parsing twice.
pub fn prepareParameters(self: *Machine, overrides: []const Override) Error!void {
    try self.checkFailure();
    return self.readParameters(overrides) catch |err| failures.record(self, err);
}

fn readParameters(self: *Machine, overrides: []const Override) Error!void {
    if (self.parameters_prepared) return self.fail("parameters have already been prepared", .{});
    try validation.checkProgram(self);
    for (overrides, 0..) |override, index| {
        for (overrides[0..index]) |earlier| if (std.mem.eql(u8, earlier.name, override.name)) return self.fail("parameter '{s}' was supplied twice", .{override.name});
        var found = false;
        for (self.program.parameters) |parameter| if (parameter.module == 0 and std.mem.eql(u8, parameter.name, override.name)) {
            found = true;
            break;
        };
        if (!found) return self.fail("unknown parameter '{s}'", .{override.name});
    }
    for (self.program.parameters) |*parameter| {
        self.cursor = .{ .parameter = parameter };
        if (parameter.global >= self.globals.len or !self.program.readonly_globals[parameter.global]) return self.fail("invalid bytecode parameter metadata", .{});
        var supplied: ?[]const u8 = null;
        for (overrides) |override| if (parameter.module == 0 and std.mem.eql(u8, parameter.name, override.name)) {
            supplied = override.value;
            break;
        };
        self.globals[parameter.global] = try validation.parameterValue(self, parameter.*, supplied);
        self.initialized[parameter.global] = true;
    }
    self.parameters_prepared = true;
    self.cursor = .initial;
}

pub inline fn remaining(self: *const Machine) u64 {
    return self.limits.instructions -| self.steps;
}

pub inline fn selectInstruction(self: *Machine, ip: usize) void {
    self.cursor.instruction.ip = ip;
    self.cursor.instruction.offset = 0;
}

pub inline fn nextEvent(self: *Machine) Error!void {
    self.cursor.instruction.offset += 1;
    try self.charge(1);
}

/// A successful fetch owns its first step. Report the cumulative budget
/// before that step so the next fetch delimits any extra charges.
pub inline fn observeInstruction(self: *Machine, kind: InstructionProbe.Kind) void {
    if (profile_vm) {
        if (self.instruction_probe) |probe| {
            const address = self.cursor.instruction;
            probe.vtable.visit(probe.ptr, address.function, address.ip, kind, self.steps - 1);
        }
    }
}

/// Logical work within a single PC. Group only steps with no intervening
/// effect, failure or change of source location. Keep the paid prefix.
pub inline fn charge(self: *Machine, count: u64) Error!void {
    if (count == 1) {
        if (self.steps >= self.limits.instructions) return self.exhausted();
    } else if (count > self.remaining()) {
        self.steps += self.remaining();
        return self.exhausted();
    }
    self.steps += count;
}

pub noinline fn exhausted(self: *Machine) Error {
    return self.fail("instruction limit ({d}) exceeded", .{self.limits.instructions});
}

pub inline fn fail(self: *Machine, comptime format: []const u8, args: anytype) Error {
    return failures.report(self, "", format, args);
}

test {
    _ = @import("machine/builtin_calls.zig");
    _ = @import("machine/templates.zig");
    _ = @import("machine/operators.zig");
    _ = @import("tests/machine/equality.zig");
    _ = @import("tests/machine/numeric_inputs.zig");
    _ = @import("machine/iteration.zig");
    _ = @import("tests/machine/aggregates.zig");
    _ = @import("tests/machine/collections.zig");
    _ = @import("tests/machine/validation.zig");
    _ = @import("tests/machine/callbacks.zig");
    _ = @import("tests/machine/function_calls.zig");
    _ = @import("tests/machine/transfer.zig");
    _ = @import("tests/machine/fusion.zig");
    _ = @import("tests/machine/addressing.zig");
    _ = @import("tests/machine/interpreter.zig");
    _ = @import("tests/machine/registers.zig");
    _ = @import("tests/machine/scalars.zig");
    _ = @import("tests/machine/parameters.zig");
    _ = @import("tests/machine/failures.zig");
    _ = @import("tests/machine/budget.zig");
    _ = @import("tests/machine/scheduling.zig");
    _ = @import("tests/machine/ranges.zig");
    _ = @import("tests/machine/iteration.zig");
    _ = @import("tests/machine/slices.zig");
    _ = @import("tests/machine/list_append.zig");
    _ = @import("tests/machine/literal_append.zig");
    _ = @import("tests/machine/text_batch.zig");
    _ = @import("tests/machine/typst_captures.zig");
}
