//! A color DAG references one scalar program. The number of independent
//! arguments belongs to its bindings, not to the nodes. A table lookup
//! has one scalar coordinate regardless of the number of arguments.
const std = @import("std");
const expr = @import("../../drawing/expr.zig");
const memo = @import("../../drawing/expr/memo.zig");
const style = @import("../../drawing/style.zig");
const boxes = @import("../../drawing/style/color_bounds.zig");
const palette = @import("../../drawing/style/palette_bounds.zig");
const Color = style.Color;
const Scale = style.Gradient.Scale;
const Allocator = std.mem.Allocator;
pub const Id = u32;

/// The validated table and interpolation space of a scalar lookup.
pub const Palette = struct { scale: Scale, space: Color.Space };

fn Expression(comptime Stops: type) type {
    return union(enum) {
        fixed: Color,
        channels: struct { model: Color.Model, inputs: [4]expr.Operand },
        mix: struct { a: Id, b: Id, weight: expr.Operand, space: Color.Space },
        sample: struct { stops: Stops, coordinate: expr.Operand, space: Color.Space },

        fn scalar(p: expr.Program, operand: expr.Operand) !void {
            switch (operand) {
                .ref => |id| {
                    _ = try p.scalar(id);
                    _ = try p.analysisNode(id.index);
                },
                .integer => {},
                .quantity => |q| {
                    if (!q.dimension.eql(.scalar)) return error.Unsupported;
                    _ = try q.checked();
                },
            }
        }

        fn validate(node: *const @This(), p: expr.Program, index: usize, comptime origin: Origin) !void {
            switch (node.*) {
                .fixed => |c| if (!c.valid()) return error.InvalidColor,
                .channels => |c| for (c.inputs) |input| try scalar(p, input),
                .mix => |m| {
                    if (m.a >= index or m.b >= index) return error.InvalidExpression;
                    try scalar(p, m.weight);
                },
                .sample => |s| {
                    try scalar(p, s.coordinate);
                    if (origin == .external) try s.stops.validate();
                },
            }
        }
    };
}

const Origin = enum { external, builder };

/// A native graph can use the same immutable node slice with either
/// binding. Its owner keeps the scalar program, nodes and tables alive.
pub fn ColorGraph(comptime dim: usize) type {
    return Graph(dim, Scale, false);
}

/// A free color symbol has a slot but no defining expression. Only graphs
/// consumed with control flow admit such slots.
pub fn Conditional(comptime dim: usize) type {
    return Graph(dim, Scale, true);
}

/// The interval interpreter has already proved the active stop pair.
/// Neither a lookup nor a table reference survives in its branches.
pub const Resolved = Graph(1, Scale.Pair, false);

fn Graph(comptime dim: usize, comptime Stops: type, comptime conditional: bool) type {
    return struct {
        const Self = @This();
        pub const Node = Expression(Stops);
        pub const Slot = if (conditional) ?Node else Node;
        pub const Values = Pass(dim, Stops, conditional, expr.PointValues(dim));
        pub const Bounds = Pass(dim, Stops, conditional, expr.Bounds(dim));

        bindings: expr.Bindings(dim),
        nodes: []const Slot,

        pub inline fn expression(slot: *const Slot) error{Unsupported}!*const Node {
            if (!conditional) return slot;
            return if (slot.*) |*e| e else error.Unsupported;
        }

        pub fn bind(program: expr.Program, variables: [dim]expr.Id, nodes: []const Slot) !Self {
            return checked(.external, program, variables, nodes);
        }

        fn checked(comptime origin: Origin, program: expr.Program, variables: [dim]expr.Id, nodes: []const Slot) !Self {
            const bindings = try program.bind(dim, variables);
            if (nodes.len > std.math.maxInt(Id)) return error.ExpressionLimit;
            if (Stops == Scale) for (nodes, 0..) |*slot, i| {
                const node = expression(slot) catch continue;
                try node.validate(program, i, origin);
            };
            return .{ .bindings = bindings, .nodes = nodes };
        }

        /// Full tables are checked at the instruction that introduces them.
        /// Their color and position arrays already live in the result arena.
        /// A resolved pair has no references outside the node.
        pub const Builder = struct {
            nodes: std.ArrayList(Slot) = .empty,

            pub fn reserve(self: *Builder, work: Allocator, additional: usize, limit: usize) !void {
                try self.nodes.ensureTotalCapacityPrecise(work, @min(limit, self.nodes.items.len + additional));
            }

            pub fn append(self: *Builder, work: Allocator, slot: Slot, limit: usize) !Id {
                return self.push(.external, work, slot, limit);
            }

            /// Binding checked the palette under its own level contract.
            pub fn appendSample(self: *Builder, work: Allocator, table: Palette, coordinate: expr.Operand, limit: usize) !Id {
                return self.push(.builder, work, .{ .sample = .{ .stops = table.scale, .space = table.space, .coordinate = coordinate } }, limit);
            }

            fn push(self: *Builder, comptime origin: Origin, work: Allocator, slot: Slot, limit: usize) !Id {
                const index = self.nodes.items.len;
                if (index >= limit) return error.ExpressionLimit;
                // Invalid tables fail on the current path before the slot
                // becomes visible. Symbol slots carry no expression.
                if (origin == .external and Stops == Scale) if (expression(&slot) catch null) |node| {
                    if (node.* == .sample) try node.sample.stops.validate();
                };
                try self.nodes.append(work, slot);
                return @intCast(index);
            }

            /// The borrowed program and the slots expire together on growth.
            pub fn view(self: *const Builder, program: expr.Program, variables: [dim]expr.Id) !Self {
                return checked(.builder, program, variables, self.nodes.items);
            }

            /// Growable arrays share scratch with the interpreter and solver.
            /// Retain only their live prefixes, preserving owner and indices.
            pub fn freeze(self: *const Builder, out: Allocator, program: expr.Program, variables: [dim]expr.Id) !Self {
                if (conditional) @compileError("conditional graphs freeze with their plan");
                var result = try self.view(program, variables);
                result.bindings.program.nodes = try out.dupe(expr.Node, program.nodes);
                result.nodes = try out.dupe(Slot, result.nodes);
                return result;
            }
        };
    };
}

