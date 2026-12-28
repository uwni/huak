//! Dynamic bytecode profile for the frozen serial VM workloads. Never timed.
const std = @import("std");
const builtin = @import("builtin");
const l = @import("huak").language;
const typst = @import("libtypst");
const cases = @import("vm/cases.zig");
const Loop = @import("vm/Loop.zig");
const Counts = Loop.Counts;
const Probe = l.Machine.InstructionProbe;
const Program = l.bytecode.Program;
const Instruction = l.bytecode.Instruction;

const Pc = struct {
    pc: usize,
    first_step: usize,
    address: Instruction.Address,
    op: Instruction.Op,
    mode: Instruction.Mode,
    dst: u32,
    a: u32,
    b: u32,
    coalesced: bool,
    span: l.bytecode.Span,
    work: Counts = .{},
};

const Function = struct { name: []const u8, pcs: []Pc };
const Event = struct { function: u32, pc: usize, kind: Probe.Kind, before: u64 };
const Resume = struct { function: u32, pc: usize };

const Profile = struct {
    arena: std.mem.Allocator,
    program: *const Program,
    functions: []Function,
    loop: ?Loop,
    returns: std.ArrayList(Resume) = .empty,
    previous: ?Event = null,
    failure: ?anyerror = null,

    pub fn init(arena: std.mem.Allocator, program: *const Program) !Profile {
        const loop = try Loop.find(program.name, program.source_text, &program.functions[program.entry]);
        if (loop != null and program.functions.len != 1) return error.ExpectedSingleFunctionLoop;
        const functions = try arena.alloc(Function, program.functions.len);
        for (program.functions, functions) |*function, *output| {
            output.* = .{ .name = function.name, .pcs = try arena.alloc(Pc, function.code.len) };
            for (function.code, output.pcs, 0..) |ins, *row, pc| {
                if (ins.op.info().effect == .typst) return error.UnobservedBatch;
                row.* = .{
                    .pc = pc,
                    .first_step = function.firstStep(pc),
                    .address = ins.address,
                    .op = ins.op,
                    .mode = ins.mode,
                    .dst = ins.dst,
                    .a = ins.a,
                    .b = ins.b,
                    .coalesced = ins.checksLocal(),
                    .span = function.location(pc).span,
                };
            }
        }
        return .{ .arena = arena, .program = program, .functions = functions, .loop = loop };
    }

    pub fn visit(ptr: *anyopaque, function: u32, pc: usize, kind: Probe.Kind, before: u64) void {
        const self: *Profile = @ptrCast(@alignCast(ptr));
        if (self.failure != null) return;
        self.advance(.{ .function = function, .pc = pc, .kind = kind, .before = before }) catch |err| {
            self.failure = err;
        };
    }

    // The frozen scripts use direct calls only. Save the continuation even
    // for recursion, where a function index alone cannot identify the frame.
    fn advance(self: *Profile, next: Event) !void {
        if (next.function >= self.functions.len or next.pc >= self.functions[next.function].pcs.len)
            return error.InvalidAddress;
        const event = self.previous orelse {
            if (next.function != self.program.entry or next.pc != 0 or next.kind != .dispatch or next.before != 0)
                return error.UnobservedPrefix;
            self.previous = next;
            return;
        };
        const ins = self.program.functions[event.function].code[event.pc];
        const targets = ins.successors(event.pc);
        switch (ins.op) {
            .call => {
                if (next.function != ins.a or next.pc != 0) return error.InvalidCallTarget;
                try self.returns.append(self.arena, .{ .function = event.function, .pc = targets[0] orelse return error.InvalidCallTarget });
            },
            .return_value => {
                const expected = self.returns.pop() orelse return error.InvalidReturn;
                if (next.function != expected.function or next.pc != expected.pc) return error.InvalidReturn;
            },
            else => if (next.function != event.function or (next.pc != targets[0] and next.pc != targets[1]))
                return error.MissingInstruction,
        }
        if (next.kind == .follow) {
            const follower = self.program.functions[next.function].code[next.pc];
            if (event.kind != .dispatch or ins.hints.follow == .none or ins.follower(follower) != ins.hints.follow)
                return error.InvalidFollower;
        }
        try self.account(event, next.before, next.pc);
        self.previous = next;
    }

    fn account(self: *Profile, event: Event, after: u64, next_pc: ?usize) !void {
        if (after < event.before) return error.MissingCharge;
        const ins = self.program.functions[event.function].code[event.pc];
        const cost = ins.linkedCost(self.program, event.pc, next_pc) orelse return error.UnexpectedCharge;
        if (!cost.accepts(after - event.before)) return error.UnexpectedCharge;
        const work: Counts = .{
            .dispatches = @intFromBool(event.kind == .dispatch),
            .instructions = @intFromBool(event.kind != .absorbed),
            .absorbed = @intFromBool(event.kind == .absorbed),
            .vm_steps = after - event.before,
        };
        self.functions[event.function].pcs[event.pc].work.add(work);
        if (self.loop) |*loop| try loop.visit(event.pc, next_pc, work);
    }

    pub fn finish(self: *Profile, vm: *const l.Machine, n: usize) !Counts {
        if (self.failure) |err| return err;
        const last = self.previous orelse return error.IncompleteExecution;
        if (vm.failure != null or self.returns.items.len != 0 or last.function != self.program.entry or
            self.program.functions[last.function].code[last.pc].op != .halt)
            return error.IncompleteExecution;
        try self.account(last, vm.steps, null);
        var total: Counts = .{};
        for (self.functions) |function| {
            for (function.pcs) |row| total.add(row.work);
        }
        if (total.dispatches == 0 or total.vm_steps != vm.steps) return error.BadProfile;
        if (self.loop) |loop| try loop.verify(n, vm);
        return total;
    }
};

