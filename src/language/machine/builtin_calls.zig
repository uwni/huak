//! Builtin calls: arity and coercion from the signature, the primitives the VM runs itself, host dispatch and result checks.
const std = @import("std");
const bytecode = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const types = @import("../types.zig");
const Value = types.Value;
const I = bytecode.Instruction;
const Machine = @import("../Machine.zig");
const validation = @import("validation.zig");
const failures = @import("failures.zig");
const templates = @import("templates.zig");
const aggregates = @import("aggregates.zig");
const lists = @import("lists.zig");
const testing = @import("../tests/machine/testing.zig");
const Error = Machine.Error;
const ins = testing.ins;
const testProgram = testing.testProgram;

/// Native IDs already index the signature registry. Derive the small
/// fixed-arity adapters once, with no per-Program descriptors or cache.
const Adapter = *const fn (*Machine, builtin.Id, []const Value) Error!Value;
const adapters = table: {
    @setEvalBranchQuota(20_000);
    var result: [builtin.signatures.len]Adapter = @splat(general);
    for (builtin.signatures, &result) |s, *adapter| {
        if (s.variadic != null or s.minimum != s.args.len or s.args.len == 0) continue;
        if (s.args.len == 1 and s.args[0].is(.any)) {
            adapter.* = unaryAny;
            continue;
        }
        if (!s.result.isScalar()) continue;
        for (s.args) |kind| {
            if (!kind.isScalar()) break;
        } else adapter.* = scalar(s.args, s.result);
    }
    break :table result;
};

/// A direct call's ID and arity were checked when walking the program.
/// Its register values still go through the ordinary adapter.
pub inline fn direct(self: *Machine, index: u32, args: []const Value) Error!Value {
    if (self.program_state != .verified)
        return callBuiltin(self, builtin.idAt(index) orelse return self.fail("invalid bytecode builtin", .{}), args);
    return adapters[index](self, builtin.idAt(index).?, args);
}

pub fn callBuiltin(self: *Machine, id: builtin.Id, args: []const Value) Error!Value {
    try checkCount(self, id, args.len);
    return adapters[@backingInt(id)](self, id, args);
}

pub fn callback(self: *Machine, id: builtin.Id, args: []const Value) Error!Value {
    try checkCount(self, id, args.len);
    return adapt(self, id, args, .validated);
}

fn scalar(comptime kinds: []const types.Type, comptime result: types.Type) Adapter {
    return struct {
        fn call(self: *Machine, id: builtin.Id, args: []const Value) Error!Value {
            var checked: [kinds.len]Value = undefined;
            inline for (kinds, 0..) |kind, i| checked[i] = try validation.scalarArgument(self, args[i], kind);
            return invoke(self, id, &checked, result);
        }
    }.call;
}

fn checkCount(self: *Machine, id: builtin.Id, count: usize) Error!void {
    const signature = &builtin.signatures[@backingInt(id)];
    if (!signature.acceptsCount(count)) return self.fail("invalid argument count for '{s}'", .{signature.name});
}

const max_fixed = size: {
    var size: usize = 0;
    for (builtin.signatures) |s| size = @max(size, s.args.len);
    break :size size;
};

/// An unconstrained argument needs validation but never a conversion buffer.
fn unaryAny(self: *Machine, id: builtin.Id, args: []const Value) Error!Value {
    try validation.checkInput(self, args[0]);
    return invoke(self, id, args, builtin.signature(id).result);
}

fn general(self: *Machine, id: builtin.Id, args: []const Value) Error!Value {
    return adapt(self, id, args, .operands);
}

fn adapt(self: *Machine, id: builtin.Id, args: []const Value, source: enum { operands, validated }) Error!Value {
    const signature = &builtin.signatures[@backingInt(id)];
    // A hand-built caller may still need a later operand. Borrow the
    // original window until a conversion requires a private buffer.
    var fixed: [max_fixed]Value = undefined;
    var copy: ?[]Value = null;
    defer if (copy != null and args.len > fixed.len) self.gpa.free(copy.?);
    for (args, 0..) |arg, index| {
        const parameter = signature.parameter(index).?;
        if (arg == .omitted and parameter.allows_omitted) continue;
        const mode = try validation.conversion(self, arg, parameter.kind);
        if (source == .operands) try validation.checkInput(self, arg);
        if (mode == .tagged) continue;
        if (copy == null) {
            copy = if (args.len <= fixed.len) fixed[0..args.len] else try self.gpa.alloc(Value, args.len);
            @memcpy(copy.?, args);
        }
        copy.?[index] = try validation.convert(self, arg, mode);
    }
    return invoke(self, id, copy orelse args, signature.result);
}

