//! Executes compiler-proved construction regions. Computation runs in isolated
//! VMs; small publication nodes commit owners in source order. Ready workers
//! never block on a future or touch another execution's mutable arena.
const std = @import("std");
const bc = @import("../bytecode.zig");
const Machine = @import("../Machine.zig");
const Runtime = @import("../Runtime.zig");
const Value = @import("../types.zig").Value;
const Workers = @import("workers");
const effects = @import("effects.zig");

pub const Stats = struct {
    regions: usize = 0,
    tasks: usize = 0,
    peak_active: usize = 0,
};

const Executor = @This();

allocator: std.mem.Allocator,
runtime: *Runtime,
stats: Stats = .{},

/// Keep the executor and Runtime at stable addresses through execution.
/// The allocator must support allocation/free on the I/O worker threads.
pub fn attach(self: *Executor, machine: *Machine) void {
    if (self.runtime.backends.workers.limit(2) <= 1 or machine.program.task_regions.len == 0) return;
    // Effect proofs describe the canonical Runtime callbacks. A wrapper or
    // another task hook can change observable behavior; keep that host's
    // execution path rather than replacing its callbacks in child VMs.
    const expected = self.runtime.host();
    if (machine.host.ptr != expected.ptr or machine.host.tasks != null or
        !std.meta.eql(machine.host.vtable.*, expected.vtable.*)) return;
    if (!usablePlan(machine.program)) return;
    machine.host.tasks = .{ .ptr = self, .vtable = &.{ .globals = .vm, .dispatch = dispatch } };
}

/// Validate the scheduling structure once before installing the hook.
/// Transitive reads, callee effects and ownership are compiler proofs about
/// immutable code. A host assembling its own bytecode must omit the plan.
fn usablePlan(program: *const bc.Program) bool {
    const globals = program.global_types.len;
    if (globals > effects.limits.globals) return false;
    var work: effects.Budget = .{};
    for (program.task_regions, 0..) |region, i| {
        if (i != 0) {
            const prev = program.task_regions[i - 1];
            if (prev.function > region.function or (prev.function == region.function and prev.end > region.start)) return false;
        }
        if (region.function >= program.functions.len or region.tasks.len < 2 or region.tasks.len > globals) return false;
        const function = &program.functions[region.function];
        if (region.start >= region.end or region.end > function.code.len) return false;
        var writers: std.bit_set.Static(effects.limits.globals) = .empty;
        var next = region.start;
        var minimum_steps: u32 = 0;
        for (region.tasks) |task| {
            if (task.function != region.function or task.start != next or task.end >= region.end or !task.valid(program)) return false;
            const kind = program.global_types[task.global];
            if ((!kind.is(.picture) and !kind.is(.object)) or writers.isSet(task.global)) return false;
            writers.set(task.global);
            if (task.reads.len > globals or !work.consume(task.reads.len)) return false;
            var reads: @TypeOf(writers) = .empty;
            for (task.reads) |global| {
                if (global >= globals or global == task.global or reads.isSet(global)) return false;
                reads.set(global);
            }
            for (function.code[task.start..task.end]) |ins| {
                if (!ins.validAddress() or !work.consume(ins.address.steps())) return false;
                minimum_steps += ins.baseCost();
                var offset: u32 = 0;
                while (ins.event(offset)) |event| : (offset += 1) {
                    if (!effects.allowedInTask(event.op)) return false;
                    if (event.op == .load_global and (event.a >= globals or !reads.isSet(event.a))) return false;
                }
            }
            if (!work.consume(1)) return false;
            minimum_steps += 1;
            next = task.end + 1;
        }
        if (next != region.end or region.minimumSteps(program) != minimum_steps) return false;
    }
    return true;
}

