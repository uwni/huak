//! Bound the aggregate live storage of an optional identity proof,
//! including big integers, arena slack and all intermediate polynomials.
//! A refused proof can fall back to interpolation. A real OOM propagates.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const Budget = @This();

child: Allocator,
remaining: usize = @import("../outline.zig").max_items * @sizeOf(@import("Rational.zig")),
exhausted: bool = false,

pub fn prove(gpa: Allocator, comptime function: anytype, args: anytype) !bool {
    var budget = Budget{ .child = gpa };
    var scratch = std.heap.ArenaAllocator.init(budget.allocator());
    defer scratch.deinit();
    return @call(.auto, function, .{&scratch} ++ args) catch |err| switch (err) {
        error.GeometryWorkLimit => false,
        error.OutOfMemory => if (budget.exhausted) false else return err,
    };
}

fn allocator(self: *Budget) Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = Allocator.noRemap, .free = free } };
}

fn alloc(ctx: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const self: *Budget = @ptrCast(@alignCast(ctx));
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
    if (n > self.remaining + buf.len or !self.child.rawResize(buf, alignment, n, ra)) return false;
    self.remaining = self.remaining + buf.len - n;
    return true;
}
fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const self: *Budget = @ptrCast(@alignCast(ctx));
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
