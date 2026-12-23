//! Linear bytecode with source positions. No AST is needed during execution.
const std = @import("std");
pub const types = @import("types.zig");
pub const source = @import("source.zig");
pub const Type = types.Type;
pub const Value = types.Value;
pub const Span = source.Span;
pub const PrecedenceGroup = @import("precedence.zig").Group;
const Bytecode = @This();

pub const Op = enum {
    constant,
    load_global,
    store_global,
    load_local,
    store_local,
    pop,
    duplicate,
    add,
    subtract,
    multiply,
    divide,
    remainder,
    power,
    positive,
    negate,
    logical_not,
    equal,
    not_equal,
    less,
    less_equal,
    greater,
    greater_equal,
    jump,
    jump_if_false,
    iterate_init,
    iterate_test,
    iterate_advance,
    call,
    call_builtin,
    /// Callee followed by b arguments; a=0 is positional, otherwise names[a-1].
    call_value,
    bind_function,
    import_module,
    check_module,
    return_value,
    make_vec2,
    make_vec3,
    make_list,
    /// a key/value pairs, in source order.
    make_dict,
    /// a=Program.records index, b=complete field count.
    make_record,
    /// Reorder already evaluated arguments. a=descriptor, b=source count.
    bind_arguments,
    list_append,
    /// target, a literal items -> no result. b=RHS span start; span=append.
    /// Materializes and validates the items before checking the target.
    list_append_items,
    index,
    set_index,
    /// object, start, stop, step -> new shallow list. a=1 omits stop;
    /// its stack slot is unit. a=0 requires an explicit integer stop.
    slice,
    field,
    set_field,
    /// Typst content constant a and captured (name, value) pairs -> text; b
    /// is a TypstCaptures. A pair named `.member.path` applies that member
    /// of its typ.module value around the content; these follow the data
    /// pairs, outermost first.
    typst,
    /// Typst file content constant a, a name string and captured (name,
    /// value) pairs -> a typ.module of that name snapshotting the data; b is
    /// a TypstCaptures. The span covers exactly the code in its module source.
    typst_module,
    /// `.member.path` pairs, as typst takes its shows -> the font metrics of
    /// the text style typ content starts in under those shows; b is a
    /// TypstCaptures.
    typst_metrics,
    halt,
};
/// Operand b of typst, typst_module and typst_metrics.
pub const TypstCaptures = packed struct(u32) {
    /// (name, value) pairs on the stack.
    pairs: u31 = 0,
    /// The code uses `huak` as a whole value, so the host binds it even when
    /// no member is captured.
    whole: bool = false,
};
pub const Instruction = struct {
    pub fn moduleReady(self: Instruction, states: []const u8) bool {
        return self.a < states.len and states[self.a] == 2;
    }

    op: Op,
    a: u32 = 0,
    b: u32 = 0,

    pub const StackEffect = struct { consumed: usize, produced: usize };

    pub fn typstCaptures(self: Instruction) TypstCaptures {
        return @bitCast(self.b);
    }

    /// Stack changes within the current frame. Callee/module execution is
    /// represented by its net effect, independently of the analysis being run.
    pub fn stackEffect(self: Instruction) StackEffect {
        return switch (self.op) {
            .constant, .load_global, .load_local => .{ .consumed = 0, .produced = 1 },
            // Each captured name is followed by its current value on the stack.
            .typst, .typst_metrics => .{ .consumed = @as(usize, self.typstCaptures().pairs) * 2, .produced = 1 },
            .typst_module => .{ .consumed = @as(usize, self.typstCaptures().pairs) * 2 + 1, .produced = 1 },
            .store_global, .store_local, .pop, .jump_if_false, .return_value => .{ .consumed = 1, .produced = 0 },
            .list_append => .{ .consumed = 2, .produced = 0 },
            .list_append_items => .{ .consumed = @as(usize, self.a) + 1, .produced = 0 },
            .set_index => .{ .consumed = 3, .produced = 0 },
            .set_field => .{ .consumed = 2, .produced = 0 },
            .duplicate => .{ .consumed = 1, .produced = 2 },
            .positive, .negate, .logical_not, .field => .{ .consumed = 1, .produced = 1 },
            .add, .subtract, .multiply, .divide, .remainder, .power, .equal, .not_equal, .less, .less_equal, .greater, .greater_equal, .make_vec2, .index => .{ .consumed = 2, .produced = 1 },
            .make_vec3 => .{ .consumed = 3, .produced = 1 },
            .slice => .{ .consumed = 4, .produced = 1 },
            .iterate_init => .{ .consumed = if (self.a == 0) 3 else 1, .produced = 3 },
            .iterate_test => .{ .consumed = 3, .produced = 2 },
            .iterate_advance => .{ .consumed = 3, .produced = 2 },
            .call, .call_builtin => .{ .consumed = self.b, .produced = 1 },
            .call_value, .bind_function => .{ .consumed = @as(usize, self.b) + 1, .produced = 1 },
            .make_list => .{ .consumed = self.a, .produced = 1 },
            .make_dict => .{ .consumed = std.math.mul(usize, self.a, 2) catch std.math.maxInt(usize), .produced = 1 },
            .make_record => .{ .consumed = self.b, .produced = 1 },
            // The compiler fills b with the count and emits only complete
            // mappings. Program-aware consumers can inspect the descriptor.
            .bind_arguments => .{ .consumed = self.b, .produced = self.b },
            .jump, .import_module, .check_module, .halt => .{ .consumed = 0, .produced = 0 },
        };
    }

    /// Possible next instructions in this frame; callers validate destinations
    /// against their code slice. ip must identify the current instruction.
    pub fn successors(self: Instruction, ip: usize) [2]?usize {
        return switch (self.op) {
            .return_value, .halt => .{ null, null },
            .jump => .{ self.a, null },
            .jump_if_false => .{ self.a, ip + 1 },
            else => .{ ip + 1, null },
        };
    }
};
/// A template expansion can put code from a different source module into
/// a function. An omitted origin in hand-built bytecode inherits its module.
pub const Location = struct {
    module: u32 = std.math.maxInt(u32),
    span: Span = .{ .start = 0, .end = 0 },
};

