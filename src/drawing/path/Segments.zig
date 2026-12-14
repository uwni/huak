//! A path owns one allocation: contiguous f64 payloads followed by compact
//! commands. The columns grow together, with no pointer fixups inside either
//! column. A failed reserve leaves existing borrows and both capacities valid.
const std = @import("std");
const Allocator = std.mem.Allocator;
const View = @import("SegmentView.zig");
const Command = View.Command;
const Tag = View.Tag;
const Segment = View.Segment;
const Segments = @This();
const assert = std.debug.assert;
const max_scalars = std.math.maxInt(u29);

commands: [*]const Command = &.{},
data: [*]const f64 = &.{},
len: usize = 0,
command_capacity: u32 = 0,
scalar_capacity: u32 = 0,

pub const empty: Segments = .{};

/// Scalar offsets are 29-bit. A distinct out-of-range capacity identifies
/// read-only storage even when a borrowed slice contains no commands.
const borrowed_capacity = std.math.maxInt(u32);
pub fn borrowed(source: View) Segments {
    return .{ .commands = source.commands, .data = source.data, .len = source.len, .scalar_capacity = borrowed_capacity };
}

pub inline fn isBorrowed(self: Segments) bool {
    return self.scalar_capacity == borrowed_capacity;
}

pub inline fn view(self: Segments) View {
    return .{ .commands = self.commands, .data = self.data, .len = self.len };
}

pub inline fn get(self: Segments, i: usize) Segment {
    return self.view().get(i);
}
pub inline fn endPoint(self: Segments, i: usize) ?@import("../geometry.zig").Point {
    return self.view().endPoint(i);
}
pub inline fn tag(self: Segments, i: usize) Tag {
    return self.view().tag(i);
}
pub inline fn slice(self: Segments, start: usize, end: usize) View {
    return self.view().slice(start, end);
}
pub inline fn iterator(self: Segments) View.Iterator {
    return self.view().iterator();
}
pub fn sameStart(self: Segments, other: View) bool {
    return self.view().sameStart(other);
}
pub fn overlaps(self: Segments, other: View) bool {
    return self.view().overlaps(other);
}
pub fn eql(self: Segments, other: View) bool {
    return self.view().eql(other);
}
pub fn contains(self: Segments, kind: Tag) bool {
    return self.view().contains(kind);
}
pub fn count(self: Segments, kind: Tag) usize {
    return self.view().count(kind);
}
pub inline fn scalarCount(self: Segments) usize {
    return self.view().scalarCount();
}
pub fn byteSize(self: Segments) usize {
    return self.view().byteSize();
}
pub fn capacity(self: Segments) usize {
    return self.command_capacity;
}
pub fn allocatedBytes(self: Segments) usize {
    if (self.isBorrowed()) return 0;
    return bytesFor(self.command_capacity, self.scalar_capacity);
}
pub fn bytesFor(commands: usize, scalars: usize) usize {
    return commands *| @sizeOf(Command) +| scalars *| @sizeOf(f64);
}

fn allocation(self: Segments) []align(@alignOf(f64)) u8 {
    const bytes: [*]align(@alignOf(f64)) u8 = @ptrCast(@constCast(self.data));
    return bytes[0..self.allocatedBytes()];
}

pub fn deinit(self: *Segments, a: Allocator) void {
    if (self.allocatedBytes() != 0) a.free(self.allocation());
    self.* = undefined;
}

pub fn clone(self: Segments, a: Allocator) !Segments {
    var result: Segments = .empty;
    try result.reserveFor(a, self.view());
    result.appendViewAssumeCapacity(self.view());
    return result;
}

const Size = struct {
    commands: usize,
    scalars: usize,

    fn bytes(self: Size) usize {
        return bytesFor(self.commands, self.scalars);
    }
};

fn needed(self: Segments, commands: usize, scalars: usize) Size {
    return .{
        .commands = @max(self.capacity(), self.len +| commands),
        .scalars = @max(self.scalar_capacity, self.scalarCount() +| scalars),
    };
}