fn run(a: std.mem.Allocator, lib: *typst.Library, case: cases.Case, writer: *std.Io.Writer) !?bool {
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(a, case.source, case.name, .{ .optimize = true }, &diag);
    defer program.deinit();
    var runtime = try l.Runtime.init(a, a, lib, .{ .use_bundled_fonts = false });
    defer runtime.deinit();
    var vm = try l.Machine.init(a, &program, runtime.host(), .{});
    defer vm.deinit();
    if (vm.host.tasks != null) return error.UnobservedWorkers;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var profile = try Profile.init(arena.allocator(), &program);
    vm.instruction_probe = .{ .ptr = &profile, .vtable = &.{ .visit = Profile.visit } };
    _ = try vm.execute(&.{});
    const n = try case.verify(&vm);
    const total = try profile.finish(&vm, n);
    if (std.mem.eql(u8, case.name, "trig")) try Loop.checkTrig(profile.functions[program.entry].pcs, n);
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(case.source, &digest, .{});
    try std.json.Stringify.value(.{
        .case = case.name,
        .n = n,
        .source_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .zig = builtin.zig_version_string,
        .mode = @tagName(builtin.mode),
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .result = case.result,
        .total = total,
        .loop = profile.loop,
        .functions = profile.functions,
    }, .{}, writer);
    try writer.writeByte('\n');
    try writer.flush();
    return if (profile.loop) |loop| loop.passed() else null;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2 or (args.len == 2 and !std.mem.eql(u8, args[1], "--check"))) return error.ExpectedCheckFlag;
    var lib = try typst.Library.open(@import("host_options").library_path);
    defer lib.deinit();
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    var measured: usize = 0;
    var missed: usize = 0;
    for (cases.all) |case| {
        const passed = run(init.gpa, &lib, case, &output.interface) catch |err| {
            std.debug.print("{s}: {t}\n", .{ case.name, err });
            return err;
        };
        if (passed) |ok| {
            measured += 1;
            if (!ok) missed += 1;
        }
    }
    if (measured != Loop.target_count) return error.MissingTarget;
    if (args.len == 2 and missed != 0) return error.InstructionTargetExceeded;
}

fn probeProgram(functions: []const l.bytecode.Function) Program {
    return .{
        .arena = .init(std.testing.allocator),
        .name = "probe",
        .source_text = "",
        .functions = functions,
        .constants = &.{ .{ .int = 3 }, .{ .int = 7 } },
        .parameters = &.{},
        .global_types = &.{},
        .global_names = &.{},
        .readonly_globals = &.{},
    };
}

test "binding and completion charges" {
    try @import("vm/bindings.zig").check(Profile);
}

test "coincident targets cannot hide an invalid charge split" {
    var p = probeProgram(&.{.{
        .name = "loop",
        .parameters = &.{},
        .local_types = &.{},
        .result = .unit,
        .code = &.{
            .{ .op = .iterate_advance, .mode = .tagged, .a = 1 },
            .{ .op = .iterate_advance, .mode = .tagged, .a = 2 },
            .{ .op = .halt, .mode = .tagged },
        },
    }});
    defer p.deinit();
    var profile = try Profile.init(p.arena.allocator(), &p);
    for ([_]u64{ 0, 6, 17 }, 0..) |before, pc|
        Profile.visit(&profile, 0, pc, .dispatch, before);
    try std.testing.expectEqual(error.UnexpectedCharge, profile.failure.?);
}

