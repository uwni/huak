const std = @import("std");
const t = std.testing;
const withVm = @import("../symbolic/test_vm.zig").withVm;
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const expr = @import("drawing").expr;
const Color = @import("drawing").style.Color;
const ColorFunction = @import("../../color/function.zig").ColorFunction;
const analysis = @import("../../symbolic/analysis.zig");
const interpreter = @import("../../symbolic/interpreter.zig");
const Scalar = interpreter.With(analysis.Formula(2, .scalar), void);
const Program = @import("../../color/program.zig").Program;
const Graph = @import("../../color/graph.zig").ColorGraph;

fn Formula(comptime dim: usize) type {
    return Program(analysis.Formula(dim, .scalar));
}

fn expansion(_: void, rt: *Runtime, vm: *Machine) !void {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    const f = vm.getGlobal("paint").?;
    const expected = try rt.color(try vm.invokeFunction(f, &.{ .{ .number = 0.25 }, .{ .number = 0.5 } }));
    const unit = expr.partition.Interval{ .low = 0, .high = 1 };
    const line = try ColorFunction(1).bind(a, rt, vm, vm.getGlobal("slice").?.function, unit, &ip);
    try t.expectEqual(expected, try line.sample(0.5));
    const plane = try ColorFunction(2).bind(a, rt, vm, f.function, .{ unit, unit }, &ip);
    try t.expectEqual(expected, try plane.sample(.{ 0.25, 0.5 }));
    const formula = try Formula(2).bind(a, rt, vm, f.function, &ip);
    try t.expectEqual(2, formula.plan.checks.len);

    const Colors = @import("../../color/expressions.zig").Colors(analysis.Formula(2, .conditional));
    const extra = try Colors.init(a, a, rt, vm, f.function);
    var engine = (try Colors.Interpreter.bind(a, vm.program, vm.module_states, f.function, .color, .{}, extra)).?;
    // One reorder and three stores share the pack location. The result is free.
    const budget = engine.function.firstStep(engine.function.code.len) + 4 - 1;
    engine.budget.remaining = budget - 1;
    try t.expectError(error.ExpressionLimit, Colors.Interpreter.Blocks.analyze(t.failing_allocator, &engine, &ip));
    engine.budget.remaining = budget;
    const plan = try Colors.Interpreter.Blocks.analyze(a, &engine, &ip);
    try t.expectEqual(0, engine.budget.remaining);
    try t.expectEqual(2, plan.operations.len);
    for (plan.operations) |op| try t.expectEqual(.bind_parameters, engine.function.logicalEvent(op.ip).?.op);

    const bad = vm.getGlobal("bad").?;
    try t.expectError(error.Unsupported, Formula(2).bind(a, rt, vm, bad.function, &ip));
    try t.expectEqual(.bind_parameters, vm.program.functions[bad.function.target().bytecode].logicalEvent(ip).?.op);
    try t.expectError(error.RuntimeFailed, vm.invokeFunction(bad, &.{ .{ .number = 0 }, .{ .number = 0 } }));
}

test "symbolic expansion binds color lists and observes fixed parameters once" {
    const script =
        \\expand_block ramp(u:float,v:float,colors:color...)->color
        \\    ...
        \\    color.sample(colors,u*v)
        \\end
        \\fn draw(x:float,y:float)->color
        \\    ramp(x,y,color.rgb(1,0,0),color.rgb(0,0,1)) do end
        \\end
        \\expand_block pass(colors:color...)->color; ...; end
        \\fn wrong(x:float,y:float;c:any=1)->color
        \\    pass(c) do color.rgb(x,y,0) end
        \\end
        \\paint:=draw
        \\slice:=draw.with(0.25)
        \\bad:=wrong
    ;
    for ([_]bool{ false, true }) |optimize| try withVm(script, optimize, {}, expansion);
}

