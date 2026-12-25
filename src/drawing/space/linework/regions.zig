//! Face regions behind each covering count, bounded by arcs: `bodies` serves
//! line work and band lighting; `sheets` builds single-sided, sheet-continuous
//! components with UV seeds for multi-layer smooth shading and scalar fields.
const std = @import("std");
const c = @import("space_c");
const g = @import("../../geometry.zig");
const Model = @import("../Model.zig");
const Work = @import("Work.zig");
const Drawn = Work.Drawn;
const Sides = @import("../shading.zig").Sides;

/// A face behind `covering` layers.
pub const Key = struct { covering: usize, source: usize, face: usize };

pub fn keyOf(covering: usize, layer: c.HuakLayer) Key {
    return .{ .covering = covering, .source = layer.source, .face = layer.face };
}

fn keyBefore(x: Key, y: Key) bool {
    if (x.covering != y.covering) return x.covering < y.covering;
    if (x.source != y.source) return x.source < y.source;
    return x.face < y.face;
}

/// Indices of `keys` in `keyBefore` order.
pub fn sortedOrder(s: std.mem.Allocator, keys: []const Key) ![]usize {
    const order = try s.alloc(usize, keys.len);
    for (order, 0..) |*k, i| k.* = i;
    std.mem.sort(usize, order, keys, struct {
        fn less(all: []const Key, a: usize, b: usize) bool {
            return keyBefore(all[a], all[b]);
        }
    }.less);
    return order;
}

/// The sides of each face behind as many layers that lines of sight meet:
/// an open sheet may show its back, the side its normal points away from.
pub const Shown = struct {
    sides: std.AutoHashMapUnmanaged(Key, Sides) = .empty,

    pub fn add(self: *Shown, s: std.mem.Allocator, covering: usize, layer: c.HuakLayer) !void {
        const entry = try self.sides.getOrPut(s, keyOf(covering, layer));
        if (!entry.found_existing) entry.value_ptr.* = .{};
        if (layer.facing < 0) entry.value_ptr.back = true else entry.value_ptr.front = true;
    }

    pub fn of(self: *const Shown, key: Key) Sides {
        return self.sides.get(key) orelse .{};
    }
};

/// For each of the regions that arcs bound, the arcs around it, each turned
/// to keep the region on its left.
pub fn Bounding(comptime Region: type) type {
    return struct {
        arcs: std.array_hash_map.Auto(Region, std.ArrayList(c.HuakTurnedArc)) = .empty,

        /// An arc with `here` on its left and `there` on its right bounds
        /// both where they differ.
        pub fn between(self: *@This(), s: std.mem.Allocator, arc: usize, here: ?Region, there: ?Region) !void {
            if (std.meta.eql(here, there)) return;
            if (here) |region| try self.add(s, region, .{ .arc = arc, .reversed = 0 });
            if (there) |region| try self.add(s, region, .{ .arc = arc, .reversed = 1 });
        }

        pub fn add(self: *@This(), s: std.mem.Allocator, region: Region, arc: c.HuakTurnedArc) !void {
            const entry = try self.arcs.getOrPut(s, region);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(s, arc);
        }

        pub fn of(self: *const @This(), region: Region) ?[]const c.HuakTurnedArc {
            return if (self.arcs.get(region)) |list| list.items else null;
        }
    };
}

/// Sets of arcs to ask OCCT for the regions of together.
pub const Sets = struct {
    offsets: std.ArrayList(usize) = .empty,
    arcs: std.ArrayList(c.HuakTurnedArc) = .empty,

    /// Adds a set and returns which it is.
    pub fn add(self: *Sets, s: std.mem.Allocator, arcs: []const c.HuakTurnedArc) !usize {
        if (self.offsets.items.len == 0) try self.offsets.append(s, 0);
        try self.arcs.appendSlice(s, arcs);
        try self.offsets.append(s, self.arcs.items.len);
        return self.offsets.items.len - 2;
    }
};

/// The regions of the faces. Behind each number of layers, a face's
/// region is where the next layer is of that face; the arcs across
/// which that changes bound it.
const Bodies = struct {
    /// Each face behind as many layers, in order.
    keys: []const Key,
    /// For each, the arcs around its region.
    sets: Sets,
    /// The sides of the faces that show.
    shown: Shown,
};

