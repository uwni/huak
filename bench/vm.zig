//! Run optimized Huak programs in one process. Allocation probes and result
//! checks stay outside the compiler and machine execution timers.
const std = @import("std");
const builtin = @import("builtin");
const l = @import("huak").language;
const typst = @import("libtypst");
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const cases = @import("vm/cases.zig");
const Allocator = std.mem.Allocator;
const Program = l.bytecode.Program;
const clock = std.Io.Clock.awake;

const Layout = struct {
    size: usize,
    alignment: usize,

    fn of(comptime T: type) Layout {
        return .{ .size = @sizeOf(T), .alignment = @alignOf(T) };
    }
};

/// Static declarations, including compiler temporaries. A function counts
/// once regardless of its call frequency or recursion depth.
const Slots = struct {
    total: usize = 0,
    int: usize = 0,
    number: usize = 0,
    boolean: usize = 0,
    any: usize = 0,

    fn add(self: *Slots, types: []const l.bytecode.Type) void {
        self.total += types.len;
        for (types) |kind| switch (kind.builtinKind() orelse continue) {
            .int => self.int += 1,
            .number => self.number += 1,
            .boolean => self.boolean += 1,
            .any => self.any += 1,
            else => {},
        };
    }
};

const Samples = [7]u64;
const compiles_per_sample = 16;

const Memory = struct {
    allocations: usize,
    allocated_bytes: usize,
    peak_live_bytes: usize,

    fn measured(counter: Counter) !Memory {
        if (counter.live != 0) return error.Leak;
        return .{ .allocations = counter.count, .allocated_bytes = counter.allocated, .peak_live_bytes = counter.peak };
    }
};

const Code = struct {
    static_instructions: usize = 0,
    bytecode_bytes: usize = 0,
    source_map_bytes: usize = 0,
    frame_slots: usize = 0,
    max_frame_slots: usize = 0,
    local_loads: usize = 0,
    coalesced_loads: usize = 0,
    globals: Slots = .{},
    locals: Slots = .{},

    fn of(program: *const Program) Code {
        var code: Code = .{};
        code.globals.add(program.global_types);
        for (program.functions) |function| {
            code.locals.add(function.local_types);
            code.frame_slots += function.frame_len;
            code.max_frame_slots = @max(code.max_frame_slots, function.frame_len);
            for (function.code) |ins| {
                if (ins.op != .load_local or ins.mode == .dead) continue;
                code.local_loads += 1;
                code.coalesced_loads += @intFromBool(ins.checksLocal());
            }
            code.static_instructions += function.code.len;
            code.bytecode_bytes += std.mem.sliceAsBytes(function.code).len;
            code.bytecode_bytes += std.mem.sliceAsBytes(function.unit_plans).len;
            code.source_map_bytes += function.first_steps.len;
            code.source_map_bytes += switch (function.locations) {
                inline else => |entries| std.mem.sliceAsBytes(entries).len,
            };
        }
        return code;
    }
};

fn compile(a: Allocator, case: cases.Case) !Program {
    var diagnostic: ?l.compiler.Diagnostic = null;
    return l.compiler.compile(a, case.source, case.name, .{ .optimize = true }, &diagnostic) catch |err| {
        if (diagnostic) |d| std.debug.print("{s} {s}\n", .{ case.name, d.text() });
        return err;
    };
}

const Run = struct { n: usize, vm_steps: u64, elapsed_ns: u64 };

fn execute(a: Allocator, io: std.Io, lib: *typst.Library, program: *const Program, case: cases.Case) !Run {
    var runtime = try l.Runtime.init(a, a, lib, .{ .use_bundled_fonts = false });
    defer runtime.deinit();
    var vm = try l.Machine.init(a, program, runtime.host(), .{});
    defer vm.deinit();
    const start = clock.now(io);
    _ = vm.execute(&.{}) catch |err| {
        if (vm.failure) |d| std.debug.print("{s} {s} {s}\n", .{ case.name, d.text(), d.native_message });
        return err;
    };
    const elapsed = start.durationTo(clock.now(io));
    return .{ .n = try case.verify(&vm), .vm_steps = vm.steps, .elapsed_ns = @intCast(elapsed.toNanoseconds()) };
}

fn median(samples: Samples) u64 {
    var sorted = samples;
    std.mem.sort(u64, &sorted, {}, std.sort.asc(u64));
    return sorted[sorted.len / 2];
}

fn run(init: std.process.Init, lib: *typst.Library, case: cases.Case, writer: *std.Io.Writer) !void {
    var compiler: Counter = .{ .backing = init.gpa };
    var execution: Counter = .{ .backing = init.gpa };
    const probe = blk: {
        var program = try compile(compiler.allocator(), case);
        defer program.deinit();
        break :blk .{
            .code = Code.of(&program),
            .program_live_bytes = compiler.live,
            .run = try execute(execution.allocator(), init.io, lib, &program, case),
        };
    };
    const compile_memory = try Memory.measured(compiler);
    const execute_memory = try Memory.measured(execution);

    var compile_ns: Samples = undefined;
    var execute_ns: Samples = undefined;
    for (&compile_ns, &execute_ns) |*compilation, *execution_time| {
        var total: u64 = 0;
        for (0..compiles_per_sample) |i| {
            const start = clock.now(init.io);
            var program = try compile(init.gpa, case);
            defer program.deinit();
            total += @intCast(start.durationTo(clock.now(init.io)).toNanoseconds());
            if (!std.meta.eql(Code.of(&program), probe.code)) return error.UnstableCodeSize;
            if (i == compiles_per_sample - 1) {
                const actual = try execute(init.gpa, init.io, lib, &program, case);
                if (actual.n != probe.run.n or actual.vm_steps != probe.run.vm_steps) return error.UnstableExecution;
                execution_time.* = actual.elapsed_ns;
            }
        }
        compilation.* = total / compiles_per_sample;
    }

    const rss = metrics.peakRssBytes();
    if (rss == 0) return error.MissingPeakRss;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(case.source, &digest, .{});
    try std.json.Stringify.value(.{
        .case = case.name,
        .n = probe.run.n,
        .source_sha256 = &std.fmt.bytesToHex(digest, .lower),
        .zig = builtin.zig_version_string,
        .mode = @tagName(builtin.mode),
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .result = case.result,
        .layout = .{
            .value = Layout.of(l.bytecode.Value),
            .instruction = Layout.of(l.bytecode.Instruction),
            .slot_type = Layout.of(l.bytecode.Type),
            .local_location = Layout.of(l.bytecode.SourceMap.Local),
            .compact_location = Layout.of(l.bytecode.SourceMap.Entry),
            .wide_location = Layout.of(l.bytecode.Location),
        },
        .code = probe.code,
        .vm_steps = probe.run.vm_steps,
        .compiles_per_sample = compiles_per_sample,
        .compile_median_ns = median(compile_ns),
        .execute_median_ns = median(execute_ns),
        .compile_ns = compile_ns,
        .execute_ns = execute_ns,
        .compile_memory = compile_memory,
        .program_live_bytes = probe.program_live_bytes,
        .execute_memory = execute_memory,
        .process_peak_rss_bytes = rss,
    }, .{}, writer);
    try writer.writeByte('\n');
    try writer.flush();
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 2) return error.ExpectedSingleCase;
    var lib = try typst.Library.open(@import("host_options").library_path);
    defer lib.deinit();
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    for (cases.all) |case| {
        if (args.len == 2 and !std.mem.eql(u8, case.name, args[1])) continue;
        try run(init, &lib, case, &output.interface);
        if (args.len == 2) return;
    }
    if (args.len == 2) return error.UnknownCase;
}
