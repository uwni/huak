//! Physical quantities independent of the language, renderer and native ABI.
//! Length magnitudes are millimetres; angular magnitudes are radians.
const std = @import("std");

pub const Error = error{ DimensionMismatch, DimensionOverflow, DivisionByZero, NonFinite, InvalidPower, InvalidQuantity };
pub const Dimension = struct {
    length: i8 = 0,
    angle: i8 = 0,
    pub const scalar: Dimension = .{};
    pub const distance: Dimension = .{ .length = 1 };
    pub const rotation: Dimension = .{ .angle = 1 };
    pub fn eql(a: Dimension, b: Dimension) bool {
        return a.length == b.length and a.angle == b.angle;
    }
    pub fn combine(a: Dimension, b: Dimension, subtract: bool) error{DimensionOverflow}!Dimension {
        const sign: i16 = if (subtract) -1 else 1;
        return .{
            .length = std.math.cast(i8, @as(i16, a.length) + sign * @as(i16, b.length)) orelse return error.DimensionOverflow,
            .angle = std.math.cast(i8, @as(i16, a.angle) + sign * @as(i16, b.angle)) orelse return error.DimensionOverflow,
        };
    }
    pub fn powered(self: Dimension, exponent: i64) Error!Dimension {
        const length = @mulWithOverflow(@as(i64, self.length), exponent);
        const angle = @mulWithOverflow(@as(i64, self.angle), exponent);
        if (length[1] != 0 or angle[1] != 0) return error.DimensionOverflow;
        return .{
            .length = std.math.cast(i8, length[0]) orelse return error.DimensionOverflow,
            .angle = std.math.cast(i8, angle[0]) orelse return error.DimensionOverflow,
        };
    }

    pub fn poweredByNumber(self: Dimension, exponent: f64) Error!Dimension {
        if (!std.math.isFinite(exponent)) return error.NonFinite;
        return self.poweredByFinite(exponent);
    }

    fn poweredByFinite(self: Dimension, exponent: f64) Error!Dimension {
        if (exponent != @trunc(exponent) or exponent < -0x1p63 or exponent >= 0x1p63) return error.InvalidPower;
        return self.powered(@intFromFloat(exponent));
    }
};
pub const Quantity = struct {
    value: f64,
    dimension: Dimension = .scalar,
    pub fn checked(self: Quantity) error{NonFinite}!Quantity {
        if (!std.math.isFinite(self.value)) return error.NonFinite;
        return self;
    }
    pub fn negate(self: Quantity) Quantity {
        return .{ .value = -self.value, .dimension = self.dimension };
    }
};
pub const Unit = enum { mm, cm, m, in, pt, bp, texpt, rad, deg, turn };
pub fn unitNamed(name: []const u8) ?Unit {
    return std.meta.stringToEnum(Unit, name);
}
fn unitDimension(unit: Unit) Dimension {
    return switch (unit) {
        .rad, .deg, .turn => .rotation,
        else => .distance,
    };
}
pub const points_per_inch = 72.0;
const mm_per_inch = 25.4;

fn unitScale(unit: Unit) f64 {
    return switch (unit) {
        .mm => 1,
        .cm => 10,
        .m => 1000,
        .in => mm_per_inch,
        .pt, .bp => mm_per_inch / points_per_inch,
        .texpt => mm_per_inch / 72.27,
        .rad => 1,
        .deg => std.math.pi / 180.0,
        .turn => std.math.tau,
    };
}
pub fn applyUnit(value: f64, unit: Unit) Error!Quantity {
    return (Quantity{ .value = value * unitScale(unit), .dimension = unitDimension(unit) }).checked();
}
pub fn fromPoints(points: f64) Quantity {
    return .{ .value = points * (mm_per_inch / points_per_inch), .dimension = .distance };
}
pub fn toPoints(value: Quantity) Error!f64 {
    if (!value.dimension.eql(.distance)) return error.DimensionMismatch;
    return finite(value.value * (points_per_inch / mm_per_inch));
}
pub const Arithmetic = enum {
    add,
    subtract,
    multiply,
    divide,
    remainder,
    power,

    /// A dimensioned base raised to an unknown power has no static
    /// dimension. Check the exponent's value at evaluation time.
    pub fn resultDimension(op: Arithmetic, a: Dimension, b: Dimension) error{ DimensionMismatch, DimensionOverflow }!?Dimension {
        switch (op) {
            .add, .subtract, .remainder => {
                if (!a.eql(b)) return error.DimensionMismatch;
                return a;
            },
            .multiply, .divide => return try a.combine(b, op == .divide),
            .power => {
                if (!b.eql(.scalar)) return error.DimensionMismatch;
                return if (a.eql(.scalar)) Dimension.scalar else null;
            },
        }
    }

    pub fn scalar(op: Arithmetic, a: f64, b: f64) error{ NonFinite, DivisionByZero }!f64 {
        if (!std.math.isFinite(a) or !std.math.isFinite(b)) return error.NonFinite;
        return op.applyFinite(a, b);
    }

    /// The operands already crossed a finite-value boundary. The operation
    /// must still check its domain and the newly produced magnitude.
    pub fn applyFinite(op: Arithmetic, a: f64, b: f64) error{ NonFinite, DivisionByZero }!f64 {
        if ((op == .divide or op == .remainder) and b == 0) return error.DivisionByZero;
        const result = switch (op) {
            .add => a + b,
            .subtract => a - b,
            .multiply => a * b,
            .divide => a / b,
            .remainder => @rem(a, b),
            .power => std.math.pow(f64, a, b),
        };
        if (!std.math.isFinite(result)) return error.NonFinite;
        return result;
    }
};

