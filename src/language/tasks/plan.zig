//! Build isolated picture tasks from checked, linked and optimized bytecode.
//! A region contains adjacent RHS/store pairs in a single basic block. Reads
//! refer to earlier task producers or to the state at region entry, preserving
//! forward reads and initialization failures instead of inventing future values.
const std = @import("std");
const bc = @import("../bytecode.zig");
const effects = @import("effects.zig");
const Allocator = std.mem.Allocator;

/// The compiler's temporary arena owns summaries and candidate regions.
/// Nested effect analyses need a backing allocator that frees their arenas
/// after each pass. Only finish() allocates in the resulting Program.
pub const Builder = struct {
    arena: Allocator,
    backing: Allocator,
    program: *const bc.Program,
    summaries: []const effects.Summary,
    regions: std.ArrayList(bc.TaskRegion) = .empty,
    budget: effects.Budget = .{},

    pub fn init(arena: Allocator, backing: Allocator, program: *const bc.Program) Allocator.Error!?Builder {
        if (!hasCandidate(program)) return null;
        const summaries = (try effects.analyze(arena, backing, program)) orelse return null;
        if (try effects.observesIdentity(arena, backing, program, summaries)) return null;
        return .{ .arena = arena, .backing = backing, .program = program, .summaries = summaries };
    }

    /// Process functions in index order. Heights describe pending expression
    /// values even when a register was coalesced with a local binding.
    pub fn add(self: *Builder, index: usize, layout: bc.registers.Layout) Allocator.Error!void {
        if (self.budget.exhausted) return;
        const program = self.program;
        const function = program.functions[index];
        if (!program.isEntry(index) or function.parameters.len != 0) return;
        const scratch = self.arena;
        const boundary = layout.starts();
        const depths = layout.heights();
        var tasks: std.ArrayList(bc.Task) = .empty;
        var region_steps: u32 = 0;
        var ip: usize = 0;
        while (ip < function.code.len) {
            if (boundary[ip]) try flush(self, &tasks, &region_steps);
            if (depths[ip] != 0) {
                try flush(self, &tasks, &region_steps);
                ip += 1;
                continue;
            }
            const start = ip;
            var end = ip;
            var minimum_steps: u32 = 1; // include the terminal store
            while (end < function.code.len) : (end += 1) {
                if (end != start and boundary[end]) break;
                const op = function.code[end].op;
                if (effects.expressionBarrier(op)) break;
                minimum_steps += function.code[end].baseCost();
            }
            if (end < function.code.len and !boundary[end] and function.code[end].op == .store_global and depths[end] == 1) {
                const global = function.code[end].a;
                if (global < program.global_types.len and global < program.readonly_globals.len and
                    (program.global_types[global].is(.picture) or program.global_types[global].is(.object)) and !program.readonly_globals[global])
                {
                    // Include read-set initialization and duplicate-writer
                    // checks, not only opcode visits, in the planning budget.
                    const cost = end - start + program.global_types.len + tasks.items.len;
                    if (!self.budget.consume(cost)) return;
                    const result = try effects.expression(scratch, self.backing, program, self.summaries, function.code[start..end], &self.budget);
                    if (self.budget.exhausted) return;
                    if (result) |summary| {
                        if (!self.budget.consume(summary.reads.len)) return;
                        // This compact contract has no prior-version read slot.
                        // Keep self-rebinding serial rather than creating a cycle.
                        if (std.mem.findScalar(u32, summary.reads, global) == null) {
                            if ((tasks.items.len != 0 and tasks.items[tasks.items.len - 1].end + 1 != start) or containsWrite(tasks.items, global))
                                try flush(self, &tasks, &region_steps);
                            try tasks.append(scratch, .{ .function = @intCast(index), .start = @intCast(start), .end = @intCast(end), .global = global, .reads = summary.reads, .uses_typst = summary.uses_typst });
                            region_steps += minimum_steps;
                            ip = end + 1;
                            continue;
                        }
                    }
                }
            }
            try flush(self, &tasks, &region_steps);
            ip = if (end > start) end else start + 1;
        }
        try flush(self, &tasks, &region_steps);
    }

    pub fn finish(self: *const Builder, allocator: Allocator) ![]const bc.TaskRegion {
        // Publish a complete plan only. Exactly spending the proof budget
        // succeeds even if the final expression has no global dependencies.
        if (self.budget.exhausted) return &.{};
        return duplicate(allocator, self.program, self.regions.items);
    }
};

