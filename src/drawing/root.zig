//! Rendering-independent mathematical drawing core. No dynamic library needed.
pub const geometry = @import("geometry.zig");
pub const algebra = @import("algebra.zig");
pub const expr = @import("expr.zig");
pub const style = @import("style.zig");
pub const subdivision = @import("subdivision.zig");
pub const Storage = @import("Storage.zig");
pub const Path = @import("path/Path.zig");
pub const path_construct = @import("path/construct.zig");
pub const path_fillet = @import("path/fillet.zig");
pub const Measure = @import("path/Measure.zig");
pub const transform = @import("transform/root.zig");
pub const crossings = @import("path/crossings.zig");
pub const Lift = @import("path/Lift.zig");
pub const Visibility = @import("Visibility.zig");
pub const region = @import("region/root.zig");
pub const implicit = @import("implicit.zig");
pub const solver = @import("solver.zig");
pub const hobby = @import("path/hobby.zig");
pub const DisplayList = @import("DisplayList.zig");
pub const Scene = @import("Scene.zig");
pub const outline = @import("outline.zig");
pub const transparency = @import("transparency.zig");
pub const field = @import("field.zig");
pub const patches = @import("patches.zig");
pub const conic = @import("conic.zig");
pub const color_patches = @import("color_patches.zig");
pub const enclosure = @import("enclosure.zig");
pub const units = @import("units.zig");
pub const pen = @import("pen/root.zig");
pub const space = struct {
    pub const Projection = @import("space/projection.zig");
    pub const Model = @import("space/Model.zig");
    pub const linework = @import("space/linework.zig");
    pub const shading = @import("space/shading.zig");
};

test {
    @import("std").testing.refAllDecls(@This());
    @import("std").testing.refAllDecls(space);
}
