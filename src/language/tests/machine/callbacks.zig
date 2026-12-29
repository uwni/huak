//! Host callbacks, validation of incoming graphs and script failures.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const builtin = @import("../../builtin.zig");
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

/// The host deliberately catches a nested panic and returns a well-typed
/// result. The outer instruction must stop before it publishes that value.
const CatchingHost = struct {
    vm: *Machine = undefined,
    caught: usize = 0,
    batched: bool = false,
    path: Path,

    const Path = enum { binary, negate, field, builtin_call, text, module, metrics, batch, accept, decline };
    const callback: Value = .{ .function = .{ .bytecode = 1 } };
    const text_value: Value = .{ .handle = .{ .kind = .text, .index = 0 } };
    const vtable: Machine.Host.VTable = .{
        .binary = binary,
        .field = field,
        .callBuiltin = call,
        .typst = text,
        .typstModule = makeModule,
        .typstMetrics = metrics,
        .typstBatch = batch,
    };

    fn swallow(ptr: ?*anyopaque) *CatchingHost {
        const self: *CatchingHost = @ptrCast(@alignCast(ptr.?));
        _ = self.vm.invokeFunction(callback, &.{}) catch |err| {
            if (err == error.RuntimeFailed) self.caught += 1;
            return self;
        };
        return self;
    }

    fn binary(ptr: ?*anyopaque, _: std.mem.Allocator, _: bc.Op, _: Value, _: Value) !Value {
        _ = swallow(ptr);
        return .{ .int = 11 };
    }

    fn field(ptr: ?*anyopaque, _: std.mem.Allocator, _: Value, _: []const u8) !Value {
        _ = swallow(ptr);
        return .{ .int = 11 };
    }

    fn call(ptr: ?*anyopaque, _: std.mem.Allocator, _: builtin.Id, _: []const Value, _: ?*Machine) !Value {
        _ = swallow(ptr);
        return .{ .number = 2 };
    }

    fn text(ptr: ?*anyopaque, _: std.mem.Allocator, _: Machine.TypstRequest) !Value {
        _ = swallow(ptr);
        return text_value;
    }

    fn makeModule(ptr: ?*anyopaque, _: std.mem.Allocator, _: Machine.TypstModule) !Value {
        _ = swallow(ptr);
        return .{ .handle = .{ .kind = .typst_module, .index = 0 } };
    }

    fn metrics(ptr: ?*anyopaque, _: std.mem.Allocator, _: []const Machine.TypstShow) !Value {
        _ = swallow(ptr);
        return .{ .handle = .{ .kind = .font_metrics, .index = 0 } };
    }

    fn batch(ptr: ?*anyopaque, _: std.mem.Allocator, _: []const Machine.TypstRequest, out: []Value, diagnostic: *Machine.TypstBatchDiagnostic) !void {
        // Even if the host tracked its progress, success supplies no
        // failure index or contractual prefix for a swallowed panic.
        out[0] = text_value;
        diagnostic.completed = 1;
        const self = swallow(ptr);
        self.batched = true;
        @memset(out[1..], text_value);
    }

    fn dispatch(ptr: ?*anyopaque, vm: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
        const self = swallow(ptr);
        if (self.path == .decline) return false;
        vm.frames.items[0].ip = region.end;
        return true;
    }
};

