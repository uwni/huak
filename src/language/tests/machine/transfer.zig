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
            .{ .op = .call, .mode = .tagged, .dst = 1, .a = 1, .b = 2, .address = .{ .transfer = transfer } },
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
        .{ .op = .call, .mode = .tagged, .a = 1, .b = 3, .address = .{ .transfer = true } },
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
    var program = try testing.registerProgram(&.{
        script(&.{
            .{ .op = .constant, .mode = .tagged },
            .{ .op = .constant, .mode = .tagged, .dst = 1 },
            .{ .op = .load_global, .mode = .tagged, .dst = 2 },
            .{ .op = .call, .mode = .tagged, .dst = 1, .a = 1, .b = 2, .address = .{ .transfer = true } },
            halt,
        }, 3),
        .{
            .name = "second",
            .parameters = &.{ .number, .number },
            .local_types = &.{ .number, .number },
            .frame_len = 3,
            .result = .number,
            .code = &.{.{ .op = .return_value, .mode = .tagged, .b = 1 }},
        },
    }, &.{.{ .int = 5 }}, &.{"input"}, &.{.number});
    defer program.deinit();
    const bad = [_]Value{ .{ .number = std.math.nan(f64) }, .{ .quantity = .{ .value = std.math.inf(f64), .dimension = .scalar } }, .omitted };
    for (bad, [_][]const u8{
        "arithmetic produced a non-finite value",
        "arithmetic produced a non-finite quantity",
        "expected number, received unit",
    }) |invalid, expected| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = invalid;
        vm.initialized[0] = true;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(4, vm.steps);
        try t.expectEqualStrings(expected, vm.failure.?.text());
        try t.expectEqualDeep(Machine.Cursor{ .instruction = .{ .function = 0, .ip = 3 } }, vm.failure.?.site);
        try t.expectEqual(1, vm.failure.?.trace.len);
        try t.expectEqual(3, vm.registers.values.items.len);
        try t.expectEqual(3, vm.registers.status.items.len);
        try t.expectEqual(5, vm.registers.values.items[0].int);
        try t.expectEqual(.value, vm.registers.status.items[0]);
        for (vm.registers.status.items[1..]) |s| try t.expectEqual(.empty, s);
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

test "binding groups publish each fixed slot at its charged prefix and reject invalid windows" {
    var code = [_]I{
        .{ .op = .constant, .mode = .tagged, .dst = 3 },
        .{ .op = .constant, .mode = .tagged, .dst = 4 },
        .{ .op = .load_global, .mode = .tagged, .dst = 5 },
        .{ .op = .bind_parameters, .mode = .tagged, .dst = 3, .b = 3 },
        halt,
    };
    var f = script(&code, 6);
    f.local_types = &.{ .int, .number, .list };
    var program = try testing.registerProgram((&f)[0..1], &.{.{ .int = 7 }}, &.{"z"}, &.{.any});
    defer program.deinit();
    program.bindings = &.{.{ .kind = .number, .fixed = .{ .base = 0, .len = 2 } }};
    const regs = try f.validateOperands(&program, 3);
    try t.expectEqual(5, code[3].linkedCost(&program, 3, 4).?.exact);
    try t.expectEqual(I.Window{ .base = 0, .len = 3 }, regs.updates);
    try t.expectEqual(I.Window{ .base = 3, .len = 3 }, regs.writable_inputs.?);
    for ([_]bool{ false, true }) |invalid| for (3..9) |limit| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
        defer vm.deinit();
        vm.initialized[0] = true;
        vm.globals[0] = if (invalid) .{ .number = std.math.inf(f64) } else .{ .string = "bad" };
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        const step = if (invalid) @min(limit, 4) else limit;
        try t.expectEqual(step, vm.steps);
        try t.expectEqual(3, vm.cursor.instruction.ip);
        try t.expectEqual(step >= 6, vm.registers.status.items[0] == .value);
        try t.expectEqual(step >= 7, vm.registers.status.items[1] == .value);
        if (step >= 7) try t.expectEqual(7.0, vm.registers.values.items[1].number);
        try t.expectEqual(.empty, vm.registers.status.items[2]);
        if (invalid and step == 4)
            try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text())
        else if (step == 8)
            try t.expectEqualStrings("expected number, received string", vm.failure.?.text())
        else
            try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
    };
    code[3].dst = 2;
    try t.expectError(error.InvalidRegister, f.validateOperands(&program, 3));
    code[3].dst = 3;
    code[3].b = 1;
    try t.expectError(error.InvalidBinding, f.validateOperands(&program, 3));
    code[3].a = 1;
    try t.expectError(error.InvalidBinding, f.validateOperands(&program, 3));
}

