//! The operand, result, control and effect schema of one logical operation.
const std = @import("std");
const Instruction = @import("Instruction.zig");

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
    /// Normalize a range (a=0) or list (a=1) into current, stop and step.
    iterate_init,
    /// Install three private locals at b. Yield the first value or jump
    /// to a with unit. Both edges replace the triple at dst with one value.
    iterate_test,
    /// Advance the state at b. Jump to a with a value or exit with unit.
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
    /// Append one element without spreading a nested list. Optional
    /// one-based cursor for a capacity hint in a (allocated code: dst).
    /// It is never required to compute or validate either operand.
    list_collect,
    index,
    set_index,
    /// object, start, stop, step -> new shallow list. a=1 omits stop;
    /// its slot is unit. a=0 requires an explicit integer stop.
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

    pub fn info(self: Op) Info {
        return descriptions.get(self);
    }

    /// Data still to decode after accounting for the frame accesses.
    /// A field and a Typst request can each occupy both immediates.
    pub fn immediate(self: Op) enum {
        none,
        constant,
        global,
        local,
        target,
        module,
        arguments,
        field,
        append,
        cursor,
        count,
        mode,
        typst,
    } {
        const shape = self.info();
        if (shape.flow.hasTarget()) return .target;
        switch (shape.effect) {
            .read_global, .write_global => return .global,
            .read_local, .write_local => return .local,
            .import_module, .check_module => return .module,
            .typst => return .typst,
            else => {},
        }
        switch (shape.pool) {
            .value => return .constant,
            .string => return .field,
            .none => {},
        }
        return switch (shape.inputs) {
            .none => .none,
            .ab => if (self == .list_collect) .cursor else .none,
            .b => |count| switch (count) {
                .entries, .elements => .count,
                .iterable => .mode,
                else => if (shape.extra == .slice) .mode else .none,
            },
            .dst => |count| switch (count) {
                .arguments, .callable => .arguments,
                .target_items => .append,
                else => .none,
            },
        };
    }

    fn describe(self: Op) Info {
        return switch (self) {
            .constant => .{ .pool = .value },
            .load_global => .{ .effect = .read_global },
            .store_global => .{ .inputs = .{ .b = .one }, .outputs = .none, .effect = .write_global },
            .load_local => .{ .effect = .read_local },
            .store_local => .{ .inputs = .{ .b = .one }, .outputs = .none, .effect = .write_local },
            .pop => .{ .inputs = .{ .b = .one }, .outputs = .none, .failure = .structural },
            // Materialize once. Both destinations share the resulting identity.
            .duplicate => .{ .inputs = .{ .b = .one }, .outputs = .two },
            .positive => .{ .inputs = .{ .b = .one }, .numeric = .same },
            .negate => .{ .inputs = .{ .b = .one }, .numeric = .same, .effect = .operator },
            .logical_not => .{ .inputs = .{ .b = .one } },
            .add, .subtract, .multiply, .remainder => .{ .inputs = .ab, .numeric = .same, .effect = .operator },
            .divide, .power => .{ .inputs = .ab, .numeric = .number, .effect = .operator },
            .equal, .not_equal => .{ .inputs = .ab, .numeric = .boolean, .effect = .read_object, .extra = .equality },
            .less, .less_equal, .greater, .greater_equal => .{ .inputs = .ab, .numeric = .boolean },
            .jump => .{ .flow = .jump, .outputs = .none, .failure = .structural },
            .jump_if_false => .{ .flow = .branch, .inputs = .{ .b = .one }, .outputs = .none },
            .iterate_init => .{ .inputs = .{ .b = .iterable }, .outputs = .three, .effect = .read_object },
            .iterate_test => .{ .inputs = .{ .dst = .three }, .flow = .branch, .effect = .iteration, .extra = .iteration },
            .iterate_advance => .{ .flow = .branch, .effect = .iteration, .extra = .iteration },
            .call => .{ .inputs = .{ .dst = .arguments }, .effect = .call },
            .call_builtin => .{ .inputs = .{ .dst = .arguments }, .effect = .builtin },
            .call_value => .{ .inputs = .{ .dst = .callable }, .effect = .call },
            .bind_function => .{ .inputs = .{ .dst = .callable }, .effect = .construct },
            .import_module => .{ .outputs = .none, .effect = .import_module },
            .check_module => .{ .outputs = .none, .effect = .check_module },
            .return_value => .{ .inputs = .{ .b = .one }, .outputs = .none, .flow = .stop },
            .make_vec2 => .{ .inputs = .ab },
            .make_vec3 => .{ .inputs = .{ .b = .three } },
            .make_list => .{ .inputs = .{ .b = .elements }, .effect = .construct },
            .make_dict => .{ .inputs = .{ .b = .entries }, .effect = .construct },
            .make_record => .{ .inputs = .{ .dst = .arguments }, .effect = .construct },
            .bind_arguments => .{ .inputs = .{ .dst = .arguments }, .outputs = .arguments },
            .list_append => .{ .inputs = .ab, .outputs = .none, .effect = .mutate },
            .list_append_items => .{ .inputs = .{ .dst = .target_items }, .outputs = .none, .effect = .mutate, .failure = .literal_then_target },
            .list_collect => .{ .inputs = .ab, .outputs = .none, .effect = .mutate },
            .index => .{ .inputs = .ab, .effect = .read_object },
            .set_index => .{ .inputs = .{ .b = .three }, .outputs = .none, .effect = .mutate },
            .slice => .{ .inputs = .{ .b = .four }, .effect = .read_object, .extra = .slice },
            // a names the field, b is the optional one-based record field index.
            .field => .{ .inputs = .{ .dst = .one }, .pool = .string, .effect = .field },
            .set_field => .{ .inputs = .{ .dst = .two }, .outputs = .none, .pool = .string, .effect = .mutate },
            .typst => .{ .inputs = .{ .dst = .captures }, .pool = .string, .effect = .typst },
            .typst_module => .{ .inputs = .{ .dst = .named_captures }, .pool = .string, .effect = .typst },
            .typst_metrics => .{ .inputs = .{ .dst = .captures }, .effect = .typst },
            .halt => .{ .outputs = .none, .flow = .stop, .failure = .structural },
        };
    }
};

