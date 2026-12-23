//! A joined value remains usable by later operators on either a point
//! or a whole box. Compare both paths with ordinary compiled execution.
const std = @import("std");
const t = std.testing;
const expr = @import("drawing").expr;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const conversions = @import("../../runtime/conversions.zig");
const withVm = @import("test_vm.zig").withVm;
const Policy = @import("../../symbolic/analysis.zig").Formula(2, .conditional);
const Scalar = @import("../../symbolic/interpreter.zig").With(Policy, void);
const Colors = @import("../../color/expressions.zig").Colors(Policy);
const Program = @import("../../color/program.zig").Program(Policy);
const Allocator = std.mem.Allocator;

const source =
    \\fn value_at(x:float,y:float)->float
    \\    r:=block
    \\        if x<0 then return y/x end
    \\        if x==0 then return 0.25 end
    \\        return x*y
    \\    end
    \\    s:=block
    \\        if r<0 then return -r end
    \\        return r+y
    \\    end
    \\    return s*s+r
    \\end
    \\fn signed_zero(x:float,y:float)->float
    \\    return block
    \\        if x<y then return -0.0 end
    \\        return 0.0
    \\    end
    \\end
    \\fn raw_int(x:float,y:float)->float
    \\    v:=block
    \\        if x<y then return 9007199254740993 end
    \\        return 9007199254740992
    \\    end
    \\    return v-9007199254740992
    \\end
    \\fn tint(x:float,y:float)->color
    \\    u:=block
    \\        if x<0.5 then return x*x end
    \\        return y
    \\    end
    \\    c:=block
    \\        if y<0.25 then return color.rgb(x,u,0.25) end
    \\        if y<0.75 then return color.rgb(0,y,u,0.75) end
    \\        return color.rgb(1,0,0)
    \\    end
    \\    other:=color.sample([color.rgb(0,0,1),color.rgb(1,1,0)],u)
    \\    return color.mix(c,other,u)
    \\end
    \\fn hue(x:float,y:float)->color
    \\    a:=block
    \\        if x<y then return 120deg end
    \\        return x*300deg
    \\    end
    \\    return color.hsl(a,1,0.5,y)
    \\end
    \\fn safe(x:float,y:float)->color
    \\    a:=block
    \\        if x==0 then return color.rgb(1,y,0) end
    \\        return color.rgb(y/x,0,0)
    \\    end
    \\    return color.mix(a,a,y,space:"oklab")
    \\end
    \\curve:=value_at
    \\zero:=signed_zero
    \\exact:=raw_int
    \\tones:=tint
    \\wheel:=hue
    \\guarded:=safe
;

fn scalar(a: Allocator, vm: *Machine, f: bc.Value) !Scalar {
    return (try Scalar.bind(a, vm.program, vm.module_states, f.function, .number, .{}, {})).?;
}

fn colors(a: Allocator, rt: *Runtime, vm: *Machine, f: bc.Value) !Colors.Interpreter {
    const extra = try Colors.init(a, a, rt, vm, f.function);
    return (try Colors.Interpreter.bind(a, vm.program, vm.module_states, f.function, .color, .{}, extra)).?;
}

fn call(vm: *Machine, f: bc.Value, x: f64, y: f64) !bc.Value {
    return vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } });
}

fn enclosed(bound: *const expr.Bounds(2).Value, at: [2]f128, value: f64) !void {
    try t.expect(bound.range.lo <= value and value <= bound.range.hi);
    try t.expect(@abs(bound.poly.net.evaluate(f128, at) - value) <= bound.poly.uncertainty);
}

