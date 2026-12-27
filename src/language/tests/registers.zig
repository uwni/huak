//! Register allocation at the bytecode boundary, including hand-built input.
const std = @import("std");
const t = std.testing;
const bc = @import("../bytecode.zig");
const I = bc.Instruction;
const assemble = @import("machine/testing.zig").assemble;

fn function(code: []const I, locals: []const bc.Type) bc.Function {
    return .{ .name = "fixture", .code = code, .parameters = &.{}, .result = .unit, .local_types = locals };
}

fn assign(code: []const I, locals: []const bc.Type) !bc.Function {
    var f = function(code, locals);
    const layout = try assemble(&f, null, t.allocator, t.allocator);
    defer layout.deinit(t.allocator);
    errdefer t.allocator.free(f.code);
    for (f.code, code) |ins, original| {
        try t.expectEqual(original.op, ins.op);
        if (ins.mode == .dead) {
            try t.expectError(error.DeadInstruction, ins.registers(f.frame_len));
        } else {
            try t.expectEqual(.tagged, ins.mode);
            _ = try ins.registers(f.frame_len);
        }
    }
    return f;
}

test "register allocation reuses the consumed suffix and coalesces local checks" {
    const f = try assign(&.{
        .{ .op = .load_local, .a = 1 }, .{ .op = .load_local },        .{ .op = .subtract },
        .{ .op = .load_local },         .{ .op = .constant, .a = 17 }, .{ .op = .multiply },
        .{ .op = .add },                .{ .op = .store_local },       .{ .op = .load_local },
        .{ .op = .return_value },
    }, &.{ .int, .int });
    defer t.allocator.free(f.code);
    try t.expectEqual(4, f.frame_len);
    const code = f.code;
    try t.expectEqual(0, (try code[0].registers(f.frame_len)).writes.len);
    try t.expectEqualDeep([2]u32{ 1, 0 }, (try code[2].registers(f.frame_len)).reads.pair);
    try t.expectEqual(2, code[2].dst);
    try t.expectEqual(17, code[4].a);
    try t.expectEqual(3, code[4].dst);
    try t.expectEqualDeep([2]u32{ 0, 3 }, (try code[5].registers(f.frame_len)).reads.pair);
    try t.expectEqual(3, code[5].dst);
    try t.expectEqualDeep([2]u32{ 2, 3 }, (try code[6].registers(f.frame_len)).reads.pair);
    try t.expectEqual(2, code[6].dst);
    try t.expectEqual(2, code[7].b);
    try t.expectEqual(0, code[9].b);
}

test "register allocation bounds direct call cleanup by the supplied arguments" {
    // All four sites share three temporaries. Only the last two can
    // afford to surrender the complete suffix on every return.
    const f = try assign(&.{
        .{ .op = .constant }, .{ .op = .call, .b = 1 },
        .{ .op = .call },     .{ .op = .call, .b = 1 },
        .{ .op = .call },     .{ .op = .halt },
    }, &.{});
    defer t.allocator.free(f.code);
    try t.expectEqual(3, f.frame_len);
    for (f.code[1..5], [_]bool{ false, false, true, true }) |call, expected| {
        try t.expectEqual(expected, call.address.transfer);
        try t.expect((try call.registers(f.frame_len)).discard.len <= call.b);
    }
}

test "register allocation keeps both local and temporary indices wider than u16" {
    const high = 1 << 16;
    const locals = try t.allocator.alloc(bc.Type, high + 1);
    defer t.allocator.free(locals);
    @memset(locals, .int);
    const f = try assign(&.{
        .{ .op = .load_local, .a = high }, .{ .op = .constant }, .{ .op = .add }, .{ .op = .return_value },
    }, locals);
    defer t.allocator.free(f.code);
    try t.expectEqual(high + 2, f.frame_len);
    try t.expectEqualDeep([2]u32{ high, high + 1 }, (try f.code[2].registers(f.frame_len)).reads.pair);
    try t.expectEqual(high + 1, f.code[2].dst);
    try t.expectEqual(high + 1, f.code[3].b);
}

