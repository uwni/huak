//! Upper bounds on the first two absolute derivatives of a channel on
//! one normalized stop interval. All factors in premultiplied source-over
//! are in [0,1], including the complement of alpha. The product rule thus
//! needs no coefficient array and works at any polynomial degree.
const D = @This();
degree: usize = 0,
first: f64 = 0,
second: f64 = 0,

pub fn setConstant(out: *D, _: f64) void {
    out.* = .{};
}
pub fn setLinear(out: *D, start: f64, end: f64) void {
    out.* = .{ .degree = 1, .first = @abs(end - start) };
}
pub fn scaleInto(x: *const D, k: f64, out: *D) void {
    out.* = .{ .degree = x.degree, .first = k * x.first, .second = k * x.second };
}
pub fn complementInto(x: *const D, out: *D) void {
    out.* = x.*;
}
pub fn addInto(x: *const D, y: *const D, out: *D) void {
    out.* = .{ .degree = @max(x.degree, y.degree), .first = x.first + y.first, .second = x.second + y.second };
}
pub fn mulInto(x: *const D, y: *const D, out: *D) void {
    out.* = .{ .degree = x.degree + y.degree, .first = x.first + y.first, .second = x.second + y.second + 2 * x.first * y.first };
}
