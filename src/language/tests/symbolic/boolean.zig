//! Check the temporary blocks against ordinary VM execution.
const std = @import("std");
const t = std.testing;
const withVm = @import("test_vm.zig").withVm;
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const bc = @import("../../bytecode.zig");
const expr = @import("drawing").expr;
const analysis = @import("../../symbolic/analysis.zig");
const interpreter = @import("../../symbolic/interpreter.zig");

const source =
    \\fn mixed(x:float,y:float)->bool
    \\    return ((x<y)==1) or ((x>y)!=y/x)
    \\end
    \\different:=mixed
    \\fn compare(x:float,y:float)->bool
    \\    a:=x<y
    \\    b:=not a
    \\    c:=b==false
    \\    return not (true != c)
    \\end
    \\fn paired(x:float,y:float)->bool
    \\    a:=x>=0
    \\    b:=y>0
    \\    c:=(not a)==b
    \\    return c!=(not b)
    \\end
    \\fn alias(x:float,y:float)->bool
    \\    p:=x<=y
    \\    return (p==(not p)) or (p!=p)
    \\end
    \\fn guarded(x:float,y:float)->bool
    \\    p:=x!=0
    \\    if p and y/x>1 then return p end
    \\    return not p or y/x==1
    \\end
    \\fn eager(x:float,y:float)->bool
    \\    unused:=y/x>1
    \\    return true
    \\end
    \\fn band(x:float)->bool
    \\    a:=x<0
    \\    b:=x*x<=1
    \\    return not (a==b) and (b or a)
    \\end
    \\fn ink(x:float,y:float)->color
    \\    a:=x<y
    \\    b:=y>0.5
    \\    if (not a)!=b then return color.rgb(x,y,0) end
    \\    return color.rgb(0,x,y)
    \\end
    \\less:=compare
    \\pair:=paired
    \\same:=alias
    \\guard:=guarded
    \\discarded:=eager
    \\one:=band
    \\paint:=ink
;

const Stats = struct { relations: usize = 0, decisions: usize = 0, ip: usize = 0 };

fn predicate(comptime dim: usize, vm: *Machine, f: bc.types.Function, input: [dim]f64, stats: *Stats) !bool {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Engine = interpreter.With(analysis.Formula(dim, .conditional), void);
    var engine = (try Engine.bind(arena.allocator(), vm.program, vm.module_states, f, .boolean, .{}, {})).?;
    const flow = try Engine.Blocks.analyze(arena.allocator(), &engine, &stats.ip);
    for (flow.blocks) |b| if (b.exit == .branch) {
        stats.decisions += 1;
    };
    var work: usize = 512;
    const p = engine.terms.builder.program();
    const Pass = struct {
        point: expr.PointValues(dim),
        stats: *Stats,

        pub fn evaluate(self: *@This(), op: expr.Operand) !f64 {
            return self.point.evaluate(op);
        }
        pub fn bindSymbol(self: *@This(), id: expr.Id, from: u32) !void {
            return self.point.bindSymbol(id, from);
        }
        pub fn compare(self: *@This(), id: expr.Id) !bool {
            self.stats.relations += 1;
            return self.point.compare(id);
        }
    };
    var pass = Pass{ .point = .init(t.allocator, try p.bind(dim, engine.terms.variables), &work), .stats = stats };
    defer pass.point.deinit();
    try pass.point.start(input);
    const values = try arena.allocator().alloc(?bool, flow.definitions);
    const result = (try flow.run(&pass, values, &stats.ip)).?;
    return (try result.truth()).result(values).?;
}

fn checkLogic(_: void, _: *Runtime, vm: *Machine) !void {
    const samples = [_]f64{ -2, -1, -0.0, 0.25, 0.5, std.math.nextAfter(f64, 0.5, 1), 1, 2 };
    for ([_][]const u8{ "less", "pair", "same", "guard" }) |name| {
        const f = vm.getGlobal(name).?;
        for (samples) |x| for (samples) |y| {
            const actual = try vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } });
            var stats: Stats = .{};
            try t.expectEqual(actual.boolean, try predicate(2, vm, f.function, .{ x, y }, &stats));
            if (std.mem.eql(u8, name, "less") or std.mem.eql(u8, name, "same")) {
                try t.expectEqual(1, stats.relations);
                try t.expectEqual(0, stats.decisions);
            }
            if (std.mem.eql(u8, name, "guard") and x == 0) {
                try t.expectEqual(1, stats.relations);
                try t.expect(stats.decisions > 0);
            }
        };
    }
    const mixed = vm.getGlobal("different").?;
    var mixed_stats: Stats = .{};
    try t.expectError(error.DivisionByZero, predicate(2, vm, mixed.function, .{ 0, 1 }, &mixed_stats));
    try t.expect(try predicate(2, vm, mixed.function, .{ 1, 1 }, &mixed_stats));
    try t.expectEqual(0, mixed_stats.decisions);
    const tiny = std.math.floatTrueMin(f64);
    var overflow: Stats = .{};
    try t.expectError(error.NonFinite, predicate(2, vm, vm.getGlobal("guard").?.function, .{ tiny, 1 }, &overflow));
    const eager = vm.getGlobal("discarded").?.function;
    var stats: Stats = .{};
    try t.expectError(error.DivisionByZero, predicate(2, vm, eager, .{ 0, 1 }, &stats));
    try t.expectEqual(.greater, vm.program.functions[eager.target().bytecode].logicalEvent(stats.ip).?.op);
}

