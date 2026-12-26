//! Host callbacks and constant defaults must validate the complete input graph.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const ins = testing.ins;
const Value = bc.Value;

const modules = [_]bc.Module{.{ .name = "module", .source_text = "", .entry = 0, .exports = &.{} }};
const read_first = [_]bc.Instruction{ ins(.load_local, 0), ins(.constant, 0), ins(.index, 0), ins(.return_value, 0) };
const reader: Value = .{ .function = .{ .bytecode = 1 } };

test "callback rejects matching-owner direct arguments, bound arguments and shared context before entry" {
    var program = try testing.testProgram(&.{
        .{ .name = "script", .parameters = &.{}, .local_types = &.{}, .result = .unit, .code = &.{ins(.halt, 0)} },
        .{ .name = "read", .parameters = &.{.list}, .parameter_names = &.{"xs"}, .local_types = &.{.list}, .result = .number, .code = &read_first },
    }, &.{.{ .int = 0 }}, &.{}, &.{});
    defer program.deinit();
    program.modules = &modules;
    const Source = enum { direct, bound, context, secondary };
    for ([_]Source{ .direct, .bound, .context, .secondary }) |source| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const steps = vm.steps;
        var forged: bc.types.List.Owned = .{ .owner = vm.identity };
        defer forged.values.deinit(t.allocator);
        try forged.values.append(t.allocator, .{ .number = std.math.nan(f64) });
        const xs: Value = .{ .list = .{ .owned = &forged } };
        var captured = [_]Value{xs};
        var bound: bc.types.Function.Bound = .{ .owner = vm.identity, .target = .{ .bytecode = 1 }, .names = &.{"xs"}, .arguments = &captured };
        const partial: Value = .{ .function = .{ .bound = &bound } };
        switch (source) {
            .direct => try t.expectError(error.RuntimeFailed, vm.invokeFunction(reader, &.{xs})),
            .bound => try t.expectError(error.RuntimeFailed, vm.invokeFunction(partial, &.{})),
            .context => try t.expectError(error.RuntimeFailed, Machine.Callback.init(&vm, reader, xs)),
            .secondary => try t.expectError(error.RuntimeFailed, (try Machine.Callback.init(&vm, reader, null)).withFunction(partial)),
        }
        try t.expect(std.mem.find(u8, vm.failure.?.text(), "non-finite") != null);
        try t.expectEqual(steps, vm.steps);
        try t.expectEqual(0, vm.frames.items.len);
    }
}

test "constant defaults reject matching-owner graphs after other default expressions and before callee entry" {
    for ([_]bool{ false, true }) |staged| {
        var forged: bc.types.List.Owned = .{};
        defer forged.values.deinit(t.allocator);
        try forged.values.append(t.allocator, .{ .number = std.math.nan(f64) });
        const xs: Value = .{ .list = .{ .owned = &forged } };
        const parameters: []const bc.Type = if (staged) &.{ .list, .int } else &.{.list};
        var program = try testing.testProgram(&.{
            .{ .name = "script", .parameters = &.{}, .local_types = &.{}, .result = .unit, .code = &.{ ins(.call, 1), ins(.halt, 0) } },
            .{
                .name = "read",
                .parameters = parameters,
                .local_types = parameters,
                .defaults = if (staged) &.{ xs, null } else &.{xs},
                .default_functions = if (staged) &.{ null, 2 } else &.{},
                .result = .number,
                .code = &read_first,
            },
            .{ .name = "default", .parameters = &.{}, .local_types = &.{}, .result = .int, .code = &.{ ins(.constant, 0), ins(.return_value, 0) } },
        }, &.{.{ .int = 0 }}, &.{}, &.{});
        defer program.deinit();
        program.modules = &modules;
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        forged.owner = vm.identity;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expect(std.mem.find(u8, vm.failure.?.text(), "non-finite") != null);
        try t.expectEqual(@as(u64, if (staged) 3 else 1), vm.steps);
    }
}

test "callback reuses a borrowed context across samples without repeated graph validation" {
    var program = try testing.testProgram(&.{
        .{ .name = "script", .parameters = &.{}, .local_types = &.{}, .result = .unit, .code = &.{ins(.halt, 0)} },
        .{
            .name = "sample",
            .parameters = &.{ .number, .list },
            .local_types = &.{ .number, .list },
            .result = .number,
            .code = &.{ ins(.load_local, 0), ins(.load_local, 1), ins(.constant, 0), ins(.index, 0), ins(.add, 0), ins(.return_value, 0) },
        },
    }, &.{.{ .int = 0 }}, &.{}, &.{});
    defer program.deinit();
    program.modules = &modules;
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    var owner: bc.types.Ownership = .{};
    var context: bc.types.List.Owned = .{ .owner = &owner };
    defer context.values.deinit(t.allocator);
    try context.values.append(t.allocator, .{ .number = 1.5 });
    const callback = try Machine.Callback.init(&vm, reader, .{ .list = .{ .owned = &context } });
    try t.expectEqual(2.5, (try callback.invoke(&.{.{ .int = 1 }})).number);
    {
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        vm.gpa = failing.allocator();
        defer vm.gpa = t.allocator;
        try t.expectEqual(3.5, (try callback.invoke(&.{.{ .int = 2 }})).number);
    }
    const steps = vm.steps;
    try t.expectError(error.RuntimeFailed, callback.invoke(&.{.{ .number = std.math.inf(f64) }}));
    try t.expectEqual(steps, vm.steps);
}
