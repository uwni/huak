//! Shared drawing styles with copy-on-write updates inside each picture.
const std = @import("std");
const g = @import("geometry.zig");
const Nib = @import("pen/nib.zig").Nib;
const Motion = @import("pen/Motion.zig");
pub const Pool = @import("style/Pool.zig");

pub const Color = @import("style/Color.zig");
pub const linearize = @import("style/linearize.zig");
pub const color_bounds = @import("style/color_bounds.zig");
pub const palette_bounds = @import("style/palette_bounds.zig");
const strokes = @import("pen/stroke.zig");
pub const Cap = strokes.Cap;
pub const Join = strokes.Join;
pub const FillRule = enum { nonzero, evenodd };

/// A single color or a gradient in local coordinates. Strokes also supply
/// oriented centerline coordinates, including at overlapping positions.
pub const Paint = union(enum) {
    color: Color,
    gradient: *const Gradient,

    pub const black: Paint = .{ .color = .black };

    pub fn pathGradient(self: *const Paint) ?*const Gradient.PathGradient {
        return switch (self.*) {
            .color => null,
            .gradient => |gradient| if (gradient.* == .path) &gradient.path else null,
        };
    }

    pub fn usesSource(self: *const Paint) bool {
        const ink = self.pathGradient() orelse return false;
        return ink.coordinate != .arc_length;
    }

    pub fn validate(self: *const Paint, component: Style.Component) !void {
        switch (self.*) {
            .color => |color| if (!color.valid()) return error.InvalidColor,
            .gradient => |gradient| {
                if (component == .fill and gradient.* == .path) return error.PathGradientRequiresStroke;
                try gradient.validate();
            },
        }
    }

    /// The colors it paints: its color, or the gradient's.
    pub fn palette(self: *const Paint) []const Color {
        return switch (self.*) {
            .color => |*color| color[0..1],
            .gradient => |gradient| gradient.palette(),
        };
    }

    pub fn hasInk(self: *const Paint) bool {
        return switch (self.*) {
            .color => |color| color.a > 0,
            .gradient => |gradient| gradient.hasInk(),
        };
    }

    /// Whether every color it paints is opaque.
    pub fn isOpaque(self: *const Paint) bool {
        return switch (self.*) {
            .color => |color| color.a == 1,
            .gradient => |gradient| gradient.isOpaque(),
        };
    }

    /// The color an interface that also takes a gradient still asks for:
    /// its color, or the gradient's first.
    pub fn fallback(self: *const Paint) Color {
        return switch (self.*) {
            .color => |color| color,
            .gradient => |gradient| gradient.fallback(),
        };
    }

    pub fn hash(self: *const Paint, seed: u64) u64 {
        return switch (self.*) {
            .color => |*color| std.hash.Wyhash.hash(seed, bits(color)),
            .gradient => |gradient| gradient.hash(seed +% 1),
        };
    }

    pub fn eql(a: *const Paint, b: *const Paint) bool {
        return switch (a.*) {
            .color => |*color| b.* == .color and std.mem.eql(u8, bits(color), bits(&b.color)),
            .gradient => |gradient| b.* == .gradient and gradient.eql(b.gradient),
        };
    }

    /// An owned copy, whose gradient arrays come from `store` when it holds
    /// them (see `Gradient.clone`).
    pub fn clone(self: Paint, allocator: std.mem.Allocator, store: ?*Gradient.Store) !Paint {
        const gradient = switch (self) {
            .color => return self,
            .gradient => |gradient| gradient,
        };
        const owned = try allocator.create(Gradient);
        errdefer allocator.destroy(owned);
        owned.* = try gradient.clone(allocator, store);
        return .{ .gradient = owned };
    }

    /// Releases a copy `clone` made.
    pub fn deinit(self: Paint, allocator: std.mem.Allocator) void {
        switch (self) {
            .color => {},
            .gradient => |gradient| {
                gradient.deinit(allocator);
                allocator.destroy(gradient);
            },
        }
    }

    pub fn dataSize(self: Paint) usize {
        return switch (self) {
            .color => 0,
            .gradient => |gradient| @sizeOf(Gradient) + gradient.dataSize(),
        };
    }
};

