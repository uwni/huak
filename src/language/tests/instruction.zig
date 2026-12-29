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
            const ins: I = .{ .op = op, .a = a, .b = b };
            if (op.immediate() == .mode and a > 1) {
                try t.expect(ins.arity() == null);
                continue;
            }
            const n = ins.arity().?;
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

test "comparison targets use the full destination word and never allocate a register" {
    const to = std.math.maxInt(u32);
    for ([_]I.Mode{ .int_number, .quantity, .float }) |mode| {
        const compare: I = .{
            .op = .less,
            .mode = mode,
            .dst = to,
            .address = .{ .left = .global, .right = .constant, .bind = .branch },
        };
        const regs = try compare.registers(0);
        try t.expectEqual(0, regs.reads.window.len);
        try t.expectEqual(0, regs.writes.len);
        try t.expectEqualDeep([2]?usize{ to, 8 }, compare.successors(7));
        try t.expectEqual(4, compare.cost(7, to).?.exact);
        try t.expectEqual(I.Op.less, compare.event(2).?.op);
        try t.expectEqualDeep(I{ .op = .jump_if_false, .mode = .tagged, .a = to }, compare.event(3).?);
        try t.expect(compare.event(4) == null);
    }
    const test_op: I = .{ .op = .equal, .mode = .tagged, .dst = 8, .b = 1, .address = .{ .bind = .branch } };
    try t.expectEqualDeep([2]?usize{ 8, 8 }, test_op.successors(7));
    try t.expectEqual(3, test_op.cost(7, 8).?.minimum);
    try t.expectEqual(0, (try test_op.registers(2)).writes.len);
    try t.expectError(error.InvalidRegister, test_op.registers(1));
}

test "every address byte is admitted only for its own opcode and representation" {
    try t.expectEqual(1, @sizeOf(I.Address));
    try t.expectEqual(0, @as(u8, @bitCast(I.Address{})));
    for (std.enums.values(I.Op)) |op| {
        const binary = switch (op) {
            .add,
            .subtract,
            .multiply,
            .divide,
            .power,
            .remainder,
            .equal,
            .not_equal,
            .less,
            .less_equal,
            .greater,
            .greater_equal,
            => true,
            else => false,
        };
        const leaf = op == .constant or op == .load_local or op == .load_global;
        const comparison = switch (op) {
            .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => true,
            else => false,
        };
        for (std.enums.values(I.Mode)) |mode| {
            const scalar = switch (mode) {
                .unallocated, .dead, .tagged, .to_number, .to_length, .to_angle => false,
                else => true,
            };
            for (0..256) |bits| {
                const ins: I = .{ .op = op, .mode = mode, .address = @bitCast(@as(u8, @intCast(bits))) };
                const expected = bits == 0 or (bits == 128 and op == .call and mode == .tagged) or
                    (bits < 80 and ((binary and scalar) or (leaf and mode == .tagged and bits % 16 == 0))) or
                    (bits >= 80 and bits < 96 and comparison and (scalar or (mode == .tagged and bits == 80)));
                try t.expectEqual(expected, ins.validAddress());
                if (!expected) {
                    try t.expect(ins.event(0) == null);
                    if (mode.accepts(op)) try t.expectError(error.InvalidMode, ins.registers(10));
                }
            }
        }
    }
}

