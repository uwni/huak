//! Linear bytecode with source positions. No AST is needed during execution.
const std = @import("std");
pub const types = @import("types.zig");
pub const source = @import("source.zig");
pub const Type = types.Type;
pub const Value = types.Value;
pub const Span = source.Span;
pub const PrecedenceGroup = @import("precedence.zig").Group;
pub const function_types = @import("function_types.zig");
pub const FunctionType = function_types.FunctionType;
const Bytecode = @This();

pub const Instruction = @import("Instruction.zig");
pub const Function = @import("Function.zig");
pub const registers = @import("registers.zig");
pub const Op = Instruction.Op;
pub const TypstCaptures = Instruction.TypstCaptures;

/// A template expansion can put code from a different source module into
/// a function. An omitted origin in hand-built bytecode inherits its module.
pub const Location = struct {
    module: u32 = std.math.maxInt(u32),
    span: Span = .{ .start = 0, .end = 0 },
};

/// Indexed by logical event. Omit the module column when all events
/// inherit the function's source and both byte offsets fit in 16 bits.
pub const SourceMap = union(enum) {
    local: []const Local,
    compact: []const Entry,
    wide: []const Location,

    pub const Local = struct { start: u16, end: u16 };
    pub const Entry = struct { module: u32, start: u32, end: u32 };

    pub fn init(allocator: std.mem.Allocator, module: u32, locations: []const Location) !SourceMap {
        var local = locations.len != 0;
        for (locations) |value| {
            const limit = @max(value.span.start, value.span.end);
            if (limit > std.math.maxInt(u32)) return .{ .wide = try allocator.dupe(Location, locations) };
            if (limit > std.math.maxInt(u16) or (value.module != module and value.module != std.math.maxInt(u32))) local = false;
        }
        if (local) {
            const entries = try allocator.alloc(Local, locations.len);
            for (locations, entries) |value, *entry| {
                entry.* = .{ .start = @intCast(value.span.start), .end = @intCast(value.span.end) };
            }
            return .{ .local = entries };
        }
        const entries = try allocator.alloc(Entry, locations.len);
        for (locations, entries) |value, *entry| {
            entry.* = .{ .module = value.module, .start = @intCast(value.span.start), .end = @intCast(value.span.end) };
        }
        return .{ .compact = entries };
    }

    pub fn len(self: SourceMap) usize {
        return switch (self) {
            inline else => |entries| entries.len,
        };
    }

    pub fn get(self: SourceMap, ip: usize) Location {
        switch (self) {
            inline .local, .compact => |entries| {
                if (ip >= entries.len) return .{};
                const entry = entries[ip];
                const module = if (@TypeOf(entry) == Local) std.math.maxInt(u32) else entry.module;
                return .{ .module = module, .span = .{ .start = entry.start, .end = entry.end } };
            },
            .wide => |entries| return if (ip < entries.len) entries[ip] else .{},
        }
    }
};

