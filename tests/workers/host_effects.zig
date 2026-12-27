//! Host effects as serial barriers: shared picture mutation, printing and custom host callbacks.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const options = @import("test_options");
const l = huak.language;
const harness = @import("harness.zig");

test "builders mutating shared pictures and printing remain ordered serial barriers" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import paint.{draw, picture, append};shared:=picture(100,80)
        \\fn changed(index:int) -> picture
        \\ object.append(shared, object.draw((0,index*1.0)--(90,index*1.0)))
        \\ print(index)
        \\ p:=picture(100,80)
        \\ p.append(copy(shared))
        \\ return p
        \\end
        \\first:=changed(1)
        \\second:=changed(2)
    , true);
    defer program.deinit();
    for ([_]usize{ 1, 4 }) |jobs| {
        var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, jobs) }, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
        defer machine.deinit();
        var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
        executor.attach(&machine);
        _ = try machine.execute(&.{});
        try t.expectEqual(@as(usize, 0), executor.stats.tasks);
        try t.expectEqualStrings("1\n2\n", runtime.printedText());
        const first = machine.getGlobal("first").?;
        const second = machine.getGlobal("second").?;
        var first_svg = try runtime.render(first, .svg);
        defer first_svg.deinit();
        var second_svg = try runtime.render(second, .svg);
        defer second_svg.deinit();
        try t.expect(first_svg.bytes().len < second_svg.bytes().len);
    }
}

test "invalid construction plans are detached without executing or losing a serial dependency" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\fn make() -> picture
        \\    return picture(100,80)
        \\end
        \\fn duplicate(p:picture) -> picture
        \\    r:=picture(100,80)
        \\    object.append(r,copy(p))
        \\    return r
        \\end
        \\first:=make()
        \\second:=duplicate(first)
    , false);
    defer program.deinit();
    try t.expectEqual(1, program.task_regions.len);
    const original = program.task_regions[0];
    try t.expectEqual(2, original.tasks.len);
    const first = original.tasks[0].global;
    try t.expectEqualSlices(u32, &.{first}, original.tasks[1].reads);
    const Case = enum { intact, gap, overlap, missing, duplicate, outside, self, end };
    for (std.enums.values(Case)) |case| {
        var tasks = original.tasks[0..2].*;
        var regions = [_]l.bytecode.TaskRegion{ original, original };
        regions[0].tasks = &tasks;
        var supplied = program;
        supplied.task_regions = regions[0..1];
        switch (case) {
            .intact => {},
            .gap => tasks[1].start += 1,
            .overlap => supplied.task_regions = &regions,
            .missing => tasks[1].reads = &.{},
            .duplicate => tasks[1].reads = &.{ first, first },
            .outside => tasks[1].reads = &.{std.math.maxInt(u32)},
            .self => tasks[1].reads = &.{ first, tasks[1].global },
            .end => regions[0].end = std.math.maxInt(u32),
        }
        var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, 4) }, .{});
        defer runtime.deinit();
        var machine = try l.Machine.init(t.allocator, &supplied, runtime.host(), .{ .instructions = std.math.maxInt(u64) });
        defer machine.deinit();
        var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
        executor.attach(&machine);
        try t.expectEqual(case == .intact, machine.host.tasks != null);
        _ = try machine.execute(&.{});
        try t.expectEqual(@as(usize, if (case == .intact) 2 else 0), executor.stats.tasks);
        try t.expect(machine.getGlobal("first") != null and machine.getGlobal("second") != null);
    }
}

