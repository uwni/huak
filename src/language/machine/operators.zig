//! Arithmetic, unary operators, ordering and structural equality.
const std = @import("std");
const numeric = @import("../numeric.zig");
const bytecode = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const types = @import("../types.zig");
const source = @import("../source.zig");
const Value = types.Value;
const Machine = @import("../Machine.zig");
const validation = @import("validation.zig");
const failures = @import("failures.zig");
const templates = @import("templates.zig");
const testing = @import("../tests/machine/testing.zig");
const Error = Machine.Error;
const testProgram = testing.testProgram;
const ins = testing.ins;

/// Arithmetic and field access can call the host. A local result keeps
/// the current frame borrow valid. A host result ends that borrow even
/// if the returned value is a scalar.
pub const Result = union(enum) {
    local: Value,
    host: Value,

    pub fn fromHost(vm: *Machine, outcome: anyerror!Value) Error!Result {
        const value = outcome catch |err| return failures.nativeFailure(vm, err, null);
        try validation.checkFiniteExternal(vm, value);
        return .{ .host = try templates.materializeValidated(vm, value) };
    }
};

/// Unary `+` preserves a numeric, vector, linear or symbolic value.
pub fn positive(self: *Machine, value: Value) Error!Value {
    switch (value) {
        .int, .number, .quantity, .vec2, .vec3 => {},
        .handle => |handle| if (handle.kind != .variable and handle.kind != .linear and handle.kind != .expr) {
            return self.fail("cannot apply unary + to {f}", .{self.program.fmtType(types.Type.fromBuiltin(handle.kind))});
        },
        else => return self.fail("cannot apply unary + to {f}", .{self.program.fmtType(value.valueType())}),
    }
    try validation.checkFinite(self, value);
    return value;
}

/// Unary `-`.
pub fn negate(self: *Machine, value: Value) Error!Result {
    if (value == .handle) {
        if (value.handle.kind == .expr) return nativeBinary(self, .negate, .unit, value);
        return nativeBinary(self, .subtract, .{ .int = 0 }, value);
    }
    const result = numeric.negate(value) catch |err| return switch (err) {
        error.TypeMismatch => self.fail("cannot negate {f}", .{self.program.fmtType(value.valueType())}),
        else => failures.numericFailure(self, err),
    };
    return .{ .local = result };
}

pub fn arithmetic(self: *Machine, op: bytecode.Op, left: Value, right: Value) Error!Result {
    if (left == .handle or right == .handle) return nativeBinary(self, op, left, right);
    if (op == .add and left == .string and right == .string) {
        const len = std.math.add(usize, left.string.len, right.string.len) catch return error.OutOfMemory;
        const result = try self.arena.allocator().alloc(u8, len);
        @memcpy(result[0..left.string.len], left.string);
        @memcpy(result[left.string.len..], right.string);
        return .{ .local = .{ .string = result } };
    }
    return .{ .local = numeric.valueArithmetic(op, left, right) catch |err| return failures.numericFailure(self, err) };
}

fn nativeBinary(self: *Machine, op: bytecode.Op, left: Value, right: Value) Error!Result {
    if (self.host.vtable.binary == null) return self.fail("operator {s} requires a host for these operands", .{@tagName(op)});
    return Result.fromHost(self, self.host.binary(self.arena.allocator(), op, left, right));
}

pub fn compare(self: *Machine, left: Value, right: Value) Error!std.math.Order {
    // Preserve left-to-right diagnostics even for incompatible values.
    inline for (.{ left, right }) |value| switch (value) {
        .int, .string => {},
        .number, .quantity => try validation.checkScalar(self, value),
        else => try validation.checkFinite(self, value),
    };
    return numeric.compareValidated(left, right) catch |err| switch (err) {
        error.IncompatibleValues => self.fail("comparison requires compatible values", .{}),
        error.NotOrderable => self.fail("ordering requires numbers or strings", .{}),
        else => |num_err| failures.numericFailure(self, num_err),
    };
}

