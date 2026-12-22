//! Arguments for a join are stored by destination, in predecessor order.
//! Boolean destinations are implicit consecutive definition IDs. A scalar
//! or color destination is a fresh symbol in its own expression graph.
const std = @import("std");
const expr = @import("../../drawing/expr.zig");
const logic = @import("boolean.zig");
const Budget = @import("bindings.zig").Budget;

/// The shared slot budget bounds the total number of input and output
/// entries. Every retained parameter has at least two incoming arguments.
pub const Parameters = struct {
    stride: u16 = 0,
    first_predicate: u16 = 0,
    booleans: u16 = 0,
    first_symbol: u16 = 0,
    first_source: u16 = 0,
    symbols: u16 = 0,

    pub inline fn row(self: Parameters, column: anytype, first: usize, i: usize) @TypeOf(column) {
        return column[first + i * self.stride ..][0..self.stride];
    }

    pub fn bindBooleans(self: Parameters, inputs: []const logic.Predicate, ordinal: u32, values: []?bool, first: logic.Id) void {
        for (0..self.booleans) |i| {
            const p = self.row(inputs, self.first_predicate, i)[ordinal];
            values[first + i] = p.result(values);
        }
    }

    pub noinline fn bindSymbols(self: Parameters, columns: anytype, ordinal: u32, pass: anytype) !void {
        for (0..self.symbols) |i| {
            const target = columns.targets[self.first_symbol + i];
            const source = self.row(columns.sources, self.first_source, i)[ordinal];
            if (@TypeOf(target) == expr.Id) try pass.bindSymbol(target, source) else try target.bindSymbol(pass, source);
        }
    }
};

pub fn Table(comptime Engine: type) type {
    const Value = Engine.Value;
    const Target = Engine.Observation;
    const ordinary = Target == expr.Id;
    const Kind = enum { boolean, scalar, angle, ink };
    return struct {
        const Self = @This();
        pub const Columns = struct {
            predicates: []const logic.Predicate,
            targets: []const Target,
            sources: []const u32,
        };

        engine: *Engine,
        predicates: std.ArrayList(logic.Predicate) = .empty,
        targets: std.ArrayList(Target) = .empty,
        sources: std.ArrayList(u32) = .empty,

        pub fn columns(self: *const Self) Columns {
            return .{ .predicates = self.predicates.items, .targets = self.targets.items, .sources = self.sources.items };
        }

        pub fn begin(self: *const Self, count: usize) Parameters {
            return .{
                .stride = @intCast(count),
                .first_predicate = @intCast(self.predicates.items.len),
                .first_symbol = @intCast(self.targets.items.len),
                .first_source = @intCast(self.sources.items.len),
            };
        }

        // Store conversion has already run. A remaining integer can still
        // select exact integer arithmetic or overflow in a later instruction.
        fn kind(v: Value) ?Kind {
            if (v.predicate() != null) return .boolean;
            if (!ordinary and v == .ink) return .ink;
            const number = if (ordinary) v else v.magnitude() catch return null;
            if (number != .scalar and number != .number) return null;
            return if (!ordinary and v == .angle) .angle else .scalar;
        }

        /// The first traversal validates the whole row before allocating a
        /// symbol. Both local and operand-stack rows supply (ordinal, value).
        pub fn merge(self: *Self, row: anytype, count: usize, budget: *Budget, next_id: *logic.Id) !Value {
            var rest = row;
            const first = rest.pop().?.value;
            const k = kind(first);
            var seen: usize = 1;
            var same = true;
            while (rest.pop()) |item| {
                seen += 1;
                if (same and first.identical(item.value)) continue;
                if (k == null or kind(item.value) != k) return .unset;
                same = false;
            }
            if (seen != count) return .unset;
            if (same) return first;
            try budget.charge(count);
            const terms = &self.engine.terms;
            const a = terms.arena;
            rest = row;
            if (k == .boolean) {
                const args = try self.predicates.addManyAsSlice(a, count);
                while (rest.pop()) |item| args[item.ordinal] = item.value.predicate().?;
                const id = next_id.*;
                next_id.* += 1;
                return .fromPredicate(.{ .positive = id });
            }

            return self.symbol(row, count, k.?);
        }

        fn symbol(self: *Self, row: anytype, count: usize, k: Kind) !Value {
            const terms = &self.engine.terms;
            const a = terms.arena;
            var rest = row;
            const args = try self.sources.addManyAsSlice(a, count);
            if (!ordinary and k == .ink) {
                while (rest.pop()) |item| args[item.ordinal] = item.value.ink;
                const v = try self.engine.extra.symbol();
                try self.targets.append(a, .{ .ink = v.ink });
                return v;
            }
            while (rest.pop()) |item| {
                const n = if (ordinary) item.value else try item.value.magnitude();
                args[item.ordinal] = (try terms.builder.scalar(a, try n.operand())).index;
            }
            const id = try terms.builder.symbol(a, .scalar);
            try self.targets.append(a, if (ordinary) id else .{ .scalar = id });
            if (ordinary) return .{ .scalar = id };
            return if (k == .angle) .{ .angle = .{ .scalar = id } } else .{ .number = .{ .scalar = id } };
        }
    };
}
