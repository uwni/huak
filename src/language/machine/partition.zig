//! Materialize only the public decomposition. Neither expression roots nor
//! transient analysis frames escape into the execution's object graph.
const std = @import("std");
const builtin = @import("../builtin.zig");
const types = @import("../types.zig");
const Value = types.Value;
const Machine = @import("../Machine.zig");
const namedDict = @import("aggregates.zig").namedDict;
const math = @import("drawing").expr.partition;
const analysis = @import("../partition.zig");

fn string(text: []const u8) Value {
    return .{ .string = text };
}

const bounds = [_][]const u8{ "low", "high", "left_closed", "right_closed" };
fn interval(d: math.Interval) [bounds.len]Value {
    return .{ .{ .number = d.low }, .{ .number = d.high }, .{ .boolean = d.left_closed }, .{ .boolean = d.right_closed } };
}

fn endpoint(value: f64) Value {
    return if (std.math.isFinite(value)) .{ .number = value } else .none;
}

pub fn analyze(self: *Machine, comptime id: builtin.Id, args: builtin.Arguments(id)) Machine.Error!Value {
    const name = if (id == .expr_solve) "expr.solve" else if (id == .expr_roots) "expr.roots" else "expr.partition";
    const low = types.asNumber(args.low) catch unreachable;
    const high = types.asNumber(args.high) catch unreachable;
    if (low > high) return self.fail(name ++ " requires low <= high", .{});
    const query: analysis.Query = if (id == .expr_solve) .solve else if (id == .expr_roots) .roots else blk: {
        if (args.ymin == null and args.ymax == null) break :blk .{ .partition = null };
        const message = "expr.partition requires both ymin and ymax with ymin <= ymax";
        const min = types.asNumber(args.ymin orelse return self.fail(message, .{})) catch unreachable;
        const max = types.asNumber(args.ymax orelse return self.fail(message, .{})) catch unreachable;
        if (min > max) return self.fail(message, .{});
        break :blk .{ .partition = .{ .low = min, .high = max } };
    };
    const func = args.f.function;
    const target = func.target();
    if (target == .bytecode) _ = try @import("function_calls.zig").callable(self, target.bytecode);
    var arena = std.heap.ArenaAllocator.init(self.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ip: usize = 0;
    const result = analysis.analyze(a, self.gpa, self.program, self.module_states, func, .{ .low = low, .high = high }, query, &ip) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const function = &self.program.functions[target.bytecode];
        const site = function.eventAddress(ip) orelse return self.fail("invalid symbolic instruction index", .{});
        self.cursor = .{ .instruction = .{ .function = target.bytecode, .ip = site.ip, .offset = site.offset } };
        return switch (err) {
            error.DivisionByZero, error.Overflow, error.NonFinite => @import("failures.zig").numericFailure(self, err),
            else => self.fail(name ++ ": {t}", .{err}),
        };
    };
    // Every row is a validated VM dictionary. Fill the list's final typed
    // column directly, without staging tagged values in the analysis arena.
    const vm = self.arena.allocator();
    const items = try vm.alloc(*types.Dict, if (id != .expr_partition) result.intervals.len else result.pieces.len);
    if (id == .expr_roots) {
        for (result.intervals, items) |d, *item| item.* = try namedDict(self, &(bounds ++ [_][]const u8{"kind"}), interval(d) ++ [_]Value{string(if (d.low == d.high) "point" else if (d.left_closed) "interval" else "bracket")});
    } else if (id == .expr_solve) {
        for (result.intervals, items) |domain, *item| item.* = try namedDict(self, &bounds, interval(domain));
    } else for (result.pieces, items, 0..) |piece, *item, i| {
        const continues = piece.continues(self.gpa, result.pieces[0..i]) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.fail("expr.partition: {t}", .{err});
        };
        const keys = bounds ++ [_][]const u8{ "kind", "first", "last", "left", "right", "uncertainty", "continues", "left_vertical", "right_vertical" };
        item.* = try namedDict(self, &keys, interval(piece.domain) ++ [_]Value{
            string(@tagName(piece.kind)),                               endpoint(piece.first),                                      endpoint(piece.last),
            string(@tagName(math.Piece.boundary(result.pieces, i, 0))), string(@tagName(math.Piece.boundary(result.pieces, i, 1))), .{ .number = piece.uncertainty },
            .{ .boolean = continues },                                  .{ .boolean = piece.vertical(0) },                          .{ .boolean = piece.vertical(1) },
        });
    }
    const list = try types.ownedList(vm, .dict, items);
    list.list.owned.owner = self.identity;
    return .{ .dict = try namedDict(self, &.{ "status", "estimated", if (id == .expr_partition) "pieces" else "intervals" }, .{
        string(@tagName(result.status)), .{ .boolean = result.estimated }, list,
    }) };
}