test "direct reads and binding count as one PC with all four logical events" {
    const t = std.testing;
    var program = probeProgram(&.{.{
        .name = "<script>",
        .parameters = &.{},
        .local_types = &.{.int},
        .frame_len = 1,
        .result = .unit,
        .code = &.{
            .{ .op = .add, .mode = .int, .b = 1, .address = .{ .left = .constant, .right = .constant, .bind = .tagged } },
            .{ .op = .halt, .mode = .tagged },
        },
        .extra_pcs = &.{ 0, 0, 0 },
        .locations = .{ .wide = &@as([5]l.bytecode.Location, @splat(.{})) },
    }});
    defer program.deinit();
    var profile = try Profile.init(program.arena.allocator(), &program);
    var vm = try l.Machine.init(t.allocator, &program, .{}, .{});
    defer vm.deinit();
    vm.instruction_probe = .{ .ptr = &profile, .vtable = &.{ .visit = Profile.visit } };
    _ = try vm.execute(&.{});
    try t.expectEqual(Counts{ .dispatches = 2, .instructions = 2, .vm_steps = 5 }, try profile.finish(&vm, 0));
    try t.expectEqual(4, profile.functions[0].pcs[0].work.vm_steps);
    try t.expectEqual(4, profile.functions[0].pcs[1].first_step);
}

test "the profile counts a paid follower, a stale hint and an unpaid follower separately" {
    const t = std.testing;
    const Scenario = struct { store_source: u32, limit: u64, dispatches: u64 };
    for ([_]Scenario{
        .{ .store_source = 1, .limit = 5, .dispatches = 4 },
        .{ .store_source = 2, .limit = 5, .dispatches = 5 },
        .{ .store_source = 1, .limit = 3, .dispatches = 3 },
    }) |scenario| {
        const code = [_]Instruction{
            .{ .op = .constant, .mode = .tagged, .dst = 1 },
            .{ .op = .constant, .mode = .tagged, .dst = 2, .a = 1 },
            .{ .op = .add, .mode = .int, .dst = 1, .a = 1, .b = 2, .hints = .{ .follow = .bind } },
            .{ .op = .store_local, .mode = .tagged, .b = scenario.store_source },
            .{ .op = .halt, .mode = .tagged },
        };
        var program = probeProgram(&.{.{
            .name = "<script>",
            .parameters = &.{},
            .local_types = &.{.int},
            .frame_len = 3,
            .result = .unit,
            .code = &code,
        }});
        defer program.deinit();
        var profile = try Profile.init(program.arena.allocator(), &program);
        var vm = try l.Machine.init(t.allocator, &program, .{}, .{ .instructions = scenario.limit });
        defer vm.deinit();
        vm.instruction_probe = .{ .ptr = &profile, .vtable = &.{ .visit = Profile.visit } };
        if (scenario.limit < code.len) {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            // A failed prefix has no halt. The last paid event is pending,
            // and the unpaid successor must not be present at all.
            try t.expectError(error.IncompleteExecution, profile.finish(&vm, 0));
            try t.expectEqual(scenario.limit, vm.steps);
            try t.expectEqual(2, profile.previous.?.pc);
            try t.expectEqual(Counts{}, profile.functions[0].pcs[3].work);
            continue;
        }
        _ = try vm.execute(&.{});
        const total = try profile.finish(&vm, 0);
        try t.expectEqual(scenario.dispatches, total.dispatches);
        try t.expectEqual(scenario.limit, total.instructions);
        try t.expectEqual(scenario.limit, total.vm_steps);
        const store = profile.functions[0].pcs[3].work;
        try t.expectEqual(1, store.instructions);
        try t.expectEqual(@as(u64, @intFromBool(scenario.store_source == 2)), store.dispatches);
    }
}

test "a skipped PC fails with or without a selected loop even if its budget is accounted for" {
    const t = std.testing;
    for ([_]bool{ true, false }) |selected| {
        var diag: ?l.compiler.Diagnostic = null;
        const source = if (selected) "s := 0\nfor i in 1:2 do s = s + i end" else "s := 0\nresult := s + 1";
        var program = try l.compiler.compile(t.allocator, source, if (selected) "pi" else "plain", .{ .optimize = true }, &diag);
        defer program.deinit();
        var profile = try Profile.init(program.arena.allocator(), &program);
        try t.expectEqual(selected, profile.loop != null);
        Profile.visit(&profile, program.entry, 0, .dispatch, 0);
        Profile.visit(&profile, program.entry, 2, .dispatch, 2);
        try t.expectEqual(error.MissingInstruction, profile.failure.?);
    }
}

