//! Indirect function-value calls (`call_value`) and `.with(...)` partial application.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const function_types = @import("../function_types.zig");
const Type = bc.Type;
const Span = source.Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const expressions = @import("expressions.zig");
const declarations = @import("declarations.zig");
const modules = @import("modules.zig");
const template_calls = @import("template_calls.zig");
const CallTarget = modules.CallTarget;

pub fn functionValue(self: *Compiler, context: *Context, target: CallTarget, expected: ?Type, span: Span) anyerror!Context.Ref {
    // Taking a function value has no effects. A flow scan cannot choose a
    // specialization until its target signature is resolved by the query.
    if (context.deferResult()) {
        const shape = if (expected) |kind| kind.unwrap() else Type.function;
        return context.read(.constant, 0, if (shape.functionIndex() != null) shape else .function, span);
    }
    switch (target) {
        .function => |index| {
            const function = try declarations.function(context, index, span);
            const callee = try context.constant(.{ .function = .{ .bytecode = index } }, span);
            const sig = try function_types.fromBytecode(self.build.syntax_allocator, function);
            return callee.as(.functionSignature(try self.internFunctionType(sig)));
        },
        .builtin => |id| {
            const callee = try context.constant(.{ .function = .{ .native = @backingInt(id) } }, span);
            const sig = try function_types.fromBuiltin(self.build.syntax_allocator, builtin.signature(id));
            return callee.as(.functionSignature(try self.internFunctionType(sig)));
        },
        .template => |template_id| {
            const name = self.build.templates.items[template_id].statement.value.function.name;
            if (expected) |exp| if (exp.unwrap().functionIndex()) |sig_id| {
                return template_calls.instantiateForExpected(self, context, template_id, sig_id, span);
            };
            return self.fail(span, "polymorphic function '{s}' cannot be used as a value without a target function type (for example 'f: fn(...) -> ... := {s}')", .{ name, name });
        },
        else => return self.fail(span, "only functions can be used as callable values", .{}),
    }
}

const MatchedArgs = struct {
    inputs: Context.Window,
    pos_seen: usize,
    named_supplied: []bool,
    bound_named: std.ArrayList([]const u8),
};

/// Compile and type-check explicit arguments against a typed `FunctionType`
/// (shared by indirect calls and `.with(...)`).
fn matchFunctionTypeArgs(
    self: *Compiler,
    context: *Context,
    sig: function_types.FunctionType,
    args: []const *ast.Expr,
    labels: []const ?[]const u8,
    callee_name: []const u8,
) anyerror!MatchedArgs {
    const scratch = context.localAllocator();
    const named = sig.namedParams();
    const named_supplied = try scratch.alloc(bool, named.len);
    @memset(named_supplied, false);
    var bound_named: std.ArrayList([]const u8) = .empty;
    var pos_seen: usize = 0;
    var inputs = context.window();

    for (args, 0..) |arg, i| {
        const label = if (labels.len == 0) null else labels[i];
        const expected = if (label) |l| named_arg: {
            var matched: ?usize = null;
            for (named, 0..) |np, ni| {
                if (np.name) |n| if (std.mem.eql(u8, n, l)) {
                    matched = ni;
                    break;
                };
            }
            const ni = matched orelse return self.fail(arg.span, "unknown named argument '{s}' for '{s}'", .{ l, callee_name });
            if (named_supplied[ni]) return self.fail(arg.span, "argument '{s}' supplied more than once", .{l});
            named_supplied[ni] = true;
            try bound_named.append(scratch, l);
            break :named_arg named[ni].kind;
        } else positional: {
            if (pos_seen >= sig.positional_count and sig.variadic == null)
                return self.fail(arg.span, "too many positional arguments for '{s}'", .{callee_name});
            const exp_kind = if (pos_seen < sig.positional_count) sig.params[pos_seen].kind else sig.variadic.?;
            pos_seen += 1;
            break :positional exp_kind;
        };
        const actual = try expressions.compileExpressionWithExpected(self, context, arg, expected);
        try self.require(expected, actual.kind, arg.span);
        inputs.append(actual);
    }
    return .{ .inputs = inputs, .pos_seen = pos_seen, .named_supplied = named_supplied, .bound_named = bound_named };
}

pub fn callFunctionValue(self: *Compiler, context: *Context, callee: Context.Ref, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Context.Ref {
    if (context.deferResult()) return dynamicCall(self, context, callee, call, skip, .call_value, span);
    const sig_id = callee.kind.functionIndex() orelse return dynamicCall(self, context, callee, call, skip, .call_value, span);
    const sig = self.build.function_types.items[sig_id];
    const args = call.args[skip..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[skip..];
    const matched = try matchFunctionTypeArgs(self, context, sig, args, labels, call.name);

    const min_pos = sig.requiredPositionalCount();
    if (matched.pos_seen < min_pos)
        return self.fail(span, "function '{s}' expects at least {d} positional arguments, found {d}", .{ call.name, min_pos, matched.pos_seen });
    for (sig.namedParams(), matched.named_supplied) |np, supplied| {
        if (!np.optional and !supplied)
            return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ np.name.?, call.name });
    }

    const names = try context.callNames(call.argument_names, skip, span);
    const result = try context.define(.{ .op = .call_value, .a = names, .b = matched.inputs.len }, callee.withArguments(matched.inputs), sig.result, span);
    // Validate and coerce covariant indirect returns (e.g. int -> float, object -> picture, any -> T).
    if (!sig.result.is(.any) and !sig.result.is(.unit)) {
        const tmp = try context.temporary(sig.result, span);
        _ = try context.effect(.{ .op = .store_local, .a = tmp }, result.window(), span);
        return context.read(.local, tmp, sig.result, span);
    }
    return result;
}

pub fn compileWithCall(self: *Compiler, context: *Context, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), span: Span) anyerror!Context.Ref {
    if (!context.effectsOnly()) if (try template_calls.resolveTemplateReceiver(self, context, call.args[0])) |template_id| {
        return template_calls.compileTemplateWith(self, context, template_id, call, span);
    };
    const callee = try expressions.compileExpression(self, context, call.args[0]);
    if (context.deferResult()) return dynamicCall(self, context, callee, call, 1, .bind_function, span);
    try self.require(bc.Op.bind_function.fixedInput(0), callee.kind, call.args[0].span);
    const args = call.args[1..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[1..];
    const sig_id = callee.kind.functionIndex() orelse return dynamicCall(self, context, callee, call, 1, .bind_function, span);
    const sig = self.build.function_types.items[sig_id];
    const matched = try matchFunctionTypeArgs(self, context, sig, args, labels, ".with");
    const names = try context.callNames(call.argument_names, 1, span);
    const result = try context.fixed(.{ .op = .bind_function, .a = names, .b = matched.inputs.len }, callee.withArguments(matched.inputs), span);
    const remaining = try function_types.partialApply(self.build.syntax_allocator, sig, matched.pos_seen, matched.bound_named.items);
    return result.as(.functionSignature(try self.internFunctionType(remaining)));
}

fn dynamicCall(self: *Compiler, context: *Context, callee: Context.Ref, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, comptime op: bc.Op, span: Span) !Context.Ref {
    var inputs = context.window();
    for (call.args[skip..]) |arg| inputs.append(try expressions.compileExpression(self, context, arg));
    const names = try context.callNames(call.argument_names, skip, span);
    const result: Type = if (op == .call_value) .any else op.contract().fixedResult();
    return context.define(.{ .op = op, .a = names, .b = inputs.len }, callee.withArguments(inputs), result, span);
}
