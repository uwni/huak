//! Native symbolic expressions and univariate analysis from Huak programs.
//! Compile once, run each batch with fresh runtime and VM storage.
const std = @import("std");
const l = @import("huak").language;
const typst = @import("libtypst");
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Allocator = std.mem.Allocator;
const prelude =
    \\import paint.*
    \\import pen_motion.*
    \\ink := rgb(0.2,0.4,0.7)
    \\
;

const twist =
    \\turn := moving() do
    \\    return (scaling x (1+t*t) y (1-t/2)) followed by (rotation by (135deg*t))
    \\end
    \\
;

const shared =
    \\turn := moving() do
    \\    u := t + 0.25
    \\    cube := u*u*u
    \\    sixth := cube*cube
    \\    p := sixth*sixth
    \\    return (scaling x p y (p+1)) followed by (rotation by (90deg*p))
    \\end
    \\
;

const make_pen = "nib := pen(ink, motion:turn, tolerance:0.01pt)\n";

fn execute(a: Allocator, library: *typst.Library, program: *const l.bytecode.Program, expected: usize) !u64 {
    var runtime = try l.Runtime.init(a, a, library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(a, program, runtime.host(), .{});
    defer machine.deinit();
    _ = machine.execute(&.{}) catch |err| {
        if (machine.failure) |detail| std.debug.print("{s} {s}\n", .{ detail.text(), detail.native_message });
        return err;
    };
    if (runtime.pens.items.len != expected) return error.UnexpectedCount;
    var hash: u64 = 0;
    for (runtime.pens.items) |pen| hash = (pen.motion orelse return error.MissingMotion).hash(hash);
    return hash;
}

fn run(init: std.process.Init, lib: *typst.Library, name: []const u8, source: []const u8, pens: usize, count: usize) !void {
    var diagnostic: ?l.compiler.Diagnostic = null;
    var program = l.compiler.compile(init.gpa, source, "expr.huak", .{ .source_parser = .init(lib), .optimize = true }, &diagnostic) catch |err| {
        if (diagnostic) |detail| std.debug.print("{s}\n", .{detail.text()});
        return err;
    };
    defer program.deinit();
    var ctr = Counter{ .backing = init.gpa };
    const reference = try execute(ctr.allocator(), lib, &program, pens);
    if (ctr.live != 0) return error.Leak;
    var times: [7]u64 = undefined;
    for (&times) |*ns| {
        const start = std.Io.Clock.awake.now(init.io);
        for (0..count) |_| if (try execute(init.gpa, lib, &program, pens) != reference) return error.UnstableOutput;
        ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("{s} pens={d} repeats={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
        name, pens, count, times[times.len / 2] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference,
    });
}

pub fn main(init: std.process.Init) !void {
    var lib = try typst.Library.open(@import("host_options").library_path);
    defer lib.deinit();
    try run(init, &lib, "keyframes", prelude ++ "turn := scaling x (varying from 1 to 2) y 1\n" ++ make_pen, 1, 128);
    try run(init, &lib, "twist", prelude ++ twist ++ make_pen, 1, 128);
    try run(init, &lib, "degree12", prelude ++ shared ++ make_pen, 1, 128);
    try run(init, &lib, "reuse", prelude ++ shared ++ "for i in 1:64 do\n" ++ make_pen ++ "end\n", 64, 12);
    try run(init, &lib, "build", prelude ++ "for i in 1:64 do\n" ++ twist ++ make_pen ++ "end\n", 64, 12);
    const checks = "import expr\nimport assertions.assert\n";
    try run(init, &lib, "solve", checks ++
        \\fn band(x:float)->bool return 2*x+1<3 and x*x>0.25 end
        \\s := expr.solve(band, -2, 2)
        \\r := s["intervals"]
        \\assert(s["status"]=="complete" and len(r)==2 and r[0]["high"]==-0.5 and r[1]["low"]==0.5)
        \\assert(r[1]["high"]==0.9999999999999999 and not r[1]["right_closed"])
    , 0, 128);
    try run(init, &lib, "roots", checks ++
        \\fn p(x:float)->float return (x*x-2)^2*(x-1)/3 end
        \\s := expr.roots(p, -2, 2)
        \\r := s["intervals"]
        \\assert(s["status"]=="complete" and len(r)==3 and r[1]["low"]==1)
        \\assert(r[0]["kind"]=="bracket" and r[2]["high"]==1.4142135623730951)
    , 0, 4);
    try run(init, &lib, "partition", checks ++
        \\fn f(x:float)->float return 1/(2*x*x-1) end
        \\s := expr.partition(f, -2, 2, ymin:-4, ymax:4)
        \\r := s["pieces"]
        \\assert(s["status"]=="partial" and len(r)==3 and r[0]["right"]=="gap" and r[2]["left"]=="gap")
    , 0, 128);
    try run(init, &lib, "affine", checks ++
        \\fn f(x:float)->float return 3*x-1 end
        \\s := expr.partition(f,-1,2)
        \\r := s["pieces"]
        \\assert(s["status"]=="complete" and len(r)==1 and r[0]["kind"]=="linear")
        \\assert(r[0]["first"]==-4 and r[0]["last"]==5)
    , 0, 256);
    try run(init, &lib, "bound", checks ++
        \\fn f(a:float,x:float; width:float=2, height:float=1)->float
        \\    if x<a then return 0 end
        \\    if x<a+width then return height*(x-a)/width end
        \\    return height
        \\end
        \\s := expr.partition(f.with(1,height:3),0,5)
        \\r := s["pieces"]
        \\assert(s["status"]=="complete" and len(r)==3 and r[1]["last"]==3)
        \\assert(r[1]["low"]==1 and r[1]["high"]==3 and not r[1]["right_closed"])
    , 0, 128);
    try run(init, &lib, "branches", checks ++
        \\fn f(x:float)->float
        \\    y := x+1
        \\    z := y+math.floor(x)
        \\    return 2*z-y
        \\end
        \\s := expr.partition(f,0,64)
        \\r := s["pieces"]
        \\assert(s["status"]=="complete" and len(r)==65 and r[64]["kind"]=="point")
        \\assert(r[32]["first"]==97 and r[32]["last"]==98 and r[64]["first"]==193)
    , 0, 16);
}