test "register allocation preserves a snapshot across writes, calls and incoming edges" {
    const f = try assign(&.{
        .{ .op = .load_local },            .{ .op = .constant }, .{ .op = .store_local },
        .{ .op = .call, .a = 7 },          .{ .op = .add },      .{ .op = .load_global },
        .{ .op = .jump_if_false, .a = 9 }, .{ .op = .constant }, .{ .op = .jump, .a = 10 },
        .{ .op = .load_local },            .{ .op = .subtract }, .{ .op = .return_value },
    }, &.{.int});
    defer t.allocator.free(f.code);
    const code = f.code;
    try t.expectEqual(3, f.frame_len);
    try t.expectEqual(1, code[0].dst);
    try t.expectEqual(2, code[2].b);
    try t.expectEqual(2, code[3].dst);
    try t.expectEqual(7, code[3].a);
    for ([_]usize{ 4, 10 }) |pc| try t.expectEqualDeep([2]u32{ 1, 2 }, (try code[pc].registers(f.frame_len)).reads.pair);
    try t.expectEqual(2, code[6].b);
    try t.expectEqual(9, code[6].a);
    try t.expectEqual(2, code[7].dst);
    try t.expectEqual(2, code[9].dst);
}

test "nested numeric right operands forward outer locals without dropping checks or leaking links" {
    var program = try @import("machine/testing.zig").registerProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    const input = [_]I{
        .{ .op = .load_local, .a = 0, .b = 11 },
        .{ .op = .load_local, .a = 1, .b = 12 },
        .{ .op = .load_local, .a = 2, .b = 13 },
        .{ .op = .load_local, .a = 3, .b = 14 },
        .{ .op = .multiply },
        .{ .op = .negate },
        .{ .op = .subtract },
        .{ .op = .add },
        .{ .op = .return_value },
    };
    for ([_]bc.Type{ .int, .any }) |kind| {
        var f = function(&input, &.{ .int, .int, .int, kind });
        const layout = try assemble(&f, &program, t.allocator, t.allocator);
        defer layout.deinit(t.allocator);
        defer t.allocator.free(f.code);
        const typed = kind.is(.int);
        for (f.code[0..4], 0..) |read, pc| {
            try t.expectEqual(typed or pc >= 2, read.checksLocal());
            try t.expectEqual(input[pc].b, read.b);
        }
        try t.expectEqual(if (typed) @as(u32, 1) else 5, f.code[6].a);
        try t.expectEqual(if (typed) @as(u32, 4) else 6, f.code[6].b);
        try t.expectEqual(if (typed) @as(u32, 0) else 4, f.code[7].a);
        try t.expectEqual(if (typed) @as(u32, 4) else 5, f.code[7].b);
        try t.expectEqual(if (typed) @as(u32, 5) else 7, f.frame_len);
    }
}

test "a nested RHS with intervening writes, host effects or argument windows keeps snapshots" {
    const load: I = .{ .op = .load_local };
    const value: I = .{ .op = .constant };
    const add: I = .{ .op = .add };
    const stop: I = .{ .op = .return_value };
    for ([_][]const I{
        &.{ load, value, .{ .op = .store_local }, value, add, stop },
        &.{ load, value, .{ .op = .store_global }, value, add, stop },
        &.{ load, value, .{ .op = .call, .b = 1 }, add, stop },
        &.{ load, value, .{ .op = .field }, add, stop },
        &.{ load, load, .{ .op = .make_list, .a = 1 }, add, stop },
        &.{ load, load, .{ .op = .duplicate }, add, add, stop },
        &.{ load, value, .{ .op = .jump_if_false, .a = 5 }, value, .{ .op = .jump, .a = 6 }, load, add, stop },
    }) |input| {
        const f = try assign(input, &.{.int});
        defer t.allocator.free(f.code);
        try t.expectEqual(1, f.code[0].dst);
        try t.expectEqual(1, f.code[input.len - 2].a);
        try t.expectEqual(2, f.code[input.len - 2].b);
    }
}

