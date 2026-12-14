//! Exercise the public Path API without a renderer. Keep originals and their
//! snapshots live together so allocator accounting includes all backing stores.
const std = @import("std");
const Path = @import("drawing").Path;
const Clock = std.Io.Clock.awake;
const Case = enum {
    lines,
    cubics,
    rectangles,
    circles,

    fn count(self: Case) usize {
        return switch (self) {
            .lines, .cubics => 16,
            .rectangles, .circles => 32768,
        };
    }
};

fn build(a: std.mem.Allocator, case: Case, i: usize) !Path {
    const x: f64 = @floatFromInt(i);
    const origin: Path.Point = .{ .x = x, .y = 0 };
    switch (case) {
        .circles => return Path.circle(a, origin, 3),
        .rectangles => return Path.rectangle(a, origin, 5, 7),
        .lines, .cubics => {
            var path = Path.init(a);
            errdefer path.deinit();
            try path.moveTo(origin);
            for (1..16385) |j| {
                const p: Path.Point = .{ .x = x + @as(f64, @floatFromInt(j)), .y = @floatFromInt(j % 67) };
                if (case == .lines) {
                    try path.lineTo(p);
                } else {
                    try path.cubicTo(.{ .x = p.x - 0.75, .y = p.y + 1 }, .{ .x = p.x - 0.25, .y = p.y - 1 }, p);
                }
            }
            return path;
        },
    }
}

fn nanos(start: std.Io.Timestamp, end: std.Io.Timestamp) i64 {
    return @intCast(start.durationTo(end).toNanoseconds());
}

fn sample(io: std.Io, case: Case) !void {
    var tracker = std.testing.FailingAllocator.init(std.heap.smp_allocator, .{});
    const a = tracker.allocator();
    const start = Clock.now(io);
    const paths = try a.alloc(Path, case.count() * 2);
    defer a.free(paths);
    var initialized: usize = 0;
    defer for (paths[0..initialized]) |*path| path.deinit();
    const originals = paths[0..case.count()];
    const copies = paths[case.count()..];
    for (originals, 0..) |*path, i| {
        path.* = try build(a, case, i);
        initialized += 1;
    }
    const built = Clock.now(io);
    const live = tracker.allocated_bytes - tracker.freed_bytes;
    for (originals, copies) |*path, *copy| {
        copy.* = try path.clone(a);
        initialized += 1;
    }
    const cloned = Clock.now(io);
    const total = tracker.allocated_bytes - tracker.freed_bytes;
    var segments: usize = 0;
    var checksum: f64 = 0;
    for (copies) |*path| {
        segments += path.segmentCount();
        const box = path.bounds() orelse return error.EmptyPath;
        checksum += box.min.x + box.min.y + box.max.x + box.max.y;
    }
    const scanned = Clock.now(io);
    if (segments == 0 or !std.math.isFinite(checksum)) return error.InvalidPath;
    const result = .{
        .kind = @tagName(case),
        .paths = originals.len,
        .segments = segments,
        .checksum = checksum,
        .original_bytes = live - copies.len * @sizeOf(Path),
        .snapshot_bytes = total - live + copies.len * @sizeOf(Path),
        .build_ns = nanos(start, built),
        .clone_ns = nanos(built, cloned),
        .scan_ns = nanos(cloned, scanned),
    };
    var buffer: [512]u8 = undefined;
    const row = try std.mem.print(&buffer, "{f}\n", .{std.json.fmt(result, .{})});
    try std.Io.File.stdout().writeStreamingAll(io, row);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 1) {
        for (std.enums.values(Case)) |case| try sample(init.io, case);
    } else if (args.len == 2) {
        try sample(init.io, std.meta.stringToEnum(Case, args[1]) orelse return error.UnknownCase);
    } else return error.InvalidArguments;
}
