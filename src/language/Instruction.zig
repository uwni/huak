//! One fixed-width instruction per PC. Unallocated expressions and their
//! assigned frame-relative registers share the same instruction format.
//! Each PC retains its own source map entry and costs one tick before any
//! checks or writes. Logical steps sharing one origin can use the same PC.
const std = @import("std");
const Instruction = @This();

op: Op,
mode: Mode = .unallocated,
follow: Follow = .none,
/// On a direct call the caller can surrender its temporary suffix from
/// dst to the callee. On return only dst is defined in that suffix. The
/// default contract for arbitrary register layouts preserves all other slots.
transfer: bool = false,
dst: u32 = 0,
a: u32 = 0,
b: u32 = 0,

/// Dispatch the successor in the same turn. Its actual opcode, register,
/// mode, charge and origin still apply, even for externally supplied code.
pub const Follow = enum { none, branch, bind };

pub fn follower(self: Instruction, next: Instruction) Follow {
    if (next.mode != .tagged or next.b != self.dst) return .none;
    if (next.op == .jump_if_false and self.op.info().numeric == .boolean) return .branch;
    if (next.op == .store_local and (self.op.info().effect == .iteration or self.mode.inputs() != null)) return .bind;
    return .none;
}

/// Numeric operands after register allocation. A stored float may still
/// be a dimensionless quantity. In that case use quantity semantics, even
/// for comparisons with an integer. A literal number requires the f64 tag.
pub const Scalar = enum { int, number, quantity, float };