test "register allocation checks loop joins and ignores dead instruction sizes" {
    const f = try assign(&.{
        .{ .op = .constant },     .{ .op = .duplicate },                                 .{ .op = .jump_if_false, .a = 6 },
        .{ .op = .jump, .a = 1 }, .{ .op = .bind_arguments, .b = std.math.maxInt(u32) }, .{ .op = .make_dict, .a = std.math.maxInt(u32) },
        .{ .op = .return_value },
    }, &.{});
    defer t.allocator.free(f.code);
    try t.expectEqual(2, f.frame_len);
    try t.expectEqual(1, f.code[2].b);
    try t.expectEqual(1, f.code[3].a);
    try t.expectEqual(.dead, f.code[4].mode);
    try t.expectEqual(.dead, f.code[5].mode);
    try t.expectEqual(0, f.code[6].b);
}

test "register proof visits converging and duplicate edges once with private scratch" {
    const original = [_]I{
        .{ .op = .constant, .dst = 17 },
        .{ .op = .jump_if_false, .a = 4, .dst = 19 },
        .{ .op = .constant },
        .{ .op = .jump, .a = 5 },
        .{ .op = .constant },
        .{ .op = .jump_if_false, .a = 6 },
        .{ .op = .halt },
        .{ .op = .jump, .a = 0 },
    };
    var f = function(&original, &.{});
    var backing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 1 });
    const layout = try assemble(&f, null, t.allocator, backing.allocator());
    defer layout.deinit(backing.allocator());
    defer t.allocator.free(f.code);
    try t.expectEqual(1, backing.alloc_index);
    try t.expectEqualSlices(?u32, &.{ 0, 1, 0, 1, 0, 1, 0, null }, layout.heights());
    try t.expectEqualSlices(bool, &.{ true, false, true, false, true, true, true, true }, layout.starts());
    try t.expectEqual(17, original[0].dst);
    try t.expectEqual(19, original[1].dst);
    for (f.code) |ins| try t.expectEqual(0, ins.dst);
}

test "register allocation preserves all immediates and protects a live prefix for every opcode" {
    for (std.enums.values(I.Op)) |op| {
        const original: I = .{
            .op = op,
            .a = if (op == .load_local or op == .store_local) 0 else 1,
            .b = if (op.info().effect == .typst) @bitCast(I.TypstCaptures{ .pairs = 2, .whole = true }) else if (op.info().effect == .iteration) 0 else 3,
        };
        const n = original.arity().?;
        // Three local slots plus an unrelated outer expression in r3. Every
        // argument is produced in a consecutive slot.
        var code: [8]I = @splat(.{ .op = .constant });
        const ip = n.consumed + 1;
        code[ip] = original;
        code[ip + 1] = .{ .op = .halt };
        if (op.info().flow.hasTarget()) code[ip].a = ip + 1;
        const f = try assign(code[0 .. ip + 2], &.{ .any, .any, .any });
        defer t.allocator.free(f.code);
        try t.expectEqual(4 + @max(n.consumed, n.produced), f.frame_len);
        const ins = f.code[ip];
        const regs = try ins.registers(f.frame_len);
        try t.expectEqual(op == .call, ins.address.transfer);
        try t.expectEqual(if (op == .call) n.consumed - 1 else 0, regs.discard.len);
        try t.expectEqualDeep(n, ins.arity().?);
        if (op.info().inputs != .ab) try t.expectEqual(code[ip].a, ins.a);
        if (op.info().inputs == .dst) try t.expectEqual(code[ip].b, ins.b);
        if (n.produced != 0) try t.expectEqualDeep(I.Window{ .base = 4, .len = n.produced }, regs.writes);
        if (n.consumed != 0) switch (regs.reads) {
            .pair => |p| try t.expectEqualDeep([2]u32{ 4, 5 }, p),
            .window => |w| try t.expectEqualDeep(I.Window{ .base = 4, .len = n.consumed }, w),
        };
    }
}

