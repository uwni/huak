//! Geometry and paint ownership shared by retained scenes and draw lists.
const std = @import("std");
const g = @import("geometry.zig");
const Path = @import("path/Path.zig");
const style = @import("style.zig");
const Instances = @import("storage/Instances.zig");
pub const Reservation = Instances.Reservation;
pub const Color = style.Color;
pub const Cap = style.Cap;
pub const Join = style.Join;
pub const FillRule = style.FillRule;
pub const Pen = style.Pen;
pub const Paint = style.Paint;
pub const Style = style.Style;
pub const MeshStore = style.Gradient.Store;
/// Metrics are supplied by a typesetter; baseline is measured from frame top
/// and may lie outside the frame's height.
pub const Metrics = struct { width: f64, height: f64, baseline: f64 };
/// Source zero is this picture's owned geometry. Other sources borrow the
/// corresponding segment bank for the lifetime of the immutable picture view.
pub const PathRef = struct { first: usize, count: usize, source: u32 = 0, annotation: u32 = 0 };
pub const Bank = struct { segments: Path.View = .empty, blocks: []const Annotation = &.{} };
/// The same source selects segments and immutable annotations. A zero index
/// is a plain path. A trace can share the geometry and solved knots of a
/// different path without inheriting or overwriting its source clock.
pub const Geometry = struct {
    primary: Bank = .{},
    sources: []const Bank = &.{},
    fn bank(self: Geometry, index: u32) Error!Bank {
        if (index == 0) return self.primary;
        if (index > self.sources.len) return error.InvalidPath;
        return self.sources[index - 1];
    }
    pub fn source(self: Geometry, index: u32) Error!Path.View {
        return (try self.bank(index)).segments;
    }
    pub fn range(self: Geometry, ref: PathRef) Error!Path.View {
        const segments = try self.source(ref.source);
        if (ref.first > segments.len or ref.count > segments.len - ref.first) return error.InvalidPath;
        return segments.slice(ref.first, ref.first + ref.count);
    }
    const Metadata = struct {
        knots: ?*const Path.KnotTable = null,
        spans: ?[]const Path.Source.Span = null,
    };
    fn metadata(self: Geometry, ref: PathRef) Error!Metadata {
        if (ref.annotation == 0) return .{};
        const blocks = (try self.bank(ref.source)).blocks;
        if (ref.annotation > blocks.len) return error.InvalidPath;
        return switch (blocks[ref.annotation - 1]) {
            .table => |*knots| .{ .knots = knots },
            .trace => |trace| if (trace.spans.len != ref.count) error.InvalidPath else .{
                .knots = if (trace.knots == 0) null else &blocks[trace.knots - 1].table,
                .spans = trace.spans,
            },
        };
    }
    pub fn table(self: Geometry, ref: PathRef) Error!?*const Path.KnotTable {
        return (try self.metadata(ref)).knots;
    }
    /// A read-only view. The bank owns both geometry and annotations.
    pub fn sourceView(self: Geometry, a: std.mem.Allocator, ref: PathRef) Error!Path.Source {
        var path_ = Path.borrowed(a, try self.range(ref));
        const extra = try self.metadata(ref);
        path_.knots = @constCast(extra.knots);
        return .{ .path = path_, .spans = extra.spans };
    }
    pub fn view(self: Geometry, a: std.mem.Allocator, ref: PathRef) Error!Path {
        return (try self.sourceView(a, ref)).path;
    }
};
pub const PathCommand = struct { path: PathRef, style: *const Style, transform: g.Transform };

pub const Label = struct { reference: u32, metrics: Metrics, transform: g.Transform };
/// A group of commands under one transform and clip. Below 1, `opacity`
/// blends the finished group as one layer: its commands first paint over one
/// another, and what shows is then mixed with what lies under the group.
pub const Scope = struct { transform: g.Transform, clip: ?PathRef, opacity: f64 = 1 };
pub const Error = std.mem.Allocator.Error || error{
    InvalidColor,
    InvalidPen,
    InvalidMotion,
    InvalidStyle,
    PathGradientRequiresStroke,
    InvalidTolerance,
    InvalidParameter,
    InvalidMetrics,
    InvalidPath,
    NonFinite,
    UnbalancedGroups,
    GroupNestingTooDeep,
    SelfAppend,
    ZeroVector,
};

const Storage = @This();
const Annotation = union(enum) {
    table: Path.KnotTable,
    trace: struct { spans: []const Path.Source.Span, knots: u32 },
};

allocator: std.mem.Allocator,
styles: style.Pool,
segments: Path.Segments = .empty,
/// Recent immutable local runs. No index is allocated even when every path is
/// unique, while consecutive and interleaved repeated shapes share geometry.
recent: Instances = .{},
annotations: std.ArrayList(Annotation) = .empty,
annotation_bytes: usize = 0,