test "result checks complete paid branches and returns at the exact limit" {
    const bodies = [_][]const u8{ "if flag then z else 1 end", "if not flag then 1 else z end", "read()", "as_float() do z end" };
    for (bodies) |body| for ([_]bool{ false, true }) |optimize| {
        const input = try std.mem.concat(t.allocator, u8, &.{
            "expand_block as_float()->float; ...; end; fn read()->any; z; end; z:any:=\"bad\"; flag:=true; ",
            "answer:=as_float() do ",
            body,
            " end",
        });
        defer t.allocator.free(input);
        var diagnostic: ?bc.source.Diagnostic = null;
        var program = try @import("../../compiler.zig").compile(t.allocator, input, "completion.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("expected number, received string", vm.failure.?.text());
        const site = vm.failure.?.diagnostic.span;
        try t.expect(std.mem.startsWith(u8, input[site.start..site.end], "as_float()"));
        var limited = try Machine.init(t.allocator, &program, .{}, .{ .instructions = vm.steps });
        defer limited.deinit();
        try t.expectError(error.RuntimeFailed, limited.execute(&.{}));
        try t.expectEqual(vm.steps, limited.steps);
        try t.expectEqual(site, limited.failure.?.diagnostic.span);
        try t.expectEqualStrings(vm.failure.?.text(), limited.failure.?.text());
    };
}

test "result checks cannot enter frames, task regions or backward branches" {
    const finish: I = .{ .op = .finish_result, .mode = .tagged };
    try t.expectEqual(0, finish.cost(1, 2).?.exact);
    const load: I = .{ .op = .constant, .mode = .tagged };
    const store: I = .{ .op = .store_global, .mode = .tagged };
    const entry = script(&.{ finish, halt }, 1);
    try t.expect(!entry.validSteps());
    const loop = script(&.{ load, finish, .{ .op = .jump, .mode = .tagged, .a = 1 } }, 1);
    try t.expect(!loop.validSteps());
    var code = [_]I{ load, finish, .{ .op = .equal, .mode = .tagged, .address = .{ .bind = .branch } } };
    var direct = script(&code, 1);
    direct.extra_pcs = &.{2};
    direct.locations = .{ .wide = &.{ .{}, .{}, .{}, .{} } };
    try t.expect(direct.validSteps());
    code[2].dst = 1;
    try t.expect(!direct.validSteps());
    const f = script(&.{ load, finish, store, halt }, 1);
    var program = try testing.registerProgram(&.{f}, &.{.{ .int = 3 }}, &.{"x"}, &.{.number});
    defer program.deinit();
    program.bindings = &.{.{ .kind = .number }};
    const task: bc.Task = .{ .function = 0, .start = 1, .end = 2, .global = 0, .reads = &.{} };
    try t.expect(!task.valid(&program));
}

test "result checks validate discarded borrowed graphs even with matching annotations" {
    for ([_][]const u8{ "any", "list" }) |kind| for ([_]bool{ false, true }) |optimize| {
        const source = try t.allocator.print("expand_block take()->{s}; ...; end; take() do z end; z:{s}:=[]", .{ kind, kind });
        defer t.allocator.free(source);
        var diagnostic: ?bc.source.Diagnostic = null;
        var program = try @import("../../compiler.zig").compile(t.allocator, source, "borrowed.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = bc.types.listView(&.{.{ .number = std.math.inf(f64) }});
        vm.initialized[0] = true;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
        const span = vm.failure.?.diagnostic.span;
        try t.expectEqualStrings("take() do z end", source[span.start..span.end]);
    };
}

test "result checks retain the budget of folded scalar values and the cost of task entries" {
    const source =
        \\expand_block checked()->float; ...; end
        \\expand_block picture_value()->object; ...; end
        \\fn make(x:int)->picture; picture(x*1pt,2pt); end
        \\n:=checked() do 1.0 + 2.0 end + 2.0
        \\a:=picture_value() do make(1) end
        \\b:=picture_value() do make(2) end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?bc.source.Diagnostic = null;
        var program = try @import("../../compiler.zig").compile(t.allocator, source, "pictures.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        try t.expectEqual(1, program.task_regions.len);
        const region = program.task_regions[0];
        const function = program.functions[region.function];
        var prefix: u32 = 0;
        for (function.code[0..region.start]) |ins| prefix += ins.baseCost();
        try t.expectEqual(if (optimize) @as(u32, 2) else 6, prefix);
        try t.expectEqual(6, region.minimumSteps(&program));
        for (region.tasks) |task| try t.expect(task.valid(&program));
    }
}