pub const Parameter = struct { name: []const u8, kind: Type, default: ?Value, global: u32, span: Span, module: u32 = 0 };
/// Persistent call syntax. Its strings and resolved group belong to Program.
pub const MixfixForm = struct { head: []const u8, parts: []const ?[]const u8, group: u32 };
/// Public binding metadata. Globals are read after execution; functions, types
/// and namespaces resolve during compilation. Export never performs rendering.
pub const Export = struct {
    name: []const u8,
    target: union(enum) { global: u32, function: u32, template: u32, block: u32, builtin: @import("builtin.zig").Id, precedence: u32, record: u32, namespace: u32 },
    span: Span,
    /// Templates by role: [0] begins with the head word, [1] has an argument
    /// before it.
    mixfix: [2][]const MixfixForm = .{ &.{}, &.{} },
};
pub const Module = struct { name: []const u8, source_text: []const u8, entry: u32, exports: []const Export };
/// A proven isolated picture computation. [start, end) evaluates its RHS;
/// end identifies the store_global checked by the worker and committed in order.
pub const Task = struct {
    function: u32,
    start: u32,
    end: u32,
    global: u32,
    reads: []const u32,
    uses_typst: bool = false,

    /// Only parameterless entries can start mid-frame. The source register
    /// still needs its ordinary initialization check at the store's PC.
    pub fn valid(self: Task, program: *const Program) bool {
        if (self.function >= program.functions.len or !program.isEntry(self.function)) return false;
        const f = &program.functions[self.function];
        if (f.parameters.len != 0 or self.start >= self.end or self.end >= f.code.len) return false;
        if (f.code[self.start].op == .finish_result) return false;
        _ = f.code[self.start].registers(f.frame_len) catch return false;
        const store = f.code[self.end];
        _ = store.registers(f.frame_len) catch return false;
        return store.op == .store_global and store.a == self.global and
            self.global < program.global_types.len and self.global < program.readonly_globals.len and !program.readonly_globals[self.global];
    }
};
/// Adjacent tasks in one basic block. end is after the final store_global.
/// A read binds to an earlier producer in this region, or to its entry snapshot.
pub const TaskRegion = struct {
    function: u32,
    start: u32,
    end: u32,
    tasks: []const Task,
    /// Linked cost of the contiguous RHSs and stores, excluding callee work.
    /// An omitted total denotes a hand-built one-step-per-event region.
    minimum_steps: u32 = 0,

    /// The RHS and terminal store of every task run straight through.
    pub fn minimumSteps(self: TaskRegion, program: *const Program) usize {
        if (self.minimum_steps != 0) return self.minimum_steps;
        const f = &program.functions[self.function];
        return f.firstStep(self.end) - f.firstStep(self.start);
    }
};
pub const RecordField = struct { name: []const u8, kind: Type, span: Span, default_function: ?u32 = null };
pub const Record = struct {
    name: []const u8,
    module: u32 = 0,
    fields: []const RecordField,
    /// Leading fields declared inside `struct Name(...)` are positional-only;
    /// fields in the struct body (`positional_count..fields.len`) are named-only.
    positional_count: usize = 0,

    pub fn requiredNamedField(self: Record) ?[]const u8 {
        for (self.fields[self.positional_count..]) |field| if (field.default_function == null) return field.name;
        return null;
    }

    pub fn requiredPositionalCount(self: Record) usize {
        var count = self.positional_count;
        while (count != 0 and self.fields[count - 1].default_function != null) count -= 1;
        return count;
    }

    /// Whether a positional-only call (such as a mixfix template) with `count`
    /// positional arguments can construct this struct.
    pub fn acceptsPositionalCount(self: Record, count: usize) bool {
        if (self.requiredNamedField() != null) return false;
        return count >= self.requiredPositionalCount() and count <= self.positional_count;
    }
};
/// slots[source index] identifies its destination parameter. Every destination
/// must be supplied once, including defaults evaluated by compiler-emitted code.
pub const ArgumentBinding = struct {
    slots: []const u32,
    parameter_count: u32,

    pub fn apply(self: ArgumentBinding, comptime T: type, allocator: std.mem.Allocator, args: []T) error{ OutOfMemory, InvalidBindingCount, InvalidBindingSlot }!void {
        if (self.slots.len != args.len or self.parameter_count != args.len) return error.InvalidBindingCount;
        const ordered = try allocator.alloc(T, args.len);
        defer allocator.free(ordered);
        const supplied = try allocator.alloc(bool, args.len);
        defer allocator.free(supplied);
        @memset(supplied, false);
        for (args, self.slots) |arg, slot| {
            if (slot >= args.len or supplied[slot]) return error.InvalidBindingSlot;
            ordered[slot] = arg;
            supplied[slot] = true;
        }
        @memcpy(args, ordered);
    }
};

/// A declared result or a variadic element type. In the latter case the
/// preceding fixed parameters live in locals, followed by one list slot.
pub const Binding = struct {
    kind: Type,
    fixed: Instruction.Window = .{ .base = 0, .len = 0 },

    /// The fetch pays for packing. A non-empty prefix also needs the
    /// original argument reversal, then each local has a store event.
    pub fn extraSteps(self: Binding) u64 {
        return @as(u64, self.fixed.len) + 1 + self.reorder();
    }

    pub fn reorder(self: Binding) u32 {
        return @intFromBool(self.fixed.len != 0);
    }

    pub fn valid(self: Binding, locals: []const Type, supplied: u32) bool {
        return locals.len != 0 and self.fixed.len <= supplied and self.fixed.fits(locals.len - 1) and
            locals[self.fixed.base + self.fixed.len].is(.list);
    }
};

