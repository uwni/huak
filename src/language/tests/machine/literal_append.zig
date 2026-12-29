//! Tests of appending literal items: one instruction, validation, jumps and task boundaries.
const std = @import("std");
const bytecode = @import("../../bytecode.zig");
const types = @import("../../types.zig");
const Value = types.Value;
const I = bytecode.Instruction;
const Machine = @import("../../Machine.zig");
const lists = @import("../../machine/lists.zig");
const validation = @import("../../machine/validation.zig");
const templates = @import("../../machine/templates.zig");
const function_calls = @import("../../machine/function_calls.zig");
const testing = @import("testing.zig");
const Error = Machine.Error;
const ins = testing.ins;
const testProgram = testing.testProgram;

fn appendLocations(comptime prefix: usize, optimized: bool) bytecode.SourceMap {
    const empty: [prefix]bytecode.Location = @splat(.{});
    const rhs: bytecode.Location = .{ .span = .{ .start = 10, .end = 20 } };
    const append: bytecode.Location = .{ .span = .{ .start = 5, .end = 20 } };
    return if (optimized)
        .{ .wide = &(empty ++ [_]bytecode.Location{ append, .{} }) }
    else
        .{ .wide = &(empty ++ [_]bytecode.Location{ rhs, append, .{} }) };
}

