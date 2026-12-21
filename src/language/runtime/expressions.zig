//! The VM owns ordinary values and equality. This adapter selects the
//! domain for operators involving native unknowns and checks task ownership.
const std = @import("std");
const expr = @import("../../drawing/expr.zig");
const Runtime = @import("../Runtime.zig");
const Machine = @import("../Machine.zig");
const Value = @import("../types.zig").Value;
const builtin = @import("../builtin.zig");
const bc = @import("../bytecode.zig");
const solver = @import("solver.zig");

const Domain = enum { ordinary, linear, symbolic };

fn domain(value: Value) Domain {
    return if (value != .handle) .ordinary else switch (value.handle.kind) {
        .linear, .variable => .linear,
        .expr => .symbolic,
        else => .ordinary,
    };
}

fn common(self: *Runtime, left: Value, right: Value) !Domain {
    const x = domain(left);
    const y = domain(right);
    if (x == .ordinary) return y;
    if (y == .ordinary or x == y) return x;
    self.native_message = "a solver variable or linear form cannot be combined with a symbolic expression";
    return error.MixedExpressionDomains;
}

fn builder(self: *Runtime) !*expr.Builder {
    if (self.task_borrow != null) return error.TaskSideEffect;
    return &self.symbols;
}

fn handle(id: expr.Id, kind: bc.types.Builtin) Value {
    return .{ .handle = .{ .kind = kind, .owner = id.owner, .index = id.index } };
}

pub fn symbol(self: *Runtime) !Value {
    return handle(try (try builder(self)).symbol(self.gpa, .scalar), .expr);
}

pub fn binary(ctx: ?*anyopaque, _: std.mem.Allocator, op: bc.Op, lhs: Value, rhs: Value) !Value {
    const self = Runtime.from(ctx);
    self.native_message = "";
    switch (try common(self, lhs, rhs)) {
        .ordinary => return error.TypeMismatch,
        .linear => return solver.binary(self, op, lhs, rhs),
        .symbolic => {
            const b = try builder(self);
            const right = try rhs.expressionOperand();
            if (op == .negate) {
                if (right != .ref) return error.TypeMismatch;
                return handle(try b.unary(self.gpa, .negate, right.ref), .expr);
            }
            const arithmetic = @import("../numeric.zig").arithmeticOp(op) orelse return error.UnsupportedOperator;
            return handle(try b.binary(self.gpa, arithmetic, try lhs.expressionOperand(), right), .expr);
        },
    }
}

/// Only the lexical block binding uses this dispatcher. Ordinary == still
/// uses VM equality, and an explicit solver.equation always adds a row.
pub fn equal(self: *Runtime, machine: ?*Machine, arg: builtin.Arguments(.expr_equal)) !Value {
    switch (try common(self, arg.left, arg.right)) {
        .ordinary => return .{ .boolean = try (machine orelse return error.CallbackUnavailable).valuesEqual(arg.left, arg.right) },
        .linear => {
            return solver.invoke(self, .equation, .{ .solver = arg.target orelse return error.MissingSolver, .left = arg.left, .right = arg.right });
        },
        .symbolic => {
            const b = try builder(self);
            return handle(try b.relate(self.gpa, .equal, try arg.left.expressionOperand(), try arg.right.expressionOperand()), .relation);
        },
    }
}