fn largePack(_: void, rt: *Runtime, vm: *Machine) !void {
    const Colors = @import("../../color/expressions.zig").Colors(analysis.Formula(2, .conditional));
    const Engine = Colors.Interpreter;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = vm.getGlobal("paint").?.function;
    var function = vm.program.functions[f.target().bytecode];
    const code = try a.alloc(@import("../../bytecode.zig").Instruction, Engine.max_work);
    const n = code.len - function.code.len - 2;
    @memset(code[0..n], .{ .op = .load_local, .a = 0 });
    code[n] = .{ .op = .make_list, .a = @intCast(n) };
    code[n + 1] = .{ .op = .pop };
    @memcpy(code[n + 2 ..], function.code);
    function.code = code;
    var ip: usize = 0;
    const extra = try Colors.init(a, a, rt, vm, f);
    var engine = (try Engine.bind(a, vm.program, vm.module_states, f, .color, .{}, extra)).?;
    engine.function = &function;
    const plan = try Engine.Blocks.analyze(a, &engine, &ip);
    try t.expectEqual(n, plan.operations.len);
    try t.expectEqual(0, engine.budget.remaining);

    // A malformed count must not reserve memory for a nonexistent window.
    var buffer: [8192]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    code[n].a = std.math.maxInt(u32);
    function.code = code[n..];
    const temp = fixed.allocator();
    var malformed = (try Engine.bind(temp, vm.program, vm.module_states, f, .color, .{}, extra)).?;
    malformed.function = &function;
    try t.expectError(error.Unsupported, Engine.Blocks.analyze(temp, &malformed, &ip));
}

test "symbolic pack limits include both legal and malformed list windows" {
    try withVm("fn draw(x:float,y:float)->color; color.rgb(0,0,0); end; paint:=draw", false, {}, largePack);
}

const source =
    \\fn surface(a:float,x:float,y:float;shift:float=0.125)->float
    \\    q:=x*y
    \\    return math.sqrt(q)+a*x-y+shift+math.min(x,y)+math.floor(y*4.0)
    \\end
    \\scalar:=surface.with(2)
    \\ramp:=[color.rgb(0,0,0),color.rgb(1,0,0),color.rgb(0,0,1),color.rgb(1,1,1)]
    \\S:=color.sample.with(gradient.source(ramp,levels:[0,0.25,0.25,1]))
    \\fn ink(a:float,x:float,y:float;alpha:float=0.75,flip:bool=true)->color
    \\    if flip and x<y then return color.rgb(0,0,0) end
    \\    c:=color.rgb(x,y,a,alpha)
    \\    return color.mix(c,S(x*y),math.abs(x-y))
    \\end
    \\paint:=ink.with(0.125,flip:false)
    \\slice:=paint.with(0.5)
    \\guard:=ink.with(0.125)
    \\fn skipped(x:float,y:float)->color
    \\    unused:=color.rgb(8*x*(1-y),0,0)
    \\    return color.rgb(x,y,0)
    \\end
    \\eager:=skipped
    \\fn integer(x:float,y:int)->float return x+y end
    \\bad:=integer
;

const samples = [_]f64{ 0, 0.25, std.math.nextAfter(f64, 0.5, 0), 0.5, std.math.nextAfter(f64, 0.5, 1), 0.75, 1 };

fn checkScalar(_: void, _: *Runtime, vm: *Machine) !void {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const f = vm.getGlobal("scalar").?;
    var engine = (try Scalar.bind(a, vm.program, vm.module_states, f.function, .number, .{}, {})).?;
    var ip: usize = 0;
    const result = try engine.build(&ip);
    const program = engine.terms.builder.program();
    const bindings = try program.bind(2, engine.terms.variables);
    var work: usize = 65536;
    var pass = expr.PointValues(2).init(t.allocator, bindings, &work);
    defer pass.deinit();
    for (samples) |x| {
        for (samples) |y| {
            try pass.start(.{ x, y });
            const expected = try vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } });
            try t.expectEqual(expected.number, try pass.evaluate(try result.root.operand()));
        }
    }
    try t.expectError(error.Unsupported, Scalar.bind(a, vm.program, vm.module_states, vm.getGlobal("bad").?.function, .number, .{}, {}));
    try t.expectError(error.Unsupported, Scalar.bind(a, vm.program, vm.module_states, vm.getGlobal("slice").?.function, .color, .{}, {}));
    try t.expectError(error.Unsupported, Scalar.bind(a, vm.program, vm.module_states, .{ .bytecode = f.function.target().bytecode }, .number, .{}, {}));
}

