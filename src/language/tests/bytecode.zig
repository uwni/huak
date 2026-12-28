//! Tests of SoA instruction layout and compact/wide source-location maps.
const std = @import("std");
const bc = @import("../bytecode.zig");

test "bytecode block layout agrees with boundaries for joins, back edges and unreachable instructions" {
    const t = std.testing;
    const code = [_]bc.Instruction{
        .{ .op = .constant },              .{ .op = .jump_if_false, .a = 5 },
        .{ .op = .constant },              .{ .op = .jump, .a = 5 },
        .{ .op = .return_value },          .{ .op = .constant },
        .{ .op = .jump_if_false, .a = 1 }, .{ .op = .halt },
        .{ .op = .jump, .a = 50 },         .{ .op = .halt },
    };
    const starts = try bc.blockStarts(t.allocator, &code);
    defer t.allocator.free(starts);
    const boundaries = [_]usize{ 0, 1, 2, 4, 5, 7, 8, 9, 10 };
    inline for (.{ u16, usize }) |Index| {
        const Block = struct { start: Index, end: Index, visited: bool = false };
        var owners: [code.len]Index = undefined;
        const blocks = try bc.blockLayout(Block, t.allocator, &code, &owners);
        defer t.allocator.free(blocks);
        try t.expectEqual(boundaries.len - 1, blocks.len);
        for (blocks, 0..) |block, index| {
            try t.expectEqual(boundaries[index], block.start);
            try t.expectEqual(boundaries[index + 1], block.end);
            try t.expect(!block.visited);
            for (block.start..block.end) |ip| {
                try t.expectEqual(index, owners[ip]);
                try t.expectEqual(ip == block.start, starts[ip]);
            }
        }
    }
}

test "bytecode block layout bounds include the exclusive end" {
    const t = std.testing;
    const Block = struct { start: u8, end: u8 };
    const code: [256]bc.Instruction = @splat(.{ .op = .halt });
    var owners: [code.len]u8 = undefined;
    for ([_]usize{ 0, 255 }) |n| {
        const blocks = try bc.blockLayout(Block, t.allocator, code[0..n], owners[0..n]);
        defer t.allocator.free(blocks);
        try t.expectEqual(n, blocks.len);
        for (blocks, 0..) |b, i| try t.expectEqual(i + 1, b.end);
    }
    try t.expectError(error.BytecodeCapacity, bc.blockLayout(Block, t.allocator, &code, &owners));
    const WideEnd = struct { start: u8, end: u16 };
    const full = try bc.blockLayout(WideEnd, t.allocator, &code, &owners);
    defer t.allocator.free(full);
    try t.expectEqual(255, owners[255]);
    try t.expectEqual(256, full[255].end);
    try t.expectError(error.OutOfMemory, bc.blockLayout(Block, t.failing_allocator, code[0..1], owners[0..1]));
}

test "compact location entries stay 12 bytes" {
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(bc.SourceMap.Entry));
}

test "SourceMap stores 32-bit spans compactly and resolves inherited and explicit modules" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const boundary: usize = std.math.maxInt(u32);
    const input = [_]bc.Location{
        .{ .module = std.math.maxInt(u32), .span = .{ .start = 10, .end = 25 } },
        .{ .module = 3, .span = .{ .start = 0, .end = boundary } },
        .{ .module = 0, .span = .{ .start = boundary, .end = boundary } },
    };
    const map = try bc.SourceMap.init(arena.allocator(), 0, &input);
    try std.testing.expect(map == .compact);
    try std.testing.expectEqual(@as(usize, input.len), map.compact.len);

    const function: bc.Function = .{
        .module = 2,
        .name = "f",
        .code = &.{ .{ .op = .constant }, .{ .op = .pop }, .{ .op = .halt } },
        .locations = map,
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
    };
    try std.testing.expectEqualDeep(bc.Location{ .module = 2, .span = .{ .start = 10, .end = 25 } }, function.location(0));
    try std.testing.expectEqualDeep(bc.Location{ .module = 3, .span = .{ .start = 0, .end = boundary } }, function.location(1));
    try std.testing.expectEqualDeep(bc.Location{ .module = 0, .span = .{ .start = boundary, .end = boundary } }, function.location(2));
    // Out-of-bounds addresses inherit the function module with an empty span.
    try std.testing.expectEqualDeep(bc.Location{ .module = 2, .span = .{ .start = 0, .end = 0 } }, function.location(3));

    const empty = try bc.SourceMap.init(arena.allocator(), 0, &.{});
    try std.testing.expect(empty == .compact);
    try std.testing.expectEqual(@as(usize, 0), empty.compact.len);
    const unlocated: bc.Function = .{
        .module = 5,
        .name = "empty",
        .code = &.{.{ .op = .halt }},
        .locations = empty,
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
    };
    try std.testing.expectEqualDeep(bc.Location{ .module = 5, .span = .{ .start = 0, .end = 0 } }, unlocated.location(0));
}

