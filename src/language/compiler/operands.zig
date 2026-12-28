//! Source contracts, value facts and operand windows during lowering.
const std = @import("std");
const bc = @import("../bytecode.zig");
const Instruction = bc.Instruction;
const Type = bc.Type;
const TypeEnv = @import("TypeEnv.zig");

/// The slot holds the value observed at this definition, even if a later
/// operand rebinds the same name. For leaves, instruction.a at that PC is
/// the pool or binding index. Joins and type queries have no defining PC.
pub const Ref = struct {
    kind: Type,
    slot: u32,
    origin: ?Origin = null,
    real: bool = false,
    refinement: Constraint = .unknown,
    facts: ?*const TypeEnv.Facts = null,

    /// A dimension constraint is weaker than an exact result. An integer
    /// and a float are both dimensionless, and a generic physical quantity
    /// can still turn out to be a length or an angle.
    pub const Constraint = union(enum) {
        unknown,
        dimensionless,
        physical,
        exact: bc.types.Builtin,

        pub fn observed(self: Constraint, declared: Type) Type {
            const value: Type = switch (self) {
                .unknown => return declared,
                .dimensionless => .number,
                .physical => .quantity,
                .exact => |b| .fromBuiltin(b),
            };
            return if (declared.isOptional()) value.optionalOf().? else value;
        }

        /// A partial constraint may still admit the target. In that case
        /// the declared contract retains the runtime check and optionality.
        pub fn forTarget(self: Constraint, declared: Type, expected: Type) Type {
            switch (self) {
                .physical => if (expected.unwrap().common(.quantity) != null) return declared,
                .dimensionless => if (expected.unwrap().is(.int)) return declared,
                .unknown, .exact => {},
            }
            return self.observed(declared);
        }

        pub fn dimension(kind: Type) Constraint {
            return switch (kind.builtinKind() orelse return .unknown) {
                .number, .int => .dimensionless,
                .quantity => .physical,
                .angle, .length => |b| .{ .exact = b },
                else => .unknown,
            };
        }
    };

    pub const Origin = union(Instruction.Source) {
        register: u32,
        local: u32,
        global: u32,
        constant: u32,
    };

    /// Facts about a successful expression constrain its consumers. The
    /// source contract still determines the domain of a mutable binding.
    pub fn observed(self: Ref) Type {
        return self.refinement.observed(self.kind);
    }

    pub fn as(self: Ref, kind: Type) Ref {
        var result = self;
        if (!self.kind.eql(kind)) result.refinement = .unknown;
        result.kind = kind;
        return result;
    }

    pub fn join(left: Ref, right: Ref, kind: Type) Ref {
        std.debug.assert(left.slot == right.slot);
        const refinement: Constraint = if (!kind.unwrap().is(.scalar))
            .unknown
        else if (left.kind.is(.none))
            right.refinement
        else if (right.kind.is(.none))
            left.refinement
        else
            .dimension(left.observed().unwrap().common(right.observed().unwrap()) orelse .scalar);
        return .{
            .slot = left.slot,
            .kind = kind,
            .real = left.real and right.real,
            .refinement = refinement,
        };
    }

    pub fn window(self: Ref) Window {
        return .{ .base = self.slot, .len = 1 };
    }

    pub fn withArguments(self: Ref, args: Window) Window {
        std.debug.assert(self.slot + 1 == args.base);
        return .{ .base = self.slot, .len = args.len + 1 };
    }
};

/// Ordered expression inputs are adjacent. Accumulate arbitrary-length
/// aggregates and argument lists without retaining a second list of values.
pub const Window = struct {
    base: u32,
    len: u32 = 0,

    pub fn of(refs: []const Ref) Window {
        var result = refs[0].window();
        for (refs[1..]) |ref| result.append(ref);
        return result;
    }

    pub fn append(self: *Window, ref: Ref) void {
        std.debug.assert(ref.slot == self.base + self.len);
        self.len = ref.slot + 1 - self.base;
    }

    /// Builtin input types selected by the operation's immediate fields.
    pub fn nextKind(self: Window, ins: Instruction) Type {
        return Type.fromBuiltin(ins.op.contract().input(ins, self.len).?.kind);
    }

    pub fn suffix(self: *Window, start: u32) Window {
        const tail: Window = .{ .base = self.base + start, .len = self.len - start };
        self.len = start;
        return tail;
    }
};

pub const Definition = struct {
    pc: ?u32,
    values: Window,

    pub fn at(self: Definition, index: u32, kind: Type) Ref {
        std.debug.assert(index < self.values.len);
        return .{
            .kind = kind,
            .slot = self.values.base + index,
            .origin = if (self.pc) |pc| .{ .register = pc } else null,
        };
    }
};
