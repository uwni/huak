//! A successful nonempty integer range may sum independent real terms.
//! Prove affine indices at both ends, intern common expressions, and
//! evaluate whole vectors before any write. One ordinary trip or more
//! rebuilds every temporary and takes the original exit edge.
const std = @import("std");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const numeric = @import("../numeric.zig");
const I = bc.Instruction;
const View = @import("RegisterFile.zig").View;
const Probe = @import("InstructionProbe.zig");
const Reduction = @This();
const Range = [2]i64;
const lanes = 8;
const Vector = @Vector(lanes, f64);
const max = 16;

const Node = union(enum) {
    literal: u64,
    sequence: struct { first: i64, step: i64 },
    load: struct { data: []const f64, first: usize, step: usize },
    unary: struct { op: bc.types.units.Unary, arg: u8 },
    binary: struct { op: bc.Op, lhs: u8, rhs: u8 },

    noinline fn applyUnary(op: bc.types.units.Unary, input: Vector) ?Vector {
        var args: [lanes]f64 = input;
        for (&args) |*x| x.* = op.applyFinite(x.*) catch return null;
        return args;
    }

    fn value(node: Node, values: []const Vector, offset: usize) ?Vector {
        @setFloatMode(.strict);
        var v: Vector = undefined;
        switch (node) {
            .literal => |bits| return @splat(@as(f64, @bitCast(bits))),
            .sequence => |r| {
                inline for (0..lanes) |i| v[i] = @floatFromInt(r.first +% r.step *% @as(i64, @intCast(offset + i)));
                return v;
            },
            .load => |col| {
                inline for (0..lanes) |i| v[i] = col.data[col.first +% col.step *% (offset + i)];
            },
            .unary => |u| return applyUnary(u.op, values[u.arg]),
            .binary => |b| {
                const x = values[b.lhs];
                const y = values[b.rhs];
                v = switch (b.op) {
                    .multiply => x * y,
                    .add => x + y,
                    .subtract => x - y,
                    .divide => x / y,
                    else => unreachable,
                };
            },
        }
        // Literals were checked at insertion, integers convert to finite
        // reals and applyUnary checks its result. Check loads and binary
        // results here, before another node can consume them.
        if (!@reduce(.And, @abs(v) <= @as(Vector, @splat(std.math.floatMax(f64))))) return null;
        return v;
    }
};

const Expr = union(enum) {
    integer: Range,
    list: []const f64,
    real: u8,
    sum,

    fn accepts(e: Expr, tag: I.Scalar) bool {
        return switch (tag) {
            .int => e == .integer,
            .float, .number => e == .real or e == .sum,
            .quantity => false,
        };
    }
};

frame: View,
function: *const bc.Function,
store: I,
intervals: i64,
nodes: [max]Node = undefined,
count: usize = 0,
slots: [max]struct { id: u32, expr: Expr, invariant: bool } = undefined,
used: usize = 0,

fn intern(self: *Reduction, node: Node) ?u8 {
    for (self.nodes[0..self.count], 0..) |existing, i| {
        if (std.meta.eql(node, existing)) return @intCast(i);
    }
    if (self.count == max) return null;
    self.nodes[self.count] = node;
    self.count += 1;
    return @intCast(self.count - 1);
}

fn literal(self: *Reduction, x: f64) ?u8 {
    if (!std.math.isFinite(x)) return null;
    return self.intern(.{ .literal = @bitCast(x) });
}

fn put(self: *Reduction, id: u32, expr: Expr, invariant: bool) bool {
    for (self.slots[0..self.used]) |*slot| {
        if (slot.id != id) continue;
        // Read before the first store would carry a dependency between trips.
        if (slot.invariant) return false;
        slot.expr = expr;
        return true;
    }
    if (self.used == max) return false;
    self.slots[self.used] = .{ .id = id, .expr = expr, .invariant = invariant };
    self.used += 1;
    return true;
}

