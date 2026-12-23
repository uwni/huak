//! Validate sharing on real optimized and unoptimized bytecode. All
//! points reuse one analysis, including its block parameters.
const std = @import("std");
const t = std.testing;
const bc = @import("../../bytecode.zig");
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");
const expr = @import("drawing").expr;
const Engine = @import("../../symbolic/interpreter.zig").With(@import("../../symbolic/analysis.zig").Formula(2, .conditional), void);
const withVm = @import("test_vm.zig").withVm;
const Allocator = std.mem.Allocator;

const Bound = struct {
    flow: Engine.Blocks,
    axes: expr.Bindings(2),
    instructions: usize,
    code: []const bc.Instruction,

    fn analyze(a: Allocator, vm: *Machine, f: bc.types.Function) !Bound {
        var engine = (try Engine.bind(a, vm.program, vm.module_states, f, .boolean, .{}, {})).?;
        var ip: usize = 0;
        const flow = try Engine.Blocks.analyze(a, &engine, &ip);
        return .{
            .flow = flow,
            .axes = try engine.terms.builder.program().bind(2, engine.terms.variables),
            .instructions = Engine.max_work - engine.remaining,
            .code = engine.function.code,
        };
    }

    fn validate(self: Bound, vm: *Machine, f: bc.Value, samples: []const f64) !void {
        const values = try t.allocator.alloc(?bool, self.flow.definitions);
        defer t.allocator.free(values);
        var work: usize = 1_000_000;
        var pass = expr.PointValues(2).init(t.allocator, self.axes, &work);
        defer pass.deinit();
        for (samples) |x| for (samples) |y| {
            try pass.start(.{ x, y });
            var ip: usize = 0;
            const v = (try self.flow.run(&pass, values, &ip)).?;
            const expected = try vm.invokeFunction(f, &.{ .{ .number = x }, .{ .number = y } });
            try t.expectEqual(expected.boolean, (try v.truth()).result(values).?);
            try t.expectEqual(.return_value, self.code[ip].op);
        };
    }

    fn branches(self: Bound) usize {
        var n: usize = 0;
        for (self.flow.blocks) |b| n += @intFromBool(b.exit == .branch);
        return n;
    }
};

const source =
    \\fn join(x:float,y:float)->bool
    \\    p:=x>0
    \\    q:=y>0
    \\    u:=block
    \\        if p then return not q end
    \\        if q then return true end
    \\        return x<y
    \\    end
    \\    return (u==p)!=(q and x!=y)
    \\end
    \\fn shared(x:float,y:float)->bool
    \\    p:=x<0
    \\    q:=y<0
    \\    if p then
    \\        if not q then return false end
    \\    else
    \\        if not q then return true end
    \\    end
    \\    if q then return p end
    \\    return 1/(x-x)>0
    \\end
    \\fn diamond(x:float,y:float)->bool
    \\    p:=x!=0
    \\    s:=x*y
    \\    if p then
    \\        a:=y/x
    \\        if not p then return false end
    \\    else
    \\        b:=x+y
    \\    end
    \\    return p==(s>0)
    \\end
    \\fn nested(x:float,y:float)->bool
    \\    a:=x<0
    \\    return (a and y/x>0) or ((not a) and (x>y or (y>=0 and x<=y)))
    \\end
    \\fn same(x:float,y:float)->bool
    \\    p:=y<0
    \\    r:=block
    \\        if x<0 then return p end
    \\        return p
    \\    end
    \\    return r==p
    \\end
    \\fn fail(x:float,y:float)->bool
    \\    if x==0 then return true end
    \\    v:=1/0
    \\    return y<v
    \\end
    \\fn pieces(x:float,y:float)->bool
    \\    v:=block
    \\        if x<0 then return x end
    \\        return y
    \\    end
    \\    return v>0
    \\end
    \\fn ignored(x:float,y:float)->bool
    \\    if x<0 then unused:=1/y end
    \\    return true
    \\end
    \\fn paint(x:float,y:float)->color
    \\    a:=x!=0 and y/x>1
    \\    b:=y!=0 and x/y<1
    \\    r:=color.rgb(x*x,y,0)
    \\    if a==b then return r end
    \\    if x<0 then return color.rgb(2,0,0) end
    \\    return color.rgb(y,x,1)
    \\end
    \\branch_ink:=paint
    \\eager:=ignored
    \\many:=join
    \\facts:=shared
    \\alias:=diamond
    \\compound:=nested
    \\same_result:=same
    \\bad:=fail
    \\select_number:=pieces
;

fn checkJoins(_: void, _: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "many", "facts", "alias", "compound", "same_result", "select_number" }) |name| {
        const f = vm.getGlobal(name).?;
        const bound = try Bound.analyze(arena.allocator(), vm, f.function);
        try bound.validate(vm, f, &.{ -2, -1, -0.0, 0.0, 0.5, 1, 2 });
        if (std.mem.eql(u8, name, "many")) {
            var found = false;
            for (bound.flow.blocks) |b| {
                if (b.parameters.stride == 3 and b.parameters.booleans == 1) found = true;
            }
            try t.expect(found);
        }
        if (std.mem.eql(u8, name, "facts")) {
            // Both surviving predecessors imply q. The last test and
            // its unreachable division need no extra control edge.
            try t.expectEqual(3, bound.branches());
            for (bound.axes.program.nodes) |n| if (n.op == .arithmetic) try t.expect(n.op.arithmetic != .divide);
        }
        if (std.mem.eql(u8, name, "alias")) try t.expectEqual(1, bound.branches());
        if (std.mem.eql(u8, name, "same_result")) try t.expectEqual(0, bound.flow.inputs.predicates.len);
    }
}