pub fn valuesEqual(self: *Machine, left: Value, right: Value) Error!bool {
    const Pair = struct { left: Value, right: Value };
    const SequencePair = struct { left: usize, right: usize, length: usize, kind: enum { list, dict, record } = .list };
    const Work = union(enum) {
        list: struct { left: types.List, right: types.List, remaining: usize },
        dict: struct { left: *const types.Dict, right: *const types.Dict, remaining: usize },
        record: struct { left: *const types.Record, right: *const types.Record, remaining: usize },
    };
    var pending: std.ArrayList(Work) = .empty;
    defer pending.deinit(self.gpa);
    var seen: std.AutoHashMapUnmanaged(SequencePair, void) = .empty;
    defer seen.deinit(self.gpa);
    try validation.checkFinite(self, left);
    try validation.checkFinite(self, right);
    var current: ?Pair = .{ .left = left, .right = right };
    while (current != null or pending.items.len != 0) {
        const pair: Pair = if (current) |pair| blk: {
            current = null;
            break :blk pair;
        } else switch (pending.items[pending.items.len - 1]) {
            .list => |*frame| blk: {
                frame.remaining -= 1;
                const index = frame.remaining;
                const a = frame.left.get(index);
                const b = frame.right.get(index);
                if (index == 0) _ = pending.pop();
                break :blk .{ .left = a, .right = b };
            },
            .dict => |*frame| blk: {
                frame.remaining -= 1;
                const index = frame.remaining;
                const key = frame.left.entries.keys()[index];
                const a = frame.left.entries.values()[index];
                const b = frame.right.entries.get(key) orelse return false;
                if (index == 0) _ = pending.pop();
                break :blk .{ .left = a, .right = b };
            },
            .record => |*frame| blk: {
                frame.remaining -= 1;
                const index = frame.remaining;
                const a = frame.left.fields[index];
                const b = frame.right.fields[index];
                if (index == 0) _ = pending.pop();
                break :blk .{ .left = a, .right = b };
            },
        };
        try self.charge(1);
        const a = pair.left;
        const b = pair.right;
        try validation.checkFiniteLeaf(self, a);
        try validation.checkFiniteLeaf(self, b);
        if (a == .dict) {
            if (b != .dict or a.dict.entries.count() != b.dict.entries.count()) return false;
            const count = a.dict.entries.count();
            if (count == 0) continue;
            const visited = try seen.getOrPut(self.gpa, .{ .left = @intFromPtr(a.dict), .right = @intFromPtr(b.dict), .length = count, .kind = .dict });
            if (visited.found_existing) continue;
            for (a.dict.entries.keys()) |key| if (!b.dict.entries.contains(key)) return false;
            try pending.append(self.gpa, .{ .dict = .{ .left = a.dict, .right = b.dict, .remaining = count } });
            continue;
        }
        if (a == .record) {
            if (b != .record or !a.record.kind.eql(b.record.kind) or a.record.fields.len != b.record.fields.len) return false;
            const count = a.record.fields.len;
            if (count == 0) continue;
            const visited = try seen.getOrPut(self.gpa, .{ .left = @intFromPtr(a.record), .right = @intFromPtr(b.record), .length = count, .kind = .record });
            if (visited.found_existing) continue;
            try pending.append(self.gpa, .{ .record = .{ .left = a.record, .right = b.record, .remaining = count } });
            continue;
        }
        if (types.sequence(a)) |items| {
            const other = types.sequence(b) orelse return false;
            const count = items.len();
            if (count != other.len()) return false;
            if (count == 0) continue;
            if (items.storage()) |left_storage| if (other.storage()) |right_storage| {
                if (pending.items.len != 0 or seen.count() != 0) {
                    const visited = try seen.getOrPut(self.gpa, .{ .left = items.address(), .right = other.address(), .length = count });
                    if (visited.found_existing) continue;
                }
                if (try equalSameColumn(self, left_storage, right_storage)) |equal| {
                    if (!equal) return false;
                    continue;
                }
                if (pending.items.len == 0 and seen.count() == 0) {
                    _ = try seen.getOrPut(self.gpa, .{ .left = items.address(), .right = other.address(), .length = count });
                }
                try pending.append(self.gpa, .{ .list = .{ .left = items, .right = other, .remaining = count } });
                continue;
            };
            const visited = try seen.getOrPut(self.gpa, .{ .left = items.address(), .right = other.address(), .length = count });
            if (visited.found_existing) continue;
            try pending.append(self.gpa, .{ .list = .{ .left = items, .right = other, .remaining = count } });
            continue;
        }
        const equal = (numeric.primitiveEqual(a, b) catch |err| return switch (err) {
            error.IncompatibleValues => self.fail("comparison requires compatible values", .{}),
            error.NotOrderable => self.fail("ordering requires numbers or strings", .{}),
            else => |num_err| failures.numericFailure(self, num_err),
        }).?;
        if (!equal) return false;
    }
    return true;
}

