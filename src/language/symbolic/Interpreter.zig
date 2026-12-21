//! Forward symbolic execution of one bound bytecode function. The consumer
//! sees eager evaluations and reachable returns in increasing domain order.
//! All storage belongs to one analysis arena, never to the VM.
const std = @import("std");
const bc = @import("../bytecode.zig");
const arguments = @import("../arguments.zig");
const expr = @import("../../drawing/expr.zig");
const Expressions = @import("Expressions.zig");
const Value = Expressions.Value;
const Interval = expr.partition.Interval;
const Region = expr.Solver.Region;
const Interpreter = @This();

pub const max_work = 16_384;
pub const max_pieces = 1024;
const max_slots = 32_768;

program: *const bc.Program,
modules: []const u8,
function: *const bc.Function,
terms: Expressions,
// Locals are the fixed prefix. The operand stack grows after them.
frame: std.ArrayList(Value) = .empty,
pc: usize = 0,
remaining: usize = max_work,
slots: usize = max_slots,

/// Bind one unknown positional argument through the same slot rules as a
/// function-value call. Integer enumeration needs only the input type: its
/// defaults are evaluated by ordinary calls, never by this interpreter.
pub fn bind(
    arena: std.mem.Allocator,
    program: *const bc.Program,
    modules: []const u8,
    function: bc.types.Function,
    expected: bc.Type,
    solver: ?*expr.Solver,
) !?Interpreter {
    const target = function.target();
    if (target != .bytecode) return error.Unsupported;
    const params = arguments.Parameters.init(program, target) catch return error.Unsupported;
    const f = &program.functions[target.bytecode];
    if (f.parameters.len != f.parameter_names.len or f.parameters.len > f.local_types.len or params.positional_count == 0) return error.Unsupported;
    if (f.local_types.len > max_slots or (function == .bound and function.bound.arguments.len > max_slots)) return error.ExpressionLimit;
    const prior = if (function == .bound) function.bound else null;
    const values: []const bc.Value = if (prior) |p| p.arguments else &.{};
    const names: []const ?[]const u8 = if (prior) |p| p.names else &.{};
    if (values.len != names.len) return error.Unsupported;
    var binding = arguments.Binding(usize).init(arena, params, names, 1, &.{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArguments => return error.Unsupported,
    };
    for (names, 0..) |name, i| binding.priorArgument(name, i) catch return error.Unsupported;
    const index = binding.supply(null, 0) catch return error.Unsupported;
    if (index >= params.positional_count) return error.Unsupported;
    if (params.kinds[index].is(.int)) return null;
    if (!params.kinds[index].is(.number) or params.variadic != null or !expected.accepts(f.result)) return error.Unsupported;

    var self: Interpreter = .{
        .program = program,
        .modules = modules,
        .function = f,
        .terms = try .init(arena, max_work, solver),
        .slots = max_slots - f.local_types.len,
    };
    try self.frame.resize(arena, f.local_types.len);
    @memset(self.frame.items[binding.count..], .unset);
    for (binding.slots[0..binding.count], 0..) |slot, i| {
        const v: Value = switch (slot) {
            .supplied => .{ .scalar = self.terms.variable },
            .bound => |j| try .literal(values[j]),
            .empty => switch (params.missing(i)) {
                .constant => |v| try .literal(v),
                else => return error.Unsupported,
            },
        };
        self.frame.items[i] = try v.store(params.kinds[i]);
    }
    return self;
}

fn pop(self: *Interpreter) !Value {
    if (self.frame.items.len <= self.function.local_types.len) return error.Unsupported;
    return self.frame.pop().?;
}

fn builtin(self: *Interpreter, ins: bc.Instruction, domain: Interval) !Expressions.Outcome {
    const id = std.enums.fromInt(@import("../builtin.zig").Id, ins.a) orelse return error.Unsupported;
    if (ins.b == 2) {
        const right = try self.pop();
        const left = try self.pop();
        return switch (id) {
            .pow => self.terms.binary(.power, left, right, domain),
            .min => self.terms.extremum(.min, left, right, domain),
            .max => self.terms.extremum(.max, left, right, domain),
            else => error.Unsupported,
        };
    }
    if (ins.b != 1) return error.Unsupported;
    const op: bc.types.units.Unary = switch (id) {
        inline .sin, .cos, .sqrt, .abs, .log, .log10, .floor, .ceil, .round => |tag| @field(bc.types.units.Unary, @tagName(tag)),
        else => return error.Unsupported,
    };
    return self.terms.unary(op, try self.pop(), domain);
}

const Event = union(enum) {
    eager: expr.Id,
    returned: Value,
    split: []const Region,
};

/// Run to the next observable operation. Store and pop are eager even
/// when the return expression has no dependency on the discarded value.
fn advance(self: *Interpreter, d: Interval, ip: *usize) !Event {
    const f = self.function;
    while (self.pc < f.code.len) {
        if (self.remaining == 0) return error.ExpressionLimit;
        self.remaining -= 1;
        ip.* = self.pc;
        const ins = f.code[self.pc];
        self.pc += 1;
        const outcome: Expressions.Outcome = switch (ins.op) {
            .check_module => if (ins.moduleReady(self.modules)) continue else return error.Unsupported,
            .constant => if (ins.a < self.program.constants.len) .{ .value = try .literal(self.program.constants[ins.a]) } else return error.Unsupported,
            .load_local => if (ins.a < f.local_types.len and self.frame.items[ins.a] != .unset) .{ .value = self.frame.items[ins.a] } else return error.Unsupported,
            .store_local, .pop => {
                const v = try self.pop();
                if (ins.op == .store_local) {
                    if (ins.a >= f.local_types.len or self.frame.items[ins.a] != .unset) return error.Unsupported;
                    self.frame.items[ins.a] = try v.store(f.local_types[ins.a]);
                }
                if (v == .scalar) return .{ .eager = v.scalar };
                continue;
            },
            .duplicate => if (self.frame.items.len > f.local_types.len) .{ .value = self.frame.items[self.frame.items.len - 1] } else return error.Unsupported,
            .positive => blk: {
                const v = try self.pop();
                _ = try v.operand();
                break :blk .{ .value = v };
            },
            .logical_not => .{ .value = .{ .boolean = !try (try self.pop()).truth() } },
            .jump, .jump_if_false => {
                if (ins.a < self.pc or ins.a >= f.code.len) return error.Unsupported;
                if (ins.op == .jump or !try (try self.pop()).truth()) self.pc = ins.a;
                continue;
            },
            .return_value => return .{ .returned = try (try self.pop()).store(f.result) },
            .negate => try self.terms.unary(.negate, try self.pop(), d),
            .call_builtin => try self.builtin(ins, d),
            .add, .subtract, .multiply, .divide, .remainder, .power, .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => blk: {
                const rhs = try self.pop();
                break :blk try self.terms.binary(ins.op, try self.pop(), rhs, d);
            },
            else => return error.Unsupported,
        };
        switch (outcome) {
            .value => |v| try self.frame.append(self.terms.arena, v),
            .regions => |regions| return .{ .split = regions },
        }
    }
    return error.Unsupported;
}

/// Each root belongs to the same append-only program. A view is borrowed
/// until the next instruction. Keep IDs and reacquire the program for later
/// inspection within the same arena.
pub const View = struct {
    program: expr.Program,
    variable: expr.Id,
    domain: Interval,
};

fn enter(self: *Interpreter, part: Region) !Interval {
    try self.frame.append(self.terms.arena, .resolved(part));
    return part.domain;
}

/// Sibling intervals resume at one instruction with the same prefix. Save
/// that prefix once per fork, independently of the number of siblings.
/// The caller's branch-local facts follow the same lifetime as the frame.
pub fn walk(self: *Interpreter, domain: Interval, ip: *usize, consumer: anytype) !void {
    const Facts = @TypeOf(consumer.*).Facts;
    const Fork = struct {
        pc: usize,
        saved: []const Value,
        rest: []const Region,
        facts: Facts,
    };
    var forks: std.ArrayList(Fork) = .empty;
    var pending: usize = 0;
    var facts: Facts = .{};
    var d = domain;
    const a = self.terms.arena;
    // Store instructions can only initialize unset slots. Parameters are
    // already initialized and therefore immutable for the entire walk.
    const fixed = self.function.parameters.len;
    while (true) {
        const event = try self.advance(d, ip);
        const view: View = .{ .domain = d, .variable = self.terms.variable, .program = self.terms.builder.program() };
        switch (event) {
            .eager => |id| {
                try consumer.observe(&facts, view, id);
                continue;
            },
            .returned => |v| try consumer.emit(facts, view, v),
            .split => |parts| if (parts.len != 0) {
                if (consumer.count() + pending + parts.len > max_pieces) return error.ExpressionLimit;
                if (parts.len > 1) {
                    // Charge logical snapshots, including the resumed value,
                    // so sharing storage cannot silently raise the work limit.
                    const slots = (self.frame.items.len + 1) * (parts.len - 1);
                    if (slots > self.slots) return error.ExpressionLimit;
                    self.slots -= slots;
                    pending += parts.len - 1;
                    try forks.append(a, .{ .pc = self.pc, .saved = try a.dupe(Value, self.frame.items[fixed..]), .rest = parts[1..], .facts = facts });
                }
                d = try self.enter(parts[0]);
                continue;
            },
        }
        // Empty domains and completed returns both resume the next sibling.
        const fork = forks.getLastOrNull() orelse return;
        self.pc = fork.pc;
        self.frame.items.len = fixed + fork.saved.len;
        @memcpy(self.frame.items[fixed..], fork.saved);
        facts = fork.facts;
        pending -= 1;
        d = try self.enter(fork.rest[0]);
        if (fork.rest.len == 1) {
            _ = forks.pop();
        } else forks.items[forks.items.len - 1].rest = fork.rest[1..];
    }
}

test "symbolic returns retain shared expression IDs independently of graph analysis" {
    const t = std.testing;
    const compiler = @import("../compiler.zig");
    const input =
        \\fn branch(x:float)->float
        \\    a:=x*x
        \\    if x<0 then return a-1 end
        \\    if x==0 then return a+2 end
        \\    return a*3
        \\end
    ;
    var diagnostic: ?compiler.Diagnostic = null;
    var program = try compiler.compile(t.allocator, input, "returns.huak", .{}, &diagnostic);
    defer program.deinit();
    const index = for (program.functions, 0..) |f, i| {
        if (std.mem.eql(u8, f.name, "branch")) break i;
    } else return error.MissingFunction;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var solver: expr.Solver = .{ .arena = arena.allocator(), .scratch = t.allocator };
    var interpreter = (try bind(solver.arena, &program, &.{1}, .{ .bytecode = @intCast(index) }, .number, &solver)).?;
    const Returns = struct {
        const Facts = struct {};
        roots: [3]expr.Id = undefined,
        len: usize = 0,
        local: ?expr.Id = null,

        fn count(self: *const @This()) usize {
            return self.len;
        }

        fn observe(self: *@This(), _: *Facts, _: View, id: expr.Id) !void {
            try t.expect(self.local == null);
            self.local = id;
        }

        fn emit(self: *@This(), _: Facts, view: View, v: Value) !void {
            try t.expectEqual(self.len == 1, view.domain.contains(0));
            self.roots[self.len] = v.scalar;
            self.len += 1;
        }
    };
    var returns: Returns = .{};
    var ip: usize = 0;
    try interpreter.walk(.{ .low = -1, .high = 1 }, &ip, &returns);
    try t.expectEqual(3, returns.len);
    const graph = interpreter.terms.builder.program();
    for (returns.roots, [_]bc.types.units.Arithmetic{ .subtract, .add, .multiply }) |id, op| {
        const node = try graph.scalar(id);
        try t.expectEqual(op, node.op.arithmetic);
        try t.expectEqual(returns.local.?.index, node.data.inputs[0]);
    }
}
