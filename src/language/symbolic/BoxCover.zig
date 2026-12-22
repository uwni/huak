//! Possible control transfers on one rectangular input. Values live in
//! the query's SSA caches, never on edges. All enclosures use the same
//! normalized axes even when their branch holds on only part of the box.
//! Active comparison guards ride along edges, intersect on merges, and
//! are materialized lazily only when unconstrained proofs or checks fail.
const std = @import("std");
const blocks = @import("blocks.zig");
const expr = @import("../../drawing/expr.zig");
const guards_mod = @import("box_guards.zig");
const takeWork = @import("../../drawing/algebra.zig").takeWork;
const Scalar = expr.Bounds(2).Value;
const Pass = @import("color_graph.zig").Conditional(2).Bounds;
const Transfer = blocks.Transfer;
const GuardSet = guards_mod.GuardSet;
pub const LazyGuards = guards_mod.LazyGuards;
const Allocator = std.mem.Allocator;
const Self = @This();

const Entry = struct {
    edge: Transfer,
    guards: GuardSet = .{},
};

fn order(_: void, a: Entry, b: Entry) std.math.Order {
    return std.math.order(a.edge.target, b.edge.target);
}

pending: std.PriorityQueue(Entry, void, order) = .empty,
ordinals: std.ArrayList(u16) = .empty,
edge_guards: std.ArrayList(GuardSet) = .empty,
terms: std.ArrayList(*const Scalar) = .empty,
merge_scalars: std.ArrayList(Scalar) = .empty,
merge_colors: std.ArrayList(Pass.Value) = .empty,
relations: std.ArrayList(?expr.Id) = .empty,
relations_ready: bool = false,
last_set: GuardSet = .{},

pub fn deinit(self: *Self, a: Allocator) void {
    self.pending.deinit(a);
    self.ordinals.deinit(a);
    self.edge_guards.deinit(a);
    self.terms.deinit(a);
    self.merge_scalars.deinit(a);
    self.merge_colors.deinit(a);
    self.relations.deinit(a);
}

fn charge(pass: *Pass, n: usize) !void {
    if (!takeWork(pass.scalars.remaining, n)) return error.ExpressionLimit;
}

fn ensureRelations(self: *Self, a: Allocator, plan: anytype) !void {
    if (self.relations_ready and self.relations.items.len == plan.definitions) return;
    try self.relations.resize(a, plan.definitions);
    plan.fillRelations(self.relations.items);
    self.relations_ready = true;
}

fn split(self: *Self, a: Allocator, branch: blocks.Branch, base: GuardSet) !void {
    const has_rel = self.relations.items[branch.test_id] != null;
    const yes = if (has_rel) base.with(branch.test_id, true) else base;
    const no = if (has_rel) base.with(branch.test_id, false) else base;
    if (yes) |g| try self.pending.push(a, .{ .edge = branch.yes, .guards = g });
    if (no) |g| try self.pending.push(a, .{ .edge = branch.no, .guards = g });
}

/// A speculative evaluation outside the actual guard can fail. It
/// cannot prove that the original function fails on a reachable input.
/// Keep allocator, structural and budget failures distinct.
pub fn walk(self: *Self, plan: anytype, fork: blocks.Branch, pass: *Pass, values: []?bool, ip: *usize, consumer: anytype) !void {
    const a = pass.scalars.allocator;
    try self.ensureRelations(a, plan);
    self.pending.clearRetainingCapacity();
    try self.split(a, fork, .{});
    const RawConsumer = @TypeOf(consumer);
    const Consumer = if (@typeInfo(RawConsumer) == .pointer) std.meta.Child(RawConsumer) else RawConsumer;
    // A join can also widen a point operand beyond the domain of an
    // enclosure rule. This says nothing about the individual paths.
    while (self.next(plan, pass, values, ip) catch |err| switch (err) {
        error.InvalidColor, error.NonFinite, error.PrecisionRange, error.Unsupported => return error.Subdivide,
        else => return err,
    }) |*channels| {
        if (comptime @hasDecl(Consumer, "includeGuarded")) {
            if (self.last_set.len != 0) {
                var lazy: LazyGuards = .{
                    .relations = self.relations.items,
                    .set = self.last_set,
                    .pass = pass,
                };
                try consumer.includeGuarded(channels, &lazy);
                continue;
            }
        }
        try consumer.include(channels);
    }
}