/// Compare two equal-length non-empty homogeneous columns in reverse element
/// order while preserving exact instruction budget and leaf validation.
fn equalSameColumn(self: *Machine, left: *const types.List.Storage, right: *const types.List.Storage) Error!?bool {
    if (std.meta.activeTag(left.column) != std.meta.activeTag(right.column)) return null;
    const count = left.len();
    const limit = @min(count, self.remaining());
    switch (left.column) {
        .unit, .none => {},
        .int => |a| {
            const b = right.column.int.items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                if (a.items[idx] != b[idx]) {
                    self.steps += checked + 1;
                    return false;
                }
            }
        },
        .number => |a| {
            const b = right.column.number.items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                const av = a.items[idx];
                const bv = b[idx];
                if (av != bv or !std.math.isFinite(av)) {
                    self.steps += checked + 1;
                    if (!std.math.isFinite(av) or !std.math.isFinite(bv)) return self.fail("arithmetic produced a non-finite value", .{});
                    return false;
                }
            }
        },
        .quantity => |a| {
            const b = right.column.quantity.items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                const av = a.items[idx];
                const bv = b[idx];
                if (!std.math.isFinite(av.value) or !std.math.isFinite(bv.value)) {
                    self.steps += checked + 1;
                    return self.fail("arithmetic produced a non-finite quantity", .{});
                }
                const order = types.units.compare(av, bv) catch |err| {
                    self.steps += checked + 1;
                    return failures.numericFailure(self, err);
                };
                if (order != .eq) {
                    self.steps += checked + 1;
                    return false;
                }
            }
        },
        .boolean => |a| {
            const b = right.column.boolean.items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                if (a.items[idx] != b[idx]) {
                    self.steps += checked + 1;
                    return false;
                }
            }
        },
        .string => |a| {
            const b = right.column.string.items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                if (!std.mem.eql(u8, a.items[idx], b[idx])) {
                    self.steps += checked + 1;
                    return false;
                }
            }
        },
        inline .vec2, .vec3 => |a, tag| {
            const b = @field(right.column, @tagName(tag)).items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                const av = a.items[idx];
                const bv = b[idx];
                if (!std.meta.eql(av, bv) or !av.isFinite()) {
                    self.steps += checked + 1;
                    if (!av.isFinite() or !bv.isFinite()) return self.fail("arithmetic produced a non-finite vector", .{});
                    return false;
                }
            }
        },
        .handle => |a| {
            const b = right.column.handle.items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                const av = a.items[idx];
                const bv = b[idx];
                self.steps += 1;
                try validation.checkFiniteLeaf(self, .{ .handle = av });
                try validation.checkFiniteLeaf(self, .{ .handle = bv });
                if (!av.eql(bv)) return false;
            }
            if (limit < count) return self.exhausted();
            return true;
        },
        inline .function, .object => |a, tag| {
            const b = @field(right.column, @tagName(tag)).items;
            for (0..limit) |checked| {
                const idx = count - 1 - checked;
                if (!std.meta.eql(a.items[idx], b[idx])) {
                    self.steps += checked + 1;
                    return false;
                }
            }
        },
        .omitted, .list, .dict, .record, .mixed => return null,
    }
    try self.charge(count);
    return true;
}