test "symbolic blocks merge local and stack booleans, intersect path facts and retain shared aliases" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkJoins);
}

fn checkFrozen(_: void, _: *Runtime, vm: *Machine) !void {
    for ([_][]const u8{ "many", "facts", "alias", "select_number" }) |name| {
        const f = vm.getGlobal(name).?;
        var output = std.heap.ArenaAllocator.init(t.allocator);
        defer output.deinit();
        var retained = t.FailingAllocator.init(output.allocator(), .{ .fail_index = 1 });
        const result = frozen: {
            var scratch = std.heap.ArenaAllocator.init(t.allocator);
            defer scratch.deinit();
            var b = try Bound.analyze(scratch.allocator(), vm, f.function);
            const original = b.axes.program;
            var failure = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
            try t.expectError(error.OutOfMemory, b.flow.freeze(failure.allocator(), &b.axes));
            try t.expectEqual(original.nodes.ptr, b.axes.program.nodes.ptr);
            try b.flow.freeze(retained.allocator(), &b.axes);
            try t.expectEqual(original.owner, b.axes.program.owner);
            try t.expect(original.nodes.ptr != b.axes.program.nodes.ptr);
            try t.expectEqual(1, retained.allocations);
            break :frozen b;
        };
        for (result.flow.blocks, 0..) |block, i| switch (block.exit) {
            .jump => |edge| try t.expect(i < edge.target and edge.target < result.flow.blocks.len),
            .branch => |b| for ([_]@TypeOf(b.yes){ b.yes, b.no }) |edge|
                try t.expect(i < edge.target and edge.target < result.flow.blocks.len),
            .returned, .failure => {},
        };
        try result.validate(vm, f, &.{ -1, -0.0, 0, 1 });
    }
}

test "symbolic block freeze preserves a single scalar owner, forward edges and argument ordinals" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkFrozen);
}

fn checkErrors(_: void, _: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const bound = try Bound.analyze(arena.allocator(), vm, vm.getGlobal("bad").?.function);
    var ip: usize = 0;
    var work: usize = 100;
    const values = try arena.allocator().alloc(?bool, bound.flow.definitions);
    var pass = expr.PointValues(2).init(t.allocator, bound.axes, &work);
    defer pass.deinit();
    try pass.start(.{ 0, 1 });
    try t.expect((try (try bound.flow.run(&pass, values, &ip)).?.truth()).known);
    try pass.start(.{ 1, 1 });
    try t.expectError(error.DivisionByZero, bound.flow.run(&pass, values, &ip));
    try t.expectEqual(.divide, bound.code[ip].op);
    var box = expr.Bounds(2).init(t.allocator, bound.axes, &work);
    defer box.deinit();
    try box.start(.{ .{ .lo = -1, .hi = 1 }, .{ .lo = 0, .hi = 1 } });
    try t.expectEqual(null, try bound.flow.run(&box, values, &ip));
    try t.expectEqual(.jump_if_false, bound.code[ip].op);
    const eager = try Bound.analyze(arena.allocator(), vm, vm.getGlobal("eager").?.function);
    var other = expr.PointValues(2).init(t.allocator, eager.axes, &work);
    defer other.deinit();
    try other.start(.{ 1, 0 });
    try t.expect((try (try eager.flow.run(&other, values, &ip)).?.truth()).known);
    try other.start(.{ -1, 0 });
    try t.expectError(error.DivisionByZero, eager.flow.run(&other, values, &ip));
    try t.expectEqual(.store_local, eager.code[ip].op);
}

test "symbolic blocks defer branch-local failures and suspend a box at the undecided jump" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkErrors);
}

fn checkChain(n: usize, _: *Runtime, vm: *Machine) !void {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f = vm.getGlobal("chain").?;
    const bound = try Bound.analyze(arena.allocator(), vm, f.function);
    const flow = bound.flow;
    try t.expectEqual(n, bound.branches());
    try t.expectEqual(2 * n + 1, flow.blocks.len);
    try t.expectEqual(2 * n, flow.inputs.predicates.len);
    try t.expectEqual(4 * n - 1, flow.definitions);
    var choices: usize = 0;
    for (flow.operations) |op| choices += @intFromBool(op.kind == .select);
    try t.expectEqual(n - 1, choices);
    try t.expect(bound.instructions <= bound.code.len);
    try t.expect(flow.work <= 16 * n);
    try bound.validate(vm, f, &.{ -1, 0, 1, @as(f64, @floatFromInt(n)) });
}

