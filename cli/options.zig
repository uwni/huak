//! Command-line syntax only. Language parameter types are validated by the VM.
const std = @import("std");
const clap = @import("clap");
const notices = @import("huak").diagnostics;

pub const Command = enum { run, watch, check, disassemble, add, fetch, help };
pub const Parameter = struct { name: []const u8, value: []const u8 };
pub const Output = struct { name: []const u8, path: []const u8 };
pub const Options = struct {
    command: Command,
    script: ?[]const u8 = null,
    library: ?[]const u8 = null,
    fonts: []const []const u8 = &.{},
    font_dirs: []const []const u8 = &.{},
    system_fonts: bool = false,
    bundled_fonts: bool = true,
    parameters: []const Parameter = &.{},
    outputs: []const Output = &.{},
    /// Maximum simultaneous construction/output jobs. Null selects host CPUs.
    jobs: ?usize = null,
    /// Watch events use JSON Lines on stdout; script prints remain on stderr.
    json: bool = false,
    diagnostics: notices.Overrides = .{},
    warnings_as_errors: bool = false,
    /// Package command fields (`add`, `fetch`).
    registry_url: ?[]const u8 = null,
    package_spec: ?[]const u8 = null,
    alias: ?[]const u8 = null,
    global: bool = false,
};
/// The events `watch --json` writes, one JSON object a line, each named by
/// its `event` member.
pub const WatchEvent = enum { build_start, success, @"error" };

// The same upstream declarations drive token recognition and help output.
const main_params = clap.parseParamsComptime(
    \\--help       Display command usage.
    \\<COMMAND>    run, watch, check, disassemble, add, fetch or help.
);
const package_params = clap.parseParamsComptime(
    \\--as <NAME>  Namespace short name for this registry (add only).
    \\--global     Use the user-level global huak.zon.
    \\<ARG>...     Registry URL and package[@version] (add only).
);
const params = clap.parseParamsComptime(
    \\--param <NAME=VALUE>...  Set a declared script parameter.
    \\--diagnostic <CODE=LEVEL>...  Override a diagnostic (off, info, warning, error).
    \\--warnings-as-errors     Treat remaining warnings as errors.
    \\--output <[NAME=]FILE>... Export a picture to SVG or PDF; NAME defaults to default.
    \\-j, --jobs <N>         Maximum parallel jobs; defaults to available CPUs.
    \\--libtypst <PATH>       Load the native libtypst dynamic library.
    \\--font <PATH>...        Load a TTF, OTF or TTC font.
    \\--font-path <DIR>...    Use the fonts in a directory and its subdirectories.
    \\--system-fonts          Also use the fonts installed on the system.
    \\--no-bundled-fonts      Disable bundled fonts.
    \\--json                  Emit watch build events as JSON Lines.
    \\<FILE>                  Script to compile or execute.
);
/// The options, each named as it is given after `--`, and the script file.
pub const Option = enum { param, diagnostic, @"warnings-as-errors", output, jobs, libtypst, font, @"font-path", @"system-fonts", @"no-bundled-fonts", json, file };
// Assign typed IDs once at comptime; runtime parsing never rematches names.
const option_params = blk: {
    var declarations: [params.len]clap.Param(Option) = undefined;
    for (params, 0..) |param, i| declarations[i] = .{
        .id = if (param.names.long) |name| @field(Option, name) else .file,
        .names = param.names,
        .takes_value = param.takes_value,
    };
    break :blk declarations;
};

pub fn writeUsage(writer: *std.Io.Writer) !void {
    try writer.writeAll(
        \\usage: huak run FILE.huak [OPTIONS]
        \\       huak watch FILE.huak [OPTIONS] [--json]
        \\       huak check FILE.huak [--libtypst PATH]
        \\       huak disassemble FILE.huak [--libtypst PATH]
        \\       huak add REGISTRY_URL PACKAGE[@VERSION] [--as NAME] [--global]
        \\       huak fetch [--global]
        \\       huak --help
        \\
        \\Commands and global options:
        \\
    );
    try clap.help(writer, clap.Help, &main_params, .{});
    try writer.writeAll("\nScript options (parameters, diagnostics, outputs, jobs and fonts require run or watch):\n");
    try clap.help(writer, clap.Help, &params, .{});
    try writer.writeAll("\nConfigurable diagnostics:\n");
    for (std.enums.values(notices.Code)) |code| {
        const definition = code.definition();
        try writer.print("  {s} ({s})  {s}\n", .{ @tagName(code), @tagName(definition.default_severity), definition.message });
    }
    try writer.writeAll("\nPackage options (add / fetch):\n");
    try clap.help(writer, clap.Help, &package_params, .{});
}