test "host success cannot hide a callback panic or resume a failed script" {
    const I = bc.Instruction;
    const outer: bc.Span = .{ .start = 1, .end = 2 };
    const inner: bc.Span = .{ .start = 3, .end = 4 };
    const callback: bc.Function = .{
        .name = "inner",
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
        .frame_len = 1,
        .code = &.{
            .{ .op = .constant, .mode = .tagged, .a = 2 },
            .{ .op = .call_builtin, .mode = .tagged, .a = @backingInt(builtin.Id.panic), .b = 1 },
        },
        .locations = .{ .wide = &.{ .{}, .{ .span = inner } } },
    };
    for (std.enums.values(CatchingHost.Path)) |path| {
        const scheduled = path == .accept or path == .decline;
        const batched = path == .batch;
        const input: Value = switch (path) {
            .binary, .negate, .field => .{ .handle = .{ .kind = .expr, .index = 0 } },
            .builtin_call => .{ .number = 4 },
            else => .{ .string = "name" },
        };
        const operation: I = switch (path) {
            .binary => .{ .op = .add, .mode = .tagged },
            .negate => .{ .op = .negate, .mode = .tagged },
            .field => .{ .op = .field, .mode = .tagged, .a = 1 },
            .builtin_call => .{ .op = .call_builtin, .mode = .tagged, .a = @backingInt(builtin.Id.sqrt), .b = 1 },
            .text, .batch => .{ .op = .typst, .mode = .tagged, .a = 1 },
            .module => .{ .op = .typst_module, .mode = .tagged, .a = 1 },
            .metrics => .{ .op = .typst_metrics, .mode = .tagged },
            .accept, .decline => .{ .op = .constant, .mode = .tagged, .a = 1 },
        };
        const code = [_]I{
            .{ .op = .constant, .mode = .tagged },
            operation,
            .{ .op = .store_global, .mode = .tagged },
            if (batched) operation else .{ .op = .constant, .mode = .tagged },
            .{ .op = .store_global, .mode = .tagged, .a = 1 },
            .{ .op = .halt, .mode = .tagged },
        };
        const entry: bc.Function = .{
            .name = "outer",
            .parameters = &.{},
            .result = .unit,
            .local_types = &.{},
            .frame_len = 1,
            .code = &code,
            .locations = .{ .wide = &.{ .{}, .{ .span = outer } } },
        };
        const types: []const bc.Type = if (batched) &.{ .text, .text } else &.{ .any, .any };
        var program = try testing.registerProgram(&.{ entry, callback }, &.{ input, .{ .string = "source" }, .{ .string = "first" } }, &.{ "result", "after" }, types);
        defer program.deinit();
        program.modules = &modules;
        var probe: CatchingHost = .{ .path = path };
        var host: Machine.Host = .{ .ptr = &probe, .vtable = &CatchingHost.vtable };
        if (scheduled) {
            program.task_regions = &.{.{ .function = 0, .start = 1, .end = 3, .tasks = &.{} }};
            host.tasks = .{ .ptr = &probe, .vtable = &.{ .dispatch = CatchingHost.dispatch } };
        }
        var vm = try Machine.init(t.allocator, &program, host, .{});
        defer vm.deinit();
        probe.vm = &vm;
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(1, probe.caught);
        try t.expectEqual(batched, probe.batched);
        // A task hook runs before its entry is charged. Its nested work
        // remains paid even when the hook declines the offer.
        const paid: u64 = if (scheduled) 3 else 4;
        try t.expectEqual(paid, vm.steps);
        try t.expectEqual(1, vm.cursor.instruction.ip);
        try t.expectEqualSlices(bool, &.{ false, false }, vm.initialized);
        try t.expectEqualDeep(input, vm.registers.values.items[0]);
        // Native callback targets may run without a bytecode frame.
        const retry: Value = .{ .function = .{ .native = @backingInt(builtin.Id.panic) } };
        try t.expectError(error.RuntimeFailed, vm.invokeFunction(retry, &.{.{ .string = "second" }}));
        try t.expectError(error.RuntimeFailed, vm.valuesEqual(.unit, .unit));
        try t.expectError(error.RuntimeFailed, vm.run(null));
        try t.expectEqual(paid, vm.steps);
        const detail = vm.failure.?;
        try t.expectEqualStrings("panic", detail.text());
        try t.expectEqualStrings("first", detail.native_message);
        try t.expectEqual(inner, detail.diagnostic.span);
        try t.expectEqual(2, detail.trace.len);
        try t.expectEqual(inner, detail.trace[0].span);
        try t.expectEqual(outer, detail.trace[1].span);
    }
}

test "fetching the native diagnostic cannot reenter and replace the original failure" {
    const Host = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, _: builtin.Id, _: []const Value, _: ?*Machine) !Value {
            return error.HostRejected;
        }

        fn message(ptr: ?*anyopaque) []const u8 {
            const vm: *Machine = @ptrCast(@alignCast(ptr.?));
            const callback: Value = .{ .function = .{ .native = @backingInt(builtin.Id.panic) } };
            _ = vm.invokeFunction(callback, &.{.{ .string = "second" }}) catch return "first";
            return "unexpected success";
        }
    };
    var program = try testing.testProgram(&.{.{
        .name = "script",
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
        .code = &.{ ins(.constant, 0), .{ .op = .call_builtin, .a = @backingInt(builtin.Id.sqrt), .b = 1 }, ins(.halt, 0) },
    }}, &.{.{ .number = 4 }}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .callBuiltin = Host.call, .errorMessage = Host.message } }, .{});
    defer vm.deinit();
    vm.host.ptr = &vm;
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    try t.expectEqualStrings("native operation failed: HostRejected", vm.failure.?.text());
    try t.expectEqualStrings("first", vm.failure.?.native_message);
}