fn leaf(self: *Reduction, source: I.Source, id: u32) ?Expr {
    const vm = self.frame.machine;
    const v = switch (source) {
        .constant => if (id < vm.program.constants.len) vm.program.constants[id] else return null,
        .global => blk: {
            if (id >= vm.globals.len or !vm.initialized[id]) return null;
            if (self.store.op == .store_global and id == self.store.a) return .sum;
            break :blk vm.globals[id];
        },
        .register, .local => blk: {
            if (source == .local and id >= self.frame.locals) return null;
            if (self.store.op == .store_local and id == self.store.a) return .sum;
            for (self.slots[0..self.used]) |slot| if (slot.id == id) return slot.expr;
            if (id >= self.frame.locals or self.frame.status[id] != .value) return null;
            break :blk self.frame.values[id];
        },
    };
    const e: Expr = switch (v) {
        .int => .{ .integer = @splat(v.int) },
        .number => .{ .real = self.literal(v.number) orelse return null },
        .list => if (source != .constant and v.list == .owned and v.list.owned.values.column == .number)
            .{ .list = v.list.owned.values.column.number.items }
        else
            return null,
        else => return null,
    };
    if ((source == .local or source == .register) and !self.put(id, e, true)) return null;
    return e;
}

fn step(self: *const Reduction, r: Range) i64 {
    return @intCast(@divTrunc(@as(i128, r[1]) - r[0], self.intervals));
}

fn real(self: *Reduction, e: Expr) ?u8 {
    if (e == .real) return e.real;
    if (e != .integer) return null;
    const r = e.integer;
    if (r[0] == r[1]) return self.literal(@floatFromInt(r[0]));
    return self.intern(.{ .sequence = .{ .first = r[0], .step = self.step(r) } });
}

fn evaluate(self: *Reduction, ins: I) ?Expr {
    if (I.Source.fromOp(ins.op)) |src| return if (ins.mode == .tagged) self.leaf(src, ins.a) else null;
    switch (ins.op) {
        .call_builtin => {
            if (ins.mode != .tagged or ins.address.direct() or ins.b != 1) return null;
            const op = builtin.unary(builtin.idAt(ins.a) orelse return null) orelse return null;
            const arg = self.leaf(.register, ins.dst) orelse return null;
            if (arg != .real) return null;
            const host = self.frame.machine.host;
            const allows = host.vtable.allowsUnaryReduction orelse return null;
            if (!allows(host)) return null;
            const x = self.nodes[arg.real];
            if (x == .literal) {
                const v = op.applyFinite(@bitCast(x.literal)) catch return null;
                return .{ .real = self.literal(v) orelse return null };
            }
            return .{ .real = self.intern(.{ .unary = .{ .op = op, .arg = arg.real } }) orelse return null };
        },
        .add, .subtract, .multiply, .divide, .index => {},
        else => return null,
    }
    const x = self.leaf(ins.address.left, ins.a) orelse return null;
    const y = self.leaf(ins.address.right, ins.b) orelse return null;
    if (ins.op == .index) {
        if (ins.mode != .tagged or ins.address.direct() or x != .list or y != .integer) return null;
        const lo, const hi = y.integer;
        if (@min(lo, hi) < 0 or @max(lo, hi) >= x.list.len) return null;
        if (lo == hi) return .{ .real = self.literal(x.list[@intCast(lo)]) orelse return null };
        const stride: u64 = @bitCast(self.step(y.integer));
        return .{ .real = self.intern(.{ .load = .{ .data = x.list, .first = @intCast(lo), .step = @truncate(stride) } }) orelse return null };
    }
    if (ins.mode.inputs()) |tags| {
        if (!x.accepts(tags[0]) or !y.accepts(tags[1])) return null;
    } else if (ins.mode != .tagged or ins.address.direct()) return null;
    if (x == .integer and y == .integer and ins.op != .divide) {
        const a = x.integer;
        const b = y.integer;
        if (ins.op == .multiply and a[0] != a[1] and b[0] != b[1]) return null;
        var r: Range = undefined;
        inline for (0..2) |i| r[i] = (numeric.arithmeticFinite(ins.op, null, a[i], b[i]) catch return null).int;
        return .{ .integer = r };
    }
    const left = self.real(x) orelse return null;
    const right = self.real(y) orelse return null;
    const a = self.nodes[left];
    const b = self.nodes[right];
    if (a == .literal and b == .literal) {
        const v = numeric.arithmeticFinite(ins.op, null, @as(f64, @bitCast(a.literal)), @as(f64, @bitCast(b.literal))) catch return null;
        return .{ .real = self.literal(v.number) orelse return null };
    }
    return .{ .real = self.intern(.{ .binary = .{ .op = ins.op, .lhs = left, .rhs = right } }) orelse return null };
}