test "validate the observed call target, recursive continuation, caller and final halt" {
    const t = std.testing;
    const Fault = enum { none, wrong_callee, skip_entry, skip_resume, wrong_caller, skip_halt };
    // Alter exactly one observed event without changing execution or budget.
    const Filter = struct {
        profile: *Profile,
        fault: Fault,
        changed: bool = false,

        fn visit(ptr: *anyopaque, function: u32, pc: usize, kind: Probe.Kind, before: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const profile = self.profile;
            const program = profile.program;
            if (!self.changed) {
                if (profile.previous) |prev| {
                    const op = program.functions[prev.function].code[prev.pc].op;
                    const change = switch (self.fault) {
                        .none => false,
                        .wrong_callee, .skip_entry => op == .call,
                        .skip_resume => op == .return_value and function == prev.function,
                        .wrong_caller => op == .return_value and function != prev.function,
                        .skip_halt => program.functions[function].code[pc].op == .halt,
                    };
                    if (change) {
                        self.changed = true;
                        if (self.fault == .wrong_callee or self.fault == .wrong_caller)
                            Profile.visit(profile, prev.function, pc, kind, before);
                        return;
                    }
                }
            }
            Profile.visit(profile, function, pc, kind, before);
        }
    };
    const source =
        \\param n: int = 3
        \\fn sum(k: int) -> int
        \\    if k < 1 then return k end
        \\    return sum(k - 1) + k
        \\end
        \\result := sum(n)
    ;
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(t.allocator, source, "recursive", .{ .optimize = true }, &diag);
    defer program.deinit();
    for (std.enums.values(Fault)) |fault| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var profile = try Profile.init(arena.allocator(), &program);
        var filter: Filter = .{ .profile = &profile, .fault = fault };
        var vm = try l.Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        vm.instruction_probe = .{ .ptr = &filter, .vtable = &.{ .visit = Filter.visit } };
        _ = try vm.execute(&.{});
        try t.expectEqual(6, vm.getGlobal("result").?.int);
        try t.expectEqual(fault != .none, filter.changed);
        const result = profile.finish(&vm, 3);
        switch (fault) {
            .none => try t.expectEqual(vm.steps, (try result).vm_steps),
            .wrong_callee, .skip_entry => try t.expectError(error.InvalidCallTarget, result),
            .wrong_caller, .skip_resume => try t.expectError(error.InvalidReturn, result),
            .skip_halt => try t.expectError(error.IncompleteExecution, result),
        }
    }
}

test "a legal iteration successor cannot conceal a whole missing trip and its call" {
    const t = std.testing;
    const Filter = struct {
        profile: *Profile,
        start: Instruction.Op,
        skip: usize,
        omitted_calls: usize = 0,

        fn visit(ptr: *anyopaque, function: u32, pc: usize, kind: Probe.Kind, before: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const functions = self.profile.program.functions;
            if (self.profile.previous) |prev| {
                if (self.skip != 0 and functions[prev.function].code[prev.pc].op == self.start) {
                    switch (functions[function].code[pc].op) {
                        .call => self.omitted_calls += 1,
                        .iterate_advance => self.skip -= 1,
                        else => {},
                    }
                    return;
                }
            }
            Profile.visit(self.profile, function, pc, kind, before);
        }
    };
    const source =
        \\fn square(i: int) -> int
        \\    return i * i
        \\end
        \\s := 0
        \\for i in 1:3 do s = s + square(i) end
        \\result := s
    ;
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(t.allocator, source, "calls", .{ .optimize = false }, &diag);
    defer program.deinit();
    // Resume at another binding, or skip all remaining trips and land on
    // the legal loop exit. Both edges preserve the actual execution budget.
    for ([_]Instruction.Op{ .iterate_test, .iterate_advance }) |start| {
        for ([_]usize{ 1, if (start == .iterate_test) 3 else 2 }) |skip| {
            var arena = std.heap.ArenaAllocator.init(t.allocator);
            defer arena.deinit();
            var profile = try Profile.init(arena.allocator(), &program);
            var filter: Filter = .{ .profile = &profile, .start = start, .skip = skip };
            var vm = try l.Machine.init(t.allocator, &program, .{}, .{});
            defer vm.deinit();
            vm.instruction_probe = .{ .ptr = &filter, .vtable = &.{ .visit = Filter.visit } };
            _ = try vm.execute(&.{});
            try t.expectEqual(14, vm.getGlobal("result").?.int);
            try t.expectEqual(skip, filter.omitted_calls);
            try t.expectError(error.UnexpectedCharge, profile.finish(&vm, 3));
        }
    }
}