test "symbolic boolean locals, equality, negation, short circuit and eager comparisons agree with VM" {
    for ([_]bool{ false, true }) |optimize| try withVm(source, optimize, {}, checkLogic);
}

fn checkInterval(_: void, _: *Runtime, vm: *Machine) !void {
    const f = vm.getGlobal("one").?;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ip: usize = 0;
    const result = try @import("../../partition.zig").analyze(arena.allocator(), t.allocator, vm.program, vm.module_states, f.function, .{ .low = -2, .high = 2 }, .solve, &ip);
    try t.expectEqual(.complete, result.status);
    try t.expect(!result.estimated);
    for ([_]f64{ -1, 0, 1 }) |cut| {
        for ([_]f64{ std.math.nextAfter(f64, cut, -2), cut, std.math.nextAfter(f64, cut, 2) }) |x| {
            const actual = try vm.invokeFunction(f, &.{.{ .number = x }});
            var matches: usize = 0;
            for (result.intervals) |d| matches += @intFromBool(d.contains(x));
            try t.expectEqual(@as(usize, @intFromBool(actual.boolean)), matches);
            var stats: Stats = .{};
            try t.expectEqual(actual.boolean, try predicate(1, vm, f.function, .{x}, &stats));
        }
    }
}

test "symbolic boolean interval and conditional specializations agree at adjacent floats" {
    for ([_]bool{ false, true }) |optimize| try withVm(source, optimize, {}, checkInterval);
}

fn checkReturns(_: void, _: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Engine = interpreter.With(analysis.Formula(2, .conditional), void);
    var engine = (try Engine.bind(arena.allocator(), vm.program, vm.module_states, vm.getGlobal("less").?.function, .boolean, .{}, {})).?;
    var ip: usize = 0;
    const flow = try Engine.Blocks.analyze(arena.allocator(), &engine, &ip);
    const v = flow.blocks[0].exit.returned;
    var values: [1]?bool = undefined;
    try t.expectEqual(1, flow.definitions);
    try t.expectEqual(.less, engine.function.logicalEvent(flow.operations[0].ip).?.op);
    try t.expectError(error.Unsupported, v.operand());
    try t.expectError(error.Unsupported, v.store(.number));
    const condition = try v.truth();
    try t.expectEqual(0, condition.positive);
    const p = engine.terms.builder.program();
    try t.expectEqual(3, p.nodes.len);
    var work: usize = 64;
    var box = expr.Bounds(2).init(t.failing_allocator, try p.bind(2, engine.terms.variables), &work);
    defer box.deinit();
    try box.start(.{ .{ .lo = 0, .hi = 1 }, .{ .lo = 1, .hi = 2 } });
    _ = try flow.run(&box, &values, &ip);
    try t.expectEqual(null, condition.result(&values));
    try t.expectEqual(null, condition.negate().result(&values));
    try box.start(.{ .{ .lo = 0, .hi = 0.5 }, .{ .lo = 1, .hi = 2 } });
    _ = try flow.run(&box, &values, &ip);
    try t.expect(condition.result(&values).?);
    try t.expect(!condition.negate().result(&values).?);
    try t.expectEqual(condition, condition.negate().negate());
}

test "symbolic boolean returns retain the original atom and ternary box evidence" {
    for ([_]bool{ false, true }) |optimize| try withVm(source, optimize, {}, checkReturns);
}

fn checkInk(_: void, rt: *Runtime, vm: *Machine) !void {
    const Program = @import("../../color/program.zig").Program(analysis.Formula(2, .conditional));
    const f = vm.getGlobal("paint").?;
    const samples = [_]f64{ 0, 0.25, 0.5, 1 };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ip: usize = 0;
    var work: usize = 4096;
    const program = try Program.bind(a, rt, vm, f.function, &ip);
    const flow = program.plan;
    const graph = program.graph;
    const results = try a.alloc(?bool, flow.definitions);
    var values = @TypeOf(graph).Values.init(t.allocator, graph, &work);
    defer values.deinit();
    for (samples) |x| for (samples) |y| {
        try values.start(.{ x, y });
        const root = (try flow.run(&values, results, &ip)).?;
        const expected = try vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } });
        try t.expectEqual(try rt.color(expected), try values.evaluate(root));
    };
}