test "arithmetic lists pairs and finite errors execute without a native library" {
    var program = try testProgram(&.{.{ .name = "script", .code = &.{
        ins(.constant, 0), ins(.constant, 1), ins(.make_vec2, 0), ins(.constant, 1), ins(.multiply, 0), ins(.store_global, 0),
        ins(.constant, 2), ins(.constant, 1), ins(.make_list, 2), ins(.constant, 3), ins(.index, 0),    ins(.store_global, 1),
        ins(.halt, 0),
    }, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{ .{ .int = 3 }, .{ .int = 2 }, .{ .string = "first" }, .{ .int = 0 } }, &.{ "point", "first" }, &.{ .vec2, .string });
    defer program.deinit();
    var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    const point = machine.getGlobal("point").?.vec2;
    try std.testing.expectEqual(@as(f64, 6), point.x);
    try std.testing.expectEqual(@as(f64, 4), point.y);
    try std.testing.expectEqualStrings("first", machine.getGlobal("first").?.string);
    const negative = try negate(&machine, .{ .int = 3 });
    try std.testing.expectEqual(-3, negative.local.int);
    const sum = try arithmetic(&machine, .add, negative.local, .{ .int = 5 });
    try std.testing.expectEqual(2, sum.local.int);
    const joined = try arithmetic(&machine, .add, .{ .string = "one" }, .{ .string = "two" });
    try std.testing.expectEqualStrings("onetwo", joined.local.string);
    try std.testing.expectError(error.RuntimeFailed, arithmetic(&machine, .multiply, .{ .number = 1e308 }, .{ .number = 1e308 }));
}

test "list equality terminates on cycles and native sequences become owned lists" {
    const compiler = @import("../compiler.zig");
    const Native = struct {
        fn call(_: ?*anyopaque, allocator: std.mem.Allocator, id: builtin.Id, _: []const Value, _: ?*Machine) !Value {
            if (id != .bounds) return error.UnexpectedBuiltin;
            const shared = try allocator.dupe(Value, &.{.{ .int = 1 }});
            const rows = try allocator.dupe(Value, &.{ types.listView(shared), types.listView(shared) });
            return types.listView(rows);
        }
    };
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?source.Diagnostic = null;
        var program = try compiler.compile(std.testing.allocator,
            \\import object.bounds
            \\a:=[];a+=[a]
            \\b:=[];b+=[b]
            \\same:=a==b
            \\different:=a==[[]]
            \\rows:=bounds(0)
            \\row:=rows[0]
            \\row+=2
            \\shared:=len(rows[1])
            \\contents:=rows==[[1,2],[1,2]]
        , "list-graphs.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        for (0..2) |_| {
            var machine = try Machine.init(std.testing.allocator, &program, .{ .vtable = &.{ .callBuiltin = Native.call } }, .{});
            defer machine.deinit();
            _ = try machine.execute(&.{});
            try std.testing.expect(machine.getGlobal("same").?.boolean);
            try std.testing.expect(!machine.getGlobal("different").?.boolean);
            try std.testing.expectEqual(@as(i64, 2), machine.getGlobal("shared").?.int);
            try std.testing.expect(machine.getGlobal("contents").?.boolean);
            try std.testing.expectEqual(machine.identity, machine.getGlobal("rows").?.list.owned.owner);
        }
    }
}

test "unary positive preserves numbers pairs and linear handles but checks dynamic types" {
    const accepted = [_]Value{
        .{ .int = 7 },                                     .{ .number = 2.5 },                              .{ .vec2 = .{ .x = 1, .y = 2 } },
        .{ .handle = .{ .kind = .variable, .index = 0 } }, .{ .handle = .{ .kind = .linear, .index = 1 } },
    };
    for (accepted) |value| {
        var program = try testProgram(&.{.{ .name = "script", .code = &.{ ins(.constant, 0), ins(.positive, 0), ins(.store_global, 0), ins(.halt, 0) }, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{value}, &.{"result"}, &.{value.valueType()});
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expect(try valuesEqual(&machine, value, machine.getGlobal("result").?));
    }
    const compiler = @import("../compiler.zig");
    const rejected = [_][]const u8{ "v:=[true][0];result:=+v", "v:=[\"text\"][0];result:=+v", "v:=[[1]][0];result:=+v" };
    for (rejected) |input| {
        var diagnostic: ?source.Diagnostic = null;
        var program = try compiler.compile(std.testing.allocator, input, "positive.huak", .{}, &diagnostic);
        defer program.deinit();
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "unary +") != null);
    }
}
