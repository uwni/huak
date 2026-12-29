//! Fixed-cost dispatch bounds and the final incomplete instruction.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;

fn script(code: []const I, extra: []const u8, sites: []bc.Location) bc.Function {
    for (sites, 0..) |*site, i| site.* = .{ .span = .{ .start = i, .end = i + 1 } };
    return .{
        .name = "script",
        .parameters = &.{},
        .local_types = &.{.any},
        .frame_len = 3,
        .result = .unit,
        .code = code,
        .extra_pcs = extra,
        .locations = .{ .wide = sites },
    };
}

test "a five-step equality charges its root at the operation and binds only after it" {
    const code = [_]I{
        .{ .op = .equal, .mode = .int, .address = .{ .left = .constant, .right = .constant, .bind = .tagged } },
        .{ .op = .store_global, .mode = .tagged },
        .{ .op = .halt, .mode = .tagged },
    };
    var sites: [6]bc.Location = undefined;
    var p = try testing.registerProgram(&.{script(&code, &.{ 0, 0, 0 }, &sites)}, &.{.{ .int = 42 }}, &.{"same"}, &.{.boolean});
    defer p.deinit();
    for ([_]usize{ 0, 1, 2, 2, 3, 4, 5 }, 0..) |site, n| {
        var vm = try Machine.init(t.allocator, &p, .{}, .{ .instructions = std.math.maxInt(u64) });
        defer vm.deinit();
        vm.steps = vm.limits.instructions - n;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(vm.limits.instructions, vm.steps);
        try t.expectEqual(site, vm.failure.?.diagnostic.span.start);
        try t.expectEqual(n >= 5, vm.registers.status.items[0] == .value);
        try t.expectEqual(n >= 6, vm.initialized[0]);
        const resume_ip: usize = if (n == 0) 0 else if (n == 6) 2 else 1;
        try t.expectEqual(resume_ip, vm.frames.items[0].ip);
    }
}

test "a partial PC still reports a paid read, tag check or arithmetic fault before exhaustion" {
    for ([_]struct { op: I.Op, rhs: u32, cost: usize, message: []const u8 }{
        .{ .op = .equal, .rhs = 3, .cost = 2, .message = "invalid bytecode constant index" },
        .{ .op = .equal, .rhs = 2, .cost = 3, .message = "invalid bytecode numeric input" },
        .{ .op = .add, .rhs = 1, .cost = 3, .message = "integer overflow" },
    }) |case| {
        const code = [_]I{
            .{ .op = case.op, .mode = .int, .b = case.rhs, .address = .{ .left = .constant, .right = .constant, .bind = .tagged } },
            .{ .op = .halt, .mode = .tagged },
        };
        var sites: [5]bc.Location = undefined;
        var p = try testing.registerProgram(&.{script(&code, &.{ 0, 0, 0 }, &sites)}, &.{
            .{ .int = std.math.maxInt(i64) }, .{ .int = 1 }, .{ .boolean = false },
        }, &.{}, &.{});
        defer p.deinit();
        for ([_]usize{ case.cost - 1, case.cost, 100 }) |n| {
            var vm = try Machine.init(t.allocator, &p, .{}, .{ .instructions = n });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(@min(n, case.cost), vm.steps);
            try t.expectEqual(case.cost - 1, vm.failure.?.diagnostic.span.start);
            try t.expectEqual(.empty, vm.registers.status.items[0]);
            if (n < case.cost)
                try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"))
            else
                try t.expectEqualStrings(case.message, vm.failure.?.text());
        }
    }
}

test "a dynamic equality and a back edge renew credit before a direct sum and its followed store" {
    const Hook = struct {
        offers: usize = 0,

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (region.start != 4 or vm.cursor.instruction.ip != 4 or vm.cursor.instruction.offset != 0 or
                vm.steps != 26 + self.offers * 9 or vm.registers.values.items[0].int != self.offers or
                vm.registers.values.items[1].int != self.offers + 1) return error.RuntimeFailed;
            self.offers += 1;
            return false;
        }
    };
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged, .address = .{ .bind = .tagged } },
        .{ .op = .constant, .mode = .tagged, .dst = 2, .a = 3 },
        .{ .op = .equal, .mode = .tagged, .a = 2, .b = 2, .address = .{ .bind = .branch }, .dst = 7 },
        .{ .op = .add, .mode = .int, .b = 1, .dst = 1, .address = .{ .left = .local, .right = .constant }, .hints = .{ .follow = .bind } },
        .{ .op = .store_local, .mode = .tagged, .b = 1 },
        .{ .op = .equal, .mode = .int, .b = 2, .dst = 3, .address = .{ .left = .local, .right = .constant, .bind = .branch } },
        .{ .op = .store_global, .mode = .tagged },
        .{ .op = .halt, .mode = .tagged },
    };
    var sites: [15]bc.Location = undefined;
    const entry = script(&code, &.{ 0, 2, 3, 3, 5, 5, 5 }, &sites);
    const items: [17]bc.Value = @splat(.unit);
    var p = try testing.registerProgram(&.{entry}, &.{
        .{ .int = 0 }, .{ .int = 1 }, .{ .int = 3 }, bc.types.listView(&items),
    }, &.{"out"}, &.{.int});
    defer p.deinit();
    p.task_regions = &.{.{ .function = 0, .start = 4, .end = 5, .tasks = &.{} }};
    // The comparison visits the root and all 17 entries. The loop
    // charges the scalar equality root at the comparison's own site.
    const loop = [_]u8{ 5, 6, 7, 8, 9, 10, 11, 11, 12 };
    const path = [_]u8{ 0, 1, 2 } ++ @as([19]u8, @splat(3)) ++ [_]u8{4} ++
        loop ++ loop ++ loop ++ [_]u8{ 13, 14 };
    for ([_]bool{ false, true }) |schedule| for (0..path.len + 1) |n| {
        var hook: Hook = .{};
        const tasks: Machine.Host.Tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } };
        var vm = try Machine.init(t.allocator, &p, .{ .tasks = if (schedule) tasks else null }, .{ .instructions = n });
        defer vm.deinit();
        if (n == path.len) {
            _ = try vm.execute(&.{});
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(path[n], vm.failure.?.diagnostic.span.start);
            if (n >= 2) try t.expect(vm.registers.values.items[0].int == storesReached(n));
        }
        try t.expectEqual(n, vm.steps);
        if (schedule) try t.expectEqual(storesReached(n + 1), hook.offers);
        try t.expectEqual(n >= path.len - 1, vm.initialized[0]);
        if (vm.initialized[0]) try t.expectEqual(3, vm.globals[0].int);
    };
}

