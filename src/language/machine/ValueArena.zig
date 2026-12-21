//! Execution-lifetime storage of one machine. Small aggregates share
//! pages. A large payload cannot set the size of the next page.
//! Each worker has its own machine and allocation cursor.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Buffer = std.heap.FixedBufferAllocator;
const Arena = @This();

const Block = struct {
    prev: ?*Block,
    buffer: Buffer,

    fn bytes(self: *Block) []align(@alignOf(Block)) u8 {
        return @as([*]align(@alignOf(Block)) u8, @ptrCast(self))[0 .. @sizeOf(Block) + self.buffer.buffer.len];
    }
};

backing: Allocator,
first: ?*Block = null,
// Resizable columns can outgrow a whole page. The backing allocator
// can reclaim or remap them immediately. Only live allocations need
// bookkeeping at teardown, keyed by their current address.
large: std.AutoHashMapUnmanaged(usize, struct { bytes: []u8, alignment: Alignment }) = .empty,

pub fn init(backing: Allocator) Arena {
    return .{ .backing = backing };
}

pub fn deinit(self: *Arena) void {
    var it = self.large.valueIterator();
    while (it.next()) |v| self.backing.rawFree(v.bytes, v.alignment, @returnAddress());
    self.large.deinit(self.backing);
    while (self.first) |node| {
        self.first = node.prev;
        self.backing.free(node.bytes());
    }
    self.* = undefined;
}

pub fn usage(self: *const Arena) struct { used: usize, capacity: usize } {
    var node = self.first;
    var used: usize = 0;
    var it = self.large.valueIterator();
    while (it.next()) |v| used += v.bytes.len;
    var capacity = used;
    while (node) |b| : (node = b.prev) {
        used += b.buffer.end_index;
        capacity += b.buffer.buffer.len;
    }
    return .{ .used = used, .capacity = capacity };
}

pub fn allocator(self: *Arena) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

// Two normally aligned requests of the largest small size fit on
// a page. A resize across this boundary has to relocate the payload.
fn small(n: usize, alignment: Alignment) bool {
    return n <= (std.heap.pageSize() - @sizeOf(Block)) / 2 and alignment.toByteUnits() <= @alignOf(Block);
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Arena = @ptrCast(@alignCast(ctx));
    if (!small(n, alignment)) {
        self.large.ensureUnusedCapacity(self.backing, 1) catch return null;
        const ptr = self.backing.rawAlloc(n, alignment, ra) orelse return null;
        self.large.putAssumeCapacityNoClobber(@intFromPtr(ptr), .{ .bytes = ptr[0..n], .alignment = alignment });
        return ptr;
    }
    if (self.first) |b| {
        if (Buffer.alloc(&b.buffer, n, alignment, ra)) |p| return p;
    }
    // Grow from the first request rather than reserving a full page for short programs.
    const previous = if (self.first) |b| b.bytes().len else 0;
    const min = @max(@sizeOf(Block) + n, previous * 2);
    const size = @min(std.heap.pageSize(), std.math.ceilPowerOfTwo(usize, min) catch return null);
    const bytes = self.backing.alignedAlloc(u8, .of(Block), size) catch return null;
    const node: *Block = @ptrCast(bytes.ptr);
    node.* = .{ .prev = self.first, .buffer = .init(bytes[@sizeOf(Block)..]) };
    self.first = node;
    return Buffer.alloc(&node.buffer, n, alignment, ra);
}

fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    const self: *Arena = @ptrCast(@alignCast(ctx));
    if (small(buf.len, alignment) != small(n, alignment)) return false;
    if (!small(n, alignment)) {
        if (!self.backing.rawResize(buf, alignment, n, ra)) return false;
        self.large.getPtr(@intFromPtr(buf.ptr)).?.bytes.len = n;
        return true;
    }
    const b = self.first orelse return false;
    return b.buffer.ownsSlice(buf) and Buffer.resize(&b.buffer, buf, alignment, n, ra);
}

fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    if (small(buf.len, alignment)) return if (resize(ctx, buf, alignment, n, ra)) buf.ptr else null;
    if (small(n, alignment)) return null;
    const self: *Arena = @ptrCast(@alignCast(ctx));
    const ptr = self.backing.rawRemap(buf, alignment, n, ra) orelse return null;
    const removed = self.large.remove(@intFromPtr(buf.ptr));
    std.debug.assert(removed);
    self.large.putAssumeCapacityNoClobber(@intFromPtr(ptr), .{ .bytes = ptr[0..n], .alignment = alignment });
    return ptr;
}

fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Arena = @ptrCast(@alignCast(ctx));
    if (!small(buf.len, alignment)) {
        const removed = self.large.remove(@intFromPtr(buf.ptr));
        std.debug.assert(removed);
        return self.backing.rawFree(buf, alignment, ra);
    }
    const b = self.first orelse return;
    if (b.buffer.ownsSlice(buf)) Buffer.free(&b.buffer, buf, alignment, ra);
}

fn exercise(gpa: Allocator) !void {
    const t = std.testing;
    var arena = init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const page = std.heap.pageSize();
    const first = try a.alloc(u16, 11);
    @memset(first, 17);
    const aligned = try a.alignedAlloc(u8, .@"64", 27);
    try t.expect(@intFromPtr(aligned.ptr) % 64 == 0);
    const block = try a.alloc(u8, page * 2);
    @memset(block, 31);
    // A large column can move without invalidating either small objects
    // or the other large column. A shrink may switch storage class.
    const grown = try a.realloc(block, page * 4);
    try t.expectEqual(31, grown[page]);
    const shrunk = try a.realloc(grown, 20);
    try t.expectEqual(31, shrunk[19]);
    for (0..8) |_| {
        const bytes = try a.alloc(u8, page / 3);
        @memset(bytes, 13);
    }
    try t.expectEqual(17, first[10]);
    a.free(first);
    a.free(aligned);
    try t.expectEqual(0, arena.large.count());
    _ = try a.alloc(u8, page);
    const current = arena.usage();
    try t.expect(current.used <= current.capacity and current.capacity - current.used <= current.used);
}

test "VM value arena preserves alignment, relocation, bulk ownership and failure cleanup" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise, .{});
}
