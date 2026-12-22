//! Query a bound function. Time batches separately from allocation
//! counting and include the construction and disposal of query scratch.
const std = @import("std");
const l = @import("huak").language;
const typst = @import("libtypst");
const metrics = @import("metrics");
const Counter = @import("support/Counter.zig");
const Allocator = std.mem.Allocator;
const Curve = l.ColorFunction(1);
const Field = l.ColorFunction(2);
const side = 16;
const budget = 1 << 22;
const source =
    \\ramp:=[color.rgb(1,0,0),color.rgb(0,1,0),color.rgb(0,0,1)]
    \\s:=color.sample.with(ramp,levels:[0,0.5,1],space:"oklab")
    \\fn c(t:float)->color return color.rgb(1,0,0) end
    \\fn e(t:float)->color return color.rgb(t,t*t,0) end
    \\fn f(x:float,y:float)->color
    \\   if x<y then return color.rgb(x,y,0) end
    \\   return color.rgb(0,x,y)
    \\end
    \\fn g(x:float,y:float)->color
    \\   if x<y then return s(x*y) end
    \\   return s(y)
    \\end
    \\fn h(x:float,y:float)->color return color.rgb(x,y,0) end
    \\endpoint:=e
    \\solid:=c
    \\table:=s
    \\grid:=f
    \\palette:=g
    \\flat:=h
    \\fn row(x:float,y:float)->color return color.rgb(x*x,y,0) end
    \\fn bowl(x:float,y:float)->color return color.rgb(x*x,y*y,x*y) end
    \\fn crease(x:float,y:float)->color
    \\   if x<y then return color.rgb(x,0,0) end
    \\   return color.rgb(y,0,0)
    \\end
    \\strips:=row
    \\surface:=bowl
    \\seam:=crease
;

