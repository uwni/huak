//! Measure requested capacity outside the timed batches. Each input
//! returns a checksum and releases all memory before the next invocation.
const std = @import("std");
const metrics = @import("metrics");
const Counter = @import("Counter.zig");

pub fn run(init: std.process.Init, name: []const u8, count: usize, comptime f: anytype) !void {
    return runWith(init, name, count, f, .{});
}

/// Borrow frozen inputs outside the counters and timed batches. Only
/// the workload's own allocation and deallocation enter the report.
pub fn runWith(init: std.process.Init, name: []const u8, count: usize, comptime f: anytype, args: anytype) !void {
    var ctr = Counter{ .backing = init.gpa };
    const check = try @call(.auto, f, .{ ctr.allocator(), @as(usize, 37) } ++ args);
    if (ctr.live != 0) return error.Leak;
    var times: [7]u64 = undefined;
    var hash: u64 = 0;
    for (&times) |*ns| {
        const started = std.Io.Clock.awake.now(init.io);
        for (0..count) |i| hash +%= try @call(.auto, f, .{ init.gpa, i } ++ args);
        ns.* = @intCast(started.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds());
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    std.debug.print("{s} repeats={d} median_ns={d} allocations={d} allocated_bytes={d} peak_live_bytes={d} peak_rss_bytes={d} check={x} checksum={x}\n", .{
        name, count, times[times.len / 2] / count, ctr.count, ctr.allocated, ctr.peak, metrics.peakRssBytes(), check, hash,
    });
}