/// What the command line takes from the engine: the name of a script's
/// default export, which an output given without a name selects, and the
/// formats it renders, each named by the extension of the files it writes.
pub const Engine = struct { default_output: []const u8, formats: []const []const u8 };

/// The format of `formats` an output file is written in, by its extension.
pub fn formatOf(formats: []const []const u8, path: []const u8) ?usize {
    const extension = std.Io.Dir.path.extension(path);
    if (extension.len < 2) return null;
    for (formats, 0..) |format, index| if (std.mem.eql(u8, extension[1..], format)) return index;
    return null;
}

/// The extensions of the formats, written as a list: ".svg or .pdf".
const Extensions = struct {
    formats: []const []const u8,

    pub fn format(self: Extensions, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.formats, 0..) |name, index| {
            if (index != 0) try writer.writeAll(if (index + 1 == self.formats.len) " or " else ", ");
            try writer.print(".{s}", .{name});
        }
    }
};

/// Returned strings borrow args; owned parameter/font/output lists use allocator.
/// zig-clap handles options, assignments and --. The remaining checks express
/// huak's command, duplicate and script-parameter rules.
pub fn parse(allocator: std.mem.Allocator, args: []const []const u8, engine: Engine, diagnostic: *?[]const u8) !Options {
    diagnostic.* = null;
    var iterator: clap.args.SliceIterator = .{ .args = args };
    var detail: clap.Diagnostic = .{};
    var main_parser: clap.streaming.Clap(clap.Help, clap.args.SliceIterator) = .{ .params = &main_params, .iter = &iterator, .diagnostic = &detail };
    const first = (main_parser.next() catch |err| return clapFailure(allocator, diagnostic, detail, err)) orelse
        return fail(allocator, diagnostic, "expected run, watch, check, disassemble, add or fetch", .{});
    if (first.param.names.long != null) {
        if (args.len != 1) return fail(allocator, diagnostic, "help does not accept other arguments", .{});
        return .{ .command = .help };
    }
    // Subcommand precedes all script options; a leading -- is not a command.
    if (iterator.index != 1) return fail(allocator, diagnostic, "unknown command '{s}'", .{args[0]});
    const command = clap.parsers.enumeration(Command)(first.value.?) catch
        return fail(allocator, diagnostic, "unknown command '{s}'", .{first.value.?});
    if (command == .help) {
        if (args.len != 1) return fail(allocator, diagnostic, "help does not accept other arguments", .{});
        return .{ .command = .help };
    }
    if (command == .add or command == .fetch) return parsePackageCommand(allocator, command, &iterator, &detail, diagnostic);
    var result: Options = .{ .command = command };
    var parameters: std.ArrayList(Parameter) = .empty;
    errdefer parameters.deinit(allocator);
    var fonts: std.ArrayList([]const u8) = .empty;
    errdefer fonts.deinit(allocator);
    var font_dirs: std.ArrayList([]const u8) = .empty;
    errdefer font_dirs.deinit(allocator);
    var outputs: std.ArrayList(Output) = .empty;
    errdefer outputs.deinit(allocator);
    var parser: clap.streaming.Clap(Option, clap.args.SliceIterator) = .{ .params = &option_params, .iter = &iterator, .diagnostic = &detail };
    while (true) {
        const before = iterator.index;
        const arg = (parser.next() catch |err| return clapFailure(allocator, diagnostic, detail, err)) orelse break;
        const option = arg.param.id;
        const name = arg.param.names.long orelse "";
        const value = arg.value orelse "";
        if (option == .json and command != .watch)
            return fail(allocator, diagnostic, "--json is only valid with watch", .{});
        if (option != .file and command != .run and command != .watch and option != .libtypst)
            return fail(allocator, diagnostic, "--{s} is only valid with run or watch", .{name});
        // A separate value beginning with -- is a misplaced option. Attached
        // --name=--value remains literal, and -- may precede any file path.
        if (option != .file and iterator.index - before > 1 and std.mem.startsWith(u8, value, "--"))
            return fail(allocator, diagnostic, "missing value for '--{s}'", .{name});
        switch (option) {
            .diagnostic => {
                const at = std.mem.findScalar(u8, value, '=') orelse return fail(allocator, diagnostic, "diagnostic must use CODE=LEVEL: '{s}'", .{value});
                const code = std.meta.stringToEnum(notices.Code, value[0..at]) orelse
                    return fail(allocator, diagnostic, "unknown configurable diagnostic '{s}'", .{value[0..at]});
                const level = std.meta.stringToEnum(notices.Severity, value[at + 1 ..]) orelse
                    return fail(allocator, diagnostic, "invalid diagnostic level '{s}'; expected off, info, warning or error", .{value[at + 1 ..]});
                const slot = switch (code) {
                    inline else => |tag| &@field(result.diagnostics, @tagName(tag)),
                };
                if (slot.* != null) return fail(allocator, diagnostic, "duplicate diagnostic '{s}'", .{@tagName(code)});
                slot.* = level;
            },
            .@"warnings-as-errors" => {
                if (result.warnings_as_errors) return fail(allocator, diagnostic, "duplicate option '--{s}'", .{name});
                result.warnings_as_errors = true;
            },
            .json => {
                if (result.json) return fail(allocator, diagnostic, "duplicate option '--json'", .{});
                result.json = true;
            },
            .file => {
                if (result.script != null) return fail(allocator, diagnostic, "unexpected positional argument '{s}'", .{value});
                if (value.len == 0) return fail(allocator, diagnostic, "script path must not be empty", .{});
                result.script = value;
            },
            .@"no-bundled-fonts" => {
                if (!result.bundled_fonts) return fail(allocator, diagnostic, "duplicate option '--{s}'", .{name});
                result.bundled_fonts = false;
            },
            .@"system-fonts" => {
                if (result.system_fonts) return fail(allocator, diagnostic, "duplicate option '--{s}'", .{name});
                result.system_fonts = true;
            },
            .param => {
                const at = std.mem.findScalar(u8, value, '=') orelse return fail(allocator, diagnostic, "parameter must use NAME=VALUE: '{s}'", .{value});
                if (at == 0) return fail(allocator, diagnostic, "parameter name must not be empty", .{});
                const parameter: Parameter = .{ .name = value[0..at], .value = value[at + 1 ..] };
                for (parameters.items) |previous| if (std.mem.eql(u8, previous.name, parameter.name))
                    return fail(allocator, diagnostic, "duplicate parameter '{s}'", .{parameter.name});
                try parameters.append(allocator, parameter);
            },
            .output => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--output'", .{});
                const output: Output = if (std.mem.findScalar(u8, value, '=')) |at|
                    .{ .name = value[0..at], .path = value[at + 1 ..] }
                else
                    .{ .name = engine.default_output, .path = value };
                if (!identifier(output.name)) return fail(allocator, diagnostic, "output name must be an identifier: '{s}'", .{output.name});
                if (output.path.len == 0) return fail(allocator, diagnostic, "output path must not be empty", .{});
                if (formatOf(engine.formats, output.path) == null)
                    return fail(allocator, diagnostic, "output must end in {f}: '{s}'", .{ Extensions{ .formats = engine.formats }, output.path });
                for (outputs.items) |previous| if (std.mem.eql(u8, previous.path, output.path))
                    return fail(allocator, diagnostic, "duplicate output path '{s}'", .{output.path});
                try outputs.append(allocator, output);
            },
            .jobs => {
                if (result.jobs != null) return fail(allocator, diagnostic, "duplicate option '--{s}'", .{name});
                const jobs = std.fmt.parseInt(usize, value, 10) catch
                    return fail(allocator, diagnostic, "jobs must be a positive integer: '{s}'", .{value});
                if (jobs == 0) return fail(allocator, diagnostic, "jobs must be a positive integer: '{s}'", .{value});
                result.jobs = jobs;
            },
            .libtypst => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--{s}'", .{name});
                if (result.library != null) return fail(allocator, diagnostic, "duplicate option '--{s}'", .{name});
                result.library = value;
            },
            .font => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--{s}'", .{name});
                try fonts.append(allocator, value);
            },
            .@"font-path" => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--{s}'", .{name});
                try font_dirs.append(allocator, value);
            },
        }
    }
    if (result.script == null) return fail(allocator, diagnostic, "missing script path", .{});
    result.parameters = try parameters.toOwnedSlice(allocator);
    errdefer allocator.free(result.parameters);
    result.fonts = try fonts.toOwnedSlice(allocator);
    errdefer allocator.free(result.fonts);
    result.font_dirs = try font_dirs.toOwnedSlice(allocator);
    errdefer allocator.free(result.font_dirs);
    result.outputs = try outputs.toOwnedSlice(allocator);
    return result;
}

