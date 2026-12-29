//! Typed function signatures: interning, formatting, callability subtyping,
//! and partial-application (`.with`) signature calculation.
const std = @import("std");
const bc = @import("bytecode.zig");
const builtin = @import("builtin.zig");
const types = @import("types.zig");
const Type = types.Type;

pub const Param = struct {
    /// Null for positional parameters; non-null for named parameters after ';'.
    name: ?[]const u8 = null,
    kind: Type,
    /// True when the parameter has a default value and may be omitted at call sites.
    optional: bool = false,
};

pub const FunctionType = struct {
    /// Positional parameters occupy `0..positional_count`; named parameters
    /// occupy `positional_count..params.len`.
    params: []const Param,
    positional_count: usize,
    /// Optional variadic element type for trailing positional arguments.
    variadic: ?Type = null,
    result: Type,

    pub fn requiredPositionalCount(self: FunctionType) usize {
        var count = self.positional_count;
        while (count != 0 and self.params[count - 1].optional) count -= 1;
        return count;
    }

    pub fn namedParams(self: FunctionType) []const Param {
        return self.params[self.positional_count..];
    }

    pub fn findNamed(self: FunctionType, name: []const u8) ?Param {
        for (self.namedParams()) |param| {
            if (param.name) |n| if (std.mem.eql(u8, n, name)) return param;
        }
        return null;
    }

    pub fn eql(a: FunctionType, b: FunctionType) bool {
        if (a.positional_count != b.positional_count) return false;
        if (a.params.len != b.params.len) return false;
        if (!a.result.eql(b.result)) return false;
        if ((a.variadic == null) != (b.variadic == null)) return false;
        if (a.variadic) |av| if (!av.eql(b.variadic.?)) return false;
        for (a.params, b.params, 0..) |ap, bp, i| {
            if (!ap.kind.eql(bp.kind) or ap.optional != bp.optional) return false;
            if (i >= a.positional_count) {
                const an = ap.name orelse "";
                const bn = bp.name orelse "";
                if (!std.mem.eql(u8, an, bn)) return false;
            }
        }
        return true;
    }
};

/// Intern a `FunctionType` into `table`, duplicating its `params` slice (and
/// named parameter strings) into `allocator` only on first insertion.
pub fn intern(allocator: std.mem.Allocator, table: *std.ArrayList(FunctionType), candidate: FunctionType) !u32 {
    for (table.items, 0..) |existing, i| {
        if (existing.eql(candidate)) return @intCast(i);
    }
    const params = try allocator.alloc(Param, candidate.params.len);
    for (candidate.params, params, 0..) |p, *dst, i| {
        dst.* = .{
            .name = if (i >= candidate.positional_count)
                (if (p.name) |n| try allocator.dupe(u8, n) else null)
            else
                null,
            .kind = p.kind,
            .optional = p.optional,
        };
    }
    const index: u32 = @intCast(table.items.len);
    try table.append(allocator, .{
        .params = params,
        .positional_count = candidate.positional_count,
        .variadic = candidate.variadic,
        .result = candidate.result,
    });
    return index;
}

/// Extract a `FunctionType` from a concrete bytecode function.
pub fn fromBytecode(allocator: std.mem.Allocator, f: bc.Function) !FunctionType {
    const fixed = f.fixedCount();
    const pos = f.positionalCount();
    const params = try allocator.alloc(Param, fixed);
    for (0..fixed) |i| {
        const has_default = (i < f.defaults.len and f.defaults[i] != null) or
            (i < f.default_functions.len and f.default_functions[i] != null);
        params[i] = .{
            .name = if (i >= pos and i < f.parameter_names.len) f.parameter_names[i] else null,
            .kind = f.parameters[i],
            .optional = has_default,
        };
    }
    return .{
        .params = params,
        .positional_count = pos,
        .variadic = f.variadic,
        .result = f.result,
    };
}

/// Extract a `FunctionType` from a builtin signature.
pub fn fromBuiltin(allocator: std.mem.Allocator, s: builtin.Signature) !FunctionType {
    const pos = s.positional_count;
    const params = try allocator.alloc(Param, s.args.len);
    for (s.args, 0..) |kind, i| {
        params[i] = .{
            .name = if (i >= pos and i < s.parameter_names.len) s.parameter_names[i] else null,
            .kind = kind,
            .optional = s.parameter(i).?.allows_omitted,
        };
    }
    return .{
        .params = params,
        .positional_count = pos,
        .variadic = s.variadic,
        .result = s.result,
    };
}

