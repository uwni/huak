//! Formatting values, and the builtins print, int, float and str.
const std = @import("std");
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const Type = types.Type;
const Runtime = @import("../Runtime.zig");
const conversions = @import("conversions.zig");
const number = conversions.number;
const numeric = types.asNumber;

/// Printing and the conversions int, float and str.
pub fn invoke(self: *Runtime, a: std.mem.Allocator, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    switch (id) {
        .print => {
            if (self.task_borrow != null) return error.TaskSideEffect;
            const message = try formatValue(a, arg.value);
            try self.printed.appendSlice(self.gpa, message);
            try self.printed.append(self.gpa, '\n');
            return .unit;
        },
        .to_int => return .{ .int = switch (arg.value) {
            .int => |v| v,
            .number, .quantity => blk: {
                const v = try numeric(arg.value);
                if (!std.math.isFinite(v) or v < -0x1p63 or v >= 0x1p63) return error.IntegerOverflow;
                break :blk @intFromFloat(v);
            },
            .string => |v| try std.fmt.parseInt(i64, v, 10),
            else => return error.TypeMismatch,
        } },
        .to_number => return number(switch (arg.value) {
            .string => |v| try std.fmt.parseFloat(f64, v),
            else => try numeric(arg.value),
        }),
        .to_string => return .{ .string = try formatValue(a, arg.value) },
        else => comptime unreachable,
    }
}

pub const FormatError = std.mem.Allocator.Error || error{ ValueNestingTooDeep, ValueFormattingLimit, InvalidValue };
const max_bytes = 8 * 1024 * 1024;

/// These values occupy one span, either borrowed or held in a decimal buffer.
const Decimal = [std.fmt.count("{d}", .{std.math.minInt(i64)})]u8;

fn plain(value: Value, buffer: *Decimal) ?[]const u8 {
    return switch (value) {
        .unit => "()",
        .none => "none",
        .boolean => |x| if (x) "true" else "false",
        .string => |x| x,
        .int => |x| buffer[0..std.fmt.printInt(buffer, x, 10, .lower, .{})],
        .object => "<object>",
        else => null,
    };
}

/// Only aggregate calls on the current recursion path have an identity.
/// Siblings can share a node without forming a cycle.
const Ancestor = struct {
    parent: ?*const Ancestor,
    address: usize,
    len: usize = 0,
    kind: enum { list, dict, record } = .list,

    fn repeats(self: *const Ancestor) bool {
        var prev = self.parent;
        while (prev) |node| : (prev = node.parent) {
            if (node.address == self.address and node.kind == self.kind and node.len == self.len) return true;
        }
        return false;
    }
};

/// Bound native work performed by one VM instruction. Lists may share nested
/// values, so a small input graph can otherwise expand into unbounded output.
pub fn formatValue(a: std.mem.Allocator, value: Value) FormatError![]const u8 {
    var buffer: Decimal = undefined;
    if (plain(value, &buffer)) |bytes| {
        if (bytes.len > max_bytes) return error.ValueFormattingLimit;
        return a.dupe(u8, bytes);
    }
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(a);
    var remaining: usize = 100_000;
    try appendValue(a, &result, value, 0, &remaining, null);
    return result.toOwnedSlice(a);
}

test "standalone text uses exact storage and the same limits and decimal digits as nested values" {
    const t = std.testing;
    const min: Value = .{ .int = std.math.minInt(i64) };
    const expected = "-9223372036854775808";
    var bytes: [expected.len]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    try t.expectEqualStrings(expected, try formatValue(fixed.allocator(), min));
    const list = try formatValue(t.allocator, types.listView(&.{min}));
    defer t.allocator.free(list);
    try t.expectEqualStrings("[" ++ expected ++ "]", list);

    const oversized = try t.allocator.alloc(u8, max_bytes + 1);
    defer t.allocator.free(oversized);
    try t.expectError(error.ValueFormattingLimit, formatValue(t.allocator, .{ .string = oversized }));
}

test "aggregate runtime formatting marks mixed cycles and preserves dictionary order" {
    const a = std.testing.allocator;
    var dict: types.Dict = .{};
    defer dict.entries.deinit(a);
    var fields = [_]Value{.{ .dict = &dict }};
    var record_value: types.Record = .{ .kind = Type.record(0), .fields = &fields };
    try dict.entries.put(a, "tag", .{ .int = 1 });
    try dict.entries.put(a, "cycle", .{ .record = &record_value });
    const rendered = try formatValue(a, .{ .dict = &dict });
    defer a.free(rendered);
    try std.testing.expectEqualStrings("{\"tag\": 1, \"cycle\": struct{{...}}}", rendered);
    const none_text = try formatValue(a, .none);
    defer a.free(none_text);
    try std.testing.expectEqualStrings("none", none_text);
    try std.testing.expectError(error.InvalidValue, formatValue(a, .omitted));
    var escaped: types.Dict = .{};
    defer escaped.entries.deinit(a);
    try escaped.entries.put(a, "quote\"\\\n", .unit);
    const quoted = try formatValue(a, .{ .dict = &escaped });
    defer a.free(quoted);
    try std.testing.expectEqualStrings("{\"quote\\\"\\\\\\n\": ()}", quoted);
}

