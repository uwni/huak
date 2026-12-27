//! Tests of batching adjacent text assignments.
const std = @import("std");
const units = @import("drawing").units;
const bytecode = @import("../../bytecode.zig");
const I = bytecode.Instruction;
const Machine = @import("../../Machine.zig");
const testing = @import("testing.zig");
const TypstBatchProbe = testing.TypstBatchProbe;
const ins = testing.ins;
const testProgram = testing.testProgram;

test "adjacent text assignments batch until a result is observed" {
    const input =
        \\a:=typ[A]
        \\b:=typ[B]
        \\c:=typ[C]
        \\d:=typ[D]
        \\width:=c.width
        \\e:=typ[E]
        \\f:=typ[F]
        \\print(width)
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try TypstBatchProbe.compile(input, optimize);
        defer program.deinit();
        var probe: TypstBatchProbe = .{};
        var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(usize, 0), probe.single_calls);
        try std.testing.expectEqualSlices(usize, &.{ 4, 2 }, probe.batch_sizes[0..probe.batch_count]);
        try std.testing.expectEqual(@as(usize, 1), probe.fields);
        try std.testing.expectEqual(@as(usize, 1), probe.effects);
        try std.testing.expectEqual(units.fromPoints(3), machine.getGlobal("width").?.quantity);
        var serial_probe: TypstBatchProbe = .{};
        var serial = try Machine.init(std.testing.allocator, &program, serial_probe.host(false), .{});
        defer serial.deinit();
        _ = try serial.execute(&.{});
        try std.testing.expectEqual(serial.steps, machine.steps);
        try std.testing.expectEqualDeep(serial.globals, machine.globals);
        try std.testing.expectEqual(serial_probe.seen_count, probe.seen_count);
    }
}

test "text batching supports locals and treats function calls as barriers" {
    var program = try TypstBatchProbe.compile(
        \\fn make() -> text
        \\ local_a:=typ[Local A]
        \\ local_b:=typ[Local B]
        \\ return local_b
        \\end
        \\a:=typ[A]
        \\b:=typ[B]
        \\result:=make()
        \\c:=typ[C]
        \\d:=typ[D]
    , true);
    defer program.deinit();
    var probe: TypstBatchProbe = .{};
    var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    try std.testing.expectEqualSlices(usize, &.{ 2, 2, 2 }, probe.batch_sizes[0..probe.batch_count]);
    try std.testing.expectEqual(@as(usize, 3), machine.getGlobal("result").?.handle.index);
    try std.testing.expectEqual(@as(usize, 0), machine.registers.values.items.len);
}

test "text batch failures preserve successful bindings source positions and effects" {
    const input =
        \\first:=typ[First]
        \\second:=typ[FAIL first error]
        \\third:=typ[FAIL later error]
        \\print("must not execute")
    ;
    for ([_]bool{ false, true }) |optimize| {
        var program = try TypstBatchProbe.compile(input, optimize);
        defer program.deinit();
        var probe: TypstBatchProbe = .{};
        var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        try std.testing.expectEqual(@as(usize, 1), probe.batch_count);
        try std.testing.expect(machine.getGlobal("first") != null);
        try std.testing.expect(machine.getGlobal("second") == null);
        try std.testing.expect(machine.getGlobal("third") == null);
        try std.testing.expectEqual(@as(usize, 0), probe.effects);
        try std.testing.expectEqual(std.mem.find(u8, input, "typ[FAIL first").?, machine.failure.?.diagnostic.span.start);
        try std.testing.expectEqualStrings(probe.seen[1], machine.failure.?.native_message);
        @memset(&probe.message_storage, '?');
        try std.testing.expectEqualStrings(probe.seen[1], machine.failure.?.native_message);
        var serial_probe: TypstBatchProbe = .{};
        var serial = try Machine.init(std.testing.allocator, &program, serial_probe.host(false), .{});
        defer serial.deinit();
        try std.testing.expectError(error.RuntimeFailed, serial.execute(&.{}));
        try std.testing.expectEqual(serial.steps, machine.steps);
        try std.testing.expectEqualDeep(serial.globals, machine.globals);
        try std.testing.expectEqualDeep(serial.initialized, machine.initialized);
        try std.testing.expectEqual(serial.failure.?.diagnostic.span, machine.failure.?.diagnostic.span);
    }
}

// Force the trace itself to require a fresh page. Frame and argument
// allocations still use the ordinary allocator.
fn withoutTrace(vm: *Machine, target: bytecode.Value, args: []const bytecode.Value) !void {
    const saved = vm.arena;
    vm.arena = .init(std.testing.failing_allocator);
    defer {
        vm.arena.deinit();
        vm.arena = saved;
    }
    _ = try vm.invokeFunction(target, args);
    return error.ExpectedCallbackFailure;
}