pub fn bodies(self: *Work, drawn: Drawn) Model.Error!Bodies {
    const s = self.scratch;
    var bounding: Bounding(Key) = .{};
    var shown: Shown = .{};
    for (0..drawn.arcs.arcs.len) |k| {
        const left = drawn.left(k);
        const right = drawn.right(k);
        for (0..@max(left.len, right.len)) |covering| try bounding.between(
            s,
            k,
            if (covering < left.len) keyOf(covering, left[covering]) else null,
            if (covering < right.len) keyOf(covering, right[covering]) else null,
        );
        for ([2][]const c.HuakLayer{ left, right }) |layers| for (layers, 0..) |layer, covering| try shown.add(s, covering, layer);
    }
    const keys = bounding.arcs.keys();
    const order = try sortedOrder(s, keys);
    const sorted = try s.alloc(Key, keys.len);
    var sets: Sets = .{};
    for (order, sorted) |k, *key| {
        key.* = keys[k];
        _ = try sets.add(s, bounding.arcs.values()[k].items);
    }
    return .{ .keys = sorted, .sets = sets, .shown = shown };
}

/// A single-sided smooth sheet of a face behind `covering` layers, at the
/// `self_ordinal`-th occurrence of `(source, face, back)` along the viewing ray.
pub const SheetKey = struct {
    covering: usize,
    source: usize,
    face: usize,
    back: bool,
    self_ordinal: usize,
};

pub const SheetPart = struct {
    key: SheetKey,
    single_layer: bool,
    seed_start: usize,
    seed_count: usize,
};

pub const Sheets = struct {
    parts: []const SheetPart,
    sets: Sets,
    seeds: []const g.Point,
};

const SideKey = struct { source: usize, face: usize, back: bool };

