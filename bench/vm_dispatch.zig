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

const Profile = struct {
    program: *const Program,
    functions: []Function,
    loop: ?Loop,
    previous: ?Event = null,
    failure: ?anyerror = null,

    fn init(arena: std.mem.Allocator, program: *const Program) !Profile {
        const loop = try Loop.find(program.name, program.source_text, &program.functions[program.entry]);
        if (loop != null and program.functions.len != 1) return error.ExpectedSingleFunctionLoop;
        const functions = try arena.alloc(Function, program.functions.len);
        for (program.functions, functions) |*function, *output| {
            output.* = .{ .name = function.name, .pcs = try arena.alloc(Pc, function.code.len) };
            for (function.code, output.pcs, 0..) |ins, *row, pc| {
                // The batch path consumes PCs outside dispatch and follow.
                if (ins.op.info().effect == .typst) return error.UnobservedBatch;
                row.* = .{
                    .pc = pc,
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
        return .{ .program = program, .functions = functions, .loop = loop };
    }

    fn visit(ptr: *anyopaque, function: u32, pc: usize, kind: Probe.Kind, before: u64) void {
        const self: *Profile = @ptrCast(@alignCast(ptr));
        if (self.failure != null) return;
        if (self.previous == null and (function != self.program.entry or pc != 0 or kind != .dispatch)) {
            self.failure = error.UnobservedPrefix;
            return;
        }
        self.account(before, pc) catch |err| {
            self.failure = err;
        };
        self.previous = .{ .function = function, .pc = pc, .kind = kind, .before = before };
    }

    // One pending event is enough to measure the cost of a PC, including
    // the terminating advance and the portion beyond the fetch charge.
    fn account(self: *Profile, after: u64, next_pc: ?usize) !void {
        const event = self.previous orelse {
            if (after != 0) return error.UnobservedPrefix;
            return;
        };
        if (after <= event.before) return error.MissingCharge;
        const work: Counts = .{
            .dispatches = @intFromBool(event.kind == .dispatch),
            .instructions = 1,
            .vm_steps = after - event.before,
        };
        self.functions[event.function].pcs[event.pc].work.add(work);
        if (self.loop) |*loop| {
            // These five entry functions have no calls. Every executed PC,
            // including a follower, must be a successor in the published code.
            const ins = self.program.functions[event.function].code[event.pc];
            const targets = ins.successors(event.pc);
            if (next_pc != targets[0] and (next_pc == null or next_pc != targets[1])) return error.MissingInstruction;
            try loop.visit(event.pc, next_pc, work);
        }
    }

    fn finish(self: *Profile, vm: *const l.Machine, n: usize) !Counts {
        if (self.failure) |err| return err;
        try self.account(vm.steps, null);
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
            .{ .op = .add, .mode = .int, .dst = 1, .a = 1, .b = 2, .follow = .bind },
            .{ .op = .store_local, .mode = .tagged, .b = scenario.store_source },
            .{ .op = .halt, .mode = .tagged },
        };
        var program: Program = .{
            .arena = .init(t.allocator),
            .name = "probe",
            .source_text = "",
            .functions = &.{.{
                .name = "<script>",
                .parameters = &.{},
                .local_types = &.{.int},
                .frame_len = 3,
                .result = .unit,
                .code = &code,
            }},
            .constants = &.{ .{ .int = 3 }, .{ .int = 7 } },
            .parameters = &.{},
            .global_types = &.{},
            .global_names = &.{},
            .readonly_globals = &.{},
        };
        defer program.deinit();
        var profile = try Profile.init(program.arena.allocator(), &program);
        var vm = try l.Machine.init(t.allocator, &program, .{}, .{ .instructions = scenario.limit });
        defer vm.deinit();
        vm.instruction_probe = .{ .ptr = &profile, .vtable = &.{ .visit = Profile.visit } };
        if (scenario.limit < code.len) {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
        } else _ = try vm.execute(&.{});
        const total = try profile.finish(&vm, 0);
        try t.expectEqual(scenario.dispatches, total.dispatches);
        try t.expectEqual(scenario.limit, total.instructions);
        try t.expectEqual(scenario.limit, total.vm_steps);
        const store = profile.functions[0].pcs[3].work;
        try t.expectEqual(@as(u64, @intFromBool(scenario.limit > 3)), store.instructions);
        try t.expectEqual(@as(u64, @intFromBool(scenario.store_source == 2)), store.dispatches);
    }
}

test "a skipped PC fails the profile even if the next event accounts for its budget" {
    const t = std.testing;
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(t.allocator, "s := 0\nfor i in 1:2 do s = s + i end", "pi", .{ .optimize = true }, &diag);
    defer program.deinit();
    var profile = try Profile.init(program.arena.allocator(), &program);
    try t.expect(profile.loop != null);
    Profile.visit(&profile, program.entry, 0, .dispatch, 0);
    Profile.visit(&profile, program.entry, 2, .dispatch, 2);
    try t.expectEqual(error.MissingInstruction, profile.failure.?);
}
