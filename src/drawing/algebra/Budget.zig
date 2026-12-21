//! Track peak live allocation including arena slack and big integer limbs.
//! Callers supply the byte limit and distinguish exhaustion from real OOM.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Budget = @This();
child: Allocator,
remaining: usize,
exhausted: bool = false,
io: ?std.Io = null,
lock: std.Io.Mutex = .init,
pub fn allocator(self: *Budget) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free } };
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    if (self.io) |io| self.lock.lockUncancelable(io);
    defer if (self.io) |io| self.lock.unlock(io);
    if (n > self.remaining) {
        self.exhausted = true;
        return null;
    }
    const p = self.child.rawAlloc(n, alignment, ra) orelse return null;
    self.remaining -= n;
    return p;
}
fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, n: usize, ra: usize) bool {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    if (self.io) |io| self.lock.lockUncancelable(io);
    defer if (self.io) |io| self.lock.unlock(io);
    if (n > self.remaining + buf.len or !self.child.rawResize(buf, alignment, n, ra)) return false;
    self.remaining = self.remaining + buf.len - n;
    return true;
}
fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Budget = @ptrCast(@alignCast(ctx));
    if (self.io) |io| self.lock.lockUncancelable(io);
    defer if (self.io) |io| self.lock.unlock(io);
    self.child.rawFree(buf, alignment, ra);
    self.remaining += buf.len;
}

test "proof budget accounts for simultaneous blocks and reclaims them" {
    var b: Budget = .{ .child = std.testing.allocator, .remaining = 64 };
    const a = b.allocator();
    const part = try a.alloc(u8, 40);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 25));
    a.free(part);
    try std.testing.expectEqual(64, b.remaining);
    try std.testing.expect(b.exhausted);
}
