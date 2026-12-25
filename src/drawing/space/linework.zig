//! The line work of a projected model: its curves, split where the number of
//! layers in front of them changes, and its projected faces across all
//! covering layers, with band lighting, smooth fields, and highlight ellipses.
//! OCCT answers every geometric question through `Model.View`; this module
//! decides what to ask and what to draw.
const std = @import("std");
const c = @import("space_c");
const g = @import("../geometry.zig");
const Path = @import("../path/Path.zig");
const Model = @import("Model.zig");
const shading = @import("shading.zig");
const Work = @import("linework/Work.zig");
const Bands = @import("linework/Bands.zig");

/// The order matches the C header's projected kinds.
pub const Kind = enum(c_int) { edge, outline, smooth, seam, curve, intersection };

/// Commands start..start + count of a curve or of a region's outline.
pub const Line = struct { source: usize, start: usize, count: usize, covering: usize, kind: Kind, other: isize };
/// A region of a face behind `covering` layers, with its highlight, the
/// ellipses fitted to its face's highlights, and its bands of diffuse light;
/// `sides` are those of the face that lines of sight meet behind as many
/// layers.
pub const Face = struct {
    source: usize,
    face: usize,
    sides: shading.Sides,
    single_layer: bool = false,
    self_ordinal: usize = 0,
    start: usize,
    count: usize,
    covering: usize,
    spot_start: usize,
    spot_count: usize,
    lobe_start: usize,
    lobe_count: usize,
    shade_start: usize,
    shade_count: usize,
    seed_start: usize = 0,
    seed_count: usize = 0,
};
pub const Spot = struct { center: g.Point, u: g.Point, v: g.Point };
pub const Shade = struct { start: usize, count: usize, diffuse: f64 };

pub const Linework = struct {
    commands: std.ArrayList(c.HuakPathCommand) = .empty,
    lines: std.ArrayList(Line) = .empty,
    faces: std.ArrayList(Face) = .empty,
    lobes: std.ArrayList(Spot) = .empty,
    shades: std.ArrayList(Shade) = .empty,
    /// The camera's frame as OCCT built it.
    frame: c.HuakFrame = undefined,
    /// The bounds of each face record's region, with its tolerance.
    bounds: std.ArrayList(?g.BBox) = .empty,
    /// Arrangement-cell `(u, v)` seeds for `self_ordinal > 0` smooth regions.
    seeds: std.ArrayList(g.Point) = .empty,

    pub fn deinit(self: *Linework, allocator: std.mem.Allocator) void {
        self.commands.deinit(allocator);
        self.lines.deinit(allocator);
        self.faces.deinit(allocator);
        self.lobes.deinit(allocator);
        self.shades.deinit(allocator);
        self.bounds.deinit(allocator);
        self.seeds.deinit(allocator);
        self.* = undefined;
    }
};

pub const Camera = struct { azimuth: f64, elevation: f64, focus: f64 };

pub const Light = struct {
    /// Toward the light, of any length.
    direction: [3]f64,
    /// The highlight's angle around the half vector; zero for none.
    spot: f64,
    /// Increasing levels of n·l at which bands begin, the first zero.
    isophotes: []const f64,
};

/// `smooth` asks for regions that carry continuous fields: the light
/// without bands, and the script's field.
pub const Options = struct { faces: bool, light: ?Light, tolerance: f64, smooth: bool = false };

/// A view of the model for `camera`, which looks at the origin from
/// `azimuth` around z and `elevation` above the xy plane, with the screen's x
/// axis horizontal. `scratch` serves the view's conversions.
pub fn view(model: *Model, scratch: std.mem.Allocator, camera: Camera) Model.Error!Model.View {
    const eye: [3]f64 = .{ @cos(camera.elevation) * @cos(camera.azimuth), @cos(camera.elevation) * @sin(camera.azimuth), @sin(camera.elevation) };
    const x: [3]f64 = .{ -@sin(camera.azimuth), @cos(camera.azimuth), 0 };
    return model.view(scratch, eye, x, camera.focus);
}

/// The line work `view` shows of its model.
pub fn project(allocator: std.mem.Allocator, view_: *Model.View, options: Options) Model.Error!Linework {
    const model = view_.model;
    if ((options.light != null or options.smooth) and (view_.frame.focus != 0 or !options.faces)) return model.failWith("shading requires orthographic face projection");
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var result: Linework = .{ .frame = view_.frame };
    errdefer result.deinit(allocator);
    var work: Work = .{ .allocator = allocator, .scratch = arena.allocator(), .model = model, .view = view_, .out = &result, .tolerance = options.tolerance, .layered = options.faces };
    try work.collect();
    // Bands of light end at contours of the faces' light, which divide the
    // plane with the curves drawn.
    var bands: ?Bands = null;
    if (options.light) |light| if (!options.smooth) {
        bands = try Bands.init(&work, light);
        try bands.?.trace(&work);
    };
    const drawn = try work.drawLines() orelse return result;
    if (!options.faces) return result;
    if (bands) |*lit| {
        try lit.fill(&work, drawn);
    } else if (options.smooth) {
        try work.fillParts(drawn);
    } else try work.fillFaces(drawn);
    return result;
}

