//! Possible control transfers on one rectangular input. Values live in
//! the query's SSA caches, never on edges. All enclosures use the same
//! normalized axes even when their branch holds on only part of the box.
const std = @import("std");
const blocks = @import("blocks.zig");
const takeWork = @import("../../drawing/algebra.zig").takeWork;
const Scalar = @import("../../drawing/expr.zig").Bounds(2).Value;
const Pass = @import("color_graph.zig").Conditional(2).Bounds;
const Transfer = blocks.Transfer;
const Allocator = std.mem.Allocator;
const Self = @This();

fn order(_: void, a: Transfer, b: Transfer) std.math.Order {
    return std.math.order(a.target, b.target);
}

pending: std.PriorityQueue(Transfer, void, order) = .empty,
ordinals: std.ArrayList(u16) = .empty,
terms: std.ArrayList(*const Scalar) = .empty,

pub fn deinit(self: *Self, a: Allocator) void {
    self.pending.deinit(a);
    self.ordinals.deinit(a);
    self.terms.deinit(a);
}

fn charge(pass: *Pass, n: usize) !void {
    if (!takeWork(pass.scalars.remaining, n)) return error.ExpressionLimit;
}

fn split(self: *Self, a: Allocator, branch: blocks.Branch) !void {
    try self.pending.push(a, branch.yes);
    try self.pending.push(a, branch.no);
}

/// A speculative evaluation outside the actual guard can fail. It
/// cannot prove that the original function fails on a reachable input.
/// Keep allocator, structural and budget failures distinct.
pub fn walk(self: *Self, plan: anytype, fork: blocks.Branch, pass: *Pass, values: []?bool, ip: *usize, consumer: anytype) !void {
    self.pending.clearRetainingCapacity();
    try self.split(pass.scalars.allocator, fork);
    // A join can also widen a point operand beyond the domain of an
    // enclosure rule. This says nothing about the individual paths.
    while (self.next(plan, pass, values, ip) catch |err| switch (err) {
        error.InvalidColor, error.NonFinite, error.PrecisionRange, error.Unsupported => return error.Subdivide,
        else => return err,
    }) |*channels| try consumer.include(channels);
}

fn next(self: *Self, plan: anytype, pass: *Pass, values: []?bool, ip: *usize) !?Pass.Value {
    const a = pass.scalars.allocator;
    while (self.pending.pop()) |edge| {
        const block = &plan.blocks[edge.target];
        const params = block.parameters;
        try charge(pass, 1 + @as(usize, block.len) + params.booleans);
        // At a return there is no continuation to share. Project each
        // incoming row as a whole, retaining correlations between its
        // arguments. Only the memo entries added by that row are local.
        const terminal = block.exit == .returned and (params.symbols != 0 or params.booleans != 0);
        const scalars = if (terminal) pass.scalars.cache.mark() else undefined;
        const colors = if (terminal) pass.cache.mark() else undefined;
        defer if (terminal) {
            pass.cache.rewind(colors);
            pass.scalars.cache.rewind(scalars);
        };
        // All edges are forward. On removing the smallest target we
        // already know every possible incoming row of that block.
        self.ordinals.clearRetainingCapacity();
        while (self.pending.peek()) |other| {
            if (terminal or other.target != edge.target) break;
            _ = self.pending.pop();
            if (params.booleans == 0 and params.symbols == 0) continue;
            if (self.ordinals.items.len == 0) try self.ordinals.append(a, edge.ordinal);
            try self.ordinals.append(a, other.ordinal);
        }
        try plan.enter(edge, pass, values);
        if (self.ordinals.items.len != 0) try self.merge(block, &plan.inputs, pass, values);
        switch (try plan.execute(edge.target, pass, values, ip)) {
            .jump => |to| try self.pending.push(a, to),
            .branch => |b| try self.split(a, b),
            .failure => return error.Subdivide,
            .returned => |id| return try pass.returnValue(id, false),
        }
    }
    return null;
}

fn merge(self: *Self, block: anytype, inputs: anytype, pass: *Pass, values: []?bool) !void {
    const params = block.parameters;
    const ordinals = self.ordinals.items;
    try charge(pass, ordinals.len * (@as(usize, params.symbols) + params.booleans));
    for (0..params.booleans) |i| {
        const row = params.row(inputs.predicates, params.first_predicate, i);
        const dest = &values[block.first_id + i];
        for (ordinals[1..]) |index| {
            if (dest.* != row[index].result(values)) {
                dest.* = null;
                break;
            }
        }
    }
    for (0..params.symbols) |i| {
        const row = params.row(inputs.sources, params.first_source, i);
        const target = inputs.targets[params.first_symbol + i];
        // A shared source was already bound by enter. In particular,
        // avoid widening an identical polynomial at every reconvergence.
        for (ordinals[1..]) |n| {
            if (row[n] != row[ordinals[0]]) break;
        } else continue;
        // Materialize the other sources before borrowing any pointers:
        // spilling a new memo entry may move all earlier entries.
        try self.terms.resize(pass.scalars.allocator, ordinals.len);
        switch (target) {
            .scalar => |id| {
                for (ordinals[1..]) |n| _ = try pass.scalars.evaluate(.{ .ref = .{ .owner = id.owner, .index = row[n] } });
                for (ordinals, self.terms.items) |n, *slot| slot.* = pass.scalars.cache.getPtr(row[n]).?;
                pass.scalars.cache.replace(id.index, Scalar.join(self.terms.items).?);
            },
            .ink => |id| {
                for (ordinals[1..]) |n| _ = try pass.evaluate(row[n]);
                var joined: Pass.Value = undefined;
                for (&joined, 0..) |*v, channel| {
                    for (ordinals, self.terms.items) |n, *slot| slot.* = &pass.cache.getPtr(row[n]).?[channel];
                    v.* = Scalar.join(self.terms.items).?;
                }
                pass.cache.replace(id, joined);
            },
        }
    }
}
