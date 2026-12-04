//! HTTP(S) and local `file://` downloads for `huak add` / `huak fetch`, built
//! directly on `std.http.Client.fetch` with a bounded response writer.
const std = @import("std");
const urls = @import("urls.zig");

const BoundedWriter = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,
    max: usize,
    exceeded: bool = false,
    writer: std.Io.Writer,

    fn init(allocator: std.mem.Allocator, max: usize, buffer: []u8) BoundedWriter {
        return .{ .allocator = allocator, .max = max, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedWriter = @fieldParentPtr("writer", w);
        try self.append(w.buffered());
        w.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |chunk| {
            try self.append(chunk);
            consumed += chunk.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.append(last);
            consumed += last.len;
        }
        return consumed;
    }

    fn append(self: *BoundedWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (bytes.len > self.max - self.list.items.len) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        self.list.appendSlice(self.allocator, bytes) catch return error.WriteFailed;
    }
};

pub fn fetchBytes(io: std.Io, allocator: std.mem.Allocator, environ_map: ?*const std.process.Environ.Map, raw_url: []const u8, max_bytes: usize, detail: *?[]const u8) ![]u8 {
    detail.* = null;
    const scheme = urls.classifyUrl(raw_url) catch |err| {
        detail.* = try allocator.print("{s}: '{s}'", .{
            if (err == error.InsecureUrl) "URL must use https://" else "invalid URL",
            raw_url,
        });
        return err;
    };
    if (scheme == .file) {
        const path = try urls.filePathFromUrl(allocator, raw_url);
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_bytes)) catch |err| {
            if (err != error.OutOfMemory) detail.* = try allocator.print("cannot read '{s}': {s}", .{ path, @errorName(err) });
            return if (err == error.StreamTooLong) error.ResponseTooLarge else err;
        };
    }
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var proxy_arena: std.heap.ArenaAllocator = .init(allocator);
    defer proxy_arena.deinit();
    if (environ_map) |env| client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

    var buf: [4096]u8 = undefined;
    var sink = BoundedWriter.init(allocator, max_bytes, &buf);
    errdefer sink.list.deinit(allocator);
    const res = client.fetch(.{ .location = .{ .url = raw_url }, .response_writer = &sink.writer }) catch |err| {
        if (sink.exceeded) {
            detail.* = try allocator.print("response from '{s}' exceeds size limit", .{raw_url});
            return error.ResponseTooLarge;
        }
        detail.* = try allocator.print("failed fetching '{s}': {s}", .{ raw_url, @errorName(err) });
        return err;
    };
    try sink.writer.flush();
    if (res.status != .ok) {
        detail.* = try allocator.print("HTTP {d} fetching '{s}'", .{ @backingInt(res.status), raw_url });
        return error.HttpError;
    }
    return sink.list.toOwnedSlice(allocator);
}