test "aggregate runtime formatting enforces the existing graph budget and releases allocations" {
    const Check = struct {
        fn run(allocator: std.mem.Allocator, value: Value) !void {
            const text = try formatValue(allocator, value);
            defer allocator.free(text);
        }
    };
    var dict: types.Dict = .{};
    defer dict.entries.deinit(std.testing.allocator);
    try dict.entries.put(std.testing.allocator, "self", .{ .dict = &dict });
    try dict.entries.put(std.testing.allocator, "list", types.listView(&.{ .{ .int = 1 }, .{ .int = 2 } }));
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Check.run, .{Value{ .dict = &dict }});
    var doubled: [20][2]Value = undefined;
    for (&doubled, 0..) |*level, index| level.* = if (index == 0) .{ .unit, .unit } else .{ types.listView(&doubled[index - 1]), types.listView(&doubled[index - 1]) };
    try std.testing.expectError(error.ValueFormattingLimit, formatValue(std.testing.allocator, types.listView(&doubled[doubled.len - 1])));
}

test "list formatting preserves contents and marks cycles without exposing identity" {
    const a = std.testing.allocator;
    var identity: types.Ownership = .{};
    var cyclic: types.List.Owned = .{ .owner = &identity };
    defer cyclic.values.deinit(a);
    try cyclic.values.append(a, .{ .list = .{ .owned = &cyclic } });
    const rendered = try formatValue(a, .{ .list = .{ .owned = &cyclic } });
    defer a.free(rendered);
    try std.testing.expectEqualStrings("[[...]]", rendered);
    var view: [1]Value = undefined;
    view[0] = types.listView(&view);
    const borrowed = try formatValue(a, types.listView(&view));
    defer a.free(borrowed);
    try std.testing.expectEqualStrings(rendered, borrowed);
}

test "formatting distinguishes shared siblings and charges vector children at the depth limit" {
    const t = std.testing;
    const child = types.listView(&.{.{ .int = 7 }});
    const shared = try formatValue(t.allocator, types.listView(&.{ child, child }));
    defer t.allocator.free(shared);
    try t.expectEqualStrings("[[7], [7]]", shared);

    var levels: [257]Value = undefined;
    levels[0] = .none;
    for (1..levels.len) |i| levels[i] = types.listView(levels[i - 1 .. i]);
    const boundary = try formatValue(t.allocator, levels[256]);
    defer t.allocator.free(boundary);
    const open: [256]u8 = @splat('[');
    const close: [256]u8 = @splat(']');
    try t.expectEqualStrings(&(open ++ "none".* ++ close), boundary);
    levels[0] = .{ .vec2 = .zero };
    try t.expectError(error.ValueNestingTooDeep, formatValue(t.allocator, levels[256]));
    levels[0] = levels[256];
    const cycle = try formatValue(t.allocator, levels[256]);
    defer t.allocator.free(cycle);
    try t.expectEqualStrings(&(open ++ "[...]".* ++ close), cycle);
}

fn appendBytes(a: std.mem.Allocator, output: *std.ArrayList(u8), bytes: []const u8) FormatError!void {
    if (bytes.len > max_bytes - output.items.len) return error.ValueFormattingLimit;
    try output.appendSlice(a, bytes);
}

fn appendQuoted(a: std.mem.Allocator, output: *std.ArrayList(u8), text: []const u8) FormatError!void {
    try appendBytes(a, output, "\"");
    var begin: usize = 0;
    for (text, 0..) |character, index| {
        const escaped: ?[]const u8 = switch (character) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (escaped) |bytes| {
            try appendBytes(a, output, text[begin..index]);
            try appendBytes(a, output, bytes);
            begin = index + 1;
        }
    }
    try appendBytes(a, output, text[begin..]);
    try appendBytes(a, output, "\"");
}

