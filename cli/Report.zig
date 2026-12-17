//! Source locations and VM/native failures presented by the command-line host.
const std = @import("std");
const language = @import("huak").language;
const bundles = @import("huak").tooling.diagnostics;
const notices = @import("huak").diagnostics;

/// A build owns its concise message; terminal diagnostics retain their full
/// source locations and runtime notes. Watch can expose the same failure in a
/// JSON event without capturing or redirecting process-wide stderr.
const Report = @This();

allocator: std.mem.Allocator,
io: std.Io,
color: std.zig.Color = .auto,
message: ?[]const u8 = null,
policy: notices.Policy = .{},
diagnostics: notices.Batch = .{},

/// Called once after the VM joins its tasks and before any output handoff.
/// Keep the first promoted error as the watch summary and publish every item.
pub fn finishExecution(self: *Report, path: []const u8, emitted: notices.Set) error{Reported}!void {
    self.diagnostics = self.policy.evaluate(emitted);
    for (self.diagnostics.items()) |entry| {
        bundles.printItem(self.io, self.color, path, entry);
        if (entry.severity == .@"error" and self.message == null)
            self.remember("{s}: error[{s}]: {s}", .{ path, @tagName(entry.code), entry.message });
    }
    if (self.diagnostics.failed) return error.Reported;
}

pub fn remember(self: *Report, comptime format: []const u8, args: anytype) void {
    self.message = self.allocator.print(format, args) catch "diagnostic allocation failed";
}

pub fn fail(self: *Report, comptime format: []const u8, args: anytype) error{Reported} {
    self.failure(format, args);
    return error.Reported;
}

pub fn failure(self: *Report, comptime format: []const u8, args: anytype) void {
    self.remember(format, args);
    bundles.printFailure(self.io, self.color, format, args);
}

pub fn print(self: *Report, path: []const u8, source: []const u8, detail: *const language.compiler.Diagnostic) void {
    const position = detail.position(source);
    self.remember("{s}:{d}:{d}: {s}", .{ detail.fileName() orelse path, position.line, position.column, detail.text() });
    bundles.report(self.io, self.color, self.allocator, path, source, detail);
}

pub fn machineFailure(self: *Report, machine: *const language.Machine, path: []const u8, source: []const u8, cause: anyerror) anyerror {
    if (machine.failure) |detail| {
        const position = detail.diagnostic.position(source);
        self.remember("{s}:{d}:{d}: {s}{s}{s}", .{ detail.diagnostic.fileName() orelse path, position.line, position.column, detail.diagnostic.text(), if (detail.native_message.len == 0) "" else "\n", detail.native_message });
        var bundle = bundles.fromRuntime(self.allocator, path, source, &detail, machine.program.modules) catch {
            self.print(path, source, &detail.diagnostic);
            if (detail.native_message.len != 0) std.debug.print("{s}\n", .{detail.native_message});
            return error.Reported;
        };
        defer bundle.deinit(self.allocator);
        bundle.renderToStderr(self.io, .{}, self.color) catch self.print(path, source, &detail.diagnostic);
        return error.Reported;
    }
    return cause;
}
