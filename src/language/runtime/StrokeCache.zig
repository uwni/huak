//! Session-local reuse of successful stroke outlines. Each entry owns
//! exact-sized copies of its inputs and output. The VM always gets a fresh
//! path, so eviction never depends on the lifetime of a build or a task.
const std = @import("std");
const Path = @import("../../drawing/path/Path.zig");
const style = @import("../../drawing/style.zig");
const geometry = @import("../../drawing/pen/root.zig");
const Allocator = std.mem.Allocator;
const Cache = @This();

allocator: Allocator,
budget: usize,
bytes: usize = 0,
count: usize = 0,
recent: std.DoublyLinkedList = .{},

// A short list bounds comparison work even for thousands of tiny strokes.
// Compare values directly, without a second hash/index or collision policy.
const max_entries = 16;

const Key = struct {
    source: Path,
    pen: style.Pen,
    tolerance: ?f64,

    fn eql(a: *const Key, b: *const Key) bool {
        if (a.tolerance != b.tolerance) return false;
        if (!style.Pool.ValueContext.eql(.{}, &.{ .pen = a.pen }, &.{ .pen = b.pen })) return false;
        if (!a.source.segments.view().eqlBits(b.source.segments.view())) return false;
        if (a.source.knots) |table| return table.eql(b.source.knotRecords());
        return b.source.knotRecords().len == 0;
    }
};

const Entry = struct {
    node: std.DoublyLinkedList.Node = .{},
    key: Key,
    result: Path,
    bytes: usize,

    fn from(node: *std.DoublyLinkedList.Node) *Entry {
        // Only allocator-created entries are linked. On wasm32 a node has weaker alignment.
        return @alignCast(@fieldParentPtr("node", node));
    }
};

pub fn deinit(self: *Cache) void {
    while (self.count != 0) self.evict();
    self.* = undefined;
}

fn evict(self: *Cache) void {
    const entry = Entry.from(self.recent.popLast().?);
    self.bytes -= entry.bytes;
    self.count -= 1;
    entry.result.deinit();
    entry.key.source.deinit();
    entry.key.pen.freeData(self.allocator);
    self.allocator.destroy(entry);
}

fn find(self: *Cache, key: *const Key) ?*const Path {
    var cursor = self.recent.first;
    while (cursor) |node| : (cursor = node.next) {
        const entry = Entry.from(node);
        if (!entry.key.eql(key)) continue;
        self.recent.remove(node);
        self.recent.prepend(node);
        return &entry.result;
    }
    return null;
}

// Path.clone reserves precisely the occupied command and scalar columns
// and creates a table only when there are solved knots.
fn copyBytes(path: *const Path) usize {
    const n = path.knotRecords().len;
    return path.segments.byteSize() + if (n == 0) 0 else @sizeOf(Path.KnotTable) + n * @sizeOf(Path.KnotTable.Knot);
}

fn insert(self: *Cache, key: Key, result: Path) !void {
    const bytes = @sizeOf(Entry) + copyBytes(&key.source) + copyBytes(&result) + style.Pool.dataSize(&.{ .pen = key.pen });
    if (bytes > self.budget) return;
    while (self.count == max_entries or self.bytes > self.budget - bytes) self.evict();
    const a = self.allocator;
    const entry = try a.create(Entry);
    errdefer a.destroy(entry);
    var owned = key;
    try owned.pen.cloneData(a);
    errdefer owned.pen.freeData(a);
    owned.source = try key.source.clone(a);
    errdefer owned.source.deinit();
    entry.* = .{ .key = owned, .result = try result.clone(a), .bytes = bytes };
    self.recent.prepend(&entry.node);
    self.bytes += bytes;
    self.count += 1;
}

pub fn footprint(cache: ?*Cache, a: Allocator, source: Path, pen: *const style.Pen, tolerance: ?f64) !Path {
    const self = cache orelse return geometry.footprint(a, source, pen, tolerance);
    var key: Key = .{ .source = source, .pen = pen.*, .tolerance = tolerance };
    // A footprint never reads ink. In particular don't retain a gradient
    // or any scene-owned mesh arrays across builds.
    key.pen.paint = .black;
    if (self.find(&key)) |cached| return cached.clone(a);
    const result = try geometry.footprint(a, source, pen, tolerance);
    // A failed admission must not invalidate a successful computation.
    self.insert(key, result) catch {};
    return result;
}