fn dispatch(context: ?*anyopaque, parent: *Machine, region: *const bc.TaskRegion) Machine.Error!bool {
    const self: *Executor = @ptrCast(@alignCast(context.?));
    const budget = self.runtime.backends.workers;
    const io = budget.io orelse return false;
    const concurrency = budget.limit(region.tasks.len);
    if (concurrency <= 1) return false;
    const remaining = parent.remaining();
    // Run short prefixes directly, including any earlier errors.
    if (remaining < region.minimumSteps(parent.program)) return false;
    // A tiny bounded region amortizes planning and owner transfer; the
    // compiler supplies only whole construction expressions, never glyphs.
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const outcomes = try a.alloc(Outcome, region.tasks.len);
    @memset(outcomes, .{});
    defer for (outcomes) |*outcome| outcome.deinit();
    const dependencies = try a.alloc([]const usize, region.tasks.len * 2);
    const inputs = try a.alloc([]const Input, region.tasks.len);
    const producers = try a.alloc(?usize, parent.globals.len);
    @memset(producers, null);
    // Source-order publication can be delayed by one expensive early
    // task. Bound completed-but-unpublished VMs as well as active workers.
    const window = @min(region.tasks.len, concurrency * 2);
    var needs_typst = false;
    for (region.tasks, 0..) |task, index| {
        needs_typst = needs_typst or task.uses_typst;
        var predecessors: std.ArrayList(usize) = .empty;
        var bindings: std.ArrayList(Input) = .empty;
        for (task.reads) |global| {
            if (producers[global]) |previous| {
                try predecessors.append(a, previous * 2 + 1);
                try bindings.append(a, .{ .global = global, .producer = previous });
            }
        }
        if (index >= window) {
            const credit = (index - window) * 2 + 1;
            if (std.mem.findScalar(usize, predecessors.items, credit) == null) try predecessors.append(a, credit);
        }
        dependencies[index * 2] = predecessors.items;
        inputs[index] = bindings.items;
        producers[task.global] = index;
        dependencies[index * 2 + 1] = if (index == 0)
            try a.dupe(usize, &.{index * 2})
        else
            try a.dupe(usize, &.{ index * 2, index * 2 - 1 });
    }
    const previous_diagnostic = self.runtime.native_message;
    self.runtime.prepareTasks(needs_typst) catch |err| {
        // Preparation is speculative: a later text request must not hide
        // an earlier arithmetic error or erase its successful prefix.
        self.runtime.native_message = previous_diagnostic;
        if (err == error.OutOfMemory or err == error.TypstPanic) return parent.taskFailure(err);
        return false;
    };
    const checkpoint = self.runtime.checkpointTasks();
    var committed = false;
    defer if (!committed) self.runtime.rollbackTasks(checkpoint);
    var shared: Shared = .{
        .owner = self,
        .io = io,
        .child_workers = budget.nested(concurrency),
        .parent = parent,
        .region = region,
        .outcomes = outcomes,
        .inputs = inputs,
        .remaining = remaining,
    };
    Workers.init(io, concurrency).runGraph(self.allocator, dependencies, &shared, Shared.one) catch |err|
        return parent.taskFailure(err);
    self.stats.regions += 1;
    self.stats.tasks += shared.executed.load(.acquire);
    self.stats.peak_active = @max(self.stats.peak_active, shared.peak.load(.acquire));
    if (shared.budget_fallback) return false;
    // Failed computations do not have publication nodes. An earlier budget
    // failure takes precedence over a later worker's arithmetic/layout error.
    for (outcomes, 0..) |*outcome, index| {
        if (outcome.cause != null) {
            if (outcome.steps > remaining - shared.spent) return false;
            // Diagnostic copies may allocate. Finish them before publishing
            // language handles whose owners rollback would otherwise free.
            if (outcome.machine) |*child| try parent.copyTaskFailure(child);
            for (outcomes[0..index], region.tasks[0..index]) |prefix, task| {
                if (!prefix.published) break;
                parent.globals[task.global] = prefix.value;
                parent.initialized[task.global] = true;
            }
            parent.steps += shared.spent + outcome.steps;
            committed = true;
            if (outcome.infrastructure) |err| return parent.taskFailure(err);
            return outcome.cause.?;
        }
    }
    // A validated acyclic region must publish every task unless execution
    // failed. Do not silently skip bytecode on a malformed host plan.
    for (outcomes) |outcome| if (!outcome.published) return parent.taskFailure(error.InvalidTaskGraph);
    for (outcomes, region.tasks) |outcome, task| {
        parent.globals[task.global] = outcome.value;
        parent.initialized[task.global] = true;
    }
    parent.steps += shared.spent;
    parent.frames.items[parent.frames.items.len - 1].ip = region.end;
    committed = true;
    return true;
}

