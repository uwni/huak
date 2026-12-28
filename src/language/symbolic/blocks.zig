//! Forward block plan of a symbolic function. A reachable
//! block is interpreted once, after its last possible predecessor. Its
//! edges pass arguments by ordinal, even for two edges from one block.
const std = @import("std");
const bc = @import("../bytecode.zig");
const expr = @import("drawing").expr;
const logic = @import("boolean.zig");
const frame = @import("block_frame.zig");
const Parameters = @import("Parameters.zig");
const numeric = @import("../numeric.zig");
const builtins = @import("../builtin.zig");
pub const Context = frame.Context;
const Allocator = std.mem.Allocator;

// A paid jump can start two blocks (target and fallthrough) and add
// one extra successor. A free result check cannot branch.
pub const Transfer = struct { target: u16, ordinal: u16 };
pub const Branch = struct { test_id: logic.Id, yes: Transfer, no: Transfer };
const Jump = struct { condition: logic.Predicate, yes: usize, no: usize };

/// Separate static capacity from the actual reachable in-degree. Only
/// reached edges populate the argument rows, in insertion order.
const Entry = struct {
    start: u16,
    end: u16,
    offset: u16 = 0,
    len: u16 = 0,
};

const Layout = struct {
    entries: []Entry,
    indices: []u16,
    frame: frame.Layout,
    capacity: usize,
    operation_capacity: usize,
    scalar_capacity: usize,
    color_capacity: usize,

    fn init(a: Allocator, program: *const bc.Program, f: *const bc.Function, comptime has_colors: bool) !Layout {
        // A block executes at most once. A comparison can emit an ordered
        // test or an eager check; stores and discarded values can also
        // emit checks. Native calls have a second result graph only in
        // color analysis. Fold all operand-independent counts here.
        const Sites = struct { scalar: u8, operation: u8 };
        const sites = comptime table: {
            var counts: std.EnumArray(bc.Op, Sites) = undefined;
            for (std.enums.values(bc.Op)) |op| {
                const comparison = numeric.comparisonOp(op) != null;
                counts.set(op, .{
                    .scalar = @intFromBool(op == .constant or op == .negate or comparison or
                        numeric.arithmeticOp(op) != null or (!has_colors and op == .call_builtin)),
                    .operation = @intFromBool(comparison or op == .pop),
                });
            }
            break :table counts;
        };
        const code = f.code;
        if (code.len == 0) return error.Unsupported;
        const indices = try a.alloc(u16, code.len);
        const entries = try bc.blockLayout(Entry, a, code, indices);
        const last = try a.alloc(u16, f.local_types.len);
        const unseen = std.math.maxInt(u16);
        @memset(last, unseen);
        var scalars: usize = 0;
        var colors: usize = 0;
        var stores: usize = 0;
        var redefinitions: usize = 0;
        var operations: usize = 0;
        for (code, 0..) |instruction, i| {
            var offset: u32 = 0;
            while (instruction.event(offset)) |ins| : (offset += 1) {
                const counts = sites.get(ins.op);
                scalars += counts.scalar;
                operations += counts.operation;
                const locals: bc.Instruction.Window = switch (ins.op) {
                    .load_local, .store_local => .{ .base = ins.a, .len = @intFromBool(ins.a < last.len) },
                    .bind_parameters => blk: {
                        const fixed = (try Parameters.declaration(program, f, ins)).fixed;
                        break :blk .{ .base = fixed.base, .len = fixed.len + 1 };
                    },
                    else => .{ .base = 0, .len = 0 },
                };
                for (locals.base..locals.base + locals.len) |slot| {
                    if (ins.op != .load_local) {
                        stores += 1;
                        redefinitions += @intFromBool(last[slot] != unseen);
                        // Storing a predicate records a binding but cannot
                        // require evaluation of a scalar or color.
                        operations += @intFromBool(!f.local_types[slot].is(.boolean));
                    }
                    last[slot] = @intCast(i);
                }
                if (has_colors) switch (ins.op) {
                    .call_builtin => if (builtins.idAt(ins.a)) |id| {
                        const ink = builtins.signature(id).result.is(.color);
                        colors += @intFromBool(ink);
                        scalars += @intFromBool(!ink);
                    },
                    .call_value => colors += 1,
                    else => {},
                };
            }
        }
        var branches: usize = 0;
        for (entries) |entry| {
            const ip = entry.end - 1;
            branches += @intFromBool(code[ip].op.info().flow == .branch);
            for (code[ip].successors(ip)) |next| {
                const to = next orelse continue;
                if (to > ip and to < code.len) entries[indices[to]].len += 1;
            }
        }
        var capacity: u16 = 0;
        var joins: usize = 0;
        for (entries) |*entry| {
            joins += @intFromBool(entry.len > 1);
            entry.offset = capacity;
            capacity += entry.len;
            entry.len = 0;
        }
        // Each store produces one write. Merging distinct definitions of
        // the same slot can add another. A stack-only join needs no such
        // write. As for graph nodes, estimate one result per join and
        // allow normal growth for multiple live locals or partial rows.
        return .{
            .entries = entries,
            .indices = indices,
            .frame = .{
                .last_access = last,
                .local_writes = stores + @min(joins, redefinitions),
                .branches = branches,
            },
            .capacity = capacity,
            .operation_capacity = operations,
            .scalar_capacity = scalars + joins,
            .color_capacity = colors + joins,
        };
    }
};

