//! Collection boundary checks independent of the optimizer's tag facts.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const types = @import("../../types.zig");
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const aggregates = @import("../../machine/aggregates.zig");
const builtin_calls = @import("../../machine/builtin_calls.zig");
const iteration = @import("../../machine/iteration.zig");
const lists = @import("../../machine/lists.zig");
const testing = @import("testing.zig");

fn compile(input: []const u8, optimize: bool) !bc.Program {
    var diagnostic: ?compiler.Diagnostic = null;
    return compiler.compile(t.allocator, input, "collections.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
        if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
        return err;
    };
}

test "collection counts include reachable endpoints without signed or target-width overflow" {
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    const count = iteration.integerCount;
    try t.expectEqual(null, count(min, max, 1));
    try t.expectEqual(null, count(max, min, -1));
    try t.expectEqual(null, count(0, 0, 0));
    try t.expectEqual(0, count(max, min, 1).?);
    try t.expectEqual(1, count(min, min, min).?);
    try t.expectEqual(2, count(max, min, min).?);
    try t.expectEqual(3, count(min, max, max).?);
    try t.expectEqual(std.math.cast(usize, @as(u64, 1) << 32), count(0, std.math.maxInt(u32), 1));
}

test "len checks the signed range of zero-sized list columns" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;
    const source = "a:=[none]; for i in 1:62 do a+=a end; fit:=len(a); a+=a; result:=len(a)";
    for ([_]bool{ false, true }) |optimize| {
        var p = try compile(source, optimize);
        defer p.deinit();
        var vm = try Machine.init(t.allocator, &p, .{}, .{});
        defer vm.deinit();
        try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try t.expectEqual(@as(i64, 1) << 62, vm.getGlobal("fit").?.int);
        try t.expectEqualStrings("list length exceeds the index range", vm.failure.?.text());
    }
}

test "collection hints size a single comprehension from the first real tag and private iterator" {
    const input =
        \\param n:int=3
        \\a:=[i for i in n:-1:1]
        \\b:=[i for i in a]
        \\c:=[if i==1 then -0.0 else i end for i in 1:n]
        \\units:=[i * 1mm for i in 1:n]
        \\empty:=[i for i in 1:-1:n]
        \\partial:=[i for i in a if i>1]
        \\grid:=[i+j for i in a for j in 1:i]
        \\nil:=[none for i in 1:n]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(input, optimize);
        defer program.deinit();
        const f = program.functions[program.entry];
        var hinted: usize = 0;
        var dynamic: usize = 0;
        for (f.code) |ins| {
            if (ins.op != .list_collect) continue;
            const regs = try ins.registers(f.frame_len);
            try t.expect(regs.reads == .pair);
            try t.expectEqual(0, regs.writes.len);
            if (ins.collectionCursor()) |window| {
                hinted += 1;
                try t.expect(window.fits(f.local_types.len));
            } else {
                dynamic += 1;
            }
        }
        try t.expectEqual(6, hinted);
        try t.expectEqual(2, dynamic);
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        for ([_][]const u8{ "a", "b" }) |name| {
            const list = vm.getGlobal(name).?.list;
            try t.expectEqual(3, list.storage().?.column.int.capacity);
            try t.expectEqualSlices(i64, &.{ 3, 2, 1 }, list.storage().?.column.int.items);
        }
        const mixed = vm.getGlobal("c").?.list;
        try t.expect(mixed.storage().?.column == .mixed);
        try t.expect(std.math.signbit(mixed.get(0).number));
        try t.expectEqual(2, mixed.get(1).int);
        try t.expect(vm.getGlobal("units").?.list.storage().?.column == .quantity);
        try t.expectEqual(0, vm.getGlobal("empty").?.list.len());
        try t.expectEqual(2, vm.getGlobal("partial").?.list.len());
        try t.expectEqual(6, vm.getGlobal("grid").?.list.len());
        try t.expect(vm.getGlobal("nil").?.list.storage().?.column == .none);
    }
}

test "collection estimates cannot suppress early effects failures or budget exhaustion" {
    const input =
        \\seen:=[]
        \\fn item(i:int)->int
        \\  seen+=i
        \\  if len(seen)==3 then panic("third") end
        \\  return i
        \\end
        \\out:=[item(i) for i in -9223372036854775808:9223372036854775807]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try compile(input, optimize);
        defer program.deinit();
        var unlimited = try Machine.init(t.allocator, &program, .{}, .{ .instructions = std.math.maxInt(u64) });
        defer unlimited.deinit();
        try t.expectError(error.RuntimeFailed, unlimited.execute(&.{}));
        try t.expectEqualStrings("third", unlimited.failure.?.native_message);
        try t.expectEqual(3, unlimited.getGlobal("seen").?.list.len());
        try t.expect(unlimited.getGlobal("out") == null);
        for (0..@intCast(unlimited.steps)) |limit| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer vm.deinit();
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(limit, vm.steps);
            try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "instruction limit"));
            try t.expect(vm.getGlobal("out") == null);
        }
    }
}