fn hasCandidate(program: *const bc.Program) bool {
    if (program.entry < program.functions.len and entryCallsBuilder(program, program.entry)) return true;
    for (program.modules) |module| if (module.entry < program.functions.len and entryCallsBuilder(program, module.entry)) return true;
    return false;
}

fn entryCallsBuilder(program: *const bc.Program, index: u32) bool {
    var count: usize = 0;
    for (program.functions[index].code) |instruction| {
        if (instruction.op == .call and instruction.a < program.functions.len and (program.functions[instruction.a].result.is(.picture) or program.functions[instruction.a].result.is(.object))) {
            count += 1;
            if (count == 2) return true;
        }
    }
    return false;
}

fn containsWrite(tasks: []const bc.Task, global: u32) bool {
    for (tasks) |task| if (task.global == global) return true;
    return false;
}

fn flush(builder: *Builder, tasks: *std.ArrayList(bc.Task), steps: *u32) !void {
    if (tasks.items.len >= 2) {
        const first = tasks.items[0];
        const last = tasks.items[tasks.items.len - 1];
        try builder.regions.append(builder.arena, .{ .function = first.function, .start = first.start, .end = last.end + 1, .tasks = try builder.arena.dupe(bc.Task, tasks.items), .minimum_steps = steps.* });
    }
    tasks.clearRetainingCapacity();
    steps.* = 0;
}

fn boundaryPC(function: *const bc.Function, logical: u32) !u32 {
    const step = function.addressOf(logical) orelse return error.InvalidBytecode;
    if (step.offset != 0) return error.InvalidBytecode;
    return @intCast(step.ip);
}

fn duplicate(allocator: Allocator, program: *const bc.Program, regions: []const bc.TaskRegion) ![]const bc.TaskRegion {
    const output = try allocator.alloc(bc.TaskRegion, regions.len);
    errdefer allocator.free(output);
    var completed: usize = 0;
    errdefer for (output[0..completed]) |region| {
        for (region.tasks) |task| allocator.free(task.reads);
        allocator.free(region.tasks);
    };
    for (regions, output) |region, *out| {
        const function = &program.functions[region.function];
        const tasks = try allocator.alloc(bc.Task, region.tasks.len);
        errdefer allocator.free(tasks);
        var task_count: usize = 0;
        errdefer for (tasks[0..task_count]) |task| allocator.free(task.reads);
        for (region.tasks, tasks) |task, *destination| {
            destination.* = task;
            destination.start = try boundaryPC(function, task.start);
            destination.end = try boundaryPC(function, task.end);
            destination.reads = try allocator.dupe(u32, task.reads);
            task_count += 1;
        }
        out.* = region;
        out.start = tasks[0].start;
        out.end = tasks[tasks.len - 1].end + 1;
        out.tasks = tasks;
        completed += 1;
    }
    return output;
}

const ProofTest = struct {
    const builtin = @import("../builtin.zig");
    const root = [_]bc.Instruction{
        .{ .op = .constant, .a = 0 },     .{ .op = .constant, .a = 1 },               .{ .op = .bind_arguments, .a = 0, .b = 2 },
        .{ .op = .call, .a = 1, .b = 2 }, .{ .op = .store_global, .a = 1 },           .{ .op = .constant, .a = 1 },
        .{ .op = .constant, .a = 0 },     .{ .op = .bind_arguments, .a = 0, .b = 2 }, .{ .op = .call, .a = 1, .b = 2 },
        .{ .op = .store_global, .a = 2 }, .{ .op = .halt },
    };
    const builder = [_]bc.Instruction{
        .{ .op = .load_local, .a = 0 },                                         .{ .op = .load_local, .a = 1 },
        .{ .op = .call_builtin, .a = @backingInt(builtin.Id.picture), .b = 2 }, .{ .op = .store_local, .a = 2 },
        .{ .op = .load_global, .a = 0 },                                        .{ .op = .load_local, .a = 2 },
        .{ .op = .constant, .a = 2 },                                           .{ .op = .bind_arguments, .a = 1, .b = 3 },
        .{ .op = .call_builtin, .a = @backingInt(builtin.Id.draw), .b = 3 },    .{ .op = .pop },
        .{ .op = .load_local, .a = 2 },                                         .{ .op = .return_value },
    };
    const bindings = [_]bc.ArgumentBinding{
        .{ .slots = &.{ 1, 0 }, .parameter_count = 2 },
        .{ .slots = &.{ 1, 0, 2 }, .parameter_count = 3 },
    };
    fn program(allocator: Allocator) bc.Program {
        return .{
            .arena = .init(allocator),
            .source_text = "",
            .name = "proof",
            .functions = &.{
                .{ .name = "script", .code = &root, .parameters = &.{}, .result = .unit, .local_types = &.{} },
                .{ .name = "figure", .code = &builder, .parameters = &.{ .int, .int }, .result = .picture, .local_types = &.{ .int, .int, .picture } },
            },
            .constants = &.{ .{ .int = 20 }, .{ .int = 30 }, .omitted, .{ .string = "count" } },
            .records = &.{.{ .name = "Empty", .fields = &.{} }},
            .argument_bindings = &bindings,
            .parameters = &.{},
            .global_names = &.{ "curve", "first", "second" },
            .global_types = &.{ .path, .picture, .picture },
            .readonly_globals = &.{ false, false, false },
        };
    }
    fn freeRegions(allocator: Allocator, regions: []const bc.TaskRegion) void {
        for (regions) |region| {
            for (region.tasks) |task| allocator.free(task.reads);
            allocator.free(region.tasks);
        }
        allocator.free(regions);
    }
};

