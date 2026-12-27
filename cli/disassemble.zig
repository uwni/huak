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
    for (program.functions, 0..) |function, index| {
        const module_name = if (function.module < program.modules.len) program.modules[function.module].name else program.name;
        try writer.print("\nfn {d} {s} -> {f} [{s}]  {d} registers ({d} locals)\n", .{ index, function.name, program.fmtType(function.result), module_name, function.frame_len, function.local_types.len });
        for (function.code, 0..) |instruction, address| {
            const location = function.location(address);
            const source_module = location.module;
            const origin = if (source_module < program.modules.len) program.modules[source_module].source_text else program.source_text;
            const diagnostic: bc.source.Diagnostic = .{ .span = location.span };
            const position = diagnostic.position(origin);
            try writer.print("  {d:0>5} {s: <20}", .{ address, @tagName(instruction.op) });
            try operands(writer, instruction, function.frame_len);
            try writer.writeAll("  ; ");
            if (source_module != function.module and source_module < program.modules.len)
                try writer.print("{s}:", .{program.modules[source_module].name});
            try writer.print("{d}:{d}\n", .{ position.line, position.column });
        }
    }
}

fn window(writer: *std.Io.Writer, range: bc.Instruction.Window) !void {
    if (range.len == 0) return;
    try writer.print(" r{d}", .{range.base});
    if (range.len > 1) try writer.print("..r{d}", .{range.base + range.len - 1});
}

fn operands(writer: *std.Io.Writer, ins: bc.Instruction, frame_len: u32) !void {
    if (ins.mode == .dead) {
        try writer.writeAll(" dead");
    } else {
        if (ins.mode != .tagged) try writer.print(" {s}", .{@tagName(ins.mode)});
        const regs = try ins.registers(frame_len);
        try window(writer, regs.writes);
        if (regs.updates.len != 0) {
            try writer.writeAll(" +");
            try window(writer, regs.updates);
        }
        if (ins.checksLocal()) try writer.writeAll(" check");
        if (regs.writes.len != 0 and (regs.reads == .pair or regs.reads.window.len != 0))
            try writer.writeAll(" <-");
        switch (regs.reads) {
            .window => |read| try window(writer, read),
            .pair => |pair| try writer.print(" r{d}, r{d}", .{ pair[0], pair[1] }),
        }
        if (ins.op == .call and ins.transfer) {
            try writer.writeAll("  transfer");
            try window(writer, regs.discard);
        }
    }
    switch (ins.op) {
        .constant => try writer.print("  k{d}", .{ins.a}),
        .load_global, .store_global => try writer.print("  g{d}", .{ins.a}),
        .load_local, .store_local => if (ins.mode == .dead) try writer.print("  local {d}", .{ins.a}),
        .jump, .jump_if_false, .iterate_test, .iterate_advance => try writer.print("  @{d}", .{ins.a}),
        .import_module, .check_module => try writer.print("  module {d}", .{ins.a}),
        .call, .call_builtin, .call_value, .bind_function, .bind_arguments, .make_record => try writer.print("  {d} argc={d}", .{ ins.a, ins.b }),
        .field, .set_field => try writer.print("  k{d} hint={d}", .{ ins.a, ins.b }),
        .list_append_items => try writer.print("  count={d} rhs={d}", .{ ins.a, ins.b }),
        .list_collect => if (ins.collectionCursor()) |cursor| try writer.print("  capacity from r{d}", .{cursor.base}),
        .make_list, .make_dict => try writer.print("  count={d}", .{ins.a}),
        .iterate_init, .slice => try writer.print("  mode={d}", .{ins.a}),
        .typst, .typst_module, .typst_metrics => {
            if (ins.op.info().pool == .string) try writer.print("  k{d}", .{ins.a});
            const captures = ins.typstCaptures();
            try writer.print("  pairs={d}{s}", .{ captures.pairs, if (captures.whole) " huak" else "" });
        },
        else => {},
    }
    if (ins.follow != .none) try writer.print("  follow={s}", .{@tagName(ins.follow)});
}
