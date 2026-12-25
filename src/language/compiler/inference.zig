//! Static result types of builtins that depend on their argument types.
const std = @import("std");
const ast = @import("../ast.zig");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const Type = bc.Type;
const modules = @import("modules.zig");
const calls = @import("calls.zig");
const lowering = @import("lowering.zig");
const statements = @import("statements.zig");
const function_types = @import("../function_types.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const ungroup = ast.ungroup;
const CallTarget = modules.CallTarget;

pub fn builtinResult(self: *Compiler, context: *Context, signature: builtin.Signature, args: []const *ast.Expr) Type {
    if (signature.id == .unit or signature.id == .lerp or signature.id == .apply) {
        // Scan all arguments so `apply(transform, vec)` finds `args[1]` and
        // `lerp(a, b, t)` still infers when one endpoint is dynamically typed.
        for (args) |arg| if (expressionType(self, context, arg)) |kind| {
            if (kind.isVector()) return kind;
        };
    }
    switch (signature.id) {
        .rectangle, .circle, .ellipse, .arc, .bezier, .path => for (args) |arg| {
            if (expressionType(self, context, arg)) |kind| {
                if (kind.is(.vec2)) return .path;
                if (kind.is(.vec3)) return .shape;
            }
        },
        .reverse, .closed => if (args.len == 1) return expressionType(self, context, args[0]) orelse signature.result,
        .joined, .region_union, .region_intersection, .region_difference => if (args.len >= 2) {
            const left = expressionType(self, context, args[0]);
            const right = expressionType(self, context, args[1]);
            if ((left != null and left.?.is(.shape)) or (right != null and right.?.is(.shape))) return .shape;
            if (left != null and right != null and left.?.is(.path) and right.?.is(.path)) return .path;
        },
        else => {},
    }
    return if (signature.id == .copy and args.len == 1) expressionType(self, context, args[0]) orelse signature.result else signature.result;
}

fn expressionType(self: *Compiler, context: *Context, expression: *ast.Expr) ?Type {
    const inner = ungroup(expression);
    if (inner.value == .none) return .none;
    if (inner.value == .name) if (context.resolve(inner.value.name, inner.span)) |binding| return context.type_env.typeOf(binding);
    if (inner.value == .binary and inner.value.binary.op == .coalesce) {
        const left = expressionType(self, context, inner.value.binary.left) orelse return null;
        const right = expressionType(self, context, inner.value.binary.right) orelse return null;
        return function_types.coalesceType(self.build.function_types.items, left, right, null);
    }
    if (inner.value == .dict) return .dict;
    if (inner.value == .list or inner.value == .comprehension) return .list;
    if (inner.value == .vector) return if (inner.value.vector.z == null) .vec2 else .vec3;
    if (inner.value == .block) return bodyTailType(self, context, inner.value.block);
    if (inner.value == .conditional) {
        const cond = inner.value.conditional;
        const otherwise = cond.otherwise orelse return null;
        var result: ?Type = null;
        for (cond.branches) |branch| {
            if (statements.definitelyExits(branch.body)) continue;
            const kind = bodyTailType(self, context, branch.body) orelse return null;
            result = if (result) |prev| function_types.joinType(self.build.function_types.items, prev, kind, null) else kind;
        }
        if (!statements.definitelyExits(otherwise)) {
            const kind = bodyTailType(self, context, otherwise) orelse return null;
            result = if (result) |prev| function_types.joinType(self.build.function_types.items, prev, kind, null) else kind;
        }
        return result;
    }
    if (inner.value == .member) {
        const member = inner.value.member;
        if (ungroup(member.object).value == .name) {
            const name = ungroup(member.object).value.name;
            if (modules.defaultNamespace(self, context, name, inner.span)) |native| if (builtin.namespaceConstant(native, member.name)) |value| return value.valueType();
        }
        if (modules.moduleExpression(self, member.object)) |module_index| for (self.build.modules[module_index].exports) |exposed| {
            if (std.mem.eql(u8, exposed.name, member.name) and exposed.target == .global) return self.build.types.items[exposed.target.global];
        };
        const object = expressionType(self, context, member.object) orelse return null;
        if (object.recordIndex()) |index| if (index < self.build.records.items.len) {
            for (self.build.records.items[index].fields) |field| if (std.mem.eql(u8, field.name, member.name)) return field.kind;
        };
    }
    if (inner.value == .call) {
        const call = inner.value.call;
        var target: ?CallTarget = null;
        var skip: usize = 0;
        if (call.qualified) |name| {
            target = (modules.qualifiedTarget(self, name.*) catch return null).target;
        } else if (call.dot and call.args.len != 0) {
            if (ungroup(call.args[0]).value == .name) if (modules.defaultNamespace(self, context, ungroup(call.args[0]).value.name, inner.span)) |native| {
                const signature = builtin.namespaceLookup(native, call.name) orelse return null;
                return builtinResult(self, context, signature, call.args[1..]);
            };
            if (modules.moduleExpression(self, call.args[0])) |module_index| {
                skip = 1;
                for (self.build.modules[module_index].exports) |exposed| {
                    if (std.mem.eql(u8, exposed.name, call.name)) target = exposed.target;
                }
            }
        }
        if (target == null) {
            const resolved = self.environment.unit.resolverAt(inner.span.start).callable(self.environment.unit.scopeAt(inner.span.start), call.name);
            if (resolved.shadowed) return null;
            target = if (resolved.namespace) |owner| modules.namespaceCallTarget(self, owner, call.name) else modules.callTarget(self, call.name, resolved.member);
        }
        return switch (target orelse return null) {
            .record => |index| Type.record(index),
            .function => |index| blk: {
                if (index >= self.function_base) lowering.ensureConcreteFunctionCompiled(self, index - self.function_base, inner.span) catch return null;
                break :blk calls.callFunction(self, index).result;
            },
            .builtin => |id| builtinResult(self, context, builtin.signature(id), call.args[skip..]),
            else => null,
        };
    }
    return null;
}

fn bodyTailType(self: *Compiler, context: *Context, body: []const *ast.Stmt) ?Type {
    if (statements.definitelyExits(body)) return null;
    if (body.len == 0) return .unit;
    const last = body[body.len - 1];
    if (!statements.isValueStatement(last)) return .unit;
    return expressionType(self, context, last.value.expression);
}