test "native callbacks in a Typst batch distinguish a borrowed request site from an inner expression" {
    const t = std.testing;
    const Id = @import("../../builtin.zig").Id;
    const Value = bytecode.Value;
    const Probe = struct {
        vm: *Machine = undefined,
        target: Id,
        fail_trace: bool,

        fn batch(ptr: ?*anyopaque, _: std.mem.Allocator, requests: []const Machine.TypstRequest, out: []Value, diagnostic: *Machine.TypstBatchDiagnostic) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            try t.expectEqual(2, requests.len);
            out[0] = .{ .handle = .{ .kind = .text, .index = 0 } };
            diagnostic.completed = 1;
            try t.expect(self.vm.getGlobal("first") == null);
            const args: []const Value = if (self.target == .panic)
                &.{.{ .string = "second request" }}
            else
                &.{ self.vm.getGlobal("f").?, .{ .number = -1 }, .{ .number = 1 } };
            const target: Value = .{ .function = .{ .native = @backingInt(self.target) } };
            if (self.fail_trace) return withoutTrace(self.vm, target, args);
            _ = try self.vm.invokeFunction(target, args);
            return error.ExpectedCallbackFailure;
        }
    };
    const input =
        \\fn bad(x:float)->float return x/0 end
        \\f := bad
        \\first := typ[First]
        \\second := typ[Second]
    ;
    const second = std.mem.find(u8, input, "typ[Second]").?;
    const division = std.mem.find(u8, input, "x/0").?;
    for ([_]bool{ false, true }) |optimize| {
        var program = try TypstBatchProbe.compile(input, optimize);
        defer program.deinit();
        for ([_]Id{ .panic, .expr_roots }) |target| for ([_]bool{ false, true }) |fail_trace| {
            var probe: Probe = .{ .target = target, .fail_trace = fail_trace };
            var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .typstBatch = Probe.batch } }, .{});
            defer vm.deinit();
            probe.vm = &vm;
            try t.expectError(if (fail_trace) error.OutOfMemory else error.RuntimeFailed, vm.execute(&.{}));
            try t.expect(vm.getGlobal("first") != null);
            try t.expect(vm.getGlobal("second") == null);
            try t.expectEqual(second, vm.cursor.location(&program).span.start);
            const detail = &vm.failure.?;
            try t.expectEqualStrings(if (target == .panic) "panic" else "division by zero", detail.text());
            try t.expectEqual(if (target == .panic) second else division, detail.diagnostic.span.start);
            try t.expectEqual(@as(usize, if (target == .panic) 4 else 1), detail.diagnostic.position(input).line);
            try t.expectEqual(@as(usize, if (fail_trace) 0 else 1), detail.trace.len);
            if (!fail_trace) try t.expectEqual(detail.diagnostic.span, detail.trace[0].span);
        };
    }
}

test "recursive Typst batches at the same PC keep the innermost failure without a trace" {
    const t = std.testing;
    const Probe = struct {
        vm: *Machine = undefined,
        nested: bool = false,

        fn batch(ptr: ?*anyopaque, _: std.mem.Allocator, _: []const Machine.TypstRequest, out: []bytecode.Value, diagnostic: *Machine.TypstBatchDiagnostic) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            if (self.nested) {
                const panic = @import("../../builtin.zig").Id.panic;
                return withoutTrace(self.vm, .{ .function = .{ .native = @backingInt(panic) } }, &.{.{ .string = "inner" }});
            }
            out[0] = .{ .handle = .{ .kind = .text, .index = 0 } };
            diagnostic.completed = 1;
            self.nested = true;
            _ = try self.vm.invokeFunction(self.vm.getGlobal("render").?, &.{});
            return error.ExpectedCallbackFailure;
        }
    };
    const input =
        \\fn labels()->text
        \\  a := typ[A]
        \\  b := typ[B]
        \\  return b
        \\end
        \\render := labels
        \\result := labels()
    ;
    var program = try TypstBatchProbe.compile(input, false);
    defer program.deinit();
    var probe: Probe = .{};
    var vm = try Machine.init(t.allocator, &program, .{ .ptr = &probe, .vtable = &.{ .typstBatch = Probe.batch } }, .{});
    defer vm.deinit();
    probe.vm = &vm;
    try t.expectError(error.OutOfMemory, vm.execute(&.{}));
    try t.expectEqual(0, vm.failure.?.trace.len);
    try t.expectEqual(std.mem.find(u8, input, "typ[A]").?, vm.failure.?.diagnostic.span.start);
    try t.expectEqual(std.mem.find(u8, input, "typ[B]").?, vm.cursor.location(&program).span.start);
}

