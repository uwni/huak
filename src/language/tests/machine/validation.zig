//! Tests of finite and ownership validation.
const std = @import("std");
const bytecode = @import("../../bytecode.zig");
const builtin = @import("../../builtin.zig");
const types = @import("../../types.zig");
const Value = types.Value;
const Type = types.Type;
const I = bytecode.Instruction;
const Machine = @import("../../Machine.zig");
const validation = @import("../../machine/validation.zig");
const lists = @import("../../machine/lists.zig");
const aggregates = @import("../../machine/aggregates.zig");
const templates = @import("../../machine/templates.zig");
const testing = @import("testing.zig");
const testProgram = testing.testProgram;
const ins = testing.ins;
const TypstRequest = Machine.TypstRequest;
const TypstBatchDiagnostic = Machine.TypstBatchDiagnostic;

test "callback to a native function validates a borrowed argument once per invocation" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer vm.deinit();
    var samples = [_]Value{.{ .number = 1 }};
    const input = types.listView(&samples);
    const len: Value = .{ .function = .{ .native = @backingInt(builtin.Id.len) } };
    const callback = try Machine.Callback.init(&vm, len, null);
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const saved = vm.gpa;
    vm.gpa = counter.allocator();
    defer vm.gpa = saved;
    try validation.checkFiniteExternal(&vm, input);
    const check = counter.alloc_index;
    try std.testing.expect(check > 0);
    try std.testing.expectEqual(1, (try callback.invoke(&.{input})).int);
    try std.testing.expectEqual(check, counter.alloc_index - check);
    samples[0] = .{ .number = std.math.nan(f64) };
    try std.testing.expectError(error.RuntimeFailed, callback.invoke(&.{input}));
}

test "callback records contain stored field representations even in nested lists" {
    for ([_]Type{ .number, .length, .angle }) |kind| {
        var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
        defer program.deinit();
        program.records = &.{.{ .name = "Box", .fields = &.{.{ .name = "v", .kind = kind, .span = .{ .start = 0, .end = 0 } }} }};
        var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        const raw: Value = .{ .int = 1 };
        const stored = try validation.coerceExternal(&vm, raw, kind);
        var fields = [_]Value{stored};
        var item: types.Record = .{ .kind = Type.record(0), .fields = &fields };
        const input = types.listView(&.{.{ .record = &item }});
        const len: Value = .{ .function = .{ .native = @backingInt(builtin.Id.len) } };
        try std.testing.expectEqual(1, (try vm.invokeFunction(len, &.{input})).int);
        fields[0] = raw;
        try std.testing.expectError(error.RuntimeFailed, vm.invokeFunction(len, &.{input}));
        try std.testing.expect(std.mem.find(u8, vm.failure.?.text(), "field 'v' expects") != null);
    }
}

test "aggregate VM finite validation walks cyclic nested containers" {
    var dict: types.Dict = .{};
    defer dict.entries.deinit(std.testing.allocator);
    var fields = [_]Value{.{ .dict = &dict }};
    var record_value: types.Record = .{ .kind = Type.record(0), .fields = &fields };
    const list_values = [_]Value{ .{ .record = &record_value }, .{ .number = std.math.nan(f64) } };
    try dict.entries.put(std.testing.allocator, "cycle", .{ .dict = &dict });
    try dict.entries.put(std.testing.allocator, "list", types.listView(&list_values));
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    program.records = &.{.{ .name = "Node", .fields = &.{.{ .name = "data", .kind = .dict, .span = .{ .start = 0, .end = 0 } }} }};
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();
    try std.testing.expectError(error.RuntimeFailed, validation.checkFinite(&machine, .{ .dict = &dict }));
    try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "non-finite") != null);
}

