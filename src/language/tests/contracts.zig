//! The contract covers every logical slot, including variable windows.
const std = @import("std");
const t = std.testing;
const bc = @import("../bytecode.zig");
const I = bc.Instruction;
const Contract = @import("../TypeContract.zig");
const builtin = @import("../builtin.zig");
const Machine = @import("../Machine.zig");
const testing = @import("machine/testing.zig");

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
    var program = try testing.registerProgram(&.{f}, &.{}, &.{"g"}, &.{.number});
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
            try t.expect(!rule.allowsOmitted(i, slot));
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

test "type contracts distinguish omitted native arguments from unit through named binding" {
    const Probe = struct {
        seen: bool = false,

        fn call(context: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, args: []const bc.Value, _: ?*Machine) !bc.Value {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try t.expectEqual(.smooth, id);
            try t.expectEqual(3, args.len);
            try t.expect(args[1] == .omitted);
            const named = builtin.arguments(.smooth, args);
            try t.expectEqual(2, named.points.list.len());
            try t.expect(named.closed == null);
            try t.expectEqual(1.2, named.tension.?.number);
            self.seen = true;
            return .{ .handle = .{ .kind = .path, .index = 0 } };
        }
    };
    const input =
        \\import geometry.smooth
        \\points := [(0,0),(1,1)]
        \\curve := smooth(points, tension: 1.2)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?@import("../source.zig").Diagnostic = null;
        var program = try @import("../compiler.zig").compile(t.allocator, input, "smooth.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        const call = for (program.functions[program.entry].code) |ins| {
            if (ins.op == .call_builtin and ins.a == @backingInt(builtin.Id.smooth)) break ins;
        } else return error.MissingBuiltinCall;
        const contract = call.op.contract();
        try t.expectEqual(3, call.b);
        for ([_]bc.types.Builtin{ .list, .boolean, .number }, 0..) |kind, slot| {
            const rule = contract.input(call, slot).?.declared;
            try t.expect(rule.resolve(&program, null, call, slot).?.is(kind));
            try t.expectEqual(slot != 0, rule.allowsOmitted(call, slot));
        }
        const rule = contract.inputs.declared;
        var short = call;
        short.b = 1;
        var long = call;
        long.b = 4;
        var unknown = call;
        unknown.a = std.math.maxInt(u32);
        for ([_]I{ short, long, unknown }, [_]usize{ 1, 3, 1 }) |bad, slot| {
            try t.expect(rule.resolve(&program, null, bad, slot) == null);
            try t.expect(!rule.allowsOmitted(bad, slot));
        }
        var probe: Probe = .{};
        var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .callBuiltin = Probe.call } }, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expect(probe.seen);
    }
}

test "type contracts match binding for every native signature including variadic tails" {
    const Parameters = @import("../arguments.zig").Parameters;
    var program = try testing.registerProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    for (builtin.signatures) |signature| {
        const params = Parameters.native(signature);
        const count = if (signature.variadic != null) @max(signature.minimum, signature.args.len) + 1 else signature.args.len;
        const call: I = .{ .op = .call_builtin, .a = @backingInt(signature.id), .b = @intCast(count) };
        const rule = call.op.contract().inputs.declared;
        for (0..count) |slot| {
            const expected = if (slot < signature.args.len) signature.args[slot] else signature.variadic.?;
            try t.expect(params.kind(slot).eql(expected));
            try t.expect(rule.resolve(&program, null, call, slot).?.eql(expected));
            try t.expectEqual(slot >= signature.minimum, params.missing(slot) == .omitted);
            try t.expectEqual(slot >= signature.minimum, rule.allowsOmitted(call, slot));
        }
        try t.expect(rule.resolve(&program, null, call, count) == null);
        try t.expect(!rule.allowsOmitted(call, count));
        if (signature.variadic == null) try t.expect(params.missing(count) == .required);
    }
}

test "type contracts keep variadic native minima and reject required omissions or explicit unit" {
    const invoke = @import("../machine/builtin_calls.zig").callBuiltin;
    var program = try testing.registerProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    const path: I = .{ .op = .call_builtin, .a = @backingInt(builtin.Id.path), .b = 2 };
    const rule = path.op.contract().inputs.declared;
    try t.expect(!rule.allowsOmitted(path, 0));
    try t.expect(rule.allowsOmitted(path, 1));
    try t.expect(rule.resolve(&program, null, path, 1).?.is(.any));
    const points = bc.types.listView(&.{});
    for ([_]struct { id: builtin.Id = .smooth, args: []const bc.Value, message: []const u8 }{
        .{ .args = &.{.omitted}, .message = "expected list" },
        .{ .args = &.{ points, .unit }, .message = "expected bool" },
        .{ .args = &.{ points, .omitted, .unit }, .message = "expected number" },
        .{ .args = &.{ points, .omitted, .omitted, .omitted }, .message = "invalid argument count" },
        .{ .id = .path, .args = &.{.omitted}, .message = "omitted argument marker" },
    }) |case| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, invoke(&vm, case.id, case.args));
        try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), case.message));
    }
}

test "type contracts and register validation reject invalid modes at the first paid operation" {
    for ([_]bc.Op{ .iterate_init, .slice }) |op| {
        for ([_]u32{ 2, 256, std.math.maxInt(u32) }) |a| {
            const ins: I = .{ .op = op, .mode = .tagged, .a = a };
            const entry: bc.Function = .{
                .name = "script",
                .parameters = &.{},
                .result = .unit,
                .local_types = &.{},
                .frame_len = 4,
                .code = &.{ .{ .op = .constant, .mode = .tagged }, ins },
                .first_steps = &.{ 0, 1 },
                .locations = .{ .wide = &.{ .{ .span = .{ .start = 5, .end = 6 } }, .{ .span = .{ .start = 9, .end = 10 } } } },
            };
            var program = try testing.registerProgram(&.{entry}, &.{.unit}, &.{}, &.{});
            defer program.deinit();
            try t.expect(ins.arity() == null);
            try t.expect(op.contract().input(ins, 0) == null);
            try t.expect(op.contract().output(ins, 0) == null);
            try t.expectError(error.InvalidMode, entry.validateOperands(&program, 1));
            for (0..3) |limit| {
                var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
                defer vm.deinit();
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                try t.expectEqual(limit, vm.steps);
                try t.expectEqual(@as(usize, if (limit == 0) 5 else 9), vm.failure.?.diagnostic.span.start);
                if (limit < 2)
                    try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"))
                else
                    try t.expectEqualStrings(if (op == .slice) "invalid bytecode slice endpoint mode" else "invalid bytecode iteration mode", vm.failure.?.text());
            }
        }
    }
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
