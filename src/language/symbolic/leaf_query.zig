//! Locked point and box evaluators for one smooth leaf region of a 2D field.
//! Predicates fixed by the region's boundary path replay their known truth
//! values; any remaining undecided branch falls back to BoxCover.
const std = @import("std");
const expr = @import("../../drawing/expr.zig");
const Color = @import("../../drawing/style/Color.zig");
const Field = @import("../../drawing/style/linearize/Field.zig");
const blocks = @import("blocks.zig");
const logic = @import("boolean.zig");
const box_guards = @import("box_guards.zig");

const Box = Field.Patch.Box;

pub const AdvanceOutcome = union(enum) {
    returned,
    branch: blocks.Branch,
    failure: anyerror,
};

/// Advance a region item through deterministic blocks and already-known facts.
pub fn advanceItem(plan: anytype, item: anytype, boxes: anytype, relations: []const ?expr.Id) !AdvanceOutcome {
    var next_edge = item.edge;
    while (true) {
        const block = &plan.blocks[next_edge.target];
        const params = block.parameters;
        params.bindBooleans(plan.inputs.predicates, next_edge.ordinal, item.facts, block.first_id);
        if (params.symbols != 0) {
            params.bindSymbols(&plan.inputs, next_edge.ordinal, &boxes.state) catch |err| switch (err) {
                error.Subdivide, error.InvalidColor, error.DivisionByZero, error.NonFinite, error.PrecisionRange => {},
                else => return err,
            };
        }
        var id = block.first_id + params.booleans;
        for (plan.operations[block.first..][0..block.len]) |op| {
            switch (op.kind) {
                .eager => continue,
                .relation => |r| {
                    if (item.facts[id] == null) {
                        item.facts[id] = boxes.state.scalars.compare(r) catch |err| switch (err) {
                            error.Subdivide, error.NonFinite, error.Unsupported => null,
                            else => return err,
                        };
                    }
                    id += 1;
                },
                .select => |choice| {
                    if (item.facts[id] == null) item.facts[id] = choice.result(item.facts);
                    id += 1;
                },
            }
        }
        switch (block.exit) {
            .jump => |to| next_edge = to,
            .returned => {
                item.edge = next_edge;
                return .returned;
            },
            .failure => |err| {
                item.edge = next_edge;
                return .{ .failure = err };
            },
            .branch => |b| {
                if (item.facts[b.test_id]) |ans| {
                    if (relations[b.test_id] != null) {
                        if (item.guards.with(b.test_id, ans)) |gset| item.guards = gset;
                    }
                    next_edge = if (ans) b.yes else b.no;
                } else {
                    item.edge = next_edge;
                    return .{ .branch = b };
                }
            },
        }
    }
}

/// Trace an undecided boolean block parameter or select back to an undecided
/// scalar relation definition so `and`/`or`/`not`/`==` split cleanly.
pub fn resolveUndecidedRelation(plan: anytype, facts: []const ?bool, relations: []const ?expr.Id, start_id: logic.Id) ?logic.Id {
    var cur = start_id;
    var depth: usize = 0;
    while (depth < 64) : (depth += 1) {
        if (relations[cur] != null) return cur;
        var next_id: ?logic.Id = null;
        for (plan.blocks) |block| {
            const params = block.parameters;
            if (cur >= block.first_id and cur < block.first_id + params.booleans) {
                const row = params.row(plan.inputs.predicates, params.first_predicate, cur - block.first_id);
                for (row) |pred| switch (pred) {
                    .known => {},
                    .positive, .negative => |src| if (facts[src] == null) {
                        next_id = src;
                        break;
                    },
                };
                break;
            }
            var id = block.first_id + params.booleans;
            for (plan.operations[block.first..][0..block.len]) |op| {
                switch (op.kind) {
                    .eager => continue,
                    .relation => {},
                    .select => |choice| if (id == cur) {
                        if (facts[choice.test_id] == null) {
                            next_id = choice.test_id;
                        } else if (facts[choice.operand] == null) {
                            next_id = choice.operand;
                        }
                        break;
                    },
                }
                id += 1;
            }
            if (next_id != null) break;
        }
        cur = next_id orelse return null;
    }
    return null;
}

/// Point evaluator locked to a leaf region's known predicate outcomes.
pub fn LeafPoints(comptime FuncPtr: type, comptime PointsPtr: type) type {
    return struct {
        const Self = @This();
        function: FuncPtr,
        points: PointsPtr,
        facts: []const ?bool,
        relations: []const ?expr.Id,

        pub fn evaluate(self: *Self, point: Field.Patch.Point) !Color {
            const plan = &self.function.source.program.plan;
            try self.points.state.start(point);
            var next_edge: blocks.Transfer = .{ .target = 0, .ordinal = 0 };
            while (true) {
                const block = &plan.blocks[next_edge.target];
                const params = block.parameters;
                params.bindBooleans(plan.inputs.predicates, next_edge.ordinal, self.points.predicates, block.first_id);
                if (params.symbols != 0) try params.bindSymbols(&plan.inputs, next_edge.ordinal, &self.points.state);
                var id = block.first_id + params.booleans;
                for (plan.operations[block.first..][0..block.len]) |op| {
                    switch (op.kind) {
                        .eager => |v| {
                            try v.check(&self.points.state);
                            continue;
                        },
                        .relation => |r| {
                            self.points.predicates[id] = self.facts[id] orelse try self.points.state.scalars.compare(r);
                        },
                        .select => |choice| {
                            self.points.predicates[id] = self.facts[id] orelse choice.result(self.points.predicates);
                        },
                    }
                    id += 1;
                }
                switch (block.exit) {
                    .returned => |root_id| return self.points.state.returnValue(root_id, false),
                    .failure => |err| return err,
                    .jump => |to| next_edge = to,
                    .branch => |b| {
                        const ans = self.facts[b.test_id] orelse self.points.predicates[b.test_id].?;
                        next_edge = if (ans) b.yes else b.no;
                    },
                }
            }
        }
    };
}