/// Reconstruct the remaining `FunctionType` of a runtime function value
/// (bytecode, native, or `.with`-bound) for runtime signature validation.
pub fn fromRuntimeValue(allocator: std.mem.Allocator, program: *const bc.Program, value: types.Function) !?FunctionType {
    var base: FunctionType = switch (value.target()) {
        .bytecode => |index| blk: {
            if (index >= program.functions.len) return null;
            break :blk try fromBytecode(allocator, program.functions[index]);
        },
        .native => |index| blk: {
            const id = builtin.idAt(index) orelse return null;
            break :blk try fromBuiltin(allocator, builtin.signature(id));
        },
    };
    if (value != .bound) return base;

    const bound = value.bound;
    const target_names: []const []const u8 = switch (value.target()) {
        .bytecode => |index| program.functions[index].parameter_names,
        .native => |index| builtin.signature(builtin.idAt(index).?).parameter_names,
    };
    // Mark which positional slots are already bound and which named params
    // have been supplied (becoming optional & still overridable).
    const bound_pos = try allocator.alloc(bool, base.positional_count);
    @memset(bound_pos, false);
    const mutable_params = try allocator.dupe(Param, base.params);
    for (bound.names) |label| {
        const l = label orelse continue; // variadic tail does not consume fixed slots
        var matched = false;
        for (0..base.positional_count) |i| {
            if (i < target_names.len and std.mem.eql(u8, target_names[i], l)) {
                bound_pos[i] = true;
                matched = true;
                break;
            }
        }
        if (!matched) {
            for (mutable_params[base.positional_count..]) |*p| {
                if (p.name) |n| if (std.mem.eql(u8, n, l)) {
                    p.optional = true;
                    break;
                };
            }
        }
    }
    var remaining_pos: usize = 0;
    for (bound_pos) |is_bound| if (!is_bound) {
        remaining_pos += 1;
    };
    const named_count = mutable_params.len - base.positional_count;
    const out = try allocator.alloc(Param, remaining_pos + named_count);
    var next: usize = 0;
    for (0..base.positional_count) |i| if (!bound_pos[i]) {
        out[next] = mutable_params[i];
        next += 1;
    };
    @memcpy(out[next..], mutable_params[base.positional_count..]);
    base.params = out;
    base.positional_count = remaining_pos;
    return base;
}

/// Compute the remaining `FunctionType` after `.with(...)` binds `pos_count`
/// positional arguments and `named_labels` named arguments.
pub fn partialApply(allocator: std.mem.Allocator, base: FunctionType, pos_count: usize, named_labels: []const []const u8) !FunctionType {
    const consumed_pos = @min(pos_count, base.positional_count);
    const remaining_pos = base.positional_count - consumed_pos;
    const named_count = base.params.len - base.positional_count;
    const out = try allocator.alloc(Param, remaining_pos + named_count);
    @memcpy(out[0..remaining_pos], base.params[consumed_pos..base.positional_count]);
    @memcpy(out[remaining_pos..], base.params[base.positional_count..]);
    for (named_labels) |label| {
        for (out[remaining_pos..]) |*p| {
            if (p.name) |n| if (std.mem.eql(u8, n, label)) {
                p.optional = true;
                break;
            };
        }
    }
    return .{
        .params = out,
        .positional_count = remaining_pos,
        .variadic = base.variadic,
        .result = base.result,
    };
}

/// Callability-based assignability with structural function subtyping:
/// an `actual` function satisfies `expected` iff every call permitted by
/// `expected` is a valid call to `actual` and `actual.result` is accepted by
/// `expected.result`.
pub fn acceptsType(table: []const FunctionType, expected: Type, actual: Type, static_picture: bool) bool {
    return acceptsTypeDepth(table, expected, actual, static_picture, 0);
}

fn acceptsTypeDepth(table: []const FunctionType, expected: Type, actual: Type, static_picture: bool, depth: usize) bool {
    if (depth > 32) return expected.eql(actual);
    if (static_picture and Type.acceptsStatic(expected, actual)) return true;
    if (!static_picture and Type.accepts(expected, actual)) return true;
    if (expected.is(.any) or actual.is(.any)) return true;
    if (expected.isOptional()) {
        if (actual.is(.none)) return true;
        return acceptsTypeDepth(table, expected.unwrap(), actual.unwrap(), static_picture, depth + 1);
    }
    if (actual.isOptional()) return false;
    const exp_id = expected.functionIndex() orelse return false;
    const act_id = actual.functionIndex() orelse return false;
    if (exp_id >= table.len or act_id >= table.len) return false;
    return acceptsSignatureDepth(table, table[exp_id], table[act_id], static_picture, depth + 1);
}

pub fn acceptsSignature(table: []const FunctionType, expected: FunctionType, actual: FunctionType, static_picture: bool) bool {
    return acceptsSignatureDepth(table, expected, actual, static_picture, 0);
}