pub const Pen = struct {
    paint: Paint = .black,
    width: f64 = 1,
    cap: Cap = strokes.default_cap,
    join: Join = strokes.default_join,
    miter_limit: f64 = strokes.default_miter_limit,
    /// Borrowed while drawing; DisplayList takes an owned snapshot.
    dash: []const f64 = &.{},
    dash_phase: f64 = 0,
    /// Explicit physical nib, independent of the centerline and width field.
    nib: ?Nib = null,
    /// Borrowed from the caller; the style pool retains an immutable snapshot.
    motion: ?*const Motion = null,

    /// Whether a nib or a motion shapes its stroke, rather than its width.
    pub fn needsGeometry(self: *const Pen) bool {
        return self.nib != null or self.motion != null;
    }

    /// Resolve physical pens, mesh fills and centerline-dependent paints
    /// before submitting an ordinary backend stroke.
    pub fn resolvesStroke(self: *const Pen) bool {
        return self.needsGeometry() or switch (self.paint) {
            .color => false,
            .gradient => |gradient| gradient.kind() != .ramp,
        };
    }

    pub fn fixedNib(self: *const Pen) !Nib {
        if (self.motion != null) return error.MotionHasNoFixedNib;
        if (self.nib) |nib| return nib;
        if (!std.math.isFinite(self.width) or self.width < 0) return error.InvalidPen;
        return .{ .ellipse = .scaling(self.width, self.width) };
    }

    /// Replace borrowed arrays with owned copies. Failure leaves this value
    /// unchanged; release successful copies with freeData or their arena.
    pub fn cloneData(self: *Pen, allocator: std.mem.Allocator) !void {
        const dash = try allocator.dupe(f64, self.dash);
        errdefer allocator.free(dash);
        const motion = if (self.motion) |p| try p.clone(allocator) else null;
        errdefer if (motion) |p| p.destroy(allocator);
        if (self.nib) |*value| if (value.* == .polygon) {
            value.* = .{ .polygon = try allocator.dupe(g.Point, value.polygon) };
        };
        self.dash = dash;
        self.motion = motion;
    }

    pub fn freeData(self: *const Pen, allocator: std.mem.Allocator) void {
        allocator.free(self.dash);
        if (self.motion) |p| p.destroy(allocator);
        if (self.nib) |nib| if (nib == .polygon) allocator.free(nib.polygon);
    }
};
pub const Gradient = union(enum) {
    /// Colors along the line from start to end, constant across it.
    linear: Ramp,
    /// Colors from the center at `start` out to the radius |end - start|.
    radial: Ramp,
    /// A scalar field on tensor-product Bézier patches through color stops.
    patches: Patches,
    /// A scalar field around a center through color stops (see `Conic`).
    fan: Conic,
    color_patches: ColorPatches,
    field: ColorField,
    path: PathGradient,

    const sampling = @import("style/sampling.zig");
    pub const Ramp = sampling.Ramp;

    pub const Coordinate = @import("style/Coordinate.zig");
    pub const Scale = sampling.Scale;
    pub const Stops = sampling.Stops;

    pub const Patches = @import("style/Patches.zig");

    pub const Conic = @import("style/Conic.zig");

    pub const ColorPatches = @import("style/ColorPatches.zig");
    pub const ColorField = @import("style/ColorField.zig");
    pub const PathGradient = @import("style/PathGradient.zig");

    pub const Store = @import("style/Store.zig");

    pub fn validate(self: *const Gradient) !void {
        switch (self.*) {
            inline else => |*value| try value.validate(),
        }
    }

    pub fn clone(self: Gradient, allocator: std.mem.Allocator, store: ?*Store) !Gradient {
        switch (self) {
            .patches => |patches| return .{ .patches = try patches.pooled(allocator, store) },
            .fan => |conic| return .{ .fan = try conic.dupe(allocator) },
            .color_patches => |patches| return .{ .color_patches = try patches.pooled(allocator, store) },
            .field => |field| return .{ .field = try field.pooled(allocator, store) },
            .path => |path| return .{ .path = try path.dupe(allocator) },
            inline .linear, .radial => |ramp, tag| {
                const scale = try ramp.scale().dupe(allocator);
                return @unionInit(Gradient, @tagName(tag), Ramp{ .start = ramp.start, .end = ramp.end, .colors = scale.colors, .offsets = scale.positions });
            },
        }
    }

    /// Only pooled values, made by `clone`, are released.
    pub fn deinit(self: Gradient, allocator: std.mem.Allocator) void {
        switch (self) {
            .patches => |patches| patches.shared.?.release(),
            .fan => |conic| conic.free(allocator),
            .color_patches => |patches| patches.shared.?.release(),
            .field => |field| field.shared.?.release(),
            .linear, .radial => |ramp| ramp.scale().free(allocator),
            .path => |path| path.scale.free(allocator),
        }
    }

    pub fn dataSize(self: Gradient) usize {
        return switch (self) {
            .patches => |patches| patches.points.len * (@sizeOf([16]g.Point) + @sizeOf([16]f64)) + patches.stops.levels.len * (@sizeOf(f64) + @sizeOf(Color)),
            .fan => |conic| conic.points.len * (@sizeOf(g.Point) + @sizeOf(f64)) + conic.stops.levels.len * (@sizeOf(f64) + @sizeOf(Color)),
            .color_patches => |patches| patches.points.len * (@sizeOf([16]g.Point) + @sizeOf([4]Color)),
            .field => |field| field.dataSize(),
            .linear, .radial => |ramp| ramp.scale().dataSize(),
            .path => |path| path.scale.dataSize(),
        };
    }

    /// The colors it interpolates between: its stops, or its patches'
    /// corners. For piecewise `ColorField`, prefer `hasInk`/`isOpaque`/`fallback`.
    pub fn palette(self: Gradient) []const Color {
        return switch (self) {
            .patches => |patches| patches.stops.colors,
            .fan => |conic| conic.stops.colors,
            .color_patches => |patches| std.mem.bytesAsSlice(Color, std.mem.sliceAsBytes(patches.colors)),
            .field => |field| std.mem.bytesAsSlice(Color, std.mem.sliceAsBytes(field.colors)),
            .linear, .radial => |ramp| ramp.colors,
            .path => |path| path.scale.colors,
        };
    }

    pub fn hasInk(self: Gradient) bool {
        if (self == .field) return self.field.hasInk();
        for (self.palette()) |color| if (color.a > 0) return true;
        return false;
    }

    pub fn isOpaque(self: Gradient) bool {
        if (self == .field) return self.field.isOpaque();
        return allOpaque(self.palette());
    }

    pub fn fallback(self: Gradient) Color {
        if (self == .field) return self.field.fallback();
        return self.palette()[0];
    }

    pub fn kind(self: *const Gradient) enum { ramp, mesh, path } {
        return switch (self.*) {
            .patches, .fan, .color_patches, .field => .mesh,
            .linear, .radial => .ramp,
            .path => .path,
        };
    }

    /// A mesh covers only its patches or wedges. A path gradient becomes
    /// a spatial paint when it is bound to a particular stroke.
    pub fn isMesh(self: *const Gradient) bool {
        return self.kind() == .mesh;
    }

    /// Hashes the kind and the active payload only.
    pub fn hash(self: *const Gradient, seed: u64) u64 {
        const hashBytes = std.hash.Wyhash.hash;
        var h = hashBytes(seed, &.{@backingInt(std.meta.activeTag(self.*))});
        switch (self.*) {
            .patches => |patches| {
                const digest = patches.digest();
                h = hashBytes(h, std.mem.asBytes(&digest));
            },
            .fan => |conic| h = conic.hash(h),
            .path => |*path| h = path.hash(h),
            .color_patches => |patches| {
                const digest = patches.digest();
                h = hashBytes(h, std.mem.asBytes(&digest));
            },
            .field => |field| {
                const digest = field.digest();
                h = hashBytes(h, std.mem.asBytes(&digest));
            },
            .linear, .radial => |ramp| {
                h = hashBytes(h, bits(&ramp.start));
                h = hashBytes(h, bits(&ramp.end));
                h = ramp.scale().hash(h);
            },
        }
        return h;
    }

    pub fn eql(a: *const Gradient, b: *const Gradient) bool {
        if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
        return switch (a.*) {
            .patches => |patches| patches.eql(b.patches),
            .fan => |conic| conic.eql(b.fan),
            .path => |*path| path.eql(&b.path),
            .color_patches => |patches| patches.eql(b.color_patches),
            .field => |field| field.eql(b.field),
            inline .linear, .radial => |ramp, tag| {
                const other = @field(b.*, @tagName(tag));
                return std.mem.eql(u8, bits(&ramp.start), bits(&other.start)) and std.mem.eql(u8, bits(&ramp.end), bits(&other.end)) and
                    ramp.scale().eql(other.scale());
            },
        };
    }
};

