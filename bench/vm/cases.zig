//! Fixed workloads with typed reference results independent of the VM being timed.
const std = @import("std");
const l = @import("huak").language;

const Result = union(enum) {
    int: i64,
    number: f64,
    string: []const u8,
    mm: f64,

    fn matches(expected: Result, actual: l.types.Value) bool {
        return switch (expected) {
            .int => |i| actual == .int and actual.int == i,
            .number => |x| actual == .number and actual.number == x,
            .string => |s| actual == .string and std.mem.eql(u8, actual.string, s),
            .mm => |x| actual == .quantity and actual.quantity.dimension.eql(.distance) and actual.quantity.value == x,
        };
    }
};

const Cell = *const fn (n: usize, row: usize, column: usize) Result;

pub const Case = struct {
    name: []const u8,
    source: []const u8,
    result: Result,
    cell: ?Cell,

    pub fn verify(case: Case, vm: *const l.Machine) !usize {
        const size = vm.getGlobal("n") orelse return error.MissingSize;
        if (size != .int or size.int <= 0) return error.InvalidSize;
        const n = std.math.cast(usize, size.int) orelse return error.InvalidSize;
        const actual = vm.getGlobal("result") orelse return error.MissingResult;
        if (!case.result.matches(actual)) {
            const text = try l.Runtime.formatting.formatValue(vm.gpa, actual);
            defer vm.gpa.free(text);
            std.debug.print("{s} expected {any}, found {t} {s}\n", .{ case.name, case.result, std.meta.activeTag(actual), text });
            return error.WrongResult;
        }
        if (case.cell) |cell| {
            const out = vm.getGlobal("out") orelse return error.MissingGrid;
            if (out != .list or out.list.len() != try std.math.mul(usize, n, n)) return error.WrongGridSize;
            for (0..out.list.len()) |i| {
                if (!cell(n, i / n, i % n).matches(out.list.get(i))) {
                    std.debug.print("{s} mismatch at ({d},{d})\n", .{ case.name, i / n, i % n });
                    return error.WrongGridCell;
                }
            }
        }
        return n;
    }
};

fn workload(comptime name: []const u8, result: Result, cell: ?Cell) Case {
    return .{ .name = name, .source = @embedFile(name ++ ".huak"), .result = result, .cell = cell };
}

// The scalar floats freeze the rounded sums from the matched Huak/Typst runs.
// An algebraically equivalent formula can round differently.
const polynomial = Result{ .number = 100001.50000000003 };

pub const all = [_]Case{
    workload("pi", .{ .number = 3.1415926535918897 }, null),
    workload("fib", .{ .int = 2_880_067_194_370_816_120 }, null),
    workload("poly", polynomial, null),
    workload("call", polynomial, null),
    workload("trig", .{ .number = 70807.56915112384 }, null),
    workload("rec", .{ .int = 832040 }, null),
    workload("mandel", .{ .int = 434478 }, escapeCount),
    workload("mat", .{ .number = 859399 }, product),
    workload("string", .{ .string = "路径 100000μm/988895" }, null),
    workload("list", .{ .int = 5_000_000_000 }, null),
    workload("dict", .{ .int = 200_030_000 }, null),
    workload("record", .{ .int = 6_250_125_000 }, null),
    workload("units", .{ .mm = 1_250_062_500 }, null),
};

// Sum (row+1+2k)(column*k+2-3*column) in integers before scaling.
fn product(size: usize, row: usize, column: usize) Result {
    const n: i64 = @intCast(size);
    const a: i64 = @intCast(row + 1);
    const b: i64 = @intCast(column);
    const c = 2 - 3 * b;
    const sum = @divExact(n * (n - 1), 2);
    const squares = @divExact(sum * (2 * n - 1), 3);
    const numerator = n * a * c + (a * b + 2 * c) * sum + 2 * b * squares;
    return .{ .number = @as(f64, @floatFromInt(numerator)) / 32768 };
}

fn escapeCount(size: usize, row: usize, column: usize) Result {
    const n: f64 = @floatFromInt(size);
    const cx = (@as(f64, @floatFromInt(column)) + 0.5) * 3 / n - 2;
    const cy = (@as(f64, @floatFromInt(row)) + 0.5) * 3 / n - 1.5;
    var x: f64 = 0;
    var y: f64 = 0;
    var count: i64 = 0;
    while (count < 100 and x * x + y * y <= 4) : (count += 1) {
        const previous = x;
        x = x * x - y * y + cx;
        y = 2 * previous * y + cy;
    }
    return .{ .int = count };
}
