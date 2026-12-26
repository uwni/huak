//! Hand-built register layouts independent of compiler expression order.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const builtin = @import("../../builtin.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const Value = bc.Value;
const I = bc.Instruction;

fn script(code: []const I, size: u32) bc.Function {
    return .{ .name = "script", .code = code, .parameters = &.{}, .result = .unit, .local_types = &.{}, .frame_len = size };
}

const modules = [_]bc.Module{.{ .name = "module", .source_text = "", .entry = 0, .exports = &.{} }};
const halt: I = .{ .op = .halt, .mode = .tagged };

test "disjoint operands, overlapping destinations and task results use the designated registers" {
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 7 },
        .{ .op = .constant, .mode = .tagged, .a = 1, .dst = 1 },
        .{ .op = .subtract, .mode = .int, .a = 7, .b = 1, .dst = 1 },
        .{ .op = .call, .mode = .tagged, .a = 1, .b = 1, .dst = 1 },
        .{ .op = .call, .mode = .tagged, .a = 2, .dst = 3 },
        .{ .op = .add, .mode = .tagged, .a = 7, .b = 3, .dst = 6 },
        .{ .op = .subtract, .mode = .tagged, .a = 1, .b = 6, .dst = 1 },
        .{ .op = .constant, .mode = .tagged, .a = 1, .dst = 4 },
        .{ .op = .store_global, .mode = .tagged, .b = 1 },
        halt,
    };
    var program = try testing.registerProgram(&.{
        script(&code, 8),
        .{ .name = "square", .parameters = &.{.int}, .local_types = &.{.int}, .result = .int, .frame_len = 3, .code = &.{
            .{ .op = .multiply, .mode = .int, .a = 0, .b = 0, .dst = 2 },
            .{ .op = .return_value, .mode = .tagged, .b = 2 },
        } },
        .{ .name = "zero args", .parameters = &.{}, .local_types = &.{}, .result = .int, .frame_len = 1, .code = &.{
            .{ .op = .constant, .mode = .tagged, .a = 1 },
            .{ .op = .return_value, .mode = .tagged },
        } },
    }, &.{ .{ .int = 11 }, .{ .int = 3 } }, &.{"answer"}, &.{.int});
    defer program.deinit();
    var serial = try Machine.init(t.allocator, &program, .{}, .{});
    defer serial.deinit();
    _ = try serial.execute(&.{});
    try t.expectEqual(50, serial.getGlobal("answer").?.int);
    var task = try Machine.init(t.allocator, &program, .{}, .{});
    defer task.deinit();
    const work: bc.Task = .{ .function = 0, .start = 0, .end = 8, .global = 0, .reads = &.{} };
    const value = try task.executeTask(work);
    try t.expectEqual(50, value.int);
    try t.expect(task.getGlobal("answer") == null);
    try t.expectEqual(task.steps + 1, serial.steps); // Only halt remains.

    var failed = try Machine.init(t.allocator, &program, .{}, .{});
    defer failed.deinit();
    var invalid = work;
    invalid.start = invalid.end;
    try t.expectError(error.RuntimeFailed, failed.executeTask(invalid));
    try t.expectError(error.RuntimeFailed, failed.executeTask(work));
    try t.expectEqual(0, failed.steps);
    try t.expectEqualStrings("invalid bytecode task", failed.failure.?.text());
}

test "a task charges its terminal store before reading an undefined result after a call" {
    const code = [_]I{
        .{ .op = .call, .mode = .tagged, .a = 1 },
        .{ .op = .store_global, .mode = .tagged, .b = 1 },
        halt,
    };
    var entry = script(&code, 2);
    const store: bc.Span = .{ .start = 15, .end = 19 };
    entry.locations = .{ .wide = &.{ .{}, .{ .span = store }, .{} } };
    var program = try testing.registerProgram(&.{
        entry,
        .{ .name = "f", .parameters = &.{}, .local_types = &.{}, .result = .int, .frame_len = 1, .code = &.{
            .{ .op = .constant, .mode = .tagged }, .{ .op = .return_value, .mode = .tagged },
        } },
    }, &.{.{ .int = 3 }}, &.{"out"}, &.{.int});
    defer program.deinit();
    for ([_]u64{ 3, 4 }) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.executeTask(.{ .start = 0, .end = 1, .function = 0, .global = 0, .reads = &.{} }));
        try t.expectEqual(limit, vm.steps);
        try t.expectEqualDeep(store, vm.failure.?.diagnostic.span);
        try t.expectEqualStrings(if (limit == 3) "instruction limit (3) exceeded" else "register is used before initialization", vm.failure.?.text());
        try t.expect(vm.getGlobal("out") == null);
    }
}