test "symbolic boolean decisions reach the same color roots without a second boolean model" {
    for ([_]bool{ false, true }) |optimize| try withVm(source, optimize, {}, checkInk);
}

test "symbolic returns retain shared expression IDs independently of graph analysis" {
    const Scalar = interpreter.Scalar;
    const Value = Scalar.Value;
    const View = Scalar.View;

    const compiler = @import("../../compiler.zig");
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
    var engine = (try Scalar.bind(solver.arena, &program, &.{1}, .{ .bytecode = @intCast(index) }, .number, .{ .solver = &solver }, {})).?;
    const Returns = struct {
        pub const Facts = struct {};
        roots: [3]expr.Id = undefined,
        len: usize = 0,
        local: ?expr.Id = null,

        pub fn count(self: *const @This()) usize {
            return self.len;
        }

        pub fn observe(self: *@This(), _: *Facts, _: View, id: expr.Id) !void {
            try t.expect(self.local == null);
            self.local = id;
        }

        pub fn emit(self: *@This(), _: Facts, view: View, v: Value) !void {
            try t.expectEqual(self.len == 1, view.domain.contains(0));
            self.roots[self.len] = v.scalar;
            self.len += 1;
        }
    };
    var returns: Returns = .{};
    var ip: usize = 0;
    try engine.walk(.{ .low = -1, .high = 1 }, &ip, &returns);
    try t.expectEqual(3, returns.len);
    const graph = engine.terms.builder.program();
    for (returns.roots, [_]bc.types.units.Arithmetic{ .subtract, .add, .multiply }) |id, op| {
        const node = try graph.scalar(id);
        try t.expectEqual(op, node.op.arithmetic);
        try t.expectEqual(returns.local.?.index, node.data.inputs[0]);
    }
}

fn checkBudget(_: void, _: *Runtime, vm: *Machine) !void {
    const Engine = interpreter.With(analysis.Formula(2, .conditional), void);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = vm.getGlobal("guard").?.function;
    var engine = (try Engine.bind(arena.allocator(), vm.program, vm.module_states, f, .boolean, .{}, {})).?;
    var ip: usize = 0;
    const saved_len = engine.frame.items.len;
    const physical = engine.function.code.len;
    const logical = engine.function.firstStep(physical);
    try t.expect(physical < logical);
    for ([_]usize{ 0, physical, logical - 1 }) |budget| {
        engine.budget.remaining = budget;
        try t.expectError(error.ExpressionLimit, Engine.Blocks.analyze(t.failing_allocator, &engine, &ip));
        try t.expectEqual(budget, engine.budget.remaining);
        try t.expectEqual(0, ip);
        try t.expectEqual(0, engine.pc);
        try t.expectEqual(saved_len, engine.frame.items.len);
    }
    engine.budget.remaining = Engine.max_work;
    const flow = try Engine.Blocks.analyze(arena.allocator(), &engine, &ip);
    try t.expect(flow.work > 0);
}

test "symbolic boolean block analysis charges work before mutating a frame" {
    try withVm(source, false, {}, checkBudget);
}

fn resultBudget(_: void, _: *Runtime, vm: *Machine) !void {
    const Engine = interpreter.With(analysis.Formula(2, .conditional), void);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = vm.getGlobal("guard").?.function;
    var engine = (try Engine.bind(arena.allocator(), vm.program, vm.module_states, f, .boolean, .{}, {})).?;
    var ip: usize = 0;
    engine.budget.remaining = 3;
    try t.expectError(error.ExpressionLimit, Engine.Blocks.analyze(t.failing_allocator, &engine, &ip));
    engine.budget.remaining = 4; // Two loads, comparison, return. The result check has a location only.
    const flow = try Engine.Blocks.analyze(arena.allocator(), &engine, &ip);
    try t.expectEqual(0, engine.budget.remaining);
    try t.expectEqual(.less, engine.function.logicalEvent(flow.operations[0].ip).?.op);
    try t.expectEqual(.return_value, engine.function.logicalEvent(ip).?.op);
}

test "symbolic expansion checks retain locations without charging the result twice" {
    const script =
        \\expand_block check()->bool; ...; end
        \\fn below(x:float,y:float)->bool; check() do x<y end; end
        \\guard:=below
    ;
    for ([_]bool{ false, true }) |optimize| try withVm(script, optimize, {}, resultBudget);
}