pub fn allOpaque(colors: []const Color) bool {
    for (colors) |color| if (color.a != 1) return false;
    return true;
}

pub const Style = struct {
    fill: ?Paint = null,
    pen: ?Pen = null,
    fill_rule: FillRule = .nonzero,

    pub const Component = enum { fill, stroke };

    /// What paints the component, if the style has it.
    pub fn paint(self: *const Style, component: Component) ?*const Paint {
        return switch (component) {
            .fill => if (self.fill) |*fill| fill else null,
            .stroke => if (self.pen) |*pen| &pen.paint else null,
        };
    }

    /// The component's gradient, if a gradient paints it.
    pub fn gradientFor(self: *const Style, component: Component) ?*const Gradient {
        const found = self.paint(component) orelse return null;
        return switch (found.*) {
            .color => null,
            .gradient => |gradient| gradient,
        };
    }

    pub fn hasInk(self: *const Style, component: Component) bool {
        const found = self.paint(component) orelse return false;
        return found.hasInk();
    }
};

pub fn bits(value: anytype) []const u8 {
    const pointer = @typeInfo(@TypeOf(value)).pointer;
    comptime std.debug.assert(dense(pointer.child));
    return if (pointer.size == .slice) std.mem.sliceAsBytes(value) else std.mem.asBytes(value);
}

/// Every byte of a T belongs to a value: no padding or unused bits.
fn dense(comptime T: type) bool {
    switch (@typeInfo(T)) {
        .array => |array| return dense(array.child),
        .@"struct" => |info| {
            var size: usize = 0;
            for (info.field_types) |Field| {
                if (@typeInfo(Field) != .float) return false;
                size += @sizeOf(Field);
            }
            return size == @sizeOf(T);
        },
        else => return @bitSizeOf(T) == @sizeOf(T) * 8,
    }
}

test {
    _ = @import("style/ColorField.zig");
    _ = @import("tests/style/color_math.zig");
    _ = @import("style/linearize.zig");
    _ = @import("style/transfer.zig");
    _ = @import("tests/style/sampling.zig");
    _ = @import("style/Pool.zig");
    _ = @import("tests/style/pool.zig");
}