const Outcome = struct {
    runtime: ?Runtime = null,
    machine: ?Machine = null,
    value: Value = .unit,
    cause: ?Machine.Error = null,
    infrastructure: ?anyerror = null,
    steps: u64 = 0,
    published: bool = false,

    fn deinit(self: *Outcome) void {
        if (self.machine) |*machine| machine.deinit();
        if (self.runtime) |*runtime| runtime.deinit();
        self.machine = null;
        self.runtime = null;
    }
};

const Input = struct { global: u32, producer: usize };

const Shared = struct {
    owner: *Executor,
    io: std.Io,
    child_workers: Workers,
    parent: *Machine,
    region: *const bc.TaskRegion,
    outcomes: []Outcome,
    inputs: []const []const Input,
    remaining: u64,
    spent: u64 = 0,
    budget_fallback: bool = false,
    metadata: std.Io.Mutex = .init,
    active: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),
    executed: std.atomic.Value(usize) = .init(0),

    fn one(self: *Shared, node: usize) bool {
        const index = node / 2;
        if (node % 2 != 0) return self.publish(index);
        return self.compute(index);
    }

    fn compute(self: *Shared, index: usize) bool {
        const outcome = &self.outcomes[index];
        const task = self.region.tasks[index];
        defer self.owner.runtime.backends.typst.clearError();
        const active = self.active.fetchAdd(1, .acq_rel) + 1;
        _ = self.peak.fetchMax(active, .monotonic);
        _ = self.executed.fetchAdd(1, .monotonic);
        defer _ = self.active.fetchSub(1, .release);
        self.metadata.lockUncancelable(self.io);
        outcome.runtime = self.owner.runtime.forkTask(self.child_workers) catch |err| {
            self.metadata.unlock(self.io);
            outcome.cause = hostError(err);
            outcome.infrastructure = err;
            return false;
        };
        self.metadata.unlock(self.io);
        const ancestor_count = self.parent.frames.items.len - 1;
        outcome.machine = Machine.init(self.owner.allocator, self.parent.program, outcome.runtime.?.host(), self.parent.limits) catch |err| {
            outcome.cause = err;
            return false;
        };
        const child = &outcome.machine.?;
        child.steps = self.parent.steps;
        child.outer_call_depth = self.parent.outer_call_depth +| ancestor_count;
        child.inherit(self.parent) catch |err| {
            outcome.cause = err;
            return false;
        };
        for (self.inputs[index]) |input| {
            const dependency = &self.outcomes[input.producer];
            std.debug.assert(dependency.published);
            child.globals[input.global] = dependency.value;
            child.initialized[input.global] = true;
        }
        outcome.value = child.executeTask(task) catch |err| {
            outcome.steps = child.steps - self.parent.steps;
            outcome.cause = err;
            return false;
        };
        outcome.steps = child.steps - self.parent.steps;
        return true;
    }

    fn publish(self: *Shared, index: usize) bool {
        const outcome = &self.outcomes[index];
        self.metadata.lockUncancelable(self.io);
        defer self.metadata.unlock(self.io);
        const available = self.remaining - self.spent;
        if (outcome.steps > available) {
            self.budget_fallback = true;
            return false;
        }
        outcome.value = self.owner.runtime.adoptTask(&outcome.runtime.?, outcome.value) catch |err| {
            outcome.cause = hostError(err);
            outcome.infrastructure = err;
            return false;
        };
        outcome.published = true;
        self.spent += outcome.steps;
        // No subsequent job borrows child scratch: dependencies consume only
        // the moved parent owner, published by this node's graph completion.
        outcome.deinit();
        return true;
    }
};

fn hostError(err: anyerror) Machine.Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.RuntimeFailed;
}
