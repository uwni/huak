//! One ordered script execution, ending in an owned output handoff. VM storage,
//! fonts, parameter data and unused geometry are freed before rendering starts.
const std = @import("std");
const huak = @import("huak");
const typst = @import("libtypst");
const language = huak.language;
const flags = @import("options.zig");
const Report = @import("Report.zig");

pub fn execute(allocator: std.mem.Allocator, io: std.Io, backends: language.Runtime.Backends, program: *const language.bytecode.Program, options: flags.Options, path: []const u8, source: []const u8, report: *Report) !language.OutputBatch {
    var temporary: std.heap.ArenaAllocator = .init(allocator);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    // Reject unavailable outputs before parameter/font setup or execution.
    const selected = try scratch.alloc(*const language.bytecode.Output, options.outputs.len);
    for (options.outputs, selected) |requested, *selection| {
        const output = program.outputNamed(requested.name) orelse {
            if (std.mem.eql(u8, requested.name, language.bytecode.Output.default_name)) {
                return report.fail("{s}: no default output; declare 'default <picture>' or select --output NAME=FILE", .{path});
            } else {
                return report.fail("{s}: output '{s}' is not defined", .{ path, requested.name });
            }
        };
        selection.* = output;
    }
    var machine = try language.Machine.init(allocator, program, .{}, .{});
    defer machine.deinit();
    const overrides = try scratch.alloc(language.Machine.Override, options.parameters.len);
    for (overrides, options.parameters) |*to, from| to.* = .{ .name = from.name, .value = from.value };
    machine.prepareParameters(overrides) catch |err| return report.machineFailure(&machine, path, source, err);
    const inputs = try language.Runtime.Options.scriptInputs(scratch, &machine);
    const fonts = try loadFonts(io, scratch, options.fonts, report);
    try checkFontDirs(io, options.font_dirs, report);
    var runtime = try language.Runtime.initWithBackends(allocator, std.heap.c_allocator, backends, .{
        .font_sources = fonts,
        .font_dirs = options.font_dirs,
        .system_fonts = options.system_fonts,
        .use_bundled_fonts = options.bundled_fonts,
        .inputs = inputs,
    });
    defer runtime.deinit();
    machine.host = runtime.host();
    var workers: language.tasks.Executor = .{ .allocator = allocator, .runtime = &runtime };
    workers.attach(&machine);
    _ = machine.execute(&.{}) catch |err| return report.machineFailure(&machine, path, source, err);
    try report.finishExecution(path, runtime.diagnostics);
    const printed = runtime.printedText();
    if (printed.len != 0) try (if (options.json) std.Io.File.stderr() else std.Io.File.stdout()).writeStreamingAll(io, printed);
    // Validate all dynamic results before rendering any file.
    const targets = try scratch.alloc(language.types.Value, options.outputs.len);
    for (options.outputs, selected, targets) |requested, output, *target| {
        target.* = machine.getGlobalAt(output.global) orelse {
            const detail = language.compiler.Diagnostic.init(output.span, "output '{s}' is uninitialized", .{requested.name});
            report.print(path, source, &detail);
            return error.Reported;
        };
        if (!target.valueType().is(.picture)) {
            const detail = language.compiler.Diagnostic.init(output.span, "output '{s}' must be a picture, found {f}", .{ requested.name, program.fmtType(target.valueType()) });
            report.print(path, source, &detail);
            return error.Reported;
        }
    }
    return runtime.takeOutputs(targets);
}

pub fn loadFonts(io: std.Io, allocator: std.mem.Allocator, font_paths: []const []const u8, report: *Report) ![]const typst.FontSource {
    const fonts = try allocator.alloc(typst.FontSource, font_paths.len);
    for (fonts, font_paths) |*font, font_path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, font_path, allocator, .unlimited) catch |err| {
            return report.fail("huak: cannot read font '{s}': {s}", .{ font_path, @errorName(err) });
        };
        font.* = .{ .data = bytes };
    }
    return fonts;
}

pub fn checkFontDirs(io: std.Io, font_dirs: []const []const u8, report: *Report) !void {
    // Discovery skips a missing directory; name a mistyped --font-path instead.
    for (font_dirs) |font_dir| {
        const directory = std.Io.Dir.cwd().openDir(io, font_dir, .{}) catch |err| {
            return report.fail("huak: cannot open font directory '{s}': {s}", .{ font_dir, @errorName(err) });
        };
        directory.close(io);
    }
}