fn storesReached(steps: usize) usize {
    // First commit at 27, then once per nine-step iteration.
    return if (steps < 27) 0 else 1 + (steps - 27) / 9;
}

test "another thread can finish both imports while this machine is entering the same module" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const Probe = struct {
        completed: Machine.Error!bool = false,

        fn execute(self: *@This(), program: *const bc.Program) void {
            self.completed = run(program);
        }

        fn run(program: *const bc.Program) Machine.Error!bool {
            var other = try Machine.init(std.heap.page_allocator, program, .{}, .{ .instructions = 12 });
            defer other.deinit();
            _ = try other.execute(&.{});
            return other.steps == 12 and other.initialized[0] and other.globals[0].boolean and
                std.mem.eql(u8, other.module_states, &.{ 2, 2 });
        }

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (try self.completed or vm.steps != 1 or region.function != 1 or vm.module_states[1] != 1) return error.RuntimeFailed;
            const thread = std.Thread.spawn(.{}, execute, .{ self, vm.program }) catch |err| return vm.taskFailure(err);
            thread.join();
            return false;
        }
    };
    var main_sites: [4]bc.Location = undefined;
    const main = script(&.{
        .{ .op = .import_module, .mode = .tagged, .a = 1 },
        .{ .op = .import_module, .mode = .tagged, .a = 1 },
        .{ .op = .check_module, .mode = .tagged, .a = 1 },
        .{ .op = .halt, .mode = .tagged },
    }, &.{}, &main_sites);
    var module_sites: [7]bc.Location = undefined;
    var module = script(&.{
        .{ .op = .equal, .mode = .int, .address = .{ .left = .constant, .right = .constant, .bind = .tagged } },
        .{ .op = .store_global, .mode = .tagged },
        .{ .op = .constant, .mode = .tagged, .dst = 1, .a = 1 },
        .{ .op = .return_value, .mode = .tagged, .b = 1 },
    }, &.{ 0, 0, 0 }, &module_sites);
    module.module = 1;
    module.name = "initializer";
    var p = try testing.registerProgram(&.{ main, module }, &.{ .{ .int = 42 }, .unit }, &.{"same"}, &.{.boolean});
    defer p.deinit();
    p.modules = &.{
        .{ .name = "main", .source_text = "main", .entry = 0, .exports = &.{} },
        .{ .name = "library", .source_text = "library", .entry = 1, .exports = &.{} },
    };
    p.task_regions = &.{.{ .function = 1, .start = 0, .end = 2, .tasks = &.{} }};
    var probe: Probe = .{};
    var vm = try Machine.init(t.allocator, &p, .{ .tasks = .{ .ptr = &probe, .vtable = &.{ .dispatch = Probe.dispatch } } }, .{ .instructions = 5 });
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expect(try probe.completed);
    try t.expectEqual(5, vm.steps);
    try t.expectEqualSlices(u8, &.{ 1, 1 }, vm.module_states);
    try t.expect(!vm.initialized[0]);
    try t.expectEqualDeep(@as([]const Machine.TraceEntry, &.{
        .{ .function = "initializer", .module = 1, .span = module_sites[3].span },
        .{ .function = "script", .module = 0, .span = main_sites[0].span },
    }), vm.failure.?.trace);
}

test "an invalid event map cannot supply a task's diagnostic span" {
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged, .address = .{ .bind = .tagged } },
        .{ .op = .constant, .mode = .tagged, .dst = 1 },
        .{ .op = .constant, .mode = .tagged, .dst = 1 },
        .{ .op = .store_global, .mode = .tagged, .b = 1 },
        .{ .op = .halt, .mode = .tagged },
    };
    var sites: [6]bc.Location = undefined;
    // The extra event belongs to PC 0. PC 2 alone looks well formed.
    var p = try testing.registerProgram(&.{script(&code, &.{3}, &sites)}, &.{.{ .int = 42 }}, &.{"g"}, &.{.int});
    defer p.deinit();
    var vm = try Machine.init(t.allocator, &p, .{}, .{});
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.executeTask(.{ .function = 0, .start = 2, .end = 3, .global = 0, .reads = &.{} }));
    try t.expectEqualStrings("invalid bytecode instruction addressing", vm.failure.?.text());
    try t.expectEqual(0, vm.failure.?.diagnostic.span.end);
    try t.expectEqual(0, vm.steps);
    try t.expect(!vm.initialized[0]);
}