fn ufFind(parent: []u32, start: u32) u32 {
    var x = start;
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

fn ufUnite(parent: []u32, a: u32, b: u32) void {
    const ra = ufFind(parent, a);
    const rb = ufFind(parent, b);
    if (ra == rb) return;
    if (ra < rb) parent[rb] = ra else parent[ra] = rb;
}

/// Whether `arc` carries a boundary edge or silhouette fold of `(source, face)`
/// that can terminate or fold a sheet on side `back`. Seams, shape-shape
/// intersections, and `on_surface` curves have `HUAK_SIDE_BOTH` and never break
/// sheet continuity.
fn isSheetBarrier(drawn: Drawn, arc: usize, source: usize, face: usize, back: bool) bool {
    for (drawn.arcs.along(arc)) |origin| {
        for (0..2) |slot| {
            if (origin.source[slot] != source or origin.face[slot] != face) continue;
            if (origin.side[slot] == c.HUAK_SIDE_BOTH) continue;
            const orig_facing = origin.facing[slot];
            if (orig_facing == 0 or (orig_facing < 0) == back) return true;
        }
    }
    return false;
}

fn sheetKeyBefore(x: SheetKey, y: SheetKey) bool {
    if (x.covering != y.covering) return x.covering < y.covering;
    if (x.source != y.source) return x.source < y.source;
    if (x.face != y.face) return x.face < y.face;
    if (x.back != y.back) return !x.back and y.back;
    return x.self_ordinal < y.self_ordinal;
}

/// Sheet-continuous components for smooth shading and scalar fields:
/// - Cells are keyed by `{ covering, source, face, back, self_ordinal }`.
/// - Adjacent cells with the same `SheetKey` merge across an arc iff either
///   `self_ordinal == 0` (preserving unsplit frontmost regions on opaque tori)
///   or `self_ordinal > 0` and the arc is not a boundary/fold barrier of that
///   face side (preventing depth cliffs across shallower rims on 3+ folds).
/// - Every `self_ordinal > 0` component carries its constituent `HuakLayer` UV
///   seeds for sheet anchoring.
pub fn sheets(self: *Work, drawn: Drawn) Model.Error!Sheets {
    const s = self.scratch;
    const cells = drawn.cells;
    const total_layers = cells.layers.values.len;
    if (total_layers == 0 or cells.layers.offsets.len < 2) {
        return .{ .parts = &.{}, .sets = .{}, .seeds = &.{} };
    }
    const cell_count = cells.layers.offsets.len - 1;
    const self_ordinals = try s.alloc(u32, total_layers);
    var multi_layer: std.AutoHashMapUnmanaged(SideKey, void) = .empty;
    for (0..cell_count) |ci| {
        const base = cells.layers.offsets[ci];
        const row = cells.layers.row(ci);
        for (row, 0..) |layer, cov| {
            const back = layer.facing < 0;
            var ord: u32 = 0;
            for (row[0..cov]) |earlier| {
                if (earlier.source == layer.source and earlier.face == layer.face and (earlier.facing < 0) == back) ord += 1;
            }
            self_ordinals[base + cov] = ord;
            if (ord > 0) try multi_layer.put(s, .{ .source = layer.source, .face = layer.face, .back = back }, {});
        }
    }

    const parent = try s.alloc(u32, total_layers);
    for (parent, 0..) |*p, i| p.* = @intCast(i);
    for (0..drawn.arcs.arcs.len) |k| {
        const cl = cells.left[k];
        const cr = cells.right[k];
        if (cl == cr) continue;
        const left = cells.layers.row(cl);
        const right = cells.layers.row(cr);
        const l_base = cells.layers.offsets[cl];
        const r_base = cells.layers.offsets[cr];
        for (0..@min(left.len, right.len)) |cov| {
            const ll = left[cov];
            const rl = right[cov];
            const l_back = ll.facing < 0;
            const r_back = rl.facing < 0;
            if (ll.source != rl.source or ll.face != rl.face or l_back != r_back) continue;
            const l_ord = self_ordinals[l_base + cov];
            if (l_ord != self_ordinals[r_base + cov]) continue;
            if (l_ord > 0 and isSheetBarrier(drawn, k, ll.source, ll.face, l_back)) continue;
            ufUnite(parent, @intCast(l_base + cov), @intCast(r_base + cov));
        }
    }

    const CompMeta = struct {
        key: SheetKey,
        first: usize,
        seed_count: usize = 0,
        seed_cursor: usize = 0,
    };
    const no_comp = std.math.maxInt(u32);
    const root_to_comp = try s.alloc(u32, total_layers);
    @memset(root_to_comp, no_comp);
    const comp_of = try s.alloc(u32, total_layers);
    var comps: std.ArrayList(CompMeta) = .empty;
    for (0..cell_count) |ci| {
        const base = cells.layers.offsets[ci];
        const row = cells.layers.row(ci);
        for (row, 0..) |layer, cov| {
            const flat = base + cov;
            const root = ufFind(parent, @intCast(flat));
            var cid = root_to_comp[root];
            if (cid == no_comp) {
                cid = @intCast(comps.items.len);
                root_to_comp[root] = cid;
                try comps.append(s, .{
                    .key = .{
                        .covering = cov,
                        .source = layer.source,
                        .face = layer.face,
                        .back = layer.facing < 0,
                        .self_ordinal = self_ordinals[flat],
                    },
                    .first = flat,
                });
            }
            comp_of[flat] = cid;
            if (self_ordinals[flat] > 0) comps.items[cid].seed_count += 1;
        }
    }

    var bounding: Bounding(u32) = .{};
    for (0..drawn.arcs.arcs.len) |k| {
        const cl = cells.left[k];
        const cr = cells.right[k];
        const left = cells.layers.row(cl);
        const right = cells.layers.row(cr);
        const l_base = cells.layers.offsets[cl];
        const r_base = cells.layers.offsets[cr];
        for (0..@max(left.len, right.len)) |cov| {
            try bounding.between(
                s,
                k,
                if (cov < left.len) comp_of[l_base + cov] else null,
                if (cov < right.len) comp_of[r_base + cov] else null,
            );
        }
    }

    const active = bounding.arcs.keys();
    if (active.len == 0) return .{ .parts = &.{}, .sets = .{}, .seeds = &.{} };
    const order = try s.alloc(usize, active.len);
    for (order, 0..) |*o, i| o.* = i;
    const SortCtx = struct { active: []const u32, comps: []const CompMeta };
    std.mem.sort(usize, order, SortCtx{ .active = active, .comps = comps.items }, struct {
        fn less(ctx: SortCtx, a: usize, b: usize) bool {
            const ca = ctx.comps[ctx.active[a]];
            const cb = ctx.comps[ctx.active[b]];
            if (!std.meta.eql(ca.key, cb.key)) return sheetKeyBefore(ca.key, cb.key);
            return ca.first < cb.first;
        }
    }.less);

    var total_seeds: usize = 0;
    const parts = try s.alloc(SheetPart, order.len);
    var sets: Sets = .{};
    for (order, parts) |slot, *part| {
        const cid = active[slot];
        const meta = &comps.items[cid];
        _ = try sets.add(s, bounding.arcs.values()[slot].items);
        const start = total_seeds;
        meta.seed_cursor = start;
        total_seeds += meta.seed_count;
        const single = !multi_layer.contains(.{ .source = meta.key.source, .face = meta.key.face, .back = meta.key.back });
        part.* = .{
            .key = meta.key,
            .single_layer = single,
            .seed_start = start,
            .seed_count = meta.seed_count,
        };
    }

    const seeds = try s.alloc(g.Point, total_seeds);
    if (total_seeds > 0) {
        for (0..cell_count) |ci| {
            const base = cells.layers.offsets[ci];
            const row = cells.layers.row(ci);
            for (row, 0..) |layer, cov| {
                const flat = base + cov;
                if (self_ordinals[flat] == 0) continue;
                const cid = comp_of[flat];
                if (bounding.arcs.getIndex(cid) == null) continue;
                const meta = &comps.items[cid];
                seeds[meta.seed_cursor] = .{ .x = layer.u, .y = layer.v };
                meta.seed_cursor += 1;
            }
        }
    }
    return .{ .parts = parts, .sets = sets, .seeds = seeds };
}
