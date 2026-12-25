//! Command selection. Single builds, watching, execution and output scheduling
//! have separate owners and lifetimes.
const std = @import("std");
const huak = @import("huak");
const printFailure = huak.tooling.diagnostics.printFailure;
const flags = @import("options.zig");
const Session = @import("Session.zig");
const Report = @import("Report.zig");
const watch = @import("watch.zig");
const doc = @import("doc.zig");
const use_safe_allocator = switch (@import("builtin").mode) {
    .debug, .safe => true,
    .fast, .small => false,
};
var safe_allocator: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});

pub fn main(init: std.process.Init.Minimal) void {
    const gpa = if (use_safe_allocator) safe_allocator.allocator() else std.heap.c_allocator;
    defer if (use_safe_allocator) {
        _ = safe_allocator.deinit();
    };
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(gpa, .{ .argv0 = .init(init.args), .environ = init.environ });
    defer threaded.deinit();
    run(init.args, init.environ, threaded.io(), arena.allocator()) catch |err| {
        if (err != error.Reported) printFailure(threaded.io(), .auto, "huak: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(arguments: std.process.Args, environ: std.process.Environ, io: std.Io, allocator: std.mem.Allocator) !void {
    const args = try arguments.toSlice(allocator);
    var option_error: ?[]const u8 = null;
    const engine: flags.Engine = .{ .default_output = huak.language.bytecode.Output.default_name, .formats = @typeInfo(huak.render.Format).@"enum".field_names };
    const options = flags.parse(allocator, args[1..], engine, &option_error) catch |err| {
        if (option_error) |message| {
            printFailure(io, .auto, "huak: {s}\n", .{message});
            try printUsage(io, .stderr());
            return error.Reported;
        }
        return err;
    };
    if (options.command == .help) return printUsage(io, .stdout());
    const package_paths = try huak.tooling.packages.paths.resolve(allocator, environ);
    switch (options.command) {
        .add, .fetch => return runPackageCommand(io, allocator, environ, package_paths, options),
        else => {},
    }
    // Rendering releases shared picture/layout owners on worker threads.
    const shared_allocator = std.heap.smp_allocator;
    var session = Session.init(shared_allocator, io, options, package_paths);
    defer session.deinit();
    if (options.command == .watch) return watch.run(&session);
    var scratch: std.heap.ArenaAllocator = .init(shared_allocator);
    defer scratch.deinit();
    var report: Report = .{ .allocator = scratch.allocator(), .io = io };
    if (options.command == .doc) return doc.run(&session, &report);
    try session.build(&report, null);
}

fn runPackageCommand(
    io: std.Io,
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    package_paths: huak.tooling.packages.paths.PackagePaths,
    options: flags.Options,
) !void {
    const ops = huak.tooling.packages.operations;
    var detail: ?[]const u8 = null;
    var env_map = try environ.createMap(allocator);
    defer env_map.deinit();
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    switch (options.command) {
        .add => {
            const added = ops.add(io, allocator, &env_map, package_paths, .{
                .registry_url = options.registry_url.?,
                .package_spec = options.package_spec.?,
                .alias = options.alias,
                .global = options.global,
            }, &detail) catch |err| {
                if (detail) |msg| {
                    printFailure(io, .auto, "huak add: {s}", .{msg});
                    return error.Reported;
                }
                return err;
            };
            try out.interface.print("added {s} {s} ({s}) -> {s}\n", .{ added.import_path, added.version, added.hash, added.manifest_path });
        },
        .fetch => {
            const fetched = ops.fetch(io, allocator, &env_map, package_paths, .{ .global = options.global }, &detail) catch |err| {
                if (detail) |msg| {
                    printFailure(io, .auto, "huak fetch: {s}", .{msg});
                    return error.Reported;
                }
                return err;
            };
            try out.interface.print("fetched {d} package(s) ({d} already cached) for {s}\n", .{ fetched.downloaded, fetched.cached, fetched.manifest_path });
        },
        else => unreachable,
    }
    try out.interface.flush();
}

fn printUsage(io: std.Io, file: std.Io.File) !void {
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    try flags.writeUsage(&writer.interface);
    try writer.interface.flush();
}
