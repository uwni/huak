//! Measure native discovery through sampling separately from workloads
//! starting at resolved pairs. The latter isolate graph and edit costs.
const std = @import("std");
const core = @import("drawing");
const Lift = core.Lift;
const Allocator = std.mem.Allocator;
const run = @import("support/measure.zig").run;

pub fn main(init: std.process.Init) !void {
    try run(init, "native-loop", 128, nativeLoop);
    _ = try graph(init, "connected-16", 256, 1, 16, .initial);
    _ = try graph(init, "connected-128", 32, 1, 128, .initial);
    _ = try graph(init, "connected-1024", 4, 1, 1024, .initial);
    _ = try graph(init, "64x16-base", 16, 64, 16, .initial);
    const full = try graph(init, "64x16-full", 4, 64, 16, .solve);
    const incremental = try graph(init, "64x16-reorder", 4, 64, 16, .reorder);
    if (full != incremental) return error.EditMismatch;
}

noinline fn nativeLoop(a: Allocator, i: usize) !u64 {
    const x = @as(f64, @floatFromInt(i % 8)) / 32;
    const curve: core.geometry.Cubic = .{ .p0 = .zero, .p1 = .{ .x = -13 + x, .y = -16 }, .p2 = .{ .x = -26, .y = -16 }, .p3 = .{ .x = 9, .y = 0 } };
    var p = try core.Path.fromCubics(a, &.{curve}, false);
    defer p.deinit();
    const hits = try core.crossings.find(a, &.{p}, .{});
    defer a.free(hits);
    if (hits.len != 1) return error.BadHit;
    var m = try core.Measure.init(a, p, .{ .tolerance = 0.001 });
    defer m.deinit();
    const pair: Lift.Pair = .{ hits[0].first, hits[0].second };
    var layout = try Lift.Layout.init(a, &.{m}, &.{pair});
    defer layout.deinit();
    var lift = try layout.solve(&.{true}, .{});
    defer lift.deinit();
    const upper = try lift.sample(pair[0]);
    const lower = try lift.sample(pair[1]);
    if (upper.point.distance(lower.point) > 1e-10 or upper.height.value - lower.height.value < 1 - 1e-10) return error.BadLift;
    return @bitCast((try lift.sample(visit(0, 0.45))).height.value);
}

fn visit(path: usize, t: f64) Lift.Branch {
    return .{ .path = path, .contour = 0, .time = t };
}

const Mode = enum { initial, solve, reorder };

fn graph(init: std.process.Init, name: []const u8, count: usize, comptime groups: usize, comptime n: usize, comptime mode: Mode) !u64 {
    const fixture = Graph(groups, n, mode);
    const check = try fixture.report(init.gpa, name);
    try run(init, name, count, fixture.measure);
    return check;
}

// Same frozen graph for both edit strategies. Include initial construction,
// then flip one order at a time relative to the original for eight edits.
// No geometric coincidence is assumed by the optimizer.
fn Graph(comptime groups: usize, comptime n: usize, comptime mode: Mode) type {
    return struct {
        fn report(a: Allocator, name: []const u8) !u64 {
            var stats: Lift.Stats = .{};
            const check = try exercise(a, 0, &stats);
            std.debug.print("{s} components={d} passes={d} iterations={d} upgrades={d} work={d}\n", .{ name, stats.components, stats.passes, stats.iterations, stats.upgrades, stats.work });
            return check;
        }
        noinline fn measure(a: Allocator, i: usize) !u64 {
            return exercise(a, i, null);
        }
        fn exercise(a: Allocator, i: usize, stats: ?*Lift.Stats) !u64 {
            var p = try core.Path.circle(a, .zero, 8);
            defer p.deinit();
            var m = try core.Measure.init(a, p, .{});
            defer m.deinit();
            const measures = try a.alloc(core.Measure, groups);
            defer a.free(measures);
            @memset(measures, m);
            const pairs = try a.alloc(Lift.Pair, n * groups);
            defer a.free(pairs);
            const signs = try a.alloc(bool, pairs.len);
            defer a.free(signs);
            for (pairs, signs, 0..) |*pair, *above, k| {
                const path = k / n;
                const first = (@as(f64, @floatFromInt(k % n)) + 0.25) * 2 / n;
                const second = 2 + (@as(f64, @floatFromInt((k * 5) % n)) + 0.5) * 2 / n;
                pair.* = .{ visit(path, first), visit(path, second) };
                above.* = (k * 37 % 13) < 5;
            }
            var layout = try Lift.Layout.init(a, measures, pairs);
            defer layout.deinit();
            var initial = try layout.solve(signs, .{});
            defer initial.deinit();
            if (initial.stats.components != groups) return error.BadGrouping;
            if (stats) |s| s.* = initial.stats;
            var hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(initial.levels));
            for (pairs, signs) |pair, above| {
                const x = try initial.sample(pair[@intFromBool(!above)]);
                const y = try initial.sample(pair[@intFromBool(above)]);
                if (x.height.value - y.height.value < 1 - 1e-10) return error.BadLift;
            }
            if (mode != .initial) for (0..8) |j| {
                const target = (i * 23 + 73 * j) % signs.len;
                signs[target] = !signs[target];
                var next = if (mode == .solve) try layout.solve(signs, .{}) else try initial.reorder(signs, .{});
                defer next.deinit();
                if (next.stats.components != (if (mode == .solve) groups else 1)) return error.BadGrouping;
                if (stats) |s| {
                    inline for (@typeInfo(Lift.Stats).@"struct".field_names) |field| @field(s, field) += @field(next.stats, field);
                }
                hash = std.hash.Wyhash.hash(hash, std.mem.sliceAsBytes(next.levels));
                signs[target] = !signs[target];
            };
            return hash;
        }
    };
}
