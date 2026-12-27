//! Call-frame overlap, unallocated expression code and public register layouts.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const builtin = @import("../../builtin.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const I = bc.Instruction;
const Value = bc.Value;
const halt: I = .{ .op = .halt, .mode = .tagged };
const modules = [_]bc.Module{.{ .name = "module", .source_text = "", .entry = 0, .exports = &.{} }};

fn script(code: []const I, size: u32) bc.Function {
    return .{ .name = "script", .code = code, .frame_len = size, .parameters = &.{}, .result = .unit, .local_types = &.{} };
}

test "direct calls transfer only the consumed suffix, across recursion and relocation" {
    const Probe = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, args: []const Value, machine: ?*Machine) !Value {
            try t.expectEqual(.print, id);
            try t.expectEqual(0, args[0].int);
            const vm = machine.?;
            const frames = vm.frames.items;
            try t.expectEqual(42, frames.len);
            try t.expectEqual(0, frames[1].base);
            for (frames[2..], 1..) |frame, i| try t.expectEqual(i * 2, frame.base);
            try t.expectEqual(80 + vm.program.functions[frames[41].function].frame_len, vm.registers.values.items.len);
            return .unit;
        }
    };
    const input =
        \\fn descend(n:int) -> int
        \\    if n == 0 then print(n); return 0 end
        \\    1 + descend(n - 1)
        \\end
        \\result := descend(40)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?bc.source.Diagnostic = null;
        var program = try @import("../../compiler.zig").compile(t.allocator, input, "descend.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .callBuiltin = Probe.call } }, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(40, vm.getGlobal("result").?.int);
        try t.expectEqual(0, vm.registers.status.items.len);
    }
}

test "a register call preserves live arguments or explicitly discards the entire suffix" {
    for ([_]bool{ false, true }) |transfer| for ([_]u32{ 2, 4 }) |read| {
        const entry = [_]I{
            .{ .op = .constant, .mode = .tagged, .dst = 0 },
            .{ .op = .constant, .mode = .tagged, .dst = 4 },
            .{ .op = .constant, .mode = .tagged, .dst = 1 },
            .{ .op = .constant, .mode = .tagged, .dst = 2 },
            .{ .op = .call, .mode = .tagged, .dst = 1, .a = 1, .b = 2, .transfer = transfer },
            .{ .op = .add, .mode = .int, .a = 0, .b = 1, .dst = 0 },
            .{ .op = .store_global, .mode = .tagged, .b = 0 },
            .{ .op = .store_global, .mode = .tagged, .a = 1, .b = read },
            halt,
        };
        const regs = try entry[4].registers(5);
        try t.expectEqual(if (transfer) @as(u32, 3) else 0, regs.discard.len);
        var program = try testing.registerProgram(&.{
            script(&entry, 5),
            .{
                .name = "rest",
                .parameters = &.{ .int, .list },
                .local_types = &.{ .int, .list },
                .variadic = .number,
                .result = .int,
                .frame_len = 2,
                .code = &.{.{ .op = .return_value, .mode = .tagged }},
            },
        }, &.{.{ .int = 5 }}, &.{ "sum", "later" }, &.{ .int, .int });
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        if (transfer) {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqualStrings("register is used before initialization", vm.failure.?.text());
            try t.expectEqual(9, vm.steps);
            try t.expectEqual(5, vm.registers.values.items.len);
        } else {
            _ = try vm.execute(&.{});
            try t.expectEqual(5, vm.getGlobal("later").?.int);
        }
        try t.expectEqual(10, vm.getGlobal("sum").?.int);
    };
}

test "a transferred variadic tail cannot initialize callee temporaries" {
    const code = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 0 },
        .{ .op = .constant, .mode = .tagged, .dst = 1 },
        .{ .op = .constant, .mode = .tagged, .dst = 2 },
        .{ .op = .call, .mode = .tagged, .a = 1, .b = 3, .transfer = true },
        halt,
    };
    var program = try testing.registerProgram(&.{
        script(&code, 3),
        .{
            .name = "rest",
            .parameters = &.{.list},
            .local_types = &.{.list},
            .variadic = .int,
            .frame_len = 2,
            .result = .int,
            .code = &.{.{ .op = .return_value, .mode = .tagged, .b = 1 }},
        },
    }, &.{.{ .int = 5 }}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqual(5, vm.steps);
    try t.expectEqualStrings("register is used before initialization", vm.failure.?.text());
}

test "transferred calls reject nonfinite preloaded arguments at the call site" {
    var program = try testing.testProgram(&.{
        script(&.{ .{ .op = .load_global }, .{ .op = .call, .a = 1, .b = 1 }, .{ .op = .halt } }, 0),
        .{
            .name = "id",
            .parameters = &.{.number},
            .local_types = &.{.number},
            .result = .number,
            .code = &.{ .{ .op = .load_local }, .{ .op = .return_value } },
        },
    }, &.{}, &.{"input"}, &.{.number});
    defer program.deinit();
    try t.expect(program.functions[0].code[1].transfer);
    for ([_]Value{ .{ .number = std.math.nan(f64) }, .{ .quantity = .{ .value = std.math.inf(f64), .dimension = .scalar } }, .omitted }) |invalid| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = invalid;
        vm.initialized[0] = true;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(2, vm.steps);
        try t.expectEqual(1, vm.failure.?.trace.len);
        try t.expectEqual(1, vm.registers.values.items.len);
    }
}

