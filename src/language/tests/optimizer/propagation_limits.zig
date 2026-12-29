//! Tests of propagation limits, malformed bytecode and allocation failure.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const Allocator = std.mem.Allocator;
const t = std.testing;
const propagation = @import("../../optimizer/propagation.zig");
const testing = @import("testing.zig");

test "propagation malformed bytecode and proof limits leave the pool untouched" {
    var constants = try testing.pool(t.allocator, &.{.{ .int = 7 }});
    defer constants.deinit(t.allocator);
    // A valid tail would publish the known local. Underflow and unequal
    // joins must cancel that replacement, even after visiting the load.
    const bindings: propagation.Bindings = .{ .global_types = &.{.boolean}, .local_types = &.{.int} };
    const prefix = [_]bc.Instruction{
        testing.ins(.constant, 0), testing.ins(.store_local, 0), testing.ins(.load_local, 0), testing.ins(.pop, 0),
    };
    const branch = prefix ++ [_]bc.Instruction{
        testing.ins(.load_global, 0), testing.ins(.jump_if_false, 8), testing.ins(.constant, 0),
    };
    const halt = testing.ins(.halt, 0);
    const bad = [_][]const bc.Instruction{
        &(prefix ++ [_]bc.Instruction{ testing.ins(.jump, 999), halt }),
        &(prefix ++ [_]bc.Instruction{ testing.ins(.constant, 999), halt }),
        &(prefix ++ [_]bc.Instruction{ testing.ins(.load_global, 999), halt }),
        &(prefix ++ [_]bc.Instruction{ testing.ins(.add, 0), halt }),
        &(branch ++ [_]bc.Instruction{ testing.ins(.jump, 8), halt }),
    };
    for (bad) |code| try t.expect((try testing.rewrite(t.allocator, code, t.allocator, &constants, bindings)) == null);
    const balanced = branch ++ [_]bc.Instruction{ testing.ins(.pop, 0), halt };
    const long = try t.allocator.alloc(bc.Instruction, propagation.limits.instructions + 1);
    defer t.allocator.free(long);
    @memcpy(long[0..balanced.len], &balanced);
    @memset(long[balanced.len..], halt);
    try t.expect((try testing.rewrite(t.allocator, long, t.allocator, &constants, bindings)) == null);
    const many = try t.allocator.alloc(bc.Type, propagation.limits.bindings + 1);
    defer t.allocator.free(many);
    @memset(many, .any);
    many[0] = .int;
    try t.expect((try testing.rewrite(t.allocator, &balanced, t.allocator, &constants, .{ .global_types = bindings.global_types, .local_types = many })) == null);
    try t.expectEqual(@as(usize, 1), constants.items.len);
    const result = (try testing.rewrite(t.allocator, &balanced, t.allocator, &constants, bindings)).?;
    defer t.allocator.free(result);
    try testing.expectInt(result, constants.items, 2, 7);
}

test "read-only globals count against the block state budget" {
    const globals = try t.allocator.alloc(bc.Type, propagation.limits.bindings - 1);
    defer t.allocator.free(globals);
    @memset(globals, .int);
    const start = [_]bc.Instruction{
        testing.ins(.constant, 0), testing.ins(.store_local, 0), testing.ins(.load_local, 0), testing.ins(.pop, 0),
    };
    var code: [start.len + propagation.limits.cells / propagation.limits.bindings + 1]bc.Instruction = undefined;
    @memcpy(code[0..start.len], &start);
    for (code[start.len .. code.len - 1], start.len..) |*ins, ip| ins.* = testing.ins(.jump, @intCast(ip + 1));
    code[code.len - 1] = testing.ins(.halt, 0);
    var constants = try testing.pool(t.allocator, &.{.{ .int = 7 }});
    defer constants.deinit(t.allocator);
    try t.expect(!try propagation.rewriteInPlace(t.allocator, &code, t.allocator, &constants, .{ .local_types = &.{.int}, .global_types = globals }));
    try t.expectEqual(1, constants.items.len);
    try t.expect(try propagation.rewriteInPlace(t.allocator, &code, t.allocator, &constants, .{ .local_types = &.{.int} }));
    try testing.expectInt(&code, constants.items, 2, 7);
}

test "failed constant reservation keeps instructions and literals intact" {
    var constants = try std.ArrayList(bc.Value).initCapacity(t.allocator, 1);
    defer constants.deinit(t.allocator);
    constants.appendAssumeCapacity(.{ .int = 7 });
    const original = [_]bc.Instruction{
        testing.ins(.constant, 0), testing.ins(.store_local, 0), testing.ins(.load_local, 0), testing.ins(.pop, 0), testing.ins(.halt, 0),
    };
    var code = original;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0, .resize_fail_index = 0 });
    try t.expectError(error.OutOfMemory, propagation.rewriteInPlace(t.allocator, &code, failing.allocator(), &constants, .{ .local_types = &.{.int} }));
    try t.expectEqualDeep(original, code);
    try t.expectEqualDeep(@as([]const bc.Value, &.{.{ .int = 7 }}), constants.items);
}