fn checkScalar(_: void, _: *Runtime, vm: *Machine) !void {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    var work: usize = 100000;
    const axis = [_]f64{ -1, -0.5, -0.0, 0, 0.125, 0.5, 1 };
    for ([_][]const u8{ "curve", "zero" }, [_]usize{ 5, 2 }) |name, n| {
        const f = vm.getGlobal(name).?;
        var engine = try scalar(a, vm, f);
        const flow = try Scalar.Blocks.analyze(a, &engine, &ip);
        try t.expectEqual(n, flow.inputs.sources.len);
        const axes = try engine.terms.builder.program().bind(2, engine.terms.variables);
        const values = try a.alloc(?bool, flow.definitions);
        var points = expr.PointValues(2).init(t.allocator, axes, &work);
        defer points.deinit();
        for (axis) |x| for (axis) |y| {
            try points.start(.{ x, y });
            const root = (try flow.run(&points, values, &ip)).?;
            const operand = try root.operand();
            const actual = try points.evaluate(operand);
            const expected = (try call(vm, f, x, y)).number;
            try t.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(actual)));
            const left = work;
            _ = try points.evaluate(operand);
            try t.expectEqual(left, work);
        };
        var bounds = expr.Bounds(2).init(t.allocator, axes, &work);
        defer bounds.deinit();
        try bounds.start(.{ .{ .lo = -1, .hi = 1 }, .point(0.5) });
        try t.expectEqual(null, try flow.run(&bounds, values, &ip));
        try t.expectEqual(.jump_if_false, engine.function.code[ip].op);
        try bounds.start(.{ .{ .lo = 0.125, .hi = 0.375 }, .{ .lo = 0.5, .hi = 1 } });
        const result = (try flow.run(&bounds, values, &ip)).?;
        const bound = try bounds.evaluate(try result.operand());
        try t.expect(!bound.estimated);
        for (0..9) |i| for (0..9) |j| {
            const u = @as(f64, @floatFromInt(i)) / 8;
            const v = @as(f64, @floatFromInt(j)) / 8;
            const expected = (try call(vm, f, 0.125 + u * 0.25, 0.5 + v * 0.5)).number;
            try enclosed(&bound, .{ u, v }, expected);
        };
    }
    const integers = vm.getGlobal("exact").?;
    try t.expectEqual(1, (try call(vm, integers, 0, 1)).number);
    var exact = try scalar(a, vm, integers);
    try t.expectError(error.Unsupported, Scalar.Blocks.analyze(a, &exact, &ip));
}

test "symbolic scalar block arguments preserve formulas, signed zero and exact integer boundaries" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkScalar);
}

fn twoLocals(_: void, _: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var engine = try scalar(a, vm, vm.getGlobal("curve").?);
    // Both arms define both locals. One join thus adds two writes and
    // two symbols, exceeding the layout estimate for each array.
    var f = engine.function.*;
    f.local_types = &.{ .number, .number, .number, .number };
    f.code = &.{
        .{ .op = .load_local, .a = 0 },
        .{ .op = .load_local, .a = 1 },
        .{ .op = .less },
        .{ .op = .jump_if_false, .a = 9 },
        .{ .op = .load_local, .a = 0 },
        .{ .op = .store_local, .a = 2 },
        .{ .op = .load_local, .a = 1 },
        .{ .op = .store_local, .a = 3 },
        .{ .op = .jump, .a = 13 },
        .{ .op = .load_local, .a = 1 },
        .{ .op = .store_local, .a = 2 },
        .{ .op = .load_local, .a = 0 },
        .{ .op = .store_local, .a = 3 },
        .{ .op = .load_local, .a = 2 },
        .{ .op = .load_local, .a = 3 },
        .{ .op = .subtract },
        .{ .op = .negate },
        .{ .op = .return_value },
    };
    engine.function = &f;
    var ip: usize = 0;
    const flow = try Scalar.Blocks.analyze(a, &engine, &ip);
    try t.expectEqual(2, flow.inputs.targets.len);
    try t.expectEqual(4, flow.inputs.sources.len);
    const axes = try engine.terms.builder.program().bind(2, engine.terms.variables);
    var work: usize = 100;
    var points = expr.PointValues(2).init(t.allocator, axes, &work);
    defer points.deinit();
    const values = try a.alloc(?bool, flow.definitions);
    for ([_][2]f64{ .{ -1, 2 }, .{ 3, 0.5 }, .{ 2, 2 } }) |pt| {
        try points.start(pt);
        const root = (try flow.run(&points, values, &ip)).?;
        try t.expectEqual(@abs(pt[0] - pt[1]), try points.evaluate(try root.operand()));
    }
}