fn acceptsSignatureDepth(table: []const FunctionType, expected: FunctionType, actual: FunctionType, static_picture: bool, depth: usize) bool {
    // Result type is covariant.
    if (!acceptsTypeDepth(table, expected.result, actual.result, static_picture, depth + 1)) return false;

    // Positional parameters: actual cannot require more than expected guarantees,
    // and actual must accept every positional argument expected permits.
    if (actual.requiredPositionalCount() > expected.requiredPositionalCount()) return false;
    if (actual.variadic == null and expected.positional_count > actual.positional_count) return false;
    for (0..expected.positional_count) |i| {
        const act_param = if (i < actual.positional_count) actual.params[i].kind else actual.variadic.?;
        // Parameter types are contravariant.
        if (!acceptsTypeDepth(table, act_param, expected.params[i].kind, static_picture, depth + 1)) return false;
    }
    if (expected.variadic) |exp_var| {
        const act_var = actual.variadic orelse return false;
        if (expected.positional_count < actual.positional_count) {
            for (expected.positional_count..actual.positional_count) |i| {
                if (!acceptsTypeDepth(table, actual.params[i].kind, exp_var, static_picture, depth + 1)) return false;
            }
        }
        if (!acceptsTypeDepth(table, act_var, exp_var, static_picture, depth + 1)) return false;
    }

    // Named parameters: every named param in `expected` must exist in `actual`
    // with contravariant type and compatible optionality.
    for (expected.namedParams()) |exp_named| {
        const name = exp_named.name orelse return false;
        const act_named = actual.findNamed(name) orelse return false;
        if (exp_named.optional and !act_named.optional) return false;
        if (!acceptsTypeDepth(table, act_named.kind, exp_named.kind, static_picture, depth + 1)) return false;
    }
    // Every required named param in `actual` must be required in `expected`.
    for (actual.namedParams()) |act_named| {
        if (act_named.optional) continue;
        const name = act_named.name orelse return false;
        const exp_named = expected.findNamed(name) orelse return false;
        if (exp_named.optional) return false;
    }
    return true;
}

/// Join two types across branches while preserving compatible function signatures.
pub fn joinType(table: []const FunctionType, a: Type, b: Type, expected: ?Type) Type {
    if (a.eql(b)) return a;
    if (a.is(.any) or b.is(.any)) return .any;
    if (a.is(.none)) return if (b.isOptional()) b else b.optionalOf() orelse .any;
    if (b.is(.none)) return if (a.isOptional()) a else a.optionalOf() orelse .any;
    const opt = a.isOptional() or b.isOptional();
    const left = a.unwrap();
    const right = b.unwrap();
    if (left.isCallable() and right.isCallable()) {
        const base: Type = if (acceptsType(table, left, right, true))
            left
        else if (acceptsType(table, right, left, true))
            right
        else if (expected) |exp| blk: {
            const target = exp.unwrap();
            if (target.isCallable() and acceptsType(table, target, left, true) and acceptsType(table, target, right, true))
                break :blk target;
            break :blk Type.function;
        } else Type.function;
        return if (opt) base.optionalOf() orelse .any else base;
    }
    return Type.join(a, b);
}

/// Result type of `left ?? right`, preserving structural function subtyping.
pub fn coalesceType(table: []const FunctionType, left: Type, right: Type, expected: ?Type) ?Type {
    if (Type.coalesce(left, right)) |basic| {
        if (left.isOptional() and left.unwrap().isCallable() and right.unwrap().isCallable()) {
            const joined = joinType(table, left.unwrap(), right.unwrap(), expected);
            return if (right.isOptional()) joined.optionalOf() orelse .any else joined;
        }
        return basic;
    }
    return null;
}

pub fn formatSignature(
    records: []const bc.Record,
    table: []const FunctionType,
    sig: FunctionType,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    try writer.writeAll("fn(");
    for (sig.params[0..sig.positional_count], 0..) |param, i| {
        if (i != 0) try writer.writeAll(", ");
        try formatType(records, table, param.kind, writer);
        if (param.optional) try writer.writeAll(" = _");
    }
    if (sig.variadic) |element| {
        if (sig.positional_count != 0) try writer.writeAll(", ");
        try formatType(records, table, element, writer);
        try writer.writeAll("...");
    }
    const named = sig.namedParams();
    if (named.len != 0) {
        try writer.writeAll("; ");
        for (named, 0..) |param, i| {
            if (i != 0) try writer.writeAll(", ");
            if (param.name) |n| try writer.print("{s}: ", .{n});
            try formatType(records, table, param.kind, writer);
            if (param.optional) try writer.writeAll(" = _");
        }
    }
    try writer.writeByte(')');
    if (!sig.result.is(.unit)) {
        try writer.writeAll(" -> ");
        try formatType(records, table, sig.result, writer);
    }
}

pub fn formatType(
    records: []const bc.Record,
    table: []const FunctionType,
    kind: Type,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    switch (kind) {
        .builtin => |b| try writer.writeAll(b.name()),
        .nominal => |index| try writer.writeAll(if (index < records.len) records[index].name else "struct"),
        .function_signature => |index| {
            if (index < table.len) {
                try formatSignature(records, table, table[index], writer);
            } else {
                try writer.writeAll("function");
            }
        },
        .optional => |inner| switch (inner) {
            .builtin => |b| try writer.writeAll(b.optionalName()),
            .nominal => |index| {
                try writer.writeAll(if (index < records.len) records[index].name else "struct");
                try writer.writeByte('?');
            },
            .function_signature => |index| {
                if (index < table.len) {
                    try writer.writeByte('(');
                    try formatSignature(records, table, table[index], writer);
                    try writer.writeAll(")?");
                } else {
                    try writer.writeAll("function?");
                }
            },
        },
    }
}