test "custom host callbacks retain their behavior when construction workers are requested" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import paint.{draw, picture};fn figure() -> picture
        \\ p:=picture(100,80)
        \\ object.append(p, object.draw((0,0)--(50,50)))
        \\ return p
        \\end
        \\first:=figure()
        \\second:=figure()
    , true);
    defer program.deinit();
    try t.expect(program.task_regions.len > 0);
    const Callback = std.meta.Child(@FieldType(l.Machine.Host.VTable, "callBuiltin"));
    const BuiltinId = @FieldType(std.meta.ArgsTuple(std.meta.Child(Callback)), "2");
    const Wrapped = struct {
        var calls: std.atomic.Value(usize) = .init(0);

        fn call(context: ?*anyopaque, allocator: std.mem.Allocator, id: BuiltinId, arguments: []const l.types.Value, machine: ?*l.Machine) !l.types.Value {
            _ = calls.fetchAdd(1, .monotonic);
            const runtime: *l.Runtime = @ptrCast(@alignCast(context.?));
            const original = runtime.host();
            if (id == .picture) return original.callBuiltin(allocator, id, &.{ .{ .int = 137 }, .{ .int = 83 } }, machine);
            return original.callBuiltin(allocator, id, arguments, machine);
        }
    };
    var expected: ?[]u8 = null;
    defer if (expected) |bytes| t.allocator.free(bytes);
    var expected_calls: ?usize = null;
    for ([_]usize{ 1, 4 }) |jobs| {
        Wrapped.calls.store(0, .monotonic);
        var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, jobs) }, .{});
        defer runtime.deinit();
        var host = runtime.host();
        var vtable = host.vtable.*;
        vtable.callBuiltin = Wrapped.call;
        host.vtable = &vtable;
        var machine = try l.Machine.init(t.allocator, &program, host, .{});
        defer machine.deinit();
        var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
        executor.attach(&machine);
        _ = try machine.execute(&.{});
        const calls = Wrapped.calls.load(.monotonic);
        if (expected_calls) |count| try t.expectEqual(count, calls) else expected_calls = calls;
        try t.expect(calls > 0);
        try t.expectEqual(@as(usize, 0), executor.stats.tasks);
        var svg = try runtime.render(machine.getGlobal("first").?, .svg);
        defer svg.deinit();
        if (expected) |bytes| try t.expectEqualSlices(u8, bytes, svg.bytes()) else expected = try t.allocator.dupe(u8, svg.bytes());
    }
    const Existing = struct {
        fn task(context: ?*anyopaque, _: *l.Machine, _: *const l.bytecode.TaskRegion) l.Machine.Error!bool {
            const calls: *usize = @ptrCast(@alignCast(context.?));
            calls.* += 1;
            return false;
        }
    };
    var calls: usize = 0;
    var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, 4) }, .{});
    defer runtime.deinit();
    var host = runtime.host();
    host.tasks = .{ .ptr = &calls, .vtable = &.{ .dispatch = Existing.task } };
    var machine = try l.Machine.init(t.allocator, &program, host, .{});
    defer machine.deinit();
    var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
    executor.attach(&machine);
    _ = try machine.execute(&.{});
    try t.expect(calls > 0);
    try t.expectEqual(@as(usize, 0), executor.stats.tasks);
}

test "worker plans relocate arithmetic entries and check the hidden global dependency" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library,
            \\param size:int=40
            \\fn make(width:int) -> picture
            \\    return picture(width,80)
            \\end
            \\unused:=size+1
            \\first:=make(size*2)
            \\second:=make(100-size)
        , optimize);
        defer program.deinit();
        try t.expectEqual(1, program.task_regions.len);
        const original = program.task_regions[0];
        try t.expectEqual(2, original.tasks.len);
        const f = &program.functions[original.function];
        try t.expect(original.start < f.firstStep(original.start));
        try t.expectEqual(10, original.minimumSteps(&program));
        for (original.tasks) |task| {
            try t.expectEqualSlices(u32, &.{0}, task.reads);
            try t.expectEqual(2, f.code[task.start].address.operationOffset());
            try t.expectEqual(.store_global, f.code[task.end].op);
        }
        for (0..3) |omit| {
            var tasks = original.tasks[0..2].*;
            if (omit < 2) tasks[omit].reads = &.{};
            var region = original;
            region.tasks = &tasks;
            var supplied = program;
            supplied.task_regions = &.{region};
            var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, 4) }, .{});
            defer runtime.deinit();
            var machine = try l.Machine.init(t.allocator, &supplied, runtime.host(), .{});
            defer machine.deinit();
            var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
            executor.attach(&machine);
            try t.expectEqual(omit == 2, machine.host.tasks != null);
            _ = try machine.execute(&.{});
            try t.expectEqual(@as(usize, if (omit == 2) 2 else 0), executor.stats.tasks);
            try t.expect(machine.getGlobal("first") != null and machine.getGlobal("second") != null);
        }
        // A local read or binding in the middle of a task violates the
        // planner's isolation proof, even with the original number of sites.
        const functions = try t.allocator.dupe(l.bytecode.Function, program.functions);
        defer t.allocator.free(functions);
        const code = try t.allocator.dupe(l.bytecode.Instruction, f.code);
        defer t.allocator.free(code);
        functions[original.function].code = code;
        var supplied = program;
        supplied.functions = functions;
        const start = original.tasks[1].start;
        for ([_]bool{ false, true }) |write| {
            const ins = &code[start];
            ins.* = f.code[start];
            if (write) {
                ins.address.right = .register;
                ins.address.bind = .tagged;
            } else ins.address.right = .local;
            try t.expect(functions[original.function].validSteps());
            try t.expect(original.tasks[1].valid(&supplied));
            var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, 4) }, .{});
            defer runtime.deinit();
            var machine = try l.Machine.init(t.allocator, &supplied, runtime.host(), .{});
            defer machine.deinit();
            var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
            executor.attach(&machine);
            try t.expect(machine.host.tasks == null);
        }
    }
}