fn next(self: *Self, plan: anytype, pass: *Pass, values: []?bool, ip: *usize) !?Pass.Value {
    const a = pass.scalars.allocator;
    while (self.pending.pop()) |first| {
        const edge = first.edge;
        const block = &plan.blocks[edge.target];
        const params = block.parameters;
        try charge(pass, 1 + @as(usize, block.len) + params.booleans);
        // At a return there is no continuation to share. Project each
        // incoming row as a whole, retaining correlations between its
        // arguments. Only the memo entries added by that row are local.
        const terminal = block.exit == .returned and (params.symbols != 0 or params.booleans != 0);
        // All edges are forward. On removing the smallest target we
        // already know every possible incoming row of that block.
        self.ordinals.clearRetainingCapacity();
        self.edge_guards.clearRetainingCapacity();
        var active = first.guards;
        while (self.pending.peek()) |other| {
            if (terminal or other.edge.target != edge.target) break;
            _ = self.pending.pop();
            active.intersect(other.guards);
            if (params.booleans == 0 and params.symbols == 0) continue;
            if (self.ordinals.items.len == 0) {
                try self.ordinals.append(a, edge.ordinal);
                try self.edge_guards.append(a, first.guards);
            }
            try self.ordinals.append(a, other.edge.ordinal);
            try self.edge_guards.append(a, other.guards);
        }

        const scalars_mark = if (terminal or active.len != 0) pass.scalars.cache.mark() else undefined;
        const colors_mark = if (terminal or active.len != 0) pass.cache.mark() else undefined;
        defer if (terminal) {
            pass.cache.rewind(colors_mark);
            pass.scalars.cache.rewind(scalars_mark);
        };

        // Fast path: run without materializing guards. If an active guard could
        // rescue a Subdivide/InvalidColor/PrecisionRange, delegate to a cold
        // noinline helper so the 7 KB Materialized buffer stays off hot frames.
        var returned_value: Pass.Value = undefined;
        const step = self.runBlock(plan, edge, block, pass, values, ip, &returned_value) catch |err| blk: {
            const retryable = err == error.Subdivide or err == error.InvalidColor or err == error.PrecisionRange;
            if (retryable and active.len != 0) {
                pass.cache.rewind(colors_mark);
                pass.scalars.cache.rewind(scalars_mark);
                const retried = try self.retryGuarded(plan, edge, block, active, pass, values, ip, scalars_mark, colors_mark, &returned_value) orelse continue;
                break :blk retried;
            }
            return err;
        };
        switch (step) {
            .jump => |to| try self.pending.push(a, .{ .edge = to, .guards = active }),
            .branch => |b| try self.split(a, b, active),
            .failure => return error.Subdivide,
            .returned => {
                self.last_set = active;
                return returned_value;
            },
        }
    }
    return null;
}

noinline fn retryGuarded(
    self: *Self,
    plan: anytype,
    edge: Transfer,
    block: anytype,
    active: GuardSet,
    pass: *Pass,
    values: []?bool,
    ip: *usize,
    scalars_mark: anytype,
    colors_mark: anytype,
    out: *Pass.Value,
) !?StepResult {
    const m = guards_mod.materialize(self.relations.items, active, pass);
    if (m.empty) return null;
    if (m.len == 0) return error.Subdivide;
    pass.scalars.active_guards = m.slice();
    pass.scalars.used_guards = false;
    defer {
        pass.scalars.active_guards = &.{};
        pass.scalars.used_guards = false;
        pass.cache.rewind(colors_mark);
        pass.scalars.cache.rewind(scalars_mark);
    }
    return try self.runBlock(plan, edge, block, pass, values, ip, out);
}

const StepResult = union(enum) {
    jump: Transfer,
    branch: blocks.Branch,
    failure,
    returned,
};

fn runBlock(self: *Self, plan: anytype, edge: Transfer, block: anytype, pass: *Pass, values: []?bool, ip: *usize, out: *Pass.Value) !StepResult {
    const params = block.parameters;
    if (self.ordinals.items.len == 0) {
        try plan.enter(edge, pass, values);
    } else {
        params.bindBooleans(plan.inputs.predicates, edge.ordinal, values, block.first_id);
        try self.merge(block, &plan.inputs, pass, values);
    }
    return switch (try plan.execute(edge.target, pass, values, ip)) {
        .jump => |to| .{ .jump = to },
        .branch => |b| .{ .branch = b },
        .failure => .failure,
        .returned => |id| {
            out.* = try pass.returnValue(id, false);
            return .returned;
        },
    };
}

