//! Watch the source graph used by a build. Standard file metadata and a short
//! quiet interval handle in-place edits, atomic saves and missing-file recovery.
const std = @import("std");
const builtin = @import("builtin");
const Session = @import("Session.zig");
const Report = @import("Report.zig");
const Output = @import("options.zig").Output;
const WatchEvent = @import("options.zig").WatchEvent;
const Wakeup = @import("Wakeup.zig");

var stopping: std.atomic.Value(bool) = .init(false);

const StopHandler = if (builtin.os.tag == .windows) struct {
    const HandlerRoutine = *const fn (std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn SetConsoleCtrlHandler(HandlerRoutine: ?HandlerRoutine, Add: std.os.windows.BOOL) callconv(.winapi) std.os.windows.BOOL;

    fn ctrlHandler(_: std.os.windows.DWORD) callconv(.winapi) std.os.windows.BOOL {
        stopping.store(true, .monotonic);
        return .TRUE;
    }

    fn install() StopHandler {
        stopping.store(false, .monotonic);
        _ = SetConsoleCtrlHandler(ctrlHandler, .TRUE);
        return .{};
    }

    fn deinit(_: StopHandler) void {
        _ = SetConsoleCtrlHandler(ctrlHandler, .FALSE);
    }
} else struct {
    previous_int: std.posix.Sigaction,
    previous_term: std.posix.Sigaction,

    fn stop(_: std.posix.SIG) callconv(.c) void {
        stopping.store(true, .monotonic);
    }

    fn install() StopHandler {
        var previous_int: std.posix.Sigaction = undefined;
        var previous_term: std.posix.Sigaction = undefined;
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = stop }, .mask = std.posix.sigemptyset(), .flags = 0 };
        stopping.store(false, .monotonic);
        std.posix.sigaction(.INT, &action, &previous_int);
        std.posix.sigaction(.TERM, &action, &previous_term);
        return .{ .previous_int = previous_int, .previous_term = previous_term };
    }

    fn deinit(self: StopHandler) void {
        std.posix.sigaction(.INT, &self.previous_int, null);
        std.posix.sigaction(.TERM, &self.previous_term, null);
    }
};

pub fn run(session: *Session) !void {
    const io = session.io;
    const allocator = session.allocator;
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(cwd);
    const handler = StopHandler.install();
    defer handler.deinit();
    var watched: Dependencies = .init(allocator, io, cwd);
    defer watched.deinit();

    while (!stopping.load(.monotonic)) {
        var observed: Dependencies = .init(allocator, io, cwd);
        var transferred = false;
        defer if (!transferred) observed.deinit();
        try observed.addInput(session.options.script.?);
        for (session.options.fonts) |font| try observed.addInput(font);
        const succeeded = try rebuild(session, cwd, &observed);
        if (!succeeded) {
            // A syntax error may stop discovery before an old dependency is
            // visited. Keep those paths until the next successful build.
            try observed.retain(&watched);
        }
        watched.deinit();
        watched = observed;
        transferred = true;
        try watched.waitForChange();
    }
}

fn rebuild(session: *Session, cwd: []const u8, observed: *Dependencies) !bool {
    const io = session.io;
    var temporary: std.heap.ArenaAllocator = .init(session.allocator);
    defer temporary.deinit();
    var report: Report = .{ .allocator = temporary.allocator(), .io = io, .color = if (session.options.json) .off else .auto };
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    if (session.options.json) {
        try event(io, .{ .event = @tagName(WatchEvent.build_start) });
    } else std.debug.print("watch: building {s}\n", .{session.options.script.?});
    session.build(&report, .{ .ptr = observed, .vtable = &.{ .observe = Dependencies.observe } }) catch |err| {
        if (session.options.json) {
            try event(io, .{ .event = @tagName(WatchEvent.@"error"), .message = report.message orelse @errorName(err), .diagnostics = report.diagnostics.items() });
        } else {
            if (err != error.Reported) report.failure("huak: {s}", .{@errorName(err)});
            std.debug.print("watch: build failed; waiting for changes\n", .{});
        }
        return false;
    };
    const duration_ms = started.untilNow(io).raw.toMilliseconds();
    if (session.options.json) {
        const absolute = try report.allocator.alloc(Output, session.options.outputs.len);
        for (absolute, session.options.outputs) |*to, from| to.* = .{
            .name = from.name,
            .path = try std.Io.Dir.path.resolveAlloc(report.allocator, &.{ cwd, from.path }),
        };
        try event(io, .{ .event = @tagName(WatchEvent.success), .outputs = absolute, .duration_ms = duration_ms, .diagnostics = report.diagnostics.items() });
    } else std.debug.print("watch: built in {d} ms; waiting for changes\n", .{duration_ms});
    return true;
}

