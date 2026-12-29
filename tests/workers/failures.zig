//! Worker failures: earlier errors and successful prefixes, diagnostics, instruction budgets and uninitialized future globals.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const options = @import("test_options");
const l = huak.language;
const harness = @import("harness.zig");

const Failure = struct {
    span: l.bytecode.Span,
    message: []u8,
    native_message: []u8,
    first_initialized: bool,
    second_initialized: bool,
    third_initialized: bool,
    steps: u64,
    tasks: usize,

    fn deinit(self: *Failure) void {
        t.allocator.free(self.message);
        t.allocator.free(self.native_message);
    }
};

fn failing(library: *typst.Library, program: *const l.bytecode.Program, jobs: usize, limits: l.Machine.Limits) !Failure {
    return failingOptions(library, program, jobs, limits, .{});
}

fn failingOptions(library: *typst.Library, program: *const l.bytecode.Program, jobs: usize, limits: l.Machine.Limits, runtime_options: l.Runtime.Options) !Failure {
    var runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = library, .workers = .init(t.io, jobs) }, runtime_options);
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, program, runtime.host(), limits);
    defer machine.deinit();
    var executor: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &runtime };
    executor.attach(&machine);
    try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
    const detail = machine.failure orelse return error.MissingExpectedDiagnostic;
    const message = try t.allocator.dupe(u8, detail.text());
    errdefer t.allocator.free(message);
    return .{
        .span = detail.diagnostic.span,
        .message = message,
        .native_message = try t.allocator.dupe(u8, detail.native_message),
        .first_initialized = machine.getGlobal("first") != null,
        .second_initialized = machine.getGlobal("second") != null,
        .third_initialized = machine.getGlobal("third") != null,
        .steps = machine.steps,
        .tasks = executor.stats.tasks,
    };
}

test "speculative typography preparation preserves earlier errors and successful prefixes" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const builders =
        \\import paint.{draw, label, picture};fn early(divisor:int) -> picture
        \\ p:=picture(100,80)
        \\ y:=10/divisor
        \\ object.append(p, object.draw((0,0)--(50,y*1.0)))
        \\ return p
        \\end
        \\fn late() -> picture
        \\ p:=picture(100,80)
        \\ object.append(p, object.label(typ[Late text], (5,30)))
        \\ return p
        \\end
        \\
    ;
    for ([_]i64{ 0, 1 }) |divisor| {
        const source = try t.allocator.print("{s}first:=early({d})\nsecond:=late()\n", .{ builders, divisor });
        defer t.allocator.free(source);
        var program = try harness.compile(&library, source, true);
        defer program.deinit();
        try t.expect(program.task_regions.len > 0);
        const runtime_options: l.Runtime.Options = .{ .font_sources = &.{.{ .data = "invalid font bytes" }} };
        var serial = try failingOptions(&library, &program, 1, .{}, runtime_options);
        defer serial.deinit();
        var parallel = try failingOptions(&library, &program, 4, .{}, runtime_options);
        defer parallel.deinit();
        try expectSameFailure(serial, parallel);
        try t.expectEqual(divisor != 0, parallel.first_initialized);
    }
}

fn expectSameFailure(expected: Failure, actual: Failure) !void {
    try t.expectEqualDeep(expected.span, actual.span);
    try t.expectEqualSlices(u8, expected.message, actual.message);
    try t.expectEqualSlices(u8, expected.native_message, actual.native_message);
    try t.expectEqual(expected.first_initialized, actual.first_initialized);
    try t.expectEqual(expected.second_initialized, actual.second_initialized);
    try t.expectEqual(expected.third_initialized, actual.third_initialized);
    try t.expectEqual(expected.steps, actual.steps);
}

test "a worker validates the concrete object kind at the store and commits only the preceding pictures" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\fn make(ok:bool) -> object
        \\    if ok then return picture() else return object.draw(geometry.path((0,0),(1,1))) end
        \\end
        \\first:picture := make(true)
        \\second:picture := make(false)
        \\third:picture := make(true)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try harness.compile(&library, source, optimize);
        defer program.deinit();
        try t.expectEqual(1, program.task_regions.len);
        try t.expectEqual(3, program.task_regions[0].tasks.len);
        var serial = try failing(&library, &program, 1, .{});
        defer serial.deinit();
        try t.expectEqualStrings("expected picture, received object", serial.message);
        try t.expect(serial.first_initialized and !serial.second_initialized and !serial.third_initialized);
        var parallel = try failing(&library, &program, 4, .{});
        defer parallel.deinit();
        try t.expect(parallel.tasks > 0);
        try expectSameFailure(serial, parallel);
        const limits: l.Machine.Limits = .{ .instructions = serial.steps - 1 };
        var limited = try failing(&library, &program, 1, limits);
        defer limited.deinit();
        var limited_parallel = try failing(&library, &program, 4, limits);
        defer limited_parallel.deinit();
        try t.expect(std.mem.startsWith(u8, limited.message, "instruction limit"));
        try expectSameFailure(limited, limited_parallel);
    }
}

test "worker failures publish the same successful prefix and first source diagnostic" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import paint.{draw, picture};import assertions.assert
        \\fn figure(index:int) -> picture
        \\ p := picture(100,80)
        \\ for stroke in 0:80 do
        \\  object.append(p, object.draw((0,stroke)--(90,stroke)))
        \\ end
        \\ assert(index != 2)
        \\ return p
        \\end
        \\first := figure(1)
        \\second := figure(2)
        \\third := figure(2)
    , true);
    defer program.deinit();
    var serial = try failing(&library, &program, 1, .{});
    defer serial.deinit();
    try t.expect(serial.first_initialized);
    try t.expect(!serial.second_initialized);
    try t.expect(!serial.third_initialized);
    for ([_]usize{ 2, 4 }) |jobs| {
        var parallel = try failing(&library, &program, jobs, .{});
        defer parallel.deinit();
        try expectSameFailure(serial, parallel);
    }
}

