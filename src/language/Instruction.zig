//! One fixed-width instruction per PC. Unallocated expressions and their
//! assigned frame-relative registers share the same instruction format.
//! A PC has one operation. Its direct inputs and result delivery retain their
//! own logical events. Each charge precedes the checks and writes it covers.
//! A finish_result completes the expression that already paid for it.
const std = @import("std");
const opcodes = @import("opcodes.zig");
const Instruction = @This();

op: Op,
mode: Mode = .unallocated,
hints: Hints = .{},
address: Address = .{},
dst: u32 = 0,
a: u32 = 0,
b: u32 = 0,

pub const Op = opcodes.Op;
pub const Effect = opcodes.Effect;

/// A register can already name a forwarded local. Only an explicit local
/// source represents a fresh, separately charged read at this PC.
pub const Source = enum(u2) {
    register,
    local,
    global,
    constant,

    fn inFrame(source: Source) bool {
        return source == .register or source == .local;
    }

    pub fn op(source: Source) ?Op {
        return switch (source) {
            .register => null,
            .local => .load_local,
            .global => .load_global,
            .constant => .constant,
        };
    }

    pub fn fromOp(operation: Op) ?Source {
        inline for (std.enums.values(Source)) |source| {
            if (source.op() == operation) return source;
        }
        return null;
    }

    fn load(source: Source, index: u32) ?Instruction {
        return .{ .op = source.op() orelse return null, .a = index, .mode = .tagged };
    }
};

/// dst names a temporary, a local with conversion, or a false target.
pub const Bind = enum(u3) {
    none,
    tagged,
    to_number,
    to_length,
    to_angle,
    branch,
    _,

    pub fn mode(bind: Bind) ?Mode {
        return switch (bind) {
            .tagged => .tagged,
            .to_number => .to_number,
            .to_length => .to_length,
            .to_angle => .to_angle,
            else => null,
        };
    }

    pub fn fromMode(selected: Mode) ?Bind {
        inline for (std.enums.values(Bind)) |bind| {
            if (bind.mode() == selected) return bind;
        }
        return null;
    }
};

pub const Address = packed struct(u8) {
    left: Source = .register,
    right: Source = .register,
    bind: Bind = .none,
    /// A direct call can surrender its temporary suffix from dst to the
    /// callee. On return only dst is defined in that suffix.
    transfer: bool = false,

    pub fn direct(address: Address) bool {
        return address.left != .register or address.right != .register or address.bind != .none;
    }

    pub fn operationOffset(address: Address) u32 {
        return @as(u32, @intFromBool(address.left != .register)) + @intFromBool(address.right != .register);
    }

    /// Number of source events. Instruction.baseCost and linkedCost
    /// account for charges that differ from the event count.
    pub fn steps(address: Address) u32 {
        return address.operationOffset() + 1 + @as(u32, @intFromBool(address.bind != .none));
    }
};

/// Only typed binary instructions can consume independent direct sources.
/// A leaf already encodes its own read and can absorb only the binding.
pub fn validAddress(self: Instruction) bool {
    const addr = self.address;
    if (addr.transfer) return self.op == .call and self.mode == .tagged and !addr.direct();
    if (!addr.direct()) return true;
    if (addr.bind == .branch)
        return self.op.info().numeric == .boolean and (self.mode.inputs() != null or
            (self.mode == .tagged and addr.operationOffset() == 0));
    if (addr.bind != .none and addr.bind.mode() == null) return false;
    if (self.mode.inputs() != null) return self.op.info().binaryNumeric();
    return self.mode == .tagged and addr.operationOffset() == 0 and Source.fromOp(self.op) != null;
}

/// Analysis view in evaluation order. Each event supplies the original
/// opcode, mode, immediates and expression arity. Targets remain physical
/// PCs. Only the whole instruction has an assigned register footprint.
pub fn event(self: Instruction, offset: u32) ?Instruction {
    if (!self.validAddress()) return null;
    const op_offset = self.address.operationOffset();
    if (offset < op_offset) {
        if (offset == 0 and self.address.left != .register) return self.address.left.load(self.a);
        return self.address.right.load(self.b);
    }
    if (offset == op_offset) {
        var operation = self;
        operation.address = .{};
        operation.hints = .{};
        return operation;
    }
    if (offset == op_offset + 1) {
        if (self.address.bind == .branch) return .{ .op = .jump_if_false, .mode = .tagged, .a = self.dst };
        const mode = self.address.bind.mode() orelse return null;
        return .{ .op = .store_local, .mode = mode, .a = self.dst };
    }
    return null;
}

