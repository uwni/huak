//! Bound the aggregate live storage of an optional identity proof,
//! including big integers, arena slack and all intermediate polynomials.
//! A refused proof can fall back to interpolation. A real OOM propagates.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Budget = @import("../algebra.zig").Budget;

pub const max_coefficients = @import("../outline.zig").max_items;

pub fn prove(gpa: Allocator, comptime function: anytype, args: anytype) !bool {
    var budget = Budget{ .child = gpa, .remaining = max_coefficients * @sizeOf(@import("../algebra.zig").Rational) };
    var scratch = std.heap.ArenaAllocator.init(budget.allocator());
    defer scratch.deinit();
    return @call(.auto, function, .{&scratch} ++ args) catch |err| switch (err) {
        error.CoefficientLimit => false,
        error.OutOfMemory => if (budget.exhausted) false else return err,
        else => return err,
    };
}

test "optional proof declines grid or storage limits but propagates allocator failure" {
    const probe = struct {
        fn check(scratch: *std.heap.ArenaAllocator, count: usize) !bool {
            const P = @import("../algebra.zig").power.Polynomial(max_coefficients);
            _ = try P.init(scratch.allocator(), count, 1);
            return true;
        }
    };
    const t = std.testing;
    try t.expect(try prove(t.allocator, probe.check, .{1}));
    try t.expect(!try prove(t.allocator, probe.check, .{max_coefficients + 1}));
    // A full grid leaves no room for arena metadata or rational limbs.
    try t.expect(!try prove(t.allocator, probe.check, .{max_coefficients}));
    try t.expectError(error.OutOfMemory, prove(t.failing_allocator, probe.check, .{1}));
    try t.expectError(error.InvalidShape, prove(t.allocator, probe.check, .{0}));
}
