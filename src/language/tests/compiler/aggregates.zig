//! Tests of vectors, lists, records, path literals and slices.
const std = @import("std");
const source = @import("../../source.zig");
const bc = @import("../../bytecode.zig");
const Value = bc.Value;
const Diagnostic = source.Diagnostic;
const compilation = @import("../../compiler.zig");
const compile = compilation.compile;

test "numeric builtins reject known dimension and vector size conflicts in argument order" {
    const t = std.testing;
    const vector = "vector coordinates have incompatible dimensions";
    const units = "incompatible dimensions: length and angle";
    const width = "expected vec2, found vec3";
    const cases = [_]struct { call: []const u8, at: []const u8, message: []const u8 }{
        .{ .call = "(1mm,1rad)", .at = "(1mm,1rad)", .message = vector },
        .{ .call = "vec2(1mm,1rad)", .at = "1rad", .message = vector },
        .{ .call = "vec2(-1,1mm)", .at = "1mm", .message = vector },
        .{ .call = "vec3(1mm,0,1rad)", .at = "1rad", .message = vector },
        .{ .call = "vec3(1mm,[0][0],1rad)", .at = "1rad", .message = vector },
        .{ .call = "vec3(1mm,q,0rad)", .at = "0rad", .message = vector },
        .{ .call = "vec3(q,[0][0],2)", .at = "2", .message = vector },
        .{ .call = "vec3(q,2,missing)", .at = "2", .message = vector },
        .{ .call = "smaller(1mm,1rad)", .at = "1rad", .message = units },
        .{ .call = "math.max(1mm,1rad)", .at = "1rad", .message = units },
        .{ .call = "math.min(q,0)", .at = "0", .message = "incompatible dimensions: quantity and int" },
        .{ .call = "math.atan2(1mm,1rad)", .at = "1rad", .message = units },
        .{ .call = "math.sqrt(1mm)", .at = "1mm", .message = "square root requires even dimension exponents" },
        .{ .call = "(1,2).dot((3,4,5))", .at = "(3,4,5)", .message = width },
        .{ .call = "math.lerp((1,2),(3,4,5),missing)", .at = "(3,4,5)", .message = width },
        .{ .call = "vec2(x:missing,y:1mm)", .at = "missing", .message = "parameter 'x' of 'vec2' is positional-only and cannot be passed by name" },
    };
    for (cases) |case| for ([_]bool{ false, true }) |optimize| {
        const input = try std.mem.concat(t.allocator, u8, &.{ "import math.{min as smaller,dot}; q:quantity:=1mm; if false then ", case.call, " end" });
        defer t.allocator.free(input);
        var diagnostic: ?Diagnostic = null;
        errdefer std.debug.print("{s}\n", .{input});
        try t.expectError(error.LanguageError, compile(t.allocator, input, "dimensions.huak", .{ .optimize = optimize }, &diagnostic));
        const d = diagnostic.?;
        try t.expectEqualStrings(case.message, d.text());
        try t.expectEqualStrings(case.at, input[d.span.start..d.span.end]);
    };
}

test "numeric builtins and vector literals leave dynamic dimensions and coordinate zero to the VM" {
    const t = std.testing;
    const Machine = @import("../../Machine.zig");
    const input =
        \\param n:int=0
        \\fn point(x:int)->vec2; (1mm,x); end
        \\p:=point(n)
        \\if false then
        \\    x:=0; q:quantity:=1cm; d:any:=[p][0]
        \\    vec2(x,q); vec3(+(-0.0),q,1mm)
        \\    math.min(1mm,q); math.max(1,2.5); math.atan2(1deg,1rad)
        \\    math.sqrt(1mm*1mm); math.dot(d,p); math.lerp(p,d,0.5)
        \\end
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(t.allocator, input, "dynamic.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expect(vm.getGlobal("p").?.vec2.dimension.eql(.distance));
        var invalid = try Machine.init(t.allocator, &program, .{}, .{});
        defer invalid.deinit();
        try t.expectError(error.RuntimeFailed, invalid.execute(&.{.{ .name = "n", .value = "1" }}));
        try t.expectEqualStrings("incompatible quantity dimensions", invalid.failure.?.text());
        const span = invalid.failure.?.diagnostic.span;
        try t.expectEqualStrings("(1mm,x)", input[span.start..span.end]);
    }
}

