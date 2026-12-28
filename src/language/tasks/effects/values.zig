//! Instructions that move or build values: constants, loads and stores,
//! operators, lists, dictionaries, records and fields, and Typst blocks; for
//! each, the stack it leaves, the provenance of what it pushes, and whether
//! it is a barrier to tasks.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const Type = bc.Type;
const effects = @import("../effects.zig");
const Analysis = @import("Analysis.zig");
const State = effects.State;
const Value = effects.Value;
const supportedType = effects.supportedType;

/// A declared type refines a store without losing the value's provenance.
pub fn storeLocal(self: *Analysis, state: *State, index: usize) void {
    state.locals[index] = state.pop(self);
    const kind = self.local_types[index];
    if (!kind.is(.any)) state.locals[index].kind = kind;
}

/// Constants, loads and stores, stack shuffles and argument binding.
pub fn variable(self: *Analysis, state: *State, instruction_: bc.Instruction, comptime op: bc.Op) !void {
    switch (op) {
        .constant => {
            if (instruction_.a >= self.program.constants.len) return self.invalid();
            const constant = self.program.constants[instruction_.a];
            if (!constantSafe(constant)) self.safe = false;
            var value = Value.ordinary(constant.valueType());
            if (constant == .function and constant.function != .bound) value.callable = constant.function;
            try self.push(state, value);
        },
        .load_global => {
            const kind = op.contract().outputs.declared.resolve(self.program, null, instruction_, 0) orelse return self.invalid();
            self.reads[instruction_.a] = true;
            if (!supportedType(kind)) self.safe = false;
            try self.push(state, Value.ordinary(kind));
        },
        .load_local => {
            if (instruction_.a >= state.locals.len) return self.invalid();
            const value = state.locals[instruction_.a];
            self.observe(value);
            try self.push(state, value);
        },
        .store_local => {
            if (instruction_.a >= state.locals.len) return self.invalid();
            storeLocal(self, state, instruction_.a);
        },
        .pop => _ = state.pop(self),
        .duplicate => {
            const value = state.pop(self);
            try self.push(state, value);
            try self.push(state, value);
        },
        .bind_arguments => try bindArguments(self, state, instruction_),
        .bind_parameters => {
            if (instruction_.a >= self.program.bindings.len) return self.invalid();
            const decl = self.program.bindings[instruction_.a];
            if (!decl.valid(self.local_types, instruction_.b) or instruction_.b > state.stack.items.len) return self.invalid();
            const fixed = decl.fixed;
            for (fixed.len..instruction_.b) |_| self.observe(state.pop(self));
            state.locals[fixed.base + fixed.len] = Value.ordinary(.list);
            for (0..fixed.len) |i| storeLocal(self, state, fixed.base + fixed.len - i - 1);
        },
        .finish_result => {
            var result = state.pop(self);
            const kind = op.contract().outputs.declared.resolve(self.program, null, instruction_, 0) orelse return self.invalid();
            if (!kind.is(.any)) result.kind = kind;
            try self.push(state, result);
        },
        .store_global => {
            _ = state.pop(self);
            self.safe = false;
        },
        else => comptime unreachable,
    }
}

/// Arithmetic, the unary operators and comparisons.
pub fn operator(self: *Analysis, state: *State, instruction_: bc.Instruction, comptime op: bc.Op) !void {
    const contract = comptime op.contract();
    if (comptime contract.outputs == .fixed) {
        const n = instruction_.arity() orelse return self.invalid();
        for (0..n.consumed) |_| self.observe(state.pop(self));
        return self.push(state, Value.ordinary(contract.fixedResult()));
    }
    switch (op) {
        .add, .subtract, .multiply, .divide, .remainder, .power => {
            const right = state.pop(self);
            const left = state.pop(self);
            self.observe(left);
            self.observe(right);
            const l = left.kind.unwrap();
            const r = right.kind.unwrap();
            const kind: Type = if (l.isScalar() and r.isScalar())
                @import("../../numeric.zig").scalarBinaryType(op, l, r) catch .any
            else if (l.isVector() and (r.isVector() or r.isScalar()))
                l
            else if (r.isVector() and l.isScalar())
                r
            else if (op == .add and l.is(.string) and r.is(.string))
                .string
            else
                .any;
            if (kind.is(.any)) self.safe = false; // Native arithmetic can allocate solver or expr IDs.
            try self.push(state, Value.ordinary(kind));
        },
        .positive, .negate => {
            const operand = state.pop(self);
            self.observe(operand);
            const inner = operand.kind.unwrap();
            if (!inner.isScalar() and !inner.isVector()) self.safe = false;
            try self.push(state, Value.ordinary(inner));
        },
        else => comptime unreachable,
    }
}