test "aggregate VM internal coercion reuses validated execution ownership without allocations" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    program.records = &.{.{ .name = "Node", .fields = &.{.{ .name = "data", .kind = .dict, .span = .{ .start = 0, .end = 0 } }} }};
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();
    const list = try lists.makeList(&machine, &.{.{ .int = 1 }});
    const dict = try aggregates.makeDict(&machine, &.{ .{ .string = "items" }, list });
    const record_value = try aggregates.makeRecord(&machine, 0, &.{dict});
    try aggregates.setIndex(&machine, dict, .{ .string = "node" }, record_value);
    try lists.appendList(&machine, list, record_value);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const original = machine.gpa;
    machine.gpa = failing.allocator();
    defer machine.gpa = original;
    for (0..64) |_| {
        _ = try validation.coerce(&machine, record_value, Type.record(0));
        _ = try validation.coerce(&machine, list, .list);
        _ = try validation.coerce(&machine, dict, .dict);
    }
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "aggregate VM external validation ignores forged owners and template clones validate owned children" {
    const Invalid = enum { nonfinite, field_type, dictionary_key, native_handle };
    for ([_]Invalid{ .nonfinite, .field_type, .dictionary_key, .native_handle }) |invalid| for ([_]bool{ false, true }) |template| {
        var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
        defer program.deinit();
        program.records = &.{.{ .name = "Count", .fields = &.{.{ .name = "count", .kind = .int, .span = .{ .start = 0, .end = 0 } }} }};
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        var forged: types.List.Owned = .{ .owner = machine.identity };
        defer forged.values.deinit(std.testing.allocator);
        var fields = [_]Value{.{ .string = "wrong" }};
        var record_value: types.Record = .{ .owner = machine.identity, .kind = Type.record(0), .fields = &fields };
        var dict: types.Dict = .{ .owner = machine.identity };
        defer dict.entries.deinit(std.testing.allocator);
        try dict.entries.put(std.testing.allocator, "\xff", .unit);
        const bad: Value = switch (invalid) {
            .nonfinite => .{ .number = std.math.nan(f64) },
            .field_type => .{ .record = &record_value },
            .dictionary_key => .{ .dict = &dict },
            .native_handle => .{ .handle = .{ .kind = .dict, .index = 0 } },
        };
        try forged.values.appendList(std.testing.allocator, .{ .view = &.{ bad, .{ .list = .{ .owned = &forged } } } });
        const value: Value = .{ .list = .{ .owned = &forged } };
        if (template) {
            try std.testing.expectError(error.RuntimeFailed, templates.materialize(&machine, types.listView(&.{value})));
        } else try std.testing.expectError(error.RuntimeFailed, validation.checkFiniteExternal(&machine, value));
        const expected = switch (invalid) {
            .nonfinite => "non-finite",
            .field_type => "expects int",
            .dictionary_key => "valid UTF-8",
            .native_handle => "invalid native handle",
        };
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), expected) != null);
    };
}

test "aggregate VM borrowed nodes retain complete finite and nominal field validation" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    program.records = &.{.{ .name = "Count", .fields = &.{.{ .name = "count", .kind = .int, .span = .{ .start = 0, .end = 0 } }} }};
    for ([_]bool{ false, true }) |record_case| {
        var owner = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer owner.deinit();
        var borrower = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer borrower.deinit();
        const value = if (record_case) try aggregates.makeRecord(&owner, 0, &.{.{ .int = 1 }}) else try lists.makeList(&owner, &.{.{ .int = 1 }});
        try validation.checkFinite(&borrower, value);
        // Simulate changed foreign storage to prove that a borrowed owner is
        // never cached. Production task parents stay frozen until join.
        if (record_case) value.record.fields[0] = .{ .string = "wrong" } else try value.list.owned.values.set(owner.arena.allocator(), 0, .{ .number = std.math.nan(f64) });
        try std.testing.expectError(error.RuntimeFailed, validation.checkFinite(&borrower, value));
        try std.testing.expect(std.mem.find(u8, borrower.failure.?.text(), if (record_case) "expects int" else "non-finite") != null);
    }
}

test "failure to enter with a preloaded graph closes the execution" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{"input"}, &.{.list});
    defer program.deinit();
    var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer vm.deinit();
    vm.globals[0] = types.listView(&.{});
    vm.initialized[0] = true;
    // Let frame allocation succeed but exhaust the remaining arena space.
    var blocked = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const original = vm.arena.backing;
    vm.arena.backing = blocked.allocator();
    defer vm.arena.backing = original;
    while (vm.arena.allocator().create(types.Ownership)) |_| {} else |_| {}
    try std.testing.expectError(error.OutOfMemory, vm.execute(&.{}));
    try std.testing.expectError(error.OutOfMemory, vm.valuesEqual(.unit, .unit));
    try std.testing.expectError(error.OutOfMemory, vm.run(null));
    try std.testing.expectEqual(0, vm.steps);
}