pub fn init(allocator: std.mem.Allocator) Storage {
    return initWithMeshes(allocator, null);
}
/// Storages attached to the same store share patch arrays; see
/// `MeshStore`.
pub fn initWithMeshes(allocator: std.mem.Allocator, meshes: ?*MeshStore) Storage {
    return .{ .allocator = allocator, .styles = .initWithMeshes(allocator, meshes) };
}
pub fn deinit(self: *Storage) void {
    if (!self.segments.isBorrowed()) {
        self.truncateGeometry(.{});
        self.annotations.deinit(self.allocator);
        self.segments.deinit(self.allocator);
    }
    self.styles.deinit();
    self.* = undefined;
}
pub fn annotationBytes(self: *const Storage) usize {
    if (self.segments.isBorrowed()) return 0;
    return self.annotation_bytes + self.annotations.capacity * @sizeOf(Annotation);
}
/// Rollback must restore the recent cache too. In particular a failed
/// foreign copy must not change the next leaf's page budget.
pub const Mark = struct { count: usize = 0, annotations: usize = 0, recent: Instances = .{} };

pub fn mark(self: *const Storage) Mark {
    return .{ .count = self.segments.len, .annotations = self.annotations.items.len, .recent = self.recent };
}
pub fn truncateGeometry(self: *Storage, previous: Mark) void {
    std.debug.assert(!self.segments.isBorrowed());
    // Attaching a trace need not append any segments on an instance hit.
    while (self.annotations.items.len > previous.annotations) {
        var block = self.annotations.pop().?;
        switch (block) {
            .table => |*table| {
                self.annotation_bytes -= table.entries.items.len * @sizeOf(Path.KnotTable.Knot);
                table.entries.deinit(self.allocator);
            },
            .trace => |trace| {
                self.annotation_bytes -= std.mem.sliceAsBytes(trace.spans).len;
                self.allocator.free(trace.spans);
            },
        }
    }
    self.segments.truncate(previous.count);
    self.recent = previous.recent;
}
fn copyKnots(self: *Storage, src: ?*const Path.KnotTable) Error!u32 {
    const table = (src orelse return 0).*;
    if (table.entries.items.len == 0) return 0;
    if (self.annotations.items.len >= std.math.maxInt(u32)) return error.InvalidPath;
    try self.annotations.ensureUnusedCapacity(self.allocator, 1);
    self.annotations.appendAssumeCapacity(.{ .table = try table.clone(self.allocator) });
    self.annotation_bytes += table.entries.items.len * @sizeOf(Path.KnotTable.Knot);
    return @intCast(self.annotations.items.len);
}
fn attach(self: *Storage, ref: *PathRef, owned: []Path.Source.Span) Error!void {
    if (self.annotations.items.len >= std.math.maxInt(u32)) return error.InvalidPath;
    try self.annotations.ensureUnusedCapacity(self.allocator, 1);
    self.annotations.appendAssumeCapacity(.{ .trace = .{ .spans = owned, .knots = ref.annotation } });
    self.annotation_bytes += std.mem.sliceAsBytes(owned).len;
    ref.annotation = @intCast(self.annotations.items.len);
}
pub fn bank(self: *const Storage) Bank {
    return .{ .segments = self.segments.view(), .blocks = self.annotations.items };
}
pub fn asGeometry(self: *const Storage) Geometry {
    return .{ .primary = self.bank() };
}
/// A snapshot borrows its primary geometry as one unit, just like other banks.
pub fn borrowBank(self: *Storage, src: *const Storage) void {
    std.debug.assert(self.segments.allocatedBytes() == 0 and self.annotations.capacity == 0);
    self.segments = .borrowed(src.segments.view());
    self.annotations = src.annotations;
}
pub fn range(self: *const Storage, reference: PathRef) Error!Path.View {
    return self.asGeometry().range(reference);
}

