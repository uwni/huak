//! Dictionaries, records, shallow copies, and index and field access.
const std = @import("std");
const bytecode = @import("../bytecode.zig");
const types = @import("../types.zig");
const Value = types.Value;
const Type = types.Type;
const Machine = @import("../Machine.zig");
const interpreter = @import("interpreter.zig");
const templates = @import("templates.zig");
const validation = @import("validation.zig");
const Result = @import("operators.zig").Result;
const lists = @import("lists.zig");
const Error = Machine.Error;

/// Reads a vector component, a record field or a native field.
pub fn readField(self: *Machine, instruction: bytecode.Instruction, object: Value) Error!Result {
    const name = try interpreter.stringConstant(self, instruction.a);
    if (object == .record) {
        const field = try recordField(self, object.record, name, instruction.b);
        if (!validation.verifiedInput(self, object)) try validation.checkStoredField(self, name, field.kind, field.value.*);
        return .{ .local = try templates.materialize(self, field.value.*) };
    }
    if (object.vectorField(name)) |component| {
        try validation.checkInput(self, component);
        return .{ .local = component };
    }
    if (self.host.vtable.field == null) return self.fail("unknown field '{s}' of {f}", .{ name, self.program.fmtType(object.valueType()) });
    try validation.checkInput(self, object);
    const kind = object.valueType().fieldType(name);
    const result = try Result.fromHost(self, self.native().field(self.arena.allocator(), object, name));
    if (kind) |expected| try validation.checkStoredField(self, name, expected, result.host);
    return result;
}

/// Writes a field of a record this execution owns.
pub fn writeField(self: *Machine, instruction: bytecode.Instruction, object: Value, value: Value) Error!void {
    const name = try interpreter.stringConstant(self, instruction.a);
    if (object == .record) {
        const field = try recordField(self, object.record, name, instruction.b);
        if (!self.identity.owns(object.record.owner)) return self.fail("cannot modify a borrowed struct", .{});
        field.value.* = try validation.assign(self, .tagged, value, field.kind);
    } else return self.fail("cannot assign field '{s}' of {s}", .{ name, object.valueType().name() });
}

/// The builtin adapter checked the graph. A new outer container
/// retains its children's runtime identities.
pub fn copyValidated(self: *Machine, input: Value) Error!Value {
    if (input == .list) return templates.materializeList(self, input.list, .copy);
    const value = try templates.materializeValidated(self, input);
    switch (value) {
        .dict => |dict| {
            const result = try allocateDict(self, dict.entries.count());
            for (dict.entries.keys(), dict.entries.values()) |key, item| {
                // Owned keys are immutable arena strings or static names,
                // just as in keys(dict). Foreign bytes remain borrowed.
                const name = if (dict.owner == self.identity) key else try self.arena.allocator().dupe(u8, key);
                result.entries.putAssumeCapacityNoClobber(name, item);
            }
            result.owner = self.identity;
            return .{ .dict = result };
        },
        .record => |record_value| {
            const result = try self.arena.allocator().create(types.Record);
            result.* = .{ .owner = self.identity, .kind = record_value.kind, .fields = try self.arena.allocator().dupe(Value, record_value.fields) };
            return .{ .record = result };
        },
        else => return self.fail("copy requires a list, dictionary or struct", .{}),
    }
}

/// Graph construction installs the owner only after every child is valid.
pub fn allocateDict(self: *Machine, count: usize) Error!*types.Dict {
    const a = self.arena.allocator();
    const dict = try a.create(types.Dict);
    dict.* = .{};
    // The complete key count is known. Reserve the columns exactly, then
    // let ArrayHashMap size its index. Incremental growth interleaved with
    // key allocations would retain old backing buffers in the VM arena.
    if (count != 0) {
        try dict.entries.entries.setCapacity(a, count);
        try dict.entries.ensureTotalCapacity(a, count);
    }
    return dict;
}

/// Native result columns have static keys and already materialized values.
/// Only the dictionary itself belongs to this execution.
pub fn namedDict(self: *Machine, comptime keys: []const []const u8, values: [keys.len]Value) Error!*types.Dict {
    const dict = try allocateDict(self, keys.len);
    inline for (keys, 0..) |key, i| {
        comptime {
            if (!std.unicode.utf8ValidateSlice(key)) @compileError("invalid field name");
            for (keys[0..i]) |other| if (std.mem.eql(u8, other, key)) @compileError("duplicate field name");
        }
        try validation.checkFinite(self, values[i]);
        dict.entries.putAssumeCapacityNoClobber(key, values[i]);
    }
    dict.owner = self.identity;
    return dict;
}

pub fn makeDict(self: *Machine, entries: []const Value) Error!Value {
    if (entries.len % 2 != 0) return self.fail("invalid bytecode dictionary entries", .{});
    const a = self.arena.allocator();
    const dict = try allocateDict(self, entries.len / 2);
    var i: usize = 0;
    while (i < entries.len) : (i += 2) {
        const key = entries[i];
        if (key != .string) return self.fail("dictionary key must be string", .{});
        if (!std.unicode.utf8ValidateSlice(key.string)) return self.fail("dictionary key must be valid UTF-8", .{});
        const entry = dict.entries.getOrPutAssumeCapacity(key.string);
        if (entry.found_existing) return self.fail("duplicate dictionary key '{s}'", .{key.string});
        entry.value_ptr.* = try validation.element(self, entries[i + 1]);
        entry.key_ptr.* = try a.dupe(u8, key.string);
    }
    dict.owner = self.identity;
    return .{ .dict = dict };
}

