//! Inspect expression references and virtual windows before optimization or
//! register assignment can fold, rename or eliminate their definitions.
const std = @import("std");
const bc = @import("../../bytecode.zig");
const compilation = @import("../../compiler.zig");
const lowering = @import("../../compiler/lowering.zig");
const Compiler = @import("../../compiler/Compiler.zig");
const Context = @import("../../compiler/Context.zig");
const expressions = @import("../../compiler/expressions.zig");
const symbols = @import("../../compiler/symbols.zig");
const testing = @import("testing.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

fn initCompiler(alloc: std.mem.Allocator, input: []const u8) !Compiler {
    const graph = try parse(alloc, input);
    const build = try alloc.create(lowering.Build);
    build.* = .{
        .allocator = alloc,
        .syntax_allocator = alloc,
        .graph = graph,
        .modules = try alloc.alloc(bc.Module, 1),
        .environments = try alloc.alloc(symbols.Environment, 1),
        .precedence = .init(alloc),
    };
    return Compiler.init(alloc, graph.diagnostic, graph.units.items[0], 0, build);
}

test "type queries allocate no persistent literal payloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var compiler = try initCompiler(arena.allocator(),
        \\block
        \\    words := {"key": "value"}
        \\    curve := (0mm,0mm)--(1mm,2mm)~~(3mm,4mm)
        \\    theme := typ.module[#let style(b) = b]
        \\    typ.show theme . style
        \\    typ[ok]
        \\end
    );
    compiler.allocator = std.testing.failing_allocator;
    compiler.build.allocator = std.testing.failing_allocator;
    const expr = compiler.environment.unit.script.statements[0].value.expression;
    const result = try @import("../../compiler/specialize.zig").evalTypeOf(&compiler, null, expr);
    try equal(bc.Type.text, result);
    try equal(0, compiler.build.constants.items.len);
}

test "expand_block defaults retain payloads only when emitted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |named| {
        const source = if (named)
            \\expand_block wrap(; data:dict={"key":["default"]}) -> int; ...; end
            \\wrap() do 1 end
            \\wrap(data:{}) do 2 end
        else
            \\expand_block wrap(data:dict={"key":["default"]}) -> int; ...; end
            \\wrap() do 1 end
            \\wrap({}) do 2 end
        ;
        var compiler = try initCompiler(arena.allocator(), source);
        compiler.allocator = std.testing.failing_allocator;
        compiler.build.allocator = std.testing.failing_allocator;
        const body = compiler.environment.unit.script.statements;
        const specialize = @import("../../compiler/specialize.zig");
        try equal(bc.Type.int, try specialize.evalTypeOf(&compiler, null, body[1].value.expression));
        try equal(0, compiler.build.constants.items.len);
        var context = Context.init(&compiler, false, true, .unit);
        const actual = try expressions.compileExpression(&compiler, &context, body[2].value.expression);
        try equal(bc.Type.int, actual.kind);
        try equal(1, compiler.build.constants.items.len);
        try equal(2, compiler.build.constants.items[0].int);
    }
}

test "expand_block defaults keep static errors when overridden and survive syntax teardown when used" {
    var diagnostic: ?compilation.Diagnostic = null;
    try std.testing.expectError(error.LanguageError, compilation.compile(std.testing.allocator,
        \\expand_block wrap(data:dict={"key":1, "key":2}); ...; end
        \\wrap({}) do 1 end
    , "invalid.huak", .{}, &diagnostic));
    try expect(std.mem.containsAtLeast(u8, diagnostic.?.text(), 1, "duplicate dictionary key"));
    for ([_]bool{ true, false }) |optimize| {
        var program = try compilation.compile(std.testing.allocator,
            \\expand_block wrap(data:dict={"key":["default"]}); ...; data; end
            \\result := wrap() do end
        , "defaults.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        const values = machine.getGlobal("result").?.dict.entries.get("key").?.list;
        try std.testing.expectEqualStrings("default", values.get(0).string);
    }
}

test "expression references retain their defining read and join only live branches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var compiler = try initCompiler(arena.allocator(),
        \\param g:int=5
        \\fn probe(x:int)
        \\    7
        \\    x
        \\    g
        \\    x + g
        \\    if x > 0 then x else g end
        \\    x > 0 and g > 0
        \\end
    );
    const unit = compiler.environment.unit;
    try symbols.collectGlobals(&compiler, unit.script.statements);
    const function = unit.script.statements[1].value.function;
    var context = Context.init(&compiler, false, true, .unit);
    try symbols.declareLocal(&compiler, &context, "x", .int, false, function.params[0].span);

    // Retain previous results alongside the next expression, as for an
    // aggregate. The fourth element uses two slots and releases one.
    const definitions = [_]@FieldType(Context.Ref, "origin"){
        .{ .constant = 0 }, .{ .local = 1 }, .{ .global = 2 }, .{ .register = 5 }, null, null,
    };
    var items = context.window();
    for (function.body, definitions, 0..) |stmt, origin, index| {
        const expr = stmt.value.expression;
        const result = try expressions.compileExpression(&compiler, &context, expr);
        try equal(index, result.slot);
        try std.testing.expectEqualDeep(origin, result.origin);
        try equal(if (index == 5) bc.Type.boolean else bc.Type.int, result.kind);
        if (origin) |definition| {
            const site = switch (definition) {
                inline else => |pc| pc,
            };
            try equal(index, context.code.items(.instruction)[site].dst);
            try equal(expr.span, context.code.items(.location)[site].span);
        }
        items.append(result);
    }
    const list = try context.fixed(.{ .op = .make_list, .a = items.len }, items, unit.script.statements[1].span);
    try equal(0, list.slot);
    try equal(1, context.next_slot);
}