test "a preloaded graph does not make length queries on a growing local column rescan it" {
    const calls = @import("../../machine/builtin_calls.zig");
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{"input"}, &.{.list});
    defer program.deinit();
    var vm = try Machine.init(std.testing.allocator, &program, .{ .vtable = &.{} }, .{});
    defer vm.deinit();
    const supplied = try lists.makeList(&vm, &.{.{ .number = 2 }});
    vm.globals[0] = supplied;
    vm.initialized[0] = true;
    vm.inputs = try .entry(&vm);
    try lists.appendList(&vm, supplied, .{ .number = 3 });
    try std.testing.expectEqual(2, supplied.list.len());
    try std.testing.expect(!validation.ownsValidated(&vm, supplied));

    const local = try lists.makeList(&vm, &.{});
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const original = vm.gpa;
    vm.gpa = failing.allocator();
    defer vm.gpa = original;
    for (0..4096) |i| {
        try lists.appendList(&vm, local, .{ .number = @floatFromInt(i) });
        const result = try calls.callBuiltin(&vm, .len, &.{local});
        try std.testing.expectEqual(@as(i64, @intCast(i + 1)), result.int);
    }
    try std.testing.expectEqual(0, failing.alloc_index);
}

test "a native operator or field receives checked inputs at its own event" {
    const Probe = struct {
        fn binary(ptr: ?*anyopaque, _: std.mem.Allocator, _: bytecode.Op, _: Value, _: Value) !Value {
            return seen(ptr);
        }
        fn field(ptr: ?*anyopaque, _: std.mem.Allocator, _: Value, _: []const u8) !Value {
            return seen(ptr);
        }
        fn seen(ptr: ?*anyopaque) Value {
            const called: *bool = @ptrCast(ptr.?);
            called.* = true;
            return .{ .int = 1 };
        }
    };
    const cases = [_][]const I{
        &.{ ins(.constant, 0), ins(.load_global, 0), ins(.add, 0), ins(.pop, 0), ins(.halt, 0) },
        &.{ ins(.load_global, 0), ins(.constant, 0), ins(.add, 0), ins(.pop, 0), ins(.halt, 0) },
        &.{ ins(.load_global, 0), ins(.field, 1), ins(.pop, 0), ins(.halt, 0) },
    };
    for (cases) |code| {
        var program = try testProgram(&.{.{
            .name = "script",
            .code = code,
            .parameters = &.{},
            .local_types = &.{},
            .result = .unit,
        }}, &.{ .{ .handle = .{ .kind = .expr, .index = 0 } }, .{ .string = "sample" } }, &.{"x"}, &.{.any});
        defer program.deinit();
        const ip = code.len - 3;
        for ([_]u64{ ip, ip + 1, code.len }) |budget| {
            var called = false;
            var vm = try Machine.init(std.testing.allocator, &program, .{
                .ptr = &called,
                .vtable = &.{ .binary = Probe.binary, .field = Probe.field },
            }, .{ .instructions = budget });
            defer vm.deinit();
            vm.globals[0] = .{ .number = if (budget == code.len) 1 else std.math.nan(f64) };
            vm.initialized[0] = true;
            if (budget == code.len) {
                _ = try vm.execute(&.{});
                try std.testing.expect(called);
            } else {
                try std.testing.expectError(error.RuntimeFailed, vm.execute(&.{}));
                try std.testing.expect(!called);
                try std.testing.expectEqual(ip, vm.cursor.instruction.ip);
                try std.testing.expect(std.mem.find(u8, vm.failure.?.text(), if (budget == ip) "instruction limit" else "non-finite") != null);
            }
            try std.testing.expectEqual(budget, vm.steps);
        }
    }
}