pub fn makeRecord(self: *Machine, index: u32, values: []const Value) Error!Value {
    if (index >= self.program.records.len) return self.fail("invalid bytecode struct index", .{});
    const descriptor = self.program.records[index];
    if (values.len != descriptor.fields.len) return self.fail("invalid field count for struct '{s}'", .{descriptor.name});
    const record_value = try self.arena.allocator().create(types.Record);
    record_value.* = .{ .kind = Type.record(index), .fields = try self.arena.allocator().alloc(Value, values.len) };
    for (record_value.fields, values, descriptor.fields) |*target, value, field| target.* = try validation.assign(self, .tagged, value, field.kind);
    record_value.owner = self.identity;
    return .{ .record = record_value };
}

pub inline fn recordDescriptor(self: *Machine, record_value: *const types.Record) Error!*const bytecode.Record {
    const index = record_value.kind.recordIndex() orelse return self.fail("invalid struct type", .{});
    if (index >= self.program.records.len) return self.fail("invalid struct type index", .{});
    const descriptor = &self.program.records[index];
    if (record_value.fields.len != descriptor.fields.len) return self.fail("invalid field count for struct '{s}'", .{descriptor.name});
    return descriptor;
}

const Field = struct { value: *Value, kind: Type };

inline fn recordField(self: *Machine, record_value: *const types.Record, name: []const u8, slot: u32) Error!Field {
    const descriptor = try recordDescriptor(self, record_value);
    if (slot != 0) {
        const index = slot - 1;
        if (index >= descriptor.fields.len or !std.mem.eql(u8, descriptor.fields[index].name, name)) return self.fail("invalid bytecode struct field slot", .{});
        return .{ .value = &record_value.fields[index], .kind = descriptor.fields[index].kind };
    }
    for (descriptor.fields, record_value.fields) |field, *value| {
        if (std.mem.eql(u8, field.name, name)) return .{ .value = value, .kind = field.kind };
    }
    return self.fail("unknown field '{s}' of struct '{s}'", .{ name, descriptor.name });
}

/// Ordered walks and repeated reads can use the same key slice as
/// the dictionary. Keep only the position, never a key or value.
pub const Lookup = struct {
    index: usize = 0,

    fn read(self: *Lookup, dict: *const types.Dict, key: []const u8) ?Value {
        const keys = dict.entries.keys();
        for ([_]usize{ self.index, self.index +| 1 }) |i| {
            if (i >= keys.len) break;
            if (keys[i].ptr == key.ptr and keys[i].len == key.len) {
                self.index = i;
                return dict.entries.values()[i];
            }
        }
        self.index = dict.entries.getIndex(key) orelse return null;
        return dict.entries.values()[self.index];
    }
};

pub fn readIndex(self: *Machine, object: Value, key: Value, lookup: *Lookup) Error!Value {
    if (object == .dict) {
        if (key != .string) return self.fail("dictionary key must be string", .{});
        const value = lookup.read(object.dict, key.string) orelse return self.fail("dictionary has no key '{s}'", .{key.string});
        return templates.materialize(self, value);
    }
    if (object != .list) return self.fail("indexing requires a list or dictionary", .{});
    if (key != .int) return self.fail("list index must be int", .{});
    const items = object.list;
    if (items.storage()) |storage| {
        const index = try lists.listIndex(self, key.int, storage.len());
        const value = @call(.always_inline, types.List.Storage.get, .{ storage, index });
        return templates.materialize(self, value);
    }
    return templates.materialize(self, items.view[try lists.listIndex(self, key.int, items.view.len)]);
}

pub fn setIndex(self: *Machine, object: Value, key: Value, input: Value) Error!void {
    if (object == .dict) {
        if (!self.identity.owns(object.dict.owner)) return self.fail("cannot modify a borrowed dictionary", .{});
        if (key != .string) return self.fail("dictionary key must be string", .{});
        if (!std.unicode.utf8ValidateSlice(key.string)) return self.fail("dictionary key must be valid UTF-8", .{});
        const value = try validation.element(self, input);
        const a = self.arena.allocator();
        const entry = try object.dict.entries.getOrPut(a, key.string);
        entry.value_ptr.* = value;
        if (!entry.found_existing) {
            // No callbacks between insertion and publication. Undo the
            // appended slot if copying the borrowed key runs out of memory.
            errdefer _ = object.dict.entries.pop();
            entry.key_ptr.* = try a.dupe(u8, key.string);
        }
        return;
    }
    const list = try lists.mutableList(self, object);
    if (key != .int) return self.fail("list index must be int", .{});
    const index = try lists.listIndex(self, key.int, list.len());
    const value = try validation.element(self, input);
    try list.set(self.arena.allocator(), index, value);
}

test "a dictionary position never retains the key or its value" {
    const t = std.testing;
    var dict: types.Dict = .{};
    defer dict.entries.deinit(t.allocator);
    const word = "abc";
    for (0..4) |n| try dict.entries.put(t.allocator, word[0..n], .{ .int = @intCast(n) });
    var cursor: Lookup = .{};
    for (0..4) |n| try t.expectEqual(@as(i64, @intCast(n)), cursor.read(&dict, word[0..n]).?.int);
    try dict.entries.put(t.allocator, word, .{ .int = 7 });
    try t.expectEqual(7, cursor.read(&dict, word).?.int);
    try t.expect(dict.entries.orderedRemove(""));
    try t.expectEqual(7, cursor.read(&dict, word).?.int);
    try t.expect(cursor.read(&dict, "") == null);

    var other: types.Dict = .{};
    defer other.entries.deinit(t.allocator);
    try other.entries.put(t.allocator, word, .{ .int = 9 });
    try t.expectEqual(9, cursor.read(&other, word).?.int);
    try t.expect(cursor.read(&other, word[0..1]) == null);
    const copy = try t.allocator.dupe(u8, word);
    defer t.allocator.free(copy);
    try t.expectEqual(9, cursor.read(&other, copy).?.int);
}
