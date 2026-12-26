//! Real source -> bytecode -> VM -> geometry/native typography integration.

test {
    _ = @import("language/animation.zig");
    _ = @import("language/animation_snapshots.zig");
    _ = @import("language/comprehensions.zig");
    _ = @import("language/constant_propagation.zig");
    _ = @import("language/drawing_blocks.zig");
    _ = @import("language/mixfix.zig");
    _ = @import("language/mixfix_templates.zig");
    _ = @import("language/modules.zig");
    _ = @import("language/paints.zig");
    _ = @import("language/paints_ramp.zig");
    _ = @import("language/paints_field.zig");
    _ = @import("language/path_construction.zig");
    _ = @import("language/path_operations.zig");
    _ = @import("language/pictures.zig");
    _ = @import("language/runtime.zig");
    _ = @import("language/scoped_imports.zig");
    _ = @import("language/transforms.zig");
    _ = @import("language/typst_blocks.zig");
    _ = @import("language/typst_metrics.zig");
    _ = @import("language/typst_modules.zig");
    _ = @import("language/typst_reads.zig");
    _ = @import("language/typst_show.zig");
}