fn Pass(comptime dim: usize, comptime Stops: type, comptime conditional: bool, comptime Scalars: type) type {
    const point = Scalars.Value == f64;
    const Math = Color.Bounds(dim);
    const Ramp = boxes.LabRamp(dim);
    const G = Graph(dim, Stops, conditional);
    const Slot = G.Slot;
    const Error = Allocator.Error || expr.LookupError || @import("../../drawing/units.zig").Error ||
        error{ InvalidColor, ExpressionLimit, Unsupported, Subdivide, PrecisionRange };
    return struct {
        const Self = @This();
        pub const Value = if (point) Color else Math.Channels;

        scalars: Scalars,
        nodes: []const Slot,
        cache: memo.Local(Value),
        ramps: if (point) void else memo.Local(Ramp),

        pub fn init(allocator: Allocator, graph: G, work: *usize) Self {
            return .{
                .nodes = graph.nodes,
                .scalars = .init(allocator, graph.bindings, work),
                .cache = .{},
                .ramps = if (point) {} else .{},
            };
        }

        /// Initialize only occupancy and spill storage at the final
        /// address. A by-value temporary can copy the unused color nets.
        pub fn initInPlace(self: *Self, allocator: Allocator, graph: G, work: *usize) void {
            self.nodes = graph.nodes;
            self.scalars.initInPlace(allocator, graph.bindings, work);
            self.cache.init();
            if (!point) self.ramps.init();
        }

        pub fn deinit(self: *Self) void {
            if (!point) self.ramps.deinit(self.scalars.allocator);
            self.cache.deinit(self.scalars.allocator);
            self.scalars.deinit();
        }

        /// Start a point or box before evaluating roots. A rejected domain
        /// leaves both scalar and color values intact. Work spans all starts.
        pub fn start(self: *Self, inputs: [dim]Scalars.Input) !void {
            try self.scalars.start(inputs);
            self.cache.clearRetainingCapacity();
        }

        pub fn evaluate(self: *Self, root: Id) Error!Value {
            if (root >= self.nodes.len) return error.InvalidExpression;
            return self.visit(root, 0);
        }

        /// A return also depends on preceding guards and eager checks.
        /// Preserve the cached root's own provenance for other consumers.
        pub inline fn returnValue(self: *Self, root: Id, estimated: bool) Error!Value {
            if (point) return self.evaluate(root);
            const inherited = estimated or self.scalars.estimated;
            if (dim == 2 and !inherited) return self.evaluate(root);
            var answer = self.evaluate(root);
            if (answer) |*channels| {
                if (inherited) for (channels) |*v| {
                    v.estimated = true;
                };
            } else |err| return err;
            return answer;
        }

        pub fn bindSymbol(self: *Self, symbol: Id, source: Id) !void {
            if (!conditional) @compileError("only a conditional graph has color symbols");
            if (symbol >= self.nodes.len or source >= symbol or self.nodes[symbol] != null) return error.InvalidExpression;
            if (self.cache.get(symbol) != null) return error.InvalidExpression;
            const value = try self.evaluate(source);
            if (self.scalars.remaining.* == 0) return error.ExpressionLimit;
            self.scalars.remaining.* -= 1;
            try self.cache.put(self.scalars.allocator, symbol, value);
        }

        inline fn fixed(self: *const Self, id: Id) ?Color {
            const node = G.expression(&self.nodes[id]) catch return null;
            return if (node.* == .fixed) node.fixed else null;
        }

        // A fixed node keeps its prepared transform across boxes. For a
        // table only the last pair per node is retained. Distinct intervals
        // in a validated table have distinct left positions, even at jumps.
        // Compose consumes the prepared transform before the next lookup.
        fn ramp(self: *Self, id: Id, pair: Scale.Pair) !*const Ramp {
            const cached = self.ramps.getPtr(id);
            if (cached) |hit| {
                if (Stops == Scale.Pair or hit.pair.positions[0] == pair.positions[0]) return hit;
            }
            const value = try Ramp.init(pair);
            if (cached != null) {
                self.ramps.replace(id, value);
            } else {
                try self.ramps.put(self.scalars.allocator, id, value);
            }
            return self.ramps.getPtr(id).?;
        }

        fn lookup(self: *Self, id: Id, stops: *const Stops, coordinate: Scalars.Value, space: Color.Space) !Value {
            if (point) return stops.sample(.{ .value = coordinate }, space);
            const pair = if (Stops == Scale.Pair) stops.* else switch (palette.select(stops.*, space, coordinate.range)) {
                .fixed => |c| return Math.fixed(c),
                .pair => |p| p,
                .crossing => |cuts| return palette.crossing(dim, cuts, space, &coordinate, self.scalars.remaining),
            };
            const w = try boxes.fraction(coordinate, pair.positions);
            if (space == .oklab) return (try self.ramp(id, pair)).compose(w);
            return Math.mix(Math.fixed(pair.colors[0]), Math.fixed(pair.colors[1]), w, .rgb);
        }

        fn visit(self: *Self, id: Id, depth: usize) Error!Value {
            if (self.cache.get(id)) |v| return v;
            if (self.scalars.remaining.* == 0 or depth > 64) return error.ExpressionLimit;
            self.scalars.remaining.* -= 1;
            const prior_guarded = if (!point and dim == 2) self.scalars.used_guards else false;
            // The estimate of one root must be independent of which other
            // roots were queried first. A shortcut can discard an input
            // color but still rely on its domain check.
            var inherited = false;
            const node = try G.expression(&self.nodes[id]);
            var result: Value = switch (node.*) {
                .fixed => |c| if (point) c else Math.fixed(c),
                .channels => |c| blk: {
                    var channels: [4]Scalars.Value = undefined;
                    for (c.inputs, &channels) |input, *v| v.* = try self.scalars.evaluate(input);
                    if (point) break :blk try Color.make(c.model, channels);
                    for (&channels) |*v| inherited = inherited or v.estimated;
                    Math.convertInPlace(c.model, &channels) catch |err| {
                        if (dim == 2 and (err == error.Subdivide or err == error.InvalidColor) and self.scalars.active_guards.len != 0) {
                            var tightened = false;
                            for (c.inputs, &channels) |input, *v| {
                                const idx: ?u32 = if (input == .ref) input.ref.index else null;
                                if (try self.scalars.tightenBound(idx, v)) tightened = true;
                            }
                            if (tightened) {
                                self.scalars.used_guards = true;
                                try Math.convertInPlace(c.model, &channels);
                            } else return err;
                        } else return err;
                    };
                    break :blk channels;
                },
                .mix => |m| blk: {
                    var w = try self.scalars.evaluate(m.weight);
                    const w_idx: ?u32 = if (m.weight == .ref) m.weight.ref.index else null;
                    if (!point) inherited = w.estimated;
                    if (!point and m.space == .oklab) {
                        if (self.fixed(m.a)) |left| if (self.fixed(m.b)) |right| {
                            const pair: Scale.Pair = .{ .colors = .{ left, right }, .positions = .{ 0, 1 } };
                            break :blk (try self.ramp(id, pair)).compose(w) catch |err| ramp_err: {
                                if (dim == 2 and err == error.Subdivide and self.scalars.active_guards.len != 0 and try self.scalars.tightenBound(w_idx, &w)) {
                                    self.scalars.used_guards = true;
                                    break :ramp_err try (try self.ramp(id, pair)).compose(w);
                                }
                                return err;
                            };
                        };
                    }
                    const a = try self.visit(m.a, depth + 1);
                    const b = try self.visit(m.b, depth + 1);
                    if (!point) for (&a, &b) |*l, *r| {
                        inherited = inherited or l.estimated or r.estimated;
                    };
                    if (point) break :blk try Color.mix(a, b, w, m.space);
                    break :blk Math.mix(a, b, w, m.space) catch |err| mix_err: {
                        if (dim == 2 and err == error.Subdivide and self.scalars.active_guards.len != 0 and try self.scalars.tightenBound(w_idx, &w)) {
                            self.scalars.used_guards = true;
                            break :mix_err try Math.mix(a, b, w, m.space);
                        }
                        return err;
                    };
                },
                .sample => |*s| blk: {
                    const q = try self.scalars.evaluate(s.coordinate);
                    if (!point) inherited = q.estimated;
                    break :blk try self.lookup(id, &s.stops, q, s.space);
                },
            };
            if (!point) for (&result) |*v| {
                v.estimated = v.estimated or inherited;
                self.scalars.estimated = self.scalars.estimated or v.estimated;
            };
            // Do not publish guard-dependent validations into the shared cache.
            if (!point and dim == 2 and self.scalars.used_guards and !prior_guarded) return result;
            try self.cache.put(self.scalars.allocator, id, result);
            return result;
        }
    };
}