fn grow(self: Segments, size: Size) Size {
    if (size.commands <= self.command_capacity and size.scalars <= self.scalar_capacity) return size;
    // Grow from occupied lengths, not independently from column capacities.
    // A nearly full second column need not trigger another reallocation.
    const n = self.scalarCount();
    const next: Size = .{
        .commands = @max(size.commands, @min(std.math.maxInt(u32), self.len +| self.len / 2 +| 2)),
        .scalars = @max(size.scalars, @min(max_scalars, n + n / 2 + 2 * Tag.line.scalarCount())),
    };
    return if (next.bytes() == std.math.maxInt(usize)) size else next;
}

fn resize(self: *Segments, a: Allocator, size: Size) Allocator.Error!void {
    assert(!self.isBorrowed() and self.len <= self.command_capacity);
    if (size.commands == self.command_capacity and size.scalars == self.scalar_capacity) return;
    if (size.commands > std.math.maxInt(u32) or size.scalars > max_scalars or size.bytes() == std.math.maxInt(usize)) return error.OutOfMemory;
    const bytes = try a.realloc(self.allocation(), size.bytes());
    const data: [*]f64 = @ptrCast(bytes.ptr);
    const commands: [*]Command = @ptrCast(data + size.scalars);
    if (self.len != 0 and size.scalars != self.scalar_capacity) {
        const old: [*]Command = @ptrCast(data + self.scalar_capacity);
        @memmove(commands[0..self.len], old[0..self.len]);
    }
    self.* = .{ .commands = commands, .data = data, .len = self.len, .command_capacity = @intCast(size.commands), .scalar_capacity = @intCast(size.scalars) };
}

/// Reserve additional commands and scalar payload, without geometric growth.
pub fn reserve(self: *Segments, a: Allocator, commands: usize, scalars: usize) Allocator.Error!void {
    try self.resize(a, self.needed(commands, scalars));
}
pub fn reserveFor(self: *Segments, a: Allocator, source: View) Allocator.Error!void {
    try self.reserve(a, source.len, source.scalarCount());
}

pub const Counts = struct {
    move: usize = 0,
    line: usize = 0,
    cubic: usize = 0,
    arc: usize = 0,
    close: usize = 0,
};

/// Pre-size both columns from known command frequencies.
pub fn reserveKinds(self: *Segments, a: Allocator, kinds: Counts) Allocator.Error!void {
    var n: usize = 0;
    var scalars: usize = 0;
    inline for (std.enums.values(Tag)) |kind| {
        const k = @field(kinds, @tagName(kind));
        n +|= k;
        scalars +|= k *| kind.scalarCount();
    }
    try self.reserve(a, n, scalars);
}
pub fn ensureUnusedCapacity(self: *Segments, a: Allocator, commands: usize, scalars: usize) Allocator.Error!void {
    try self.resize(a, self.grow(self.needed(commands, scalars)));
}
pub fn minimumGrowth(self: Segments, source: View) usize {
    return self.needed(source.len, source.scalarCount()).bytes() - self.allocatedBytes();
}
pub fn reserveBounded(self: *Segments, a: Allocator, source: View, spare_bytes: usize) Allocator.Error!void {
    const minimum = self.needed(source.len, source.scalarCount());
    const limit = self.allocatedBytes() +| spare_bytes;
    if (minimum.bytes() > limit) return error.OutOfMemory;
    const desired = self.grow(minimum);
    try self.resize(a, if (desired.bytes() <= limit) desired else minimum);
}

pub inline fn append(self: *Segments, a: Allocator, segment: Segment) Allocator.Error!void {
    const offset = self.scalarCount();
    const n = @as(Tag, segment).scalarCount();
    if (self.len >= self.command_capacity or offset + n > self.scalar_capacity)
        try self.resize(a, self.grow(self.needed(1, n)));
    self.put(offset, segment);
}