fn matches(slot: bc.Type, e: Expr) bool {
    if (e != .integer and e != .real) return false;
    if (slot.is(.any) or slot.is(.scalar)) return true;
    return if (e == .integer) slot.is(.int) else slot.is(.number);
}

fn body(self: *Reduction, ops: []const I, cursor: u32, add: I) ?u8 {
    for (ops) |op| {
        const result = self.evaluate(op) orelse return null;
        if (op.checksLocal()) continue;
        if (op.address.bind == .tagged) {
            if (op.dst >= self.frame.locals or !matches(self.function.local_types[op.dst], result)) return null;
            if ((op.dst >= cursor and op.dst - cursor < I.Iteration.slots) or
                (self.store.op == .store_local and self.store.a == op.dst)) return null;
        } else if (op.address.bind != .none or op.dst < self.frame.locals or op.dst >= self.frame.values.len) return null;
        if (!self.put(op.dst, result, false)) return null;
    }
    if (add.op != .add or add.dst != self.store.b or add.address.direct() or
        add.dst < self.frame.locals or add.dst >= self.frame.values.len) return null;
    const x = self.leaf(.register, add.a) orelse return null;
    const y = self.leaf(.register, add.b) orelse return null;
    if (x != .sum or y != .real) return null;
    if (add.mode.inputs()) |tags| {
        if (!x.accepts(tags[0]) or !y.accepts(tags[1])) return null;
    } else if (add.mode != .tagged) return null;
    return y.real;
}

fn accumulate(self: *const Reduction, item: u8, initial: f64, n: usize) ?f64 {
    @setFloatMode(.strict);
    var values: [max]Vector = undefined;
    var sum = initial;
    var i: usize = 0;
    while (i < n) : (i += lanes) {
        for (self.nodes[0..self.count], 0..) |node, j| {
            values[j] = node.value(values[0..j], @min(i, n - lanes)) orelse return null;
        }
        // Products and the ordered sum round separately, including zeros.
        if (i >= n - lanes) {
            // Check the final trip as well, so a later fault cannot
            // expose unwritten locals from a skipped iteration.
            const tail: [lanes]f64 = values[item];
            for (tail[i - (n - lanes) .. lanes - 1]) |x| sum += x;
            return if (std.math.isFinite(sum + values[item][lanes - 1])) sum else null;
        }
        inline for (0..lanes) |k| sum += values[item][k];
    }
    unreachable;
}

fn price(ops: []const I, i: usize, start: usize) ?u32 {
    const c = ops[i].cost(start + i, if (i + 1 == ops.len) start else start + i + 1) orelse return null;
    return if (c == .exact) c.exact else null;
}