pub const TypeFormatter = struct {
    records: []const Record,
    function_types: []const FunctionType = &.{},
    kind: Type,

    pub fn format(self: TypeFormatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try function_types.formatType(self.records, self.function_types, self.kind, writer);
    }
};

pub fn fmtType(records: []const Record, table: []const FunctionType, kind: Type) TypeFormatter {
    return .{ .records = records, .function_types = table, .kind = kind };
}
pub const Output = struct {
    /// The name of the output `default` makes, which a host chooses
    /// where it names none.
    pub const default_name = "default";

    name: []const u8,
    global: u32,
    span: Span,
};

pub const Program = struct {
    outputs: []const Output = &.{},
    arena: std.heap.ArenaAllocator,
    source_text: []const u8,
    name: []const u8,
    functions: []const Function,
    constants: []const Value,
    records: []const Record = &.{},
    function_types: []const FunctionType = &.{},
    argument_bindings: []const ArgumentBinding = &.{},
    bindings: []const Binding = &.{},
    argument_names: []const []const ?[]const u8 = &.{},
    parameters: []const Parameter,
    exports: []const Export = &.{},
    modules: []const Module = &.{},
    groups: []const PrecedenceGroup = &.{},
    global_names: []const []const u8,
    global_types: []const Type,
    readonly_globals: []const bool,
    entry: u32 = 0,
    /// Compiler effect proofs, valid only for this immutable linked program.
    /// Hand-built code and rewrites must leave this empty. The scheduler
    /// checks plan structure, not the transitive effects of arbitrary calls.
    task_regions: []const TaskRegion = &.{},

    pub fn outputNamed(self: *const Program, name: []const u8) ?*const Output {
        for (self.outputs) |*output| if (std.mem.eql(u8, output.name, name)) return output;
        return null;
    }

    pub fn isEntry(self: *const Program, index: usize) bool {
        if (self.entry == index) return true;
        for (self.modules) |module| if (module.entry == index) return true;
        return false;
    }

    pub fn fmtType(self: *const Program, kind: Type) TypeFormatter {
        return Bytecode.fmtType(self.records, self.function_types, kind);
    }

    pub fn deinit(self: *Program) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Marks the first instruction of every basic block: entry 0, jump targets,
/// and instructions immediately following control-flow terminators.
pub fn blockStarts(allocator: std.mem.Allocator, code: []const Instruction) std.mem.Allocator.Error![]bool {
    const starts = try allocator.alloc(bool, code.len);
    markStarts(bool, starts, code, true);
    return starts;
}

pub fn markStarts(comptime T: type, starts: []T, code: []const Instruction, comptime mark: T) void {
    @memset(starts, std.mem.zeroes(T));
    if (code.len == 0) return;
    starts[0] = mark;
    for (code, 0..) |instruction, ip| {
        if (instruction.target()) |to| {
            if (to < code.len) starts[to] = mark;
        } else if (instruction.op.info().flow == .next) continue;
        if (ip + 1 < code.len) starts[ip + 1] = mark;
    }
}

/// Each consumer supplies its own per-block state and index width.
/// The instruction-to-block map doubles as the start bitmap until the
/// forward scan replaces each marker with the enclosing block index.
pub fn blockLayout(comptime Block: type, allocator: std.mem.Allocator, code: []const Instruction, owners: []@FieldType(Block, "start")) ![]Block {
    const Index = @FieldType(Block, "start");
    std.debug.assert(code.len == owners.len);
    // A full index range still needs one extra value for the exclusive end.
    if (code.len -| 1 > std.math.maxInt(Index)) return error.BytecodeCapacity;
    const end = std.math.cast(@FieldType(Block, "end"), code.len) orelse return error.BytecodeCapacity;
    markStarts(Index, owners, code, 1);
    const blocks = try allocator.alloc(Block, std.mem.countScalar(Index, owners, 1));
    var count: usize = 0;
    for (owners, 0..) |*owner, ip| {
        if (owner.* != 0) {
            if (count != 0) blocks[count - 1].end = @intCast(ip);
            blocks[count] = .{ .start = @intCast(ip), .end = end };
            count += 1;
        }
        owner.* = @intCast(count - 1);
    }
    return blocks;
}

test {
    _ = @import("tests/bytecode.zig");
    _ = registers;
}