test "symbolic formula binds the two free slots, converts constants and preserves arithmetic order" {
    for ([_]bool{ false, true }) |optimize| try withVm(source, optimize, {}, checkScalar);
}

const Frozen = struct {
    arena: std.mem.Allocator,
    plane: Formula(2) = undefined,
    slice: Formula(1) = undefined,
    expected: [samples.len][samples.len]Color = undefined,

    fn prepare(self: *Frozen, rt: *Runtime, vm: *Machine) !void {
        const f = vm.getGlobal("paint").?;
        var ip: usize = 0;
        self.plane = try Formula(2).bind(self.arena, rt, vm, f.function, &ip);
        self.slice = try Formula(1).bind(self.arena, rt, vm, vm.getGlobal("slice").?.function, &ip);
        for (samples, &self.expected) |x, *row| {
            for (samples, row) |y, *v| {
                v.* = try rt.color(try vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } }));
            }
        }
    }
};

test "symbolic formula freezes both axes, named bindings and composed hard stops independently of VM lifetime" {
    for ([_]bool{ false, true }) |optimize| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        var f: Frozen = .{ .arena = arena.allocator() };
        try withVm(source, optimize, &f, Frozen.prepare);
        var work: usize = 65536;
        var plane = Graph(2).Values.init(t.allocator, f.plane.graph, &work);
        defer plane.deinit();
        var slice = Graph(1).Values.init(t.allocator, f.slice.graph, &work);
        defer slice.deinit();
        var box = Graph(2).Bounds.init(t.allocator, f.plane.graph, &work);
        defer box.deinit();
        try box.start(.{ .{ .lo = 0.25, .hi = 0.75 }, .{ .lo = 0.25, .hi = 0.75 } });
        const channels = try f.plane.evaluate(&box);
        for (samples, &f.expected) |x, *row| {
            for (samples, row) |y, expected| {
                try plane.start(.{ x, y });
                try t.expectEqual(expected, try f.plane.evaluate(&plane));
                if (x == 0.5) {
                    try slice.start(.{y});
                    try t.expectEqual(expected, try f.slice.evaluate(&slice));
                }
                if (x >= 0.25 and x <= 0.75 and y >= 0.25 and y <= 0.75) {
                    for (&channels, expected.values()) |*ch, v| try t.expect(ch.range.lo <= v and v <= ch.range.hi);
                }
            }
        }
    }
}

fn checkErrors(_: void, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var ip: usize = 0;
    const guard = vm.getGlobal("guard").?.function;
    try t.expectError(error.Unsupported, Formula(2).bind(arena.allocator(), rt, vm, guard, &ip));
    try t.expectEqual(.less, vm.program.functions[guard.target().bytecode].logicalEvent(ip).?.op);
    const f = try Formula(2).bind(arena.allocator(), rt, vm, vm.getGlobal("eager").?.function, &ip);
    var work: usize = 1024;
    var pass = Graph(2).Values.init(t.allocator, f.graph, &work);
    defer pass.deinit();
    try pass.start(.{ 0, 0 });
    try t.expectEqual(Color.black, try f.evaluate(&pass));
    try pass.start(.{ 0.5, 0.5 });
    try t.expectError(error.InvalidColor, f.evaluate(&pass));
}

test "symbolic formula declines input-dependent comparisons and retains eager failures" {
    try withVm(source, false, {}, checkErrors);
}

fn exercise(a: std.mem.Allocator, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var ip: usize = 0;
    const f = try Formula(2).bind(arena.allocator(), rt, vm, vm.getGlobal("paint").?.function, &ip);
    var work: usize = 1024;
    var pass = Graph(2).Values.init(a, f.graph, &work);
    defer pass.deinit();
    try pass.start(.{ 0.25, 1 });
    _ = try f.evaluate(&pass);
}

fn checkAllocations(_: void, rt: *Runtime, vm: *Machine) !void {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{ rt, vm });
}

test "symbolic color formula releases incomplete frozen results on allocation failure" {
    try withVm(source, true, {}, checkAllocations);
}

