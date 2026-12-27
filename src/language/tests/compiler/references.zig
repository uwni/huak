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
        .environments = try alloc.alloc(*symbols.Environment, 1),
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
    try equal(0, compiler.constants.items.len);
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
    const code = build.functions.items[1].code;
    // Receiver x stays in v0. Bound arguments occupy v1..v3, then the
    // variadic suffix alone becomes a list. The stores run in slot order.
    const operations = [_]bc.Op{
        .load_local,     .constant,    .constant,    .constant,    .bind_arguments, .make_list,
        .bind_arguments, .store_local, .store_local, .store_local, .constant,       .store_local,
    };
    const bases = [_]u32{ 0, 1, 2, 3, 1, 3, 1, 3, 2, 1, 1, 1 };
    for (code[0..operations.len], operations, bases) |ins, op, base| {
        try equal(bc.Instruction.Mode.unallocated, ins.mode);
        try equal(op, ins.op);
        try equal(base, ins.dst);
    }
    try equal(code[0].a, code[11].a);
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
    const code = build.functions.items[1].code;
    var exits: usize = 0;
    var returns: usize = 0;
    for (code, build.locations.items[1], 0..) |ins, location, pc| {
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
    for (build.functions.items[1].code) |ins| switch (ins.op) {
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
    try equal(2, probe.code.len);
    try equal(bc.Op.load_local, probe.code[0].op);
    try equal(bc.Op.return_value, probe.code[1].op);
    try equal(1, probe.local_types.len);
    try expect(build.constants.items.len == 0);
    try expect(build.argument_bindings.items.len == 0);
    try expect(build.argument_names.items.len == 0);
}