test "scalar adapters use the actual host and validate both sides at the charged call" {
    const Probe = struct {
        called: bool = false,
        result: ?Value = .{ .int = 123 },

        fn call(ctx: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, args: []const Value, _: ?*Machine) !Value {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.called = true;
            try t.expectEqual(.cos, id);
            try t.expectEqual(1, args.len);
            try t.expectEqual(2.5, args[0].quantity.value);
            try t.expect(args[0].quantity.dimension.eql(.rotation));
            return self.result orelse error.HostRejected;
        }
        fn message(_: ?*anyopaque) []const u8 {
            return "host refusal";
        }
    };
    const location: bc.Span = .{ .start = 17, .end = 23 };
    const cos = @backingInt(builtin.Id.cos);
    const ordinary: Value = .{ .number = 2.5 };
    const cases = [_]struct {
        arg: Value = ordinary,
        result: ?Value = .{ .int = 123 },
        id: u32 = cos,
        count: u32 = 1,
        called: bool = false,
        failure: ?[]const u8 = null,
    }{
        .{ .called = true },
        .{ .called = true, .arg = .{ .quantity = .{ .value = 2.5, .dimension = .scalar } } },
        .{ .called = true, .arg = .{ .quantity = .{ .value = 2.5, .dimension = .rotation } } },
        .{ .arg = .omitted, .failure = "expected angle" },
        .{ .arg = .{ .string = "2.5" }, .failure = "expected angle" },
        .{ .arg = .{ .number = std.math.nan(f64) }, .failure = "non-finite" },
        .{ .id = std.math.maxInt(u32), .failure = "invalid bytecode builtin" },
        .{ .count = 0, .failure = "invalid argument count" },
        .{ .called = true, .result = .{ .number = std.math.inf(f64) }, .failure = "non-finite" },
        .{ .called = true, .result = .{ .quantity = .{ .value = std.math.nan(f64), .dimension = .scalar } }, .failure = "non-finite" },
        .{ .called = true, .result = .omitted, .failure = "omitted argument marker" },
        .{ .called = true, .result = .{ .boolean = true }, .failure = "expected number" },
        .{ .called = true, .result = null, .failure = "HostRejected" },
    };
    for (cases) |case| {
        var entry = script(&.{
            .{ .op = .load_global, .mode = .tagged },
            .{ .op = .call_builtin, .mode = .tagged, .a = case.id, .b = case.count },
            .{ .op = .store_global, .mode = .tagged, .a = 1 },
            halt,
        }, 1);
        entry.locations = .{ .wide = &.{ .{}, .{ .span = location } } };
        var program = try testing.registerProgram(&.{entry}, &.{}, &.{ "arg", "result" }, &.{ .any, .any });
        defer program.deinit();
        var probe: Probe = .{ .result = case.result };
        var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .callBuiltin = Probe.call, .errorMessage = Probe.message } }, .{});
        defer vm.deinit();
        vm.globals[0] = case.arg;
        vm.initialized[0] = true;
        if (case.failure) |message| {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(2, vm.steps);
            try t.expectEqualDeep(location, vm.failure.?.diagnostic.span);
            try t.expect(std.mem.find(u8, vm.failure.?.text(), message) != null);
            if (case.result == null) try t.expectEqualStrings("host refusal", vm.failure.?.native_message);
        } else {
            _ = try vm.execute(&.{});
            try t.expectEqual(123.0, vm.getGlobal("result").?.number);
        }
        try t.expectEqual(case.called, probe.called);
    }
}

test "native argument conversions keep later caller operands intact" {
    const Probe = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, args: []const Value, _: ?*Machine) !Value {
            switch (id) {
                .pow => {
                    try t.expectEqual(3.0, args[1].number);
                    return .{ .number = 27 };
                },
                .rgb => {
                    for (args) |arg| try t.expectEqual(3.0, arg.number);
                    return .{ .handle = .{ .kind = .color, .index = 0 } };
                },
                else => return error.UnexpectedCall,
            }
        }
    };
    for ([_]builtin.Id{ .pow, .rgb }) |id| {
        var program = try testing.registerProgram(&.{script(&.{
            .{ .op = .constant, .mode = .tagged, .dst = 0 },
            .{ .op = .constant, .mode = .tagged, .dst = 1 },
            .{ .op = .constant, .mode = .tagged, .dst = 2 },
            .{ .op = .call_builtin, .mode = .tagged, .a = @backingInt(id), .b = @intCast(builtin.signature(id).minimum) },
            .{ .op = .store_global, .mode = .tagged, .b = 1 },
            halt,
        }, 3)}, &.{.{ .int = 3 }}, &.{"preserved"}, &.{.int});
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .callBuiltin = Probe.call } }, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(3, vm.getGlobal("preserved").?.int);
    }
}