/// Indexed by instruction address. A wide source never has its offsets
/// truncated; only functions using such offsets need a full-width table.
pub const SourceMap = union(enum) {
    compact: []const Entry,
    wide: []const Location,

    pub const Entry = struct { module: u32, start: u32, end: u32 };

    pub fn init(allocator: std.mem.Allocator, locations: []const Location) !SourceMap {
        for (locations) |value| if (@max(value.span.start, value.span.end) > std.math.maxInt(u32))
            return .{ .wide = try allocator.dupe(Location, locations) };
        const entries = try allocator.alloc(Entry, locations.len);
        for (locations, entries) |value, *entry| {
            entry.* = .{ .module = value.module, .start = @intCast(value.span.start), .end = @intCast(value.span.end) };
        }
        return .{ .compact = entries };
    }

    fn get(self: SourceMap, ip: usize) Location {
        switch (self) {
            .compact => |entries| {
                if (ip >= entries.len) return .{};
                const entry = entries[ip];
                return .{ .module = entry.module, .span = .{ .start = entry.start, .end = entry.end } };
            },
            .wide => |entries| return if (ip < entries.len) entries[ip] else .{},
        }
    }
};

pub const Function = struct {
    module: u32 = 0,
    name: []const u8,
    code: []const Instruction,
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

    pub fn location(self: *const Function, ip: usize) Location {
        var value = self.locations.get(ip);
        if (value.module == std.math.maxInt(u32)) value.module = self.module;
        return value;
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
};
pub const Parameter = struct { name: []const u8, kind: Type, default: ?Value, global: u32, span: Span, module: u32 = 0 };
/// Persistent call syntax. Its strings and resolved group belong to Program.
pub const MixfixForm = struct { head: []const u8, parts: []const ?[]const u8, group: u32 };
/// Public binding metadata. Globals are read after execution; functions, types
/// and namespaces resolve during compilation. Export never performs rendering.
pub const Export = struct {
    name: []const u8,
    target: union(enum) { global: u32, function: u32, block: u32, builtin: @import("builtin.zig").Id, precedence: u32, record: u32, namespace: u32 },
    span: Span,
    /// Templates by role: [0] begins with the head word, [1] has an argument
    /// before it.
    mixfix: [2][]const MixfixForm = .{ &.{}, &.{} },
};
pub const Module = struct { name: []const u8, source_text: []const u8, entry: u32, exports: []const Export };
/// A proven isolated picture computation. [start, end) evaluates its RHS;
/// end identifies the following store_global, which the coordinator commits.
pub const Task = struct {
    function: u32,
    start: u32,
    end: u32,
    global: u32,
    reads: []const u32,
    uses_typst: bool = false,
};
/// Adjacent tasks in one basic block. end is after the final store_global.
/// A read binds to an earlier producer in this region, or to its entry snapshot.
pub const TaskRegion = struct { function: u32, start: u32, end: u32, tasks: []const Task };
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

pub const TypeFormatter = struct {
    records: []const Record,
    kind: Type,

    pub fn format(self: TypeFormatter, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .builtin => |b| try writer.writeAll(b.name()),
            .nominal => |index| try writer.writeAll(if (index < self.records.len) self.records[index].name else "struct"),
            .optional => |inner| switch (inner) {
                .builtin => |b| try writer.writeAll(b.optionalName()),
                .nominal => |index| {
                    try writer.writeAll(if (index < self.records.len) self.records[index].name else "struct");
                    try writer.writeByte('?');
                },
            },
        }
    }
};

pub fn fmtType(records: []const Record, kind: Type) TypeFormatter {
    return .{ .records = records, .kind = kind };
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
    argument_bindings: []const ArgumentBinding = &.{},
    argument_names: []const []const ?[]const u8 = &.{},
    parameters: []const Parameter,
    exports: []const Export = &.{},
    modules: []const Module = &.{},
    groups: []const PrecedenceGroup = &.{},
    global_names: []const []const u8,
    global_types: []const Type,
    readonly_globals: []const bool,
    entry: u32 = 0,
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
        return Bytecode.fmtType(self.records, kind);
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

fn markStarts(comptime T: type, starts: []T, code: []const Instruction, comptime mark: T) void {
    @memset(starts, std.mem.zeroes(T));
    if (code.len == 0) return;
    starts[0] = mark;
    for (code, 0..) |instruction, ip| switch (instruction.op) {
        .jump, .jump_if_false => {
            if (instruction.a < code.len) starts[instruction.a] = mark;
            if (ip + 1 < code.len) starts[ip + 1] = mark;
        },
        .return_value, .halt => if (ip + 1 < code.len) {
            starts[ip + 1] = mark;
        },
        else => {},
    };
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
}