fn invoke(self: *Machine, id: builtin.Id, args: []const Value, expected: types.Type) Error!Value {
    const core = try coreBuiltin(self, id, args);
    const value = core orelse host: {
        if (self.host.vtable.callBuiltin == null) return self.fail("builtin '{s}' requires a host", .{builtin.signature(id).name});
        break :host try failures.nativeValue(self, self.native().callBuiltin(self.arena.allocator(), id, args, self));
    };
    if (try validation.exactPrimitive(self, &value, expected, .external)) return value;
    // Core collection primitives only publish checked VM graphs and
    // cannot call the host between checking their arguments and returning.
    if (core != null) {
        try validation.checkFiniteLeaf(self, value);
        return validation.coerceValidated(self, value, expected);
    }
    try validation.checkFiniteExternal(self, value);
    const materialized = try templates.materializeValidated(self, value);
    return validation.coerceValidated(self, materialized, expected);
}

/// Arguments have passed the adapter. A null result delegates to the host.
fn coreBuiltin(self: *Machine, id: builtin.Id, args: []const Value) Error!?Value {
    switch (id) {
        inline .expr_partition, .expr_solve, .expr_roots => |op| return try @import("partition.zig").analyze(self, op, builtin.arguments(op, args)),
        .seed => {
            self.random = .init(@bitCast(builtin.arguments(.seed, args).value.int));
            return .unit;
        },
        .random => return .{ .number = self.random.random().float(f64) },
        .randn => return .{ .number = self.random.random().floatNorm(f64) },
        .randint => {
            const arg = builtin.arguments(.randint, args);
            const min = arg.min.int;
            const max = arg.max.int;
            if (min > max) return self.fail("math.randint requires min <= max", .{});
            return .{ .int = self.random.random().intRangeAtMost(i64, min, max) };
        },
        .panic => return failures.report(self, builtin.arguments(.panic, args).message.string, "panic", .{}),
        .len => switch (builtin.arguments(.len, args).value) {
            .string => |text| return .{ .int = @intCast(std.unicode.utf8CountCodepoints(text) catch return self.fail("len requires valid UTF-8", .{})) },
            .list => |list| return .{ .int = try lists.lengthAsInt(self, list) },
            .dict => |dict| return .{ .int = @intCast(dict.entries.count()) },
            else => {},
        },
        .dict_contains => {
            const arg = builtin.arguments(.dict_contains, args);
            return .{ .boolean = arg.dictionary.dict.entries.contains(arg.key.string) };
        },
        .dict_remove => {
            const arg = builtin.arguments(.dict_remove, args);
            const dict = arg.dictionary.dict;
            if (!self.identity.owns(dict.owner)) return self.fail("cannot modify a borrowed dictionary", .{});
            return .{ .boolean = dict.entries.orderedRemove(arg.key.string) };
        },
        .dict_keys => {
            const dictionary = builtin.arguments(.dict_keys, args).dictionary;
            const arena = self.arena.allocator();
            const keys = try arena.dupe([]const u8, dictionary.dict.entries.keys());
            const value = try types.ownedList(arena, .string, keys);
            value.list.owned.owner = self.identity;
            return value;
        },
        .same_ref => {
            const arg = builtin.arguments(.same_ref, args);
            for (args) |value| switch (value) {
                .record, .list, .dict => {},
                else => return self.fail("same_ref requires lists, dictionaries or structs", .{}),
            };
            const key = templates.SequenceKey.of;
            return .{ .boolean = std.meta.eql(key(arg.left), key(arg.right)) };
        },
        .typeof => {
            const value = builtin.arguments(.typeof, args).value;
            const name: []const u8 = switch (value.valueType()) {
                .builtin => |b| b.name(),
                .nominal => |index| self.program.records[index].name,
                .function_signature, .optional => unreachable,
            };
            return .{ .string = name };
        },
        .copy => {
            const original = builtin.arguments(.copy, args).value;
            if (original != .object) return try aggregates.copyValidated(self, original);
        },
        else => {},
    }
    return null;
}

