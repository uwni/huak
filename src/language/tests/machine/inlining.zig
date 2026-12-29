//! Complete leaf bodies must agree with ordinary calls at each observable prefix.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const InlineCall = @import("../../machine/InlineCall.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;

test "a complete arithmetic expression runs without creating a frame" {
    const input =
        \\fn f(x:float, y:float) -> float
        \\    (x - y) * (x + y) + 0.5
        \\end
        \\result := f(3.0, 2.0)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var p = try compiler.compile(t.allocator, input, "leaf.huak", .{ .optimize = optimize }, &diagnostic);
        defer p.deinit();
        const entry = &p.functions[p.entry];
        const call = for (entry.code) |ins| {
            if (ins.op == .call) break ins;
        } else return error.MissingCall;
        const f = &p.functions[call.a];
        var vm = try Machine.init(t.allocator, &p, .{}, .{});
        defer vm.deinit();
        try @import("../../machine/validation.zig").checkProgram(&vm);
        try @import("../../machine/function_calls.zig").enter(&vm, p.entry, .empty, .external);
        var plan: InlineCall = .{};
        for ([_]f64{ 3, 4, -2 }, 1..) |x, i| {
            vm.registers.put(call.dst, .{ .number = x });
            vm.registers.put(call.dst + 1, .{ .number = 2 });
            const args = vm.registers.values.items[call.dst..][0..2];
            try t.expect(try plan.attempt(&vm, call, args, call.dst, entry.frame_len));
            try t.expectEqual(1, vm.frames.items.len);
            try t.expectEqual(i * f.firstStep(f.code.len), vm.steps);
            try t.expectEqual((x - 2) * (x + 2) + 0.5, vm.registers.values.items[call.dst].number);
        }
    }
}

/// An unreachable invalid constant forces ordinary entry without changing
/// the program's executed instructions, type modes, charges or source map.
fn compare(p: *const bc.Program, limits: Machine.Limits, overrides: []const Machine.Override) !void {
    const constants = try t.allocator.alloc(bc.Value, p.constants.len + 1);
    defer t.allocator.free(constants);
    @memcpy(constants[0..p.constants.len], p.constants);
    constants[p.constants.len] = .{ .number = std.math.nan(f64) };
    var reference = p.*;
    reference.constants = constants;
    var ordinary = try Machine.init(t.allocator, &reference, .{}, limits);
    defer ordinary.deinit();
    var fast = try Machine.init(t.allocator, p, .{}, limits);
    defer fast.deinit();
    if (ordinary.execute(overrides)) |_| {
        _ = try fast.execute(overrides);
    } else |err| {
        try t.expectError(err, fast.execute(overrides));
        try t.expectEqualStrings(ordinary.failure.?.text(), fast.failure.?.text());
        try t.expectEqualDeep(ordinary.failure.?.trace, fast.failure.?.trace);
        try t.expectEqualDeep(ordinary.failure.?.site, fast.failure.?.site);
        try t.expectEqualDeep(ordinary.frames.items, fast.frames.items);
        try t.expectEqualSlices(@import("../../machine/RegisterFile.zig").Status, ordinary.registers.status.items, fast.registers.status.items);
    }
    try t.expectEqual(ordinary.steps, fast.steps);
    try t.expectEqualDeep(ordinary.getGlobal("result"), fast.getGlobal("result"));
}

test "inline guards preserve every budget prefix, call depth and arithmetic failure" {
    const source =
        \\param x: float = 2.0
        \\fn ratio(a:float, b:float) -> float
        \\    (a * a - b) / (a - 1.0)
        \\end
        \\result := ratio(x, 3.0)
    ;
    var diagnostic: ?compiler.Diagnostic = null;
    var p = try compiler.compile(t.allocator, source, "ratio.huak", .{}, &diagnostic);
    defer p.deinit();
    for ([_][]const u8{ "2.0", "1.0", "1e308" }) |value| {
        const overrides = [_]Machine.Override{.{ .name = "x", .value = value }};
        for (0..24) |limit| try compare(&p, .{ .instructions = limit }, &overrides);
        try compare(&p, .{ .call_depth = 1 }, &overrides);
    }
}

test "inline eligibility rejects bad registers, mismatched modes and invalid frame sizes" {
    const entry = [_]I{
        .{ .op = .constant, .mode = .tagged },
        .{ .op = .call, .mode = .tagged, .a = 1, .b = 1, .address = .{ .transfer = true } },
        .{ .op = .store_global, .mode = .tagged },
        .{ .op = .halt, .mode = .tagged },
    };
    var body = [_]I{
        .{ .op = .multiply, .mode = .float, .dst = 1 },
        .{ .op = .return_value, .mode = .tagged, .b = 1 },
    };
    var functions = [_]bc.Function{
        .{ .name = "script", .code = &entry, .parameters = &.{}, .local_types = &.{}, .frame_len = 1, .result = .unit },
        .{ .name = "leaf", .code = &body, .parameters = &.{.number}, .local_types = &.{.number}, .frame_len = 2, .result = .number },
    };
    var p = try testing.registerProgram(&functions, &.{.{ .number = 3 }}, &.{"result"}, &.{.number});
    defer p.deinit();
    try compare(&p, .{}, &.{});
    // The instruction following a completed leaf can be a task entry.
    {
        const Hook = struct {
            count: usize = 0,

            fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
                const self: *@This() = @ptrCast(@alignCast(ptr.?));
                const pc = vm.cursor.instruction;
                if (pc.function != region.function or pc.ip != region.start or vm.steps != 4) return error.RuntimeFailed;
                self.count += 1;
                return false;
            }
        };
        p.task_regions = &.{.{ .function = 0, .start = 2, .end = 3, .tasks = &.{} }};
        defer p.task_regions = &.{};
        var hook: Hook = .{};
        var vm = try Machine.init(t.allocator, &p, .{ .tasks = .{ .ptr = &hook, .vtable = &.{ .dispatch = Hook.dispatch } } }, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(1, hook.count);
        try t.expectEqual(9.0, vm.getGlobal("result").?.number);
    }
    functions[0].code = entry[0..2];
    try compare(&p, .{}, &.{});
    functions[0].code = &entry;
    body[0].b = 1;
    try compare(&p, .{}, &.{});
    body[0].b = 0;
    body[0].mode = .int;
    try compare(&p, .{}, &.{});
    body[0].mode = .float;
    body[1].b = 17;
    try compare(&p, .{}, &.{});
    body[1].b = 1;
    functions[1].frame_len = 8;
    try compare(&p, .{}, &.{});
}
