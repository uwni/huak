//! Dynamic instruction prefixes independent of compiler block layout.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const I = bc.Instruction;
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");

const halt: I = .{ .op = .halt, .mode = .tagged };

fn script(code: []const I) bc.Function {
    return .{ .code = code, .name = "script", .frame_len = 2, .parameters = &.{}, .local_types = &.{}, .result = .unit };
}

test "every prefix up to u64 max preserves the unpaid PC, writes, charged fault and resume address" {
    const max: u64 = std.math.maxInt(u64);
    const bad = std.math.maxInt(u32);
    // The second step at 6 charges the root comparison. The bad target
    // at 12 only fails after that jump's own tick.
    const path = [_]usize{ 0, 1, 2, 5, 6, 6, 7, 10, 11, 12 };
    for (std.enums.values(I.Follow)) |hint| {
        const code = [_]I{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .store_global, .mode = .tagged },
            .{ .op = .jump, .mode = .tagged, .a = 5 },
            halt,
            .{ .op = .constant, .mode = .dead, .a = bad },
            .{ .op = .constant, .mode = .tagged, .dst = 1, .a = 1 },
            .{ .op = .equal, .mode = .int, .b = 1, .follow = hint },
            .{ .op = .jump_if_false, .mode = .tagged, .a = 10 },
            halt,
            .{ .op = .jump, .mode = .unallocated, .a = bad },
            .{ .op = .constant, .mode = .tagged, .a = 1 },
            .{ .op = .store_global, .mode = .tagged, .a = 1 },
            .{ .op = .jump, .mode = .tagged, .a = bad },
        };
        var entry = script(&code);
        var sites: [code.len]bc.Location = undefined;
        for (&sites, 0..) |*site, i| {
            const start = std.math.maxInt(usize) - 2 * (code.len - i);
            site.* = .{ .module = @intCast(i), .span = .{ .start = start, .end = start + 1 } };
        }
        entry.locations = .{ .wide = &sites };
        var program = try testing.registerProgram(&.{entry}, &.{ .{ .int = 7 }, .{ .int = 2 } }, &.{ "a", "b" }, &.{ .int, .int });
        defer program.deinit();
        for (0..path.len + 1) |n| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = max });
            defer vm.deinit();
            vm.steps = max - n;
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            const pc = path[@min(n, path.len - 1)];
            try t.expectEqual(max, vm.steps);
            try t.expectEqual(pc, vm.cursor.instruction.ip);
            try t.expectEqual(pc + @intFromBool(n == 5 or n == path.len), vm.frames.items[0].ip);
            try t.expectEqual(pc, vm.failure.?.trace[0].module);
            try t.expectEqual(sites[pc].span, vm.failure.?.diagnostic.span);
            try t.expectEqualStrings(if (n == path.len) "invalid bytecode jump destination" else "instruction limit (18446744073709551615) exceeded", vm.failure.?.text());
            try t.expectEqualSlices(bool, &.{ n >= 2, n >= 9 }, vm.initialized);
        }
        // No truncation of a wide budget at nonzero branch targets.
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = max });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(path.len, vm.steps);
        try t.expectEqualStrings("invalid bytecode jump destination", vm.failure.?.text());
    }
}

test "leaving an isolated task or a function without return precedes charging another PC" {
    for ([_]u32{ 0, 4, std.math.maxInt(u32) }) |target| {
        const code = [_]I{
            halt,
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .jump, .mode = .tagged, .a = target },
            .{ .op = .store_global, .mode = .tagged },
            halt,
        };
        var program = try testing.registerProgram(&.{script(&code)}, &.{.{ .int = 7 }}, &.{"out"}, &.{.int});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = 2 });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.executeTask(.{ .function = 0, .start = 1, .end = 3, .global = 0, .reads = &.{} }));
        try t.expectEqual(2, vm.steps);
        try t.expectEqual(2, vm.cursor.instruction.ip);
        try t.expectEqualStrings(if (target < code.len) "invalid task region" else "invalid bytecode jump destination", vm.failure.?.text());
        try t.expect(vm.getGlobalAt(0) == null);
    }
    var program = try testing.registerProgram(&.{script(&.{.{ .op = .constant, .mode = .tagged }})}, &.{.unit}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = 1 });
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqual(1, vm.steps);
    try t.expectEqual(0, vm.cursor.instruction.ip);
    try t.expectEqualStrings("function 'script' has no return instruction", vm.failure.?.text());
}

