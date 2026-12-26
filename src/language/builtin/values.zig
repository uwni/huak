//! Builtins over plain values: the prelude, and the math, color and solver
//! namespaces. Each table is named after its namespace; see `../builtin.zig`.

/// Outside every namespace: diagnostics, conversions, vectors, dictionary
/// operations and copies.
pub const prelude = .{
    .print = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .unit, .doc = "Write a line to the host’s output stream. The CLI uses stdout for `run` and stderr for `watch --json`." },
    .panic = .{ .implicit = true, .args = .{ .message = .string }, .minimum = 1, .result = .unit, .doc = "Stop the script and report `message` as an error." },
    .len = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .int, .doc = "Count list elements, dictionary keys, Unicode code points in a string or drawable path segments. A pen-up move adds no segment." },
    .to_int = .{ .implicit = true, .name = "int", .args = .{ .value = .any }, .minimum = 1, .result = .int, .doc = "Convert an integer, float or decimal integer string to a signed 64-bit integer. Floats truncate toward zero. Booleans are rejected." },
    .to_number = .{ .implicit = true, .name = "float", .args = .{ .value = .any }, .minimum = 1, .result = .number, .doc = "Convert a dimensionless number or numeric string to a double-precision float." },
    .to_string = .{ .implicit = true, .name = "str", .args = .{ .value = .any }, .minimum = 1, .result = .string, .doc = "Format a value as text using the same representation as `print`." },
    .vec2 = .{ .implicit = true, .args = .{ .x = .scalar, .y = .scalar }, .minimum = 2, .result = .vec2, .doc = "Construct a pair with matching physical dimensions. Equivalent to `(x, y)`." },
    .vec3 = .{ .implicit = true, .args = .{ .x = .scalar, .y = .scalar, .z = .scalar }, .minimum = 3, .result = .vec3, .doc = "Construct a triple with matching physical dimensions. Equivalent to `(x, y, z)`." },
    .dict_contains = .{ .implicit = true, .args = .{ .dictionary = .dict, .key = .string }, .minimum = 2, .result = .boolean, .doc = "Test whether `key` exists, even if its value is `none`." },
    .dict_remove = .{ .implicit = true, .args = .{ .dictionary = .dict, .key = .string }, .minimum = 2, .result = .boolean, .doc = "Delete `key` in place and return whether it existed." },
    .dict_keys = .{ .name = "keys", .implicit = true, .args = .{ .dictionary = .dict }, .minimum = 1, .result = .list, .doc = "Return a fresh list of keys in insertion order." },
    .copy = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .any, .doc = "Shallow-copy a list, dictionary or struct, sharing nested values. For a static object or picture, copy the local subtree independently. Use `object.snapshot` to preserve placement in world coordinates." },
    .same_ref = .{ .implicit = true, .args = .{ .left = .any, .right = .any }, .minimum = 2, .result = .boolean, .doc = "Test whether two lists, dictionaries or structs are the same instance. Equal contents alone do not imply identity." },
    .typeof = .{ .implicit = true, .args = .{ .value = .any }, .minimum = 1, .result = .string, .doc = "Return the runtime type name as a string." },
};