/// Converts OCCT projected path commands into a native `Path`, pre-reserving
/// segment storage in a single pass.
pub fn commandsToPath(allocator: std.mem.Allocator, commands: []const c.HuakPathCommand) (std.mem.Allocator.Error || Path.PathError)!Path {
    var path = Path.init(allocator);
    errdefer path.deinit();
    var scalars: usize = 0;
    for (commands) |cmd| scalars += switch (cmd.op) {
        c.HUAK_MOVE => Path.Tag.move.scalarCount(),
        c.HUAK_LINE => Path.Tag.line.scalarCount(),
        c.HUAK_BEZIER => Path.Tag.cubic.scalarCount(),
        c.HUAK_CLOSE => Path.Tag.close.scalarCount(),
        else => return error.InvalidPath,
    };
    try path.segments.reserve(allocator, commands.len, scalars);
    for (commands) |cmd| switch (cmd.op) {
        c.HUAK_MOVE => try path.moveTo(.{ .x = cmd.p[0].x, .y = cmd.p[0].y }),
        c.HUAK_LINE => try path.lineTo(.{ .x = cmd.p[0].x, .y = cmd.p[0].y }),
        c.HUAK_BEZIER => try path.cubicTo(
            .{ .x = cmd.p[0].x, .y = cmd.p[0].y },
            .{ .x = cmd.p[1].x, .y = cmd.p[1].y },
            .{ .x = cmd.p[2].x, .y = cmd.p[2].y },
        ),
        c.HUAK_CLOSE => try path.close(),
        else => unreachable,
    };
    return path;
}

/// The smooth fields of every projected face region across all covering layers,
/// grouped by `(source, face)` so analytic fast paths and two-sided `Sheet`
/// geometry are built once per face and shared across layers.
pub fn smoothFields(work: *const Linework, lighting: *shading.Shading, out: *shading.Output, fields: []shading.Field) shading.Error!void {
    std.debug.assert(fields.len == work.faces.items.len);
    @memset(fields, .none);
    const records = work.faces.items;
    if (records.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(lighting.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const order = try scratch.alloc(usize, records.len);
    for (order, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, order, records, struct {
        fn less(all: []const Face, a: usize, b: usize) bool {
            const ra = all[a];
            const rb = all[b];
            if (ra.source != rb.source) return ra.source < rb.source;
            if (ra.face != rb.face) return ra.face < rb.face;
            if (ra.sides.back != rb.sides.back) return !ra.sides.back and rb.sides.back;
            if (ra.covering != rb.covering) return ra.covering < rb.covering;
            return a < b;
        }
    }.less);

    var front_reqs: std.ArrayList(shading.RegionRequest) = .empty;
    var back_reqs: std.ArrayList(shading.RegionRequest) = .empty;
    var front_indices: std.ArrayList(usize) = .empty;
    var back_indices: std.ArrayList(usize) = .empty;

    var start: usize = 0;
    while (start < order.len) {
        const first = records[order[start]];
        var end = start + 1;
        while (end < order.len and records[order[end]].source == first.source and records[order[end]].face == first.face) end += 1;
        front_reqs.clearRetainingCapacity();
        back_reqs.clearRetainingCapacity();
        front_indices.clearRetainingCapacity();
        back_indices.clearRetainingCapacity();

        for (order[start..end]) |idx| {
            const box = work.bounds.items[idx] orelse continue;
            const rec = records[idx];
            if (rec.sides.front == rec.sides.back) return error.InvalidOutline;
            const needs_outline = !rec.single_layer and rec.self_ordinal > 0;
            const outline: ?Path = if (needs_outline) commandsToPath(scratch, work.commands.items[rec.start..][0..rec.count]) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidOutline,
            } else null;
            const req: shading.RegionRequest = .{
                .bounds = box,
                .outline = outline,
                .seeds = work.seeds.items[rec.seed_start..][0..rec.seed_count],
                .self_ordinal = rec.self_ordinal,
                .single_layer = rec.single_layer,
            };
            if (rec.sides.back) {
                try back_reqs.append(scratch, req);
                try back_indices.append(scratch, idx);
            } else {
                try front_reqs.append(scratch, req);
                try front_indices.append(scratch, idx);
            }
        }
        const front_out = try scratch.alloc(shading.Field, front_reqs.items.len);
        const back_out = try scratch.alloc(shading.Field, back_reqs.items.len);
        try shading.emit.faceFields(lighting, out, .{ .source = first.source, .index = first.face }, front_reqs.items, front_out, back_reqs.items, back_out);
        for (front_indices.items, front_out) |idx, field| fields[idx] = field;
        for (back_indices.items, back_out) |idx, field| fields[idx] = field;
        start = end;
    }
}

test {
    _ = @import("linework/order.zig");
}
