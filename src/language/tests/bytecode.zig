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

test "bytecode instruction and compact location entry stay 12 bytes" {
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(bc.Instruction));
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
    const map = try bc.SourceMap.init(arena.allocator(), &input);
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

    const empty = try bc.SourceMap.init(arena.allocator(), &.{});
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
    const map = try bc.SourceMap.init(arena.allocator(), &input);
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
    const compact = try bc.SourceMap.init(allocator, &compact_input);
    switch (compact) {
        .compact => |entries| allocator.free(entries),
        .wide => |entries| allocator.free(entries),
    }
    if (std.math.add(usize, std.math.maxInt(u32), 1)) |wide_offset| {
        const wide_input = [_]bc.Location{
            .{ .module = 0, .span = .{ .start = wide_offset, .end = wide_offset + 5 } },
        };
        const wide = try bc.SourceMap.init(allocator, &wide_input);
        switch (wide) {
            .compact => |entries| allocator.free(entries),
            .wide => |entries| allocator.free(entries),
        }
    } else |_| {}
}

test "SourceMap.init releases allocations on failure for compact and wide tables" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, sourceMapAllocationCase, .{});
}