fn parse(arena: std.mem.Allocator, input: []const u8) !*@import("../../ModuleGraph.zig") {
    const diagnostic = try arena.create(?compilation.Diagnostic);
    const graph = try arena.create(@import("../../ModuleGraph.zig"));
    errdefer if (diagnostic.*) |detail| {
        std.debug.print("{s} at byte {d}\n", .{ detail.text(), detail.span.start });
    };
    graph.* = try compilation.parseModules(arena, arena, input, "virtual.huak", testing.typstOptions(false), diagnostic);
    return graph;
}

fn lower(arena: std.mem.Allocator, input: []const u8) !lowering.Build {
    return lowering.lowerGraph(try parse(arena, input), arena, arena);
}

test "forward outputs share local definitions without demanding an unrelated cycle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var compiler = try initCompiler(arena.allocator(),
        \\param p:type(y)=1
        \\seed:int? := none
        \\if seed!=none then
        \\    k:=seed
        \\    unused:=y
        \\    r:float:=k
        \\    x=k
        \\    u=seed
        \\    v=r
        \\end
        \\x:=1; u:=1; v:=1
        \\y:type(x+u+v):=2
    );
    try symbols.collectGlobals(&compiler, compiler.owner.unit.script.statements);
    _ = try symbols.entryContext(&compiler);
    try equal(bc.Type.number, compiler.owner.globals.get("y").?.kind);
    const x = compiler.owner.globals.get("x").?.index;
    const statement = compiler.forward.active.initializer(x).?;
    const inputs = statement.uses.?.inputs;
    for (inputs) |input| try expect(input.detached());
    try expect(!statement.answers.contains(1));
    try equal(inputs.len - 1, statement.answers.count());
}

test "projection preserves the entrance proof across local writes and changes it inside an initializer" {
    const body =
        \\fn clear()->int; seed=none; 0; end
        \\seed:int? :=none; seed=1
        \\if true then
        \\    k:int? :=none; k=seed
        \\    a=if k!=none and k>0 then k else 0 end
        \\    r:type(block t:=k; t end):=k
        \\    b=r
        \\    c=block clear(); seed end
        \\end
        \\a:=0; b:=0; c:=none
        \\y:type(a+b):=2; w:type(c):=none
    ;
    for ([_][]const u8{ body, "if false then y; w end; " ++ body }) |input| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const build = try lower(arena.allocator(), input);
        const globals = build.environments[0].globals;
        try equal(bc.Type.int, globals.get("y").?.kind);
        try expect(globals.get("w").?.kind.isOptional());
    }
}

test "loop and branch callbacks use the projected declaration of a local" {
    inline for (.{ "u:=nope()", "u:any:=false", "u:=nope" }, 0..) |binding, i| {
        inline for (.{ "while false do ", "if false then " }) |edge| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const build = try lower(arena.allocator(), "fn nope()->bool; false; end; t:int? :=none; if false then y end; " ++
                "x:=block " ++ binding ++ "; t=2; " ++ edge ++
                "projection.project_scene([],0deg,0deg,0pt,1pt,false,false,0deg,[],false,u,0.1) end; " ++
                "t end; y:type(x):=2");
            try equal(i != 0, build.environments[0].globals.get("y").?.kind.isOptional());
        }
    }
}