fn parsePackageCommand(allocator: std.mem.Allocator, command: Command, iterator: *clap.args.SliceIterator, detail: *clap.Diagnostic, diagnostic: *?[]const u8) !Options {
    var result: Options = .{ .command = command };
    var parser: clap.streaming.Clap(clap.Help, clap.args.SliceIterator) = .{ .params = &package_params, .iter = iterator, .diagnostic = detail };
    while (true) {
        const before = iterator.index;
        const arg = (parser.next() catch |err| return clapFailure(allocator, diagnostic, detail.*, err)) orelse break;
        const value = arg.value orelse "";
        if (arg.param.names.long) |name| {
            if (std.mem.eql(u8, name, "global")) {
                if (result.global) return fail(allocator, diagnostic, "duplicate option '--global'", .{});
                result.global = true;
            } else if (std.mem.eql(u8, name, "as")) {
                if (command != .add) return fail(allocator, diagnostic, "--as is only valid with add", .{});
                if (iterator.index - before > 1 and std.mem.startsWith(u8, value, "--")) return fail(allocator, diagnostic, "missing value for '--as'", .{});
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--as'", .{});
                if (result.alias != null) return fail(allocator, diagnostic, "duplicate option '--as'", .{});
                result.alias = value;
            }
        } else if (command != .add) {
            return fail(allocator, diagnostic, "unexpected positional argument '{s}'", .{value});
        } else if (result.registry_url == null) {
            if (value.len == 0) return fail(allocator, diagnostic, "registry URL must not be empty", .{});
            result.registry_url = value;
        } else if (result.package_spec == null) {
            if (value.len == 0) return fail(allocator, diagnostic, "package name must not be empty", .{});
            result.package_spec = value;
        } else return fail(allocator, diagnostic, "unexpected positional argument '{s}'", .{value});
    }
    if (command == .add) {
        if (result.registry_url == null) return fail(allocator, diagnostic, "missing registry URL", .{});
        if (result.package_spec == null) return fail(allocator, diagnostic, "missing package name", .{});
    }
    return result;
}

fn identifier(name: []const u8) bool {
    if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return false;
    for (name[1..]) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}

fn clapFailure(allocator: std.mem.Allocator, diagnostic: *?[]const u8, detail: clap.Diagnostic, err: anyerror) error{ OutOfMemory, InvalidArguments } {
    const name = detail.name.longest();
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidArgument => fail(allocator, diagnostic, "unknown option '{s}{s}'", .{ name.kind.prefix(), detail.arg }),
        error.MissingValue => fail(allocator, diagnostic, "missing value for '{s}{s}'", .{ name.kind.prefix(), name.name }),
        error.DoesntTakeValue => fail(allocator, diagnostic, "{s}{s} does not accept a value", .{ name.kind.prefix(), name.name }),
        else => fail(allocator, diagnostic, "argument parsing failed: {s}", .{@errorName(err)}),
    };
}

fn fail(allocator: std.mem.Allocator, diagnostic: *?[]const u8, comptime format: []const u8, args: anytype) error{ OutOfMemory, InvalidArguments } {
    diagnostic.* = try allocator.print(format, args);
    return error.InvalidArguments;
}

test {
    _ = @import("options_test.zig");
}
