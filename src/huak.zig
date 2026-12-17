//! Programmatic drawing API. Geometry and animation tracks are independent
//! of the native typesetter; the backend explicitly uses libtypst.
pub const core = @import("drawing/root.zig");
pub const Projection = @import("drawing/space/Projection.zig");
pub const language = @import("language/root.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const tooling = @import("tooling.zig");
pub const backend = @import("render/typst/scene.zig");
pub const render = @import("render/root.zig");
pub const Workers = @import("workers");
pub const animation = @import("animation/root.zig");
pub const sampling = @import("animation/sampling.zig");
pub const motion = @import("animation/motion.zig");
pub const evaluate = @import("animation/evaluate.zig");
pub const text = struct {
    pub const outline = @import("text/outline.zig");
};
pub const svg = struct {
    pub const animation = @import("render/svg/animation.zig");
};

test {
    _ = core;
    _ = backend;
    _ = @import("render/typst/pen.zig");
    _ = @import("render/pdf/mesh.zig");
    _ = @import("render/svg/mesh.zig");
    _ = @import("render/svg/raster.zig");
    _ = @import("render/svg/styles.zig");
    _ = render;
    _ = language;
    _ = diagnostics;
    _ = Workers;
    _ = animation;
    _ = sampling;
    _ = motion;
    _ = evaluate;
    _ = svg.animation;
}