test "expression references keep the evaluated left operand across a rebind and an expanded call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input =
        \\expand_block wrap(a:int, rest:int...; extra:int = 4) -> int
        \\    ...
        \\end
        \\fn probe(x:int) -> int
        \\    x + wrap(2, 3) do
        \\        x = 9
        \\        x + a + rest[0] + extra
        \\    end
        \\end
    ;
    const build = try lower(arena.allocator(), input);
    const code = build.bodies.items(.code)[1];
    // Receiver x stays in v0. The ordered window v1..v3 binds to two
    // fixed locals and one typed variadic list before the write to x.
    const operations = [_]bc.Op{
        .load_local, .constant, .constant, .constant, .bind_arguments, .bind_parameters, .constant, .store_local,
    };
    const bases = [_]u32{ 0, 1, 2, 3, 1, 1, 1, 1 };
    for (code[0..operations.len], operations, bases) |ins, op, base| {
        try equal(bc.Instruction.Mode.unallocated, ins.mode);
        try equal(op, ins.op);
        try equal(base, ins.dst);
    }
    const params = build.bindings.items[code[5].a];
    try equal(3, code[5].b);
    try equal(1, params.fixed.base);
    try equal(2, params.fixed.len);
    try equal(bc.Type.int, params.kind);
    try equal(code[0].a, code[7].a);
    try equal(bc.Op.add, code[code.len - 2].op);
    try equal(0, code[code.len - 2].dst);
    try equal(bc.Op.return_value, code[code.len - 1].op);
    try equal(0, code[code.len - 1].dst);
}

test "expression references on loop transfers discard only the unfinished operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input =
        \\fn probe(x:int, flag:bool) -> list
        \\    [x, block
        \\        for i in 1:3 do
        \\            x = x + block
        \\                if i == 1 then continue end
        \\                if i == 3 then break end
        \\                i
        \\            end
        \\        end
        \\        x
        \\    end, if flag then 5 else return [6] end]
        \\end
    ;
    const build = try lower(arena.allocator(), input);
    const code = build.bodies.items(.code)[1];
    var exits: usize = 0;
    var returns: usize = 0;
    for (code, build.bodies.items(.locations)[1], 0..) |ins, location, pc| {
        const text = input[location.span.start..location.span.end];
        if (ins.op == .jump and (std.mem.eql(u8, text, "continue") or std.mem.eql(u8, text, "break"))) {
            try equal(bc.Op.pop, code[pc - 1].op);
            try equal(1, code[pc - 1].dst);
            try equal(1, ins.dst);
            try equal(1, code[ins.a].dst);
            exits += 1;
        }
        if (ins.op == .return_value and std.mem.eql(u8, text, "return [6]")) {
            const operations = [_]bc.Op{ .store_local, .pop, .pop, .load_local, .return_value };
            for (code[pc - 4 .. pc + 1], operations, [_]u32{ 2, 1, 0, 0, 0 }) |step, op, base| {
                try equal(op, step.op);
                try equal(base, step.dst);
            }
            returns += 1;
        }
    }
    try equal(2, exits);
    try equal(1, returns);
}

test "expression references decode both immediate modes inside a live aggregate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const build = try lower(arena.allocator(),
        \\fn gather(xs:list) -> list
        \\    [9, xs[1:2], xs[1:], [x for x in xs], [i for i in 2:5]]
        \\end
    );
    var slices: usize = 0;
    var iterators: usize = 0;
    for (build.bodies.items(.code)[1]) |ins| switch (ins.op) {
        .slice => {
            const mode: bc.Instruction.SliceEndpoint = if (slices == 0) .explicit else .open;
            try equal(mode, ins.sliceEndpoint().?);
            try equal(1 + slices, ins.dst);
            slices += 1;
        },
        .iterate_init => {
            const mode: bc.Instruction.IterationSource = if (iterators == 0) .list else .range;
            try equal(mode, ins.iterationSource().?);
            try equal(3 + iterators, ins.dst);
            iterators += 1;
        },
        else => {},
    };
    try equal(2, slices);
    try equal(2, iterators);
}