test "SourceMap promotes spans exceeding 32-bit offsets without truncation" {
    const wide_start = std.math.add(usize, std.math.maxInt(u32), 1) catch return;
    const wide_end = wide_start + 77;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const input = [_]bc.Location{
        .{ .module = 1, .span = .{ .start = 5, .end = 9 } },
        .{ .module = std.math.maxInt(u32), .span = .{ .start = wide_start, .end = wide_end } },
        .{ .module = 4, .span = .{ .start = 0, .end = wide_start } },
    };
    const map = try bc.SourceMap.init(arena.allocator(), 0, &input);
    try std.testing.expect(map == .wide);
    try std.testing.expectEqual(@as(usize, input.len), map.wide.len);

    const function: bc.Function = .{
        .module = 7,
        .name = "wide",
        .code = &.{ .{ .op = .constant }, .{ .op = .pop }, .{ .op = .halt } },
        .locations = map,
        .parameters = &.{},
        .result = .unit,
        .local_types = &.{},
    };
    try std.testing.expectEqualDeep(bc.Location{ .module = 1, .span = .{ .start = 5, .end = 9 } }, function.location(0));
    try std.testing.expectEqualDeep(bc.Location{ .module = 7, .span = .{ .start = wide_start, .end = wide_end } }, function.location(1));
    try std.testing.expectEqualDeep(bc.Location{ .module = 4, .span = .{ .start = 0, .end = wide_start } }, function.location(2));
    try std.testing.expectEqualDeep(bc.Location{ .module = 7, .span = .{ .start = 0, .end = 0 } }, function.location(3));
}

fn sourceMapAllocationCase(allocator: std.mem.Allocator) !void {
    const compact_input = [_]bc.Location{
        .{ .module = 0, .span = .{ .start = 1, .end = 2 } },
        .{ .module = 1, .span = .{ .start = 3, .end = 4 } },
    };
    const compact = try bc.SourceMap.init(allocator, 0, &compact_input);
    switch (compact) {
        inline else => |entries| allocator.free(entries),
    }
    if (std.math.add(usize, std.math.maxInt(u32), 1)) |wide_offset| {
        const wide_input = [_]bc.Location{
            .{ .module = 0, .span = .{ .start = wide_offset, .end = wide_offset + 5 } },
        };
        const wide = try bc.SourceMap.init(allocator, 0, &wide_input);
        switch (wide) {
            inline else => |entries| allocator.free(entries),
        }
    } else |_| {}
}

test "SourceMap.init releases allocations on failure for compact and wide tables" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sourceMapAllocationCase, .{});
}

fn indexedFunction() bc.Function {
    return .{
        .module = 7,
        .name = "indexed",
        .frame_len = 3,
        .parameters = &.{.int},
        .local_types = &.{ .int, .number },
        .result = .unit,
        .code = &.{
            .{ .op = .multiply, .mode = .int, .dst = 2, .address = .{ .left = .local, .right = .global } },
            .{ .op = .add, .mode = .int, .a = 2, .dst = 1, .address = .{ .right = .constant, .bind = .to_number } },
            .{ .op = .halt, .mode = .tagged },
        },
        .extra_pcs = &.{ 0, 0, 1, 1 },
    };
}

test "indexed locations recover each logical origin, operation site and exclusive end" {
    const t = std.testing;
    const absent: bc.Location = .{ .module = 7 };
    for ([_]usize{ 0, std.math.maxInt(usize) - 8 }) |base| {
        var origins: [7]bc.Location = undefined;
        for (&origins, 0..) |*location, i| location.* = .{
            .module = if (i == 2 or i == 4) std.math.maxInt(u32) else @intCast(i),
            .span = .{ .start = base + i, .end = base + i + 1 },
        };
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var f = indexedFunction();
        f.locations = try bc.SourceMap.init(arena.allocator(), 0, &origins);
        try t.expectEqual(base > std.math.maxInt(u32), f.locations == .wide);
        try t.expect(f.validSteps());
        try t.expectEqual(7, f.firstStep(f.code.len));
        try t.expectEqual(3, f.firstStep(2) - f.firstStep(1));
        for ([_]usize{ 0, 3, 6 }, [_]usize{ 2, 4, 6 }, 0..) |start, op, pc| {
            try t.expectEqual(start, f.firstStep(pc));
            try t.expectEqual(base + op, f.location(pc).span.start);
            try t.expectEqual(if (op == 6) @as(u32, 6) else 7, f.location(pc).module);
            for (start..f.firstStep(pc + 1), 0..) |i, offset| {
                var expected = origins[i];
                if (i == op and op != 6) expected.module = 7;
                try t.expectEqualDeep(expected, f.eventLocation(pc, @intCast(offset)));
                const site = f.addressOf(i).?;
                try t.expectEqual(pc, site.ip);
                try t.expectEqual(offset, site.offset);
                try t.expectEqualDeep(f.code[pc].event(@intCast(offset)), f.logicalEvent(i));
            }
            try t.expectEqualDeep(absent, f.eventLocation(pc, f.code[pc].address.steps()));
            try t.expectEqualDeep(absent, f.eventLocation(pc, std.math.maxInt(u32)));
        }
        try t.expectEqualDeep(absent, f.location(f.code.len));
        try t.expectEqual(3, f.addressOf(7).?.ip);
        try t.expectEqual(0, f.addressOf(7).?.offset);
        try t.expect(f.eventAddress(7) == null and f.eventAddress(8) == null);
        try t.expect(f.logicalEvent(7) == null and f.addressOf(8) == null);
        try t.expectEqualDeep(absent, f.eventLocation(std.math.maxInt(usize), 0));
    }
}

