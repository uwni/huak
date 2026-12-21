//! Measures requested capacity separately from timed benchmark runs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const Counter = @This();
backing: Allocator,
live: usize = 0,
peak: usize = 0,
allocated: usize = 0,
count: usize = 0,

pub fn allocator(self: *Counter) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .free = free, .resize = resize, .remap = remap } };
}

fn adjust(self: *Counter, old: usize, new: usize) void {
    self.live = self.live - old + new;
    self.peak = @max(self.peak, self.live);
    self.allocated += new -| old;
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Counter = @ptrCast(@alignCast(ctx));
    const p = self.backing.rawAlloc(n, alignment, ra) orelse return null;
    self.adjust(0, n);
    self.count += 1;
    return p;
}

fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    const self: *Counter = @ptrCast(@alignCast(ctx));
    if (!self.backing.rawResize(buf, alignment, n, ra)) return false;
    self.adjust(buf.len, n);
    return true;
}

fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
    const self: *Counter = @ptrCast(@alignCast(ctx));
    const p = self.backing.rawRemap(buf, alignment, n, ra) orelse return null;
    self.adjust(buf.len, n);
    return p;
}

fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Counter = @ptrCast(@alignCast(ctx));
    self.adjust(buf.len, 0);
    self.backing.rawFree(buf, alignment, ra);
}
