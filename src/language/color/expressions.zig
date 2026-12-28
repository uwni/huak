//! Values and operations that exist only in color analysis. Captured lists
//! and functions borrow the VM while binding. The resulting graph contains
//! only numbers, colors and indices, and can be sampled without the VM.
const std = @import("std");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const arguments = @import("../arguments.zig");
const numeric = @import("../numeric.zig");
const Dimension = bc.types.units.Dimension;
const expr = @import("drawing").expr;
const style = @import("drawing").style;
const Runtime = @import("../Runtime.zig");
const Machine = @import("../Machine.zig");
const conversions = @import("../runtime/conversions.zig");
const scales = @import("../runtime/scales.zig");
const expressions = @import("../symbolic/scalar.zig");
const color = @import("graph.zig");
const Color = style.Color;
const Scale = style.Gradient.Scale;

pub fn Colors(comptime Analysis: type) type {
    const Terms = expressions.Terms(Analysis);
    const Domain = Analysis.Domain;
    const partitioned = Analysis.plan == .intervals;
    return struct {
        const Self = @This();
        pub const Root = color.Id;
        pub const Graph = switch (Analysis.plan) {
            .intervals => color.Resolved,
            .formula => color.ColorGraph(Analysis.dim),
            .blocks => color.Conditional(Analysis.dim),
        };
        arena: std.mem.Allocator,
        output: std.mem.Allocator,
        runtime: *Runtime,
        machine: *const Machine,
        graph: Graph.Builder = .{},

        pub const Interpreter = @import("../symbolic/interpreter.zig").With(Analysis, Self);

        pub fn init(work: std.mem.Allocator, output: std.mem.Allocator, runtime: *Runtime, machine: *const Machine, f: bc.types.Function) !Self {
            if (f == .bound and f.bound.owner != null and !machine.identity.owns(f.bound.owner)) return error.Unsupported;
            return .{ .arena = work, .output = output, .runtime = runtime, .machine = machine };
        }

        pub const Observation = union(enum) {
            scalar: expr.Id,
            ink: color.Id,

            pub const Errors = error{ InvalidColor, InvalidStyle };

            pub fn bindSymbol(self: Observation, pass: anytype, source: u32) !void {
                switch (self) {
                    .scalar => |id| try pass.scalars.bindSymbol(id, source),
                    .ink => |id| try pass.bindSymbol(id, source),
                }
            }

            pub fn check(self: Observation, pass: anytype) !void {
                switch (self) {
                    .scalar => |id| _ = try pass.scalars.evaluate(.{ .ref = id }),
                    .ink => |id| _ = try pass.evaluate(id),
                }
            }
        };

        pub const Value = union(enum) {
            unset,
            number: Terms.Value,
            angle: Terms.Value,
            ink: color.Id,
            captured: bc.Value,
            list: []const Value,

            pub fn predicate(v: Value) ?Analysis.Boolean {
                return if (v == .number) v.number.predicate() else null;
            }

            pub fn fromPredicate(p: Analysis.Boolean) Value {
                return .{ .number = .fromPredicate(p) };
            }

            pub fn identical(a: Value, b: Value) bool {
                return switch (a) {
                    inline .number, .angle => |v, tag| b == tag and v.identical(@field(b, @tagName(tag))),
                    else => std.meta.eql(a, b),
                };
            }

            pub fn store(v: Value, expected: bc.Type) !Value {
                const kind: bc.Type = switch (v) {
                    .unset => return error.Unsupported,
                    .number => |n| {
                        if (expected.unwrap().is(.angle)) return .{ .angle = try n.store(.number) };
                        return .{ .number = try n.store(expected) };
                    },
                    .angle => .angle,
                    .ink => .color,
                    .list => .list,
                    .captured => |c| c.valueType(),
                };
                if (!expected.accepts(kind)) return error.Unsupported;
                return v;
            }

            fn operand(v: Value) !expr.Operand {
                if (v != .number) return error.Unsupported;
                return v.number.operand();
            }

            pub fn magnitude(v: Value) !Terms.Value {
                return switch (v) {
                    .number => v.number,
                    .angle => v.angle,
                    else => error.Unsupported,
                };
            }

            fn dimension(v: Value) Dimension {
                return if (v == .angle) .rotation else .scalar;
            }

            fn data(v: Value) !bc.Value {
                return if (v == .captured) v.captured else error.Unsupported;
            }

            pub fn id(v: Value) !color.Id {
                return if (v == .ink) v.ink else error.Unsupported;
            }
        };

        /// The scalar solver and the palette search each keep their native
        /// result slice. All siblings of a split have the same result type.
        pub const Parts = if (!partitioned) noreturn else union(enum) {
            number: Analysis.Parts,
            angle: Analysis.Parts,
            ink: []const Stop,

            pub const Stop = struct { domain: Domain, id: color.Id };

            pub fn len(self: Parts) usize {
                return switch (self) {
                    .number, .angle => |p| p.len(),
                    .ink => |p| p.len,
                };
            }

            pub fn next(self: *Parts, domain: *Domain) Value {
                return switch (self.*) {
                    inline .number, .angle => |*p, tag| @unionInit(Value, @tagName(tag), p.next(domain)),
                    .ink => |*p| blk: {
                        const stop = p.*[0];
                        p.* = p.*[1..];
                        domain.* = stop.domain;
                        break :blk .{ .ink = stop.id };
                    },
                };
            }
        };

        pub const Outcome = expressions.Outcome(Value, Parts, Analysis.Boolean);

        pub fn lift(result: Terms.Result, angle: bool) Outcome {
            if (Analysis.plan == .blocks) switch (result) {
                inline .select, .relation, .checked => |v, tag| return @unionInit(Outcome, @tagName(tag), v),
                .value => {},
            };
            if (partitioned and result == .regions) {
                return .{ .regions = if (angle) .{ .angle = result.regions } else .{ .number = result.regions } };
            }
            return .{ .value = if (angle) .{ .angle = result.value } else .{ .number = result.value } };
        }

        pub fn symbol(self: *Self) !Value {
            return self.add(null);
        }

        pub fn add(self: *Self, node: Graph.Slot) !Value {
            return .{ .ink = try self.graph.append(self.arena, node, Interpreter.max_work) };
        }

        pub fn literal(self: *Self, input: bc.Value) !Value {
            const v = input.canonicalScalar();
            return switch (v) {
                .int, .number, .boolean => .{ .number = try .literal(input) },
                .handle => if (v.handle.kind == .gradient) .{ .captured = v } else self.add(.{ .fixed = try self.runtime.color(v) }),
                .quantity => .{ .angle = .{ .number = try conversions.angular(v) } },
                .string, .list, .function, .omitted => .{ .captured = v },
                else => error.Unsupported,
            };
        }

        fn optional(args: []const Value, i: usize) ?Value {
            if (args.len <= i or (args[i] == .captured and args[i].captured == .omitted)) return null;
            return args[i];
        }

        fn space(args: []const Value, i: usize) !Color.Space {
            return scales.spaceOf(if (optional(args, i)) |s| try s.data() else null);
        }

        fn constant(input: expr.Operand) !f64 {
            return switch (input) {
                .quantity => |q| q.value,
                .integer => |n| @floatFromInt(n),
                .ref => error.Unsupported,
            };
        }

        pub const Palette = color.Palette;

        fn decodeScale(self: *Self, allocator: std.mem.Allocator, colors: Value, levels: ?Value) !Scale {
            var scale: Scale = undefined;
            if (colors == .captured and (levels == null or levels.? == .captured)) {
                scale = try scales.readScale(self.runtime, allocator, colors.captured, if (levels) |v| v.captured else null);
            } else {
                // List literals can be built in the function itself. Only a fixed
                // palette has fixed breakpoints in the palette's input coordinate.
                const cs = try self.list(colors);
                const inks = try allocator.alloc(Color, cs.len);
                for (cs, inks) |c, *dest| {
                    const node = (try Graph.expression(&self.graph.nodes.items[try c.id()])).*;
                    if (node != .fixed) return error.Unsupported;
                    dest.* = node.fixed;
                }
                scale = .{ .colors = inks };
                if (levels) |ls| {
                    const xs = try self.list(ls);
                    if (xs.len != cs.len) return error.InvalidStyle;
                    const positions = try allocator.alloc(f64, xs.len);
                    for (xs, positions) |x, *dest| dest.* = try constant(try x.operand());
                    scale.positions = positions;
                }
            }
            if (levels != null) {
                const stops: style.Gradient.Stops = .{ .levels = scale.positions, .colors = scale.colors };
                try stops.validate();
            } else try scale.validate();
            return scale;
        }

        /// A split only retains its resolved pairs. Whole tables that escape
        /// binding must own their arrays independently of the VM.
        pub fn palette(self: *Self, args: []const Value, comptime lifetime: enum { temporary, retained }) !Palette {
            const allocator = if (lifetime == .retained) self.output else self.arena;
            const levels = optional(args, 2);
            if (args[0] == .captured) {
                const options = levels != null or optional(args, 3) != null;
                if (try scales.prepared(self.runtime, args[0].captured, options)) |ink| {
                    // A remap also checks the input domain. Treating its
                    // scale as a function of the original input is unsound.
                    if (ink.remap != null) return error.Unsupported;
                    return .{
                        .scale = if (lifetime == .retained) try ink.scale.dupe(allocator) else ink.scale,
                        .space = ink.space,
                    };
                }
            }
            return .{ .scale = try self.decodeScale(allocator, args[0], levels), .space = try space(args, 3) };
        }

        fn list(self: *Self, v: Value) ![]const Value {
            if (v == .list) return v.list;
            const entries = try conversions.sequence(try v.data());
            const result = try self.arena.alloc(Value, entries.len());
            for (result, 0..) |*item, i| item.* = try self.literal(entries.get(i));
            return result;
        }

        /// Bind a native function value by the same positional and named slots as
        /// VM calls. This includes palette.sample.with(colors, levels: ...).
        pub fn apply(self: *Self, f: bc.types.Function, incoming: []const Value, names: []const ?[]const u8) !struct { id: builtin.Id, args: []const Value } {
            const target = f.target();
            if (target != .native) return error.Unsupported;
            const id = builtin.idAt(target.native) orelse return error.Unsupported;
            const params = arguments.Parameters.native(builtin.signature(id));
            if (params.variadic != null) return error.Unsupported;
            const prior = if (f == .bound) f.bound else null;
            const labels = if (prior) |p| p.names else &.{};
            const captured = if (prior) |p| p.arguments else &.{};
            if (captured.len != labels.len) return error.Unsupported;
            // As for bytecode parameters, resolve indices first. A named
            // override never needs a node for the displaced capture.
            var binding = try arguments.Binding(usize).init(self.arena, params, labels, incoming.len, names);
            for (labels, 0..) |label, i| try binding.priorArgument(label, i);
            for (0..incoming.len) |i| _ = try binding.supply(if (names.len > 0) names[i] else null, i);
            const args = try self.arena.alloc(Value, binding.count);
            for (args, 0..) |*dest, i| dest.* = switch (binding.slots[i]) {
                .bound => |index| try self.literal(captured[index]),
                .supplied => |index| incoming[index],
                .empty => switch (params.missing(i)) {
                    .omitted => .{ .captured = .omitted },
                    else => return error.Unsupported,
                },
            };
            return .{ .id = id, .args = args };
        }

        fn make(self: *Self, model: Color.Model, args: []const Value) !Value {
            var inputs: [4]expr.Operand = undefined;
            var values: [4]f64 = undefined;
            var fixed = true;
            for (&inputs, 0..) |*input, i| {
                const angular = model.isHue(i);
                input.* = if (optional(args, i)) |v|
                    if (angular) try (try v.magnitude()).operand() else try v.operand()
                else if (i == 3) .{ .integer = 1 } else return error.Unsupported;
                if (input.* == .ref) fixed = false else values[i] = try constant(input.*);
            }
            if (fixed) {
                const ink = try Color.make(model, values);
                return self.add(.{ .fixed = ink });
            }
            return self.add(.{ .channels = .{ .model = model, .inputs = inputs } });
        }

        /// Keep the angle on the language stack. Magnitudes enter the existing
        /// scalar evaluator in radians, including constant-folded unit literals.
        fn arithmetic(_: *Self, terms: *Terms, op: bc.Op, domain: Domain, args: []const Value) !?Outcome {
            if (op == .negate or op == .positive) {
                if (args[0] != .angle) return null;
                const n = args[0].angle;
                const v = if (op == .positive) n else (try terms.unary(.negate, n, domain)).value;
                return .{ .value = .{ .angle = v } };
            }
            const operation = numeric.arithmeticOp(op) orelse return null;
            const lhs, const rhs = args[0..2].*;
            if (lhs != .angle and rhs != .angle) return null;
            const dimension = try operation.resultDimension(lhs.dimension(), rhs.dimension()) orelse return error.Unsupported;
            if (!dimension.eql(.scalar) and !dimension.eql(.rotation)) return error.Unsupported;
            const outcome = try terms.binary(op, try lhs.magnitude(), try rhs.magnitude(), domain);
            return lift(outcome, dimension.eql(.rotation));
        }

        /// Drain the source prefix before losing or rearranging inputs.
        /// Comparisons and branches check their own operands.
        /// Lists already observed all their elements, including sublists.
        /// Scalar literals and fixed colors are checked at construction.
        pub fn observe(self: *const Self, op: bc.Op, stack: []const Value, keep: usize, next: *u32) ?Observation {
            const end = switch (op) {
                .bind_arguments, .bind_parameters, .make_list, .store_local, .pop => stack.len,
                .jump_if_false => keep,
                else => if (op.info().numeric == .boolean) keep else 0,
            };
            while (next.* < end) {
                const v = stack[next.*];
                next.* += 1;
                switch (v) {
                    .ink => |id| {
                        const node = Graph.expression(&self.graph.nodes.items[id]) catch return .{ .ink = id };
                        if (node.* != .fixed) return .{ .ink = id };
                    },
                    .angle, .number => |n| if (n == .scalar) return .{ .scalar = n.scalar },
                    else => {},
                }
            }
            if (op != .bind_arguments) next.* = @min(next.*, keep);
            return null;
        }

        pub fn makeList(self: *Self, items: []const Value) !Value {
            return .{ .list = try self.arena.dupe(Value, items) };
        }

        /// Borrow only this instruction's inputs. The interpreter owns all stack
        /// mutations, including resuming each branch after a palette lookup.
        pub fn execute(self: *Self, terms: *Terms, ins: bc.Instruction, domain: Domain, stack: []const Value) !?Outcome {
            const vm = self.machine;
            const item: Value = switch (ins.op) {
                .load_global => try self.literal(vm.getGlobalAt(ins.a) orelse return error.Unsupported),
                .make_list => try self.makeList(stack),
                .call_value => {
                    const callee = try stack[0].data();
                    if (callee != .function or ins.a > vm.program.argument_names.len) return error.Unsupported;
                    const call = try self.apply(callee.function, stack[1..], if (ins.a == 0) &.{} else vm.program.argument_names[ins.a - 1]);
                    return try self.native(terms, call.id, call.args, domain) orelse error.Unsupported;
                },
                else => return self.arithmetic(terms, ins.op, domain, stack),
            };
            return .{ .value = item };
        }

        /// Both call forms supply a checked registry ID and positional slots.
        /// The interpreter handles direct scalar calls with that same ID.
        pub fn native(self: *Self, terms: *Terms, id: builtin.Id, args: []const Value, domain: Domain) !?Outcome {
            if (!builtin.signature(id).acceptsCount(args.len)) return error.Unsupported;
            const item = switch (id) {
                inline .rgb, .hsl, .hsv, .oklab, .oklch => |tag| try self.make(@field(Color.Model, @tagName(tag)), args),
                .hex => try self.add(.{ .fixed = try Color.hex(try conversions.string(try args[0].data())) }),
                .mix => try self.add(.{ .mix = .{ .a = try args[0].id(), .b = try args[1].id(), .weight = try args[2].operand(), .space = try space(args, 3) } }),
                .sample => blk: {
                    const input = try args[1].operand();
                    if (!partitioned and input == .ref) {
                        const pal = try self.palette(args, .retained);
                        break :blk Value{ .ink = try self.graph.appendSample(self.arena, pal, input, Interpreter.max_work) };
                    }
                    const pal = try self.palette(args, .temporary);
                    if (partitioned and input == .ref) return try @import("intervals.zig").Cuts(Self).sample(self, terms, pal, input, domain);
                    const at = try style.Gradient.Coordinate.scalar(try constant(input));
                    break :blk try self.add(.{ .fixed = pal.scale.sample(at, pal.space) });
                },
                else => return null,
            };
            return .{ .value = item };
        }
    };
}