fn build(allocator: Allocator, backing: Allocator, input: *const bc.Program) ![]const bc.TaskRegion {
    var temporary: std.heap.ArenaAllocator = .init(backing);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    var planner = (try Builder.init(scratch, backing, input)) orelse return &.{};
    for (input.functions, 0..) |*function, index| {
        const layout = try bc.registers.Layout.init(function, backing);
        defer layout.deinit(backing);
        try planner.add(index, layout);
    }
    return planner.finish(allocator);
}

fn namedAllocationExercise(allocator: Allocator) !void {
    var program = ProofTest.program(allocator);
    defer program.deinit();
    const regions = try build(allocator, allocator, &program);
    defer ProofTest.freeRegions(allocator, regions);
    try std.testing.expectEqual(@as(usize, 1), regions.len);
    try std.testing.expectEqual(@as(usize, 2), regions[0].tasks.len);
    for (regions[0].tasks) |task| try std.testing.expectEqualSlices(u32, &.{0}, task.reads);
}

test "named argument permutations preserve picture proofs and every allocation failure cleans up" {
    try namedAllocationExercise(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, namedAllocationExercise, .{});
}

test "the last proof unit can pay for an expression or its final dependency" {
    const without_global = ProofTest.builder[0..4].* ++ ProofTest.builder[10..].*;
    try checkPlanBudget(&without_global);
    try checkPlanBudget(&ProofTest.builder);
}

test "proof exhaustion discards even regions already flushed by an earlier barrier" {
    const gpa = std.testing.allocator;
    var program = ProofTest.program(gpa);
    defer program.deinit();
    const arena = program.arena.allocator();
    const functions = try arena.dupe(bc.Function, program.functions);
    program.functions = functions;
    const barrier = [_]bc.Instruction{ .{ .op = .constant }, .{ .op = .pop } };
    const root = ProofTest.root[0 .. ProofTest.root.len - 1].* ++ barrier ++ ProofTest.root;
    functions[0].code = &root;
    const initial = (try Builder.init(arena, gpa, &program)).?;
    const layout = try bc.registers.Layout.init(&functions[0], gpa);
    defer layout.deinit(gpa);
    var measured = initial;
    try measured.add(0, layout);
    try std.testing.expectEqual(2, (try measured.finish(arena)).len);
    var short = initial;
    short.budget.remaining = initial.budget.remaining - measured.budget.remaining - 1;
    try short.add(0, layout);
    try std.testing.expect(short.budget.exhausted);
    try std.testing.expectEqual(1, short.regions.items.len);
    var denied = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectEqual(0, (try short.finish(denied.allocator())).len);
}