test "indexed locations reject missing, overlapping and overflowing columns" {
    const t = std.testing;
    const origins: [8]bc.Location = @splat(.{ .module = 2 });
    var f = indexedFunction();
    for ([_]usize{ 0, 1, 6, 8 }) |n| {
        f.locations = .{ .wide = origins[0..n] };
        try t.expect(!f.validSteps());
    }
    f.locations = .{ .wide = origins[0..7] };
    for ([_][]const u8{
        &.{},                               &.{0},            &.{ 0, 0, 1 },    &.{ 0, 0, 1, 1, 2 },
        &.{ 0, 1, 1, 1 },                   &.{ 0, 1, 0, 1 }, &.{ 0, 0, 1, 2 }, &.{ 0, 0, 1, 3 },
        &.{ 0, 0, 1, std.math.maxInt(u8) },
    }) |column| {
        f.extra_pcs = column;
        try t.expect(!f.validSteps());
        if (column.len != 4) try t.expectEqualDeep(bc.Location{ .module = 7 }, f.location(0));
    }
    f.extra_pcs = &.{ 0, 0, 1, 1 };
    var code = f.code[0..3].*;
    f.code = &code;
    try t.expect(f.validSteps());
    code[2].address.transfer = true;
    try t.expect(!f.validSteps());
    code[2].address.transfer = false;
    code[1].address.bind = @fromBackingInt(7);
    try t.expect(!f.validSteps());
}

test "ordinary hand-written functions may omit any suffix of the location column" {
    const t = std.testing;
    var f = indexedFunction();
    const code: [4]bc.Instruction = @splat(.{ .op = .halt, .mode = .tagged });
    f.code = &code;
    f.extra_pcs = &.{};
    const origins: [5]bc.Location = @splat(.{ .module = 2 });
    for (0..code.len + 1) |n| {
        f.locations = .{ .wide = origins[0..n] };
        try t.expect(f.validSteps());
        for (0..code.len) |pc| {
            try t.expectEqual(pc, f.firstStep(pc));
            try t.expectEqual(if (pc < n) @as(u32, 2) else 7, f.location(pc).module);
        }
        try t.expectEqual(code.len, f.firstStep(code.len));
    }
    f.locations = .{ .wide = &origins };
    try t.expect(!f.validSteps());
}

test "operand validation checks independent local, global, constant and temporary ranges" {
    const t = std.testing;
    var p = try @import("machine/testing.zig").registerProgram(&.{}, &.{.{ .int = 2 }}, &.{"g"}, &.{.int});
    defer p.deinit();
    var f = indexedFunction();
    const origins: [7]bc.Location = @splat(.{});
    f.locations = .{ .wide = &origins };
    var code = f.code[0..3].*;
    f.code = &code;
    for (0..code.len) |ip| _ = try f.validateOperands(&p, ip);
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, code.len));
    code[0].a = 2;
    try t.expectError(error.InvalidLocal, f.validateOperands(&p, 0));
    code[0].a = 0;
    code[0].b = 1;
    try t.expectError(error.InvalidGlobal, f.validateOperands(&p, 0));
    code[0].b = 0;
    code[0].dst = 1;
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, 0));
    code[1].b = 1;
    try t.expectError(error.InvalidConstant, f.validateOperands(&p, 1));
    code[1].b = 0;
    code[1].dst = 2;
    try t.expectError(error.InvalidLocal, f.validateOperands(&p, 1));
    code[1].dst = 1;
    code[1].a = 3;
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, 1));
    code[1] = .{ .op = .field, .mode = .tagged, .dst = 2 };
    try t.expectError(error.InvalidConstant, f.validateOperands(&p, 1));
    code[1] = .{ .op = .call, .mode = .tagged, .dst = 1, .address = .{ .transfer = true } };
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, 1));
    code[1] = .{ .op = .iterate_advance, .mode = .tagged, .dst = 2 };
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, 1));
    code[1] = .{ .op = .jump, .mode = .tagged, .a = 4 };
    try t.expectError(error.InvalidTarget, f.validateOperands(&p, 1));
    const saved = p.global_names;
    p.global_names = &.{};
    code[0].dst = 2;
    try t.expectError(error.InvalidGlobal, f.validateOperands(&p, 0));
    p.global_names = saved;
    p.readonly_globals = &.{true};
    code[1] = .{ .op = .store_global, .mode = .tagged };
    try t.expectError(error.InvalidGlobal, f.validateOperands(&p, 1));
}