test "expression references in type queries leave no code, captures or argument descriptors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const build = try lower(arena.allocator(),
        \\fn sum(x:int; y:int, z:int) -> int; x + y + z; end
        \\fn probe(n:int) -> type(block
        \\    text_value := typ[#huak.n]
        \\    style := typ.module[#let v = huak.n]
        \\    bound := sum.with(z:3, y:4)
        \\    if true then bound(n) else sum(n, z:0, y:1) end
        \\end)
        \\    n
        \\end
    );
    const probe = build.functions.items[2];
    try equal(bc.Type.int, probe.result);
    const code = build.bodies.items(.code)[2];
    try equal(2, code.len);
    try equal(bc.Op.load_local, code[0].op);
    try equal(bc.Op.return_value, code[1].op);
    try equal(1, probe.local_types.len);
    try expect(build.constants.items.len == 0);
    try expect(build.argument_bindings.items.len == 0);
    try expect(build.argument_names.items.len == 0);
}
test "compiled affine and Horner assignments reuse one slot and preserve every paid site" {
    const t = std.testing;
    const Machine = @import("../../Machine.zig");
    const I = bc.Instruction;
    const affine =
        \\param n: float = 1.5
        \\fn affine(x: float, y: float, a: float) -> float
        \\    z := 0.0
        \\    z = x * y + a
        \\    return z
        \\end
        \\result := affine(n, n, n)
    ;
    const horner =
        \\param n: float = 1.5
        \\fn horner(x: float) -> float
        \\    y := 0.0
        \\    y = ((2.0 * x - 3.0) * x + 4.0) * x - 1.0
        \\    return y
        \\end
        \\result := horner(n)
    ;
    const Case = struct { source: []const u8, ops: []const bc.Op, sites: []const [2]usize, first: usize, steps: u64, result: f64 };
    for ([_]Case{
        .{
            .source = affine,
            .ops = &.{ .multiply, .add },
            .first = 6,
            .steps = 16,
            .result = 3.75,
            .sites = &.{ .{ 91, 92 }, .{ 95, 96 }, .{ 91, 96 }, .{ 99, 100 }, .{ 91, 100 }, .{ 87, 100 } },
        },
        .{
            .source = horner,
            .ops = &.{ .multiply, .subtract, .multiply, .add, .multiply, .subtract },
            .first = 4,
            .steps = 22,
            .result = 5,
            .sites = &.{
                .{ 73, 76 },  .{ 79, 80 },   .{ 73, 80 },  .{ 83, 86 },  .{ 73, 86 },
                .{ 90, 91 },  .{ 72, 91 },   .{ 94, 97 },  .{ 72, 97 },  .{ 101, 102 },
                .{ 71, 102 }, .{ 105, 108 }, .{ 71, 108 }, .{ 67, 108 },
            },
        },
    }) |case| for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?compilation.Diagnostic = null;
        var program = try compilation.compile(t.allocator, case.source, "shape.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        const f = &program.functions[1];
        const tmp = f.local_types.len;
        try t.expectEqual(tmp + 1, f.frame_len);
        var emitted: usize = 0;
        var events: u32 = 0;
        for (f.code, 0..) |ins, pc| {
            const site = f.location(pc);
            if (std.mem.countScalar(u8, case.source[0..site.span.start], '\n') != 3) continue;
            try t.expect(emitted < case.ops.len);
            try t.expectEqual(case.ops[emitted], ins.op);
            try t.expect(ins.mode.inputs() != null);
            if (emitted != 0) try t.expect(ins.address.left == .register and ins.a == tmp);
            if (case.ops.len == 2) {
                if (emitted == 0) try t.expect(ins.address.left == .local and ins.a == 0);
                try t.expect(ins.address.right == .local and ins.b == emitted + 1);
            } else {
                if (emitted == 0) try t.expect(ins.address.left == .constant and program.constants[ins.a].number == 2);
                if (emitted % 2 == 0) {
                    try t.expect(ins.address.right == .local and ins.b == 0);
                } else {
                    const constants = [_]f64{ 3, 4, 1 };
                    try t.expect(ins.address.right == .constant and program.constants[ins.b].number == constants[emitted / 2]);
                }
            }
            const last = emitted + 1 == case.ops.len;
            try t.expectEqual(if (last) tmp - 1 else tmp, ins.dst);
            try t.expectEqual(if (last) I.Bind.tagged else I.Bind.none, ins.address.bind);
            events += ins.address.steps();
            emitted += 1;
        }
        try t.expectEqual(case.ops.len, emitted);
        try t.expectEqual(case.sites.len, events);
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expectEqual(case.steps, vm.steps);
        try t.expectEqual(case.result, vm.getGlobal("result").?.number);
        for (case.sites, case.first..) |span, limit| {
            var short = try Machine.init(t.allocator, &program, .{}, .{ .instructions = limit });
            defer short.deinit();
            try t.expectError(error.RuntimeFailed, short.execute(&.{}));
            try t.expectEqual(limit, short.steps);
            try t.expectEqualDeep(bc.Span{ .start = span[0], .end = span[1] }, short.failure.?.diagnostic.span);
        }
    };
}