test "collection operands are checked even with a forged or stale iterator hint" {
    const I = bc.Instruction;
    for ([_]u32{ 0, 1, std.math.maxInt(u32) }) |hint| {
        const code = [_]I{
            .{ .op = .load_global, .mode = .tagged, .dst = 4 },
            .{ .op = .load_global, .mode = .tagged, .dst = 3, .a = 1 },
            .{ .op = .list_collect, .mode = .tagged, .dst = hint, .a = 4, .b = 3 },
            .{ .op = .halt, .mode = .tagged },
        };
        var program = try testing.registerProgram(&.{.{
            .name = "script",
            .parameters = &.{},
            .result = .unit,
            .code = &code,
            .local_types = &.{ .int, .int, .int },
            .frame_len = 5,
        }}, &.{}, &.{ "target", "element" }, &.{ .any, .any });
        defer program.deinit();
        for ([_]bc.Value{ .{ .int = 42 }, .omitted, .{ .number = std.math.nan(f64) }, .{ .handle = .{ .kind = .int, .index = 0 } } }) |value| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            const target = try lists.makeList(&vm, &.{});
            vm.globals[0] = target;
            vm.globals[1] = value;
            @memset(vm.initialized, true);
            if (value == .int) {
                _ = try vm.execute(&.{});
                try t.expectEqual(42, target.list.get(0).int);
            } else {
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                try t.expectEqual(3, vm.steps);
                try t.expectEqual(0, target.list.len());
            }
        }
    }
}

test "dictionary updates retain owned keys and roll back a failed new key copy" {
    var program = try testing.testProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var vm = try Machine.init(failing.allocator(), &program, .{}, .{});
    defer vm.deinit();
    const dict = try aggregates.makeDict(&vm, &.{});
    var key = "a".*;
    try aggregates.setIndex(&vm, dict, .{ .string = &key }, .{ .int = 1 });
    const stored = dict.dict.entries.keys()[0];
    try t.expect(stored.ptr != &key);
    try aggregates.setIndex(&vm, dict, .{ .string = &key }, .{ .int = 2 });
    key[0] = 'b';
    try t.expect(dict.dict.entries.keys()[0].ptr == stored.ptr);
    const copy = try builtin_calls.callBuiltin(&vm, .copy, &.{dict});
    try t.expect(copy.dict.entries.keys()[0].ptr == stored.ptr);
    try dict.dict.entries.ensureTotalCapacity(vm.arena.allocator(), 2);
    const large = try t.allocator.alloc(u8, std.heap.pageSize());
    defer t.allocator.free(large);
    @memset(large, 'x');
    failing.fail_index = failing.allocations;
    try t.expectError(error.OutOfMemory, aggregates.setIndex(&vm, dict, .{ .string = large }, .none));
    try t.expectEqual(1, dict.dict.entries.count());
    try t.expectEqual(2, dict.dict.entries.get("a").?.int);
    try t.expect(!dict.dict.entries.contains(large));
}

test "collection copies preserve cyclic template roots and independently own flat columns" {
    var program = try testing.testProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    var root: [1]bc.Value = undefined;
    root[0] = types.listView(&root);
    const copy = try builtin_calls.callBuiltin(&vm, .copy, &.{root[0]});
    const inner = copy.list.get(0);
    try t.expect(copy.list.owned != inner.list.owned);
    try t.expect(inner.list.owned == inner.list.get(0).list.owned);

    const view = types.listView(&.{.{ .int = 5 }});
    const a = try builtin_calls.callBuiltin(&vm, .copy, &.{view});
    const b = try builtin_calls.callBuiltin(&vm, .copy, &.{view});
    try aggregates.setIndex(&vm, a, .{ .int = 0 }, .{ .int = 6 });
    try t.expectEqual(5, b.list.get(0).int);
    try t.expectEqual(5, view.list.get(0).int);
    try t.expectEqual(6, a.list.get(0).int);

    const mixed = types.listView(&.{ a, .{ .number = -0.0 }, a });
    const before = vm.arena.usage().used;
    const outer = try builtin_calls.callBuiltin(&vm, .copy, &.{mixed});
    const capacity = outer.list.owned.values.column.mixed.capacity;
    try t.expectEqual(@sizeOf(types.List.Owned) + capacity * @sizeOf(bc.Value), vm.arena.usage().used - before);
    try t.expect(outer.list.get(0).list.owned == a.list.owned);
    try t.expect(outer.list.get(2).list.owned == a.list.owned);
    try t.expect(std.math.signbit(outer.list.get(1).number));
    try aggregates.setIndex(&vm, outer, .{ .int = 0 }, .none);
    try t.expect(mixed.list.get(0).list.owned == a.list.owned);
}