test "mutable input windows exclude local slots but allow a local list target" {
    const t = std.testing;
    var p = try @import("machine/testing.zig").registerProgram(&.{}, &.{}, &.{}, &.{});
    defer p.deinit();
    var f = indexedFunction();
    var code = [_]bc.Instruction{.{ .op = .list_append_items, .mode = .tagged, .a = 1 }};
    f.code = &code;
    f.extra_pcs = &.{};
    f.frame_len = 2;
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, 0));
    f.frame_len = 3;
    code[0].dst = 1;
    const regs = try f.validateOperands(&p, 0);
    try t.expectEqualDeep(bc.Instruction.Window{ .base = 2, .len = 1 }, regs.writable_inputs.?);
    code[0] = .{ .op = .bind_arguments, .mode = .tagged, .dst = 1 };
    try t.expectError(error.InvalidRegister, f.validateOperands(&p, 0));
    code[0].dst = 2;
    try t.expectEqual(0, (try f.validateOperands(&p, 0)).writable_inputs.?.len);
}

test "a local source table preserves inclusive u16 bounds and promotes foreign modules" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const limit = std.math.maxInt(u16);
    const sites = [_]bc.Location{
        .{ .module = 3, .span = .{ .start = 0, .end = limit } },
        .{ .span = .{ .start = limit, .end = limit } },
    };
    var f = indexedFunction();
    f.module = 3;
    f.code = &.{ .{ .op = .constant }, .{ .op = .halt } };
    f.extra_pcs = &.{};
    f.locations = try .init(arena.allocator(), f.module, &sites);
    try t.expectEqual(4, @sizeOf(bc.SourceMap.Local));
    try t.expect(f.locations == .local);
    try t.expectEqualDeep(sites[0], f.location(0));
    try t.expectEqual(3, f.location(1).module);
    try t.expectEqualDeep(sites[1].span, f.location(1).span);
    f.locations = try .init(arena.allocator(), 2, &sites);
    try t.expect(f.locations == .compact);
    try t.expectEqualDeep(sites[0], f.location(0));
    f.locations = try .init(arena.allocator(), 3, &.{.{ .module = 3, .span = .{ .start = limit, .end = limit + 1 } }});
    try t.expect(f.locations == .compact);
    try t.expectEqual(limit + 1, f.location(0).span.end);
}

test "sparse event indices use the physical PC width and cover its last value" {
    const t = std.testing;
    for ([_]usize{ 256, 257, 65_536, 65_537 }) |count| {
        const logical = count + 1;
        const code = try t.allocator.alloc(bc.Instruction, logical - 1);
        defer t.allocator.free(code);
        @memset(code, .{ .op = .halt, .mode = .tagged });
        code[count - 1] = .{ .op = .load_local, .mode = .tagged, .address = .{ .bind = .tagged } };
        const locations = try t.allocator.alloc(bc.SourceMap.Local, logical);
        defer t.allocator.free(locations);
        @memset(locations, .{ .start = 3, .end = 9 });
        var f = indexedFunction();
        f.code = code;
        f.locations = .{ .local = locations };
        const bytes = try bc.Function.indexSteps(t.allocator, code, logical);
        defer t.allocator.free(bytes);
        f.extra_pcs = bytes;
        try t.expectEqual(@as(usize, if (count <= 256) 1 else if (count <= 65_536) 2 else 4), bytes.len);
        try t.expect(f.validSteps());
        try t.expectEqual(.store_local, f.logicalEvent(count).?.op);
        try t.expectEqual(count - 1, f.firstStep(code.len - 1));
        try t.expectEqual(code.len - 1, f.addressOf(logical - 1).?.ip);
        try t.expectEqual(3, f.location(code.len - 1).span.start);
        f.extra_pcs = bytes[0 .. bytes.len - 1];
        try t.expect(!f.validSteps());
        try t.expectEqual(0, f.location(code.len - 1).span.start);
    }
}