const decisions = source ++
    \\
    \\fn field(x:float,y:float;skip:bool=true)->color
    \\    if not skip then return color.rgb(1,0,0) end
    \\    if x<0 then unused:=1/0 end
    \\    p:=x<0.5 and y<0.75
    \\    u:=if p then x else y end
    \\    c:=if y<0.5 then S(u) else color.rgb(u,y,0) end
    \\    if p==(x<y) then return c end
    \\    return color.mix(c,S(x),u)
    \\end
    \\field_color:=field
;

const Decision = struct {
    const Field = ColorFunction(2);
    const grid = [_]f64{ 0, std.math.nextAfter(f64, 0.25, 0), 0.25, std.math.nextAfter(f64, 0.25, 1), 0.375, 0.5, 0.75, 1 };

    arena: std.mem.Allocator,
    bound: Field = undefined,
    expected: [grid.len][grid.len]Color = undefined,
    failure: usize = undefined,

    fn prepare(self: *Decision, rt: *Runtime, vm: *Machine) !void {
        const f = vm.getGlobal("field_color").?;
        const function = &vm.program.functions[f.function.target().bytecode];
        var ip: usize = 0;
        self.bound = try Field.bind(self.arena, rt, vm, f.function, .{ .{ .low = -1, .high = 1 }, .{ .low = 0, .high = 1 } }, &ip);
        const plan = self.bound.source.program.plan;
        try t.expect(plan.inputs.predicates.len != 0);
        try t.expectEqual(2, plan.inputs.targets.len);
        for (function.code, 0..) |ins, i| {
            if (ins.op == .divide) {
                self.failure = function.firstStep(i) + ins.address.operationOffset();
                break;
            }
        } else return error.MissingDivision;
        for (grid, &self.expected) |x, *row| {
            for (grid, row) |y, *v| {
                v.* = try rt.color(try vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } }));
            }
        }
    }
};

test "symbolic frozen decision graph outlives the engine and VM across points, boxes and path errors" {
    for ([_]bool{ false, true }) |optimize| {
        var out = std.heap.ArenaAllocator.init(t.allocator);
        defer out.deinit();
        var state: Decision = .{ .arena = out.allocator() };
        try withVm(decisions, optimize, &state, Decision.prepare);
        var work: usize = 65536;
        var points = try Decision.Field.Points.init(&state.bound, &work);
        defer points.deinit();
        var box = try Decision.Field.Boxes.init(&state.bound, &work);
        defer box.deinit();
        try t.expectError(error.DivisionByZero, points.evaluate(.{ -1, 0 }));
        try t.expectEqual(state.failure, points.ip);
        try t.expectError(error.Subdivide, box.evaluate(.{ .{ .lo = 0, .hi = 1 }, .{ .lo = 0, .hi = 1 } }));
        const channels = try box.evaluate(.{ .{ .lo = 0.3125, .hi = 0.4375 }, .{ .lo = 0.125, .hi = 0.25 } });
        for (Decision.grid, &state.expected) |x, *row| {
            for (Decision.grid, row) |y, expected| {
                try t.expectEqual(expected, try points.evaluate(.{ x, y }));
                try t.expectEqual(expected, try state.bound.sample(.{ x, y }));
                if (x == 0.375 and y >= 0.125 and y <= 0.25) {
                    for (&channels, expected.values()) |*ch, v| try t.expect(ch.range.lo <= v and v <= ch.range.hi);
                }
            }
        }
    }
}

const invalid =
    \\c:=[color.rgb(1,0,0),color.rgb(0,0,1)]
    \\bad:=color.sample.with(c,levels:[1,0])
    \\repeat:=color.sample.with(c,levels:[0,0])
    \\gradient_table:=gradient.source(c,levels:[0,0])
    \\overridden:=color.sample.with(gradient_table,levels:[0,1])
    \\recolored:=color.sample.with(gradient_table,space:"oklab")
    \\remapped:=color.sample.with(gradient.source(c,from:[0,1],to:[1,0]))
    \\fn local(x:float)->color return color.sample([color.rgb(1,0,0),color.rgb(0,0,1)],x,levels:[0,0]) end
    \\fn captured(x:float)->color return repeat(x) end
    \\fn replace(x:float)->color return repeat(x,levels:[0,1]) end
    \\fn direct(x:float)->color return bad(x) end
    \\fn fixed(x:float)->color return bad(0.5) end
    \\fn guarded(x:float,y:float)->color
    \\    if x<y then return bad(x) end
    \\    return color.sample(c,y)
    \\end
    \\table:=direct
    \\literal:=fixed
    \\inline_table:=local
    \\duplicate:=captured
    \\rebound:=replace
    \\choice:=guarded