const Result = struct { digest: u64, work: usize = 0, unresolved: usize = 0 };
const Job = enum {
    solid,
    endpoint,
    table,
    flat,
    grid,
    diagonal,
    palette,
    points,
    cover_grid,
    cover_diagonal,
    plane,
    strips,
    surface,
    seam,

    fn adaptive(comptime job: Job) bool {
        return switch (job) {
            .plane, .strips, .surface, .seam => true,
            else => false,
        };
    }

    fn Function(comptime job: Job) type {
        return switch (job) {
            .solid, .endpoint, .table => Curve,
            else => Field,
        };
    }

    fn bind(comptime job: Job, arena: Allocator, scratch: Allocator, lib: *typst.Library, program: *const l.bytecode.Program) !job.Function() {
        var rt = try l.Runtime.init(scratch, scratch, lib, .{});
        defer rt.deinit();
        var vm = try l.Machine.init(scratch, program, rt.host(), .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        const name = switch (job) {
            .plane => "flat",
            .diagonal, .points, .cover_grid, .cover_diagonal => "grid",
            else => @tagName(job),
        };
        const f = vm.getGlobal(name).?.function;
        var ip: usize = 0;
        const unit: Curve.Domain = .{ .low = 0, .high = 1 };
        return job.Function().bind(arena, &rt, &vm, f, if (job.Function() == Curve) unit else @splat(unit), &ip);
    }
};

const Results = struct {
    hash: *std.hash.Wyhash,
    count: usize = 0,

    pub fn include(self: *Results, channels: *const Field.Channels) !void {
        self.count += 1;
        for (channels) |*ch| {
            if (ch.estimated) return error.Uncertified;
            self.hash.update(std.mem.asBytes(&[3]f64{ ch.range.lo, ch.range.hi, ch.poly.uncertainty }));
        }
    }
};

noinline fn batch(comptime job: Job, f: *const job.Function(), allocator: Allocator) !Result {
    var hash = std.hash.Wyhash.init(123);
    if (comptime job.adaptive()) {
        const tolerance = 0.005;
        var result = try f.linearize(allocator, .{ .tolerance = tolerance });
        defer result.deinit(allocator);
        if (result.estimated or result.max_error > tolerance) return error.Uncertified;
        hash.update(std.mem.asBytes(&result.max_error));
        for (result.patches) |*patch| {
            hash.update(std.mem.asBytes(&patch.domain));
            hash.update(std.mem.asBytes(&patch.colors));
        }
        return .{ .digest = hash.final(), .work = result.patches.len };
    }
    if (job.Function() == Curve) {
        for (0..512) |i| {
            const x = if (job == .endpoint) @as(f64, @floatFromInt(i % 2)) else (@as(f64, @floatFromInt(i)) + 0.5) / 512;
            const v = (try f.sample(x)).values();
            hash.update(std.mem.asBytes(&v));
        }
        return .{ .digest = hash.final() };
    }
    const point = job == .points;
    const Query = if (point) Field.Points else Field.Boxes;
    var work: usize = budget;
    var query = try Query.init(f, &work);
    defer query.deinit();
    var unresolved: usize = 0;
    var results: Results = .{ .hash = &hash };
    for (0..side) |r| for (0..side) |c| {
        const x = @as(f64, @floatFromInt(c)) / side;
        const y = if (job == .diagonal or job == .cover_diagonal) x else @as(f64, @floatFromInt(r)) / side;
        if (point) {
            const v = (try query.evaluate(.{ x, y })).values();
            hash.update(std.mem.asBytes(&v));
        } else {
            const step = @as(f64, 1) / side;
            const box: Field.Box = .{ .{ .lo = x, .hi = x + step }, .{ .lo = y, .hi = y + step } };
            if (job == .cover_grid or job == .cover_diagonal) {
                try query.visit(box, &results);
                continue;
            }
            const channels = query.evaluate(box) catch |err| switch (err) {
                error.Subdivide => {
                    unresolved += 1;
                    continue;
                },
                else => return err,
            };
            try results.include(&channels);
        }
    };
    // With closed boxes and strict x < y the diagonal and its
    // immediate upper neighbor both contain true and false points.
    const expected = switch (job) {
        .diagonal => side * side,
        .grid, .palette => 2 * side - 1,
        else => 0,
    };
    const extra = switch (job) {
        .cover_grid => 2 * side - 1,
        .cover_diagonal => side * side,
        else => 0,
    };
    if (unresolved != expected or (!point and results.count + unresolved != side * side + extra)) return error.InvalidCoverage;
    return .{ .digest = hash.final(), .work = budget - work, .unresolved = unresolved };
}

pub fn main(init: std.process.Init) !void {
    var lib = try typst.Library.open(@import("host_options").library_path);
    defer lib.deinit();
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(init.gpa, source, "query.huak", .{ .optimize = true }, &diag);
    defer program.deinit();
    std.debug.print("curve_bytes={d} field_bytes={d}\n", .{ @sizeOf(Curve), @sizeOf(Field) });
    inline for (std.enums.values(Job)) |job| {
        var pool = std.heap.ArenaAllocator.init(init.gpa);
        defer pool.deinit();
        var ctr: Counter = .{ .backing = init.gpa };
        const measured = try job.bind(pool.allocator(), ctr.allocator(), &lib, &program);
        if (ctr.live != 0) return error.Leak;
        ctr = .{ .backing = init.gpa };
        const reference = try batch(job, &measured, ctr.allocator());
        if (ctr.live != 0) return error.Leak;
        const f = try job.bind(pool.allocator(), init.gpa, &lib, &program);
        const count = if (job.Function() == Curve or job == .points) 64 else if (job == .palette or job == .seam) 2 else 12;
        var times: [7]u64 = undefined;
        for (&times) |*ns| {
            const start = std.Io.Clock.awake.now(init.io);
            for (0..count) |_| if (!std.meta.eql(reference, try batch(job, &f, init.gpa))) return error.Unstable;
            ns.* = @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
        }
        std.mem.sort(u64, &times, {}, std.sort.asc(u64));
        const label = if (comptime job.adaptive()) "field_{s} patches={d}" else "query_{s} work={d}";
        std.debug.print(label ++ " unresolved={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} hash={x}\n", .{
            @tagName(job), reference.work, reference.unresolved, times[3] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), reference.digest,
        });
    }
}