const descriptions = table: {
    var entries: std.EnumArray(Op, Info) = undefined;
    for (std.enums.values(Op)) |op| entries.set(op, op.describe());
    break :table entries;
};

pub const Flow = enum {
    next,
    jump,
    branch,
    stop,

    pub fn hasTarget(self: Flow) bool {
        return self == .jump or self == .branch;
    }
};

/// External dependencies in addition to explicit temporary operands.
/// An operator can enter the host for handles. A field read can also enter
/// the host. Calls require a callee or builtin-specific effect proof.
pub const Effect = enum {
    value,
    read_global,
    write_global,
    read_local,
    write_local,
    iteration,
    operator,
    construct,
    read_object,
    mutate,
    field,
    call,
    builtin,
    import_module,
    check_module,
    typst,
};

pub const Info = struct {
    /// Binary sources are independent. Other inputs form a contiguous
    /// window starting at b or, when both immediates are occupied, at dst.
    /// A dst window is exclusive staging space. Read all arguments before
    /// committing results, including across callbacks. No still-live value
    /// may be lost to the overwrite. A zero-argument call still writes dst.
    inputs: union(enum) { none, ab, b: Count, dst: Count } = .none,
    outputs: Count = .one,
    flow: Flow = .next,
    effect: Effect = .value,
    /// Constant pool reference in a.
    pool: enum { none, value, string } = .none,
    /// Result tag for homogeneous int or number inputs only.
    numeric: enum { unsupported, same, number, boolean } = .unsupported,
    /// Malformed code and exhausted budgets can fail on any instruction.
    /// Literal validation uses b as the RHS start before target checks.
    failure: enum { structural, checked, literal_then_target } = .checked,
    /// Additional ticks at this PC, including the root pair for equality.
    /// Re-entered code (calls and module initializers) pays at its own PCs.
    extra: enum { none, equality, slice, iteration } = .none,

    pub fn binaryNumeric(self: Info) bool {
        return self.numeric != .unsupported and self.inputs == .ab;
    }
};

const Count = enum {
    none,
    one,
    two,
    three,
    four,
    iterable,
    elements,
    entries,
    arguments,
    callable,
    target_items,
    captures,
    named_captures,

    pub fn resolve(count: Count, ins: Instruction) ?u32 {
        return switch (count) {
            .none => 0,
            .one => 1,
            .two => 2,
            .three => 3,
            .four => 4,
            .iterable => if (ins.a == 0) 3 else 1,
            .elements => ins.a,
            .entries => std.math.mul(u32, ins.a, 2) catch null,
            .arguments => ins.b,
            .callable => std.math.add(u32, ins.b, 1) catch null,
            .target_items => std.math.add(u32, ins.a, 1) catch null,
            .captures, .named_captures => @as(u32, ins.typstCaptures().pairs) * 2 + @intFromBool(count == .named_captures),
        };
    }
};