;

fn checkTables(_: void, rt: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ip: usize = 0;
    const unit: ColorFunction(1).Domain = .{ .low = 0, .high = 1 };
    for ([_][]const u8{ "repeat", "overridden", "recolored" }) |name| {
        try t.expectError(error.InvalidStyle, ColorFunction(1).bind(a, rt, vm, vm.getGlobal(name).?.function, unit, &ip));
    }
    try t.expectError(error.Unsupported, ColorFunction(1).bind(a, rt, vm, vm.getGlobal("remapped").?.function, unit, &ip));
    const rebound = try ColorFunction(1).bind(a, rt, vm, vm.getGlobal("rebound").?.function, unit, &ip);
    try t.expectEqual(Color{ .r = 0.75, .b = 0.25 }, try rebound.sample(0.25));
    for ([_][]const u8{ "table", "literal", "inline_table", "duplicate" }) |name| {
        const f = vm.getGlobal(name).?.function;
        try t.expectError(error.InvalidStyle, Formula(1).bind(a, rt, vm, f, &ip));
        try t.expectError(error.InvalidStyle, ColorFunction(1).bind(a, rt, vm, f, unit, &ip));
    }
    const f = vm.getGlobal("choice").?;
    const blocks = try Program(analysis.Formula(2, .conditional)).bind(a, rt, vm, f.function, &ip);
    const values = try a.alloc(?bool, blocks.plan.definitions);
    var work: usize = 128;
    var pass = @TypeOf(blocks.graph).Values.init(t.allocator, blocks.graph, &work);
    defer pass.deinit();
    try pass.start(.{ 0.25, 0.75 });
    try t.expectError(error.InvalidStyle, blocks.plan.run(&pass, values, &ip));
    const failed = vm.program.functions[f.function.target().bytecode].logicalEvent(ip).?;
    try t.expect(failed.op == .call_value or failed.op == .call_builtin);
    try pass.start(.{ 0.75, 0.25 });
    const root = (try blocks.plan.run(&pass, values, &ip)).?;
    const expected = try vm.invokeFunction(f, &.{ .{ .number = 0.75 }, .{ .number = 0.25 } });
    const actual = try pass.evaluate(root);
    try t.expectEqual(try rt.color(expected), actual);
    const remaining = work;
    try t.expectEqual(actual, try pass.evaluate(root));
    try t.expectEqual(remaining, work);
}

test "symbolic plans report malformed palettes only when the sample executes" {
    for ([_]bool{ false, true }) |opt| try withVm(invalid, opt, {}, checkTables);
}

fn checkTarget(_: void, rt: *Runtime, vm: *Machine) !void {
    const f = vm.getGlobal("choice").?.function;
    const target = f.target().bytecode;
    const module = vm.program.functions[target].module;
    const saved = vm.module_states[module];
    defer vm.module_states[module] = saved;
    const Blocks = Program(analysis.Formula(2, .conditional));
    var ip: usize = 0;
    // Both invalid targets must fail before any graph or frame allocation.
    try t.expectError(error.Unsupported, Blocks.bind(t.failing_allocator, rt, vm, .{ .bytecode = @intCast(vm.program.functions.len) }, &ip));
    vm.module_states[module] = 0;
    try t.expectError(error.Unsupported, Blocks.bind(t.failing_allocator, rt, vm, f, &ip));
    vm.module_states[module] = 1;
    try t.expectError(error.OutOfMemory, Blocks.bind(t.failing_allocator, rt, vm, f, &ip));
}

test "symbolic binding checks the resolved target before allocating a frame" {
    try withVm(invalid, true, {}, checkTarget);
}
