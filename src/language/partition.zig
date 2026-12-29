//! Queries over the ordered returns of an ordinary function. Each query
//! consumes expressions while the interpreter's arena is alive. Only the
//! public summaries are materialized by the VM.
const std = @import("std");
const bc = @import("bytecode.zig");
const expr = @import("drawing").expr;
const Interpreter = @import("symbolic/interpreter.zig").Scalar;
const Polynomial = @import("symbolic/interpreter.zig").Polynomial;
const Value = Interpreter.Value;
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
        const evaluated = try self.analysis.describe(view.program, view.variables[0], .{ .ref = id }, view.domain);
        if (evaluated.kind == .curve) facts.sample_interior = true;
    }

    fn record(self: *Graph, facts: Facts, view: View, root: expr.Operand, d: math.Interval) !void {
        if (self.count() == Interpreter.max_pieces) return error.ExpressionLimit;
        var piece = try self.analysis.describe(view.program, view.variables[0], root, d);
        if (facts.sample_interior and piece.kind != .point) piece.kind = .curve;
        if (piece.kind == .curve) self.partial = true;
        try self.pieces.append(self.solver.arena, piece);
    }

    pub fn emit(self: *Graph, facts: Facts, view: View, value: Value) !void {
        const root = try value.operand();
        const w = self.window orelse return self.record(facts, view, root, view.domain);
        const visible = try self.solver.clip(view.program, view.variables[0], root, view.domain, w);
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
        try self.solver.checkFinite(view.program, view.variables[0], .{ .ref = id }, view.domain);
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

/// Exact isolation consumes a whole polynomial. Evaluating locals at
/// floating endpoints or cutting the domain first would change its roots.
fn roots(solver: *expr.Solver, program: *const bc.Program, modules: []const u8, func: bc.types.Function, domain: math.Interval, ip: *usize) !Result {
    var interpreter = try Polynomial.bind(solver.arena, program, modules, func, .number, .{}, {}) orelse return .{ .status = .integer };
    const formula = try interpreter.build(ip);
    const terms = &interpreter.terms;
    var failed_node: ?usize = null;
    const found = expr.roots.isolate(solver.scratch, terms.builder.program(), terms.variables[0], try formula.root.operand(), domain, &solver.remaining, .{ .function = &failed_node }) catch |err| {
        if (failed_node) |i| ip.* = interpreter.origins.items[i];
        return err;
    };
    const intervals = try solver.arena.alloc(math.Interval, if (found.all) 1 else found.len);
    if (found.all) {
        intervals[0] = domain;
    } else for (found.roots[0..found.len], intervals) |r, *d| {
        d.* = .{
            .low = r.low,
            .high = r.high,
            .left_closed = r.exact(),
            .right_closed = r.exact(),
        };
    }
    return .{ .status = .complete, .intervals = intervals };
}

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
    switch (query) {
        .partition => |window| {
            var interpreter = try Interpreter.bind(solver.arena, program, modules, func, .number, .{ .solver = solver }, {}) orelse return .{ .status = .integer };
            var graph: Graph = .{
                .solver = solver,
                .analysis = .{ .allocator = solver.arena, .remaining = Interpreter.max_work, .radicals = &solver.radicals },
                .window = window,
            };
            defer graph.analysis.deinit();
            try interpreter.walk(domain, ip, &graph);
            return graph.finish();
        },
        .roots => return roots(solver, program, modules, func, domain, ip),
        .solve => {
            var interpreter = try Interpreter.bind(solver.arena, program, modules, func, .boolean, .{ .solver = solver }, {}) orelse return .{ .status = .integer };
            var result: Solutions = .{ .solver = solver };
            try interpreter.walk(domain, ip, &result);
            return .{ .status = .complete, .intervals = result.intervals.items, .estimated = solver.estimated };
        },
    }
}
