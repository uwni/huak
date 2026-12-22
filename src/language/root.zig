//! Script compilation and native drawing execution.
pub const compiler = @import("compiler.zig");
pub const bytecode = @import("bytecode.zig");
pub const types = @import("types.zig");
pub const Machine = @import("Machine.zig");
pub const Runtime = @import("Runtime.zig");
pub const ColorFunction = @import("color_function.zig").ColorFunction;
pub const ColorGraph = @import("symbolic/color_graph.zig").ColorGraph;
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
    _ = @import("symbolic/color_test.zig");
    _ = @import("symbolic/color_graph_test.zig");
    _ = @import("symbolic/color_function_test.zig");
    _ = @import("symbolic/box_cover_test.zig");
    _ = @import("symbolic/field_test.zig");
    _ = @import("symbolic/field_regions_test.zig");
}