fn checkPlanBudget(body: []const bc.Instruction) !void {
    const gpa = std.testing.allocator;
    var program = ProofTest.program(gpa);
    defer program.deinit();
    const arena = program.arena.allocator();
    const functions = try arena.dupe(bc.Function, program.functions);
    program.functions = functions;
    functions[1].code = body;
    const initial = (try Builder.init(arena, gpa, &program)).?;
    const layout = try bc.registers.Layout.init(&functions[0], gpa);
    defer layout.deinit(gpa);
    var measured = initial;
    try measured.add(0, layout);
    const cost = initial.budget.remaining - measured.budget.remaining;
    var exact = initial;
    exact.budget.remaining = cost;
    try exact.add(0, layout);
    try std.testing.expectEqual(0, exact.budget.remaining);
    try std.testing.expectEqual(1, (try exact.finish(arena)).len);
    var short = initial;
    short.budget.remaining = cost - 1;
    try short.add(0, layout);
    try std.testing.expect(short.budget.exhausted);
    try std.testing.expectEqual(0, (try short.finish(arena)).len);
}

test "planning leaves only the regions in the result allocator" {
    var program = ProofTest.program(std.testing.allocator);
    defer program.deinit();
    // The result allocator stands for Program memory, which lasts as long as
    // the Program. Working state must come from the scratch allocator.
    var kept = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const regions = try build(kept.allocator(), std.testing.allocator, &program);
    defer ProofTest.freeRegions(kept.allocator(), regions);
    var expected: usize = regions.len * @sizeOf(bc.TaskRegion);
    for (regions) |region| {
        expected += region.tasks.len * @sizeOf(bc.Task);
        for (region.tasks) |task| expected += task.reads.len * @sizeOf(u32);
    }
    try std.testing.expectEqual(@as(usize, 2), regions[0].tasks.len);
    try std.testing.expectEqual(expected, kept.allocated_bytes);
    try std.testing.expectEqual(@as(usize, 0), kept.freed_bytes);
}

test "aggregate statements stay serial while following picture construction remains parallel" {
    for ([_]bc.Op{ .make_dict, .make_record }) |operation| {
        var program = ProofTest.program(std.testing.allocator);
        defer program.deinit();
        const a = program.arena.allocator();
        const root = try a.alloc(bc.Instruction, ProofTest.root.len + 2);
        root[0] = .{ .op = operation };
        root[1] = .{ .op = .pop };
        @memcpy(root[2..], &ProofTest.root);
        const functions = try a.dupe(bc.Function, program.functions);
        functions[0].code = root;
        program.functions = functions;
        const regions = try build(std.testing.allocator, std.testing.allocator, &program);
        defer ProofTest.freeRegions(std.testing.allocator, regions);
        try std.testing.expectEqual(@as(usize, 1), regions.len);
        try std.testing.expectEqual(@as(u32, 2), regions[0].start);
        try std.testing.expectEqual(@as(usize, 2), regions[0].tasks.len);
        const builder = try a.alloc(bc.Instruction, ProofTest.builder.len + 2);
        builder[0] = root[0];
        builder[1] = root[1];
        @memcpy(builder[2..], &ProofTest.builder);
        functions[1].code = builder;
        const serial = try build(std.testing.allocator, std.testing.allocator, &program);
        defer ProofTest.freeRegions(std.testing.allocator, serial);
        try std.testing.expectEqual(@as(usize, 0), serial.len);
    }
}

test "malformed permutations and exhausted proof budgets fall back to ordered execution" {
    for ([_]bc.ArgumentBinding{
        .{ .slots = &.{ 0, 0 }, .parameter_count = 2 },
        .{ .slots = &.{ 0, 2 }, .parameter_count = 2 },
        .{ .slots = &.{0}, .parameter_count = 2 },
        .{ .slots = &.{ 0, 1 }, .parameter_count = 3 },
    }) |invalid| {
        var program = ProofTest.program(std.testing.allocator);
        defer program.deinit();
        program.argument_bindings = &.{ invalid, ProofTest.bindings[1] };
        const regions = try build(std.testing.allocator, std.testing.allocator, &program);
        defer ProofTest.freeRegions(std.testing.allocator, regions);
        try std.testing.expectEqual(@as(usize, 0), regions.len);
    }
    var program = ProofTest.program(std.testing.allocator);
    defer program.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const summaries = (try effects.analyze(arena.allocator(), std.testing.allocator, &program)).?;
    var budget: effects.Budget = .{ .remaining = 1 };
    try std.testing.expect((try effects.expression(arena.allocator(), std.testing.allocator, &program, summaries, ProofTest.root[0..4], &budget)) == null);
    try std.testing.expect(budget.exhausted);
}