test "symbolic successive diamonds and live boolean choices grow linearly" {
    for ([_]usize{ 8, 16, 32, 64, 128, 256, 512 }) |n| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(t.allocator);
        try text.appendSlice(t.allocator, "fn series(x:float,y:float)->bool\n");
        // Keep every result live through the last diamond.
        for (0..n) |i| try text.print(t.allocator, "p{d}:=x>{d} and y<={d}\n", .{ i, i, i });
        try text.appendSlice(t.allocator, "r0:=p0\n");
        for (1..n) |i| try text.print(t.allocator, "r{d}:=r{d}==p{d}\n", .{ i, i - 1, i });
        try text.print(t.allocator, "return r{d}\nend\nchain:=series\n", .{n - 1});
        for ([_]bool{ false, true }) |opt| try withVm(text.items, opt, n, checkChain);
    }
}

fn checkColors(_: void, rt: *Runtime, vm: *Machine) !void {
    const Program = @import("../../color/program.zig").Program(@import("../../symbolic/analysis.zig").Formula(2, .conditional));
    const f = vm.getGlobal("branch_ink").?;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ip: usize = 0;
    const program = try Program.bind(a, rt, vm, f.function, &ip);
    const flow = program.plan;
    const graph = program.graph;
    const values = try a.alloc(?bool, flow.definitions);
    var work: usize = 512;
    var pass = @TypeOf(graph).Values.init(t.allocator, graph, &work);
    defer pass.deinit();
    for ([_][2]f64{ .{ 0, 0 }, .{ 0, 1 }, .{ 0.5, 1 }, .{ 1, 1 }, .{ 1, 0 } }) |p| {
        try pass.start(p);
        const expected = try vm.invokeFunction(f, &.{ .{ .number = p[0] }, .{ .number = p[1] } });
        const root = (try flow.run(&pass, values, &ip)).?;
        try t.expectEqual(try @import("../../runtime/conversions.zig").color(rt, expected), try pass.evaluate(root));
    }
    try pass.start(.{ -0.25, 0.75 });
    try t.expectError(error.InvalidColor, flow.run(&pass, values, &ip));
    try t.expectEqual(.call_builtin, vm.program.functions[f.function.target().bytecode].code[ip].op);
    try pass.start(.{ 0, 0 });
    try t.expectError(error.ExpressionLimit, flow.run(&pass, values[0..0], &ip));
}

test "symbolic colors consume merged booleans and preserve guarded numeric operands" {
    for ([_]bool{ false, true }) |opt| try withVm(source, opt, {}, checkColors);
}

fn allocate(a: Allocator, vm: *Machine, f: bc.types.Function) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try Bound.analyze(arena.allocator(), vm, f);
}

fn failures(_: void, _: *Runtime, vm: *Machine) !void {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{ vm, vm.getGlobal("many").?.function });
}

test "symbolic block construction releases partial analyses on allocation failure" {
    try withVm(source, false, {}, failures);
}

fn exhausted(_: void, _: *Runtime, vm: *Machine) !void {
    // A legal function with all the remaining slots reserved for locals
    // cannot borrow a fresh budget for either side of a short circuit.
    const f = vm.getGlobal("compound").?.function;
    const code = vm.program.functions[f.target().bytecode];
    const memory = try t.allocator.alloc(bc.Type, @import("../../symbolic/Parameters.zig").max_slots);
    defer t.allocator.free(memory);
    @memset(memory, .number);
    @memcpy(memory[0..code.local_types.len], code.local_types);
    var full = code;
    full.local_types = memory;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var engine = (try Engine.bind(arena.allocator(), vm.program, vm.module_states, f, .boolean, .{}, {})).?;
    engine.function = &full;
    var ip: usize = 0;
    try t.expectError(error.ExpressionLimit, Engine.Blocks.analyze(arena.allocator(), &engine, &ip));
    try t.expectEqual(.jump_if_false, full.code[ip].op);

    // No edge needs any state budget for a straight-line body. Keep
    // bytecode operands wide until the local index has been validated.
    const last = @import("../../symbolic/Parameters.zig").max_slots - 1;
    var body = [_]bc.Instruction{
        .{ .op = .load_local, .a = 0 },
        .{ .op = .store_local, .a = last },
        .{ .op = .load_local, .a = last },
        .{ .op = .load_local, .a = 1 },
        .{ .op = .less },
        .{ .op = .return_value },
    };
    full.code = &body;
    for ([_]usize{ 0, 1, 2 }) |bad| {
        var linear = (try Engine.bind(arena.allocator(), vm.program, vm.module_states, f, .boolean, .{}, {})).?;
        linear.function = &full;
        if (bad == 0) {
            const flow = try Engine.Blocks.analyze(arena.allocator(), &linear, &ip);
            try t.expectEqual(0, flow.work);
        } else {
            body[bad].a = 0x10000 + last;
            defer body[bad].a = last;
            try t.expectError(error.Unsupported, Engine.Blocks.analyze(arena.allocator(), &linear, &ip));
            try t.expectEqual(bad, ip);
        }
    }
}

test "symbolic blocks enforce the slot budget and validate wide local indices" {
    try withVm(source, false, {}, exhausted);
}
