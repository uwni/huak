//! Measure binding through freezing, including scratch disposal and release
//! of the frozen result. Compile and execute the module only during setup.
const std = @import("std");
const l = @import("huak").language;
const typst = @import("libtypst");
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Allocator = std.mem.Allocator;

const source =
    \\fn direct(x:float)->color return color.rgb(x,0,1-x) end
    \\fn curve(a:float,x:float;alpha:float=0.5)->color
    \\    y:=a*x
    \\    return color.rgb(y,y*y,1-y,alpha)
    \\end
    \\fn branches(x:float)->color
    \\    y:=x*x
    \\    if x<0.25 then return color.rgb(y,0,0) end
    \\    if x==0.5 then return color.rgb(0,1,0) end
    \\    return color.rgb(0,0,y)
    \\end
    \\fn levels(x:float)->color
    \\    y:=math.floor(64*x)/64
    \\    return color.rgb(y,1-y,x)
    \\end
    \\c:=[color.hex("000"),color.hex("f00"),color.hex("00f"),color.hex("fff")]
    \\s:=color.sample.with(gradient.source(c, levels:[0,0.25,0.25,1]))
    \\fn fold(x:float)->color return s((2*x-1)^2) end
    \\fn observe(x:float)->color
    \\    discarded:=color.rgb(1-x,x,1-x)
    \\    return color.rgb(0,0,0)
    \\end
    \\fn rounded(x:float)->color
    \\    discarded:=color.rgb(((4.0+x)-4.0-x)*4.0+x,0,0)
    \\    return color.rgb(0,0,0)
    \\end
    \\simple:=direct
    \\partial:=curve.with(1.0)
    \\forks:=branches
    \\many:=levels
    \\palette:=fold
    \\bounded:=observe
    \\guarded:=rounded
;

const Result = struct { pieces: usize, scalars: usize, colors: usize, hash: u64 };

fn bind(a: Allocator, rt: *l.Runtime, vm: *l.Machine, f: l.types.Function) !Result {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var ip: usize = 0;
    const function = try l.ColorFunction(1).bind(arena.allocator(), rt, vm, f, .{ .low = 0, .high = 1 }, &ip);
    const formula = function.source.formula.program;
    var h = std.hash.Wyhash.init(0);
    for (formula.plan.branches) |*branch| {
        const p = &branch.piece;
        h.update(std.mem.asBytes(&[3]f64{ p.domain.low, p.domain.high, p.uncertainty }));
        h.update(std.mem.asBytes(&p.first.values()));
        h.update(std.mem.asBytes(&p.last.values()));
        h.update(&.{ @intFromBool(p.domain.left_closed), @intFromBool(p.domain.right_closed), @backingInt(p.kind), @intFromBool(branch.checks != null) });
    }
    return .{ .pieces = formula.plan.branches.len, .scalars = formula.graph.bindings.program.nodes.len, .colors = formula.graph.nodes.len, .hash = h.final() };
}

const Measurements = [7]struct { result: Result, calls: usize, bytes: usize, peak: usize };

fn run(init: std.process.Init, lib: *typst.Library, program: *const l.bytecode.Program, counter: ?*Counter, entries: *Measurements) !void {
    const a = if (counter) |c| c.allocator() else init.gpa;
    var rt = try l.Runtime.init(a, a, lib, .{});
    defer rt.deinit();
    var vm = try l.Machine.init(a, program, rt.host(), .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    inline for (.{ "simple", "partial", "forks", "many", "palette", "bounded", "guarded" }, .{ 1024, 512, 256, 32, 128, 512, 512 }, .{ 1, 1, 4, 65, 3, 1, 1 }, entries) |name, count, pieces, *measured| {
        const f = vm.getGlobal(name).?.function;
        if (counter) |c| c.* = .{ .backing = init.gpa, .live = c.live, .peak = c.live };
        const base = if (counter) |c| c.live else 0;
        const expected = try bind(a, &rt, &vm, f);
        if (expected.pieces != pieces) return error.InvalidPartition;
        if (counter) |c| {
            if (c.live != base) return error.Leak;
            measured.* = .{ .result = expected, .calls = c.count, .bytes = c.allocated, .peak = c.peak - base };
        } else {
            if (!std.meta.eql(expected, measured.result)) return error.Unstable;
            var times: [7]u64 = undefined;
            for (&times) |*ns| {
                const start = std.Io.Clock.awake.now(init.io);
                for (0..count) |_| if (!std.meta.eql(expected, try bind(a, &rt, &vm, f))) return error.Unstable;
                ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
            }
            std.mem.sort(u64, &times, {}, std.sort.asc(u64));
            std.debug.print("bind_{s} pieces={d} scalars={d} colors={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
                name, pieces, expected.scalars, expected.colors, times[3] / count, measured.calls, measured.bytes, measured.peak, metrics.peakRssBytes(), expected.hash,
            });
        }
    }
}

pub fn main(init: std.process.Init) !void {
    var lib = try typst.Library.open(@import("host_options").library_path);
    defer lib.deinit();
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(init.gpa, source, "symbolic.huak", .{ .optimize = true }, &diag);
    defer program.deinit();
    var entries: Measurements = undefined;
    var ctr: Counter = .{ .backing = init.gpa };
    try run(init, &lib, &program, &ctr, &entries);
    if (ctr.live != 0) return error.Leak;
    try run(init, &lib, &program, null, &entries);
}