fn merge(self: *Self, block: anytype, inputs: anytype, pass: *Pass, values: []?bool) !void {
    const params = block.parameters;
    const ordinals = self.ordinals.items;
    const guards_list = self.edge_guards.items;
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
        const shared = blk: {
            for (ordinals[1..]) |n| {
                if (row[n] != row[ordinals[0]]) break :blk false;
            }
            break :blk true;
        };
        if (shared) {
            switch (target) {
                .scalar => |id| try pass.scalars.bindSymbol(id, row[ordinals[0]]),
                .ink => |id| try pass.bindSymbol(id, row[ordinals[0]]),
            }
            continue;
        }
        var any_guarded = false;
        for (guards_list) |g| {
            if (g.len != 0) {
                any_guarded = true;
                break;
            }
        }
        if (!any_guarded) {
            try self.mergeFast(target, row, ordinals, pass);
        } else {
            try self.mergeGuarded(target, row, ordinals, guards_list, pass);
        }
    }
}

fn mergeFast(self: *Self, target: anytype, row: []const u32, ordinals: []const u16, pass: *Pass) !void {
    try self.terms.resize(pass.scalars.allocator, ordinals.len);
    switch (target) {
        .scalar => |id| {
            try pass.scalars.bindSymbol(id, row[ordinals[0]]);
            for (ordinals[1..]) |n| _ = try pass.scalars.evaluate(.{ .ref = .{ .owner = id.owner, .index = row[n] } });
            for (ordinals, self.terms.items) |n, *slot| slot.* = pass.scalars.cache.getPtr(row[n]).?;
            pass.scalars.cache.replace(id.index, Scalar.join(self.terms.items).?);
        },
        .ink => |id| {
            try pass.bindSymbol(id, row[ordinals[0]]);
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

fn mergeGuarded(self: *Self, target: anytype, row: []const u32, ordinals: []const u16, guards_list: []const GuardSet, pass: *Pass) !void {
    const a = pass.scalars.allocator;
    try charge(pass, 1);
    switch (target) {
        .scalar => |id| {
            try pass.scalars.bindings.program.checkVariable(id);
            try self.merge_scalars.resize(a, ordinals.len);
            try self.terms.resize(a, 0);
            for (ordinals, guards_list, 0..) |n, gs, k| {
                const m = guards_mod.materialize(self.relations.items, gs, pass);
                if (m.empty) continue;
                const sm = pass.scalars.cache.mark();
                const prev_g = pass.scalars.active_guards;
                const prev_u = pass.scalars.used_guards;
                pass.scalars.active_guards = m.slice();
                pass.scalars.used_guards = false;
                defer {
                    const rw = pass.scalars.used_guards;
                    pass.scalars.active_guards = prev_g;
                    pass.scalars.used_guards = prev_u;
                    if (rw) pass.scalars.cache.rewind(sm);
                }
                self.merge_scalars.items[k] = try pass.scalars.evaluate(.{ .ref = .{ .owner = id.owner, .index = row[n] } });
                try self.terms.append(a, &self.merge_scalars.items[k]);
            }
            if (self.terms.items.len == 0) return error.Subdivide;
            const joined = Scalar.join(self.terms.items).?;
            if (pass.scalars.cache.getPtr(id.index) != null) {
                pass.scalars.cache.replace(id.index, joined);
            } else {
                try pass.scalars.cache.put(a, id.index, joined);
            }
        },
        .ink => |id| {
            try self.merge_colors.resize(a, ordinals.len);
            var count: usize = 0;
            for (ordinals, guards_list) |n, gs| {
                const m = guards_mod.materialize(self.relations.items, gs, pass);
                if (m.empty) continue;
                const sm = pass.scalars.cache.mark();
                const cm = pass.cache.mark();
                const prev_g = pass.scalars.active_guards;
                const prev_u = pass.scalars.used_guards;
                pass.scalars.active_guards = m.slice();
                pass.scalars.used_guards = false;
                defer {
                    const rw = pass.scalars.used_guards;
                    pass.scalars.active_guards = prev_g;
                    pass.scalars.used_guards = prev_u;
                    if (rw) {
                        pass.cache.rewind(cm);
                        pass.scalars.cache.rewind(sm);
                    }
                }
                self.merge_colors.items[count] = try pass.evaluate(row[n]);
                count += 1;
            }
            if (count == 0) return error.Subdivide;
            try self.terms.resize(a, count);
            var joined: Pass.Value = undefined;
            for (&joined, 0..) |*v, channel| {
                for (0..count) |k| self.terms.items[k] = &self.merge_colors.items[k][channel];
                v.* = Scalar.join(self.terms.items).?;
            }
            if (pass.cache.getPtr(id) != null) {
                pass.cache.replace(id, joined);
            } else {
                try pass.cache.put(a, id, joined);
            }
        },
    }
}