test "list literals share assignments and explicit copies remain isolated across executions" {
    const Machine = @import("../../Machine.zig");
    const input =
        \\fn collected() -> list
        \\    values:=[1,2]
        \\    for i in 3:40 do
        \\        values+=i
        \\    end
        \\    return values
        \\end
        \\seed:=[7]
        \\builder:=[];builder+=seed
        \\alias:=builder
        \\before:=[];before+=builder
        \\alias+=8
        \\after:=[];after+=builder
        \\count:=len(alias)
        \\result:=collected()
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "list-builder.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        for (0..2) |_| {
            var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
            defer machine.deinit();
            _ = try machine.execute(&.{});
            const seed = @import("../../types.zig").sequence(machine.getGlobal("seed").?).?;
            const before = @import("../../types.zig").sequence(machine.getGlobal("before").?).?;
            const after = @import("../../types.zig").sequence(machine.getGlobal("after").?).?;
            const result = @import("../../types.zig").sequence(machine.getGlobal("result").?).?;
            try std.testing.expectEqual(@as(usize, 1), seed.len());
            try std.testing.expectEqual(@as(usize, 1), before.len());
            try std.testing.expectEqual(@as(usize, 2), after.len());
            try std.testing.expectEqual(@as(i64, 8), after.get(1).int);
            try std.testing.expectEqual(@as(i64, 2), machine.getGlobal("count").?.int);
            try std.testing.expectEqual(@as(usize, 40), result.len());
            try std.testing.expectEqual(@as(i64, 40), result.get(39).int);
        }
    }
    for ([_][]const u8{ "push([1],2)", "array([1])", "list(1)", "fn obsolete(value:array) end" }) |invalid| {
        var diagnostic: ?Diagnostic = null;
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, invalid, "invalid-list.huak", .{}, &diagnostic));
    }
}

test "list append assignment checks the target without declaring or rebinding it" {
    const invalid = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "missing+=1", .message = "unknown list variable" },
        .{ .input = "items:=1;items+=2", .message = "expected list" },
        .{ .input = "items:=\"a\";items+=\"b\"", .message = "expected list" },
        .{ .input = "param items=1;items+=2", .message = "readonly parameter" },
        .{ .input = "items:=[];value:=items+1", .message = "operator add" },
    };
    for ([_]bool{ false, true }) |optimize| {
        for (invalid) |case| {
            var diagnostic: ?Diagnostic = null;
            try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, case.input, "invalid-list-append.huak", .{ .optimize = optimize }, &diagnostic));
            try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), case.message) != null);
        }
    }
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator,
        \\items:=[]
        \\items+=[1,2]
        \\fn extend(values:list, value:any)
        \\    values+=value
        \\    items+=value
        \\end
    , "list-append-bindings.huak", .{ .optimize = false }, &diagnostic);
    defer program.deinit();
    try std.testing.expectEqual(@as(usize, 1), program.global_names.len);
    const function = program.functions[1];
    try std.testing.expectEqual(@as(usize, 2), function.local_types.len);
    try std.testing.expectEqual(bc.Op.load_local, function.code[0].op);
    try std.testing.expectEqual(bc.Op.load_local, function.code[1].op);
    try std.testing.expectEqual(bc.Op.list_append, function.code[2].op);
    try std.testing.expectEqual(bc.Op.load_global, function.code[3].op);
    try std.testing.expectEqual(bc.Op.load_local, function.code[4].op);
    try std.testing.expectEqual(bc.Op.list_append, function.code[5].op);
    for (function.code) |instruction| try std.testing.expect(instruction.op != .store_local and instruction.op != .store_global);
}

