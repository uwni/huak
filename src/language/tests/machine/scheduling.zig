//! Scheduler handoff must preserve both the paid prefix and the first failure.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");

fn twoAssignments() !bc.Program {
    const entry: bc.Function = .{
        .name = "script",
        .parameters = &.{},
        .local_types = &.{},
        .frame_len = 2,
        .result = .unit,
        .code = &.{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .store_global, .mode = .tagged },
            .{ .op = .constant, .mode = .tagged, .a = 1 },
            .{ .op = .store_global, .mode = .tagged },
            .{ .op = .halt, .mode = .tagged },
        },
    };
    var program = try testing.registerProgram(&.{entry}, &.{ .{ .int = 17 }, .{ .int = 42 } }, &.{"x"}, &.{.int});
    program.task_regions = &.{.{ .function = 0, .start = 2, .end = 4, .tasks = &.{} }};
    return program;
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
    var program = try twoAssignments();
    defer program.deinit();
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

test "a comparison can jump over a task to a second offer before paying for its first instruction" {
    const Hook = struct {
        offered: ?u32 = null,

        fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (self.offered != null or vm.steps != 4 or vm.cursor.instruction.offset != 0) return error.RuntimeFailed;
            self.offered = region.start;
            return false;
        }
    };
    for ([_]bc.Instruction.Mode{ .int, .tagged }) |mode| for ([_]i64{ 0, 2 }) |n| {
        var program = try twoAssignments();
        defer program.deinit();
        var entry = program.functions[0];
        const code = [_]bc.Instruction{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .constant, .mode = .tagged, .dst = 1, .a = 1 },
            .{ .op = .less, .mode = mode, .dst = 5, .b = 1, .address = .{ .bind = .branch } },
        } ++ entry.code[0..5].*;
        entry.code = &code;
        entry.first_steps = &.{ 0, 1, 2, 4, 5, 6, 7, 8 };
        entry.locations = .{ .wide = &@as([9]bc.Location, @splat(.{})) };
        program.functions = &.{entry};
        program.constants = &.{ .{ .int = n }, .{ .int = 1 } };
        program.task_regions = &.{
            .{ .function = 0, .start = 3, .end = 5, .tasks = &.{} },
            .{ .function = 0, .start = 5, .end = 7, .tasks = &.{} },
        };
        var hook: Hook = .{};
        var vm = try Machine.init(t.allocator, &program, .{ .tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } } }, .{ .instructions = 4 });
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        const expected: u32 = if (n == 0) 3 else 5;
        try t.expectEqual(expected, hook.offered.?);
        try t.expectEqual(expected, vm.cursor.instruction.ip);
        try t.expectEqual(n, vm.registers.values.items[0].int);
        try t.expectEqual(1, vm.registers.values.items[1].int);
        try t.expectEqual(4, vm.steps);
    };
}

/// A hook can decline an offer only while the coordinator is healthy.
const DecliningHook = struct {
    child: ?*const Machine,
    failing: *t.FailingAllocator,
    caught: ?Machine.Error = null,

    fn dispatch(ptr: ?*anyopaque, vm: *Machine, _: *const bc.TaskRegion) Machine.Error!bool {
        const self: *@This() = @ptrCast(@alignCast(ptr.?));
        if (self.child) |child| {
            self.failing.fail_index = self.failing.alloc_index;
            defer self.failing.fail_index = std.math.maxInt(usize);
            vm.copyTaskFailure(child) catch |err| {
                self.caught = err;
            };
        } else self.caught = vm.taskFailure(error.OutOfMemory);
        return false;
    }
};

fn expectStopped(program: *const bc.Program, child: ?*const Machine) !void {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var hook: DecliningHook = .{ .child = child, .failing = &failing };
    const tasks: Machine.Host.Tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = DecliningHook.dispatch } };
    var vm = try Machine.init(failing.allocator(), program, .{ .tasks = tasks }, .{});
    defer vm.deinit();
    try t.expectError(error.OutOfMemory, vm.execute(&.{}));
    try t.expect(hook.caught.? == error.OutOfMemory);
    try t.expectError(error.OutOfMemory, vm.run(null));
    try t.expectEqual(2, vm.steps);
    try t.expectEqual(17, vm.getGlobalAt(0).?.int);
    try t.expect(vm.failure == null);
}

test "declining task hook cannot hide a scheduler allocation failure" {
    var program = try twoAssignments();
    defer program.deinit();
    try expectStopped(&program, null);
}

test "declining task hook cannot hide failure to copy a worker diagnostic" {
    var program = try twoAssignments();
    defer program.deinit();
    const message = try t.allocator.alloc(u8, std.heap.pageSize());
    defer t.allocator.free(message);
    @memset(message, 'x');
    var child = try Machine.init(t.allocator, &program, .{}, .{});
    defer child.deinit();
    const panic: bc.Value = .{ .function = .{ .native = @backingInt(@import("../../builtin.zig").Id.panic) } };
    try t.expectError(error.RuntimeFailed, child.invokeFunction(panic, &.{.{ .string = message }}));
    try t.expectEqualStrings(message, child.failure.?.native_message);
    try expectStopped(&program, &child);
}
