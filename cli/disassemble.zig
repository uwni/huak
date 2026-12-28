//! Human-readable inspection of the instructions actually executed by the VM.
const std = @import("std");
const bc = @import("huak").language.bytecode;

pub fn write(program: *const bc.Program, writer: *std.Io.Writer) !void {
    try writer.print("program {s}\n", .{program.name});
    for (program.parameters) |parameter| {
        try writer.print("param {s}: {f} (global {d}){s}\n", .{ parameter.name, program.fmtType(parameter.kind), parameter.global, if (parameter.default != null) " = default" else " required" });
    }
    for (program.records, 0..) |record, index| {
        try writer.print("struct {d} {s}\n", .{ index, record.name });
        for (record.fields) |field| try writer.print("  {s}: {f}{s}\n", .{ field.name, program.fmtType(field.kind), if (field.default_function != null) " = default" else "" });
    }
    for (program.groups, 0..) |group, index| {
        const module_name = if (group.module < program.modules.len) program.modules[group.module].name else "builtin";
        try writer.print("precedence {d} {s} associativity {s} [{s}]\n", .{ index, group.name, @tagName(group.associativity), module_name });
    }
    for (program.outputs) |output| try writer.print("output {s} (global {d})\n", .{ output.name, output.global });
    for (program.exports) |exported| {
        switch (exported.target) {
            .global => |index| try writer.print("export {s} (global {d})\n", .{ exported.name, index }),
            .function => |index| try writer.print("export {s} (function {d})\n", .{ exported.name, index }),
            .template => |index| try writer.print("export {s} (template {d})\n", .{ exported.name, index }),
            .block => |index| try writer.print("export {s} (block in {s})\n", .{ exported.name, program.modules[index].name }),
            .builtin => |id| try writer.print("export {s} (builtin {s})\n", .{ exported.name, @tagName(id) }),
            .precedence => |index| try writer.print("export {s} (precedence {d})\n", .{ exported.name, index }),
            .record => |index| try writer.print("export {s} (struct {d})\n", .{ exported.name, index }),
            .namespace => |index| try writer.print("export {s} (namespace {s})\n", .{ exported.name, program.modules[index].name }),
        }
        for (exported.mixfix, 0..) |forms, index| for (forms) |form| {
            try writer.print("  mixfix({s}) {s}{s}", .{ exported.name, if (index != 0) "_ " else "", form.head });
            for (form.parts) |part| try writer.print(" {s}", .{part orelse "_"});
            try writer.print(" in precedence {d}\n", .{form.group});
        };
    }
    for (program.functions, 0..) |*function, index| {
        if (!function.validSteps()) return error.InvalidSourceMap;
        const module_name = if (function.module < program.modules.len) program.modules[function.module].name else program.name;
        try writer.print("\nfn {d} {s} -> {f} [{s}]  {d} registers ({d} locals)\n", .{ index, function.name, program.fmtType(function.result), module_name, function.frame_len, function.local_types.len });
        for (function.code, 0..) |instruction, address| {
            try writer.print("  {d:0>5} {s: <20}", .{ address, @tagName(instruction.op) });
            try operands(writer, program, function, address);
            try writer.writeAll("  ;");
            var offset: u32 = 0;
            while (instruction.event(offset)) |step| : (offset += 1) {
                const location = function.eventLocation(address, offset);
                const source_module = location.module;
                const origin = if (source_module < program.modules.len) program.modules[source_module].source_text else program.source_text;
                const diagnostic: bc.source.Diagnostic = .{ .span = location.span };
                const position = diagnostic.position(origin);
                try writer.writeByte(' ');
                if (instruction.address.direct()) try writer.print("{s}=", .{@tagName(step.op)});
                if (source_module != function.module and source_module < program.modules.len)
                    try writer.print("{s}:", .{program.modules[source_module].name});
                try writer.print("{d}:{d}", .{ position.line, position.column });
            }
            try writer.writeByte('\n');
        }
    }
}

fn window(writer: *std.Io.Writer, range: bc.Instruction.Window) !void {
    if (range.len == 0) return;
    try writer.print(" r{d}", .{range.base});
    if (range.len > 1) try writer.print("..r{d}", .{range.base + range.len - 1});
}

fn source(writer: *std.Io.Writer, kind: bc.Instruction.Source, index: u32) !void {
    const prefix: []const u8 = switch (kind) {
        .register => "r",
        .local => "local r",
        .constant => "k",
        .global => "g",
    };
    try writer.print(" {s}{d}", .{ prefix, index });
}