test "task hooks cannot skip a charge, stall dispatch or decline with a changed continuation" {
    const Hook = struct {
        mode: enum { function, base, pop, stall, unpaid, skip, decline, spend },

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (vm.steps != 2 or vm.cursor.instruction.ip != 2) return error.RuntimeFailed;
            switch (self.mode) {
                .function => vm.frames.items[0].function = std.math.maxInt(u32),
                .base => vm.frames.items[0].base += 1,
                .pop => _ = vm.frames.pop(),
                .stall => return true,
                .unpaid, .skip => {
                    vm.frames.items[0].ip = region.end;
                    if (self.mode == .skip) {
                        vm.steps += region.end - region.start;
                        vm.frames.items[0].ip += 1;
                    }
                    return true;
                },
                .decline => vm.frames.items[0].ip = region.end,
                .spend => vm.steps += 1,
            }
            return false;
        }
    };
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged },
        .{ .op = .store_global, .mode = .tagged },
        .{ .op = .constant, .mode = .tagged, .a = 1 },
        .{ .op = .store_global, .mode = .tagged },
        halt,
    };
    var program = try testing.registerProgram(&.{script(&code)}, &.{ .{ .int = 17 }, .{ .int = 42 } }, &.{"x"}, &.{.int});
    defer program.deinit();
    program.task_regions = &.{.{ .function = 0, .start = 2, .end = 4, .tasks = &.{} }};
    for (std.enums.values(@FieldType(Hook, "mode"))) |mode| {
        var hook: Hook = .{ .mode = mode };
        var vm = try Machine.init(t.allocator, &program, .{ .tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } } }, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("invalid task continuation", vm.failure.?.text());
        try t.expectEqual(2, vm.steps);
        try t.expectEqual(1, vm.failure.?.trace.len);
        try t.expectEqualStrings("script", vm.failure.?.trace[0].function);
        try t.expectEqual(0, vm.frames.items[0].base);
        try t.expectEqual(0, vm.frames.items[0].function);
        try t.expectEqual(2, vm.frames.items[0].ip);
        try t.expectEqual(17, vm.getGlobalAt(0).?.int);
    }
}

const Callback = struct {
    vm: *Machine = undefined,
    first_ready: bool = false,

    const modules = [_]bc.Module{.{ .name = "budget", .source_text = "script", .entry = 0, .exports = &.{} }};
    const body: bc.Function = .{
        .name = "callback",
        .parameters = &.{},
        .result = .int,
        .local_types = &.{},
        .frame_len = 1,
        .code = &.{
            .{ .op = .constant, .mode = .tagged, .a = 1 },
            .{ .op = .return_value, .mode = .tagged },
        },
    };

    fn invoke(ptr: ?*anyopaque) !bc.Value {
        const self: *@This() = @ptrCast(@alignCast(ptr.?));
        const site = self.vm.cursor;
        const steps = self.vm.steps;
        const result = self.vm.invokeFunction(.{ .function = .{ .bytecode = 1 } }, &.{});
        try t.expectEqualDeep(site, self.vm.cursor);
        try t.expectEqual(@min(self.vm.limits.instructions, steps + 2), self.vm.steps);
        return result;
    }

    fn binary(ptr: ?*anyopaque, _: std.mem.Allocator, _: bc.Op, _: bc.Value, _: bc.Value) !bc.Value {
        return invoke(ptr);
    }

    fn field(ptr: ?*anyopaque, _: std.mem.Allocator, _: bc.Value, _: []const u8) !bc.Value {
        return invoke(ptr);
    }

    fn batch(ptr: ?*anyopaque, _: std.mem.Allocator, requests: []const Machine.TypstRequest, out: []bc.Value, diagnostic: *Machine.TypstBatchDiagnostic) !void {
        const self: *@This() = @ptrCast(@alignCast(ptr.?));
        try t.expectEqual(2, requests.len);
        for (out, 0..) |*value, i| {
            if (i != 0 or !self.first_ready) _ = try invoke(ptr);
            value.* = .{ .handle = .{ .kind = .text, .index = i } };
            diagnostic.completed += 1;
        }
    }

    fn fatalBatch(ptr: ?*anyopaque, _: std.mem.Allocator, requests: []const Machine.TypstRequest, _: []bc.Value, diagnostic: *Machine.TypstBatchDiagnostic) !void {
        try t.expectEqual(3, requests.len);
        for (requests) |_| _ = try invoke(ptr);
        diagnostic.* = .{ .request_index = 2, .message = "fatal" };
        return error.TypstPanic;
    }
};