pub fn arithmetic(op: Arithmetic, a: Quantity, b: Quantity) Error!Quantity {
    _ = try a.checked();
    _ = try b.checked();
    return arithmeticFinite(op, a, b, null);
}

/// A supplied dimension is the result of resultDimension for these
/// operands and operation. Dynamic powers still use the exponent value.
pub fn arithmeticFinite(op: Arithmetic, a: Quantity, b: Quantity, known: ?Dimension) Error!Quantity {
    if (op == .divide and b.value == 0) return error.DivisionByZero;
    const dimension = known orelse (try op.resultDimension(a.dimension, b.dimension) orelse try a.dimension.poweredByFinite(b.value));
    if (op == .power and a.value == 0 and b.value < 0) return error.DivisionByZero;
    return .{ .value = try op.applyFinite(a.value, b.value), .dimension = dimension };
}

/// Numeric and symbolic operations use the same dimension rules. An
/// unqualified argument to a trigonometric function is in radians.
pub const Unary = enum {
    negate,
    sin,
    cos,
    abs,
    sqrt,
    log,
    log10,
    floor,
    ceil,
    round,

    pub fn resultDimension(op: Unary, d: Dimension) Error!Dimension {
        return switch (op) {
            .negate, .abs => d,
            .log, .log10, .floor, .ceil, .round => if (d.eql(.scalar)) .scalar else error.DimensionMismatch,
            .sin, .cos => if (d.eql(.rotation) or d.eql(.scalar)) .scalar else error.DimensionMismatch,
            .sqrt => blk: {
                if (@rem(d.length, 2) != 0 or @rem(d.angle, 2) != 0) return error.InvalidPower;
                break :blk .{ .length = @divExact(d.length, 2), .angle = @divExact(d.angle, 2) };
            },
        };
    }

    pub fn scalar(op: Unary, x: f64) error{NonFinite}!f64 {
        if (!std.math.isFinite(x)) return error.NonFinite;
        return op.applyFinite(x);
    }

    pub fn applyFinite(op: Unary, x: f64) error{NonFinite}!f64 {
        const y = switch (op) {
            .negate => -x,
            .abs => @abs(x),
            .sqrt => @sqrt(x),
            .log => @log(x),
            .log10 => @log10(x),
            .floor => @floor(x),
            .ceil => @ceil(x),
            .round => @round(x),
            .sin => @sin(x),
            .cos => @cos(x),
        };
        return if (std.math.isFinite(y)) y else error.NonFinite;
    }

    pub fn apply(op: Unary, input: Quantity) Error!Quantity {
        const dimension = try op.resultDimension(input.dimension);
        return .{ .value = try op.scalar(input.value), .dimension = dimension };
    }
};

pub fn compare(a: Quantity, b: Quantity) Error!std.math.Order {
    _ = try a.checked();
    _ = try b.checked();
    return compareFinite(a, b);
}

pub fn compareFinite(a: Quantity, b: Quantity) Error!std.math.Order {
    if (!a.dimension.eql(b.dimension)) return error.DimensionMismatch;
    return std.math.order(a.value, b.value);
}
fn finite(value: f64) Error!f64 {
    if (!std.math.isFinite(value)) return error.NonFinite;
    return value;
}