/// Box cover evaluator locked to a leaf region's known predicate outcomes
/// and active path guards. Any remaining undecided branch delegates to BoxCover.
pub fn LeafBoxes(comptime FuncPtr: type, comptime BoxesPtr: type) type {
    return struct {
        const Self = @This();
        function: FuncPtr,
        boxes: BoxesPtr,
        facts: []const ?bool,
        guards: box_guards.GuardSet,
        relations: []const ?expr.Id,

        pub fn visit(self: *Self, box: Box, consumer: anytype) !void {
            const plan = &self.function.source.program.plan;
            try self.boxes.state.start(box);
            const sm = self.boxes.state.scalars.cache.mark();
            const cm = self.boxes.state.cache.mark();
            var materialized: box_guards.Materialized = undefined;
            var has_materialized = false;
            var retried = false;
            defer {
                self.boxes.state.scalars.active_guards = &.{};
                self.boxes.state.scalars.used_guards = false;
            }
            while (true) {
                const outcome = self.followLocked(plan, consumer, if (has_materialized) &materialized else null);
                if (outcome) |_| return else |err| {
                    const retryable = err == error.Subdivide or err == error.InvalidColor or err == error.PrecisionRange;
                    if (retryable and !retried and self.guards.len != 0) {
                        self.boxes.state.cache.rewind(cm);
                        self.boxes.state.scalars.cache.rewind(sm);
                        self.populateGuardOperands();
                        materialized = box_guards.materialize(self.relations, self.guards, &self.boxes.state);
                        if (materialized.empty) {
                            const RawConsumer = @TypeOf(consumer);
                            const Consumer = if (@typeInfo(RawConsumer) == .pointer) std.meta.Child(RawConsumer) else RawConsumer;
                            if (@hasDecl(Consumer, "noteEmpty")) consumer.noteEmpty();
                            return;
                        }
                        if (materialized.len != 0) {
                            has_materialized = true;
                            self.boxes.state.scalars.active_guards = materialized.slice();
                            self.boxes.state.scalars.used_guards = false;
                            retried = true;
                            continue;
                        }
                    }
                    return err;
                }
            }
        }

        /// True iff the leaf's active guards prove `box` contains no feasible points.
        pub fn isEmpty(self: *Self, box: Box) !bool {
            if (self.guards.len == 0) return false;
            try self.boxes.state.start(box);
            self.populateGuardOperands();
            return box_guards.materialize(self.relations, self.guards, &self.boxes.state).empty;
        }

        fn populateGuardOperands(self: *Self) void {
            const p = self.boxes.state.scalars.bindings.program;
            for (self.guards.items[0..self.guards.len]) |fact| {
                const rel_id = self.relations[fact.id] orelse continue;
                const r = p.relation(rel_id) catch continue;
                _ = self.boxes.state.scalars.evaluate(.{ .ref = r.left }) catch {};
                _ = self.boxes.state.scalars.evaluate(.{ .ref = r.right }) catch {};
            }
        }

        fn followLocked(self: *Self, plan: anytype, consumer: anytype, materialized: ?*const box_guards.Materialized) !void {
            var next_edge: blocks.Transfer = .{ .target = 0, .ordinal = 0 };
            while (true) {
                const block = &plan.blocks[next_edge.target];
                const params = block.parameters;
                params.bindBooleans(plan.inputs.predicates, next_edge.ordinal, self.boxes.predicates, block.first_id);
                if (params.symbols != 0) try params.bindSymbols(&plan.inputs, next_edge.ordinal, &self.boxes.state);
                var id = block.first_id + params.booleans;
                for (plan.operations[block.first..][0..block.len]) |op| {
                    switch (op.kind) {
                        .eager => |v| {
                            try v.check(&self.boxes.state);
                            continue;
                        },
                        .relation => |r| {
                            self.boxes.predicates[id] = self.facts[id] orelse try self.boxes.state.scalars.compare(r);
                        },
                        .select => |choice| {
                            self.boxes.predicates[id] = self.facts[id] orelse choice.result(self.boxes.predicates);
                        },
                    }
                    id += 1;
                }
                switch (block.exit) {
                    .returned => |root_id| {
                        const channels = try self.boxes.state.returnValue(root_id, false);
                        if (self.guards.len != 0) {
                            self.populateGuardOperands();
                            var lazy: box_guards.LazyGuards = .{
                                .relations = self.relations,
                                .set = self.guards,
                                .pass = &self.boxes.state,
                                .cached = materialized,
                            };
                            return consumer.includeGuarded(&channels, &lazy);
                        }
                        return consumer.include(&channels);
                    },
                    .failure => |err| return err,
                    .jump => |to| next_edge = to,
                    .branch => |b| {
                        if (self.facts[b.test_id] orelse self.boxes.predicates[b.test_id]) |ans| {
                            next_edge = if (ans) b.yes else b.no;
                        } else {
                            return self.boxes.cover.walk(plan, b, &self.boxes.state, self.boxes.predicates, &self.boxes.ip, consumer);
                        }
                    },
                }
            }
        }
    };
}
