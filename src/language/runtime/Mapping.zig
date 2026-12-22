//! Synchronous point-function bridge. Curve reconstruction stays in drawing;
//! script execution, limits and diagnostics stay in the existing VM.
const geometry = @import("../../drawing/geometry.zig");
const Machine = @import("../Machine.zig");
const types = @import("../types.zig");

const Mapping = @This();

machine: *Machine,
function: types.Value,
context: ?types.Value,

pub fn point(self: Mapping, input: geometry.Point) !geometry.Point {
    return self.project(.{ .vec2 = types.Vec2.fromPoint(input) });
}

fn call(self: Mapping, f: types.Value, input: types.Value) !types.Value {
    const args = [_]types.Value{ input, self.context orelse .unit };
    return self.machine.invokeFunction(f, args[0..if (self.context != null) @as(usize, 2) else 1]);
}

fn project(self: Mapping, input: types.Value) !geometry.Point {
    const result = try self.call(self.function, input);
    if (result != .vec2) return error.PointMappingMustReturnVec2;
    return result.vec2.nativePoint();
}

pub const Parametric = struct {
    mapping: Mapping,
    argument: types.Value,

    pub fn parameter(self: Parametric, input: geometry.Point) !f64 {
        return @import("conversions.zig").numeric(try self.mapping.call(self.argument, .{ .vec2 = types.Vec2.fromPoint(input) }));
    }

    pub fn point(self: Parametric, t: f64) !geometry.Point {
        return self.mapping.project(.{ .number = t });
    }
};