test "a default that fails conversion restores the external call site without a caller frame" {
    const site: bc.Span = .{ .start = 1, .end = 3 };
    var entry = script(&.{halt});
    entry.locations = .{ .wide = &.{.{ .span = site }} };
    const function: bc.Function = .{
        .name = "identity",
        .parameters = &.{.string},
        .parameter_names = &.{"name"},
        .local_types = &.{.string},
        .default_functions = &.{2},
        .frame_len = 1,
        .code = &.{.{ .op = .return_value, .mode = .tagged }},
        .result = .string,
    };
    var program = try testing.registerProgram(&.{ entry, function, Callback.body }, &.{ .unit, .{ .int = 42 } }, &.{}, &.{});
    defer program.deinit();
    program.modules = &Callback.modules;
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try t.expectError(error.RuntimeFailed, vm.invokeFunction(.{ .function = .{ .bytecode = 1 } }, &.{}));
    try t.expectEqual(3, vm.steps);
    try t.expectEqualStrings("expected string, received int", vm.failure.?.text());
    try t.expectEqual(site, vm.failure.?.diagnostic.span);
    try t.expectEqual(0, vm.failure.?.trace.len);
}

test "a reentrant field or operator restores the suspended PC, register view and following budget" {
    const site: bc.Span = .{ .start = 2, .end = 4 };
    // Grow both arrays under the outer operator. Its result replaces
    // the first input and the following store must see the new slot.
    const locals: [512]bc.Type = @splat(.int);
    var callback = Callback.body;
    callback.local_types = &locals;
    callback.frame_len = locals.len + 1;
    callback.code = &.{
        .{ .op = .constant, .mode = .tagged, .a = 1, .dst = locals.len },
        .{ .op = .return_value, .mode = .tagged, .b = locals.len },
    };
    for ([_]bc.Op{ .add, .negate, .field }) |op| {
        const code = [_]I{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .constant, .mode = .tagged, .dst = 1, .a = 1 },
            .{ .op = op, .mode = .tagged, .a = if (op == .field) 2 else 0, .b = if (op == .add) 1 else 0 },
            .{ .op = .store_global, .mode = .tagged },
            halt,
        };
        var entry = script(&code);
        entry.locations = .{ .wide = &.{ .{}, .{}, .{ .span = site }, .{}, .{} } };
        var program = try testing.registerProgram(&.{ entry, callback }, &.{
            .{ .handle = .{ .kind = .expr, .index = 0 } }, .{ .int = 42 }, .{ .string = "unknown" },
        }, &.{"out"}, &.{.int});
        defer program.deinit();
        program.modules = &Callback.modules;
        for (3..8) |limit| {
            var probe: Callback = .{};
            var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .binary = Callback.binary, .field = Callback.field } }, .{ .instructions = limit });
            defer vm.deinit();
            probe.vm = &vm;
            if (limit < 7) {
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                if (limit < 5) {
                    try t.expectEqual(2, vm.failure.?.trace.len);
                    try t.expectEqual(site, vm.failure.?.trace[1].span);
                    try t.expectEqual(2, vm.cursor.instruction.ip);
                } else {
                    try t.expectEqual(1, vm.failure.?.trace.len);
                    try t.expectEqual(limit - 2, vm.cursor.instruction.ip);
                }
            } else _ = try vm.execute(&.{});
            try t.expectEqual(limit, vm.steps);
            try t.expectEqual(limit >= 6, vm.initialized[0]);
            if (limit >= 6) try t.expectEqual(42, vm.globals[0].int);
        }
    }
}

const assignments = [_]I{
    .{ .op = .typst, .mode = .tagged },
    .{ .op = .store_global, .mode = .tagged },
    .{ .op = .constant, .mode = .tagged, .a = 2 },
    .{ .op = .check_module, .mode = .tagged, .a = 1 },
    .{ .op = .constant, .mode = .tagged, .a = 1, .dst = 1 },
    .{ .op = .typst, .mode = .tagged, .a = 3, .b = 1 },
    .{ .op = .store_global, .mode = .tagged, .a = 1 },
};

test "a Typst batch charges only affordable PCs after host re-entry consumes its initial headroom" {
    const code = assignments ++ [_]I{halt};
    var program = try testing.registerProgram(&.{ script(&code), Callback.body }, &.{
        .{ .string = "A" }, .{ .int = 42 }, .{ .string = "n" }, .{ .string = "B" },
    }, &.{ "first", "second" }, &.{ .text, .text });
    defer program.deinit();
    const modules = Callback.modules ++ Callback.modules;
    program.modules = &modules;
    // Two calls spend four steps after planning. At 7 and 8 only the
    // first load has executed, on either side of the module check.
    for ([_]u64{ 7, 8, 9, 10, 11, 12, std.math.maxInt(u64) }) |limit| {
        var probe: Callback = .{};
        var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .typstBatch = Callback.batch } }, .{ .instructions = limit });
        defer vm.deinit();
        probe.vm = &vm;
        vm.module_states[1] = 2;
        if (limit < 12) {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(limit - 4, vm.cursor.instruction.ip);
            try t.expectEqual(limit - 4, vm.frames.items[0].ip);
            if (limit <= 9) try t.expectEqualDeep(bc.Value{ .string = "n" }, vm.registers.values.items[0]);
            if (limit < 9)
                try t.expectEqual(.empty, vm.registers.status.items[1])
            else
                try t.expectEqualDeep(bc.Value{ .int = 42 }, vm.registers.values.items[1]);
        } else _ = try vm.execute(&.{});
        try t.expectEqual(@min(limit, 12), vm.steps);
        try t.expectEqualSlices(bool, &.{ true, limit >= 11 }, vm.initialized);
    }
}