test "native worker diagnostics survive temporary layout and task arenas" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import paint.{label, picture};fn good() -> picture
        \\ p := picture(100,80)
        \\ object.append(p, object.label(typ[Good Ω], (5,25)))
        \\ return p
        \\end
        \\fn broken() -> picture
        \\ p := picture(100,80)
        \\ object.append(p, object.label(typ[#unknown_worker_symbol], (5,25)))
        \\ return p
        \\end
        \\first := good()
        \\second := broken()
        \\third := broken()
    , true);
    defer program.deinit();
    var serial = try failing(&library, &program, 1, .{});
    defer serial.deinit();
    var parallel = try failing(&library, &program, 4, .{});
    defer parallel.deinit();
    try expectSameFailure(serial, parallel);
    try t.expect(std.mem.find(u8, parallel.native_message, "unknown_worker_symbol") != null);
}

test "instruction budgets preserve serial source locations and initialized bindings" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library, harness.drawing ++
        \\first := figure(1)
        \\second := figure(2)
        \\third := figure(3)
    , true);
    defer program.deinit();
    for ([_]u64{ 20, 100, 1000, 10000 }) |budget| {
        var serial = try failing(&library, &program, 1, .{ .instructions = budget });
        defer serial.deinit();
        var parallel = try failing(&library, &program, 4, .{ .instructions = budget });
        defer parallel.deinit();
        try expectSameFailure(serial, parallel);
    }
}

test "future globals remain uninitialized reads instead of introducing future writer dependencies" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var program = try harness.compile(&library,
        \\import paint.{draw, picture, append};fn reader() -> picture
        \\ p := picture(100,80)
        \\ p.append(copy(third))
        \\ return p
        \\end
        \\fn fresh() -> picture
        \\ p := picture(100,80)
        \\ object.append(p, object.draw((0,0)--(90,70)))
        \\ return p
        \\end
        \\first := reader()
        \\second := fresh()
        \\third := fresh()
    , true);
    defer program.deinit();
    var serial = try failing(&library, &program, 1, .{});
    defer serial.deinit();
    var parallel = try failing(&library, &program, 4, .{});
    defer parallel.deinit();
    try expectSameFailure(serial, parallel);
    try t.expect(!parallel.first_initialized);
    try t.expect(!parallel.third_initialized);
}

test "worker failures inside imported modules preserve cross-module call traces" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const sub_src =
        \\import paint.{draw, picture}
        \\fn make(divisor:int) -> picture
        \\  p := picture(100,80)
        \\  y := 10 / divisor
        \\  object.append(p, object.draw((0,0)--(50,y*1.0)))
        \\  return p
        \\end
        \\export first := make(1)
        \\export second := make(0)
        \\export third := make(1)
    ;
    const root_src =
        \\import "worker_sub.huak" as sub
        \\done := sub.first
    ;
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8) !l.compiler.ResolvedSource {
            if (std.mem.eql(u8, path, "worker_sub.huak")) return .{ .name = "worker_sub.huak", .source = sub_src };
            return error.FileNotFound;
        }
    };
    var marker: u8 = 0;
    var diagnostic: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(t.allocator, root_src, "worker_root.huak", .{
        .source_parser = .init(&library),
        .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = Resolver.resolve } },
    }, &diagnostic);
    defer program.deinit();
    try t.expect(program.task_regions.len > 0);

    var serial_runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, 1) }, .{});
    defer serial_runtime.deinit();
    var serial = try l.Machine.init(t.allocator, &program, serial_runtime.host(), .{});
    defer serial.deinit();
    var serial_exec: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &serial_runtime };
    serial_exec.attach(&serial);
    try t.expectError(error.RuntimeFailed, serial.execute(&.{}));

    var parallel_runtime = try l.Runtime.initWithBackends(t.allocator, t.allocator, .{ .typst = &library, .workers = .init(t.io, 4) }, .{});
    defer parallel_runtime.deinit();
    var parallel = try l.Machine.init(t.allocator, &program, parallel_runtime.host(), .{});
    defer parallel.deinit();
    var parallel_exec: l.tasks.Executor = .{ .allocator = t.allocator, .runtime = &parallel_runtime };
    parallel_exec.attach(&parallel);
    try t.expectError(error.RuntimeFailed, parallel.execute(&.{}));

    const expected = serial.failure.?;
    const actual = parallel.failure.?;
    try t.expectEqualStrings("worker_sub.huak", actual.diagnostic.fileName().?);
    try t.expectEqualStrings(expected.diagnostic.fileName().?, actual.diagnostic.fileName().?);
    try t.expectEqualDeep(expected.diagnostic.span, actual.diagnostic.span);
    try t.expectEqualStrings(expected.text(), actual.text());
    try t.expectEqual(serial.steps, parallel.steps);
    try t.expectEqual(@as(usize, 3), actual.trace.len);
    try t.expectEqualDeep(expected.trace, actual.trace);
    try t.expectEqualStrings("make", actual.trace[0].function);
    try t.expectEqualStrings("worker_sub.huak", program.modules[actual.trace[0].module].name);
    try t.expectEqualStrings("<script>", actual.trace[1].function);
    try t.expectEqualStrings("worker_sub.huak", program.modules[actual.trace[1].module].name);
    try t.expectEqualStrings("<script>", actual.trace[2].function);
    try t.expectEqual(@as(u32, 0), actual.trace[2].module);
    try t.expectEqual(std.mem.find(u8, root_src, "import \"worker_sub.huak\"").?, actual.trace[2].span.start);
}