test "text batch planning preserves instruction limits without speculative requests" {
    var program = try TypstBatchProbe.compile(
        \\a:=typ[A]
        \\b:=typ[B]
        \\c:=typ[C]
        \\print("complete")
    , true);
    defer program.deinit();
    for (0..12) |limit| {
        var probe: TypstBatchProbe = .{};
        var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{ .instructions = limit });
        defer machine.deinit();
        const actual = machine.execute(&.{});
        var serial_probe: TypstBatchProbe = .{};
        var serial = try Machine.init(std.testing.allocator, &program, serial_probe.host(false), .{ .instructions = limit });
        defer serial.deinit();
        const expected = serial.execute(&.{});
        if (expected) |value| {
            try std.testing.expectEqualDeep(value, try actual);
        } else |err| try std.testing.expectError(err, actual);
        try std.testing.expectEqual(serial.steps, machine.steps);
        try std.testing.expectEqualDeep(serial.globals, machine.globals);
        try std.testing.expectEqualDeep(serial.initialized, machine.initialized);
        try std.testing.expectEqual(serial_probe.seen_count, probe.seen_count);
        try std.testing.expectEqual(serial_probe.effects, probe.effects);
        if (serial.failure) |failure| try std.testing.expectEqual(failure.diagnostic.span, machine.failure.?.diagnostic.span);
    }
}

test "text batching has a bounded descriptor budget" {
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    for (0..130) |index| try writer.writer.print("text_{d}:=typ[Label {d}]\n", .{ index, index });
    var program = try TypstBatchProbe.compile(writer.written(), true);
    defer program.deinit();
    var probe: TypstBatchProbe = .{};
    var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    try std.testing.expectEqualSlices(usize, &.{ 64, 64, 2 }, probe.batch_sizes[0..probe.batch_count]);
    try std.testing.expectEqual(@as(usize, 130), probe.seen_count);
    try std.testing.expectEqual(@as(usize, 129), machine.getGlobal("text_129").?.handle.index);
}

test "fatal text batch failures locate their request without a recoverable prefix" {
    const input =
        \\first:=typ[First]
        \\second:=typ[Second]
        \\third:=typ[Third]
        \\print("must not execute")
    ;
    var program = try TypstBatchProbe.compile(input, true);
    defer program.deinit();
    var probe: TypstBatchProbe = .{ .fatal_index = 2 };
    var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
    defer machine.deinit();
    try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
    try std.testing.expectEqual(std.mem.find(u8, input, "typ[Third]").?, machine.failure.?.diagnostic.span.start);
    try std.testing.expect(std.mem.find(u8, machine.failure.?.text(), "TypstPanic") != null);
    try std.testing.expectEqual(@as(u64, 5), machine.steps);
    try std.testing.expect(machine.getGlobal("first") == null);
    try std.testing.expectEqual(@as(usize, 0), probe.effects);
    var invalid_probe: TypstBatchProbe = .{ .fatal_index = 3 };
    var invalid = try Machine.init(std.testing.allocator, &program, invalid_probe.host(true), .{});
    defer invalid.deinit();
    try std.testing.expectError(error.RuntimeFailed, invalid.execute(&.{}));
    try std.testing.expect(std.mem.find(u8, invalid.failure.?.text(), "invalid Typst batch failure index") != null);
}

