//! Color approximation after binding, independent of geometry or export.
const std = @import("std");
const huak = @import("huak");
const l = huak.language;
const Function = l.ColorFunction(1);
const Color = huak.core.DisplayList.Color;
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Allocator = std.mem.Allocator;
const typst = @import("libtypst");
// One batch contains only interior evaluations. Hash all four channels
// to compare the executed floating-point operations across builds.
fn points(f: *const Function) !u64 {
    var hash = std.hash.Wyhash.init(0);
    for (0..512) |i| {
        const x = (@as(f64, @floatFromInt(i)) + 0.5) / 512;
        const values = (try f.sample(x)).values();
        hash.update(std.mem.asBytes(&values));
    }
    return hash.final();
}

fn measurePoints(io: std.Io, job: Workload, f: *const Function, counted: *const Function, ctr: *Counter) !void {
    ctr.* = .{ .backing = ctr.backing };
    const reference = try points(counted);
    if (ctr.live != 0) return error.Leak;
    const count = 16;
    var times: [7]u64 = undefined;
    for (&times) |*ns| {
        const start = std.Io.Clock.awake.now(io);
        for (0..count) |_| if (reference != try points(f)) return error.Unstable;
        ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("points_{s} samples=512 median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
        @tagName(job), times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference,
    });
}

const Workload = enum {
    rgb,
    oklab,
    sample,
    quadratic,
    composed,
    oscillating,

    const pair: [2]Color = .{ .{ .r = 1, .a = 0.25 }, .{ .b = 1 } };
    const source =
        \\ramp:=[color.rgb(1,0,0,0.25),color.hex("00f")]
        \\fn palette(t:float)->color return color.sample(ramp,t,space:"oklab") end
        \\fn curve(t:float)->color return color.rgb(t,t*t,0,1-t*t) end
        \\fn mapped(t:float)->color return color.sample(ramp,t*t,space:"oklab") end
        \\fn wave(t:float)->color
        \\    s:=math.sin(12.566370614359172*t)
        \\    return color.rgb(s*s,0,0)
        \\end
        \\sample:=palette
        \\quadratic:=curve
        \\composed:=mapped
        \\oscillating:=wave
    ;

    fn prepare(self: Workload, arena: Allocator, a: Allocator, lib: *typst.Library, program: *const l.bytecode.Program) !Function {
        const domain: huak.core.expr.partition.Interval = .{ .low = 0, .high = 1 };
        if (self == .rgb or self == .oklab)
            return .fromScale(.{ .colors = &pair }, if (self == .rgb) .rgb else .oklab, domain);
        var runtime = try l.Runtime.init(a, a, lib, .{});
        defer runtime.deinit();
        var vm = try l.Machine.init(a, program, runtime.host(), .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        var ip: usize = 0;
        return .bind(arena, &runtime, &vm, vm.getGlobal(@tagName(self)).?.function, domain, &ip);
    }
};

fn execute(f: *const Function, allocator: Allocator, options: Function.Options) !struct { stops: usize, worst: f64, hash: u64 } {
    var result = try f.linearize(allocator, options);
    defer result.deinit(allocator);
    if (result.estimated != options.allow_estimates or result.max_error > options.tolerance) return error.BadApproximation;
    return .{ .stops = result.scale.colors.len, .worst = result.max_error, .hash = result.scale.hash(0) };
}

// Independent of timing. Include saturated faces of the sRGB cube, where
// interpolating in Lab can leave and re-enter the displayable gamut.
fn audit(allocator: Allocator) !void {
    var rng = std.Random.DefaultPrng.init(1977);
    const random = rng.random();
    var peak: f64 = 0;
    var stops: usize = 0;
    for (0..1024) |i| {
        var pair: [2]Color = undefined;
        for (&pair) |*c| {
            c.* = .{ .r = random.float(f64), .g = random.float(f64), .b = random.float(f64), .a = random.float(f64) };
            if (i % 4 == 0) c.r = 0;
            if (i % 4 == 1) c.b = 1;
        }
        const f = try Function.fromScale(.{ .colors = &pair }, .oklab, .{ .low = 0, .high = 1 });
        var result = try f.linearize(allocator, .{});
        defer result.deinit(allocator);
        stops += result.scale.colors.len;
        if (result.estimated or result.max_error > Color.tolerance) return error.BadApproximation;
        for (0..2049) |j| {
            const x = @as(f64, @floatFromInt(j)) / 2048;
            const actual = result.scale.sample(.{ .value = x }, .rgb);
            const difference = actual.maxDiff(try f.sample(x));
            if (difference > result.max_error) return error.MissedBound;
            peak = @max(peak, difference);
        }
    }
    std.debug.print("audit palettes=1024 samples_per_palette=2049 stops={d} observed_max={e:.9}\n", .{ stops, peak });
}

pub fn main(init: std.process.Init) !void {
    var lib = try typst.Library.open(@import("host_options").library_path);
    defer lib.deinit();
    var diagnostic: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(init.gpa, Workload.source, "colors.huak", .{ .optimize = true }, &diagnostic);
    defer program.deinit();
    var palette_hash: ?u64 = null;
    for (std.enums.values(Workload)) |job| {
        var pool = std.heap.ArenaAllocator.init(init.gpa);
        defer pool.deinit();
        const options: Function.Options = .{ .allow_estimates = job == .oscillating };
        var ctr: Counter = .{ .backing = init.gpa };
        const counted = try job.prepare(pool.allocator(), ctr.allocator(), &lib, &program);
        if (ctr.live != 0) return error.Leak;
        ctr = .{ .backing = init.gpa };
        const reference = try execute(&counted, ctr.allocator(), options);
        if (ctr.live != 0) return error.Leak;
        if (job == .oklab) palette_hash = reference.hash;
        if (job == .sample and reference.hash != palette_hash.?) return error.PaletteMismatch;
        const f = try job.prepare(pool.allocator(), init.gpa, &lib, &program);
        const count: usize = if (job == .rgb) 65536 else 32;
        var times: [7]u64 = undefined;
        for (&times) |*ns| {
            const start = std.Io.Clock.awake.now(init.io);
            for (0..count) |_| {
                if (!std.meta.eql(reference, try execute(&f, init.gpa, options))) return error.Unstable;
            }
            ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        std.debug.print("{s} stops={d} error={e:.5} estimated={} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
            @tagName(job), reference.stops, reference.worst, options.allow_estimates, times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference.hash,
        });
        if (job != .rgb and job != .oklab) try measurePoints(init.io, job, &f, &counted, &ctr);
    }
    try audit(init.gpa);
}
