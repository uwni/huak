//! Borrowed input for an operation that preserves source parameters. Start
//! with .{ .path = path }, then pass trace.source() to the next operation.
//! Path and its command storage never own or point at this information.
const std = @import("std");
const Path = @import("Path.zig");
const Source = @This();
const Allocator = std.mem.Allocator;

path: Path,
spans: ?[]const Span = null,

/// An oriented affine parameter interval per command. Its default is the
/// first path's drawable-segment time. Explicit parameter values may run
/// backwards or stand still. Dashes can jump across a seam without a move.
/// A move or a redundant close has a point interval. In a flattened chord
/// the endpoints correspond exactly, interior interpolation is approximate.
pub const Span = struct {
    contour: usize,
    begin: f64,
    end: f64,

    pub fn at(self: Span, u: f64) f64 {
        if (u == 0) return self.begin;
        if (u == 1) return self.end;
        const width = self.end - self.begin;
        return if (std.math.isFinite(width)) self.begin + width * u else self.begin * (1 - u) + self.end * u;
    }

    pub fn portion(self: Span, a: f64, b: f64) Span {
        return .{ .contour = self.contour, .begin = self.at(a), .end = self.at(b) };
    }

    /// A positive cut may not silently turn into a point at the precision
    /// of the original parameter. Existing point spans (dots) stay points.
    pub fn cut(self: Span, a: f64, b: f64) error{PrecisionRange}!Span {
        const part = self.portion(a, b);
        if (std.math.order(self.begin, self.end) != std.math.order(part.begin, part.end)) return error.PrecisionRange;
        return part;
    }

    pub fn split(self: Span) ?[2]Span {
        if (self.begin == self.end) return .{ self, self };
        return self.splitAt(self.begin * 0.5 + self.end * 0.5);
    }

    pub fn splitAt(self: Span, mid: f64) ?[2]Span {
        if (!(mid > @min(self.begin, self.end) and mid < @max(self.begin, self.end))) return null;
        return .{ .{ .contour = self.contour, .begin = self.begin, .end = mid }, .{ .contour = self.contour, .begin = mid, .end = self.end } };
    }
};

/// Owns the resulting path and its intervals independently of the input.
pub const Trace = struct {
    path: Path,
    spans: []const Span,

    pub fn source(self: *const Trace) Source {
        return .{ .path = self.path, .spans = self.spans };
    }

    pub fn deinit(self: *Trace) void {
        self.path.allocator.free(self.spans);
        self.path.deinit();
        self.* = undefined;
    }
};

/// Geometry only, endpoint times for measurement, or full source intervals.
/// In plain operations the input cursor and each interval take zero bytes.
pub const Mode = enum {
    none,
    times,
    spans,

    pub fn Interval(comptime mode: Mode) type {
        return if (mode == .none) void else Span;
    }

    pub inline fn point(comptime mode: Mode, span: mode.Interval(), u: f64) mode.Interval() {
        if (mode != .none) return span.portion(u, u);
    }

    pub inline fn split(comptime mode: Mode, span: mode.Interval()) ?[2]mode.Interval() {
        if (mode == .none) return .{ {}, {} };
        return span.split();
    }

    pub inline fn cut(comptime mode: Mode, span: mode.Interval(), a: f64, b: f64) error{PrecisionRange}!mode.Interval() {
        if (mode != .none) return span.cut(a, b);
    }
};

pub fn cursor(self: Source) error{InvalidPath}!Cursor(.spans) {
    if (self.spans) |spans| if (spans.len != self.path.segments.len) return error.InvalidPath;
    return .{ .input = .{ .parent = self.spans } };
}

/// Identity operations can keep the compact command bank and any existing
/// intervals intact. Only an untraced input needs its initial clock read.
pub fn cloneTrace(self: Source, allocator: Allocator) !Trace {
    _ = try self.cursor();
    var path = try self.path.clone(allocator);
    errdefer path.deinit();
    if (self.spans) |spans| return .{ .path = path, .spans = try allocator.dupe(Span, spans) };
    return .{ .path = path, .spans = try parameters(allocator, &path, {}) };
}

/// Read one endpoint parameter per command. A move starts a new interval
/// chain. Omit the endpoint reader to use the drawable-segment clock.
pub fn parameters(allocator: Allocator, path: *const Path, endpoints: anytype) ![]Span {
    const explicit = @TypeOf(endpoints) != void;
    if (explicit and endpoints.len() != path.segments.len) return error.InvalidParameterCount;
    const spans = try allocator.alloc(Span, path.segments.len);
    errdefer allocator.free(spans);
    var reader: Cursor(.spans) = .{};
    var current: ?Path.Point = null;
    var start: Path.Point = .zero;
    for (spans, 0..) |*span, i| {
        const tag = path.segments.tag(i);
        if (tag != .move and current == null) return error.InvalidPath;
        const step = reader.next(tag, current, start);
        span.* = step.interval;
        if (explicit) {
            const t = try endpoints.at(i);
            if (!std.math.isFinite(t)) return error.NonFinite;
            span.begin = if (tag == .move) t else spans[i - 1].end;
            span.end = t;
            if (!step.advances and span.begin != t) return error.InvalidParameter;
        }
        current = path.segments.endPoint(i);
        if (tag == .move) start = current.?;
    }
    return spans;
}

