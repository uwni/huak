//! Transient state of forward symbolic execution. Fixed arguments stay
//! in the interpreter. Edges share both immutable logs and one copy of
//! their predecessor's operand stack.
const std = @import("std");
const logic = @import("boolean.zig");
const storage = @import("bindings.zig");
const Facts = storage.Bindings(bool);
const Budget = storage.Budget;

fn intersection(_: void, _: u32, row: Facts.Row, count: usize) !?bool {
    var rest = row;
    const answer = rest.pop().?.value;
    var seen: usize = 1;
    while (rest.pop()) |item| {
        if (item.value != answer) return null;
        seen += 1;
    }
    return if (seen == count) answer else null;
}

const parameters = @import("block_parameters.zig");
pub const Parameters = parameters.Parameters;

pub const Layout = struct {
    last_access: []const u16 = &.{},
    local_writes: usize = 0,
    branches: usize = 0,

    /// Check the complete plan before allocating it. Logical locations
    /// count work exactly unless declarations finish or pack values.
    pub fn checkWork(engine: anytype) !void {
        const f = engine.function;
        if (f.code.len > std.math.maxInt(u16)) return error.ExpressionLimit;
        var budget = engine.budget;
        if (engine.program.bindings.len == 0) return budget.charge(f.firstStep(f.code.len));
        for (f.code) |ins| {
            try budget.charge(ins.baseCost());
            if (ins.op == .bind_parameters) {
                const decl = try @import("Parameters.zig").declaration(engine.program, f, ins);
                try budget.charge(@intCast(decl.extraSteps()));
            }
        }
    }
};

pub fn Context(comptime Engine: type) type {
    // A store writes once and a branch introduces at most two facts.
    // Every additional write at a join consumes a charged change, or at
    // least two changes for a fact common to all incoming edges.
    const slots = @import("Parameters.zig").max_slots;
    const local_writes = Engine.max_work + slots;
    const fact_writes = 2 * Engine.max_work + slots / 2;
    if (@max(local_writes, fact_writes) > std.math.maxInt(storage.Head))
        @compileError("binding indices must cover the write and merge budgets");
    const Value = Engine.Value;
    const Locals = storage.Bindings(Value);
    return struct {
        const Self = @This();
        pub const Incoming = struct {
            locals: storage.Head,
            facts: storage.Head,
            observed: @FieldType(Engine, "observed"),
            stack: []const Value,
        };

        locals: Locals,
        facts: Facts,
        end: usize = 0,
        next_id: logic.Id = 0,

        budget: Budget,
        last_access: []const u16,
        start: u32 = 0,
        table: parameters.Table(Engine),

        pub fn init(engine: *Engine, arena: std.mem.Allocator, layout: Layout, capacity: usize) !Self {
            return .{
                .locals = try .init(arena, layout.local_writes),
                .facts = try .init(arena, 2 * layout.branches),
                .last_access = layout.last_access,
                .budget = .{ .remaining = capacity },
                .table = .{ .engine = engine },
            };
        }

        pub fn refine(self: *const Self, v: Value) Value {
            const p = v.predicate() orelse return v;
            return .fromPredicate(p.refine(&self.facts));
        }

        pub fn exit(self: *Self, stack: []const Value) !Incoming {
            try self.budget.charge(stack.len);
            return .{ .locals = self.locals.head, .facts = self.facts.head, .observed = self.table.engine.observed, .stack = try self.locals.arena.dupe(Value, stack) };
        }

        pub fn assume(self: *Self, state: Incoming, id: logic.Id, yes: bool) !Incoming {
            var edge = state;
            edge.facts = try self.facts.extend(id, yes);
            return edge;
        }

        /// A slot absent on some predecessors must neither be read nor
        /// initialized again. A logged unset is distinct from no write.
        fn mergeLocal(self: *Self, slot: u32, row: Locals.Row, count: usize) !?Value {
            // This upper bound includes stores, which observe whether a
            // slot is unset. It never declares a possibly live slot dead.
            if (self.last_access[slot] < self.start) return null;
            return try self.table.merge(row, count, &self.budget, &self.next_id);
        }

        const StackRow = struct {
            edges: []const Incoming,
            slot: usize,

            pub fn pop(row: *StackRow) ?Locals.Row.Item {
                if (row.edges.len == 0) return null;
                const index = row.edges.len - 1;
                const value = row.edges[index].stack[row.slot];
                row.edges.len = index;
                return .{ .ordinal = @intCast(index), .value = value };
            }
        };

        pub fn enter(self: *Self, start: u32, incoming: []const Incoming, stack: []Value) !Parameters {
            self.start = start;
            const first = self.next_id;
            var params = self.table.begin(incoming.len);
            try self.facts.join(incoming, "facts", &self.budget, {}, intersection);
            try self.locals.join(incoming, "locals", &self.budget, self, mergeLocal);
            const engine = self.table.engine;
            engine.observed = incoming[0].observed;
            if (incoming.len == 1) {
                @memcpy(stack, incoming[0].stack);
                return .{};
            }
            for (incoming[1..]) |edge| {
                if (edge.stack.len != stack.len) return error.Unsupported;
                if (@TypeOf(engine.observed) != void) engine.observed = @min(engine.observed, edge.observed);
            }
            for (stack, 0..) |*dest, i| {
                const row = StackRow{ .edges = incoming, .slot = i };
                dest.* = try self.table.merge(row, incoming.len, &self.budget, &self.next_id);
                if (dest.* == .unset) return error.Unsupported;
            }
            params.booleans = @intCast(self.next_id - first);
            params.symbols = @intCast(self.table.targets.items.len - params.first_symbol);
            return params;
        }
    };
}
