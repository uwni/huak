//! Builtins over plain values: the prelude, and the math, color and solver
//! namespaces. Each table is named after its namespace; see `../builtin.zig`.

/// Outside every namespace: diagnostics, conversions, vectors, dictionary
/// operations and copies.
pub const prelude = .{
    .print = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .unit, .doc = "Print a value to standard error." },
    .panic = .{ .implicit = true, .args = .{ .message = .string }, .minimum = 1, .result = .unit, .doc = "Abort script execution with an error message." },
    .len = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .int, .doc = "Return the number of items in a list, keys in a dict, or bytes in a string." },
    .to_int = .{ .implicit = true, .name = "int", .args = .{ .value = .any }, .minimum = 1, .result = .int, .doc = "Convert a number, boolean, or numeric string to a 64-bit integer." },
    .to_number = .{ .implicit = true, .name = "float", .args = .{ .value = .any }, .minimum = 1, .result = .number, .doc = "Convert a number or numeric string to a dimensionless 64-bit float." },
    .to_string = .{ .implicit = true, .name = "str", .args = .{ .value = .any }, .minimum = 1, .result = .string, .doc = "Format any value as a string." },
    .vec2 = .{ .implicit = true, .args = .{ .x = .scalar, .y = .scalar }, .minimum = 2, .result = .vec2, .doc = "Construct a 2D vector with matching dimensions." },
    .vec3 = .{ .implicit = true, .args = .{ .x = .scalar, .y = .scalar, .z = .scalar }, .minimum = 3, .result = .vec3, .doc = "Construct a 3D vector with matching dimensions." },
    .dict_contains = .{ .implicit = true, .args = .{ .dictionary = .dict, .key = .string }, .minimum = 2, .result = .boolean, .doc = "Return whether a dictionary contains the given key." },
    .dict_remove = .{ .implicit = true, .args = .{ .dictionary = .dict, .key = .string }, .minimum = 2, .result = .boolean, .doc = "Remove a key from a dictionary in place, returning whether it existed." },
    .dict_keys = .{ .name = "keys", .implicit = true, .args = .{ .dictionary = .dict }, .minimum = 1, .result = .list, .doc = "Return a new list of a dictionary's keys in insertion order." },
    .copy = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .any, .doc = "Create an independent shallow copy of a list, dict, or struct." },
    .same_ref = .{ .implicit = true, .args = .{ .left = .any, .right = .any }, .minimum = 2, .result = .boolean, .doc = "Return whether two reference values (list, dict, or struct) refer to the same instance." },
    .typeof = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .string, .doc = "Return the runtime type name of a value." },
};

pub const math = .{
    .sin = .{ .args = .{ .angle = .angle }, .minimum = 1, .result = .number },
    .cos = .{ .args = .{ .angle = .angle }, .minimum = 1, .result = .number },
    .tan = .{ .args = .{ .angle = .angle }, .minimum = 1, .result = .number },
    .sqrt = .{ .args = .{ .value = .scalar }, .minimum = 1, .result = .scalar },
    .log = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .log10 = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .abs = .{ .args = .{ .value = .scalar }, .minimum = 1, .result = .scalar },
    .floor = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .ceil = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .round = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .min = .{ .args = .{ .a = .scalar, .b = .scalar }, .minimum = 2, .result = .scalar },
    .max = .{ .args = .{ .a = .scalar, .b = .scalar }, .minimum = 2, .result = .scalar },
    .pow = .{ .args = .{ .base = .scalar, .exponent = .number }, .minimum = 2, .result = .scalar },
    .atan2 = .{ .args = .{ .y = .scalar, .x = .scalar }, .minimum = 2, .result = .angle },
    .seed = .{ .args = .{ .value = .int }, .minimum = 1, .result = .unit },
    .random = .{ .args = .{}, .minimum = 0, .result = .number },
    .randint = .{ .args = .{ .min = .int, .max = .int }, .minimum = 2, .result = .int },
    .randn = .{ .args = .{}, .minimum = 0, .result = .number },
    .gamma = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .lgamma = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .beta = .{ .args = .{ .a = .number, .b = .number }, .minimum = 2, .result = .number },
    .erf = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .erfc = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number },
    .dot = .{ .args = .{ .a = .vector, .b = .vector }, .minimum = 2, .result = .scalar },
    .norm = .{ .args = .{ .value = .vector }, .minimum = 1, .result = .scalar },
    .unit = .{ .args = .{ .value = .vector }, .minimum = 1, .result = .any },
    .lerp = .{ .args = .{ .a = .vector, .b = .vector, .t = .number }, .minimum = 3, .result = .any },
};

pub const color = .{
    .hex = .{ .args = .{ .value = .string }, .minimum = 1, .result = .color },
    .rgb = .{ .args = .{ .red = .number, .green = .number, .blue = .number, .alpha = .number }, .minimum = 3, .result = .color },
    .hsl = .{ .args = .{ .hue = .angle, .saturation = .number, .lightness = .number, .alpha = .number }, .minimum = 3, .result = .color },
    .hsv = .{ .args = .{ .hue = .angle, .saturation = .number, .value = .number, .alpha = .number }, .minimum = 3, .result = .color },
    .oklab = .{ .args = .{ .lightness = .number, .a = .number, .b = .number, .alpha = .number }, .minimum = 3, .result = .color },
    .oklch = .{ .args = .{ .lightness = .number, .chroma = .number, .hue = .angle, .alpha = .number }, .minimum = 3, .result = .color },
    .mix = .{ .args = .{ .a = .color, .b = .color, .t = .number }, .named = .{ .space = .string }, .minimum = 3, .result = .color },
    .sample = .{ .args = .{ .colors = .any, .value = .number }, .named = .{ .levels = .list, .space = .string }, .minimum = 2, .result = .color },
};

pub const expr = .{
    .expr_partition = .{ .name = "partition", .args = .{ .f = .function, .low = .number, .high = .number }, .named = .{ .ymin = .number, .ymax = .number }, .minimum = 3, .result = .dict },
    .expr_solve = .{ .name = "solve", .args = .{ .f = .function, .low = .number, .high = .number }, .minimum = 3, .result = .dict },
    .expr_roots = .{ .name = "roots", .args = .{ .f = .function, .low = .number, .high = .number }, .minimum = 3, .result = .dict },
    .expr_symbol = .{ .name = "symbol", .args = .{}, .minimum = 0, .result = .expr },
    .expr_equal = .{ .name = "equal", .args = .{ .left = .any, .right = .any }, .named = .{ .target = .solver }, .minimum = 2, .result = .any },
};

pub const solver = .{
    .solver = .{ .implicit = true, .args = .{}, .minimum = 0, .result = .solver },
    .unknown = .{ .args = .{ .solver = .solver }, .minimum = 1, .result = .variable },
    .equation = .{ .args = .{ .solver = .solver, .left = .any, .right = .any }, .minimum = 3, .result = .unit },
    .solve = .{ .args = .{ .solver = .solver }, .minimum = 1, .result = .solution },
    .value = .{ .args = .{ .solution = .solution, .variable = .variable }, .minimum = 2, .result = .number },
};
