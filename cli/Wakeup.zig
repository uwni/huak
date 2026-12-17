//! File notifications only wake the dependency scanner. Registration can
//! fail (missing ancestors, remote filesystems, descriptor limits), and a
//! queue can overflow. Metadata remains the authority in every case.
const std = @import("std");
const macos = @import("builtin").os.tag == .macos;
const Wakeup = @This();

fd: std.posix.fd_t,
files: std.ArrayList(std.posix.fd_t) = .empty,
partial: bool = false,

pub fn init() ?Wakeup {
    const fd = if (macos) std.c.kqueue() else std.c.inotify_init1(std.os.linux.IN.CLOEXEC | std.os.linux.IN.NONBLOCK);
    if (fd < 0) return null;
    return .{ .fd = fd };
}

pub fn deinit(self: *Wakeup, a: std.mem.Allocator) void {
    _ = std.c.close(self.fd);
    for (self.files.items) |file| _ = std.c.close(file);
    self.files.deinit(a);
}

// Observe the inode for in-place writes, and its directory for atomic
// replacement and inputs that don't exist yet. Parent paths are shared.
pub fn add(self: *Wakeup, a: std.mem.Allocator, path: []const u8) void {
    const name = std.posix.toPosixPath(path) catch {
        self.partial = true;
        return;
    };
    if (macos) {
        const file = std.c.open(&name, .{ .EVTONLY = true, .CLOEXEC = true });
        if (file >= 0) {
            const Note = std.c.NOTE;
            const change: std.c.Kevent = .{
                .ident = @intCast(file),
                .filter = std.c.EVFILT.VNODE,
                .flags = std.c.EV.ADD | std.c.EV.CLEAR,
                .fflags = Note.WRITE | Note.ATTRIB | Note.DELETE | Note.RENAME | Note.REVOKE,
                .data = 0,
                .udata = 0,
            };
            if (std.c.kevent(self.fd, &.{change}, 1, &.{}, 0, null) == 0) {
                self.files.append(a, file) catch {
                    _ = std.c.close(file);
                    self.partial = true;
                };
                return;
            }
            _ = std.c.close(file);
        }
    } else {
        const In = std.os.linux.IN;
        const mask = In.MODIFY | In.ATTRIB | In.MOVE | In.CREATE | In.DELETE | In.MOVE_SELF | In.DELETE_SELF;
        if (std.c.inotify_add_watch(self.fd, &name, mask) >= 0) return;
    }
    self.partial = true;
}

/// Drain a batch and let the caller rescan on both events and timeout.
/// The timeout also bounds shutdown latency if a signal goes to a worker.
pub fn wait(self: *Wakeup) bool {
    const ms: i32 = if (self.partial) 100 else 500;
    if (macos) {
        var events: [32]std.c.Kevent = undefined;
        const timeout: std.c.timespec = .{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
        return std.c.kevent(self.fd, &.{}, 0, &events, events.len, &timeout) >= 0;
    }
    var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, ms) catch return false) == 0) return true;
    var buffer: [4096]u8 = undefined;
    return std.c.read(self.fd, &buffer, buffer.len) > 0;
}
