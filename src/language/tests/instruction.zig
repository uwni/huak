//! Encoding invariants independent of parser, optimizer and target pointer size.
const std = @import("std");
const t = std.testing;
const I = @import("../Instruction.zig");

test "all operand shapes respect the dense frame growth bound" {
    var peak: u32 = 0;
    for (std.enums.values(I.Op)) |op| {
        // Counts are constant or monotone in one immediate. Check the
        // minimum input sizes and a large argument permutation.
        for ([_]u32{ 0, 1, 70000 }) |a| for ([_]u32{ 0, 1, 70000 }) |b| {
            const n = (I{ .op = op, .a = a, .b = b }).arity().?;
            peak = @max(peak, n.produced -| n.consumed);
        };
    }
    try t.expectEqual(I.max_growth, peak);
}

test "every opcode distinguishes unallocated operands and checks its entire register footprint" {
    try t.expectEqual(@as(usize, 16), @sizeOf(I));
    try t.expectEqual(@as(usize, 4), @alignOf(I));
    for (std.enums.values(I.Op)) |op| {
        var inst: I = .{ .op = op, .a = 1, .b = 2 };
        try t.expectError(error.Unallocated, inst.registers(20));
        inst.mode = .tagged;
        const arity = inst.arity().?;
        const regs = try inst.registers(20);
        if (op.info().numeric != .unsupported) {
            // Scalar dispatch checks the fixed source and destination
            // indices directly. Keep that layout tied to the shared schema.
            const shape = op.info().inputs;
            try t.expect(shape == .ab or (shape == .b and shape.b == .one));
            try t.expectEqual(1, arity.produced);
        }
        var needed = regs.writes.base + regs.writes.len;
        const reads: u32 = switch (regs.reads) {
            .pair => |p| blk: {
                needed = @max(needed, p[0] + 1, p[1] + 1);
                break :blk 2;
            },
            .window => |w| blk: {
                needed = @max(needed, w.base + w.len);
                break :blk w.len;
            },
        };
        try t.expectEqual(arity.consumed + @as(u32, if (op == .iterate_advance) 3 else @intFromBool(op == .load_local)), reads);
        needed = @max(needed, regs.updates.base + regs.updates.len);
        try t.expectEqual(arity.produced + @intFromBool(op == .store_local), regs.writes.len);
        _ = try inst.registers(needed);
        if (needed > 0) try t.expectError(error.InvalidRegister, inst.registers(needed - 1));
    }
}

test "homogeneous numeric sources can name independent local registers or alias the destination" {
    const sum: I = .{ .op = .add, .mode = .int, .dst = 70000, .a = 70000, .b = 2 };
    const regs = try sum.registers(70001);
    try t.expectEqualDeep([2]u32{ 70000, 2 }, regs.reads.pair);
    try t.expectEqualDeep(I.Window{ .base = 70000, .len = 1 }, regs.writes);
    const square: I = .{ .op = .multiply, .mode = .number, .dst = 2, .a = 3, .b = 3 };
    try t.expectEqualDeep([2]u32{ 3, 3 }, (try square.registers(4)).reads.pair);
    try t.expectError(error.InvalidRegister, square.registers(3));
    try t.expect(I.Op.multiply.info().numeric == .same);
    try t.expect(I.Op.divide.info().numeric == .number);
    try t.expect(I.Op.power.info().numeric == .number);
    try t.expect(I.Op.equal.info().numeric == .boolean);
    try t.expect(I.Op.equal.info().extra == .equality);
    try t.expect(I.Op.slice.info().extra == .slice);
    try t.expectError(error.InvalidMode, (I{ .op = .index, .mode = .int }).registers(10));
}

fn windows(ins: I, read: u32, inputs: u32, write: u32, outputs: u32) !void {
    var allocated = ins;
    allocated.mode = .tagged;
    const regs = try allocated.registers(@max(read + inputs, write + outputs));
    try t.expectEqualDeep(I.Window{ .base = read, .len = inputs }, regs.reads.window);
    try t.expectEqualDeep(I.Window{ .base = write, .len = outputs }, regs.writes);
}