test "isolated entry checks the function, global metadata and result register before executing" {
    const valid = [_]I{
        .{ .op = .load_global, .mode = .tagged },
        .{ .op = .store_global, .mode = .tagged },
        halt,
    };
    const task: bc.Task = .{ .function = 0, .start = 0, .end = 1, .global = 0, .reads = &.{} };
    const Defect = enum { result, store, names, readonly, nonentry, dead, unallocated, parameters };
    for (std.enums.values(Defect)) |defect| {
        var code = valid;
        var functions = [_]bc.Function{ script(&code, 1), script(&.{halt}, 0) };
        var program = try testing.registerProgram(&functions, &.{}, &.{"value"}, &.{.int});
        defer program.deinit();
        switch (defect) {
            .result => code[1].b = 1,
            .store => code[1].mode = .dead,
            .names => program.global_names = &.{},
            .readonly => program.readonly_globals = &.{true},
            .nonentry => program.entry = 1,
            .dead => code[0].mode = .dead,
            .unallocated => code[0].mode = .unallocated,
            .parameters => {
                functions[0].parameters = &.{.int};
                functions[0].local_types = &.{.int};
                functions[0].defaults = &.{Value{ .int = 7 }};
            },
        }
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.executeTask(task));
        try t.expectEqual(0, vm.steps);
        try t.expect(vm.failure != null);
    }
}

test "invalid frame lengths fail before allocation and on the calling instruction" {
    for ([_]u32{ 0, std.math.maxInt(u32) }) |size| {
        const root = [_]I{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .store_global, .mode = .tagged },
            .{ .op = .call, .mode = .tagged, .a = 1 },
            halt,
        };
        var invalid = script(&.{halt}, size);
        invalid.local_types = &.{.int};
        var program = try testing.registerProgram(&.{ script(&root, 1), invalid }, &.{.{ .int = 15 }}, &.{"ok"}, &.{.int});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(15, vm.getGlobal("ok").?.int);
        try t.expectEqual(3, vm.steps);
        try t.expectEqualStrings("invalid bytecode register frame size", vm.failure.?.text());
    }
}

test "instructions cannot read adjacent frames or invalid mode and window operands" {
    const max = std.math.maxInt(u32);
    const bad = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 1 },
        .{ .op = .constant, .mode = .dead },
        .{ .op = .constant, .mode = .unallocated },
        .{ .op = .constant, .mode = .int },
        .{ .op = .add, .mode = .number },
        .{ .op = .add, .mode = .tagged, .b = max },
        .{ .op = .duplicate, .mode = .tagged },
        .{ .op = .make_list, .mode = .tagged, .a = max },
        .{ .op = .make_dict, .mode = .tagged, .a = max },
        .{ .op = .iterate_test, .mode = .tagged },
        .{ .op = .call, .mode = .tagged, .a = 1, .b = 2 },
        .{ .op = .call_value, .mode = .tagged, .b = max },
        .{ .op = .call_value, .mode = .tagged, .b = 1 },
        .{ .op = .bind_function, .mode = .tagged, .b = max },
        .{ .op = .call_builtin, .mode = .tagged, .a = @backingInt(builtin.Id.print), .b = 2 },
        .{ .op = .typst, .mode = .tagged, .a = 1, .b = 1 },
        .{ .op = .typst_module, .mode = .tagged, .a = 1, .b = max },
        .{ .op = .typst_metrics, .mode = .tagged, .b = 1 },
        .{ .op = .list_append_items, .mode = .tagged, .a = max },
        .{ .op = .list_append_items, .mode = .tagged, .dst = max },
        .{ .op = .return_value, .mode = .tagged, .b = 1 },
    };
    const root = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 3 },
        .{ .op = .call, .mode = .tagged, .a = 1, .dst = 2 },
        halt,
    };
    for (bad) |ins| {
        const child = [_]I{ .{ .op = .constant, .mode = .tagged }, ins, .{ .op = .return_value, .mode = .tagged } };
        var program = try testing.registerProgram(&.{ script(&root, 4), script(&child, 1) }, &.{ .{ .int = 3 }, .{ .string = "text" } }, &.{}, &.{});
        defer program.deinit();
        var probe: testing.TypstBatchProbe = .{};
        var vm = try Machine.init(t.allocator, &program, probe.host(true), .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(4, vm.steps);
        try t.expectEqual(2, vm.failure.?.trace.len);
        try t.expectEqual(0, probe.seen_count + probe.effects);
        try t.expectEqual(3, vm.registers.values.items[3].int);
    }
}