pub const math = .{
    .sin = .{ .args = .{ .angle = .angle }, .minimum = 1, .result = .number, .doc = "Sine of an angle. For example, `math.sin(90deg)` is 1." },
    .cos = .{ .args = .{ .angle = .angle }, .minimum = 1, .result = .number, .doc = "Cosine of an angle, the horizontal component of a unit direction." },
    .tan = .{ .args = .{ .angle = .angle }, .minimum = 1, .result = .number, .doc = "Tangent of an angle. Values near odd multiples of 90 degrees are sensitive to rounding." },
    .sqrt = .{ .args = .{ .value = .scalar }, .minimum = 1, .result = .scalar, .doc = "Take the square root of a nonnegative scalar. Unit exponents must be even, so the square root of an area is a length." },
    .log = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Natural logarithm of a positive dimensionless value." },
    .log10 = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Base-10 logarithm of a positive dimensionless value." },
    .abs = .{ .args = .{ .value = .scalar }, .minimum = 1, .result = .scalar, .doc = "Return the magnitude of a scalar, preserving its units." },
    .floor = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Round down to the greatest integer no larger than the argument. The result is a float." },
    .ceil = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Round up to the least integer no smaller than the argument. The result is a float." },
    .round = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Round to the nearest integer, breaking ties away from zero. To round a length to millimeters use `math.round(d / 1mm) * 1mm`." },
    .min = .{ .args = .{ .a = .scalar, .b = .scalar }, .minimum = 2, .result = .scalar, .doc = "Select the smaller of two scalars with compatible dimensions. Ties keep `a`." },
    .max = .{ .args = .{ .a = .scalar, .b = .scalar }, .minimum = 2, .result = .scalar, .doc = "Select the larger of two scalars with compatible dimensions. Ties keep `a`." },
    .pow = .{ .args = .{ .base = .scalar, .exponent = .number }, .minimum = 2, .result = .scalar, .doc = "Raise `base` to a power. A dimensional base requires an integer exponent, which also multiplies the unit exponents." },
    .atan2 = .{ .args = .{ .y = .scalar, .x = .scalar }, .minimum = 2, .result = .angle, .doc = "Signed angle from the positive x-axis to `(x, y)`. Pass `y` first and give both coordinates compatible units." },
    .seed = .{ .args = .{ .value = .int }, .minimum = 1, .result = .unit, .doc = "Restart the random sequence from the bit pattern of a signed 64-bit integer. Reuse a seed to reproduce a drawing." },
    .random = .{ .args = .{}, .minimum = 0, .result = .number, .doc = "Draw a uniform float from `[0, 1)`." },
    .randint = .{ .args = .{ .min = .int, .max = .int }, .minimum = 2, .result = .int, .doc = "Draw a uniform integer including both endpoints. Requires `min <= max`." },
    .randn = .{ .args = .{}, .minimum = 0, .result = .number, .doc = "Draw a normal variate with mean zero and standard deviation one. Scale it before adding the desired mean." },
    .gamma = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Evaluate the Euler gamma function. Nonpositive integers are poles." },
    .lgamma = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Compute the natural logarithm of the absolute gamma function directly, avoiding overflow in intermediate gamma values. Poles raise an error." },
    .beta = .{ .args = .{ .a = .number, .b = .number }, .minimum = 2, .result = .number, .doc = "Evaluate the Euler beta function for two strictly positive arguments." },
    .erf = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Evaluate the Gaussian error function. The result is odd and approaches 1 for large positive inputs." },
    .erfc = .{ .args = .{ .value = .number }, .minimum = 1, .result = .number, .doc = "Evaluate the complementary error function directly to retain precision in the small positive tail." },
    .dot = .{ .args = .{ .a = .vector, .b = .vector }, .minimum = 2, .result = .scalar, .doc = "Dot product of two vectors of the same size. Their units multiply, so two length vectors give an area." },
    .norm = .{ .args = .{ .value = .vector }, .minimum = 1, .result = .scalar, .doc = "Euclidean length of a vector, in its component units." },
    .unit = .{ .args = .{ .value = .vector }, .minimum = 1, .result = .any, .doc = "Normalize a nonzero vector to a dimensionless direction of length one." },
    .lerp = .{ .args = .{ .a = .vector, .b = .vector, .t = .number }, .minimum = 3, .result = .any, .doc = "Compute `a + (b - a) * t` for compatible vectors. Values outside `[0, 1]` extrapolate." },
};