/// The plain entry points pass null at compile time. No trace validation,
/// allocation or rollback checkpoint is needed for those insertions.
pub inline fn path(self: *Storage, value: *const Path, spans: ?[]const Path.Source.Span, style_value: *const Style, transform: g.Transform) Error!PathCommand {
    if (spans) |records| return self.sourced(value, records, style_value, transform);
    return self.record(value, style_value, transform);
}
fn record(self: *Storage, value: *const Path, style_value: *const Style, transform: g.Transform) Error!PathCommand {
    const paint = try self.styles.intern(style_value);
    errdefer self.styles.release(paint);
    const reference = try self.store(value.segments.view(), value.knots);
    return .{ .path = reference, .style = paint, .transform = transform };
}
/// Copy existing intervals or construct them directly in the annotation
/// allocation. The input reader is borrowed only until insertion returns.
pub fn sourced(self: *Storage, value: *const Path, source: anytype, style_value: *const Style, transform: g.Transform) !PathCommand {
    const spans = if (@TypeOf(source) == []const Path.Source.Span) blk: {
        const input: Path.Source = .{ .path = value.*, .spans = source };
        _ = try input.cursor();
        break :blk try self.allocator.dupe(Path.Source.Span, source);
    } else try Path.Source.parameters(self.allocator, value, source);
    errdefer self.allocator.free(spans);
    const previous = self.mark();
    errdefer self.truncateGeometry(previous);
    var command = try self.record(value, style_value, transform);
    errdefer self.styles.release(command.style);
    try self.attach(&command.path, spans);
    return command;
}
/// Inputs have passed validateScope; the caller has reserved its node/command.
pub fn scope(self: *Storage, transform: g.Transform, clip: ?*const Path) Error!Scope {
    return .{ .transform = transform, .clip = if (clip) |value| try self.store(value.segments.view(), null) else null };
}

pub fn instance(self: *const Storage, value: Path.View, knots: ?*const Path.KnotTable) ?PathRef {
    const solved = Instances.normalizedKnots(knots);
    if (value.len == 0 and solved == null) return .{ .first = 0, .count = 0 };
    const slot = self.recent.find(self, value, Instances.fingerprint(value), solved) orelse return null;
    const entry = self.recent.entries[slot];
    return .{
        .first = entry.first,
        .count = entry.count,
        .annotation = if (solved != null) entry.annotation else 0,
    };
}

pub fn reservation(self: *Storage) Reservation {
    return Reservation.init(self);
}

fn store(self: *Storage, value: Path.View, knots: ?*const Path.KnotTable) Error!PathRef {
    return self.storeMode(value, knots, false);
}

inline fn storeMode(self: *Storage, value: Path.View, knots: ?*const Path.KnotTable, comptime assume_capacity: bool) Error!PathRef {
    const solved = Instances.normalizedKnots(knots);
    if (value.len == 0 and solved == null) return .{ .first = 0, .count = 0 };
    const fp = Instances.fingerprint(value);
    if (self.recent.find(self, value, fp, solved)) |slot| {
        const entry = self.recent.entries[slot];
        self.recent.promoteSlot(slot);
        return .{
            .first = entry.first,
            .count = entry.count,
            .annotation = if (solved != null) entry.annotation else 0,
        };
    }
    const first = self.segments.len;
    if (assume_capacity)
        self.segments.appendViewAssumeCapacity(value)
    else
        try self.segments.appendView(self.allocator, value);
    errdefer self.segments.truncate(first);
    const table = try self.copyKnots(solved);
    self.recent.push(Instances.tagKey(value.len, fp), .{ .first = @intCast(first), .count = @intCast(value.len), .annotation = table });
    return .{ .first = first, .count = value.len, .annotation = table };
}
/// Clips and placement holes have no solver annotations. Callers reserve first.
pub fn copyRange(self: *Storage, geometry: Geometry, reference: PathRef) Error!PathRef {
    return self.storeMode(try geometry.range(reference), null, true);
}
/// Local clones can refer directly to any immutable range and its knots.
/// Independent copies own their geometry after the source is released.
/// Callers reserve capacity via `reservation()` before copying.
pub fn copyPath(self: *Storage, geometry: Geometry, value: PathCommand, ownership: enum { independent, same_storage }) Error!PathCommand {
    if (ownership == .same_storage) {
        var result = value;
        result.style = try self.styles.intern(value.style);
        return result;
    }
    const segments = try geometry.range(value.path);
    const paint = try self.styles.intern(value.style);
    errdefer self.styles.release(paint);
    const reference = if (value.path.annotation == 0)
        try self.storeMode(segments, null, true)
    else
        try self.copyAnnotated(segments, try geometry.metadata(value.path));
    return .{ .path = reference, .style = paint, .transform = value.transform };
}
fn copyAnnotated(self: *Storage, segments: Path.View, extra: Geometry.Metadata) Error!PathRef {
    var reference = try self.storeMode(segments, extra.knots, true);
    if (extra.spans) |spans| {
        const owned = try self.allocator.dupe(Path.Source.Span, spans);
        errdefer self.allocator.free(owned);
        try self.attach(&reference, owned);
    }
    return reference;
}
pub fn copyScope(self: *Storage, geometry: Geometry, value: Scope) Error!Scope {
    var result = value;
    if (result.clip) |clip| result.clip = try self.copyRange(geometry, clip);
    return result;
}