inline fn put(self: *Segments, offset: usize, segment: Segment) void {
    const command: Command = .{ .kind = segment, .offset = @intCast(offset) };
    assert(self.len < self.command_capacity and command.end() <= self.scalar_capacity);
    command.write(@constCast(self.data), segment);
    @constCast(self.commands)[self.len] = command;
    self.len += 1;
}

pub fn appendAssumeCapacity(self: *Segments, segment: Segment) void {
    self.put(self.scalarCount(), segment);
}

pub fn appendSlice(self: *Segments, a: Allocator, source: []const Segment) Allocator.Error!void {
    var n: usize = 0;
    for (source) |s| n +|= @as(Tag, s).scalarCount();
    try self.resize(a, self.grow(self.needed(source.len, n)));
    for (source) |s| self.appendAssumeCapacity(s);
}

pub fn appendView(self: *Segments, a: Allocator, source: View) Allocator.Error!void {
    if (source.len == 0) return;
    // A borrowed range of this very bank can move when reserve succeeds.
    const index = if (self.overlaps(source)) (@intFromPtr(source.commands) - @intFromPtr(self.commands)) / @sizeOf(Command) else null;
    try self.resize(a, self.grow(self.needed(source.len, source.scalarCount())));
    self.appendViewAssumeCapacity(if (index) |i| self.slice(i, i + source.len) else source);
}

pub fn appendViewAssumeCapacity(self: *Segments, source: View) void {
    if (source.len == 0) return;
    const start = self.scalarCount();
    const payload = source.scalars();
    assert(self.len + source.len <= self.command_capacity and start + payload.len <= self.scalar_capacity);
    @memcpy(@constCast(self.data)[start..][0..payload.len], payload);
    const out = @constCast(self.commands)[self.len..][0..source.len];
    const first: usize = source.commands[0].offset;
    if (start == first) {
        @memcpy(out, source.commands[0..source.len]);
    } else {
        for (out, source.commands[0..source.len]) |*dest, cmd| dest.* = .{ .kind = cmd.kind, .offset = @intCast(start + (cmd.offset - first)) };
    }
    self.len += source.len;
}

/// Edit a payload in place without changing its command kind or size.
pub fn set(self: *Segments, i: usize, segment: Segment) void {
    assert(i < self.len and self.len <= self.command_capacity);
    const cmd = self.commands[i];
    assert(cmd.kind == @as(Tag, segment));
    cmd.write(@constCast(self.data), segment);
}

/// Change a command's kind, relocating its suffix only when widths differ.
/// Reserve first, so a failed growth cannot disturb a previously borrowed view.
pub fn replace(self: *Segments, a: Allocator, i: usize, segment: Segment) Allocator.Error!void {
    assert(i < self.len and !self.isBorrowed());
    const old = self.commands[i];
    const new: Command = .{ .offset = old.offset, .kind = segment };
    const before = old.end();
    const after = new.end();
    if (before != after) {
        const rest = self.scalarCount() - before;
        if (after > before) try self.ensureUnusedCapacity(a, 0, after - before);
        @memmove(@constCast(self.data)[after..][0..rest], self.data[before..][0..rest]);
        for (@constCast(self.commands)[i + 1 .. self.len]) |*cmd|
            cmd.offset = @intCast(after + (cmd.offset - before));
    }
    @constCast(self.commands)[i] = new;
    new.write(@constCast(self.data), segment);
}
pub fn truncate(self: *Segments, length: usize) void {
    assert(!self.isBorrowed() and length <= self.len);
    self.len = length;
}
pub fn clearRetainingCapacity(self: *Segments) void {
    self.truncate(0);
}
pub fn pop(self: *Segments) ?Segment {
    assert(!self.isBorrowed());
    if (self.len == 0) return null;
    const last = self.get(self.len - 1);
    self.len -= 1;
    return last;
}