test "literal append uses one instruction with identical scheduled and serial budget prefixes" {
    const Scheduler = struct {
        fn unchanged(_: ?*anyopaque, _: *Machine, _: *const bytecode.TaskRegion) Error!bool {
            return false;
        }
    };
    const code = [_]I{
        ins(.make_list, 0),                             ins(.store_global, 0), ins(.load_global, 0), ins(.constant, 0), ins(.constant, 1),
        .{ .op = .list_append_items, .a = 2, .b = 10 }, ins(.halt, 0),
    };
    var program = try testProgram(&.{.{ .name = "script", .code = &code, .locations = appendLocations(5, true), .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{ .{ .int = 1 }, .{ .int = 2 } }, &.{"items"}, &.{.list});
    defer program.deinit();
    program.task_regions = &.{.{ .function = 0, .start = 5, .end = 6, .tasks = &.{} }};
    for (0..code.len + 1) |limit| {
        var serial = try Machine.init(std.testing.allocator, &program, .{}, .{ .instructions = limit });
        defer serial.deinit();
        var scheduled = try Machine.init(std.testing.allocator, &program, .{ .tasks = .{ .vtable = &.{ .dispatch = Scheduler.unchanged } } }, .{ .instructions = limit });
        defer scheduled.deinit();
        if (serial.execute(&.{})) |_| {
            _ = try scheduled.execute(&.{});
        } else |err| try std.testing.expectError(err, scheduled.execute(&.{}));
        try std.testing.expectEqual(serial.steps, scheduled.steps);
        try std.testing.expectEqualDeep(serial.initialized, scheduled.initialized);
        if (serial.getGlobal("items")) |value| {
            const other = scheduled.getGlobal("items").?.list;
            try std.testing.expectEqual(value.list.len(), other.len());
            for (0..other.len()) |i| try std.testing.expectEqualDeep(value.list.get(i), other.get(i));
        }
        if (serial.failure) |failure| {
            try std.testing.expectEqualDeep(failure.diagnostic.span, scheduled.failure.?.diagnostic.span);
            try std.testing.expectEqualStrings(failure.text(), scheduled.failure.?.text());
            try std.testing.expectEqual(serial.frames.items[0].ip, scheduled.frames.items[0].ip);
        }
    }
}

test "literal append validates its items once with or without a scheduler" {
    const Scheduler = struct {
        fn unexpected(_: ?*anyopaque, _: *Machine, _: *const bytecode.TaskRegion) Error!bool {
            return error.RuntimeFailed;
        }
    };
    const code = [_]I{ .{ .op = .list_append_items, .a = 1, .mode = .tagged }, .{ .op = .halt, .mode = .tagged } };
    var program = try testing.registerProgram(&.{.{ .name = "script", .code = &code, .frame_len = 2, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    var owner = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer owner.deinit();
    const borrowed = try lists.makeList(&owner, &.{ .{ .int = 7 }, .{ .number = 1.5 } });
    for ([_]bool{ false, true }) |with_scheduler| {
        var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var machine = try Machine.init(counter.allocator(), &program, .{ .tasks = if (with_scheduler) .{ .vtable = &.{ .dispatch = Scheduler.unexpected } } else null }, .{});
        defer machine.deinit();
        const target = try lists.makeList(&machine, &.{});
        target.list.owned.values = try .initCapacity(machine.arena.allocator(), .list, 1);
        try function_calls.enter(&machine, 0, .empty, .external);
        machine.registers.put(0, target);
        machine.registers.put(1, borrowed);
        const before_reference = counter.allocations;
        _ = try validation.element(&machine, borrowed);
        const one_preparation = counter.allocations - before_reference;
        try std.testing.expect(one_preparation > 0);
        const before_execution = counter.allocations;
        _ = try machine.run(null);
        try std.testing.expectEqual(one_preparation, counter.allocations - before_execution);
        try std.testing.expect(target.list.get(0).list.owned == borrowed.list.owned);
        try std.testing.expectEqual(@as(u64, code.len), machine.steps);
    }
}

test "literal append validates jump entries and respects task suspension and scheduler boundaries" {
    const code = [_]I{
        .{ .op = .jump, .a = 1, .mode = .tagged }, .{ .op = .list_append_items, .a = 1, .b = 10, .mode = .tagged }, .{ .op = .halt, .mode = .tagged },
    };
    var program = try testing.registerProgram(&.{.{ .name = "script", .code = &code, .frame_len = 2, .locations = appendLocations(1, true), .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    const isolated = [_]I{
        .{ .op = .load_global, .mode = .tagged, .a = 1 },
        .{ .op = .constant, .mode = .tagged, .dst = 1 },
        .{ .op = .store_global, .mode = .tagged, .b = 1 },
        code[1],
        code[2],
    };
    var task_program = try testing.registerProgram(&.{.{ .name = "script", .code = &isolated, .frame_len = 2, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{.{ .int = 7 }}, &.{ "value", "target" }, &.{ .int, .list });
    defer task_program.deinit();
    var suspended = try Machine.init(std.testing.allocator, &task_program, .{}, .{});
    defer suspended.deinit();
    const untouched = try lists.makeList(&suspended, &.{});
    suspended.globals[1] = untouched;
    suspended.initialized[1] = true;
    const result = try suspended.executeTask(.{ .function = 0, .start = 0, .end = 2, .global = 0, .reads = &.{1} });
    try std.testing.expectEqual(@as(i64, 7), result.int);
    try std.testing.expectEqual(0, untouched.list.len());
    try std.testing.expect(suspended.getGlobal("value") == null);
    try std.testing.expectEqual(@as(usize, 3), suspended.frames.items[0].ip);
    try std.testing.expectEqual(@as(u64, 3), suspended.steps);

    const Scheduler = struct {
        calls: usize = 0,
        fn mutate(context: ?*anyopaque, machine: *Machine, _: *const bytecode.TaskRegion) Error!bool {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            machine.registers.put(1, .{ .number = std.math.nan(f64) });
            return false;
        }
    };
    for ([_]bool{ false, true }) |with_scheduler| {
        var scheduler: Scheduler = .{};
        program.task_regions = &.{.{ .function = 0, .start = 1, .end = 2, .tasks = &.{} }};
        var machine = try Machine.init(std.testing.allocator, &program, .{ .tasks = if (with_scheduler) .{ .ptr = &scheduler, .vtable = &.{ .dispatch = Scheduler.mutate } } else null }, .{});
        defer machine.deinit();
        const target = try lists.makeList(&machine, &.{});
        try function_calls.enter(&machine, 0, .empty, .external);
        machine.registers.put(0, target);
        machine.registers.put(1, if (with_scheduler) Value{ .int = 7 } else Value{ .number = std.math.nan(f64) });
        try std.testing.expectError(error.RuntimeFailed, machine.run(null));
        try std.testing.expectEqual(@as(usize, if (with_scheduler) 1 else 0), scheduler.calls);
        try std.testing.expectEqual(@as(usize, 0), target.list.len());
        try std.testing.expectEqual(@as(usize, 10), machine.failure.?.diagnostic.span.start);
        try std.testing.expectEqual(@as(u64, 2), machine.steps);
    }
}

test "list item opcodes validate standalone inputs and retain construction before target errors" {
    for ([_]bool{ false, true }) |optimized| for ([_]bool{ false, true }) |bad_input| {
        const original = [_]I{ ins(.load_global, 0), ins(.load_global, 1), .{ .op = .make_list, .a = 1 }, .{ .op = .list_append }, ins(.halt, 0) };
        const combined = [_]I{ ins(.load_global, 0), ins(.load_global, 1), .{ .op = .list_append_items, .a = 1, .b = 10 }, ins(.halt, 0) };
        var program = try testProgram(&.{.{ .name = "script", .code = if (optimized) &combined else &original, .locations = appendLocations(2, optimized), .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{ "target", "input" }, &.{ .any, .any });
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        machine.globals[0] = .{ .int = 42 };
        machine.globals[1] = if (bad_input) .{ .number = std.math.nan(f64) } else .{ .int = 7 };
        @memset(machine.initialized, true);
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expectEqual(@as(usize, if (bad_input) 10 else 5), machine.failure.?.diagnostic.span.start);
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), if (bad_input) "non-finite" else "expected a list") != null);
        try std.testing.expectEqual(@as(i64, 42), machine.globals[0].int);
    };
    const code = [_]I{ ins(.load_global, 0), ins(.load_global, 1), ins(.list_append_items, 1), ins(.halt, 0) };
    var program = try testProgram(&.{.{ .name = "script", .code = &code, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{ "target", "input" }, &.{ .any, .any });
    defer program.deinit();
    for ([_]bool{ false, true }) |bad_input| {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        machine.globals[0] = try lists.makeList(&machine, &.{});
        machine.globals[1] = types.listView(if (bad_input) &.{.{ .number = std.math.nan(f64) }} else &.{.{ .int = 7 }});
        @memset(machine.initialized, true);
        if (bad_input) {
            try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
            try std.testing.expectEqual(@as(usize, 0), machine.globals[0].list.len());
        } else {
            _ = try machine.execute(&.{});
            const nested = machine.globals[0].list.get(0).list.owned;
            try std.testing.expectEqual(machine.identity, nested.owner);
            try std.testing.expectEqual(@as(i64, 7), nested.values.get(0).int);
            try std.testing.expect(machine.globals[1].list == .view);
        }
    }
}

test "literal append reports item underflow and validation before missing target" {
    const cases = [_]struct { count: u32, values: []const Value, start: usize }{
        .{ .count = 0, .values = &.{}, .start = 5 },
        .{ .count = 1, .values = &.{.{ .int = 7 }}, .start = 5 },
        .{ .count = 1, .values = &.{.{ .number = std.math.nan(f64) }}, .start = 10 },
        .{ .count = 2, .values = &.{.{ .int = 7 }}, .start = 10 },
    };
    for (cases) |case| {
        const code = [_]I{ .{ .op = .list_append_items, .a = case.count, .b = 10, .mode = .tagged }, .{ .op = .halt, .mode = .tagged } };
        var program = try testing.registerProgram(&.{.{ .name = "script", .code = &code, .frame_len = 1 + case.count, .locations = appendLocations(0, true), .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        try function_calls.enter(&machine, 0, .empty, .external);
        for (case.values, 1..) |value, slot| machine.registers.put(slot, value);
        try std.testing.expectError(error.RuntimeFailed, machine.run(null));
        try std.testing.expectEqual(case.start, machine.failure.?.diagnostic.span.start);
        try std.testing.expectEqual(@as(usize, 20), machine.failure.?.diagnostic.span.end);
        try std.testing.expectEqual(@as(u64, 1), machine.steps);
    }
}

test "list item preparation materializes every item before validating an earlier scalar" {
    for ([_]bool{ false, true }) |optimized| {
        const original = [_]I{ ins(.load_global, 0), ins(.load_global, 1), ins(.load_global, 2), .{ .op = .make_list, .a = 2 }, .{ .op = .list_append }, ins(.halt, 0) };
        const combined = [_]I{ ins(.load_global, 0), ins(.load_global, 1), ins(.load_global, 2), .{ .op = .list_append_items, .a = 2, .b = 10 }, ins(.halt, 0) };
        var program = try testProgram(&.{.{ .name = "script", .code = if (optimized) &combined else &original, .locations = appendLocations(3, optimized), .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{ "target", "first", "second" }, &.{ .any, .any, .any });
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        machine.globals[0] = try lists.makeList(&machine, &.{});
        machine.globals[1] = .{ .number = std.math.nan(f64) };
        machine.globals[2] = types.listView(&.{.omitted});
        @memset(machine.initialized, true);
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "omitted argument marker") != null);
        try std.testing.expectEqual(@as(usize, 10), machine.failure.?.diagnostic.span.start);
        try std.testing.expectEqual(@as(usize, 0), machine.globals[0].list.len());
    }
}

test "external list windows validate mixed graphs once and release their scratch on failure" {
    const t = std.testing;
    const child = types.listView(&.{.{ .number = 1.5 }});
    const pair = types.listView(&.{ child, child });
    const operations = [_]I{
        .{ .op = .make_list, .a = 3, .b = 1, .mode = .tagged },
        .{ .op = .list_append_items, .a = 3, .mode = .tagged },
        .{ .op = .bind_parameters, .dst = 1, .b = 3, .mode = .tagged },
    };
    for (operations) |op| {
        const code = [_]I{ op, .{ .op = .store_global, .mode = .tagged }, .{ .op = .halt, .mode = .tagged } };
        const locals: []const types.Type = if (op.op == .bind_parameters) &.{.list} else &.{};
        var program = try testing.registerProgram(&.{.{ .name = "script", .code = &code, .frame_len = 4, .parameters = &.{}, .result = .unit, .local_types = locals }}, &.{}, &.{"output"}, &.{.list});
        defer program.deinit();
        program.bindings = &.{.{ .kind = .any }};
        for ([_]enum { good, poisoned, nan_template, invalid_template, no_memory }{ .good, .poisoned, .nan_template, .invalid_template, .no_memory }) |case| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            const plain = try lists.makeList(&vm, &.{.{ .number = 3 }});
            try function_calls.enter(&vm, 0, .empty, .external);
            vm.inputs = .external;
            vm.registers.put(0, try lists.makeList(&vm, &.{}));
            vm.registers.put(1, plain);
            vm.registers.put(2, switch (case) {
                .invalid_template => types.listView(&.{.omitted}),
                .nan_template => types.listView(&.{.{ .number = std.math.nan(f64) }}),
                else => pair,
            });
            vm.registers.put(3, .{ .int = 4 });
            if (case == .poisoned or case == .invalid_template)
                try plain.list.owned.values.set(vm.arena.allocator(), 0, .{ .number = std.math.nan(f64) });

            // Isolate scratch work from the arena that owns the output.
            const copies = @intFromBool(op.op == .make_list);
            var counter = t.FailingAllocator.init(t.allocator, .{ .fail_index = if (case == .no_memory) copies else std.math.maxInt(usize) });
            vm.gpa = counter.allocator();
            defer vm.gpa = t.allocator;
            if (case != .good) {
                try t.expectError(if (case == .no_memory) error.OutOfMemory else error.RuntimeFailed, vm.run(null));
                for (vm.registers.status.items) |state| try t.expect(state == .value);
                try t.expect(vm.getGlobal("output") == null);
                if (case != .no_memory)
                    try t.expect(std.mem.containsAtLeast(u8, vm.failure.?.text(), 1, if (case == .invalid_template) "omitted argument marker" else "non-finite"));
                continue;
            }
            try validation.checkFiniteExternal(&vm, pair);
            const check_bytes = counter.allocated_bytes;
            const materialized = try templates.materializeValidated(&vm, pair);
            const import_bytes = counter.allocated_bytes - check_bytes;
            try validation.checkInput(&vm, plain);
            // The subsequent external store checks the entire result. Allow
            // one such graph walk live at a time, plus the literal's copy.
            const before_store = counter.allocated_bytes;
            try validation.checkInput(&vm, try lists.fromValidated(&vm, &.{ plain, materialized, .{ .int = 4 } }));
            const copy_bytes = @as(usize, copies) * 3 * @sizeOf(Value);
            const calls = counter.allocations + copies;
            const bytes = counter.allocated_bytes + copy_bytes;
            const peak = @max(check_bytes, import_bytes, counter.allocated_bytes - before_store);
            const scratch = try t.allocator.alignedAlloc(u8, .of(Value), peak + copy_bytes);
            defer t.allocator.free(scratch);
            var buffer = std.heap.FixedBufferAllocator.init(scratch);
            counter = .init(buffer.allocator(), .{});
            _ = try vm.run(null);
            const result = vm.getGlobal("output").?;
            try t.expect(result.list.get(0).list.owned == plain.list.owned);
            const converted = result.list.get(1).list;
            try t.expect(converted.get(0).list.owned == converted.get(1).list.owned);
            try t.expect(pair.list.get(0).list == .view);
            try t.expectEqual(calls, counter.allocations);
            try t.expectEqual(bytes, counter.allocated_bytes);
            try t.expectEqual(bytes, counter.freed_bytes);
        }
    }
}