fn listAllocationExercise(allocator: std.mem.Allocator, program: *const bc.Program) !void {
    const Machine = @import("../../Machine.zig");
    var machine = try Machine.init(allocator, program, .{}, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
}

test "VM list builders release constructor growth and snapshot allocation failures" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator,
        \\values:=[1,2]
        \\for i in 3:24 do; values+=i; end
        \\snapshot:=[];snapshot+=values
        \\values+=25
        \\count:=len(values)
    , "list-allocations.huak", .{}, &diagnostic);
    defer program.deinit();
    try listAllocationExercise(std.testing.allocator, &program);
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), listAllocationExercise, .{&program});
}

fn aggregateGlobal(program: *const bc.Program, machine: *const @import("../../Machine.zig"), name: []const u8) Value {
    for (program.global_names, machine.globals) |found, value| if (std.mem.eql(u8, found, name)) return value;
    unreachable;
}

test "aggregate compiler preserves nominal fields aliases and fresh defaults" {
    const input =
        \\struct Box
        \\ value:int=7
        \\ items:list=[]
        \\ options:dict={}
        \\end
        \\a:=Box(value:3)
        \\alias:=a
        \\alias.value=4
        \\a.items += 9
        \\a.options["key"]=12
        \\b:=Box()
        \\original:=a.value
        \\fresh:=len(b.items)+len(b.options)
        \\cloned:=copy(a)
        \\cloned.value=8
        \\independent:=a.value
        \\cloned.items[0]=10
        \\shared:=a.items[0]
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "aggregate.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(i64, 4), aggregateGlobal(&program, &machine, "original").int);
        try std.testing.expectEqual(@as(i64, 0), aggregateGlobal(&program, &machine, "fresh").int);
        try std.testing.expectEqual(@as(i64, 4), aggregateGlobal(&program, &machine, "independent").int);
        try std.testing.expectEqual(@as(i64, 10), aggregateGlobal(&program, &machine, "shared").int);
    }
}

test "aggregate compiler evaluates named arguments once in source order before defaults" {
    const input =
        \\events:=[0]
        \\fn event(value:int)->int
        \\ events[0]=events[0]*10+value
        \\ return value
        \\end
        \\struct Example
        \\ a:int
        \\ b:int
        \\ c:int=event(3)
        \\end
        \\fn combine(; x:int=10,y:int=20,z:int=30)->int
        \\ return 100*x+10*y+z
        \\end
        \\object:=Example(b:event(1),a:event(2))
        \\result:=combine(y:event(4),x:event(5))
        \\trace:=events[0]
        \\fields:=object.a*100+object.b*10+object.c
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "aggregate-order.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(i64, 12345), aggregateGlobal(&program, &machine, "trace").int);
        try std.testing.expectEqual(@as(i64, 570), aggregateGlobal(&program, &machine, "result").int);
        try std.testing.expectEqual(@as(i64, 213), aggregateGlobal(&program, &machine, "fields").int);
    }
}

fn pathLiteralAllocationExercise(allocator: std.mem.Allocator) !void {
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(allocator,
            \\fn outline(a:vec2,b:vec2,c:vec2) -> path
            \\    return a~~b--c~~cycle
            \\end
            \\shape:=outline((0mm,0mm),(10mm,15mm),(20mm,0mm))
        , "path-allocation.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
    }
}

test "path literal lowering releases temporary and persistent data on every allocation failure" {
    try pathLiteralAllocationExercise(std.testing.allocator);
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), pathLiteralAllocationExercise, .{});
}

