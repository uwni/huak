//! Queries over the ordered returns of an ordinary function. Each query
//! consumes expressions while the interpreter's arena is alive. Only the
//! public summaries are materialized by the VM.
const std = @import("std");
const bc = @import("bytecode.zig");
const expr = @import("../drawing/expr.zig");
const Interpreter = @import("symbolic/Interpreter.zig");
const Value = @import("symbolic/Expressions.zig").Value;
const View = Interpreter.View;
const math = expr.partition;
const Allocator = std.mem.Allocator;

pub const Result = struct {
    status: enum { integer, complete, partial, empty, unsupported, limit },
    pieces: []const math.Piece = &.{},
    intervals: []const math.Interval = &.{},
    estimated: bool = false,
};

pub const Query = union(enum) { solve, roots, partition: ?math.Interval };

/// A discarded nonlinear intermediate can still fail inside an interval.
/// Keep its sampling requirement local to descendants of the current path.
const Graph = struct {
    solver: *expr.Solver,
    analysis: math.Analysis,
    window: ?math.Interval,
    pieces: std.ArrayList(math.Piece) = .empty,
    partial: bool = false,

    pub const Facts = struct { sample_interior: bool = false };

    pub fn count(self: *const Graph) usize {
        return self.pieces.items.len;
    }

    pub fn observe(self: *Graph, facts: *Facts, view: View, id: expr.Id) !void {
        const evaluated = try self.analysis.describe(view.program, view.variable, .{ .ref = id }, view.domain);
        if (evaluated.kind == .curve) facts.sample_interior = true;
    }

    fn record(self: *Graph, facts: Facts, view: View, root: expr.Operand, d: math.Interval) !void {
        if (self.count() == Interpreter.max_pieces) return error.ExpressionLimit;
        var piece = try self.analysis.describe(view.program, view.variable, root, d);
        if (facts.sample_interior and piece.kind != .point) piece.kind = .curve;
        if (piece.kind == .curve) self.partial = true;
        try self.pieces.append(self.solver.arena, piece);
    }

    pub fn emit(self: *Graph, facts: Facts, view: View, value: Value) !void {
        const root = try value.operand();
        const w = self.window orelse return self.record(facts, view, root, view.domain);
        const visible = try self.solver.clip(view.program, view.variable, root, view.domain, w);
        for (visible) |part| try self.record(facts, view, root, part.domain);
    }

    fn finish(self: *const Graph) Result {
        return .{
            .status = if (self.partial) .partial else if (self.count() == 0) .empty else .complete,
            .pieces = self.pieces.items,
            .estimated = self.solver.estimated,
        };
    }
};

const Solutions = struct {
    solver: *expr.Solver,
    intervals: std.ArrayList(math.Interval) = .empty,

    pub const Facts = struct {};

    pub fn count(self: *const Solutions) usize {
        return self.intervals.items.len;
    }

    pub fn observe(self: *Solutions, _: *Facts, view: View, id: expr.Id) !void {
        try self.solver.checkFinite(view.program, view.variable, .{ .ref = id }, view.domain);
    }

    pub fn emit(self: *Solutions, _: Facts, view: View, value: Value) !void {
        if (!try value.truth()) return;
        if (self.intervals.items.len > 0) {
            const last = &self.intervals.items[self.intervals.items.len - 1];
            if (last.joins(view.domain)) return last.extend(view.domain);
        }
        try self.intervals.append(self.solver.arena, view.domain);
    }
};

/// The full polynomial is compiled once at return. Inspecting local
/// polynomials at floating endpoints would change exact root semantics.
const Roots = struct {
    solver: *expr.Solver,
    intervals: std.ArrayList(math.Interval) = .empty,

    pub const Facts = struct {};

    pub fn count(self: *const Roots) usize {
        return self.intervals.items.len;
    }

    pub fn observe(_: *Roots, _: *Facts, _: View, _: expr.Id) !void {}

    pub fn emit(self: *Roots, _: Facts, view: View, value: Value) !void {
        const found = try expr.roots.isolate(self.solver.scratch, view.program, view.variable, try value.operand(), view.domain, &self.solver.remaining, .function);
        if (found.all) try self.intervals.append(self.solver.arena, view.domain);
        for (found.roots[0..found.len]) |r| try self.intervals.append(self.solver.arena, .{
            .low = r.low,
            .high = r.high,
            .left_closed = r.exact(),
            .right_closed = r.exact(),
        });
    }
};

/// Results borrow the analysis arena. Never publish a partial prefix on
/// unsupported bytecode or budget exhaustion. The diagnostic cursor points
/// to the original instruction, including failures in a consumer.
pub fn analyze(arena: Allocator, scratch: Allocator, program: *const bc.Program, modules: []const u8, func: bc.types.Function, domain: math.Interval, query: Query, ip: *usize) !Result {
    var solver: expr.Solver = .{
        .arena = arena,
        .scratch = scratch,
        .max_regions = Interpreter.max_pieces,
        .inputs = if (query == .partition) .geometry else .binary64,
    };
    return run(&solver, program, modules, func, domain, query, ip) catch |err| switch (err) {
        error.Unsupported => .{ .status = .unsupported },
        error.ExpressionLimit => .{ .status = .limit },
        else => return err,
    };
}

fn run(solver: *expr.Solver, program: *const bc.Program, modules: []const u8, func: bc.types.Function, domain: math.Interval, query: Query, ip: *usize) !Result {
    const expected: bc.Type = if (query == .solve) .boolean else .number;
    var interpreter = try Interpreter.bind(solver.arena, program, modules, func, expected, if (query == .roots) null else solver) orelse return .{ .status = .integer };
    switch (query) {
        .partition => |window| {
            var graph: Graph = .{
                .solver = solver,
                .analysis = .{ .allocator = solver.arena, .remaining = Interpreter.max_work, .radicals = &solver.radicals },
                .window = window,
            };
            defer graph.analysis.deinit();
            try interpreter.walk(domain, ip, &graph);
            return graph.finish();
        },
        inline .solve, .roots => |_, tag| {
            const Consumer = if (tag == .solve) Solutions else Roots;
            var result: Consumer = .{ .solver = solver };
            try interpreter.walk(domain, ip, &result);
            return .{ .status = .complete, .intervals = result.intervals.items, .estimated = solver.estimated };
        },
    }
}
