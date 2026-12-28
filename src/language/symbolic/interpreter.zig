//! Forward symbolic execution of a bound bytecode function. Bind unknown
//! arguments in call order, then execute the same instruction stream for
//! a single formula, forward basic blocks or each connected interval.
const std = @import("std");
const bc = @import("../bytecode.zig");
const builtins = @import("../builtin.zig");
const Parameters = @import("Parameters.zig");
const expr = @import("drawing").expr;
const expressions = @import("scalar.zig");
const analysis = @import("analysis.zig");
const control = @import("blocks.zig");
pub const Scalar = With(analysis.Intervals, void);
pub const Polynomial = With(analysis.Formula(1, .polynomial), void);

/// The solver and arithmetic always use the scalar DAG. Only consumers
/// needing additional values specialize the frame, events and snapshots.
pub fn With(comptime Analysis: type, comptime Extra: type) type {
    return struct {
        const Interpreter = @This();
        const ordinary = Extra == void;
        const Number = Terms.Value;
        const conditional = Analysis.plan == .blocks;
        pub const Value = if (ordinary) Number else Extra.Value;
        /// Only the interpreter can see captured VM values. All three
        /// plans receive a typed root at the return instruction.
        pub const Root = if (ordinary) Number else Extra.Root;
        const Terms = expressions.Terms(Analysis);
        const partitioned = Analysis.plan == .intervals;
        const exact = Analysis.plan == .formula and Analysis.exact;
        const Domain = Analysis.Domain;
        const Parts = if (ordinary) Analysis.Parts else Extra.Parts;
        pub const Observation = if (ordinary) expr.Id else Extra.Observation;

        inline fn wrap(n: Number) Value {
            return if (ordinary) n else .{ .number = n };
        }

        inline fn literal(self: *Interpreter, v: bc.Value) !Value {
            return if (ordinary) Number.literal(v) else self.extra.literal(v);
        }

        pub const max_work = 16_384;
        pub const max_pieces = 1024;

        program: *const bc.Program,
        modules: []const u8,
        function: *const bc.Function,
        terms: Terms,
        extra: Extra,
        // Block-local writes live in the context. Other policies keep
        // the whole local table before the operand stack.
        frame: std.ArrayList(Value) = .empty,
        pc: usize = 0,
        offset: u32 = 0,
        observed: if (ordinary) void else u32 = if (ordinary) {} else 0,
        budget: @import("bindings.zig").Budget = .{ .remaining = max_work },
        slots: if (partitioned) usize else void,
        // Exact arithmetic is deferred. Keep its logical steps beside the DAG,
        // including any literal nodes inserted together with an operator.
        origins: if (exact) std.ArrayList(u32) else void = if (exact) .empty else {},

        pub inline fn stackBase(f: *const bc.Function) usize {
            return if (conditional) f.parameters.len else f.local_types.len;
        }

        pub fn bind(
            arena: std.mem.Allocator,
            program: *const bc.Program,
            modules: []const u8,
            function: bc.types.Function,
            expected: bc.Type,
            policy: Analysis,
            extra: Extra,
        ) !?Interpreter {
            const binding = try Parameters.bind(Analysis.dim, arena, program, function, expected, if (ordinary) null else modules) orelse return null;
            const f = binding.function;

            var self: Interpreter = .{
                .extra = extra,
                .program = program,
                .modules = modules,
                .function = f,
                .terms = try .init(arena, max_work, policy),
                .slots = if (partitioned) Parameters.max_slots - f.local_types.len else {},
            };
            try self.frame.resize(arena, stackBase(f));
            @memset(self.frame.items[binding.slots.len..], .unset);
            for (binding.slots, 0..) |slot, i| {
                const v: Value = switch (slot) {
                    .supplied => |axis| wrap(.{ .scalar = self.terms.variables[axis] }),
                    .bound => |j| try self.literal(binding.captured[j]),
                    .empty => try self.literal(try binding.default(i)),
                };
                self.frame.items[i] = try v.store(f.parameters[i]);
            }
            return self;
        }

        inline fn number(v: Value) !Number {
            if (ordinary) return v;
            return if (v == .number) v.number else error.Unsupported;
        }

        fn builtin(self: *Interpreter, id: builtins.Id, args: []const Value, domain: Domain) !Terms.Result {
            if (args.len == 2) {
                const right = try number(args[1]);
                const left = try number(args[0]);
                return switch (id) {
                    .pow => self.terms.binary(.power, left, right, domain),
                    .min => self.terms.extremum(.min, left, right, domain),
                    .max => self.terms.extremum(.max, left, right, domain),
                    else => error.Unsupported,
                };
            }
            if (args.len != 1) return error.Unsupported;
            const op: bc.types.units.Unary = switch (id) {
                inline .sin, .cos, .sqrt, .abs, .log, .log10, .floor, .ceil, .round => |tag| @field(bc.types.units.Unary, @tagName(tag)),
                else => return error.Unsupported,
            };
            return self.terms.unary(op, try number(args[0]), domain);
        }

        /// A comparison is observable at its original instruction even if
        /// its result is discarded. A branch consumes that value later.
        pub const Blocks = if (conditional) control.Blocks(Interpreter) else void;
        const Context = if (conditional) *control.Context(Interpreter) else void;
        pub const Event = if (conditional) Blocks.Event else union(enum) {
            eager: Observation,
            returned: Root,
            split: Parts,
        };

        const Outcome = if (ordinary) Terms.Result else Extra.Outcome;

        inline fn lift(result: Terms.Result) Outcome {
            return if (ordinary) result else Extra.lift(result, false);
        }

        /// Arithmetic and native calls borrow the same operands. Neither the
        /// scalar nor the color implementation owns the instruction pointer
        /// or may resize the frame.
        fn apply(self: *Interpreter, ins: bc.Instruction, args: []const Value, d: Domain) !Outcome {
            if (ins.op == .call_builtin) {
                const id = builtins.idAt(ins.a) orelse return error.Unsupported;
                if (!ordinary) {
                    if (try self.extra.native(&self.terms, id, args, d)) |result| return result;
                }
                return lift(try self.builtin(id, args, d));
            }
            if (!ordinary) {
                if (try self.extra.execute(&self.terms, ins, d, args)) |result| return result;
            }
            return switch (ins.op) {
                .positive => blk: {
                    const v = try number(args[0]);
                    _ = try v.operand();
                    break :blk .{ .value = wrap(v) };
                },
                .logical_not => .{ .value = wrap(try (try number(args[0])).logicalNot()) },
                .negate => lift(try self.terms.unary(.negate, try number(args[0]), d)),
                .add, .subtract, .multiply, .divide, .remainder, .power, .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => lift(try self.terms.binary(ins.op, try number(args[0]), try number(args[1]), d)),
                else => error.Unsupported,
            };
        }

        /// A value-producing operator replaces its arguments with one
        /// result. Only instructions without operands and duplicate grow
        /// the stack. A split postpones the result until a sibling resumes.
        pub inline fn advance(self: *Interpreter, d: Domain, ip: *usize, context: Context) !Event {
            const f = self.function;
            const a = self.terms.arena;
            while (self.pc < (if (conditional) context.end else f.code.len)) {
                const physical = f.code[self.pc];
                var budget = self.budget;
                try budget.charge(physical.fetchCost());
                ip.* = f.firstStep(self.pc) + self.offset;
                // A logical expression can only absorb a suffix of
                // its arguments, in the original evaluation order.
                if (physical.address.left != .register and physical.address.right == .register) return error.Unsupported;
                const ins = physical.event(self.offset) orelse return error.Unsupported;
                const consumed = (@call(.always_inline, bc.Instruction.arity, .{ins}) orelse return error.Unsupported).consumed;
                const base = stackBase(f);
                if (consumed > self.frame.items.len - base) return error.Unsupported;
                const first = self.frame.items.len - consumed;
                const args = self.frame.items[first..];
                if (!ordinary) if (self.extra.observe(ins.op, self.frame.items[base..], first - base, &self.observed)) |v| return .{ .eager = v };
                self.budget = budget;
                self.offset += 1;
                if (self.offset == physical.address.steps()) {
                    self.pc += 1;
                    self.offset = 0;
                }
                // Refine consumed copies only, preserving the definition
                // in locals and unconsumed aliases on the stack.
                if (conditional) switch (ins.op) {
                    .equal, .not_equal, .jump_if_false, .return_value => for (args) |*v| {
                        v.* = context.refine(v.*);
                    },
                    else => {},
                };
                const outcome: Outcome = switch (ins.op) {
                    .check_module => if (ins.moduleReady(self.modules)) continue else return error.Unsupported,
                    .constant => if (ins.a < self.program.constants.len) .{ .value = try self.literal(self.program.constants[ins.a]) } else return error.Unsupported,
                    .load_local => if (conditional and ins.a >= f.parameters.len) blk: {
                        const v = context.locals.get(ins.a) orelse return error.Unsupported;
                        if (v == .unset) return error.Unsupported;
                        break :blk .{ .value = v };
                    } else if (ins.a < f.local_types.len and self.frame.items[ins.a] != .unset) .{ .value = self.frame.items[ins.a] } else return error.Unsupported,
                    .bind_arguments => {
                        if (ordinary or ins.a >= self.program.argument_bindings.len) return error.Unsupported;
                        try self.program.argument_bindings[ins.a].apply(Value, a, args);
                        continue;
                    },
                    .bind_parameters => {
                        if (ordinary) return error.Unsupported;
                        try Parameters.expand(self, context, ins, args);
                        self.frame.items.len = first;
                        continue;
                    },
                    .duplicate => {
                        try self.frame.append(a, args[0]);
                        continue;
                    },
                    .store_local, .pop => {
                        const v = args[0];
                        self.frame.items.len = first;
                        if (ins.op == .store_local) try Parameters.storeLocal(self, context, ins.a, v);
                        if (ordinary and v == .scalar) return .{ .eager = v.scalar };
                        continue;
                    },
                    .jump, .jump_if_false => {
                        if (ins.a < self.pc or ins.a >= f.code.len) return error.Unsupported;
                        const jump = ins.op == .jump or blk: {
                            const condition = try (try number(args[0])).truth();
                            if (conditional and condition != .known) {
                                self.frame.items.len = first;
                                return .{ .branch = .{ .condition = condition, .yes = self.pc, .no = ins.a } };
                            }
                            break :blk !(if (conditional) condition.known else condition);
                        };
                        if (jump) self.pc = ins.a;
                        self.frame.items.len = first;
                        continue;
                    },
                    .finish_result => .{ .value = try args[0].store(
                        bc.Op.finish_result.contract().outputs.declared.resolve(self.program, f, ins, 0) orelse return error.Unsupported,
                    ) },
                    .return_value => {
                        self.frame.items.len = first;
                        const result = try args[0].store(f.result);
                        return .{ .returned = if (ordinary) result else try result.id() };
                    },
                    else => try self.apply(ins, args, d),
                };
                if (exact) {
                    const count = self.terms.builder.nodes.items.len - self.origins.items.len;
                    try self.origins.appendNTimes(a, @intCast(ip.*), count);
                }
                if (partitioned and outcome == .regions) {
                    self.frame.items.len = first;
                    return .{ .split = outcome.regions };
                }
                if (conditional) switch (outcome) {
                    .value => {},
                    .checked => |check| {
                        args[0] = wrap(.known(check.value));
                        self.frame.items.len = first + 1;
                        return .{ .eager = if (ordinary) check.id else .{ .scalar = check.id } };
                    },
                    inline .relation, .select => |item, tag| {
                        args[0] = wrap(.{ .boolean = .{ .positive = context.next_id } });
                        self.frame.items.len = first + 1;
                        return @unionInit(Event, @tagName(tag), item);
                    },
                };
                if (consumed == 0) {
                    try self.frame.append(a, outcome.value);
                } else {
                    args[0] = outcome.value;
                    self.frame.items.len = first + 1;
                }
            }
            if (conditional) return .{ .jump = self.pc };
            return error.Unsupported;
        }

        /// Each root belongs to the same append-only program. A view is borrowed
        /// until the next instruction. Keep IDs and reacquire the program for later
        /// inspection within the same arena.
        pub const View = struct {
            program: expr.Program,
            variables: [Analysis.dim]expr.Id,
            domain: Domain,
        };

        /// A whole formula has one return and no interval stack. Real-valued
        /// execution must retain discarded computations in order. Exact
        /// extraction visits the entire DAG, so it needs no separate checks.
        pub const Formula = struct {
            root: Root,
            checks: []const Observation,
        };

        pub fn build(self: *Interpreter, ip: *usize) !Formula {
            if (partitioned or conditional) @compileError("build requires a single formula");
            var checks: std.ArrayList(Observation) = .empty;
            while (true) {
                switch (try self.advance({}, ip, {})) {
                    .eager => |item| if (!exact) try checks.append(self.terms.arena, item),
                    .returned => |v| return .{ .root = v, .checks = checks.items },
                    .split => unreachable,
                }
            }
        }

        /// Sibling intervals resume at one instruction with the same prefix. Save
        /// that prefix once per fork, independently of the number of siblings.
        /// The caller's branch-local facts follow the same lifetime as the frame.
        pub fn walk(self: *Interpreter, domain: Domain, ip: *usize, consumer: anytype) !void {
            const Facts = @TypeOf(consumer.*).Facts;
            const Fork = struct {
                pc: usize,
                offset: u32,
                observed: @FieldType(Interpreter, "observed"),
                saved: []const Value,
                rest: Parts,
                facts: Facts,
            };
            var forks: std.ArrayList(Fork) = .empty;
            var pending: usize = 0;
            var facts: Facts = .{};
            var d = domain;
            const a = self.terms.arena;
            // Store instructions can only initialize unset slots. Parameters are
            // already initialized and therefore immutable for the entire walk.
            const fixed = self.function.parameters.len;
            while (true) {
                const event = try self.advance(d, ip, {});
                const view: View = .{ .domain = d, .variables = self.terms.variables, .program = self.terms.builder.program() };
                switch (event) {
                    .eager => |id| {
                        try consumer.observe(&facts, view, id);
                        continue;
                    },
                    .returned => |v| try consumer.emit(facts, view, v),
                    .split => |batch| {
                        const n = batch.len();
                        if (consumer.count() + pending + n > max_pieces) return error.ExpressionLimit;
                        if (n > 0) {
                            var parts = batch;
                            const first = parts.next(&d);
                            if (n > 1) {
                                // Charge logical snapshots, including the resumed value,
                                // so sharing storage cannot silently raise the work limit.
                                const slots = (self.frame.items.len + 1) * (n - 1);
                                if (slots > self.slots) return error.ExpressionLimit;
                                if (@hasDecl(@TypeOf(consumer.*), "reserve")) try consumer.reserve(pending + n);
                                self.slots -= slots;
                                pending += n - 1;
                                try forks.append(a, .{ .pc = self.pc, .offset = self.offset, .observed = self.observed, .saved = try a.dupe(Value, self.frame.items[fixed..]), .rest = parts, .facts = facts });
                            }
                            try self.frame.append(a, first);
                            continue;
                        }
                    },
                }
                // Empty domains and completed returns both resume the next sibling.
                if (forks.items.len == 0) return;
                const fork = &forks.items[forks.items.len - 1];
                self.pc = fork.pc;
                self.offset = fork.offset;
                self.observed = fork.observed;
                self.frame.items.len = fixed + fork.saved.len;
                @memcpy(self.frame.items[fixed..], fork.saved);
                facts = fork.facts;
                pending -= 1;
                // The first sibling already occupied this stack slot. The
                // frame never shrinks its capacity during the walk.
                self.frame.appendAssumeCapacity(fork.rest.next(&d));
                if (fork.rest.len() == 0) _ = forks.pop();
            }
        }
    };
}