test "aggregate VM optional builtin omissions remain distinct from explicit unit" {
    const Probe = struct {
        seen: bool = false,
        fn call(context: ?*anyopaque, _: std.mem.Allocator, id: builtin.Id, args: []const Value, _: ?*Machine) !Value {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            try std.testing.expectEqual(builtin.Id.rgb, id);
            try std.testing.expectEqual(@as(usize, 4), args.len);
            try std.testing.expect(args[3] == .omitted);
            self.seen = true;
            return .{ .handle = .{ .kind = .color, .index = 0 } };
        }
    };
    const code = [_]I{ ins(.constant, 0), ins(.constant, 0), ins(.constant, 0), ins(.constant, 1), .{ .op = .call_builtin, .a = @backingInt(builtin.Id.rgb), .b = 4 }, ins(.pop, 0), ins(.halt, 0) };
    var program = try testProgram(&.{.{ .name = "script", .code = &code, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{ .{ .number = 0 }, .omitted }, &.{}, &.{});
    defer program.deinit();
    var probe: Probe = .{};
    var machine = try Machine.init(std.testing.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .callBuiltin = Probe.call } }, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    try std.testing.expect(probe.seen);
    program.constants = &.{ .{ .number = 0 }, .unit };
    var invalid = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer invalid.deinit();
    try std.testing.expectError(error.RuntimeFailed, invalid.execute(&.{}));
    try std.testing.expect(std.mem.find(u8, invalid.failure.?.text(), "expected number") != null);
}

test "host builtin claims fresh ownerless lists in place and checks leaves inline once" {
    const Probe = struct {
        poison: bool = false,
        inner: ?*types.List.Owned = null,
        items_ptr: ?[*]f64 = null,
        fn call(context: ?*anyopaque, allocator: std.mem.Allocator, _: builtin.Id, _: []const Value, _: ?*Machine) !Value {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            const items = try allocator.alloc(f64, 256);
            for (items, 0..) |*slot, i| slot.* = @floatFromInt(i);
            if (self.poison) items[200] = std.math.nan(f64);
            const inner = try allocator.create(types.List.Owned);
            inner.* = .{ .values = .fromOwnedSlice(.number, items) };
            self.inner = inner;
            self.items_ptr = items.ptr;
            return types.listView(try allocator.dupe(Value, &.{.{ .list = .{ .owned = inner } }}));
        }
    };
    const code = [_]I{
        ins(.constant, 0),
        .{ .op = .call_builtin, .a = @backingInt(builtin.Id.bounds), .b = 1 },
        ins(.store_global, 0),
        ins(.halt, 0),
    };
    var program = try testProgram(&.{.{ .name = "script", .code = &code, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{.{ .int = 0 }}, &.{"result"}, &.{.list});
    defer program.deinit();
    var probe: Probe = .{};
    var machine = try Machine.init(std.testing.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .callBuiltin = Probe.call } }, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    const result = machine.getGlobal("result").?;
    try std.testing.expectEqual(machine.identity, result.list.owned.owner.?);
    const child = result.list.get(0);
    try std.testing.expectEqual(probe.inner.?, child.list.owned);
    try std.testing.expectEqual(probe.items_ptr.?, child.list.owned.values.column.number.items.ptr);
    try std.testing.expectEqual(machine.identity, child.list.owned.owner.?);

    var bad_probe: Probe = .{ .poison = true };
    var invalid = try Machine.init(std.testing.allocator, &program, .{ .ptr = &bad_probe, .vtable = &.{ .callBuiltin = Probe.call } }, .{});
    defer invalid.deinit();
    try std.testing.expectError(error.RuntimeFailed, invalid.execute(&.{}));
    try std.testing.expect(std.mem.find(u8, invalid.failure.?.text(), "non-finite") != null);

    const small_buf = [_]Value{ .{ .number = 1 }, .{ .number = 2 } };
    var large_buf: [512]Value = undefined;
    for (&large_buf, 0..) |*slot, i| slot.* = .{ .number = @floatFromInt(i) };
    var counter = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const prev_gpa = machine.gpa;
    machine.gpa = counter.allocator();
    defer machine.gpa = prev_gpa;
    try validation.checkFiniteExternal(&machine, types.listView(&small_buf));
    const small_allocs = counter.allocations;
    try std.testing.expect(small_allocs > 0);
    try validation.checkFiniteExternal(&machine, types.listView(&large_buf));
    try std.testing.expectEqual(small_allocs * 2, counter.allocations);
}

test "dictionary primitives receive only checked dictionaries and string keys" {
    var dict: types.Dict = .{};
    defer dict.entries.deinit(std.testing.allocator);
    try dict.entries.put(std.testing.allocator, "key", .unit);
    var program = try testProgram(&.{.{ .name = "script", .code = &.{ins(.halt, 0)}, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{}, &.{}, &.{});
    defer program.deinit();
    for ([_]builtin.Id{ .dict_keys, .dict_contains, .dict_remove }) |id| {
        const length: usize = if (id == .dict_keys) 1 else 2;
        for ([_]Value{ .{ .int = 1 }, .{ .handle = .{ .kind = .dict, .index = 0 } }, .{ .handle = .{ .kind = .any, .index = 1 } } }) |bad| {
            var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer vm.deinit();
            const args = [_]Value{ bad, .{ .string = "key" } };
            try std.testing.expectError(error.RuntimeFailed, callBuiltin(&vm, id, args[0..length]));
        }
        if (length == 1) continue;
        for ([_]Value{ .{ .int = 3 }, .{ .handle = .{ .kind = .string, .index = 0 } } }) |bad| {
            var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer vm.deinit();
            try std.testing.expectError(error.RuntimeFailed, callBuiltin(&vm, id, &.{ .{ .dict = &dict }, bad }));
        }
        try std.testing.expect(dict.entries.contains("key"));
    }
}