pub noinline fn run(frame: View, f: *const bc.Function, ins: I, stop: usize) bool {
    const vm = frame.machine;
    const start = vm.cursor.instruction.ip + 1;
    if (ins.a > stop or ins.a < start or ins.a - start < 5) return false;
    const ops = f.code[start..ins.a];
    const tail = ops[ops.len - 1];
    const bind = ops[0];
    const store = ops[ops.len - 2];
    if (tail.op != .iterate_advance or tail.a != start or tail.b != ins.b or tail.dst != ins.dst or
        bind.op != .store_local or bind.b != ins.dst or bind.a >= frame.locals or
        (bind.a >= ins.b and bind.a - ins.b < I.Iteration.slots)) return false;
    for ([_]I{ tail, bind, store }) |op| if (op.mode != .tagged or op.address.direct()) return false;
    const slot = store.a;
    const sum = switch (store.op) {
        .store_global => blk: {
            if (slot >= vm.globals.len or !vm.initialized[slot] or vm.program.readonly_globals[slot] or
                !matches(vm.program.global_types[slot], .{ .real = 0 })) return false;
            break :blk &vm.globals[slot];
        },
        .store_local => blk: {
            if (slot >= frame.locals or slot == bind.a or frame.status[slot] != .value or
                !matches(f.local_types[slot], .{ .real = 0 })) return false;
            break :blk &frame.values[slot];
        },
        else => return false,
    };
    if (sum.* != .number) return false;
    const state = frame.values[ins.b..][0..3];
    const first = state[0].int;
    const stride = state[2].int;
    const n = @import("iteration.zig").integerCount(first, state[1].int, stride) orelse return false;
    if (n <= lanes or n > std.math.maxInt(i64)) return false;
    const batch = n - 1;
    const last: i64 = @intCast(@as(i128, first) + @as(i128, stride) * batch);
    var self: Reduction = .{ .frame = frame, .function = f, .store = store, .intervals = @intCast(batch) };
    const input: Expr = .{ .integer = .{ first, last } };
    if (!matches(f.local_types[bind.a], input) or !self.put(bind.a, input, false)) return false;
    const item = self.body(ops[1 .. ops.len - 3], ins.b, ops[ops.len - 3]) orelse return false;
    var cost: u64 = 0;
    for (0..ops.len) |i| cost += price(ops, i, start) orelse return false;
    // A tight budget stays on the ordinary dispatch path.
    if (n > vm.remaining() / cost) return false;
    const total = self.accumulate(item, sum.number, n) orelse return false;
    if (@import("build_options").profile_vm) {
        var before = vm.steps;
        for (0..batch) |_| for (0..ops.len) |i| {
            Probe.absorbed(vm, vm.cursor.instruction.function, start + i, before);
            before += price(ops, i, start).?;
        };
    }
    vm.steps += cost * batch;
    sum.* = .{ .number = total };
    state[0] = .{ .int = last };
    frame.put(ins.dst, state[0]);
    return true;
}

test "ordered real reductions preserve cancellation and reject dependent ranges" {
    const t = std.testing;
    const input =
        \\a := [1.0e16,1.0,-1.0e16,2.0,1.0e16,3.0,-1.0e16,4.0,1.0]
        \\s := 0.0
        \\for i in 0:8 do s = s + a[i] end
        \\t := 1.0
        \\for i in 0:16 do t = t + t end
        \\result := s + t
    ;
    var expected: f64 = 0;
    for ([_]f64{ 1.0e16, 1.0, -1.0e16, 2.0, 1.0e16, 3.0, -1.0e16, 4.0, 1.0 }) |x| expected += x;
    for ([_]bool{ false, true }) |optimize| {
        const compiler = @import("../compiler.zig");
        const Machine = @import("../Machine.zig");
        var diagnostic: ?compiler.Diagnostic = null;
        var p = try compiler.compile(t.allocator, input, "sum.huak", .{ .optimize = optimize }, &diagnostic);
        defer p.deinit();
        var vm = try Machine.init(t.allocator, &p, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(expected, vm.getGlobal("s").?.number);
        try t.expectEqual(expected + 131072.0, vm.getGlobal("result").?.number);
    }
}

test "a loaded non-finite lane cannot be hidden by later arithmetic" {
    var data: [lanes]f64 = @splat(1);
    const read: Node = .{ .load = .{ .data = &data, .first = 0, .step = 1 } };
    for ([_]f64{ std.math.inf(f64), -std.math.inf(f64), std.math.nan(f64) }) |x| {
        data[lanes - 1] = x;
        try std.testing.expect(read.value(&.{}, 0) == null);
    }
}

test "a fault on the last trip preserves the preceding local" {
    const t = std.testing;
    const compiler = @import("../compiler.zig");
    const Machine = @import("../Machine.zig");
    var diagnostic: ?compiler.Diagnostic = null;
    // The outer reciprocal would mask an infinite intermediate as zero.
    const input =
        \\s:=0.0
        \\for i in 0:8 do
        \\    u:=1.0/(1.0/(8-i))
        \\    s=s+u*u
        \\end
        \\result:=s
    ;
    var p = try compiler.compile(t.allocator, input, "fault.huak", .{}, &diagnostic);
    defer p.deinit();
    var vm = try Machine.init(t.allocator, &p, .{}, .{});
    defer vm.deinit();
    try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
    var kept = false;
    for (0..p.functions[p.entry].local_types.len) |id| {
        if (vm.registers.status.items[id] == .value and vm.registers.values.items[id] == .number and vm.registers.values.items[id].number == 1.0) kept = true;
    }
    try t.expect(kept);
}
