//! The contract covers every logical slot, including variable windows.
const std = @import("std");
const t = std.testing;
const bc = @import("../bytecode.zig");
const I = bc.Instruction;
const Contract = @import("../TypeContract.zig");
const builtin = @import("../builtin.zig");

test "type contracts cover every input and output without widening physical instructions" {
    try t.expectEqual(16, @sizeOf(I));
    for (std.enums.values(bc.Op)) |op| {
        const contract = op.contract();
        const ins: I = .{ .op = op, .a = 1, .b = 3, .mode = .tagged };
        const arity = ins.arity().?;
        try t.expectEqual(arity.consumed == 0, contract.inputs == .none);
        try t.expectEqual(arity.produced == 0, contract.outputs == .none);
        for (0..arity.consumed) |i| try t.expect(contract.input(ins, i) != null);
        for (0..arity.produced) |i| try t.expect(contract.output(ins, i) != null);
        try t.expect(contract.input(ins, arity.consumed) == null);
        try t.expect(contract.output(ins, arity.produced) == null);
    }
}

fn checkInputs(ins: I, expected: []const Contract.Operand) !void {
    const contract = ins.op.contract();
    try t.expectEqual(expected.len, ins.arity().?.consumed);
    for (expected, 0..) |rule, i| try t.expectEqualDeep(rule, contract.input(ins, i).?);
    try t.expect(contract.input(ins, expected.len) == null);
}

test "type contracts distinguish static boolean and vector slots from tagged and scalar operators" {
    for ([_]bc.Op{ .logical_not, .jump_if_false }) |op| try checkInputs(.{ .op = op }, &.{.{ .kind = .boolean }});
    try t.expect(bc.Op.logical_not.contract().fixedResult().is(.boolean));
    try t.expect(bc.Op.jump_if_false.contract().outputs == .none);
    const middle: Contract.Operand = .{ .kind = .scalar };
    try checkInputs(.{ .op = .make_vec2 }, &.{ middle, middle });
    try checkInputs(.{ .op = .make_vec3 }, &.{ middle, middle, middle });
    try t.expect(bc.Op.make_vec2.contract().fixedResult().is(.vec2));
    try t.expect(bc.Op.make_vec3.contract().fixedResult().is(.vec3));
    try checkInputs(.{ .op = .add, .mode = .tagged }, &.{ .arithmetic, .arithmetic });
    try checkInputs(.{ .op = .negate, .mode = .quantity }, &.{.{ .representation = .quantity }});
    try checkInputs(.{ .op = .greater, .mode = .tagged }, &.{ .ordered, .ordered });
    try checkInputs(.{ .op = .not_equal, .mode = .tagged }, &.{ .{ .kind = .any }, .{ .kind = .any } });
    for ([_]bc.Op{ .add, .divide, .equal, .less_equal }) |op| {
        for (std.enums.values(I.Scalar)) |left| for (std.enums.values(I.Scalar)) |right| {
            const i: I = .{ .op = op, .mode = .binary(left, right), .address = .{ .left = .global, .right = .local, .bind = .tagged } };
            try checkInputs(i.event(2).?, &.{ .{ .representation = left }, .{ .representation = right } });
            if (op == .equal or op == .less_equal)
                try t.expect(op.contract().fixedResult().is(.boolean))
            else
                try t.expect(op.contract().outputs == .arithmetic);
        };
    }
}

test "type contracts distinguish list elements, dictionary keys, fields, slice bounds and iteration triples" {
    const any: Contract.Operand = .{ .kind = .any };
    const str: Contract.Operand = .{ .kind = .string };
    const list: Contract.Operand = .{ .kind = .list };
    const int: Contract.Operand = .{ .kind = .int };
    const scalar: Contract.Operand = .{ .kind = .scalar };
    try checkInputs(.{ .op = .make_list, .a = 2 }, &.{ any, any });
    try checkInputs(.{ .op = .make_dict, .a = 2 }, &.{ str, any, str, any });
    try checkInputs(.{ .op = .list_append_items, .a = 2 }, &.{ list, any, any });
    for ([_]bc.Op{ .list_append, .list_collect }) |op| try checkInputs(.{ .op = op }, &.{ list, any });
    try checkInputs(.{ .op = .index }, &.{ .collection, .key });
    try checkInputs(.{ .op = .set_index }, &.{ .collection, .key, any });
    try t.expect(Contract.keyType(.list).?.is(.int));
    try t.expect(Contract.keyType(.dict).?.is(.string));
    try t.expect(Contract.keyType(.string) == null);
    try checkInputs(.{ .op = .field }, &.{.receiver});
    try checkInputs(.{ .op = .set_field }, &.{ .record, .field_value });
    try checkInputs(.{ .op = .slice, .a = 0 }, &.{ list, int, int, int });
    try checkInputs(.{ .op = .slice, .a = 1 }, &.{ list, int, .{ .kind = .unit }, int });
    try t.expect(bc.Op.slice.contract().input(.{ .op = .slice, .a = 2 }, 2) == null);
    const range: I = .{ .op = .iterate_init };
    const sequence: I = .{ .op = .iterate_init, .a = 1 };
    try checkInputs(range, &.{ scalar, scalar, scalar });
    try checkInputs(sequence, &.{list});
    for ([_]bc.types.Builtin{ .int, .list, .int }, 0..) |kind, i| {
        try t.expectEqual(kind, sequence.op.contract().output(sequence, i).?.fixed);
        try t.expectEqual(.scalar, range.op.contract().output(range, i).?.fixed);
    }
    try checkInputs(.{ .op = .iterate_test }, &.{ .iterator_slot, .iterator_slot, .iterator_slot });
    try t.expect(bc.Op.iterate_test.contract().outputs == .item_or_unit);
    try t.expect(bc.Op.iterate_advance.contract().outputs == .item_or_unit);
}

