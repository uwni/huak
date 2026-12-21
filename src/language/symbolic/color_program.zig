//! Each plan names roots in exactly one pair of scalar and color graphs.
//! All slices needed by a bound program live in the caller's output arena.
//! The interpreter and its scratch can be destroyed before the first query.
const std = @import("std");
const IntervalPlan = @import("IntervalPlan.zig");
const Machine = @import("../Machine.zig");
const Runtime = @import("../Runtime.zig");
const Function = @import("../types.zig").Function;
const Allocator = std.mem.Allocator;

pub fn Program(comptime Analysis: type) type {
    const Colors = @import("color_expressions.zig").Colors(Analysis);
    const Engine = Colors.Interpreter;
    const Plan = switch (Analysis.plan) {
        .formula => Engine.Formula,
        .intervals => IntervalPlan,
        .blocks => Engine.Blocks,
    };
    return struct {
        const Self = @This();
        graph: Colors.Graph,
        plan: Plan,

        /// Region-free programs need no solver. Only the output arena has
        /// to survive binding, including for captured palettes.
        pub fn bind(arena: Allocator, runtime: *Runtime, machine: *const Machine, f: Function, ip: *usize) !Self {
            if (Analysis.plan == .intervals) @compileError("intervals require a domain and solver");
            const Scratch = if (Analysis.plan == .blocks) @import("../ValueArena.zig") else std.heap.ArenaAllocator;
            var scratch = Scratch.init(runtime.gpa);
            defer scratch.deinit();
            const extra = try Colors.init(scratch.allocator(), arena, runtime, machine, f);
            return compile(extra, f, .{}, {}, ip);
        }

        pub fn compile(extra: Colors, f: Function, policy: Analysis, domain: Analysis.Domain, ip: *usize) !Self {
            const vm = extra.machine;
            var engine = try Engine.bind(extra.arena, vm.program, vm.module_states, f, .color, policy, extra) orelse return error.Unsupported;
            return analyze(&engine, domain, ip);
        }

        fn analyze(engine: *Engine, domain: Analysis.Domain, ip: *usize) !Self {
            const out = engine.extra.output;
            const plan: Plan = switch (Analysis.plan) {
                .formula => blk: {
                    var result = try engine.build(ip);
                    result.checks = try out.dupe(Colors.Observation, result.checks);
                    break :blk result;
                },
                .intervals => try IntervalPlan.collect(engine, domain, ip),
                .blocks => return freeze(engine, ip),
            };
            const program = engine.terms.builder.program();
            const axes = engine.terms.variables;
            const graph = &engine.extra.graph;
            return .{
                .graph = try graph.freeze(out, program, axes),
                .plan = plan,
            };
        }

        // Keep construction and packing out of callers' query loops.
        // Discard the layout and incoming states before reserving the
        // frozen columns. Neither graph contains frame pointers.
        noinline fn freeze(engine: *Engine, ip: *usize) !Self {
            var result = blk: {
                var work = std.heap.ArenaAllocator.init(engine.extra.runtime.gpa);
                defer work.deinit();
                break :blk try borrow(work.allocator(), engine, ip);
            };
            try result.plan.freeze(engine.extra.output, &result.graph);
            return result;
        }

        /// A transient query can supply the engine's own arena for work.
        /// The plan and graph borrow the completed builders until growth
        /// or release. The separate layout and edge state expire on return.
        pub fn borrow(work: Allocator, engine: *Engine, ip: *usize) !Self {
            const plan = try Engine.Blocks.analyze(work, engine, ip);
            return .{
                .graph = try engine.extra.graph.view(engine.terms.builder.program(), engine.terms.variables),
                .plan = plan,
            };
        }

        pub fn evaluate(self: *const Self, pass: anytype) !@TypeOf(pass.*).Value {
            for (self.plan.checks) |v| try v.check(pass);
            return pass.evaluate(self.plan.root);
        }
    };
}
