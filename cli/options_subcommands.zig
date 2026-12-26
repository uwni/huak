//! Subcommand option parsers for `doc`, `add`, and `fetch`.
const std = @import("std");
const clap = @import("clap");
const opts = @import("options.zig");
const Options = opts.Options;
const Command = opts.Command;
const DocFormat = opts.DocFormat;
const fail = opts.fail;
const clapFailure = opts.clapFailure;

pub const package_params = clap.parseParamsComptime(
    \\--as <NAME>  Namespace short name for this registry (add only).
    \\--global     Use the user-level global huak.zon.
    \\<ARG>...     Registry URL and package[@version] (add only).
);

pub const doc_params = clap.parseParamsComptime(
    \\--output <FILE>         Write generated documentation to FILE.
    \\--format <FMT>          Output format: pdf, html or typst (inferred or pdf). PDF uses native drawings, HTML embeds SVG, Typst includes PDF files.
    \\--check                 Verify docs, examples and Typst compilation without writing unless --output is set.
    \\--no-examples           Skip executing ```example``` blocks.
    \\-j, --jobs <N>          Maximum parallel jobs; defaults to available CPUs.
    \\--libtypst <PATH>       Load the native libtypst dynamic library.
    \\--font <PATH>...        Load a TTF, OTF or TTC font.
    \\--font-path <DIR>...    Use the fonts in a directory and its subdirectories.
    \\--system-fonts          Also use the fonts installed on the system.
    \\--no-bundled-fonts      Disable bundled fonts.
    \\<PATH>                  Package directory or .huak file (default: current directory).
);

const DocOption = enum { output, format, check, @"no-examples", jobs, libtypst, font, @"font-path", @"system-fonts", @"no-bundled-fonts", path };
const doc_option_params = blk: {
    var declarations: [doc_params.len]clap.Param(DocOption) = undefined;
    for (doc_params, 0..) |param, i| declarations[i] = .{
        .id = if (param.names.long) |name| @field(DocOption, name) else .path,
        .names = param.names,
        .takes_value = param.takes_value,
    };
    break :blk declarations;
};

pub fn parseDoc(allocator: std.mem.Allocator, iterator: *clap.args.SliceIterator, detail: *clap.Diagnostic, diagnostic: *?[]const u8) !Options {
    var result: Options = .{ .command = .doc };
    var fonts: std.ArrayList([]const u8) = .empty;
    errdefer fonts.deinit(allocator);
    var font_dirs: std.ArrayList([]const u8) = .empty;
    errdefer font_dirs.deinit(allocator);
    var parser: clap.streaming.Clap(DocOption, clap.args.SliceIterator) = .{ .params = &doc_option_params, .iter = iterator, .diagnostic = detail };
    while (true) {
        const before = iterator.index;
        const arg = (parser.next() catch |err| return clapFailure(allocator, diagnostic, detail.*, err)) orelse break;
        const option = arg.param.id;
        const name = arg.param.names.long orelse "";
        const value = arg.value orelse "";
        if (option != .path and iterator.index - before > 1 and std.mem.startsWith(u8, value, "--"))
            return fail(allocator, diagnostic, "missing value for '--{s}'", .{name});
        switch (option) {
            .output => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--output'", .{});
                if (result.doc_output != null) return fail(allocator, diagnostic, "duplicate option '--output'", .{});
                result.doc_output = value;
            },
            .format => {
                if (result.doc_format != null) return fail(allocator, diagnostic, "duplicate option '--format'", .{});
                result.doc_format = std.meta.stringToEnum(DocFormat, value) orelse
                    return fail(allocator, diagnostic, "invalid doc format '{s}'; expected pdf, html or typst", .{value});
            },
            .check => {
                if (result.doc_check) return fail(allocator, diagnostic, "duplicate option '--check'", .{});
                result.doc_check = true;
            },
            .@"no-examples" => {
                if (!result.doc_render_examples) return fail(allocator, diagnostic, "duplicate option '--no-examples'", .{});
                result.doc_render_examples = false;
            },
            .jobs => {
                if (result.jobs != null) return fail(allocator, diagnostic, "duplicate option '--jobs'", .{});
                const jobs = std.fmt.parseInt(usize, value, 10) catch
                    return fail(allocator, diagnostic, "jobs must be a positive integer: '{s}'", .{value});
                if (jobs == 0) return fail(allocator, diagnostic, "jobs must be a positive integer: '{s}'", .{value});
                result.jobs = jobs;
            },
            .libtypst => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--libtypst'", .{});
                if (result.library != null) return fail(allocator, diagnostic, "duplicate option '--libtypst'", .{});
                result.library = value;
            },
            .font => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--font'", .{});
                try fonts.append(allocator, value);
            },
            .@"font-path" => {
                if (value.len == 0) return fail(allocator, diagnostic, "empty value for '--font-path'", .{});
                try font_dirs.append(allocator, value);
            },
            .@"system-fonts" => {
                if (result.system_fonts) return fail(allocator, diagnostic, "duplicate option '--system-fonts'", .{});
                result.system_fonts = true;
            },
            .@"no-bundled-fonts" => {
                if (!result.bundled_fonts) return fail(allocator, diagnostic, "duplicate option '--no-bundled-fonts'", .{});
                result.bundled_fonts = false;
            },
            .path => {
                if (result.script != null) return fail(allocator, diagnostic, "unexpected positional argument '{s}'", .{value});
                if (value.len == 0) return fail(allocator, diagnostic, "documentation path must not be empty", .{});
                result.script = value;
            },
        }
    }
    result.fonts = try fonts.toOwnedSlice(allocator);
    errdefer allocator.free(result.fonts);
    result.font_dirs = try font_dirs.toOwnedSlice(allocator);
    return result;
}

pub fn parsePackage(allocator: std.mem.Allocator, command: Command, iterator: *clap.args.SliceIterator, detail: *clap.Diagnostic, diagnostic: *?[]const u8) !Options {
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