test "stroke cache separates runtime ownership and only stores successful outlines" {
    const t = std.testing;
    const a = t.allocator;
    var cache: Cache = .{ .allocator = a, .budget = 1024 * 1024 };
    defer cache.deinit();
    var source = Path.init(a);
    defer source.deinit();
    try source.moveTo(.zero);
    try source.lineTo(.{ .x = 10, .y = 0 });
    var result = try footprint(&cache, a, source, &.{}, null);
    defer result.deinit();
    try t.expectEqual(1, cache.count);
    var hit = try footprint(&cache, a, source, &.{ .paint = .{ .color = .white } }, null);
    defer hit.deinit();
    try t.expectEqual(1, cache.count);
    try t.expect(hit.segments.eql(result.segments.view()));
    try t.expect(!hit.segments.view().overlaps(result.segments.view()));
    try t.expect(!hit.segments.view().overlaps(Entry.from(cache.recent.first.?).result.segments.view()));
    try t.expectError(error.InvalidTolerance, footprint(&cache, a, source, &.{}, -1));
    try t.expectEqual(1, cache.count);
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    var uncached: Cache = .{ .allocator = failing.allocator(), .budget = cache.budget };
    defer uncached.deinit();
    var fallback = try footprint(&uncached, a, source, &.{}, null);
    defer fallback.deinit();
    try t.expect(fallback.segments.eql(result.segments.view()));
    try t.expectEqual(0, uncached.count);
}

fn exerciseSnapshot(a: Allocator) !void {
    const t = std.testing;
    var cache: Cache = .{ .allocator = a, .budget = 1024 * 1024 };
    defer cache.deinit();
    var source = Path.init(a);
    defer source.deinit();
    try source.moveTo(.zero);
    const tangent: Path.Point = .{ .x = 1, .y = 0 };
    try source.solvedCubicTo(.{ .p0 = .zero, .p1 = tangent, .p2 = tangent, .p3 = .{ .x = 2, .y = 0 } }, tangent, tangent);
    var points = [_]Path.Point{ .zero, tangent };
    var motion: geometry.Motion = .{ .tracks = &.{.{ .kind = .path_frame, .first = 0, .len = 0 }}, .keys = &.{} };
    var key: Key = .{ .source = source, .tolerance = null, .pen = .{ .nib = .{ .polygon = &points }, .motion = &motion, .dash = &.{ 2, 1 } } };
    try cache.insert(key, source);
    try t.expect(cache.find(&key) != null);
    key.pen.width = 2;
    try t.expect(cache.find(&key) == null);
    key.pen.width = 1;
    key.tolerance = 0.1;
    try t.expect(cache.find(&key) == null);
    key.tolerance = null;
    points[0].x = 1;
    try t.expect(cache.find(&key) == null);
    points[0].x = 0;
    motion.corner = .rotate;
    try t.expect(cache.find(&key) == null);
    motion.corner = .strict;
    source.knots.?.entries.items[0].tangent.y = 1;
    try t.expect(cache.find(&key) == null);
    source.knots.?.entries.items[0].tangent.y = 0;
    try t.expect(cache.find(&key) != null);
    source.segments.set(0, .{ .move = .{ .x = -0.0, .y = 0 } });
    try t.expect(cache.find(&key) == null);
}

test "stroke cache owns pen arrays, motion and solved directions on every allocation path" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseSnapshot, .{});
}

test "stroke cache keeps recent entries within byte and count limits" {
    const t = std.testing;
    var cache: Cache = .{ .allocator = t.allocator, .budget = 1024 * 1024 };
    defer cache.deinit();
    var path = try Path.rectangle(t.allocator, .zero, 10, 4);
    defer path.deinit();
    var key: Key = .{ .source = path, .pen = .{}, .tolerance = null };
    try cache.insert(key, path);
    const size = cache.bytes;
    try t.expectEqual(@sizeOf(Entry) + 2 * Entry.from(cache.recent.first.?).result.segments.allocatedBytes(), size);
    cache.budget = size * 2;
    key.pen.width = 2;
    try cache.insert(key, path);
    key.pen.width = 1;
    try t.expect(cache.find(&key) != null);
    key.pen.width = 3;
    try cache.insert(key, path);
    key.pen.width = 2;
    try t.expect(cache.find(&key) == null);
    key.pen.width = 1;
    try t.expect(cache.find(&key) != null);
    try t.expectEqual(cache.budget, cache.bytes);
    key.pen.dash = &.{ 3, 1 };
    var oversize: Cache = .{ .allocator = t.allocator, .budget = size };
    defer oversize.deinit();
    try oversize.insert(key, path);
    try t.expectEqual(0, oversize.bytes);
    cache.budget = 1024 * 1024;
    for (0..1000) |i| {
        key.pen.width = @floatFromInt(i);
        try cache.insert(key, path);
    }
    try t.expectEqual(max_entries, cache.count);
    try t.expect(cache.bytes <= cache.budget);
}