/// A numeric mode describes ordered inputs. Conversions are attached to
/// their original assignment PC, so no new tick or failure site is needed.
/// A dead PC retains its opcode, immediates and location for inspection
/// and static analysis. It cannot be used as an execution or task entry.
pub const Mode = enum {
    unallocated,
    dead,
    tagged,
    int,
    number,
    quantity,
    float,
    int_number,
    number_int,
    int_quantity,
    quantity_int,
    number_quantity,
    quantity_number,
    int_float,
    float_int,
    number_float,
    float_number,
    quantity_float,
    float_quantity,
    to_number,
    to_length,
    to_angle,

    // A homogeneous mode also describes one unary input.
    const pairs = [4][4]Mode{
        .{ .int, .int_number, .int_quantity, .int_float },
        .{ .number_int, .number, .number_quantity, .number_float },
        .{ .quantity_int, .quantity_number, .quantity, .quantity_float },
        .{ .float_int, .float_number, .float_quantity, .float },
    };

    pub fn binary(left: Scalar, right: Scalar) Mode {
        return pairs[@backingInt(left)][@backingInt(right)];
    }

    const operands = table: {
        var entries = std.EnumArray(Mode, ?[2]Scalar).initFill(null);
        for (pairs, std.enums.values(Scalar)) |row, a| {
            for (row, std.enums.values(Scalar)) |mode, b| entries.set(mode, .{ a, b });
        }
        break :table entries;
    };

    pub fn inputs(mode: Mode) ?[2]Scalar {
        return operands.get(mode);
    }

    pub fn conversion(mode: Mode) bool {
        return switch (mode) {
            .to_number, .to_length, .to_angle => true,
            else => false,
        };
    }

    pub fn accepts(mode: Mode, op: Op) bool {
        return switch (mode) {
            .unallocated, .dead => false,
            .tagged => true,
            .to_number, .to_length, .to_angle => op == .store_local or op == .store_global or op == .return_value,
            .int, .number, .quantity, .float => op.info().numeric != .unsupported,
            else => op.info().numeric != .unsupported and op.info().inputs == .ab,
        };
    }
};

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

    fn resolve(count: Count, ins: Instruction) ?u32 {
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

/// Operand b of typst, typst_module and typst_metrics.
pub const TypstCaptures = packed struct(u32) {
    /// (name, value) pairs in source order.
    pairs: u31 = 0,
    /// The code uses `huak` as a whole value, so the host binds it even when
    /// no member is captured.
    whole: bool = false,
};

pub fn moduleReady(self: Instruction, states: []const u8) bool {
    return self.a < states.len and states[self.a] == 2;
}

pub fn typstCaptures(self: Instruction) TypstCaptures {
    return @bitCast(self.b);
}

pub const Arity = struct { consumed: u32, produced: u32 };

/// Maximum increase in live expression slots at a reachable instruction.
/// List iteration consumes one value and produces three. Even an arbitrary
/// permutation has zero net growth because it replaces the same window.
pub const max_growth = 2;

/// The expression operands only. A binding access is an additional effect.
/// Overflow cannot describe a valid window on either 32- or 64-bit targets.
pub fn arity(self: Instruction) ?Arity {
    // Specialize the schema once per opcode. Only variable windows need
    // to inspect an immediate, and fixed windows need no operand decoding.
    return switch (self.op) {
        inline else => |op| .{
            .consumed = switch (comptime op.info().inputs) {
                .none => 0,
                .ab => 2,
                .b, .dst => |count| count.resolve(self) orelse return null,
            },
            .produced = (comptime op.info().outputs).resolve(self) orelse return null,
        },
    };
}

pub const Window = struct {
    base: u32,
    len: u32,

    pub fn fits(self: Window, frame_len: usize) bool {
        return self.base <= frame_len and self.len <= frame_len - self.base;
    }
};

pub const Registers = struct {
    reads: union(enum) { window: Window, pair: [2]u32 },
    writes: Window,
    /// In addition to the expression result, iteration initializes three
    /// locals or updates the current one on the continuing edge.
    updates: Window = .{ .base = 0, .len = 0 },
    /// Registers made undefined at this PC, excluding the result.
    discard: Window = .{ .base = 0, .len = 0 },
};

/// Logical loop edges shared by the proof and execution budgets. Setup
/// stores the three slots. Each decision reads them, computes and branches.
/// A successful advance commits the cursor and returns to the header.
pub const Iteration = struct {
    pub const slots = 3;
    pub const decision = slots + 2;
    pub const commit = 2;

    pub fn cost(op: Op) usize {
        return switch (op) {
            .iterate_test => slots + decision,
            .iterate_advance => decision + commit,
            else => unreachable,
        };
    }
};

pub fn iterator(self: Instruction) Window {
    return .{ .base = self.b, .len = Iteration.slots };
}

pub fn collectionCursor(self: Instruction) ?Window {
    const hint = if (self.mode == .unallocated or self.mode == .dead) self.a else self.dst;
    if (hint == 0) return null;
    return .{ .base = hint - 1, .len = Iteration.slots };
}

/// The original load still checks initialization and consumes its tick.
/// Its consumer reads the binding directly, so no value is copied.
pub fn checksLocal(self: Instruction) bool {
    return self.mode == .tagged and self.op == .load_local and self.dst == self.a;
}

/// Resolve all frame accesses. Declared locals are the frame prefix and a
/// local's index is its register. Check descriptors, local count, definite
/// assignment and actual representations separately against the function.
pub fn registers(self: Instruction, frame_len: u32) error{ Unallocated, DeadInstruction, InvalidMode, InvalidRegister }!Registers {
    const info = self.op.info();
    switch (self.mode) {
        .unallocated => return error.Unallocated,
        .dead => return error.DeadInstruction,
        else => if (!self.mode.accepts(self.op)) return error.InvalidMode,
    }
    const n = self.arity() orelse return error.InvalidRegister;
    const writes: Window = if (info.effect == .write_local)
        .{ .base = self.a, .len = 1 }
    else if (self.op == .list_collect)
        .{ .base = 0, .len = 0 }
    else if (self.checksLocal())
        .{ .base = self.dst, .len = 0 }
    else
        .{ .base = self.dst, .len = n.produced };
    if (!writes.fits(frame_len)) return error.InvalidRegister;
    if (info.effect == .iteration) {
        const state = self.iterator();
        if (!state.fits(frame_len)) return error.InvalidRegister;
        const init = self.op == .iterate_test;
        const inputs: Window = if (init) .{ .base = self.dst, .len = n.consumed } else state;
        if (!inputs.fits(frame_len)) return error.InvalidRegister;
        return .{
            .reads = .{ .window = inputs },
            .writes = writes,
            .updates = if (init) state else .{ .base = self.b, .len = 1 },
        };
    }
    const window: Window = switch (info.inputs) {
        .none => if (info.effect == .read_local) .{ .base = self.a, .len = 1 } else .{ .base = 0, .len = 0 },
        .ab => {
            if (self.a >= frame_len or self.b >= frame_len) return error.InvalidRegister;
            return .{ .reads = .{ .pair = .{ self.a, self.b } }, .writes = writes };
        },
        .b => .{ .base = self.b, .len = n.consumed },
        .dst => .{ .base = self.dst, .len = n.consumed },
    };
    if (!window.fits(frame_len)) return error.InvalidRegister;
    var result: Registers = .{ .reads = .{ .window = window }, .writes = writes };
    if (self.op == .call and self.transfer) {
        const first = self.dst + 1;
        result.discard = .{ .base = first, .len = frame_len - first };
    }
    return result;
}

/// The target precedes fallthrough. Consumers validate each target
/// against the current function, including fallthrough at the end of code.
pub fn successors(self: Instruction, ip: usize) [2]?usize {
    return switch (self.op.info().flow) {
        .stop => .{ null, null },
        .jump => .{ self.a, null },
        .branch => .{ self.a, ip + 1 },
        .next => .{ ip + 1, null },
    };
}

test {
    _ = @import("tests/instruction.zig");
}