pub fn validateDrawing(path_value: *const Path, style_value: *const Style, transform: g.Transform) Error!void {
    try validateStyle(style_value);
    if (!transform.isFinite()) return error.NonFinite;
    try validatePath(path_value.segments.view(), false);
}
pub fn validateScope(transform: g.Transform, clip: ?*const Path) Error!void {
    if (!transform.isFinite()) return error.NonFinite;
    if (clip) |value| try validatePath(value.segments.view(), true);
}
/// A group's opacity runs from 0, which hides it, to 1.
pub fn validateOpacity(opacity: f64) Error!void {
    if (!(opacity >= 0 and opacity <= 1)) return error.InvalidStyle;
}
pub fn label(reference: u32, metrics: Metrics, transform: g.Transform) Error!Label {
    try validateMetrics(metrics);
    if (!transform.isFinite()) return error.NonFinite;
    return .{ .reference = reference, .metrics = metrics, .transform = transform };
}
pub fn baseline(reference: u32, metrics: Metrics, at: g.Point, transform: g.Transform) Error!Label {
    if (!at.isFinite()) return error.NonFinite;
    const frame_to_world = g.Transform{ .d = -1, .e = at.x, .f = at.y + metrics.baseline };
    return label(reference, metrics, frame_to_world.then(transform));
}
fn validateMetrics(metrics: Metrics) Error!void {
    if (!std.math.isFinite(metrics.width) or !std.math.isFinite(metrics.height) or !std.math.isFinite(metrics.baseline)) return error.NonFinite;
    if (metrics.width < 0 or metrics.height < 0) return error.InvalidMetrics;
}
pub fn validateStyle(style_value: *const Style) Error!void {
    if (style_value.fill == null and style_value.pen == null) return error.InvalidStyle;
    if (style_value.fill) |*fill| try fill.validate(.fill);
    if (style_value.pen) |*pen| {
        try pen.paint.validate(.stroke);
        if (!std.math.isFinite(pen.width) or pen.width < 0 or !std.math.isFinite(pen.miter_limit) or pen.miter_limit < 1 or !std.math.isFinite(pen.dash_phase)) return error.InvalidPen;
        if (pen.nib) |nib| nib.validate() catch return error.InvalidPen;
        if (pen.motion) |motion| {
            try motion.validate();
            if (pen.dash.len != 0) return error.InvalidPen;
            if (pen.paint.pathGradient()) |path_| if (path_.scale.colors.len > 1) return error.InvalidPen;
        }
        var total: f64 = 0;
        for (pen.dash) |length| {
            if (!std.math.isFinite(length) or length < 0) return error.InvalidPen;
            total += length;
        }
        if (!std.math.isFinite(total) or (pen.dash.len != 0 and total <= 0)) return error.InvalidPen;
    }
}
pub fn validatePath(segments: Path.View, closed: bool) Error!void {
    return Path.validateSegments(segments, closed);
}

test "copying solved curves owns the knot data and rolls back failed allocations" {
    const t = std.testing;
    var path_ = try @import("path/construct.zig").construct(t.allocator, &.{ .zero, .{ .x = 4, .y = 7 }, .{ .x = 9, .y = 2 } }, &.{ .smooth, .smooth }, .{});
    defer path_.deinit();
    var source = Storage.init(t.allocator);
    defer source.deinit();
    const draw = try source.path(&path_, null, &.{ .fill = .black }, .{});
    var view = try source.asGeometry().view(t.allocator, draw.path);
    try t.expect(view.segments.isBorrowed());
    try t.expect(view.knotRecords().ptr != path_.knotRecords().ptr);
    view.deinit();
    const retained = try source.asGeometry().view(t.allocator, draw.path);
    try t.expectEqualDeep(path_.knotRecords(), retained.knotRecords());
    try t.expect(path_.segments.eql(retained.segments.view()));
    const exercise = struct {
        fn run(a: std.mem.Allocator, geometry: Geometry, command: PathCommand) !void {
            var target = Storage.init(a);
            defer target.deinit();
            try target.segments.reserveFor(a, try geometry.range(command.path));
            const copy = target.copyPath(geometry, command, .independent) catch |err| {
                try t.expectEqual(@as(usize, 0), target.segments.len);
                try t.expectEqual(@as(usize, 0), target.annotation_bytes);
                return err;
            };
            const from = try geometry.view(a, command.path);
            const to = try target.asGeometry().view(a, copy.path);
            try t.expectEqualDeep(from.knotRecords(), to.knotRecords());
            try t.expect(to.knotRecords().ptr != from.knotRecords().ptr);
            target.truncateGeometry(.{});
            try t.expectEqual(@as(usize, 0), target.annotations.items.len);
            try t.expectEqual(@as(usize, 0), target.annotation_bytes);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, exercise.run, .{ source.asGeometry(), draw });
}