test "record field slots require the full declared name and still convert stored numbers" {
    const name = "count";
    var other = name.*;
    const constants = [_]bc.Value{ .{ .string = &other }, .{ .string = name[0..3] } };
    var program = try testing.testProgram(&.{}, &constants, &.{}, &.{});
    defer program.deinit();
    program.records = &.{.{ .name = "Count", .fields = &.{.{ .name = name, .kind = .number, .span = .{ .start = 0, .end = 0 } }} }};
    var vm = try Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    const record = try aggregates.makeRecord(&vm, 0, &.{.{ .int = 7 }});
    try t.expectEqual(7.0, record.record.fields[0].number);
    try aggregates.writeField(&vm, .{ .op = .set_field, .b = 1 }, record, .{ .int = 9 });
    try t.expectEqual(9.0, (try aggregates.readField(&vm, .{ .op = .field, .b = 1 }, record)).local.number);
    try t.expectError(error.RuntimeFailed, aggregates.writeField(&vm, .{ .op = .set_field, .a = 1, .b = 1 }, record, .{ .int = 11 }));
    try t.expectEqualStrings("invalid bytecode struct field slot", vm.failure.?.text());
    try t.expectEqual(9.0, record.record.fields[0].number);
}

test "constant loads validate stored fields and even unselected column elements" {
    const op = testing.ins;
    const code = [_]bc.Instruction{
        op(.constant, 0), op(.field, 1),    op(.store_global, 0),
        op(.constant, 2), op(.constant, 3), op(.constant, 4),
        op(.constant, 4), op(.slice, 0),    op(.store_global, 1),
        op(.halt, 0),
    };
    var fields = [_]bc.Value{.{ .number = 7 }};
    var box: types.Record = .{ .kind = bc.Type.record(0), .fields = &fields };
    var values = [_]f64{ 1, 2, 3 };
    const column = types.List.Storage.fromOwnedSlice(.number, &values);
    const constants = [_]bc.Value{ .{ .record = &box }, .{ .string = "v" }, .{ .list = .{ .template = &column } }, .{ .int = 0 }, .{ .int = 1 } };
    var program = try testing.testProgram(&.{.{
        .name = "main",
        .code = &code,
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
    }}, &constants, &.{ "v", "xs" }, &.{ .number, .list });
    defer program.deinit();
    program.records = &.{.{ .name = "Box", .fields = &.{.{ .name = "v", .kind = .number, .span = .{ .start = 0, .end = 0 } }} }};
    for ([_]enum { valid, bad_column, bad_field }{ .valid, .bad_column, .bad_field }) |input| {
        values[2] = if (input == .bad_column) std.math.nan(f64) else 3;
        fields[0] = if (input == .bad_field) .{ .int = 7 } else .{ .number = 7 };
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        if (input == .valid) {
            _ = try vm.execute(&.{});
            try t.expectEqual(7.0, vm.globals[0].number);
            try t.expectEqualSlices(f64, &.{ 1, 2 }, vm.globals[1].list.owned.values.column.number.items);
            try t.expectEqual(12, vm.steps);
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(@as(u64, if (input == .bad_field) 1 else 4), vm.steps);
            const message = if (input == .bad_field) "field 'v' expects" else "arithmetic produced a non-finite value";
            try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), message));
        }
    }
}

test "a reverse slice pays through the first invalid selected handle" {
    var program = try testing.testProgram(&.{}, &.{}, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{}, .{ .instructions = 3 });
    defer vm.deinit();
    const ok: bc.Value = .{ .handle = .{ .kind = .color, .index = 0 } };
    const bad: bc.Value = .{ .handle = .{ .kind = .int, .index = 1 } };
    const list = try lists.allocateList(&vm, .{ .view = &.{ bad, ok, ok, bad, ok } });
    try t.expect(list.list.owned.values.column == .handle);
    try t.expectError(error.RuntimeFailed, lists.sliceList(&vm, list, .{ .int = 4 }, .{ .int = 0 }, .{ .int = -2 }));
    try t.expectEqual(3, vm.steps);
    try t.expectEqualStrings("host returned an invalid native handle type", vm.failure.?.text());
}