test "symbolic joins can grow past one local per block" {
    try withVm(source, false, {}, twoLocals);
}

fn checkColors(_: void, rt: *Runtime, vm: *Machine) !void {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    var work: usize = 100000;
    for ([_][]const u8{ "tones", "wheel", "guarded" }, [_]usize{ 5, 2, 2 }) |name, n| {
        const f = vm.getGlobal(name).?;
        var engine = try colors(a, rt, vm, f);
        const program = try Program.borrow(a, &engine, &ip);
        const flow = program.plan;
        const graph = program.graph;
        try t.expectEqual(engine.terms.builder.nodes.items.ptr, graph.bindings.program.nodes.ptr);
        try t.expectEqual(engine.extra.graph.nodes.items.ptr, graph.nodes.ptr);
        const values = try a.alloc(?bool, flow.definitions);
        try t.expectEqual(n, flow.inputs.sources.len);
        var points = @TypeOf(graph).Values.init(t.allocator, graph, &work);
        defer points.deinit();
        if (std.mem.eql(u8, name, "tones")) {
            const id = flow.inputs.targets[1].ink;
            try points.start(.{ 0.5, 0.25 });
            try t.expectError(error.Unsupported, points.evaluate(id));
            try t.expectError(error.InvalidExpression, points.bindSymbol(id, id));
            _ = try flow.run(&points, values, &ip);
            try t.expectError(error.InvalidExpression, points.bindSymbol(id, 0));
            try points.start(.{ 0.25, 0.5 });
            try t.expectError(error.Unsupported, points.evaluate(id));
        }
        for (0..17) |i| for (0..17) |j| {
            const x = @as(f64, @floatFromInt(i)) / 16;
            const y = @as(f64, @floatFromInt(j)) / 16;
            try points.start(.{ x, y });
            if (std.mem.eql(u8, name, "guarded") and x > 0 and y > x) {
                try t.expectError(error.InvalidColor, flow.run(&points, values, &ip));
                try t.expectEqual(.store_local, engine.function.code[ip].op);
                continue;
            }
            const expected = try conversions.color(rt, try call(vm, f, x, y));
            const root = (try flow.run(&points, values, &ip)).?;
            try t.expectEqual(expected, try points.evaluate(root));
        };
        var bounds = @TypeOf(graph).Bounds.init(t.allocator, graph, &work);
        defer bounds.deinit();
        try bounds.start(.{ .{ .lo = 0, .hi = 1 }, .point(0.5) });
        try t.expectEqual(null, try flow.run(&bounds, values, &ip));
        if (std.mem.eql(u8, name, "tones")) {
            try bounds.start(.{ .{ .lo = 0.125, .hi = 0.375 }, .{ .lo = 0.25, .hi = 0.5 } });
            const root = (try flow.run(&bounds, values, &ip)).?;
            const channels = try bounds.evaluate(root);
            for (0..9) |i| for (0..9) |j| {
                const u = @as(f64, @floatFromInt(i)) / 8;
                const v = @as(f64, @floatFromInt(j)) / 8;
                const c = try conversions.color(rt, try call(vm, f, 0.125 + u * 0.25, 0.25 + v * 0.25));
                for (&channels, c.values()) |*ch, value| try enclosed(ch, .{ u, v }, value);
            };
        }
    }
}

test "symbolic color, angle and scalar arguments reuse only selected values across points and boxes" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkColors);
}

