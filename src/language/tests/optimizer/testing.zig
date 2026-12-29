//! Immutable input fixtures for the in-place optimizer passes.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const propagation = @import("../../optimizer/propagation.zig");
const optimizer = @import("../../optimizer.zig");
const Allocator = std.mem.Allocator;
const Value = bc.Value;
const t = std.testing;

pub fn ins(op: bc.Op, a: u32) bc.Instruction {
    return .{ .op = op, .a = a };
}

pub fn pool(a: Allocator, items: []const Value) !std.ArrayList(Value) {
    var result: std.ArrayList(Value) = .empty;
    errdefer result.deinit(a);
    try result.appendSlice(a, items);
    return result;
}

pub fn expectInt(code: []const bc.Instruction, constants: []const Value, ip: usize, expected: i64) !void {
    try t.expectEqual(bc.Op.constant, code[ip].op);
    try t.expectEqual(expected, constants[code[ip].a].int);
}

pub fn optimize(a: Allocator, original: []const bc.Instruction, constants: *std.ArrayList(Value), context: optimizer.Context) ![]const bc.Instruction {
    const code = try a.dupe(bc.Instruction, original);
    errdefer a.free(code);
    const result = try optimizer.optimizeInPlace(a, code, constants, context);
    return try a.realloc(code, result.len);
}

pub fn rewrite(a: Allocator, original: []const bc.Instruction, pool_allocator: Allocator, constants: *std.ArrayList(Value), bindings: propagation.Bindings) !?[]bc.Instruction {
    const code = try a.dupe(bc.Instruction, original);
    errdefer a.free(code);
    const count = constants.items.len;
    if (try propagation.rewriteInPlace(a, code, pool_allocator, constants, bindings)) return code;
    try t.expectEqualDeep(original, code);
    try t.expectEqual(count, constants.items.len);
    a.free(code);
    return null;
}