test "frame reuse clears all definitions and a coalesced load checks its own PC" {
    const root = [_]I{
        .{ .op = .call, .mode = .tagged, .a = 1 },
        .{ .op = .call, .mode = .tagged, .a = 2 },
        halt,
    };
    var valid = script(&.{ .{ .op = .constant, .mode = .tagged }, .{ .op = .return_value, .mode = .tagged } }, 1);
    valid.result = .int;
    for ([_]I{
        .{ .op = .return_value, .mode = .tagged },
        .{ .op = .load_local, .mode = .tagged, .a = 0, .dst = 0 },
        .{ .op = .constant, .mode = .tagged, .dst = 0 },
    }, 0..) |ins, i| {
        var invalid = script(&.{ins}, 1);
        invalid.result = .int;
        if (i > 0) invalid.local_types = &.{.int};
        var program = try testing.registerProgram(&.{ script(&root, 1), valid, invalid }, &.{.{ .int = 5 }}, &.{}, &.{});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(5, vm.steps);
        try t.expect(std.mem.find(u8, vm.failure.?.text(), if (i == 2) "register index" else "before initialization") != null);
    }
}

test "native re-entry borrows caller arguments until a wide call grows the register file" {
    const Probe = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, args: []const Value, vm: ?*Machine) !Value {
            if (id != .sqrt) return error.UnexpectedCall;
            const machine = vm.?;
            const site = machine.cursor;
            const count = machine.registers.values.items.len;
            const value = machine.invokeFunction(.{ .function = .{ .bytecode = 1 } }, args);
            try t.expectEqual(count, machine.registers.values.items.len);
            try t.expectEqual(count, machine.registers.defined.items.len);
            try t.expectEqual(1, machine.frames.items.len);
            try t.expectEqualDeep(site, machine.cursor);
            return value;
        }
    };
    const high = 1 << 16;
    const locals = try t.allocator.alloc(bc.Type, high + 1);
    defer t.allocator.free(locals);
    @memset(locals, .int);
    const root = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 4, .a = 1 },
        .{ .op = .constant, .mode = .tagged, .dst = 1 },
        .{ .op = .call_builtin, .mode = .tagged, .dst = 1, .a = @backingInt(builtin.Id.sqrt), .b = 1 },
        .{ .op = .add, .mode = .tagged, .a = 1, .b = 4, .dst = 2 },
        .{ .op = .store_global, .mode = .tagged, .b = 2 },
        halt,
    };
    const child = [_]I{
        .{ .op = .store_local, .mode = .tagged, .a = high, .b = 0 },
        .{ .op = .load_local, .mode = .tagged, .a = high, .dst = high },
        .{ .op = .multiply, .mode = .int, .a = high, .b = 0, .dst = high + 1 },
        .{ .op = .return_value, .mode = .tagged, .b = high + 1 },
    };
    var program = try testing.registerProgram(&.{
        script(&root, 5),
        .{ .name = "callback", .parameters = &.{.int}, .local_types = locals, .result = .int, .frame_len = high + 2, .code = &child },
    }, &.{ .{ .int = 6 }, .{ .int = 1 } }, &.{"answer"}, &.{.int});
    defer program.deinit();
    program.modules = &modules;
    for ([_]u64{ 10, 5 }) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .callBuiltin = Probe.call } }, .{ .instructions = limit });
        defer vm.deinit();
        if (limit == 10) {
            _ = try vm.execute(&.{});
            try t.expectEqual(37, vm.getGlobal("answer").?.int);
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(2, vm.failure.?.trace.len);
            try t.expectEqualStrings("callback", vm.failure.?.trace[0].function);
            try t.expectEqualStrings("script", vm.failure.?.trace[1].function);
            try t.expectEqual(1, vm.registers.values.items[4].int);
            try t.expectEqual(6, vm.registers.values.items[1].int);
        }
        try t.expectEqual(limit, vm.steps);
    }
}

fn invokeSeveral(allocator: std.mem.Allocator, program: *const bc.Program) !void {
    var vm = try Machine.init(allocator, program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    defer {
        std.debug.assert(vm.registers.values.items.len == 0);
        std.debug.assert(vm.frames.items.len == 0);
        std.debug.assert(vm.pending.items.len == 0);
    }
    const args = [_]Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    const result = try vm.invokeFunction(.{ .function = .{ .bytecode = 1 } }, &args);
    try t.expectEqual(5, result.int);
}

test "callbacks with larger argument buffers and suspended defaults release storage on allocation failure" {
    var program = try testing.registerProgram(&.{
        script(&.{halt}, 0),
        .{
            .name = "callback",
            .parameters = &.{ .int, .int, .int, .int },
            .local_types = &.{ .int, .int, .int, .int },
            .result = .int,
            .frame_len = 5,
            .default_functions = &.{ null, null, null, 2 },
            .code = &.{
                .{ .op = .add, .mode = .tagged, .a = 2, .b = 3, .dst = 4 },
                .{ .op = .return_value, .mode = .tagged, .b = 4 },
            },
        },
        .{
            .name = "default",
            .parameters = &.{},
            .local_types = &.{},
            .result = .int,
            .frame_len = 1,
            .code = &.{ .{ .op = .constant, .mode = .tagged }, .{ .op = .return_value, .mode = .tagged } },
        },
    }, &.{.{ .int = 2 }}, &.{}, &.{});
    defer program.deinit();
    program.modules = &modules;
    try t.checkAllAllocationFailures(t.allocator, invokeSeveral, .{&program});
}

test "required named arguments fail before entering an indirect call at the depth limit" {
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged },
        .{ .op = .call_value, .mode = .tagged },
        halt,
    };
    var program = try testing.registerProgram(&.{
        script(&code, 1),
        .{
            .name = "named",
            .parameters = &.{.int},
            .parameter_names = &.{"amount"},
            .positional_count = 0,
            .local_types = &.{.int},
            .result = .int,
            .frame_len = 1,
            .code = &.{.{ .op = .return_value, .mode = .tagged }},
        },
    }, &.{.{ .function = .{ .bytecode = 1 } }}, &.{}, &.{});
    defer program.deinit();
    program.modules = &modules;
    var vm = try Machine.init(t.allocator, &program, .{}, .{ .call_depth = 1 });
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqualStrings("missing required named argument 'amount'", vm.failure.?.text());
    try t.expectEqual(2, vm.steps);
}