fn appendValue(a: std.mem.Allocator, output: *std.ArrayList(u8), value: Value, depth: usize, remaining: *usize, parent: ?*const Ancestor) FormatError!void {
    if (depth > 256) return error.ValueNestingTooDeep;
    if (remaining.* == 0) return error.ValueFormattingLimit;
    remaining.* -= 1;
    switch (value) {
        .list => |list| {
            const path: Ancestor = .{ .parent = parent, .address = list.address(), .len = list.len() };
            if (path.repeats()) return appendBytes(a, output, "[...]");
            try appendBytes(a, output, "[");
            for (0..list.len()) |index| {
                if (index != 0) try appendBytes(a, output, ", ");
                try appendValue(a, output, list.get(index), depth + 1, remaining, &path);
            }
            try appendBytes(a, output, "]");
        },
        .dict => |dict| {
            const path: Ancestor = .{ .parent = parent, .address = @intFromPtr(dict), .kind = .dict };
            if (path.repeats()) return appendBytes(a, output, "{...}");
            try appendBytes(a, output, "{");
            for (dict.entries.keys(), dict.entries.values(), 0..) |key, item, index| {
                if (index != 0) try appendBytes(a, output, ", ");
                try appendQuoted(a, output, key);
                try appendBytes(a, output, ": ");
                try appendValue(a, output, item, depth + 1, remaining, &path);
            }
            try appendBytes(a, output, "}");
        },
        .record => |record_value| {
            const path: Ancestor = .{ .parent = parent, .address = @intFromPtr(record_value), .kind = .record };
            if (path.repeats()) return appendBytes(a, output, "struct{...}");
            try appendBytes(a, output, "struct{");
            for (record_value.fields, 0..) |item, index| {
                if (index != 0) try appendBytes(a, output, ", ");
                try appendValue(a, output, item, depth + 1, remaining, &path);
            }
            try appendBytes(a, output, "}");
        },
        inline .vec2, .vec3 => |x| {
            try appendBytes(a, output, "(");
            try appendValue(a, output, x.component(x.x), depth + 1, remaining, parent);
            try appendBytes(a, output, ", ");
            try appendValue(a, output, x.component(x.y), depth + 1, remaining, parent);
            if (@hasField(@TypeOf(x), "z")) {
                try appendBytes(a, output, ", ");
                try appendValue(a, output, x.component(x.z), depth + 1, remaining, parent);
            }
            try appendBytes(a, output, ")");
        },
        else => try appendLeaf(a, output, value),
    }
}

/// Only the leaf needs a formatting buffer, even at the nesting limit.
noinline fn appendLeaf(a: std.mem.Allocator, output: *std.ArrayList(u8), value: Value) FormatError!void {
    var buffer: [4096]u8 = undefined;
    switch (value) {
        .list, .dict, .record, .vec2, .vec3 => unreachable,
        .omitted => return error.InvalidValue,
        .unit, .none, .boolean, .string, .int, .object => try appendBytes(a, output, plain(value, buffer[0..@sizeOf(Decimal)]).?),
        .number => |x| try appendBytes(a, output, std.mem.print(&buffer, "{d}", .{x}) catch return error.ValueFormattingLimit),
        .quantity => |x| {
            try appendBytes(a, output, std.mem.print(&buffer, "{d}", .{x.value}) catch return error.ValueFormattingLimit);
            if (x.dimension.length != 0) {
                try appendBytes(a, output, "mm");
                if (x.dimension.length != 1) try appendBytes(a, output, std.mem.print(&buffer, "^{d}", .{x.dimension.length}) catch return error.ValueFormattingLimit);
            }
            if (x.dimension.angle != 0) {
                if (x.dimension.length != 0) try appendBytes(a, output, " ");
                try appendBytes(a, output, "rad");
                if (x.dimension.angle != 1) try appendBytes(a, output, std.mem.print(&buffer, "^{d}", .{x.dimension.angle}) catch return error.ValueFormattingLimit);
            }
        },
        .function => |x| try appendBytes(a, output, std.mem.print(&buffer, "<function:{s}:{d}>", .{ @tagName(x), switch (x) {
            .bytecode, .native => |i| i,
            .bound => |bound| switch (bound.target) {
                .bytecode, .native => |i| i,
            },
        } }) catch return error.ValueFormattingLimit),
        .handle => |x| try appendBytes(a, output, std.mem.print(&buffer, "<{s}:{d}>", .{ x.kind.name(), x.index }) catch return error.ValueFormattingLimit),
    }
}

test "integer conversion accepts both float representations through a native call" {
    const compiler = @import("../compiler.zig");
    const Machine = @import("../Machine.zig");
    const t = std.testing;
    var unused_library: @import("libtypst").Library = undefined;
    var runtime = try Runtime.init(t.allocator, t.allocator, &unused_library, .{});
    defer runtime.deinit();
    const source = "fn narrow(x:float)->int; int(x); end; probe:=narrow";
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compiler.Diagnostic = null;
        var program = try compiler.compile(t.allocator, source, "convert.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, runtime.host(), .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const probe = vm.getGlobal("probe").?;
        for ([_]f64{ 2.5, -2.5, -0.0, -0x1p63, 0x1.fffffffffffffp62 }) |x| {
            const expected: i64 = @intFromFloat(x);
            for ([_]Value{ .{ .number = x }, .{ .quantity = .{ .value = x } } }) |input| {
                try t.expectEqual(expected, (try vm.invokeFunction(probe, &.{input})).int);
            }
        }
    }
    for ([_]f64{ 0x1p63, -0x1.0000000000001p63, std.math.nan(f64) }) |x| {
        try t.expectError(error.IntegerOverflow, invoke(&runtime, t.allocator, .to_int, .{ .value = .{ .quantity = .{ .value = x } } }));
    }
    const length: Value = .{ .quantity = try types.units.applyUnit(4, .mm) };
    try t.expectError(error.TypeMismatch, invoke(&runtime, t.allocator, .to_int, .{ .value = length }));
}