fn allocationExercise(a: Allocator) !void {
    var constants = try testing.pool(a, &.{.{ .int = 7 }});
    defer constants.deinit(a);
    const code = [_]bc.Instruction{ testing.ins(.constant, 0), testing.ins(.store_global, 0), testing.ins(.load_global, 0), testing.ins(.store_global, 1), testing.ins(.halt, 0) };
    const result = (try testing.rewrite(a, &code, a, &constants, .{ .global_types = &.{ .int, .int } })).?;
    defer a.free(result);
    try testing.expectInt(result, constants.items, 2, 7);
}

test "propagation releases all allocations including partial pool rewrites" {
    try allocationExercise(t.allocator);
    try t.checkAllAllocationFailures(t.allocator, allocationExercise, .{});
}

fn argumentAllocationExercise(a: Allocator) !void {
    var constants = try testing.pool(a, &.{ .{ .int = 7 }, .{ .int = 11 } });
    defer constants.deinit(a);
    const code = [_]bc.Instruction{
        testing.ins(.constant, 0),     testing.ins(.constant, 1),     .{ .op = .bind_arguments, .a = 0, .b = 2 },
        testing.ins(.store_global, 0), testing.ins(.store_global, 1), testing.ins(.load_global, 0),
        testing.ins(.store_global, 2), testing.ins(.load_global, 1),  testing.ins(.store_global, 3),
        testing.ins(.halt, 0),
    };
    const result = (try testing.rewrite(a, &code, a, &constants, .{
        .global_types = &.{ .int, .int, .int, .int },
        .argument_bindings = &.{.{ .slots = &.{ 1, 0 }, .parameter_count = 2 }},
    })).?;
    defer a.free(result);
    try testing.expectInt(result, constants.items, 5, 7);
    try testing.expectInt(result, constants.items, 7, 11);
    try t.expectEqualDeep(code[2], result[2]);
}

test "argument permutations preserve evaluated facts and release every failed allocation" {
    try argumentAllocationExercise(t.allocator);
    try t.checkAllAllocationFailures(t.allocator, argumentAllocationExercise, .{});
}

test "invalid argument descriptors leave propagation and the constant pool unchanged" {
    var constants = try testing.pool(t.allocator, &.{.{ .int = 7 }});
    defer constants.deinit(t.allocator);
    const code = [_]bc.Instruction{
        testing.ins(.constant, 0),    testing.ins(.constant, 0), .{ .op = .bind_arguments, .a = 0, .b = 2 },
        testing.ins(.store_local, 0), testing.ins(.pop, 0),      testing.ins(.load_local, 0),
        testing.ins(.pop, 0),         testing.ins(.halt, 0),
    };
    for ([_]bc.ArgumentBinding{
        .{ .slots = &.{ 0, 0 }, .parameter_count = 2 },
        .{ .slots = &.{ 0, 2 }, .parameter_count = 2 },
        .{ .slots = &.{0}, .parameter_count = 2 },
        .{ .slots = &.{ 0, 1 }, .parameter_count = 3 },
    }) |binding| {
        try t.expect((try testing.rewrite(t.allocator, &code, t.allocator, &constants, .{ .local_types = &.{.int}, .argument_bindings = &.{binding} })) == null);
        try t.expectEqual(@as(usize, 1), constants.items.len);
    }
    try t.expect((try testing.rewrite(t.allocator, &code, t.allocator, &constants, .{ .local_types = &.{.int} })) == null);
    try t.expectEqual(@as(usize, 1), constants.items.len);
    const result = (try testing.rewrite(t.allocator, &code, t.allocator, &constants, .{
        .local_types = &.{.int},
        .argument_bindings = &.{.{ .slots = &.{ 0, 1 }, .parameter_count = 2 }},
    })).?;
    defer t.allocator.free(result);
    try testing.expectInt(result, constants.items, 5, 7);
}

test "binding groups propagate only checked fixed slots and reject malformed declarations" {
    var constants = try testing.pool(t.allocator, &.{.{ .int = 7 }});
    defer constants.deinit(t.allocator);
    const code = [_]bc.Instruction{
        testing.ins(.constant, 0),   testing.ins(.constant, 0), .{ .op = .bind_parameters, .b = 2 },
        testing.ins(.load_local, 0), testing.ins(.pop, 0),      testing.ins(.halt, 0),
    };
    for ([_][]const bc.Binding{
        &.{},
        &.{.{ .kind = .number }},
        &.{.{ .kind = .number, .fixed = .{ .base = 1, .len = 1 } }},
        &.{.{ .kind = .number, .fixed = .{ .base = std.math.maxInt(u32), .len = 3 } }},
    }) |decls| {
        try t.expect((try testing.rewrite(t.allocator, &code, t.allocator, &constants, .{ .local_types = &.{ .int, .list }, .declarations = decls })) == null);
        try t.expectEqual(1, constants.items.len);
    }
    const result = (try testing.rewrite(t.allocator, &code, t.allocator, &constants, .{
        .local_types = &.{ .int, .list },
        .declarations = &.{.{ .kind = .number, .fixed = .{ .base = 0, .len = 1 } }},
    })).?;
    defer t.allocator.free(result);
    try testing.expectInt(result, constants.items, 3, 7);
}