fn event(io: std.Io, value: anytype) !void {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    try std.json.Stringify.value(value, .{}, &writer.interface);
    try writer.interface.writeByte('\n');
    try writer.interface.flush();
}

const Stamp = union(enum) {
    file: struct { inode: std.Io.File.INode, size: u64, mtime: i96, ctime: i96 },
    failure: anyerror,

    fn read(io: std.Io, path: []const u8) Stamp {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return .{ .failure = err };
        return .{ .file = .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds, .ctime = stat.ctime.nanoseconds } };
    }
};

const Dependencies = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    cwd: []const u8,
    files: std.StringHashMapUnmanaged(Stamp) = .{},

    fn init(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8) Dependencies {
        return .{ .arena = .init(allocator), .io = io, .cwd = cwd };
    }

    fn deinit(self: *Dependencies) void {
        self.arena.deinit();
    }

    fn observe(context: *anyopaque, path: []const u8) !void {
        const self: *Dependencies = @ptrCast(@alignCast(context));
        if (std.Io.Dir.path.isAbsolute(path) and self.files.contains(path)) return;
        const absolute = try std.Io.Dir.path.resolveAlloc(self.arena.allocator(), &.{ self.cwd, path });
        if (!self.files.contains(absolute)) try self.files.put(self.arena.allocator(), absolute, Stamp.read(self.io, absolute));
    }

    fn addInput(self: *Dependencies, path: []const u8) !void {
        try observe(self, path);
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(self.io, path, self.arena.allocator()) catch return;
        try observe(self, canonical);
    }

    fn retain(self: *Dependencies, old: *const Dependencies) !void {
        var entries = old.files.iterator();
        while (entries.next()) |entry| {
            if (self.files.contains(entry.key_ptr.*)) continue;
            const path = try self.arena.allocator().dupe(u8, entry.key_ptr.*);
            try self.files.put(self.arena.allocator(), path, entry.value_ptr.*);
        }
    }

    fn changed(self: *Dependencies) bool {
        var any_changed = false;
        var entries = self.files.iterator();
        while (entries.next()) |entry| {
            const next = Stamp.read(self.io, entry.key_ptr.*);
            if (!std.meta.eql(entry.value_ptr.*, next)) {
                entry.value_ptr.* = next;
                any_changed = true;
            }
        }
        return any_changed;
    }

    fn waitForChange(self: *Dependencies) !void {
        const a = self.arena.child_allocator;
        var wakeup = Wakeup.init();
        defer if (wakeup) |*queue| queue.deinit(a);
        if (wakeup) |*queue| {
            var parents: std.StringHashMapUnmanaged(void) = .empty;
            defer parents.deinit(a);
            var entries = self.files.iterator();
            while (entries.next()) |entry| {
                const path = entry.key_ptr.*;
                if (entry.value_ptr.* == .file) queue.add(a, path);
                const parent = std.Io.Dir.path.dirname(path) orelse continue;
                const seen = parents.getOrPut(a, parent) catch {
                    queue.partial = true;
                    break;
                };
                if (!seen.found_existing) queue.add(a, parent);
            }
        }
        // Check after registration, before sleeping. This also catches
        // edits that arrived while the previous build was running.
        while (!stopping.load(.monotonic) and !self.changed()) {
            if (wakeup) |*queue| {
                if (queue.wait()) continue;
                queue.deinit(a);
                wakeup = null;
            }
            try std.Io.sleep(self.io, .fromMilliseconds(100), .awake);
        }
        // Coalesce bursts of writes without waiting another polling period
        // or starving the next build under sustained edits.
        const first = std.Io.Clock.Timestamp.now(self.io, .awake);
        while (!stopping.load(.monotonic) and first.untilNow(self.io).raw.toMilliseconds() < 100) {
            try std.Io.sleep(self.io, .fromMilliseconds(12), .awake);
            if (!self.changed()) return;
        }
    }
};
