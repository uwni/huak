//! Read-only span of a path's command index. Offsets into the scalar bank
//! stay absolute, so slicing any span only advances its command pointer.
const std = @import("std");
const Point = @import("../geometry.zig").Point;
const Arc = @import("arc/Arc.zig");
const Segments = @import("Segments.zig");
const View = @This();

pub const Tag = enum(u3) {
    move,
    line,
    cubic,
    arc,
    close,

    pub inline fn scalarCount(self: Tag) usize {
        return switch (self) {
            .move, .line => 2,
            .cubic => 6,
            .arc => 12,
            .close => 0,
        };
    }
};

/// One decoded value, never the stride of the backing store.
pub const Segment = union(Tag) {
    move: Point,
    line: Point,
    cubic: struct { c1: Point, c2: Point, end: Point },
    arc: Arc,
    close: void,
};

pub const Command = packed struct(u32) {
    offset: u29,
    kind: Tag,

    pub inline fn end(self: Command) usize {
        return @as(usize, self.offset) + self.kind.scalarCount();
    }

    pub inline fn decode(self: Command, data: [*]const f64) Segment {
        return switch (self.kind) {
            inline else => |kind| @unionInit(Segment, @tagName(kind), self.read(data, kind)),
        };
    }

    inline fn read(self: Command, data: [*]const f64, comptime kind: Tag) @FieldType(Segment, @tagName(kind)) {
        const p = data + self.offset;
        return switch (kind) {
            .move, .line => point(p),
            .cubic => .{ .c1 = point(p), .c2 = point(p + 2), .end = point(p + 4) },
            .arc => .{ .center = point(p), .u = point(p + 2), .v = point(p + 4), .sweep = p[6], .circle_radius = p[7], .start = point(p + 8), .end = point(p + 10) },
            .close => {},
        };
    }

    inline fn point(at: [*]const f64) Point {
        return .{ .x = at[0], .y = at[1] };
    }

    pub inline fn write(self: Command, data: [*]f64, segment: Segment) void {
        const p = data + self.offset;
        switch (segment) {
            .move, .line => |q| p[0..2].* = .{ q.x, q.y },
            .cubic => |c| p[0..6].* = .{ c.c1.x, c.c1.y, c.c2.x, c.c2.y, c.end.x, c.end.y },
            .arc => |a| p[0..12].* = .{ a.center.x, a.center.y, a.u.x, a.u.y, a.v.x, a.v.y, a.sweep, a.circle_radius, a.start.x, a.start.y, a.end.x, a.end.y },
            .close => {},
        }
    }
};

commands: [*]const Command = &.{},
data: [*]const f64 = &.{},
len: usize = 0,

pub const empty: View = .{};

pub inline fn tag(self: View, index: usize) Tag {
    std.debug.assert(index < self.len);
    return self.commands[index].kind;
}

pub inline fn get(self: View, index: usize) Segment {
    std.debug.assert(index < self.len);
    return self.commands[index].decode(self.data);
}

pub inline fn payload(self: View, index: usize, comptime kind: Tag) @FieldType(Segment, @tagName(kind)) {
    std.debug.assert(self.tag(index) == kind);
    return self.commands[index].read(self.data, kind);
}

/// Every explicit point or curve stores its endpoint in the last pair.
/// The implicit edge of CLOSE refers to its contour's MOVE.
pub inline fn endPoint(self: View, index: usize) ?Point {
    std.debug.assert(index < self.len);
    const command = self.commands[index];
    if (command.kind == .close) return null;
    return Command.point(self.data + (command.end() - 2));
}

pub inline fn slice(self: View, begin: usize, end: usize) View {
    std.debug.assert(begin <= end and end <= self.len);
    return .{ .commands = self.commands + begin, .data = self.data, .len = end - begin };
}

pub inline fn scalarCount(self: View) usize {
    if (self.len == 0) return 0;
    return self.commands[self.len - 1].end() - self.commands[0].offset;
}

pub fn scalars(self: View) []const f64 {
    if (self.len == 0) return &.{};
    return self.data[self.commands[0].offset..self.commands[self.len - 1].end()];
}

pub fn byteSize(self: View) usize {
    return self.len * @sizeOf(Command) + self.scalarCount() * @sizeOf(f64);
}

pub fn count(self: View, kind: Tag) usize {
    var total: usize = 0;
    for (self.commands[0..self.len]) |command| total += @intFromBool(command.kind == kind);
    return total;
}

pub fn contains(self: View, kind: Tag) bool {
    for (self.commands[0..self.len]) |command| if (command.kind == kind) return true;
    return false;
}

pub fn sameStart(self: View, other: View) bool {
    return self.commands == other.commands and self.data == other.data;
}

pub fn overlaps(self: View, other: View) bool {
    if (self.len == 0 or other.len == 0) return false;
    return @intFromPtr(self.commands) < @intFromPtr(other.commands + other.len) and
        @intFromPtr(other.commands) < @intFromPtr(self.commands + self.len);
}

pub fn eql(self: View, other: View) bool {
    return self.compare(other, .numeric);
}

/// Geometry keys must also distinguish signs of zero in directions.
pub fn eqlBits(self: View, other: View) bool {
    return self.compare(other, .bits);
}

fn compare(self: View, other: View, comptime mode: enum { numeric, bits }) bool {
    if (self.len != other.len) return false;
    if (self.sameStart(other)) return true;
    for (0..self.len) |i| if (self.tag(i) != other.tag(i)) return false;
    if (mode == .bits) return std.mem.eql(u8, std.mem.sliceAsBytes(self.scalars()), std.mem.sliceAsBytes(other.scalars()));
    return std.mem.eql(f64, self.scalars(), other.scalars());
}

pub const Iterator = struct {
    source: View,
    index: usize = 0,

    pub inline fn next(self: *Iterator) ?Segment {
        if (self.index >= self.source.len) return null;
        const i = self.index;
        self.index += 1;
        return self.source.get(i);
    }
};

pub inline fn iterator(self: View) Iterator {
    return .{ .source = self };
}

/// Create a compact static view for constant geometry without runtime allocation.
pub fn literal(comptime input: []const Segment) View {
    if (input.len == 0) return .empty;
    const Static = struct {
        const n = blk: {
            var total: usize = 0;
            for (input) |s| total += @as(Tag, s).scalarCount();
            break :blk total;
        };
        const bank = blk: {
            var out: struct { commands: [input.len]Command, data: [n]f64 } = undefined;
            var offset: usize = 0;
            for (input, 0..) |s, i| {
                const command: Command = .{ .kind = s, .offset = @intCast(offset) };
                command.write(&out.data, s);
                out.commands[i] = command;
                offset = command.end();
            }
            break :blk out;
        };
    };
    return .{ .commands = &Static.bank.commands, .data = &Static.bank.data, .len = input.len };
}

/// The result owns an exact single allocation. Only a whole result of dupe
/// may be passed to free. Slices and ordinary borrowed views never own it.
pub fn dupe(self: View, a: std.mem.Allocator) !View {
    var result: Segments = .empty;
    try result.reserveFor(a, self);
    result.appendViewAssumeCapacity(self);
    return result.view();
}

pub fn free(self: View, a: std.mem.Allocator) void {
    if (self.len == 0) return;
    std.debug.assert(self.commands[0].offset == 0);
    const bytes: [*]align(@alignOf(f64)) const u8 = @ptrCast(self.data);
    a.free(bytes[0..self.byteSize()]);
}