/// Dispatch the successor in the same turn. Its actual opcode, register,
/// mode, charge and origin still apply, even for externally supplied code.
pub const Follow = enum(u2) { none, bind };

pub const Hints = packed struct(u8) {
    follow: Follow = .none,
    /// One-based dimension plan, or zero for ordinary arithmetic.
    /// Large indices still use the complete sparse column by PC.
    unit: u6 = 0,

    pub const overflow = std.math.maxInt(@FieldType(Hints, "unit"));
};

pub fn follower(self: Instruction, next: Instruction) Follow {
    if (next.mode != .tagged or next.b != self.dst) return .none;
    if (self.address.bind != .none or next.address.direct() or next.address.transfer) return .none;
    if (next.op == .store_local and (self.op.info().effect == .iteration or self.mode.inputs() != null)) return .bind;
    return .none;
}

/// A store can narrow its destination's storage contract. Before
/// allocation b carries the requested conversion, then the source register.
pub fn localStore(index: u32, mode: Mode) Instruction {
    std.debug.assert(mode == .unallocated or mode == .to_number);
    return .{ .op = .store_local, .a = index, .b = @backingInt(mode) };
}

pub fn storeMode(self: Instruction) Mode {
    if (self.mode != .unallocated) return self.mode;
    return if (self.op == .store_local and self.b == @backingInt(Mode.to_number)) .to_number else .tagged;
}

pub fn localType(self: Instruction, slot: @import("types.zig").Type) @import("types.zig").Type {
    return if (self.op == .store_local and self.storeMode().narrowsLocal(slot)) .number else slot;
}

/// Numeric operands after register allocation. A stored float may still
/// be a dimensionless quantity. In that case use quantity semantics, even
/// for comparisons with an integer. A literal number requires the f64 tag.
pub const Scalar = enum {
    int,
    number,
    quantity,
    float,
};

