//! Types of one logical operation. The opcode owns the rules. A use can
//! resolve an individual slot without allocating a vector of operand types.
//! A declaration constrains a completed assignment, never an arbitrary
//! incoming value. The VM still checks tags, dimensions and ownership.
const bc = @import("bytecode.zig");
const builtin = @import("builtin.zig");
const I = bc.Instruction;
const Type = bc.Type;
const Builtin = bc.types.Builtin;
const Contract = @This();

inputs: Inputs,
outputs: Outputs,

pub const Inputs = union(enum) {
    none,
    any,
    boolean,
    declared: Declaration,
    arithmetic,
    ordered,
    coordinates,
    iterable,
    iterator,
    callable,
    entries,
    list_items,
    indexed,
    slice,
    receiver,
    record_update,
    captures,
    bindings,
    shows,
};

pub const Outputs = union(enum) {
    none,
    fixed: Builtin,
    declared: Declaration,
    /// The constant's actual tag matters even when its Huak type is float.
    literal,
    /// Both outputs share input zero after a single materialization.
    copy,
    /// Source i becomes result ArgumentBinding.slots[i].
    permutation,
    /// Numeric result depends on input representations and dimensions.
    /// Tagged operators can also dispatch to strings, vectors and the host.
    arithmetic,
    iterator,
    /// A range cursor or a list element on success, unit on exit.
    item_or_unit,
    /// Determined by the target after arguments.Binding resolves its slots.
    indirect_result,
    /// Determined by the receiver, field name and optional struct slot.
    field,
};

/// A direct declaration is indexed by the instruction's immediate, and
/// for a parameter or field by its position after any argument permutation.
pub const Declaration = enum {
    local,
    global,
    result,
    parameter,
    callee_result,
    builtin_parameter,
    builtin_result,
    field,
    record,

    pub fn resolve(self: Declaration, program: *const bc.Program, function: ?*const bc.Function, ins: I, slot: usize) ?Type {
        const index = ins.a;
        switch (self) {
            .local => {
                const types = (function orelse return null).local_types;
                return if (index < types.len) types[index] else null;
            },
            .global => return if (index < program.global_types.len) program.global_types[index] else null,
            .result => return (function orelse return null).result,
            .parameter, .callee_result => {
                if (index >= program.functions.len) return null;
                const target = &program.functions[index];
                if (self == .callee_result) return target.result;
                return if (slot < target.fixedCount()) target.parameters[slot] else target.variadic;
            },
            .builtin_parameter, .builtin_result => {
                const signature = builtin.signature(builtin.idAt(index) orelse return null);
                if (self == .builtin_result) return signature.result;
                return if (slot < signature.args.len) signature.args[slot] else signature.variadic;
            },
            .field, .record => {
                if (index >= program.records.len) return null;
                const fields = program.records[index].fields;
                if (fields.len != ins.b) return null;
                if (self == .record) return .record(index);
                return if (slot < fields.len) fields[slot].kind else null;
            },
        }
    }
};

pub const Operand = union(enum) {
    kind: Builtin,
    declared: Declaration,
    representation: I.Scalar,
    /// The tagged arithmetic operator determines accepted pairs.
    arithmetic,
    /// Both numeric with compatible dimensions, or both strings.
    ordered,
    /// A normalized scalar triple, or index, list and original length.
    iterator_slot,
    /// The actual callee, prior bindings and argument names select the slot.
    indirect_argument,
    collection,
    key,
    /// Vector, struct or object with a host-provided field.
    receiver,
    record,
    field_value,
    /// The paired name selects a data binding or a typ.module show.
    capture,
    /// Module creation accepts only data bindings, including module values.
    binding,
};

pub fn keyType(owner: Type) ?Type {
    if (owner.is(.list)) return .int;
    if (owner.is(.dict)) return .string;
    return null;
}

pub fn input(self: Contract, ins: I, slot: usize) ?Operand {
    if (slot >= (ins.arity() orelse return null).consumed) return null;
    if (ins.mode.inputs()) |tags| {
        if (!ins.mode.accepts(ins.op)) return null;
        return .{ .representation = tags[slot] };
    }
    return switch (self.inputs) {
        .none => null,
        .any => .{ .kind = .any },
        .boolean => .{ .kind = .boolean },
        .declared => |d| .{ .declared = d },
        .arithmetic => .arithmetic,
        .ordered => .ordered,
        .coordinates => .{ .kind = .scalar },
        .iterable => switch (ins.a) {
            0 => .{ .kind = .scalar },
            1 => .{ .kind = .list },
            else => null,
        },
        .iterator => .iterator_slot,
        .callable => if (slot == 0) .{ .kind = .function } else .indirect_argument,
        .entries => .{ .kind = if (slot % 2 == 0) .string else .any },
        .list_items => .{ .kind = if (slot == 0) .list else .any },
        .indexed => switch (slot) {
            0 => .collection,
            1 => .key,
            else => .{ .kind = .any },
        },
        .slice => if (ins.a > 1) null else .{ .kind = if (slot == 0) .list else if (slot == 2 and ins.a == 1) .unit else .int },
        .receiver => .receiver,
        .record_update => if (slot == 0) .record else .field_value,
        .captures, .bindings, .shows => {
            const named = self.inputs == .bindings;
            if (named and slot == 0) return .{ .kind = .string };
            if ((slot - @intFromBool(named)) % 2 == 0) return .{ .kind = .string };
            if (self.inputs == .shows) return .{ .kind = .typst_module };
            return if (named) .binding else .capture;
        },
    };
}

pub fn output(self: Contract, ins: I, slot: usize) ?Outputs {
    if (slot >= (ins.arity() orelse return null).produced) return null;
    if (self.outputs != .iterator) return self.outputs;
    return switch (ins.a) {
        0 => .{ .fixed = .scalar },
        1 => .{ .fixed = if (slot == 1) .list else .int },
        else => null,
    };
}

pub fn fixedResult(self: Contract) Type {
    return .fromBuiltin(self.outputs.fixed);
}