test "a preloaded record must store the selected field in its declared representation" {
    const op = testing.ins;
    const span: bc.Span = .{ .start = 0, .end = 0 };
    for ([_]u32{ 0, 1 }) |slot| {
        const code = [_]bc.Instruction{ op(.load_global, 0), .{ .op = .field, .b = slot }, op(.store_global, 1), op(.halt, 0) };
        var program = try testing.testProgram(&.{.{
            .name = "main",
            .code = &code,
            .parameters = &.{},
            .result = .unit,
            .local_types = &.{},
        }}, &.{.{ .string = "v" }}, &.{ "state", "out" }, &.{ bc.Type.record(0), .any });
        defer program.deinit();
        program.records = &.{.{ .name = "Box", .fields = &.{
            .{ .name = "v", .kind = .number, .span = span },
            .{ .name = "unused", .kind = .number, .span = span },
        } }};
        for ([_]bc.Value{ .{ .number = 1 }, .{ .int = 1 } }) |input| {
            var vm = try Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            var fields = [_]bc.Value{ input, .{ .int = 2 } };
            var item: types.Record = .{ .owner = vm.identity, .kind = bc.Type.record(0), .fields = &fields };
            vm.globals[0] = .{ .record = &item };
            vm.initialized[0] = true;
            if (input == .number) {
                _ = try vm.execute(&.{});
                try t.expectEqual(1.0, vm.getGlobal("out").?.number);
            } else {
                try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
                try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "field 'v' expects"));
                try t.expectEqual(2, vm.steps);
                try t.expect(!vm.initialized[1]);
            }
        }
    }
}

test "vector components retain the frame borrow and only missing fields cross the host boundary" {
    const Native = struct {
        fn field(_: ?*anyopaque, _: std.mem.Allocator, object: bc.Value, name: []const u8) !bc.Value {
            if (object != .vec2 or !std.mem.eql(u8, name, "z")) return error.UnexpectedField;
            return .{ .number = 7 };
        }
    };
    var program = try testing.testProgram(&.{}, &.{ .{ .string = "x" }, .{ .string = "z" } }, &.{}, &.{});
    defer program.deinit();
    var vm = try Machine.init(t.allocator, &program, .{ .vtable = &.{ .field = Native.field } }, .{});
    defer vm.deinit();
    const point: bc.Value = .{ .vec2 = .{ .x = 3, .y = 4 } };
    const spatial: bc.Value = .{ .vec3 = .{ .x = 3, .y = 4, .z = 5 } };
    const z: bc.Instruction = .{ .op = .field, .a = 1 };
    try t.expectEqual(3.0, (try aggregates.readField(&vm, .{ .op = .field }, point)).local.number);
    try t.expectEqual(5.0, (try aggregates.readField(&vm, z, spatial)).local.number);
    try t.expectEqual(7.0, (try aggregates.readField(&vm, z, point)).host.number);
}

test "a discarded native field still has to match its declared representation" {
    const Native = struct {
        fn field(ctx: ?*anyopaque, _: std.mem.Allocator, _: bc.Value, _: []const u8) !bc.Value {
            const response: *const bc.Value = @ptrCast(@alignCast(ctx.?));
            return response.*;
        }
    };
    const ins = testing.ins;
    var program = try testing.testProgram(&.{.{
        .name = "main",
        .code = &.{ ins(.constant, 0), ins(.field, 1), ins(.pop, 0), ins(.halt, 0) },
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
    }}, &.{ .{ .handle = .{ .kind = .color, .index = 0 } }, .{ .string = "r" } }, &.{}, &.{});
    defer program.deinit();
    for ([_]bc.Value{ .{ .number = 1 }, .{ .int = 1 }, .{ .string = "bad" } }) |value| {
        var response = value;
        var vm = try Machine.init(t.allocator, &program, .{ .ptr = &response, .vtable = &.{ .field = Native.field } }, .{});
        defer vm.deinit();
        if (value == .number) {
            _ = try vm.execute(&.{});
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(2, vm.steps);
            try t.expect(std.mem.startsWith(u8, vm.failure.?.text(), "field 'r' expects"));
        }
    }
}

test "only the selected preloaded vector component crosses the field boundary" {
    const ins = testing.ins;
    var program = try testing.testProgram(&.{.{
        .name = "main",
        .code = &.{ ins(.load_global, 0), ins(.field, 0), ins(.pop, 0), ins(.halt, 0) },
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
    }}, &.{.{ .string = "x" }}, &.{"point"}, &.{.vec2});
    defer program.deinit();
    for ([_]f64{ 1, std.math.nan(f64) }) |x| {
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.globals[0] = .{ .vec2 = .{ .x = x, .y = std.math.nan(f64) } };
        vm.initialized[0] = true;
        if (std.math.isFinite(x)) {
            _ = try vm.execute(&.{});
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(2, vm.steps);
            try t.expectEqualStrings("arithmetic produced a non-finite value", vm.failure.?.text());
        }
    }
}