test "text batch planning preserves malformed bytecode error order" {
    const locations = [_]bytecode.Location{
        .{ .span = .{ .start = 10, .end = 11 } },
        .{ .span = .{ .start = 12, .end = 13 } },
        .{ .span = .{ .start = 20, .end = 21 } },
        .{ .span = .{ .start = 22, .end = 23 } },
        .{ .span = .{ .start = 30, .end = 31 } },
        .{ .span = .{ .start = 32, .end = 33 } },
        .{},
    };
    for (0..3) |kind| {
        var code = [_]I{
            .{ .op = .typst, .a = 0 },
            .{ .op = .store_global, .a = 0 },
            .{ .op = .typst, .a = 1 },
            .{ .op = .store_global, .a = 1 },
            .{ .op = .typst, .a = 2 },
            .{ .op = .store_global, .a = 2 },
            ins(.halt, 0),
        };
        var readonly = [_]bool{ false, false, false };
        switch (kind) {
            0 => code[4].a = 100,
            1 => code[5].a = 100,
            2 => readonly[2] = true,
            else => unreachable,
        }
        var program = try testProgram(&.{.{ .name = "script", .code = &code, .locations = .{ .wide = &locations }, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{ .{ .string = "A" }, .{ .string = "B" }, .{ .string = "C" } }, &.{ "a", "b", "c" }, &.{ .text, .text, .text });
        defer program.deinit();
        program.readonly_globals = &readonly;
        var probe: TypstBatchProbe = .{};
        var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
        defer machine.deinit();
        try std.testing.expectError(error.RuntimeFailed, machine.execute(&.{}));
        var serial_probe: TypstBatchProbe = .{};
        var serial = try Machine.init(std.testing.allocator, &program, serial_probe.host(false), .{});
        defer serial.deinit();
        try std.testing.expectError(error.RuntimeFailed, serial.execute(&.{}));
        try std.testing.expectEqual(@as(usize, 1), probe.batch_count);
        try std.testing.expectEqual(serial_probe.seen_count, probe.seen_count);
        try std.testing.expectEqual(serial.steps, machine.steps);
        try std.testing.expectEqual(serial.failure.?.diagnostic.span, machine.failure.?.diagnostic.span);
        try std.testing.expectEqualStrings(serial.failure.?.text(), machine.failure.?.text());
        try std.testing.expectEqualDeep(serial.globals, machine.globals);
        try std.testing.expectEqualDeep(serial.initialized, machine.initialized);
        try std.testing.expectEqualDeep(serial.registers.status.items, machine.registers.status.items);
        for (serial.registers.status.items, 0..) |state, i| if (state != .empty)
            try std.testing.expectEqualDeep(serial.registers.values.items[i], machine.registers.values.items[i]);
    }
}

test "text batching honors entry jumps and repeated target assignments" {
    const code = [_]I{
        ins(.jump, 3),         ins(.typst, 0),        ins(.store_global, 0),
        ins(.typst, 1),        ins(.store_global, 1), ins(.typst, 2),
        ins(.store_global, 1), ins(.halt, 0),
    };
    var program = try testProgram(&.{.{ .name = "script", .code = &code, .parameters = &.{}, .result = .unit, .local_types = &.{} }}, &.{ .{ .string = "Skipped" }, .{ .string = "A" }, .{ .string = "B" } }, &.{ "skipped", "result" }, &.{ .text, .text });
    defer program.deinit();
    var probe: TypstBatchProbe = .{};
    var machine = try Machine.init(std.testing.allocator, &program, probe.host(true), .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    try std.testing.expectEqualSlices(usize, &.{2}, probe.batch_sizes[0..probe.batch_count]);
    try std.testing.expect(machine.getGlobal("skipped") == null);
    try std.testing.expectEqual(@as(usize, 1), machine.getGlobal("result").?.handle.index);
    try std.testing.expectEqual(@as(u64, 6), machine.steps);
}

test "text batch failures across expanded template modules locate the template origin" {
    const compiler = @import("../../compiler.zig");
    const tmpl_src =
        \\export expand_block labels()
        \\  ...
        \\  second := typ[FAIL from template]
        \\end
    ;
    const root_src =
        \\import "tmpl.huak" as t
        \\t.labels() do
        \\  first := typ[First root]
        \\end
    ;
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8) !compiler.ResolvedSource {
            if (std.mem.eql(u8, path, "tmpl.huak")) return .{ .name = "tmpl.huak", .source = tmpl_src };
            return error.FileNotFound;
        }
    };
    var marker: u8 = 0;
    for ([_]bool{ false, true }) |optimize| {
        var diagnostic: ?@import("../../source.zig").Diagnostic = null;
        var program = try compiler.compile(std.testing.allocator, root_src, "root-batch.huak", .{
            .optimize = optimize,
            .source_parser = @import("../parser/testing.zig").TestSourceParser.parser,
            .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = Resolver.resolve } },
        }, &diagnostic);
        defer program.deinit();
        var batched_probe: TypstBatchProbe = .{};
        var batched = try Machine.init(std.testing.allocator, &program, batched_probe.host(true), .{});
        defer batched.deinit();
        try std.testing.expectError(error.RuntimeFailed, batched.execute(&.{}));
        try std.testing.expectEqual(@as(usize, 1), batched_probe.batch_count);

        var serial_probe: TypstBatchProbe = .{};
        var serial = try Machine.init(std.testing.allocator, &program, serial_probe.host(false), .{});
        defer serial.deinit();
        try std.testing.expectError(error.RuntimeFailed, serial.execute(&.{}));

        const expected = serial.failure.?;
        const actual = batched.failure.?;
        try std.testing.expectEqualStrings("tmpl.huak", actual.diagnostic.fileName().?);
        try std.testing.expectEqual(std.mem.find(u8, tmpl_src, "typ[FAIL from template]").?, actual.diagnostic.span.start);
        try std.testing.expectEqualStrings(expected.diagnostic.fileName().?, actual.diagnostic.fileName().?);
        try std.testing.expectEqualDeep(expected.diagnostic.span, actual.diagnostic.span);
        try std.testing.expectEqualDeep(expected.trace, actual.trace);
        try std.testing.expectEqual(serial.steps, batched.steps);
    }
}