test "a fatal batch charges intermediate loads without publishing unavailable results" {
    const code = assignments ++ [_]I{
        .{ .op = .typst, .mode = .tagged },
        .{ .op = .store_global, .mode = .tagged, .a = 2 },
        halt,
    };
    var program = try testing.registerProgram(&.{ script(&code), Callback.body }, &.{
        .{ .string = "A" }, .{ .int = 42 }, .{ .string = "n" }, .{ .string = "B" },
    }, &.{ "first", "second", "third" }, &.{ .text, .text, .text });
    defer program.deinit();
    const modules = Callback.modules ++ Callback.modules;
    program.modules = &modules;
    for (9..16) |limit| {
        var probe: Callback = .{};
        var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .typstBatch = Callback.fatalBatch } }, .{ .instructions = limit });
        defer vm.deinit();
        probe.vm = &vm;
        vm.module_states[1] = 2;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(@min(limit, 14), vm.steps);
        try t.expectEqual(@min(limit - 6, 7), vm.cursor.instruction.ip);
        try t.expectEqual(.value, vm.registers.status.items[0]);
        try t.expectEqualDeep(bc.Value{ .string = "n" }, vm.registers.values.items[0]);
        if (limit < 11)
            try t.expectEqual(.empty, vm.registers.status.items[1])
        else
            try t.expectEqualDeep(bc.Value{ .int = 42 }, vm.registers.values.items[1]);
        try t.expectEqualSlices(bool, &.{ false, false, false }, vm.initialized);
        try t.expectEqualStrings(if (limit >= 14) "fatal" else "", vm.failure.?.native_message);
    }
}

test "a reentrant Typst batch commits the completed prefix and preserves the script failure" {
    const first: bc.Span = .{ .start = 1, .end = 2 };
    const second: bc.Span = .{ .start = 3, .end = 4 };
    const inner: bc.Span = .{ .start = 5, .end = 6 };
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged },
        .{ .op = .typst, .mode = .tagged },
        .{ .op = .store_global, .mode = .tagged },
        .{ .op = .typst, .mode = .tagged },
        .{ .op = .store_global, .mode = .tagged, .a = 1 },
        halt,
    };
    var entry = script(&code);
    entry.locations = .{ .wide = &.{ .{}, .{ .span = first }, .{}, .{ .span = second } } };
    var callback = Callback.body;
    callback.locations = .{ .wide = &.{ .{}, .{ .span = inner } } };
    callback.code = &.{
        .{ .op = .constant, .mode = .tagged, .a = 1 },
        .{ .op = .call_builtin, .mode = .tagged, .a = @backingInt(@import("../../builtin.zig").Id.panic), .b = 1 },
    };
    var program = try testing.registerProgram(&.{ entry, callback }, &.{
        .{ .string = "A" }, .{ .string = "inner" },
    }, &.{ "first", "second" }, &.{ .text, .text });
    defer program.deinit();
    program.modules = &Callback.modules;
    // Five steps pay the first store but leave the second producer unpaid.
    for ([_]u64{ 5, 6, std.math.maxInt(u64) }) |limit| for ([_]bool{ false, true }) |first_ready| {
        var probe: Callback = .{ .first_ready = first_ready };
        var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .typstBatch = Callback.batch } }, .{ .instructions = limit });
        defer vm.deinit();
        probe.vm = &vm;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        const failed_pc: usize = if (first_ready) 3 else 1;
        try t.expectEqual(@min(limit, @as(u64, if (first_ready) 6 else 4)), vm.steps);
        try t.expectEqual(failed_pc, vm.cursor.instruction.ip);
        try t.expectEqual(@min(limit - 2, failed_pc + 1), vm.frames.items[0].ip);
        try t.expectEqualSlices(bool, &.{ first_ready, false }, vm.initialized);
        if (first_ready) try t.expectEqualDeep(bc.Value{ .handle = .{ .kind = .text, .index = 0 } }, vm.globals[0]);
        const detail = vm.failure.?;
        try t.expectEqualStrings("panic", detail.text());
        try t.expectEqualStrings("inner", detail.native_message);
        try t.expectEqual(2, detail.trace.len);
        try t.expectEqualStrings("callback", detail.trace[0].function);
        try t.expectEqualStrings("script", detail.trace[1].function);
        try t.expectEqual(inner, detail.trace[0].span);
        try t.expectEqual(if (first_ready) second else first, detail.trace[1].span);
    };
}