test "register allocation fences named calls, callable values and single-item windows from locals" {
    const f = try assign(&.{
        .{ .op = .load_local },   .{ .op = .load_local },                      .{ .op = .make_list, .a = 1 },
        .{ .op = .load_local },   .{ .op = .bind_arguments, .a = 12, .b = 2 }, .{ .op = .call_value, .b = 2 },
        .{ .op = .return_value },
    }, &.{.any});
    defer t.allocator.free(f.code);
    const code = f.code;
    try t.expectEqual(4, f.frame_len);
    try t.expectEqual(1, code[0].dst);
    try t.expectEqual(2, code[1].dst);
    try t.expectEqual(2, code[2].b);
    try t.expectEqual(3, code[3].dst);
    try t.expectEqual(12, code[4].a);
    try t.expectEqualDeep(I.Window{ .base = 2, .len = 2 }, (try code[4].registers(f.frame_len)).writes);
    try t.expectEqualDeep(I.Window{ .base = 1, .len = 3 }, (try code[5].registers(f.frame_len)).reads.window);
    try t.expectEqual(1, code[6].b);
}

test "register allocation rejects malformed expression flow before reserving argument windows" {
    const max = std.math.maxInt(u32);
    for ([_][]const I{
        &.{},
        &.{.{ .op = .constant }},
        &.{.{ .op = .jump, .a = 1 }},
        &.{ .{ .op = .constant }, .{ .op = .jump, .a = 0 } },
        &.{ .{ .op = .constant }, .{ .op = .jump_if_false, .a = 3 }, .{ .op = .constant }, .{ .op = .halt } },
        &.{ .{ .op = .constant }, .{ .op = .add }, .{ .op = .halt } },
        &.{ .{ .op = .bind_arguments, .b = max }, .{ .op = .halt } },
        &.{ .{ .op = .call, .address = .{ .transfer = true } }, .{ .op = .halt } },
        &.{ .{ .op = .constant, .address = .{ .bind = .tagged } }, .{ .op = .halt } },
        &.{ .{ .op = .halt }, .{ .op = .add, .address = .{ .right = .local } } },
        &.{ .{ .op = .call_value, .b = max }, .{ .op = .halt } },
        &.{ .{ .op = .typst_module, .b = max }, .{ .op = .halt } },
        &.{ .{ .op = .load_local }, .{ .op = .halt } },
        &.{.{ .op = .halt, .mode = .tagged }},
    }) |code| {
        var f = function(code, &.{});
        try t.expectError(error.InvalidBytecode, assemble(&f, null, t.allocator, t.allocator));
        try t.expect(f.code.ptr == code.ptr);
        try t.expectEqual(0, f.frame_len);
    }
}

test "register allocation rejects preassigned logical locations" {
    var f = function(&.{.{ .op = .halt }}, &.{});
    f.first_steps = &.{0};
    try t.expectError(error.InvalidBytecode, assemble(&f, null, t.allocator, t.allocator));
}

fn allocationFailure(allocator: std.mem.Allocator) !void {
    const code = [_]I{ .{ .op = .constant }, .{ .op = .jump_if_false, .a = 3 }, .{ .op = .halt }, .{ .op = .halt } };
    var f = function(&code, &.{});
    const layout = assemble(&f, null, allocator, allocator) catch |err| {
        try t.expect(f.code.ptr == &code);
        try t.expectEqual(0, f.frame_len);
        return err;
    };
    defer layout.deinit(allocator);
    defer allocator.free(f.code);
    try t.expectEqual(1, f.frame_len);
    try t.expectEqual(.unallocated, code[0].mode);
}

test "register allocation leaves input intact at every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, allocationFailure, .{});
}

fn deepSpecialization(allocator: std.mem.Allocator) !void {
    var code: [82]I = @splat(.{ .op = .constant });
    code[80] = .{ .op = .add };
    code[81] = .{ .op = .halt };
    var f = function(&code, &.{});
    var program = try @import("machine/testing.zig").registerProgram(&.{}, &.{.{ .int = 1 }}, &.{}, &.{});
    defer program.deinit();
    const layout = assemble(&f, &program, allocator, allocator) catch |err| {
        try t.expect(f.code.ptr == &code);
        return err;
    };
    defer layout.deinit(allocator);
    defer allocator.free(f.code);
    try t.expectEqual(.int, f.code[80].mode);
    try t.expectEqual(80, f.frame_len);
}