/// Appends to lists, writes by index and field, vectors, lists,
/// dictionaries and records, and reads by index, slice and field.
pub fn aggregate(self: *Analysis, state: *State, instruction_: bc.Instruction, comptime op: bc.Op) !void {
    const contract = comptime op.contract();
    switch (op) {
        .list_append, .list_append_items, .list_collect, .set_index, .set_field => {
            if (op.info().pool == .string and (instruction_.a >= self.program.constants.len or self.program.constants[instruction_.a] != .string)) return self.invalid();
            const count = (instruction_.arity() orelse return self.invalid()).consumed;
            if (count > state.stack.items.len) return self.invalid();
            state.stack.items.len -= count;
            self.safe = false;
        },
        .make_vec2, .make_vec3 => {
            const n = (instruction_.arity() orelse return self.invalid()).consumed;
            const required = comptime op.fixedInput(0);
            for (0..n) |_| {
                const kind = state.pop(self).kind.unwrap();
                if (kind.is(.any) or !required.accepts(kind)) self.safe = false;
            }
            try self.push(state, Value.ordinary(contract.fixedResult()));
        },
        .make_list => {
            const arguments = self.args(state, instruction_.a);
            if (self.malformed) return;
            for (arguments) |arg| {
                self.observe(arg);
            }
            state.stack.items.len -= instruction_.a;
            try self.push(state, Value.ordinary(contract.fixedResult()));
        },
        .make_dict, .make_record => {
            const count = (instruction_.arity() orelse return self.invalid()).consumed;
            const arguments = self.args(state, count);
            if (self.malformed) return;
            const kind = if (comptime contract.outputs == .declared)
                contract.outputs.declared.resolve(self.program, null, instruction_, 0) orelse return self.invalid()
            else
                contract.fixedResult();
            state.stack.items.len -= arguments.len;
            self.safe = false;
            try self.push(state, Value.ordinary(kind));
        },
        .index => {
            const index = state.pop(self);
            const list = state.pop(self);
            const owner = list.kind.unwrap();
            const required = @import("../../TypeContract.zig").keyType(owner) orelse Type.any;
            if (!owner.is(.list) or !index.kind.unwrap().eql(required)) self.safe = false;
            // A list can contain aliases. Never promote its element to fresh.
            try self.push(state, Value.ordinary(contract.fixedResult()));
        },
        .slice => {
            const count = (instruction_.arity() orelse return self.invalid()).consumed;
            for (self.args(state, count), 0..) |arg, slot| {
                const required = contract.input(instruction_, slot) orelse return self.invalid();
                if (slot == 0 and arg.kind.is(.any)) continue;
                if (!arg.kind.unwrap().is(required.kind)) self.safe = false;
            }
            if (self.malformed) return;
            state.stack.items.len -= count;
            // The container is new; its elements can still alias inputs.
            try self.push(state, Value.ordinary(contract.fixedResult()));
        },
        .field => {
            const object = state.pop(self);
            if (instruction_.a >= self.program.constants.len or self.program.constants[instruction_.a] != .string) return self.invalid();
            const name = self.program.constants[instruction_.a].string;
            const obj_kind = object.kind.unwrap();
            if (!obj_kind.isVector() and !obj_kind.is(.text) and !obj_kind.is(.picture) and !obj_kind.is(.object) and !obj_kind.is(.measure) and !obj_kind.is(.anchor)) self.safe = false;
            if (obj_kind.is(.text)) self.uses_typst = true;
            const raw_paths = obj_kind.isObject() and std.mem.eql(u8, name, "paths");
            if (raw_paths) self.uses_typst = true;
            const kind = obj_kind.fieldType(name) orelse invalid: {
                self.safe = false;
                break :invalid Type.any;
            };
            var value = Value.ordinary(kind);
            if (kind.isObject()) value.fresh_owner = object.fresh_owner;
            try self.push(state, value);
        },
        else => comptime unreachable,
    }
}

/// Typst blocks, modules and text metrics.
pub fn typst(self: *Analysis, state: *State, instruction_: bc.Instruction, comptime op: bc.Op) !void {
    // Modules made in a task stay in the worker. Only its picture escapes.
    self.uses_typst = true;
    const contract = comptime op.contract();
    const count = (instruction_.arity() orelse return self.invalid()).consumed;
    const operands = self.args(state, count);
    if (operands.len != count) return self.invalid();
    for (operands, 0..) |arg, slot| {
        const required = contract.input(instruction_, slot) orelse return self.invalid();
        const kind = arg.kind.unwrap();
        switch (required) {
            .kind => |expected| {
                // Capture names are compiler-generated strings. A show
                // module can be dynamic, with its handle checked at use.
                const allowed = if (expected == .typst_module) Type.accepts(.typst_module, kind) else kind.is(expected);
                if (!allowed) self.safe = false;
            },
            .capture, .binding => if (!kind.isTypstPassable()) {
                self.safe = false;
            },
            else => return self.invalid(),
        }
    }
    state.stack.shrinkRetainingCapacity(state.stack.items.len - operands.len);
    try self.push(state, Value.ordinary(contract.fixedResult()));
}

fn bindArguments(self: *Analysis, state: *State, instruction_: bc.Instruction) !void {
    if (instruction_.a >= self.program.argument_bindings.len) return self.invalid();
    const binding = self.program.argument_bindings[instruction_.a];
    const arguments = self.args(state, instruction_.b);
    if (self.malformed or !self.budget.consume(arguments.len)) return self.invalid();
    binding.apply(Value, self.allocator, state.stack.items[state.stack.items.len - arguments.len ..]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBindingCount, error.InvalidBindingSlot => return self.invalid(),
    };
}

fn constantSafe(value: bc.Value) bool {
    return switch (value) {
        .handle, .dict, .record, .object => false,
        .function => |function| function != .bound,
        .list => |list| switch (list) {
            .owned => false,
            .view => |items| blk: {
                for (items) |item| if (!constantSafe(item)) break :blk false;
                break :blk true;
            },
            .template => |stored| switch (stored.column) {
                .unit, .none, .omitted, .int, .number, .quantity, .boolean, .string, .vec2, .vec3 => true,
                .handle, .dict, .record, .object => stored.len() == 0,
                .list, .function, .mixed => blk: {
                    for (0..stored.len()) |i| if (!constantSafe(stored.get(i))) break :blk false;
                    break :blk true;
                },
            },
        },
        else => true,
    };
}