const OomHost = struct {
    const Target = enum { native, script, argument, equality, diagnostic };
    vm: *Machine = undefined,
    target: Target,
    failing: *t.FailingAllocator,
    message: []const u8,
    caught: ?Machine.Error = null,

    fn call(_: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, _: []const Value, _: ?*Machine) !Value {
        try t.expectEqual(builtin.Id.sqrt, id);
        return error.OutOfMemory;
    }

    fn field(ptr: ?*anyopaque, _: std.mem.Allocator, _: Value, _: []const u8) !Value {
        const self: *@This() = @ptrCast(@alignCast(ptr.?));
        // Fail the first allocation in external validation or panic capture.
        // Restore the allocator before returning a valid substitute result.
        if (self.target != .native and self.target != .script)
            self.failing.fail_index = self.failing.alloc_index;
        defer self.failing.fail_index = std.math.maxInt(usize);
        const result: Machine.Error!Value = switch (self.target) {
            .native => self.vm.invokeFunction(.{ .function = .{ .native = @backingInt(builtin.Id.sqrt) } }, &.{.{ .number = 4 }}),
            .script => self.vm.invokeFunction(.{ .function = .{ .bytecode = 1 } }, &.{}),
            .argument => self.vm.invokeFunction(.{ .function = .{ .native = @backingInt(builtin.Id.len) } }, &.{bc.types.listView(&.{.{ .int = 1 }})}),
            .equality => blk: {
                const items = bc.types.listView(&.{.{ .int = 1 }});
                const equal = self.vm.valuesEqual(items, items) catch |err| break :blk err;
                break :blk .{ .boolean = equal };
            },
            .diagnostic => self.vm.invokeFunction(.{ .function = .{ .native = @backingInt(builtin.Id.panic) } }, &.{.{ .string = self.message }}),
        };
        _ = result catch |err| {
            self.caught = err;
            return .{ .int = 11 };
        };
        return error.ExpectedCallbackFailure;
    }
};

fn expectCallbackOom(target: OomHost.Target) !void {
    const input: Value = .{ .handle = .{ .kind = .expr, .index = 0 } };
    var program = try testing.testProgram(&.{
        .{ .name = "outer", .parameters = &.{}, .local_types = &.{}, .result = .unit, .code = &.{
            ins(.constant, 0), ins(.field, 1), ins(.store_global, 0), ins(.halt, 0),
        } },
        .{ .name = "inner", .parameters = &.{}, .local_types = &.{}, .result = .number, .code = &.{
            ins(.constant, 2), .{ .op = .call_builtin, .a = @backingInt(builtin.Id.sqrt), .b = 1 }, ins(.return_value, 0),
        } },
    }, &.{ input, .{ .string = "field" }, .{ .number = 4 } }, &.{"out"}, &.{.int});
    defer program.deinit();
    program.modules = &modules;
    // The message needs a fresh allocation even if the trace fits in the arena.
    const message = try t.allocator.alloc(u8, std.heap.pageSize());
    defer t.allocator.free(message);
    @memset(message, 'x');
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var probe: OomHost = .{ .target = target, .failing = &failing, .message = message };
    var vm = try Machine.init(failing.allocator(), &program, .{ .ptr = &probe, .vtable = &.{ .field = OomHost.field, .callBuiltin = OomHost.call } }, .{});
    defer vm.deinit();
    probe.vm = &vm;
    try t.expectError(error.OutOfMemory, vm.execute(&.{}));
    try t.expect(probe.caught.? == error.OutOfMemory);
    try t.expectEqual(target == .diagnostic, vm.failure != null);
    if (vm.failure) |*detail| try t.expectEqualStrings("panic", detail.text());
    try t.expectError(error.OutOfMemory, vm.invokeFunction(reader, &.{}));
    try t.expectError(error.OutOfMemory, vm.valuesEqual(.unit, .unit));
    try t.expectError(error.OutOfMemory, vm.run(null));
    try t.expectEqual(@as(u64, if (target == .script) 4 else 2), vm.steps);
    try t.expectEqual(1, vm.cursor.instruction.ip);
    try t.expectEqualDeep(input, vm.registers.values.items[0]);
    try t.expect(!vm.initialized[0]);
}

test "host success cannot hide callback OOM before a diagnostic exists" {
    try expectCallbackOom(.native);
    try expectCallbackOom(.script);
    try expectCallbackOom(.argument);
    try expectCallbackOom(.equality);
}

test "host success cannot hide callback OOM during diagnostic capture" {
    try expectCallbackOom(.diagnostic);
}
