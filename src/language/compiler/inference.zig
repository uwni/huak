//! Refine the declared result while each argument's lexical environment
//! and narrowing are still current. This accumulator lives for one call.
const builtin = @import("../builtin.zig");
const Type = @import("../bytecode.zig").Type;

pub const Result = struct {
    id: builtin.Id,
    kind: Type,
    first: Type = .any,
    callbacks: builtin.Callbacks,
    invokes_script: bool = false,

    pub fn init(signature: builtin.Signature) Result {
        return .{ .id = signature.id, .kind = signature.result, .callbacks = .of(signature.id) };
    }

    /// Slots are formal indices. Only explicit actuals contribute facts.
    /// Positional slots arrive in order even when named arguments follow.
    pub fn observe(self: *Result, slot: usize, actual: Type) void {
        if (self.callbacks.mayInvoke(slot, actual)) self.invokes_script = true;
        switch (self.id) {
            .copy, .reverse, .closed => self.kind = actual,
            .unit, .lerp, .apply => if (self.kind.is(.any) and actual.isVector()) {
                self.kind = actual;
            },
            .rectangle, .circle, .ellipse, .arc, .bezier, .path => {
                if (self.kind.is(.path_or_shape)) self.kind = curveType(actual) orelse return;
            },
            .joined, .region_union, .region_intersection, .region_difference => {
                if (slot == 0) self.first = actual;
                if (slot == 1) {
                    if (self.first.is(.shape) or actual.is(.shape)) self.kind = .shape;
                    if (self.first.is(.path) and actual.is(.path)) self.kind = .path;
                }
            },
            else => {},
        }
    }
};

pub fn curveType(point: Type) ?Type {
    return if (point.is(.vec2)) .path else if (point.is(.vec3)) .shape else null;
}
