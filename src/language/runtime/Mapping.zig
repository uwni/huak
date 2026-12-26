//! Synchronous point-function bridge. Curve reconstruction stays in drawing;
//! script execution, limits and diagnostics stay in the existing VM.
const geometry = @import("drawing").geometry;
const Machine = @import("../Machine.zig");
const types = @import("../types.zig");

const Mapping = @This();

callback: Machine.Callback,

pub fn point(self: Mapping, input: geometry.Point) !geometry.Point {
    return self.project(.{ .vec2 = types.Vec2.fromPoint(input) });
}

fn project(self: Mapping, input: types.Value) !geometry.Point {
    const result = try self.callback.invoke(&.{input});
    if (result != .vec2) return error.PointMappingMustReturnVec2;
    return result.vec2.nativePoint();
}

pub const Parametric = struct {
    mapping: Mapping,
    argument: Machine.Callback,

    pub fn parameter(self: Parametric, input: geometry.Point) !f64 {
        return @import("conversions.zig").numeric(try self.argument.invoke(&.{.{ .vec2 = types.Vec2.fromPoint(input) }}));
    }

    pub fn point(self: Parametric, t: f64) !geometry.Point {
        return self.mapping.project(.{ .number = t });
    }
};