test "deep numeric expression scratch is released even on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, deepSpecialization, .{});
}

test "register allocation retains PCs and source spans after two early returns" {
    const compiler = @import("../compiler.zig");
    const input =
        \\fn choose(flag:bool) -> int
        \\    1 + (if flag then return 10 else return 20 end)
        \\end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, input, "returns.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        const f = program.functions[1];
        var dead_add = false;
        var returns: usize = 0;
        for (f.code, 0..) |ins, ip| {
            const origin = f.location(ip);
            try t.expectEqual(0, origin.module);
            try t.expect(origin.span.end > origin.span.start);
            if (ins.mode == .dead) {
                try t.expect(!optimize);
                if (ins.op == .add) dead_add = true;
                continue;
            }
            _ = try ins.registers(f.frame_len);
            if (ins.op == .return_value) {
                const span = origin.span;
                try t.expectEqualStrings(if (returns == 0) "return 10" else "return 20", input[span.start..span.end]);
                returns += 1;
            }
        }
        try t.expectEqual(2, returns);
        try t.expectEqual(!optimize, dead_add);
    }
}

test "lowered value windows must match every reachable definition and use" {
    const input = [_]I{
        .{ .op = .constant },
        .{ .op = .load_local, .dst = 1 },
        .{ .op = .add },
        .{ .op = .return_value },
    };
    for (0..input.len) |ip| {
        var code = input;
        code[ip].dst ^= 1;
        var f = function(&code, &.{.int});
        const layout = try bc.registers.Layout.init(&f, t.allocator);
        defer layout.deinit(t.allocator);
        try t.expectError(error.InvalidBytecode, layout.publish(&f, null, t.allocator, t.allocator));
        try t.expect(f.code.ptr == &code and f.frame_len == 0);
    }
}

fn groupedFailure(allocator: std.mem.Allocator) !void {
    // An incoming edge may enter the first read, never an absorbed
    // operand or store. Both arms rejoin at the final halt.
    const code = [_]I{
        .{ .op = .load_local, .a = 0 },
        .{ .op = .jump_if_false, .a = 5 },
        .{ .op = .constant },
        .{ .op = .store_local, .a = 1 },
        .{ .op = .jump, .a = 9 },
        .{ .op = .constant },
        .{ .op = .load_local, .dst = 1, .a = 1 },
        .{ .op = .subtract },
        .{ .op = .store_local, .a = 1 },
        .{ .op = .halt },
    };
    var f = function(&code, &.{ .boolean, .int });
    const sites: [code.len]bc.Location = @splat(.{});
    f.locations = .{ .wide = &sites };
    var program = try @import("machine/testing.zig").registerProgram(&.{}, &.{.{ .int = 1 }}, &.{}, &.{});
    defer program.deinit();
    const layout = try bc.registers.Layout.init(&f, allocator);
    defer layout.deinit(allocator);
    layout.publish(&f, &program, allocator, allocator) catch |err| {
        try t.expect(f.code.ptr == &code and f.frame_len == 0 and f.first_steps.len == 0);
        return err;
    };
    defer allocator.free(f.code);
    defer allocator.free(f.first_steps);
    try t.expect(f.validSteps());
    try t.expectEqualSlices(u32, &.{ 0, 1, 2, 4, 5, 9 }, f.first_steps);
    try t.expectEqual(4, f.code[1].a);
    try t.expectEqual(5, f.code[3].a);
    try t.expectEqual(.subtract, f.code[4].op);
    try t.expectEqual(.tagged, f.code[4].address.bind);
    try t.expectEqual(2, f.frame_len);
}

test "grouped publication rolls back allocation failures and relocates both edges" {
    try t.checkAllAllocationFailures(t.allocator, groupedFailure, .{});
}