test "type contracts resolve declarations, direct calls, rest arguments and nominal fields from linked descriptors" {
    const f: bc.Function = .{
        .name = "collect",
        .code = &.{},
        .parameters = &.{ .string, .list },
        .local_types = &.{ .string, .list, .length },
        .result = .vec3,
        .variadic = .angle,
    };
    var program = try @import("machine/testing.zig").registerProgram(&.{f}, &.{}, &.{"g"}, &.{.number});
    defer program.deinit();
    const span: bc.Span = .{ .start = 0, .end = 0 };
    program.records = &.{.{ .name = "R", .fields = &.{ .{ .name = "name", .kind = .string, .span = span }, .{ .name = "v", .kind = .vec2, .span = span } } }};
    const direct: I = .{ .op = .call, .b = 3 };
    const native: I = .{ .op = .call_builtin, .a = @backingInt(builtin.Id.sin), .b = 1 };
    const record: I = .{ .op = .make_record, .b = 2 };
    const local: I = .{ .op = .store_local, .a = 2, .mode = .to_length };
    const global: I = .{ .op = .store_global, .mode = .to_number };
    const inputs = [_]struct { ins: I, expected: []const bc.types.Builtin }{
        .{ .ins = direct, .expected = &.{ .string, .angle, .angle } },
        .{ .ins = native, .expected = &.{.angle} },
        .{ .ins = record, .expected = &.{ .string, .vec2 } },
        .{ .ins = local, .expected = &.{.length} },
        .{ .ins = global, .expected = &.{.number} },
        .{ .ins = .{ .op = .return_value }, .expected = &.{.vec3} },
    };
    for (inputs) |case| {
        const i = case.ins;
        for (case.expected, 0..) |expected, slot| {
            const rule = i.op.contract().input(i, slot).?.declared;
            try t.expect(rule.resolve(&program, &f, i, slot).?.is(expected));
        }
    }
    const results = [_]struct { ins: I, expected: bc.Type }{
        .{ .ins = direct, .expected = .vec3 },
        .{ .ins = native, .expected = .number },
        .{ .ins = record, .expected = .record(0) },
        .{ .ins = .{ .op = .load_local, .a = 2 }, .expected = .length },
        .{ .ins = .{ .op = .load_global }, .expected = .number },
    };
    for (results) |case| {
        var i = case.ins;
        const rule = i.op.contract().output(i, 0).?.declared;
        try t.expect(rule.resolve(&program, &f, i, 0).?.eql(case.expected));
        i.a = std.math.maxInt(u32);
        try t.expect(rule.resolve(&program, &f, i, 0) == null);
    }
    try checkInputs(.{ .op = .call_value, .b = 2 }, &.{ .{ .kind = .function }, .indirect_argument, .indirect_argument });
    try t.expect(bc.Op.call_value.contract().outputs == .indirect_result);
    try t.expect(bc.Op.bind_function.contract().fixedResult().is(.function));
    try t.expect(bc.Op.bind_arguments.contract().outputs == .permutation);
    try t.expect(bc.Op.duplicate.contract().outputs == .copy);
}

test "type contracts keep Typst data, module names and shows separate" {
    const str: Contract.Operand = .{ .kind = .string };
    const module: Contract.Operand = .{ .kind = .typst_module };
    const two: u32 = @bitCast(bc.TypstCaptures{ .pairs = 2, .whole = true });
    try checkInputs(.{ .op = .typst, .b = two }, &.{ str, .capture, str, .capture });
    try checkInputs(.{ .op = .typst_module, .b = two }, &.{ str, str, .binding, str, .binding });
    try checkInputs(.{ .op = .typst_metrics, .b = two }, &.{ str, module, str, module });
    try t.expect(bc.Op.typst.contract().fixedResult().is(.text));
    try t.expect(bc.Op.typst_module.contract().fixedResult().is(.typst_module));
    try t.expect(bc.Op.typst_metrics.contract().fixedResult().is(.font_metrics));
}