pub fn seriesBody(a: Allocator, n: usize, comptime ink: bool) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, if (ink) "p0:=color.rgb(x,y,0)\nr:=color.rgb(0,x,y)\n" else "p0:=x\n");
    for (0..n) |i| {
        try text.print(a, "p{d}:=block\nif x>{d} then ", .{ i + 1, @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)) });
        try text.print(a, if (ink)
            "return color.mix(p{d},r,0.25) end\nreturn color.mix(r,p{d},0.5)\nend\n"
        else
            "return p{d}+y end\nreturn p{d}-y\nend\n", .{ i, i });
    }
    try text.print(a, "return p{d}\n", .{n});
    return text.items;
}

const Series = struct { n: usize, ink: bool };

fn checkSeries(context: Series, rt: *Runtime, vm: *Machine) !void {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const f = vm.getGlobal("chain").?;
    var ip: usize = 0;
    const n = context.n;
    inline for (.{ false, true }) |ink| if (context.ink == ink) {
        var engine = if (ink) try colors(a, rt, vm, f) else try scalar(a, vm, f);
        const program = if (ink) try Program.borrow(a, &engine, &ip) else .{
            .plan = try Scalar.Blocks.analyze(a, &engine, &ip),
            .graph = try engine.terms.builder.program().bind(2, engine.terms.variables),
        };
        const flow = program.plan;
        const graph = program.graph;
        const Pass = if (ink) @TypeOf(graph).Values else expr.PointValues(2);
        const values = try a.alloc(?bool, flow.definitions);
        try t.expectEqual(n, flow.inputs.targets.len);
        try t.expectEqual(2 * n, flow.inputs.sources.len);
        try t.expectEqual(n, flow.definitions);
        try t.expectEqual(3 * n + 1, flow.blocks.len);
        try t.expect(flow.work <= 16 * n);
        try t.expect(Scalar.max_work - engine.remaining <= engine.function.code.len);
        var work: usize = 0;
        var pass = Pass.init(t.allocator, graph, &work);
        defer pass.deinit();
        for ([_]f64{ 0, 1, 0.5, 0.125, 0.875 }) |x| {
            try pass.start(.{ x, 0.375 });
            work = 8 * n + 8;
            const root = (try flow.run(&pass, values, &ip)).?;
            const expected = try call(vm, f, x, 0.375);
            if (ink) {
                try t.expectEqual(try conversions.color(rt, expected), try pass.evaluate(root));
            } else {
                try t.expectEqual(expected.number, try pass.evaluate(try root.operand()));
            }
        }
    };
}

test "symbolic scalar and color diamonds use one new symbol each with a linear execution budget" {
    inline for (.{ false, true }) |ink| {
        for ([_]usize{ 8, 64, 512 }) |n| {
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const text = try a.print("fn series(x:float,y:float)->{s}\n{s}end\nchain:=series\n", .{
                if (ink) "color" else "float", try seriesBody(a, n, ink),
            });
            for ([_]bool{ false, true }) |opt| try withVm(text, opt, Series{ .n = n, .ink = ink }, checkSeries);
        }
    }
}

fn measureFrozen(size: *usize, rt: *Runtime, vm: *Machine) !void {
    var out = std.heap.ArenaAllocator.init(t.allocator);
    defer out.deinit();
    var counter = t.FailingAllocator.init(out.allocator(), .{ .fail_index = 1 });
    var ip: usize = 0;
    const p = try Program.bind(counter.allocator(), rt, vm, vm.getGlobal("chain").?.function, &ip);
    try t.expectEqual(2, p.plan.blocks.len);
    try t.expectEqual(0, p.plan.operations.len);
    try t.expectEqual(0, p.plan.definitions);
    try t.expectEqual(2, p.graph.bindings.program.nodes.len);
    try t.expectEqual(1, p.graph.nodes.len);
    size.* = counter.allocated_bytes;
}