test "recursive default expressions respect VM depth before the waiting callee becomes visible" {
    const caller = [_]I{ .{ .op = .call, .mode = .tagged, .a = 1 }, halt };
    var program = try testing.registerProgram(&.{
        script(&caller, 1),
        .{
            .name = "waiting",
            .parameters = &.{.int},
            .local_types = &.{.int},
            .result = .int,
            .frame_len = 1,
            .default_functions = &.{2},
            .code = &.{.{ .op = .return_value, .mode = .tagged }},
        },
        .{
            .name = "default",
            .parameters = &.{},
            .local_types = &.{},
            .result = .int,
            .frame_len = 1,
            .code = &.{ .{ .op = .call, .mode = .tagged, .a = 1 }, .{ .op = .return_value, .mode = .tagged } },
        },
    }, &.{}, &.{}, &.{});
    defer program.deinit();
    program.modules = &modules;
    const depth = 1024;
    var vm = try Machine.init(t.allocator, &program, .{}, .{ .call_depth = depth });
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqual(depth, vm.steps);
    try t.expectEqual(depth, vm.failure.?.trace.len);
    try t.expectEqualStrings("call depth limit (1024) exceeded", vm.failure.?.text());
    for (vm.failure.?.trace[0 .. depth - 1]) |frame| try t.expectEqualStrings("default", frame.function);
    try t.expectEqualStrings("script", vm.failure.?.trace[depth - 1].function);
}

test "batch planning proves the exact capture window and result register of each assignment" {
    for ([_]bool{ false, true }) |mismatch| {
        const code = [_]I{
            .{ .op = .typst, .mode = .tagged, .a = 0, .dst = 5 },
            .{ .op = .store_global, .mode = .tagged, .b = 5 },
            .{ .op = .constant, .mode = .tagged, .a = 2, .dst = 2 },
            .{ .op = .constant, .mode = .tagged, .a = 3, .dst = 3 },
            .{ .op = .typst, .mode = .tagged, .a = 1, .dst = 2, .b = 1 },
            .{ .op = .store_global, .mode = .tagged, .a = 1, .b = if (mismatch) 5 else 2 },
            .{ .op = .store_global, .mode = .tagged, .a = 2, .b = 3 },
            halt,
        };
        var program = try testing.registerProgram(&.{script(&code, 6)}, &.{ .{ .string = "A" }, .{ .string = "B" }, .{ .string = "n" }, .{ .int = 17 } }, &.{ "first", "second", "captured" }, &.{ .text, .text, .int });
        defer program.deinit();
        var probe: testing.TypstBatchProbe = .{};
        var vm = try Machine.init(t.allocator, &program, probe.host(true), .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(@intFromBool(!mismatch), probe.batch_count);
        try t.expectEqual(17, vm.getGlobal("captured").?.int);
        try t.expectEqual(@intFromBool(!mismatch), vm.getGlobal("second").?.handle.index);
        try t.expectEqual(17, probe.captures[1][0].value.int);
        if (!mismatch) for ([_]bool{ false, true }) |batch| {
            var isolated: testing.TypstBatchProbe = .{};
            var child = try Machine.init(t.allocator, &program, isolated.host(batch), .{});
            defer child.deinit();
            const text = try child.executeTask(.{ .function = 0, .start = 0, .end = 1, .global = 0, .reads = &.{} });
            try t.expectEqual(0, text.handle.index);
            try t.expectEqual(1, isolated.seen_count);
            try t.expectEqualStrings("A", isolated.seen[0]);
            try t.expectEqual(2, child.steps);
            try t.expect(child.getGlobal("first") == null);
            try t.expect(child.getGlobal("second") == null);
        };
    }
}
