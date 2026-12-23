//! Script compilation and native drawing execution.
pub const compiler = @import("compiler.zig");
pub const bytecode = @import("bytecode.zig");
pub const types = @import("types.zig");
pub const Machine = @import("Machine.zig");
pub const Runtime = @import("Runtime.zig");
pub const ColorFunction = @import("color/function.zig").ColorFunction;
pub const ColorGraph = @import("color/graph.zig").ColorGraph;
pub const OutputBatch = @import("OutputBatch.zig");
pub const tasks = @import("tasks.zig");

test {
    _ = bytecode;
    _ = types;
    _ = @import("data.zig");
    _ = compiler;
    _ = Machine;
    _ = Runtime;
    _ = tasks;
    _ = @import("optimizer.zig");
    _ = @import("symbolic/interpreter.zig");
    _ = @import("tests/symbolic/boolean.zig");
    _ = @import("tests/symbolic/blocks.zig");
    _ = @import("tests/symbolic/block_parameters.zig");
    _ = @import("tests/color/formula.zig");
    _ = @import("tests/color/color.zig");
    _ = @import("tests/color/graph.zig");
    _ = @import("tests/color/function.zig");
    _ = @import("tests/color/box_cover.zig");
    _ = @import("tests/color/field.zig");
    _ = @import("tests/color/field_regions.zig");
}