/// A numeric mode describes ordered inputs. Conversions are attached to
/// their original assignment event, independently of the producer's mode.
/// A dead PC retains its opcode, immediates and location for inspection
/// and static analysis. It cannot be used as an execution or task entry.
pub const Mode = enum(u8) {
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
    const pairs = table: {
        const tags = std.enums.values(Scalar);
        var modes: [tags.len][tags.len]Mode = undefined;
        for (&modes, tags) |*row, a| {
            for (row, tags) |*slot, b| {
                const name = if (a == b) @tagName(a) else @tagName(a) ++ "_" ++ @tagName(b);
                slot.* = @field(Mode, name);
            }
        }
        break :table modes;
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

    pub fn narrowsLocal(mode: Mode, slot: @import("types.zig").Type) bool {
        return mode == .to_number and slot.is(.scalar);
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
            else => op.info().binaryNumeric(),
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

/// Decode the full immediate before selecting an operand window. These
/// checks belong to the operation itself, after its first step is charged.
pub const IterationSource = enum { range, list };
pub const SliceEndpoint = enum { explicit, open };

pub fn iterationSource(self: Instruction) ?IterationSource {
    return std.enums.fromInt(IterationSource, self.a);
}

pub fn sliceEndpoint(self: Instruction) ?SliceEndpoint {
    return std.enums.fromInt(SliceEndpoint, self.a);
}

pub const Arity = struct { consumed: u32, produced: u32 };

/// Maximum increase in live expression slots at a reachable instruction.
/// List iteration consumes one value and produces three. Even an arbitrary
/// permutation has zero net growth because it replaces the same window.
pub const max_growth = 2;

/// The expression operands only. A binding access is an additional effect.
/// An unknown mode or an overflowing count cannot describe a valid window.
pub fn arity(self: Instruction) ?Arity {
    // Specialize the schema once per opcode. Only modes and variable
    // windows need to inspect an immediate.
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
    /// Input slots that may be rewritten in place. Even an empty window
    /// must start outside the binding prefix.
    writable_inputs: ?Window = null,
    /// Iterator state, or parameter locals resolved by Function.validateOperands.
    updates: Window = .{ .base = 0, .len = 0 },
    /// Registers made undefined at this PC, excluding the result.
    discard: Window = .{ .base = 0, .len = 0 },
};

pub fn writableInputs(self: Instruction) error{InvalidRegister}!?Window {
    return switch (self.op) {
        .bind_arguments, .bind_parameters => .{ .base = self.dst, .len = self.b },
        .list_append_items => .{
            .base = std.math.add(u32, self.dst, 1) catch return error.InvalidRegister,
            .len = self.a,
        },
        else => null,
    };
}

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

/// Successful charge, excluding re-entered code. Slices may be empty,
/// equality always visits the root, and even when the two successors
/// coincide an advance either exits or pays the full continuing cost.
pub const Cost = union(enum) {
    exact: u32,
    minimum: u32,
    either: [2]u32,

    pub fn accepts(self: Cost, steps: u64) bool {
        return switch (self) {
            .exact => |n| steps == n,
            .minimum => |n| steps >= n,
            .either => |pair| steps == pair[0] or steps == pair[1],
        };
    }
};

/// A declaration check finishes an already paid expression. All other
/// instructions must pay before checking their inputs.
pub inline fn fetchCost(self: Instruction) u32 {
    return @intFromBool(self.op != .finish_result);
}

pub fn baseCost(self: Instruction) u32 {
    return self.address.steps() - 1 + self.fetchCost();
}

pub fn cost(self: Instruction, pc: usize, next_pc: ?usize) ?Cost {
    return self.linkedCost(null, pc, next_pc);
}

pub fn linkedCost(self: Instruction, program: ?*const @import("bytecode.zig").Program, pc: usize, next_pc: ?usize) ?Cost {
    const events = self.baseCost();
    return switch (self.op.info().extra) {
        .none => .{ .exact = events },
        .parameters => blk: {
            const p = program orelse break :blk .{ .minimum = 2 };
            if (self.a >= p.bindings.len) return null;
            const decl = p.bindings[self.a];
            if (decl.fixed.len > self.b) return null;
            break :blk .{ .exact = std.math.cast(u32, events + decl.extraSteps()) orelse return null };
        },
        .slice => .{ .minimum = events },
        .equality => if (self.mode.inputs() != null) .{ .exact = events + 1 } else .{ .minimum = events + 1 },
        .iteration => switch (self.op) {
            .iterate_test => .{ .exact = @intCast(Iteration.cost(self.op)) },
            .iterate_advance => blk: {
                const next = next_pc orelse return null;
                const taken = next == self.a;
                const falls_through = next == pc +| 1;
                const exit = Iteration.decision;
                const more: u32 = @intCast(Iteration.cost(self.op) + exit);
                if (taken and falls_through) break :blk .{ .either = .{ exit, more } };
                if (!taken and !falls_through) return null;
                break :blk .{ .exact = if (taken) more else exit };
            },
            else => unreachable,
        },
    };
}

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
    return self.mode == .tagged and self.op == .load_local and self.dst == self.a and self.address.bind == .none;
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
    if (!self.validAddress()) return error.InvalidMode;
    const n = self.arity() orelse return if (self.op.immediate() == .mode) error.InvalidMode else error.InvalidRegister;
    const writes: Window = if (info.effect == .write_local)
        .{ .base = self.a, .len = 1 }
    else if (self.op == .list_collect or self.address.bind == .branch)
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
            const left = self.address.left.inFrame();
            const right = self.address.right.inFrame();
            if ((left and self.a >= frame_len) or (right and self.b >= frame_len)) return error.InvalidRegister;
            const reads: @FieldType(Registers, "reads") = if (left and right)
                .{ .pair = .{ self.a, self.b } }
            else
                .{ .window = .{ .base = if (left) self.a else if (right) self.b else 0, .len = @intFromBool(left or right) } };
            return .{ .reads = reads, .writes = writes };
        },
        .b => .{ .base = self.b, .len = n.consumed },
        .dst => .{ .base = self.dst, .len = n.consumed },
    };
    if (!window.fits(frame_len)) return error.InvalidRegister;
    var result: Registers = .{ .reads = .{ .window = window }, .writes = writes, .writable_inputs = try self.writableInputs() };
    if (self.address.transfer) {
        const first = self.dst + 1;
        result.discard = .{ .base = first, .len = frame_len - first };
    }
    return result;
}

pub fn target(self: Instruction) ?u32 {
    if (self.address.bind == .branch) return self.dst;
    return if (self.op.info().flow.hasTarget()) self.a else null;
}

/// Explicit target before fallthrough, including coincident edges.
pub fn successors(self: Instruction, ip: usize) [2]?usize {
    const flow = self.op.info().flow;
    if (self.target()) |to| return .{ to, if (flow == .jump) null else ip + 1 };
    return .{ if (flow == .stop) null else ip + 1, null };
}

test {
    _ = @import("tests/instruction.zig");
}