test "symbolic frozen storage is independent of the number of skipped blocks" {
    var bytes: [2]usize = undefined;
    for ([_]usize{ 1, 512 }, &bytes) |n, *size| {
        var scratch = std.heap.ArenaAllocator.init(t.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const text = try a.print(
            \\fn pruned(x:float,y:float;enabled:bool=false)->color
            \\    if enabled then
            \\        {s}
            \\    end
            \\    return color.rgb(x,y,0)
            \\end
            \\chain:=pruned
        , .{try seriesBody(a, n, true)});
        try withVm(text, true, size, measureFrozen);
    }
    try t.expectEqual(bytes[0], bytes[1]);
}

fn allocate(backing: Allocator, rt: *Runtime, vm: *Machine) !void {
    const saved = rt.gpa;
    rt.gpa = backing;
    defer rt.gpa = saved;
    var scratch = std.heap.ArenaAllocator.init(backing);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    const program = try Program.bind(a, rt, vm, vm.getGlobal("tones").?.function, &ip);
    const flow = program.plan;
    const graph = program.graph;
    var work: usize = 512;
    var pass = @TypeOf(graph).Bounds.init(backing, graph, &work);
    defer pass.deinit();
    const values = try a.alloc(?bool, flow.definitions);
    try pass.start(.{ .point(0.375), .point(0.5) });
    _ = try pass.evaluate((try flow.run(&pass, values, &ip)).?);
}

fn checkFailures(_: void, rt: *Runtime, vm: *Machine) !void {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{ rt, vm });
}

test "symbolic graph parameter construction and binding release partial allocations" {
    try withVm(source, false, {}, checkFailures);
}

fn checkRows(_: void, rt: *Runtime, vm: *Machine) !void {
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var engine = try colors(a, rt, vm, vm.getGlobal("tones").?);
    const Frame = @import("../../symbolic/block_frame.zig").Context(Colors.Interpreter);
    var frame = try Frame.init(&engine, a, .{}, 64);
    const x: Colors.Value = .{ .number = .{ .scalar = engine.terms.variables[0] } };
    const y: Colors.Value = .{ .number = .{ .scalar = engine.terms.variables[1] } };
    const red = try engine.extra.add(.{ .fixed = .{ .r = 1 } });
    const blue = try engine.extra.add(.{ .fixed = .{ .b = 1 } });
    const yes: Colors.Value = .fromPredicate(.{ .known = true });
    const no: Colors.Value = .fromPredicate(.{ .known = false });
    const edges = [_]Frame.Incoming{
        try frame.exit(&.{ x, yes, red, y, x, no }),
        try frame.exit(&.{ y, no, blue, x, x, yes }),
    };
    var stack: [6]Colors.Value = undefined;
    const params = try frame.enter(0, &edges, &stack);
    try t.expectEqual(2, params.booleans);
    try t.expectEqual(3, params.symbols);
    try t.expect(stack[4].identical(x));
    const columns = frame.table.columns();
    const graph = try engine.extra.graph.view(engine.terms.builder.program(), engine.terms.variables);
    var work: usize = 32;
    var p = @TypeOf(graph).Values.init(t.allocator, graph, &work);
    defer p.deinit();
    var values: [2]?bool = undefined;
    for (edges, 0..) |edge, i| {
        const ordinal: u32 = @intCast(i);
        try p.start(.{ 0.25, 0.75 });
        params.bindBooleans(columns.predicates, ordinal, &values, 0);
        try params.bindSymbols(&columns, ordinal, &p);
        for (stack, edge.stack) |got, from| {
            if (from.predicate()) |flag| {
                try t.expectEqual(flag.known, got.predicate().?.result(&values).?);
            } else if (from == .ink) {
                try t.expectEqual(try p.evaluate(from.ink), try p.evaluate(got.ink));
            } else {
                try t.expectEqual(try p.scalars.evaluate(try from.number.operand()), try p.scalars.evaluate(try got.number.operand()));
            }
        }
    }
}

test "symbolic stack joins give mixed rows the same predecessor order" {
    try withVm(source, false, {}, checkRows);
}