/// Parse parameter data only: one numeric coefficient, optional pi, and a unit.
/// This deliberately does not evaluate expressions or split an identifier.
pub fn parseLiteral(input: []const u8) Error!Quantity {
    const text = std.mem.trim(u8, input, " \t\r\n");
    if (text.len == 0) return error.InvalidQuantity;
    var end: usize = 0;
    if (text[end] == '+' or text[end] == '-') end += 1;
    var has_digit = false;
    while (end < text.len and (std.ascii.isDigit(text[end]) or text[end] == '.')) : (end += 1) has_digit = has_digit or std.ascii.isDigit(text[end]);
    if (has_digit and end < text.len and (text[end] == 'e' or text[end] == 'E')) {
        end += 1;
        if (end < text.len and (text[end] == '+' or text[end] == '-')) end += 1;
        while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
    }
    var coefficient: f64 = if (has_digit) std.fmt.parseFloat(f64, text[0..end]) catch return error.InvalidQuantity else if (end == 1 and text[0] == '-') -1 else 1;
    var remaining = std.mem.trim(u8, text[end..], " \t");
    if (std.mem.startsWith(u8, remaining, "pi") and remaining.len > 2 and (remaining[2] == ' ' or remaining[2] == '\t')) {
        coefficient *= std.math.pi;
        remaining = std.mem.trim(u8, remaining[2..], " \t");
    } else if (!has_digit) return error.InvalidQuantity;
    const unit = unitNamed(remaining) orelse return error.InvalidQuantity;
    return applyUnit(coefficient, unit);
}

test "native length and angle conversions preserve dimensions" {
    try std.testing.expectEqual(try applyUnit(1, .cm), try applyUnit(10, .mm));
    try std.testing.expectEqual(try applyUnit(std.math.tau, .rad), try applyUnit(360, .deg));
    try std.testing.expectApproxEqAbs(@as(f64, 72), try toPoints(try applyUnit(1, .in)), 1e-12);
    try std.testing.expectError(error.DimensionMismatch, arithmetic(.add, try applyUnit(1, .cm), try applyUnit(1, .deg)));
    const area = try arithmetic(.multiply, try applyUnit(2, .cm), try applyUnit(3, .mm));
    try std.testing.expectEqual(Dimension{ .length = 2 }, area.dimension);
    try std.testing.expectEqual(@as(f64, 60), area.value);
    try std.testing.expectEqual(@as(f64, 10), (try arithmetic(.divide, try applyUnit(1, .cm), try applyUnit(1, .mm))).value);
    try std.testing.expectError(error.InvalidPower, Unary.sqrt.apply(try applyUnit(1, .mm)));
}
test "quantity parameters are data with intact identifier boundaries" {
    try std.testing.expectEqual(try applyUnit(1, .cm), try parseLiteral("1 cm"));
    try std.testing.expectEqual(try applyUnit(std.math.tau, .rad), try parseLiteral("2pi rad"));
    try std.testing.expectEqual(try applyUnit(std.math.tau, .rad), try parseLiteral("2 pi rad"));
    try std.testing.expectError(error.InvalidQuantity, parseLiteral("2pirad"));
    try std.testing.expectError(error.InvalidQuantity, parseLiteral("1cm+2mm"));
    try std.testing.expectError(error.NonFinite, parseLiteral("1e308m"));
}

test "static dimensions agree with arithmetic and defer only exponent-dependent results" {
    const t = std.testing;
    const distance = try applyUnit(3, .mm);
    const area = try arithmetic(.power, distance, .{ .value = 2 });
    try t.expect(try Arithmetic.power.resultDimension(.distance, .scalar) == null);
    try t.expectEqual(Dimension{ .length = 2 }, area.dimension);
    try t.expectEqual(area.dimension, (try Arithmetic.multiply.resultDimension(.distance, .distance)).?);
    try t.expectError(error.InvalidPower, arithmetic(.power, distance, .{ .value = 0.5 }));
    try t.expectError(error.InvalidPower, arithmeticFinite(.power, distance, .{ .value = 0x1p63 }, null));
    try t.expectError(error.DimensionOverflow, arithmeticFinite(.power, distance, .{ .value = 128 }, null));
    try t.expectError(error.NonFinite, distance.dimension.poweredByNumber(std.math.nan(f64)));
    try t.expectError(error.DimensionMismatch, Arithmetic.power.resultDimension(.distance, .rotation));
    try t.expectError(error.DimensionMismatch, Arithmetic.remainder.resultDimension(.distance, .scalar));
    try t.expectError(error.DimensionOverflow, Arithmetic.multiply.resultDimension(.{ .length = 127 }, .distance));
    try t.expectEqual(-1, try Arithmetic.remainder.scalar(-7, 3));
}