pub fn Blocks(comptime Engine: type) type {
    const Observation = Engine.Observation;
    const Frame = Context(Engine);
    if (3 * Engine.max_work + 1 > std.math.maxInt(u16) or Parameters.max_slots > std.math.maxInt(u16))
        @compileError("block and input offsets must cover the execution budgets");
    if (Engine.max_work + Parameters.max_slots / 2 > std.math.maxInt(logic.Id))
        @compileError("boolean definition IDs must cover instructions and parameter rows");
    const Failure = numeric.NumericError || bc.types.units.Error ||
        (if (Observation == expr.Id) error{} else Observation.Errors);
    return struct {
        const Self = @This();

        pub const Event = union(enum) {
            eager: Observation,
            relation: expr.Id,
            select: logic.Select,
            branch: Jump,
            jump: usize,
            returned: Engine.Root,
        };

        const Operation = struct {
            ip: u32,
            kind: union(enum) {
                relation: expr.Id,
                select: logic.Select,
                eager: Observation,
            },
        };

        const Exit = union(enum) {
            jump: Transfer,
            branch: Branch,
            returned: Engine.Root,
            failure: Failure,
        };

        const Block = struct {
            // At most one operation per instruction.
            first: u16 = 0,
            len: u16 = 0,
            first_id: logic.Id = 0,
            parameters: frame.Parameters = .{},
            ip: u32 = 0,
            exit: Exit,

            fn resolve(self: *Block, entries: []const Entry) void {
                switch (self.exit) {
                    .jump => |*edge| edge.target = entries[edge.target].offset,
                    .branch => |*b| {
                        b.yes.target = entries[b.yes.target].offset;
                        b.no.target = entries[b.no.target].offset;
                    },
                    .returned, .failure => {},
                }
            }
        };

        // All slices share the expression graph's lifetime.
        blocks: []const Block,
        operations: []const Operation,
        inputs: @import("block_parameters.zig").Table(Engine).Columns,
        definitions: usize,
        work: usize,

        const Builder = struct {
            arena: Allocator,
            entries: []Entry,
            indices: []const u16,
            incoming: []Frame.Incoming,
            frame: Frame,
            ops: std.ArrayList(Operation),

            fn append(self: *Builder, op: Operation) !void {
                try self.ops.append(self.arena, op);
                if (op.kind != .eager) self.frame.next_id += 1;
            }

            fn send(self: *Builder, pc: usize, state: Frame.Incoming) !Transfer {
                if (pc < self.frame.end or pc >= self.indices.len) return error.Unsupported;
                const target = self.indices[pc];
                const next = &self.entries[target];
                if (next.start != pc) return error.Unsupported;
                const ordinal = next.len;
                self.incoming[next.offset + ordinal] = state;
                next.len += 1;
                return .{ .target = target, .ordinal = ordinal };
            }

            fn interpret(self: *Builder, engine: anytype, ip: *usize) !Exit {
                const fixed = @TypeOf(engine.*).stackBase(engine.function);
                while (true) {
                    const ev = engine.advance({}, ip, &self.frame) catch |err| {
                        // Only semantic failures are path-local. Allocation,
                        // structural errors and budgets abort construction.
                        inline for (std.meta.tags(Failure)) |failure| {
                            if (@as(anyerror, err) == failure) return .{ .failure = failure };
                        }
                        return err;
                    };
                    switch (ev) {
                        inline .relation, .select, .eager => |item, tag| try self.append(.{
                            .ip = @intCast(ip.*),
                            .kind = @unionInit(@FieldType(Operation, "kind"), @tagName(tag), item),
                        }),
                        .returned => |v| return .{ .returned = v },
                        .jump => |pc| return .{ .jump = try self.send(pc, try self.frame.exit(engine.frame.items[fixed..])) },
                        .branch => |b| {
                            const state = try self.frame.exit(engine.frame.items[fixed..]);
                            // Both edges deliver exactly the same state before
                            // assumptions. The comparison itself stays ordered.
                            if (b.yes == b.no) return .{ .jump = try self.send(b.yes, state) };
                            // Resolve polarity once. Runtime decisions and path
                            // assumptions both refer to the same definition.
                            const id = b.condition.ref();
                            const positive = b.condition == .positive;
                            return .{ .branch = .{
                                .test_id = id,
                                .yes = try self.send(if (positive) b.yes else b.no, try self.frame.assume(state, id, true)),
                                .no = try self.send(if (positive) b.no else b.yes, try self.frame.assume(state, id, false)),
                            } };
                        },
                    }
                }
            }
        };

        /// Only the layout and edge state borrow work. Plan columns are
        /// built beside the graphs and survive the last incoming edge.
        pub fn analyze(work: Allocator, engine: *Engine, ip: *usize) !Self {
            const a = engine.terms.arena;
            const f = engine.function;
            try frame.Layout.checkWork(engine);
            const layout = try Layout.init(work, engine.program, f, Observation != expr.Id);
            const capacity = Parameters.max_slots - f.local_types.len;
            const context = try Frame.init(engine, work, layout.frame, capacity);
            const incoming = try work.alloc(Frame.Incoming, layout.capacity);

            // Reserve the plan arrays together, after the transient frame.
            const blocks = try a.alloc(Block, layout.entries.len);
            var b: Builder = .{
                .arena = a,
                .entries = layout.entries,
                .indices = layout.indices,
                .incoming = incoming,
                .frame = context,
                .ops = try .initCapacity(a, layout.operation_capacity),
            };
            try engine.terms.reserve(layout.scalar_capacity);
            if (Observation != expr.Id) try engine.extra.graph.reserve(a, layout.color_capacity, Engine.max_work);
            var count: usize = 0;
            for (layout.entries, 0..) |*entry, index| {
                if (index != 0 and entry.len == 0) continue;
                engine.pc = entry.start;
                engine.offset = 0;
                ip.* = f.firstStep(entry.start);
                b.frame.end = entry.end;
                const first = b.ops.items.len;
                const first_id = b.frame.next_id;
                const params: frame.Parameters = if (index == 0) .{} else params: {
                    const edges = b.incoming[entry.offset..][0..entry.len];
                    const fixed = @TypeOf(engine.*).stackBase(engine.function);
                    try engine.frame.resize(a, fixed + edges[0].stack.len);
                    break :params try b.frame.enter(entry.start, edges, engine.frame.items[fixed..]);
                };
                const exit = try b.interpret(engine, ip);
                // Every edge is forward. Once the incoming rows have been
                // consumed, their offset can store this block's dense index.
                entry.offset = @intCast(count);
                blocks[count] = .{
                    .first = @intCast(first),
                    .first_id = first_id,
                    .parameters = params,
                    .exit = exit,
                    .ip = @intCast(ip.*),
                    .len = @intCast(b.ops.items.len - first),
                };
                count += 1;
            }
            if (count != blocks.len) for (blocks[0..count]) |*block| block.resolve(layout.entries);
            return .{
                .blocks = blocks[0..count],
                .operations = b.ops.items,
                .inputs = b.frame.table.columns(),
                .definitions = b.frame.next_id,
                .work = capacity - b.frame.budget.remaining,
            };
        }

        /// Copy the live columns of one completed analysis into one allocation.
        /// Graph and plan references are indices. The scalar owner, node order
        /// and edge ordinals survive the move without rewriting any payload.
        pub fn freeze(self: *Self, out: Allocator, graph: anytype) !void {
            const nodes = if (Observation == expr.Id)
                .{&graph.program.nodes}
            else
                .{ &graph.bindings.program.nodes, &graph.nodes };
            const columns = nodes ++ .{
                &self.blocks, &self.operations, &self.inputs.predicates, &self.inputs.targets, &self.inputs.sources,
            };
            // The instruction, slot and node budgets bound the column sizes.
            // Reserve before changing any slice so allocation failure leaves
            // the borrowed graph and plan intact.
            comptime var alignment = 1;
            var size: usize = 0;
            inline for (columns) |p| {
                const T = std.meta.Elem(@TypeOf(p.*));
                alignment = @max(alignment, @alignOf(T));
                size = std.mem.alignForward(usize, size, @alignOf(T)) + @sizeOf(T) * p.len;
            }
            const buffer = try out.alignedAlloc(u8, .fromByteUnits(alignment), size);
            var storage = std.heap.FixedBufferAllocator.init(buffer);
            inline for (columns) |p| {
                p.* = storage.allocator().dupe(std.meta.Elem(@TypeOf(p.*)), p.*) catch unreachable;
            }
        }

        pub inline fn enter(self: *const Self, next: Transfer, pass: anytype, values: []?bool) !void {
            const block = &self.blocks[next.target];
            const params = block.parameters;
            params.bindBooleans(self.inputs.predicates, next.ordinal, values, block.first_id);
            if (params.symbols != 0) try params.bindSymbols(&self.inputs, next.ordinal, pass);
        }

        /// Populate `out[id]` with the scalar relation defining boolean `id`,
        /// or null when `id` comes from a block parameter or boolean select.
        pub fn fillRelations(self: *const Self, out: []?expr.Id) void {
            @memset(out, null);
            for (self.blocks) |block| {
                var id = block.first_id + block.parameters.booleans;
                for (self.operations[block.first..][0..block.len]) |op| {
                    switch (op.kind) {
                        .eager => continue,
                        .relation => |r| out[id] = r,
                        .select => {},
                    }
                    id += 1;
                }
            }
        }

        /// The same operations run after either a single transfer or a join.
        /// Only the consumer of the exit decides how to handle uncertainty.
        pub inline fn execute(self: *const Self, index: u16, pass: anytype, values: []?bool, ip: *usize) !Exit {
            const block = &self.blocks[index];
            var id = block.first_id + block.parameters.booleans;
            for (self.operations[block.first..][0..block.len]) |op| {
                errdefer ip.* = op.ip;
                const answer: ?bool = switch (op.kind) {
                    .eager => |v| {
                        if (Observation == expr.Id) _ = try pass.evaluate(.{ .ref = v }) else try v.check(pass);
                        continue;
                    },
                    .relation => |r| if (Observation == expr.Id) try pass.compare(r) else try pass.scalars.compare(r),
                    .select => |choice| choice.result(values),
                };
                values[id] = answer;
                id += 1;
            }
            ip.* = block.ip;
            return switch (block.exit) {
                .branch => |b| if (values[b.test_id]) |answer| .{ .jump = if (answer) b.yes else b.no } else block.exit,
                else => block.exit,
            };
        }

        pub fn run(self: *const Self, pass: anytype, values: []?bool, ip: *usize) !?Engine.Root {
            return self.follow(pass, values, ip, {});
        }

        /// Run the definite prefix once. Only a covering query keeps the
        /// undecided successors. Unused unknown predicates need no fork.
        pub fn follow(self: *const Self, pass: anytype, values: []?bool, ip: *usize, fork: anytype) !?Engine.Root {
            if (values.len < self.definitions) return error.ExpressionLimit;
            var next: Transfer = .{ .target = 0, .ordinal = 0 };
            while (true) {
                try self.enter(next, pass, values);
                next = switch (try self.execute(next.target, pass, values, ip)) {
                    .returned => |v| return v,
                    .failure => |err| return err,
                    .jump => |edge| edge,
                    .branch => |b| {
                        if (@TypeOf(fork) != void) fork.* = b;
                        return null;
                    },
                };
            }
        }
    };
}
