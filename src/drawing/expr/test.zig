const std = @import("std");
const t = std.testing;
const expr = @import("../expr.zig");
const a = t.allocator;

test "roots retain owner identity, dimensions and exact integers across growth" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    var other: expr.Builder = .{};
    defer other.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try other.symbol(a, .scalar);
    const i = try b.scalar(a, .{ .integer = 9007199254740993 });
    const sum = try b.binary(a, .add, .{ .ref = x }, .{ .ref = i });
    const check = try b.relate(a, .equal, .{ .ref = sum }, .{ .integer = 1 });
    for (0..100) |_| _ = try b.unary(a, .negate, x);
    const program = b.program();
    try t.expectEqual(@as(i64, 9007199254740993), (try program.get(i)).data.integer);
    try t.expectEqual(sum, (try program.relation(check)).left);
    try t.expectError(error.ExpectedScalar, program.scalar(check));
    try t.expectError(error.ExpectedRelation, program.relation(x));
    try t.expectError(error.ForeignExpression, program.scalar(y));
    try t.expectError(error.InvalidExpression, program.get(.{ .owner = x.owner, .index = 999 }));
    const count = program.nodes.len;
    try t.expectError(error.InvalidExpression, b.binary(a, .add, .{ .integer = 1 }, .{ .ref = .{ .owner = x.owner, .index = @intCast(count) } }));
    try t.expectError(error.ForeignExpression, b.binary(a, .add, .{ .integer = 1 }, .{ .ref = y }));
    try t.expectError(error.DimensionMismatch, b.relate(a, .equal, .{ .ref = x }, .{ .quantity = .{ .value = 0, .dimension = .rotation } }));
    try t.expectError(error.NonFinite, b.scalar(a, .{ .quantity = .{ .value = std.math.inf(f64) } }));
    try t.expectEqual(count, b.program().nodes.len);
}

test "static dimensions of powers and transactional node limits" {
    var b: expr.Builder = .{ .max_nodes = 4 };
    defer b.deinit(a);
    const x = try b.symbol(a, .distance);
    try t.expectError(error.InvalidPower, b.binary(a, .power, .{ .ref = x }, .{ .quantity = .{ .value = 0.5 } }));
    const square = try b.binary(a, .power, .{ .ref = x }, .{ .integer = 2 });
    try t.expectEqual(2, (try b.program().get(square)).dimension.length);
    try t.expectError(error.ExpressionLimit, b.binary(a, .multiply, .{ .ref = square }, .{ .integer = 4 }));
    try t.expectEqual(3, b.nodes.items.len);
    _ = try b.unary(a, .negate, x);
    try t.expectError(error.ExpressionLimit, b.unary(a, .negate, x));
}

test "typed relations preserve their comparison and cannot enter arithmetic" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .rotation);
    const y = try b.unary(a, .negate, x);
    const r = try b.relate(a, .less_equal, .{ .ref = y }, .{ .quantity = .{ .value = 2, .dimension = .rotation } });
    const relation = try b.program().relation(r);
    try t.expectEqual(.less_equal, relation.op);
    try t.expectEqual(y, relation.left);
    try t.expectEqual(2, (try b.program().scalar(relation.right)).data.number);
    try t.expectError(error.ExpectedScalar, b.binary(a, .add, .{ .ref = x }, .{ .ref = r }));
    try t.expectError(error.ExpectedScalar, b.unary(a, .negate, r));
    try t.expectEqual(4, b.program().nodes.len);
}

test "Bernstein compilation charges shared nodes once and skips unrelated roots" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const invalid = try b.binary(a, .divide, .{ .integer = 1 }, .{ .ref = x });
    var p = x;
    for (0..12) |_| p = try b.binary(a, .add, .{ .ref = p }, .{ .ref = p });
    var c: expr.bernstein.Compiler(12, 12) = undefined;
    c.init(a, b.program(), 13);
    defer c.deinit();
    try t.expectEqual(4096, (try c.compile(.{ .ref = p })).poly.net.coeff[1]);
    try t.expectEqual(0, c.remaining);
    try t.expectEqual(1, (try c.compile(.{ .ref = x })).poly.net.coeff[1]);
    try t.expectError(error.ExpressionLimit, c.compile(.{ .ref = invalid }));
    c.remaining = 2;
    try t.expectError(error.NonConstantDivisor, c.compile(.{ .ref = invalid }));
}

test "uncertainty survives cancellation, and symbols cannot alias" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const y = try b.symbol(a, .scalar);
    const big: expr.Operand = .{ .quantity = .{ .value = 1e30 } };
    const sum = try b.binary(a, .add, big, .{ .ref = x });
    const difference = try b.binary(a, .subtract, .{ .ref = sum }, big);
    const deep = try b.unary(a, .negate, difference);
    const mixed = try b.binary(a, .add, .{ .ref = x }, .{ .ref = y });
    var c: expr.bernstein.Compiler(12, 2) = undefined;
    c.init(a, b.program(), 32);
    defer c.deinit();
    try t.expectError(error.ExpressionLimit, c.compile(.{ .ref = deep }));
    try t.expect((try c.compile(.{ .ref = difference })).poly.uncertainty >= 1);
    try t.expectEqual(1, (try c.compile(.{ .ref = y })).poly.net.coeff[1]);
    try t.expectError(error.MultipleSymbols, c.compile(.{ .ref = mixed }));
}

test "expression growth and Bernstein cache spill release all storage on allocation failure" {
    try t.checkAllAllocationFailures(a, exerciseSpill, .{});
}