test "bindings, asymmetric iteration and duplication expose ordered reads and writes" {
    try windows(.{ .op = .load_local, .a = 2, .dst = 14 }, 2, 1, 14, 1);
    try windows(.{ .op = .store_local, .a = 2, .b = 14 }, 14, 1, 2, 1);
    try windows(.{ .op = .duplicate, .b = 4, .dst = 7 }, 4, 1, 7, 2);
    try windows(.{ .op = .iterate_init, .a = 0, .b = 3, .dst = 7 }, 3, 3, 7, 3);
    try windows(.{ .op = .iterate_init, .a = 1, .b = 3, .dst = 7 }, 3, 1, 7, 3);
    const entry: I = .{ .op = .iterate_test, .mode = .tagged, .b = 3, .dst = 7, .a = 10 };
    const advance: I = .{ .op = .iterate_advance, .mode = .tagged, .b = 3, .dst = 7, .a = 2 };
    try windows(entry, 7, 3, 7, 1);
    try windows(advance, 3, 3, 7, 1);
    try t.expectEqualDeep(I.Window{ .base = 3, .len = 3 }, (try entry.registers(10)).updates);
    try t.expectEqualDeep(I.Window{ .base = 3, .len = 1 }, (try advance.registers(8)).updates);
    try t.expectEqualDeep([2]?usize{ 10, 2 }, entry.successors(1));
    try t.expectEqualDeep([2]?usize{ 2, 10 }, advance.successors(9));
}

test "call windows include the callable only for indirect calls and binding" {
    try windows(.{ .op = .call, .a = 77, .b = 0, .dst = 8 }, 8, 0, 8, 1);
    try windows(.{ .op = .call_builtin, .a = 91234, .b = 22, .dst = 8 }, 8, 22, 8, 1);
    try windows(.{ .op = .call_value, .a = 1, .b = 22, .dst = 8 }, 8, 23, 8, 1);
    try windows(.{ .op = .bind_function, .a = 1, .b = 22, .dst = 8 }, 8, 23, 8, 1);
    try windows(.{ .op = .bind_arguments, .a = 4, .b = 22, .dst = 8 }, 8, 22, 8, 22);
    try windows(.{ .op = .make_record, .a = 1, .b = 22, .dst = 8 }, 8, 22, 8, 1);
}

test "field hints, literal RHS offsets and Typst flags remain full-width immediates" {
    const max = std.math.maxInt(u32);
    try windows(.{ .op = .field, .a = max, .b = max, .dst = 4 }, 4, 1, 4, 1);
    try windows(.{ .op = .set_field, .a = max, .b = max, .dst = 4 }, 4, 2, 4, 0);
    try windows(.{ .op = .set_index, .b = 4 }, 4, 3, 0, 0);
    try windows(.{ .op = .list_append_items, .a = 2, .b = max, .dst = 4 }, 4, 3, 4, 0);
    try t.expect(I.Op.list_append_items.info().failure == .literal_then_target);
    const captured: u32 = @bitCast(I.TypstCaptures{ .pairs = 3, .whole = true });
    try windows(.{ .op = .typst, .a = max, .b = captured, .dst = 2 }, 2, 6, 2, 1);
    try windows(.{ .op = .typst_module, .a = max, .b = captured, .dst = 2 }, 2, 7, 2, 1);
    try windows(.{ .op = .typst_metrics, .b = captured, .dst = 2 }, 2, 6, 2, 1);
    try t.expect(I.Op.typst_module.info().pool == .string);
    try t.expect(I.Op.typst_metrics.info().pool == .none);
}

test "window arithmetic rejects length overflow and base plus length overflow before indexing" {
    const max = std.math.maxInt(u32);
    for ([_]I{
        .{ .op = .make_dict, .a = max / 2 + 1 },
        .{ .op = .call_value, .b = max },
        .{ .op = .bind_function, .b = max },
        .{ .op = .list_append_items, .a = max },
    }) |raw| {
        try t.expect(raw.arity() == null);
        var ins = raw;
        ins.mode = .tagged;
        try t.expectError(error.InvalidRegister, ins.registers(max));
    }
    try windows(.{ .op = .typst_module, .b = max }, 0, max, 0, 1);
    const capture: I = .{ .op = .typst_module, .mode = .tagged, .b = max, .dst = 1 };
    try t.expectError(error.InvalidRegister, capture.registers(max));
    const duplicate: I = .{ .op = .duplicate, .mode = .tagged, .dst = max - 1 };
    try t.expectError(error.InvalidRegister, duplicate.registers(max));
}

test "conditional successors preserve target before fallthrough and exits do not fall through" {
    const target = std.math.maxInt(u32);
    const branch: I = .{ .op = .jump_if_false, .a = target, .b = 3 };
    try windows(branch, 3, 1, 0, 0);
    try t.expectEqualDeep([2]?usize{ target, 8 }, branch.successors(7));
    try t.expectEqualDeep([2]?usize{ target, null }, (I{ .op = .jump, .a = target }).successors(7));
    for ([_]I.Op{ .return_value, .halt }) |op| {
        try t.expectEqualDeep([2]?usize{ null, null }, (I{ .op = op }).successors(7));
    }
}