test "direct sources preserve their own reads, operation types and independent binding event" {
    const load = [_]?I.Op{ null, .load_local, .load_global, .constant };
    const bindings = [_]?I.Mode{ null, .tagged, .to_number, .to_length, .to_angle };
    for (std.enums.values(I.Source), load) |left, left_op| {
        for (std.enums.values(I.Source), load) |right, right_op| {
            for (bindings, 0..) |binding, bits| {
                const i: I = .{
                    .op = .multiply,
                    .mode = .int_number,
                    .address = .{ .left = left, .right = right, .bind = @fromBackingInt(@intCast(bits)) },
                    .a = 70001,
                    .b = 70002,
                    .dst = 70003,
                };
                var offset: u32 = 0;
                for ([_]?I.Op{ left_op, right_op }, [_]u32{ i.a, i.b }) |op, index| {
                    const expected = op orelse continue;
                    const read = i.event(offset).?;
                    try t.expectEqual(expected, read.op);
                    try t.expectEqual(I.Mode.tagged, read.mode);
                    try t.expectEqual(index, read.a);
                    try t.expectEqualDeep(I.Arity{ .consumed = 0, .produced = 1 }, read.arity().?);
                    offset += 1;
                }
                try t.expectEqual(offset, i.address.operationOffset());
                const operation = i.event(offset).?;
                try t.expectEqual(i.op, operation.op);
                try t.expectEqualDeep([2]I.Scalar{ .int, .number }, operation.mode.inputs().?);
                try t.expectEqualDeep(I.Arity{ .consumed = 2, .produced = 1 }, operation.arity().?);
                try t.expect(!operation.address.direct());
                offset += 1;
                if (binding) |expected| {
                    const write = i.event(offset).?;
                    try t.expectEqual(I.Op.store_local, write.op);
                    try t.expectEqual(i.dst, write.a);
                    try t.expectEqual(expected, write.mode);
                    try t.expectEqualDeep(I.Arity{ .consumed = 1, .produced = 0 }, write.arity().?);
                    offset += 1;
                }
                try t.expect(i.event(offset) == null);
                try t.expect(i.event(std.math.maxInt(u32)) == null);
                try t.expectEqual(offset, i.address.steps());
                try t.expectEqual(offset, i.cost(0, null).?.exact);
                const regs = try i.registers(70004);
                try t.expectEqualDeep(I.Window{ .base = 70003, .len = 1 }, regs.writes);
                try t.expectError(error.InvalidRegister, i.registers(70003));
                const reads_a = left == .register or left == .local;
                const reads_b = right == .register or right == .local;
                if (reads_a and reads_b) {
                    try t.expectEqualDeep([2]u32{ i.a, i.b }, regs.reads.pair);
                } else if (reads_a or reads_b) {
                    try t.expectEqualDeep(I.Window{ .base = if (reads_a) i.a else i.b, .len = 1 }, regs.reads.window);
                } else try t.expectEqual(0, regs.reads.window.len);
            }
        }
    }
}

test "wide external operands never become frame indices and a local self-binding still writes" {
    const max = std.math.maxInt(u32);
    var ins: I = .{ .op = .add, .mode = .int, .a = max, .b = max, .address = .{ .left = .global, .right = .constant } };
    try t.expectEqual(0, (try ins.registers(1)).reads.window.len);
    ins.address.left = .local;
    try t.expectError(error.InvalidRegister, ins.registers(max));
    ins.address.left = .constant;
    ins.address.right = .register;
    try t.expectError(error.InvalidRegister, ins.registers(max));
    const assign: I = .{ .op = .load_local, .mode = .tagged, .a = 1, .dst = 1, .address = .{ .bind = .to_number } };
    try t.expect(!assign.checksLocal());
    const regs = try assign.registers(2);
    try t.expectEqualDeep(I.Window{ .base = 1, .len = 1 }, regs.reads.window);
    try t.expectEqualDeep(regs.reads.window, regs.writes);
    try t.expectEqual(I.Mode.to_number, assign.event(1).?.mode);
}

test "direct comparison and binding retain extra charges and cannot double-commit a stale follower" {
    const jump: I = .{ .op = .jump_if_false, .mode = .tagged };
    var store: I = .{ .op = .store_local, .mode = .tagged };
    var eq: I = .{ .op = .equal, .mode = .int, .address = .{ .left = .local, .right = .constant } };
    try t.expectEqual(I.Follow.none, eq.follower(jump));
    try t.expectEqual(I.Follow.bind, eq.follower(store));
    try t.expectEqual(4, eq.cost(4, 5).?.exact);
    store.address.transfer = true;
    try t.expectEqual(I.Follow.none, eq.follower(store));
    store.address = .{};
    eq.address.bind = .tagged;
    try t.expectEqual(I.Follow.none, eq.follower(store));
    try t.expectEqual(I.Follow.none, eq.follower(jump));
    try t.expectEqual(5, eq.cost(4, 5).?.exact);
    const back: I = .{ .op = .iterate_advance, .mode = .tagged, .a = 2 };
    try t.expectEqual(12, back.cost(8, 2).?.exact);
    try t.expectEqual(5, back.cost(8, 9).?.exact);
    try t.expect(back.cost(8, null) == null);
    try t.expectEqualDeep([2]u32{ 5, 12 }, back.cost(1, 2).?.either);
    try t.expect(back.cost(8, 3) == null);
    try t.expectEqual(8, (I{ .op = .iterate_test, .mode = .tagged }).cost(1, 2).?.exact);
    for ([_]I.Op{ .slice, .equal, .not_equal }) |op| {
        const cost = (I{ .op = op, .mode = .tagged }).cost(0, 1).?;
        try t.expectEqual(op == .slice, cost.accepts(1));
        try t.expect(cost.accepts(2));
    }
}