test "Bernstein compilation checks inline constants and shares their work budget with roots" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    var c: expr.bernstein.Compiler(1, 0) = undefined;
    c.init(a, b.program(), 3);
    defer c.deinit();
    try t.expectError(error.NonFinite, c.compile(.{ .quantity = .{ .value = std.math.nan(f64) } }));
    const q = try c.compile(.{ .quantity = .{ .value = 0.5, .dimension = .rotation } });
    try t.expect(q.dimension.eql(.rotation));
    try t.expectEqual(0.5, q.poly.net.coeff[0]);
    _ = try c.compile(.{ .ref = x });
    try t.expectEqual(4, (try c.compile(.{ .integer = 4 })).poly.net.coeff[0]);
    try t.expectError(error.ExpressionLimit, c.compile(.{ .integer = 4 }));
    _ = try c.compile(.{ .ref = x });
    try t.expectEqual(1, b.program().nodes.len);
}

test "degree twelve shared polynomial encloses independent high precision values" {
    var b: expr.Builder = .{};
    defer b.deinit(a);
    const x = try b.symbol(a, .scalar);
    const shifted = try b.binary(a, .subtract, .{ .ref = x }, .{ .quantity = .{ .value = 0.25 } });
    const squared = try b.binary(a, .multiply, .{ .ref = shifted }, .{ .ref = shifted });
    var p = try b.binary(a, .multiply, .{ .ref = squared }, .{ .ref = shifted });
    for (0..2) |_| p = try b.binary(a, .multiply, .{ .ref = p }, .{ .ref = p });
    const angle = try b.binary(a, .multiply, .{ .ref = p }, .{ .quantity = .{ .value = 3, .dimension = .rotation } });
    const root = try b.binary(a, .divide, .{ .ref = try b.unary(a, .negate, angle) }, .{ .integer = 7 });
    var c: expr.bernstein.Compiler(12, 32) = undefined;
    c.init(a, b.program(), b.program().nodes.len);
    defer c.deinit();
    const result = try c.compile(.{ .ref = root });
    try t.expect(result.dimension.eql(.rotation));
    try t.expectEqual(12, result.poly.net.degree[0]);
    try t.expectEqual(0, c.remaining);
    for (0..129) |i| {
        const u = @as(f128, @floatFromInt(i)) / 128;
        var expected: f128 = 1;
        for (0..12) |_| expected *= u - 0.25;
        var work: [13]f128 = undefined;
        for (&work, result.poly.net.coeff) |*v, f| v.* = f;
        const value = @import("../algebra.zig").bernstein.evaluateInPlace(f128, &work, u);
        try t.expect(@abs(value - (-3 * expected / 7)) <= result.poly.uncertainty);
    }
}

fn exerciseSpill(allocator: std.mem.Allocator) !void {
    var b: expr.Builder = .{};
    defer b.deinit(allocator);
    const x = try b.symbol(allocator, .scalar);
    var sum = x;
    for (0..24) |i| {
        const count = b.program().nodes.len;
        sum = b.binary(allocator, .add, .{ .ref = sum }, .{ .integer = @intCast(i) }) catch |err| {
            try t.expectEqual(count, b.program().nodes.len);
            return err;
        };
    }
    var c: expr.bernstein.Compiler(1, 24) = undefined;
    c.init(allocator, b.program(), 49);
    defer c.deinit();
    try t.expectEqual(277, (try c.compile(.{ .ref = sum })).poly.net.coeff[1]);
    try t.expectEqual(0, c.remaining);
    try t.expect(c.cache.spill.count() > 0);
    try t.expectEqual(276, (try c.compile(.{ .ref = sum })).poly.net.coeff[0]);
}

fn balancedSum(b: *expr.Builder, levels: usize, contains_variable: bool) !expr.Id {
    if (levels == 0) return if (contains_variable) b.symbol(a, .scalar) else b.scalar(a, .{ .integer = 1 });
    const l = try balancedSum(b, levels - 1, contains_variable);
    const r = try balancedSum(b, levels - 1, false);
    return b.binary(a, .add, .{ .ref = l }, .{ .ref = r });
}

test "large expression at the work limit retains shared roots and rejects excessive depth before traversal" {
    var b: expr.Builder = .{ .max_nodes = 65_536 };
    defer b.deinit(a);
    const root = try balancedSum(&b, 15, true);
    try t.expectEqual(65_535, b.program().nodes.len);
    {
        var c: expr.bernstein.Compiler(12, 32) = undefined;
        c.init(a, b.program(), 65_536);
        defer c.deinit();
        const p = (try c.compile(.{ .ref = root })).poly;
        try t.expectEqual(1, p.net.degree[0]);
        try t.expectEqual(32_767, p.net.coeff[0]);
        try t.expectEqual(32_768, p.net.coeff[1]);
        try t.expectEqual(1, c.remaining);
        _ = try c.compile(.{ .integer = 6 });
        try t.expectError(error.ExpressionLimit, c.compile(.{ .integer = 7 }));
        try t.expectEqualSlices(f64, p.net.row(0), (try c.compile(.{ .ref = root })).poly.net.row(0));
    }
    var chain: expr.Builder = .{ .max_nodes = 65_536 };
    defer chain.deinit(a);
    var deep = try chain.symbol(a, .scalar);
    for (1..chain.max_nodes) |_| deep = try chain.unary(a, .negate, deep);
    var c: expr.bernstein.Compiler(12, 32) = undefined;
    c.init(a, chain.program(), 65_536);
    defer c.deinit();
    try t.expectError(error.ExpressionLimit, c.compile(.{ .ref = deep }));
    try t.expectEqual(65_536, c.remaining);
}