fn operands(writer: *std.Io.Writer, program: *const bc.Program, function: *const bc.Function, ip: usize) !void {
    const ins = function.code[ip];
    if (ins.mode == .dead) {
        try writer.writeAll(" dead");
    } else {
        if (ins.mode != .tagged) try writer.print(" {s}", .{@tagName(ins.mode)});
        if (function.unitPlan(ip)) |plan| {
            try writer.print(" [L{d} A{d}]", .{ plan.result.length, plan.result.angle });
        }
        const regs = try function.validateOperands(program, ip);
        if (ins.address.bind.mode()) |mode| {
            try writer.print(" local r{d} ({s})", .{ ins.dst, @tagName(mode) });
        } else try window(writer, regs.writes);
        if (regs.updates.len != 0) {
            try writer.writeAll(" +");
            try window(writer, regs.updates);
        }
        if (ins.checksLocal()) try writer.writeAll(" check");
        if ((regs.writes.len != 0 or regs.updates.len != 0) and (ins.address.direct() or regs.reads == .pair or regs.reads.window.len != 0))
            try writer.writeAll(" <-");
        if (ins.op.info().inputs == .ab) {
            try source(writer, ins.address.left, ins.a);
            try writer.writeByte(',');
            try source(writer, ins.address.right, ins.b);
        } else if (ins.op == .load_local and ins.address.direct()) {
            try source(writer, .local, ins.a);
        } else {
            try window(writer, regs.reads.window);
        }
        if (ins.address.transfer) {
            try writer.writeAll("  transfer");
            try window(writer, regs.discard);
        }
    }
    if (ins.address.bind == .branch) try writer.print("  jump_if_false @{d}", .{ins.dst});
    switch (ins.op.immediate()) {
        .none => {},
        .constant => try writer.print("  k{d}", .{ins.a}),
        .global => try writer.print("  g{d}", .{ins.a}),
        .local => if (ins.mode == .dead) try writer.print("  local {d}", .{ins.a}),
        .target => try writer.print("  @{d}", .{ins.a}),
        .module => try writer.print("  module {d}", .{ins.a}),
        .arguments => try writer.print("  {d} argc={d}", .{ ins.a, ins.b }),
        .binding => {
            if (ins.a >= program.bindings.len) return error.InvalidBinding;
            const binding = program.bindings[ins.a];
            if (ins.op == .bind_parameters) try writer.print("  argc={d} fixed={d} rest", .{ ins.b, binding.fixed.len });
            try writer.print("  {f}", .{program.fmtType(binding.kind)});
        },
        .field => try writer.print("  k{d} hint={d}", .{ ins.a, ins.b }),
        .append => try writer.print("  count={d} rhs={d}", .{ ins.a, ins.b }),
        .cursor => if (ins.collectionCursor()) |cursor| try writer.print("  capacity from r{d}", .{cursor.base}),
        .count => try writer.print("  count={d}", .{ins.a}),
        .mode => try writer.print("  mode={d}", .{ins.a}),
        .typst => {
            if (ins.op.info().pool == .string) try writer.print("  k{d}", .{ins.a});
            const captures = ins.typstCaptures();
            try writer.print("  pairs={d}{s}", .{ captures.pairs, if (captures.whole) " huak" else "" });
        },
    }
    if (ins.hints.follow != .none) try writer.print("  follow={s}", .{@tagName(ins.hints.follow)});
}

test "disassembly distinguishes register reuse, direct sources, conversions and each source origin" {
    const main = "x + g\ny = a";
    const origins = [_]bc.Location{
        .{ .span = .{ .start = 0, .end = 1 } },
        .{ .module = 1, .span = .{ .start = 3, .end = 4 } },
        .{ .span = .{ .start = 2, .end = 3 } },
        .{},
        .{},
        .{},
        .{},
        .{},
        .{},
        .{},
    };
    var f: bc.Function = .{
        .name = "script",
        .code = &.{
            .{ .op = .add, .mode = .int, .dst = 2, .address = .{ .left = .local, .right = .global } },
            .{ .op = .multiply, .mode = .int, .a = 2, .dst = 1, .address = .{ .right = .constant, .bind = .to_number } },
            .{ .op = .load_local, .mode = .tagged, .a = 1, .dst = 0, .address = .{ .bind = .tagged } },
            .{ .op = .jump, .mode = .tagged, .a = 4 },
            .{ .op = .halt, .mode = .tagged },
        },
        .first_steps = &.{ 0, 3, 6, 8, 9 },
        .locations = .{ .wide = &origins },
        .parameters = &.{},
        .local_types = &.{ .any, .number },
        .frame_len = 3,
        .result = .unit,
    };
    var program: bc.Program = .{
        .name = "main",
        .source_text = main,
        .arena = .init(std.testing.allocator),
        .functions = (&f)[0..1],
        .modules = &.{
            .{ .name = "main", .source_text = main, .entry = 0, .exports = &.{} },
            .{ .name = "lib", .source_text = "a\n g", .entry = 0, .exports = &.{} },
        },
        .constants = &.{.{ .int = 3 }},
        .parameters = &.{},
        .global_types = &.{.int},
        .global_names = &.{"g"},
        .readonly_globals = &.{false},
    };
    defer program.deinit();
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try write(&program, &writer);
    for ([_][]const u8{
        "int r2 <- local r0, g0  ; load_local=1:1 load_global=lib:2:2 add=1:3",
        "int local r1 (to_number) <- r2, k0  ; constant=1:1 multiply=1:1 store_local=1:1",
        "local r0 (tagged) <- local r1  ; load_local=1:1 store_local=1:1",
        "@4  ; 1:1",
        "00004 halt",
    }) |text| try std.testing.expect(std.mem.find(u8, writer.buffered(), text) != null);
    try std.testing.expect(std.mem.find(u8, writer.buffered(), "00005 ") == null);
    f.first_steps = &.{};
    try std.testing.expectError(error.InvalidSourceMap, write(&program, &writer));
}

test "disassembly reports argument windows, binding slots and result contracts" {
    const t = std.testing;
    const input = "expand_block take(n:int, xs:float...)->float; ...; xs[n]; end; x:=take(0,3) do end";
    var diagnostic: ?bc.source.Diagnostic = null;
    var program = try @import("huak").language.compiler.compile(t.allocator, input, "rest.huak", .{ .optimize = false }, &diagnostic);
    defer program.deinit();
    var buffer: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try write(&program, &writer);
    for ([_][]const u8{ "bind_parameters", "+ r0..r1 <- r2..r3  argc=2 fixed=1 rest  number", "finish_result", "r2 <- r2  number" }) |text|
        try t.expect(std.mem.find(u8, writer.buffered(), text) != null);
}
