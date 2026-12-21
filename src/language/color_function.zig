//! A finite parameter domain and a frozen color function. One axis admits
//! an ordered cover and direct tables. Two axes use the decision program
//! itself, without materializing a partition of the plane.
const std = @import("std");
const style = @import("../drawing/style.zig");
const expr = @import("../drawing/expr.zig");
const palette = @import("../drawing/style/palette_bounds.zig");
const bc = @import("bytecode.zig");
const Machine = @import("Machine.zig");
const Runtime = @import("Runtime.zig");
const analysis = @import("symbolic/analysis.zig");
const partition = @import("symbolic/color_partition.zig");
const Branch = @import("symbolic/IntervalPlan.zig").Branch;
const approximation = @import("../drawing/style/linearize.zig");
const Color = style.Color;
const Coordinate = style.Gradient.Coordinate;
const Scale = style.Gradient.Scale;
const Interval = expr.partition.Interval;
const Allocator = std.mem.Allocator;

pub fn ColorFunction(comptime dim: usize) type {
    const Analysis = switch (dim) {
        1 => analysis.Intervals,
        2 => analysis.Formula(dim, .conditional),
        else => @compileError("expected one or two independent color parameters"),
    };
    const Colors = @import("symbolic/color_expressions.zig").Colors(Analysis);
    const Program = @import("symbolic/color_program.zig").Program(Analysis);
    const Graph = Colors.Graph;
    const Interpreter = Colors.Interpreter;
    const Formula = struct { program: Program, scratch: Allocator };
    const Range = expr.Bounds(dim).Input;

    return struct {
        const Self = @This();
        pub const Domain = if (dim == 1) Interval else [dim]Interval;
        pub const Point = if (dim == 1) f64 else [dim]f64;
        pub const Box = if (dim == 1) Range else [dim]Range;
        pub const Channels = Color.Bounds(dim).Channels;

        domain: Domain,
        source: if (dim == 1) union(enum) { table: Colors.Palette, formula: Formula } else Formula,
        estimated: if (dim == 1) bool else void = if (dim == 1) false else {},

        fn axes(comptime T: type, input: if (dim == 1) T else [dim]T) [dim]T {
            return if (dim == 1) .{input} else input;
        }

        fn validate(domain: Domain) !void {
            inline for (axes(Interval, domain)) |d| {
                if (!std.math.isFinite(d.low) or !std.math.isFinite(d.high) or d.low > d.high or
                    (d.low == d.high and !d.contains(d.low))) return error.InvalidDomain;
            }
        }

        /// The output arena and runtime allocator must outlive queries.
        /// No VM values or construction scratch survive binding.
        pub fn bind(arena: Allocator, runtime: *Runtime, machine: *const Machine, f: bc.types.Function, domain: Domain, ip: *usize) !Self {
            try validate(domain);
            if (dim == 2) return .{
                .domain = domain,
                .source = .{ .program = try Program.bind(arena, runtime, machine, f, ip), .scratch = runtime.gpa },
            };
            var temporary = std.heap.ArenaAllocator.init(runtime.gpa);
            defer temporary.deinit();
            const work = temporary.allocator();
            var extra = try Colors.init(work, arena, runtime, machine, f);
            if (f.target() == .native) {
                const call = try extra.apply(f, &.{.unset}, &.{});
                if (call.id != .sample or call.args[1] != .unset) return error.Unsupported;
                return .{ .domain = domain, .source = .{ .table = try extra.palette(arena, call.args) } };
            }
            var solver: expr.Solver = .{ .arena = work, .scratch = runtime.gpa, .max_regions = Interpreter.max_pieces, .inputs = .geometry };
            const program = try Program.compile(extra, f, .{ .solver = &solver }, domain, ip);
            return .{
                .domain = domain,
                .source = .{ .formula = .{ .program = program, .scratch = runtime.gpa } },
                .estimated = solver.estimated,
            };
        }

        pub fn sample(self: *const Self, point: Point) !Color {
            return Points.run(self, point, null);
        }

        /// A closed box must fit the bound domain. Subdivide means a single
        /// proof was insufficient. No branch is speculatively evaluated.
        pub fn bounds(self: *const Self, box: Box) !Channels {
            return Boxes.run(self, box, null);
        }

        pub const Points = Query(Graph.Values);
        pub const Boxes = Query(Graph.Bounds);

        /// A query borrows its function and cumulative budget. Each start
        /// invalidates values, preserving capacity and prepared transforms.
        fn Query(comptime Pass: type) type {
            const point = Pass == Graph.Values;
            const Input = if (point) Point else Box;
            return struct {
                const Q = @This();
                function: *const Self,
                // The immutable function supplies the discriminant.
                state: if (dim == 1) union { table: *usize, formula: Pass } else Pass,
                predicates: if (dim == 2) []?bool else void,
                ip: if (dim == 2) usize else void = if (dim == 2) 0 else {},

                pub fn init(function: *const Self, remaining: *usize) !Q {
                    if (dim == 1) return .{
                        .function = function,
                        .state = switch (function.source) {
                            .table => .{ .table = remaining },
                            .formula => |*f| .{ .formula = Pass.init(f.scratch, f.program.graph, remaining) },
                        },
                        .predicates = {},
                    };
                    const formula = &function.source;
                    return .{
                        .function = function,
                        .state = Pass.init(formula.scratch, formula.program.graph, remaining),
                        .predicates = try formula.scratch.alloc(?bool, formula.program.plan.definitions),
                    };
                }

                pub fn deinit(self: *Q) void {
                    if (dim == 1) return switch (self.function.source) {
                        .table => {},
                        .formula => self.state.formula.deinit(),
                    };
                    self.function.source.scratch.free(self.predicates);
                    self.state.deinit();
                }

                pub inline fn evaluate(self: *Q, input: Input) !Pass.Value {
                    return run(self.function, input, self);
                }

                // Inline so one-shot queries pay for a pass only after
                // table lookup, constant and endpoint returns are ruled out.
                inline fn run(f: *const Self, input: Input, reuse: ?*Q) !Pass.Value {
                    const values = axes(if (point) f64 else Range, input);
                    inline for (axes(Interval, f.domain), values) |d, x| {
                        if (point) {
                            _ = try Coordinate.scalar(x);
                            if (!d.contains(x)) return error.InvalidDomain;
                        } else {
                            if (!std.math.isFinite(x.lo) or !std.math.isFinite(x.hi)) return error.NonFinite;
                            if (x.lo > x.hi or !d.contains(x.lo) or !d.contains(x.hi)) return error.InvalidDomain;
                        }
                    }
                    var work: usize = Interpreter.max_work;
                    const branch = if (dim == 1) switch (f.source) {
                        .table => |p| return if (point)
                            p.scale.sample(.{ .value = input }, p.space)
                        else
                            palette.bounds(p.scale, p.space, input, if (reuse) |q| q.state.table else &work),
                        .formula => |*formula| blk: {
                            const b = formula.program.plan.at(if (point) input else input.lo);
                            if (point) {
                                if (b.known(input)) |v| return v.*;
                            } else if (!b.piece.domain.contains(input.hi)) return error.Subdivide;
                            break :blk b;
                        },
                    } else {};

                    if (dim == 1) {
                        if (reuse) |q| return interval(&q.state.formula, branch, input, f.estimated);
                        return oneInterval(f, branch, input);
                    }
                    var local = if (reuse == null) try init(f, &work) else undefined;
                    defer if (reuse == null) local.deinit();
                    const q = reuse orelse &local;
                    try q.state.start(values);
                    const root = try f.source.program.plan.run(&q.state, q.predicates, &q.ip);
                    return finish(&q.state, if (point) root.? else root orelse return error.Subdivide, false);
                }

                // Keep the full expression frame off the direct table,
                // constant and endpoint paths.
                noinline fn oneInterval(f: *const Self, branch: *const Branch, input: Input) !Pass.Value {
                    const formula = &f.source.formula;
                    var work: usize = Interpreter.max_work;
                    var pass: Pass = undefined;
                    pass.initInPlace(formula.scratch, formula.program.graph, &work);
                    defer pass.deinit();
                    return interval(&pass, branch, input, f.estimated);
                }

                inline fn interval(pass: *Pass, branch: *const Branch, input: Input, estimated: bool) !Pass.Value {
                    try pass.start(.{input});
                    return finish(pass, try branch.run(pass), estimated);
                }

                // The graph tracks the root's own dependencies. An estimate
                // in a prior decision or eager check affects every channel.
                inline fn finish(pass: *Pass, root: Colors.Root, estimated: bool) !Pass.Value {
                    if (point) return pass.evaluate(root);
                    const inherited = estimated or pass.scalars.estimated;
                    // For a tensor product, forward the large result directly
                    // whenever there is no additional proof dependency. For
                    // a curve the compiler can update the small result in place.
                    if (dim == 2 and !inherited) return pass.evaluate(root);
                    var result = pass.evaluate(root);
                    if (result) |*channels| {
                        if (inherited) for (channels) |*v| {
                            v.estimated = true;
                        };
                    } else |err| return err;
                    return result;
                }
            };
        }

        pub const Piece = partition.Piece;
        pub const Options = approximation.Options;
        pub const Linearization = approximation.Result;

        /// Direct scales borrow their stops. Their coordinate is the input.
        pub fn fromScale(scale: Scale, space: Color.Space, domain: Interval) !Self {
            if (dim != 1) @compileError("a direct scale takes one parameter");
            try validate(domain);
            try scale.validate();
            return .{ .domain = domain, .source = .{ .table = .{ .scale = scale, .space = space } } };
        }

        const Span = struct {
            branch: *const Branch,
            values: *Graph.Values,
            pass: *Graph.Bounds,

            pub fn sample(self: *const Span, x: f64) !Color {
                return Points.interval(self.values, self.branch, x, false);
            }

            pub inline fn evaluate(self: *const Span, box: Box) !Channels {
                return Boxes.interval(self.pass, self.branch, box, false);
            }
        };

        /// The resulting RGB scale is valid on this function's domain. Release
        /// it with result.deinit(allocator). RGB table inputs remain borrowed.
        /// Estimates require explicit opt-in; a failed proof returns no prefix.
        pub fn linearize(self: *const Self, allocator: std.mem.Allocator, options: Options) !Linearization {
            if (dim != 1) @compileError("linearization requires an ordered interval");
            const formula = switch (self.source) {
                .table => |p| return approximation.palette(allocator, p.scale, p.space, .{ self.domain.low, self.domain.high }, options),
                .formula => |f| f,
            };
            var out = try approximation.Builder.init(allocator, options);
            errdefer out.deinit();
            if (self.estimated) try out.proof.noteEstimate();
            var values: Graph.Values = undefined;
            values.initInPlace(formula.scratch, formula.program.graph, &out.proof.remaining);
            defer values.deinit();
            var pass: Graph.Bounds = undefined;
            pass.initInPlace(formula.scratch, formula.program.graph, &out.proof.remaining);
            defer pass.deinit();
            var previous: ?Color = null;
            for (formula.program.plan.branches) |*branch| {
                const p = branch.piece;
                const d = p.domain;
                if (previous == null or !std.meta.eql(previous.?, p.first)) {
                    // A scale selects its right limit at a repeated position.
                    // An isolated value or left-continuous jump cannot be stored.
                    if (previous != null and !d.left_closed) return error.UnrepresentablePoint;
                    try out.append(d.low, p.first);
                }
                previous = p.last;
                if (p.kind == .point) continue;
                if (p.kind == .constant) {
                    try out.append(d.high, p.last);
                    continue;
                }
                pass.ramps.clearRetainingCapacity();
                const span: Span = .{ .branch = branch, .values = &values, .pass = &pass };
                try out.span(&span, d.high, p.last);
            }
            return out.finish();
        }

        /// Emit in increasing coordinate order. Each point belongs to exactly one
        /// piece. A table needs neither materialized positions nor a piece array.
        pub fn visit(self: *const Self, consumer: anytype) !void {
            if (dim != 1) @compileError("visiting pieces requires an ordered interval");
            switch (self.source) {
                .formula => |formula| for (formula.program.plan.branches) |branch| try consumer.emit(branch.piece),
                .table => |p| try visitScale(p, self.domain, consumer),
            }
        }

        fn visitScale(p: Colors.Palette, domain: Interval, consumer: anytype) !void {
            const a: Coordinate = .{ .value = domain.low };
            const b: Coordinate = .{ .value = domain.high };
            var start = domain.low;
            var closed = domain.left_closed;
            var spans = p.scale.intervals(a, b, p.space);
            const last = p.scale.sample(b, p.space);
            while (start != domain.high) {
                const i, const j = spans.stops.span();
                const span = spans.next().?;
                const end = span.cut orelse domain.high;
                const include = span.cut == null and domain.right_closed and std.meta.eql(span.end.color, last);
                const kind: Piece.Kind = if (i == j)
                    .constant
                else
                    partition.spanKind(p.scale.colors[i], p.scale.colors[j], p.space);
                try consumer.emit(Piece{
                    .domain = .{ .low = start, .high = end, .left_closed = closed, .right_closed = include },
                    .first = span.start.color,
                    .last = span.end.color,
                    .kind = kind,
                });
                if (include) return;
                start = end;
                closed = true;
            }
            // The requested end may be a hard stop. The arriving segment has
            // already emitted its left limit, leaving the actual point to emit.
            if (domain.right_closed) try consumer.emit(Piece{ .domain = .{ .low = start, .high = start }, .first = last, .last = last, .kind = .point });
        }
    };
}