test "aggregate VM every host return path fully checks nested values despite a matching owner" {
    const Probe = struct {
        owner: *const types.Ownership,
        calls: usize = 0,
        batches: usize = 0,
        fn bad(self: *@This(), allocator: std.mem.Allocator) !Value {
            self.calls += 1;
            const list = try allocator.create(types.List.Owned);
            list.* = .{ .owner = self.owner };
            try list.values.append(allocator, .{ .number = std.math.nan(f64) });
            return .{ .list = .{ .owned = list } };
        }
        fn from(context: ?*anyopaque) *@This() {
            return @ptrCast(@alignCast(context.?));
        }
        fn call(context: ?*anyopaque, allocator: std.mem.Allocator, _: builtin.Id, _: []const Value, _: ?*Machine) !Value {
            return from(context).bad(allocator);
        }
        fn field(context: ?*anyopaque, allocator: std.mem.Allocator, _: Value, _: []const u8) !Value {
            return from(context).bad(allocator);
        }
        fn binary(context: ?*anyopaque, allocator: std.mem.Allocator, _: bytecode.Op, _: Value, _: Value) !Value {
            return from(context).bad(allocator);
        }
        fn typst(context: ?*anyopaque, allocator: std.mem.Allocator, _: TypstRequest) !Value {
            return from(context).bad(allocator);
        }
        fn batch(context: ?*anyopaque, allocator: std.mem.Allocator, _: []const TypstRequest, values: []Value, _: *TypstBatchDiagnostic) !void {
            from(context).batches += 1;
            try std.testing.expectEqual(2, values.len);
            values[0] = .{ .handle = .{ .kind = .text, .index = 0 } };
            values[1] = try from(context).bad(allocator);
        }
        fn metrics(context: ?*anyopaque, allocator: std.mem.Allocator, _: []const Machine.TypstShow) !Value {
            return from(context).bad(allocator);
        }
        fn module(context: ?*anyopaque, allocator: std.mem.Allocator, _: Machine.TypstModule) !Value {
            return from(context).bad(allocator);
        }
    };
    const cases = [_]struct { code: []const I, batch: bool = false }{
        .{ .code = &.{ ins(.constant, 0), .{ .op = .call_builtin, .a = @backingInt(builtin.Id.bounds), .b = 1 }, ins(.pop, 0), ins(.halt, 0) } },
        .{ .code = &.{ ins(.constant, 0), ins(.field, 1), ins(.pop, 0), ins(.halt, 0) } },
        .{ .code = &.{ ins(.constant, 0), ins(.constant, 0), ins(.add, 0), ins(.pop, 0), ins(.halt, 0) } },
        .{ .code = &.{ ins(.typst, 1), ins(.store_global, 0), ins(.halt, 0) } },
        .{ .code = &.{ ins(.typst, 1), ins(.store_global, 0), ins(.typst, 1), ins(.store_global, 1), ins(.halt, 0) }, .batch = true },
        .{ .code = &.{ ins(.typst_metrics, 0), ins(.pop, 0), ins(.halt, 0) } },
        .{ .code = &.{ ins(.constant, 1), ins(.typst_module, 1), ins(.pop, 0), ins(.halt, 0) } },
    };
    for (cases) |case| {
        var program = try testProgram(&.{.{ .name = "script", .code = case.code, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{ .{ .handle = .{ .kind = .variable, .index = 0 } }, .{ .string = "sample" } }, &.{ "text", "next" }, &.{ .text, .text });
        defer program.deinit();
        var probe: Probe = .{ .owner = undefined };
        var machine = try Machine.init(std.testing.allocator, &program, .{ .ptr = &probe, .vtable = &.{
            .callBuiltin = Probe.call,
            .field = Probe.field,
            .binary = Probe.binary,
            .typst = Probe.typst,
            .typstBatch = if (case.batch) Probe.batch else null,
            .typstMetrics = Probe.metrics,
            .typstModule = Probe.module,
        } }, .{});
        defer machine.deinit();
        probe.owner = machine.identity;
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expectEqual(1, probe.calls);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.batch)), probe.batches);
        if (case.batch) {
            try std.testing.expectEqual(types.Builtin.text, machine.getGlobal("text").?.handle.kind);
            try std.testing.expect(machine.getGlobal("next") == null);
            try std.testing.expectEqual(3, machine.steps);
            try std.testing.expectEqual(2, machine.cursor.instruction.ip);
        }
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "non-finite") != null);
    }
}

test "in-place primitive assignments agree with the type and conversion rules" {
    var program = try testProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer vm.deinit();
    const values = [_]Value{
        .unit,              .none,                                    .{ .string = "" },                          .{ .boolean = false },                                  .{ .int = 2 }, .{ .number = 2 },
        .{ .vec2 = .zero }, .{ .vec3 = .{ .x = 0, .y = 0, .z = 0 } }, .{ .quantity = types.units.fromPoints(2) }, .{ .quantity = .{ .value = 2, .dimension = .scalar } },
    };
    for (std.enums.values(types.Builtin)) |tag| {
        const kind = Type.fromBuiltin(tag);
        for (&values) |*v| if (try validation.exactPrimitive(&vm, v, kind, .finite)) {
            try std.testing.expect(kind.accepts(v.valueType()));
            try std.testing.expect(!kind.convertsOnStore(v.valueType()));
        };
    }
}
