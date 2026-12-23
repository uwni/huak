//! Arithmetic independent of geometry, units and the language runtime.
pub const Bounds = @import("algebra/Bounds.zig");
pub const Ball = @import("algebra/Ball.zig");
pub const Budget = @import("algebra/Budget.zig");
pub const sturm = @import("algebra/sturm.zig");
pub const bezout = @import("algebra/bezout.zig");
pub const filtered_roots = @import("algebra/filtered_roots.zig");
pub const bernstein = @import("algebra/bernstein/root.zig");
pub const constrained = @import("algebra/bernstein/constrained.zig");
pub const DoubleDouble = @import("algebra/DoubleDouble.zig");
pub const Rational = @import("algebra/Rational.zig");
pub const quadratic = @import("algebra/quadratic.zig");
pub const Surd = quadratic.Real;
pub const RootValue = @import("algebra/RootValue.zig");
pub const power = @import("algebra/power.zig");

/// Debit a caller's cumulative work counter without wrapping or resetting
/// it on failure. Callers choose both the unit and the reported error.
/// The simultaneous allocation limit in Budget is independent of work.
pub fn takeWork(remaining: *usize, amount: usize) bool {
    if (amount > remaining.*) return false;
    remaining.* -= amount;
    return true;
}

test "work budgets are shared and never wrap on failure" {
    const t = @import("std").testing;
    var remaining: usize = 5;
    try t.expect(takeWork(&remaining, 3));
    try t.expect(!takeWork(&remaining, 3));
    try t.expectEqual(2, remaining);
    try t.expect(takeWork(&remaining, 2));
    try t.expect(takeWork(&remaining, 0));
    try t.expect(!takeWork(&remaining, 1));
}

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests/algebra/exact.zig");
}

// Order binary64 values by numerical value, counting -0 and +0 once.
// Shared with the Skia pathops adaptation (Google Inc., BSD, LICENSE).
pub fn orderedBits(value: f64) u64 {
    const bits: u64 = @bitCast(value);
    const sign_mask: u64 = 1 << 63;
    const magnitude = bits & ~sign_mask;
    return if (bits & sign_mask != 0) sign_mask - magnitude else sign_mask + magnitude;
}

pub fn fromOrderedBits(key: u64) f64 {
    const sign: u64 = 1 << 63;
    return @bitCast(if (key >= sign) key - sign else sign | (sign - key));
}