pub const color = .{
    .hex = .{ .args = .{ .value = .string }, .minimum = 1, .result = .color, .doc = "Parse RGB, RGBA, RRGGBB or RRGGBBAA hex digits with an optional leading `#`. The last component, when present, is alpha." },
    .rgb = .{ .args = .{ .red = .number, .green = .number, .blue = .number, .alpha = .number }, .minimum = 3, .result = .color, .doc = "Construct an sRGB color. Channels and alpha lie in `[0, 1]`. Omitted alpha is 1." },
    .hsl = .{ .args = .{ .hue = .angle, .saturation = .number, .lightness = .number, .alpha = .number }, .minimum = 3, .result = .color, .doc = "Combine a hue angle with saturation and lightness in `[0, 1]`. Lightness 0 gives black and 1 gives white. Alpha defaults to 1." },
    .hsv = .{ .args = .{ .hue = .angle, .saturation = .number, .value = .number, .alpha = .number }, .minimum = 3, .result = .color, .doc = "Combine a hue angle with saturation and value in `[0, 1]`. Value 0 gives black. Alpha defaults to 1." },
    .oklab = .{ .args = .{ .lightness = .number, .a = .number, .b = .number, .alpha = .number }, .minimum = 3, .result = .color, .doc = "Convert Oklab lightness in `[0, 1]` and signed opponent coordinates to sRGB, clipping out-of-gamut channels. Alpha defaults to 1." },
    .oklch = .{ .args = .{ .lightness = .number, .chroma = .number, .hue = .angle, .alpha = .number }, .minimum = 3, .result = .color, .doc = "Convert lightness in `[0, 1]`, nonnegative chroma and a hue angle to sRGB. Alpha defaults to 1." },
    .mix = .{ .args = .{ .a = .color, .b = .color, .t = .number }, .named = .{ .space = .string }, .minimum = 3, .result = .color, .doc = "Interpolate from `a` to `b` for `t` in `[0, 1]`. Use `\"rgb\"` (default) or `\"oklab\"`. Both modes interpolate alpha separately." ++ @import("examples.zig").mix },
    .sample = .{ .args = .{ .colors = .any, .value = .number }, .named = .{ .levels = .list, .space = .string }, .minimum = 2, .result = .color, .doc = "Interpolate a nonempty color list at uniformly spaced stops on `[0, 1]` or at matching, strictly increasing `levels`. Values outside the range keep the nearest end color. For a linear, radial or path gradient, supply its scalar coordinate and omit both options. Spatial gradients use a normalized coordinate." ++ @import("examples.zig").sample },
};

pub const expr = .{
    .expr_partition = .{ .name = "partition", .args = .{ .f = .function, .low = .number, .high = .number }, .named = .{ .ymin = .number, .ymax = .number }, .minimum = 3, .result = .dict, .doc = "Split a numeric function on a finite interval, optionally supplying `ymin` and `ymax` together. Read `status` before `pieces`. A `partial` result has known breaks but still needs curve evaluation. Pieces report endpoint inclusion, one-sided values and joins." },
    .expr_solve = .{ .name = "solve", .args = .{ .f = .function, .low = .number, .high = .number }, .minimum = 3, .result = .dict, .doc = "Find the ordered intervals where a one-argument Boolean function holds for representable floating-point inputs. Only an empty `intervals` with `status == \"complete\"` proves there are no solutions." },
    .expr_roots = .{ .name = "roots", .args = .{ .f = .function, .low = .number, .high = .number }, .minimum = 3, .result = .dict, .doc = "Isolate distinct real roots of a polynomial of degree at most 12. Check `status` before using `intervals`. A `point` is exact, a `bracket` lies between adjacent floats and an `interval` denotes an identically zero polynomial." },
    .expr_symbol = .{ .name = "symbol", .args = .{}, .minimum = 0, .result = .expr, .doc = "Create a fresh dimensionless symbolic variable. Reuse the same value for repeated occurrences in a polynomial." },
    .expr_equal = .{ .name = "equal", .args = .{ .left = .any, .right = .any }, .named = .{ .target = .solver }, .minimum = 2, .result = .any, .doc = "Compare ordinary values, form a relation for symbolic expressions or add a linear equation to `target` for solver variables. Linear and symbolic operands cannot be mixed." },
};

pub const solver = .{
    .solver = .{ .implicit = true, .args = .{}, .minimum = 0, .result = .solver, .doc = "Create an empty linear system. Keep the handle to allocate unknowns, add equations and solve them together." },
    .unknown = .{ .args = .{ .solver = .solver }, .minimum = 1, .result = .variable, .doc = "Allocate a new scalar variable owned by this solver. Use variables from one system in each equation." },
    .equation = .{ .args = .{ .solver = .solver, .left = .any, .right = .any }, .minimum = 3, .result = .unit, .doc = "Add the linear constraint that `left` and `right` are equal. This also records a row when both sides are constants." },
    .solve = .{ .args = .{ .solver = .solver }, .minimum = 1, .result = .solution, .doc = "Solve the accumulated linear equations and return a solution for use with `solver.value`. Inspect the solution’s `status` and `rank` before reading values." },
    .value = .{ .args = .{ .solution = .solution, .variable = .variable }, .minimum = 2, .result = .number, .doc = "Read a variable from a solution of its own system. An inconsistent system or an undetermined variable raises an error." },
};