/// Reads one interval per input command. The immediate path's segment clock
/// still drives geometry (notably dash placement) when spans come from a
/// different path, or when no source intervals are requested.
pub fn Cursor(comptime mode: Mode) type {
    return struct {
        const Self = @This();
        const Step = struct { advances: bool, interval: mode.Interval() };
        const Input = struct {
            parent: ?[]const Span = null,
            index: usize = 0,
            contour: usize = 0,
        };

        time: if (mode == .none) void else f64 = if (mode == .none) {} else 0,
        input: if (mode == .spans) Input else void = if (mode == .spans) .{} else {},

        pub inline fn next(self: *Self, tag: Path.Tag, current: ?Path.Point, start: Path.Point) Step {
            // Explicit stationary edges consume time, empty closes do not.
            const advances = switch (tag) {
                .move => false,
                .close => current != null and !current.?.eql(start),
                .line, .cubic, .arc => true,
            };
            if (mode == .none) return .{ .advances = advances, .interval = {} };
            if (mode == .spans) {
                const index = self.input.index;
                self.input.index += 1;
                if (self.input.parent) |spans| return .{ .advances = advances, .interval = spans[index] };
                if (tag == .move and index != 0) self.input.contour += 1;
            }
            const begin = self.time;
            if (advances) self.time += 1;
            return .{ .advances = advances, .interval = .{
                .contour = if (mode == .spans) self.input.contour else 0,
                .begin = begin,
                .end = self.time,
            } };
        }
    };
}

/// A builder owns the path and its optional output storage. A times sink is
/// borrowed: only the suffix written by this builder belongs to the operation.
pub fn Builder(comptime mode: Mode) type {
    return struct {
        const Self = @This();
        const Interval = mode.Interval();
        const Record = if (mode == .times) f64 else Interval;
        const Times = if (mode == .times) *std.ArrayList(f64) else void;
        pub const Result = if (mode == .spans) Trace else Path;

        path: Path,
        records: switch (mode) {
            .none => void,
            .times => Times,
            .spans => std.ArrayList(Span),
        },

        pub fn init(allocator: Allocator, times: Times) Self {
            return .{ .path = Path.init(allocator), .records = switch (mode) {
                .none => {},
                .times => times,
                .spans => .empty,
            } };
        }

        /// Discard an unfinished result, including any borrowed sink suffix.
        pub fn deinit(self: *Self) void {
            switch (mode) {
                .none => {},
                .times => self.records.items.len -= self.path.segments.len,
                .spans => self.records.deinit(self.path.allocator),
            }
            self.path.deinit();
            self.* = undefined;
        }

        /// Transfer ownership only on success. No deinit is needed afterwards.
        pub fn finish(self: *Self) Allocator.Error!Result {
            if (mode != .spans) return self.path;
            std.debug.assert(self.records.items.len == self.path.segments.len);
            return .{ .path = self.path, .spans = try self.records.toOwnedSlice(self.path.allocator) };
        }

        inline fn record(span: Interval) Record {
            return if (mode == .times) span.end else span;
        }

        fn items(self: *const Self) []const Record {
            const all = self.records.items;
            return all[all.len - self.path.segments.len ..];
        }

        /// Reserve first so no allocation can fail between accepting the
        /// geometry and committing its corresponding parameter. Specialize
        /// on the Path method so a known command needs no decoded union.
        inline fn write(self: *Self, comptime op: anytype, args: anytype, value: Record) !void {
            if (mode != .none) try self.records.ensureUnusedCapacity(self.path.allocator, 1);
            try @call(.auto, op, .{&self.path} ++ args);
            if (mode != .none) self.records.appendAssumeCapacity(value);
        }

        pub inline fn moveTo(self: *Self, p: Path.Point, span: Interval) !void {
            try self.write(Path.moveTo, .{p}, record(mode.point(span, 0)));
        }
        pub inline fn lineTo(self: *Self, p: Path.Point, span: Interval) !void {
            try self.write(Path.lineTo, .{p}, record(span));
        }
        pub inline fn cubicTo(self: *Self, c: Path.Cubic, span: Interval) !void {
            try self.write(Path.cubicTo, .{ c.p1, c.p2, c.p3 }, record(span));
        }
        pub inline fn arcTo(self: *Self, arc: Path.Arc, span: Interval) !void {
            try self.write(Path.arcTo, .{arc}, record(span));
        }
        pub inline fn close(self: *Self, span: Interval) !void {
            try self.write(Path.close, .{}, record(span));
        }

        /// The closing edge was already emitted as an explicit command.
        pub fn closeAtEnd(self: *Self) !void {
            if (mode != .none and !self.path.open) return error.InvalidPath;
            const last = if (mode == .none) {} else self.records.getLast();
            try self.write(Path.close, .{}, if (mode == .spans) mode.point(last, 1) else last);
        }

        pub fn reset(self: *Self) void {
            switch (mode) {
                .none => {},
                .times => self.records.items.len -= self.path.segments.len,
                .spans => self.records.clearRetainingCapacity(),
            }
            self.path.segments.clearRetainingCapacity();
            self.path.current = null;
            self.path.start = null;
            self.path.open = false;
        }

        pub fn append(self: *Self, other: *const Self) !void {
            const count = other.path.segments.len;
            if (mode != .none) try self.records.ensureUnusedCapacity(self.path.allocator, count);
            try self.path.append(other.path);
            if (mode != .none) self.records.appendSliceAssumeCapacity(other.items());
        }

        /// Replay a range in command order, possibly continuing an open
        /// contour. Both ends of each interval survive a jump at a seam.
        pub fn appendRange(self: *Self, other: *const Self, begin: usize, end: usize) !void {
            std.debug.assert(self != other and begin <= end and end <= other.path.segments.len);
            const values = if (mode == .none) {} else other.items();
            for (begin..end) |i| {
                try self.write(Path.appendSegment, .{other.path.segments.get(i)}, if (mode == .none) {} else values[i]);
            }
        }
    };
}