test "slice operands retain for range order and distinguish omitted endpoints" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator,
        \\calls:=[]
        \\fn record(value:int)->int calls+=value; return value end
        \\values:=[0,1,2,3]
        \\selected:=values[record(0):record(2):record(3)]
        \\tail:=selected[1:]
    , "slice-order.huak", .{}, &diagnostic);
    defer program.deinit();
    var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    const sequence = @import("../../types.zig").sequence;
    const calls = sequence(machine.getGlobal("calls").?).?;
    try std.testing.expectEqual(@as(usize, 3), calls.len());
    for (0..calls.len(), [_]i64{ 0, 3, 2 }) |i, expected| try std.testing.expectEqual(expected, calls.get(i).int);
    const tail = sequence(machine.getGlobal("tail").?).?;
    try std.testing.expectEqual(@as(usize, 1), tail.len());
    try std.testing.expectEqual(@as(i64, 2), tail.get(0).int);
    var count: usize = 0;
    for (program.functions[program.entry].code) |instruction| if (instruction.op == .slice) {
        try std.testing.expectEqual(@as(u32, @intFromBool(count == 1)), instruction.a);
        count += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "an explicit dynamic void slice stop never becomes an open endpoint" {
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator,
            \\fn missing()->any return end
            \\values:=[1,2,3]
            \\selected:=values[1:missing()]
        , "slice-void.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var machine = try @import("../../Machine.zig").init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "int") != null);
        try std.testing.expect(machine.getGlobal("selected") == null);
    }
}

test "unit suffixes check dynamic operands before multiplying" {
    const Machine = @import("../../Machine.zig");
    const input =
        \\fn f(x:any)->scalar; (x)mm; end
        \\valid:=f(2)
        \\bad:=f((1,2))
    ;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?Diagnostic = null;
        var program = try compile(std.testing.allocator, input, "suffix.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer vm.deinit();
        try std.testing.expectError(error.RuntimeFailed, vm.execute(&.{}));
        try std.testing.expectEqual(@as(f64, 2), vm.getGlobal("valid").?.quantity.value);
        try std.testing.expectEqualStrings("expected scalar, received vec2", vm.failure.?.text());
    }
}

test "a shared unit constrains the value without changing the inferred binding" {
    const t = std.testing;
    const Machine = @import("../../Machine.zig");
    for ([_]bool{ false, true }) |optimize| {
        const cases = [_]struct { source: []const u8, message: []const u8 }{
            .{ .source = "fn f(q:quantity)->angle; q+1mm; end", .message = "expected angle, found length" },
            .{ .source = "fn f(q:quantity)->length; return 1rad-q; end", .message = "expected length, found angle" },
            .{ .source = "fn f(q:quantity); if false then -(q%1mm)+1rad end; end", .message = "incompatible dimensions: length and angle" },
            .{ .source = "fn f(q:quantity); math.min(q+q,1); end", .message = "incompatible dimensions: quantity and int" },
            .{ .source = "fn f(q:quantity); vec2((q+1mm)*2,1rad); end", .message = "vector coordinates have incompatible dimensions" },
        };
        for (cases) |case| {
            var diagnostic: ?Diagnostic = null;
            try t.expectError(error.LanguageError, compile(t.allocator, case.source, "invalid.huak", .{ .optimize = optimize }, &diagnostic));
            try t.expectEqualStrings(case.message, diagnostic.?.text());
        }
        var diagnostic: ?Diagnostic = null;
        var program = try compile(t.allocator,
            \\fn f(q:quantity)->length; q+q; end
            \\fn g(q:quantity)->angle; a:=q+1mm; a=1rad; a; end
            \\fn h(q:quantity)->int; a:=q+1mm; a=1; a; end
            \\ok:=f(1mm)==2mm and g(1mm)==1rad and h(1mm)==1
        , "valid.huak", .{ .optimize = optimize }, &diagnostic);
        defer program.deinit();
        var vm = try Machine.init(t.allocator, &program, .{}, .{});
        defer vm.deinit();
        _ = try vm.execute(&.{});
        try t.expect(vm.getGlobal("ok").?.boolean);
    }
}
