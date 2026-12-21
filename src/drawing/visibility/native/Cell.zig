//! Local arrangement of domain constraints and differences of heights.
//! Every appearance of a support shares one sign, including opposite
//! uses by adjacent bands. Sources survive until the face labels are known.
const std = @import("std");
const g = @import("../../geometry.zig");
const Ribbon = @import("../../pen/Ribbon.zig");
const Visibility = @import("../../Visibility.zig");
const B = @import("../../algebra.zig").Bounds;
const Chart = @import("Chart.zig");
const Joint = @import("Joint.zig");
const Field = Chart.Field;
const Vec = Chart.Vec;
const Cell = @This();
const Allocator = std.mem.Allocator;

const Cut = @import("Cut.zig");
const Level = Cut.Level;
pub const Support = Cut.Support;

// +/-1 are constants. The sign on all other literals gives the
// orientation of a shared support in this material's domain.
pub const Literal = i32;
const Term = @import("Term.zig");
const Comparison = @import("Comparison.zig");
const Domain = @import("Domain.zig");

const Rule = struct { over: usize, under: usize, condition: Literal };

a: Allocator,
ctx: *Chart.Context,
policy: Visibility.Policy,
projection: Vec = undefined,
views: std.ArrayList(Chart.View) = .empty,
cuts: std.ArrayList(Cut) = .empty,
levels: std.ArrayList(Level) = .empty,
/// One local slot per independent sign in a word. Further rows
/// (including aliases) share the growing buffer across cells.
initial_levels: [patterns.len]Level = undefined,
match: ?@import("locus.zig").Match = null,
correspondence: @import("correspondence.zig").Cache = .empty,
terms: std.ArrayList(Term) = .empty,
rules: std.ArrayList(Rule) = .empty,
inks: usize = 0,
/// Only a clip needs an independent witness that the original
/// stroke has some surviving ink. Shared by all cells of a solve.
stencil: ?@import("Stencil.zig") = null,

pub fn deinit(self: *Cell) void {
    self.correspondence.deinit(self.a);
    if (self.stencil) |*s| s.deinit(self.a);
    self.views.deinit(self.a);
    self.cuts.deinit(self.a);
    if (self.levels.items.ptr != &self.initial_levels) self.levels.deinit(self.a);
    self.terms.deinit(self.a);
    self.rules.deinit(self.a);
}

fn lateralField(self: *const Cell, index: u32, p: Vec, comptime query: Chart.View.Query) !Field {
    const s = &self.levels.items[index];
    const u = (try self.views.items[s.view].sample(self.ctx, p, false, query)).lateral;
    return .{ .value = u.value.sub(B.point(s.limit)), .gradient = u.gradient };
}

fn material(self: *const Cell, t: Term, p: Vec, comptime query: Chart.View.Query, interior: bool) !Chart.View.Sample {
    const v = &self.views.items[t.view];
    if (query == .differential and interior) return v.sample(self.ctx, p, true, .interior);
    return v.sample(self.ctx, p, true, query);
}

fn depthField(self: *const Cell, pair: Comparison.Rows, p: Vec, comptime query: Chart.View.Query) !Field {
    const a = self.terms.items[pair.over];
    const b = self.terms.items[pair.under];
    const x = try self.material(a, p, query, pair.interior[0]);
    const y = try self.material(b, p, query, pair.interior[1]);
    return a.difference(self.views.items[a.view].clearance(x.lateral, true), x.height, y.height);
}

fn restrictedField(self: *const Cell, cut: *const Cut, p: Vec, comptime query: Chart.View.Query) !Field {
    var parts = Cut.pieces(cut.support, self, p);
    var result: ?Field = null;
    while (try parts.next()) |piece| {
        var f = switch (piece.support) {
            .lateral => |s| try self.lateralField(s, piece.domain, query),
            .depth => |s| try self.depthField(s, piece.domain, query),
        };
        if (piece.flip) f = f.neg();
        result = if (result) |prev| prev.hull(f) else f;
    }
    return result orelse error.Refine;
}

pub fn fieldAt(self: *const Cell, id: usize, p: Vec, comptime query: Chart.View.Query) !Field {
    const cut = &self.cuts.items[id];
    const f: Field = if (cut.divided(self)) try self.restrictedField(cut, p, query) else switch (cut.support) {
        .uncertain => return error.Refine,
        .fold => |i| try self.views.items[i].domain.fold.field(self.ctx, p),
        .section => |plane| plane.field(p),
        .lateral => |s| try self.lateralField(s, p, query),
        .depth => |s| try self.depthField(s.rows(), p, query),
    };
    if (!f.value.finite()) return error.Refine;
    return f;
}

pub fn offset(self: *const Cell, index: u32, center: g.Point) !?Joint {
    const s = &self.levels.items[index];
    const v = &self.views.items[s.view];
    if (v.motion() == null) return null;
    return try Joint.init(self.ctx, v, .{ .lateral = s.limit }, center) orelse error.Refine;
}

pub fn depthJoint(self: *const Cell, pair: Comparison.Rows, center: g.Point) !Joint {
    const views = self.views.items;
    const a = self.terms.items[pair.over];
    const b = self.terms.items[pair.under];
    return try Joint.init(self.ctx, &views[a.view], .{ .depth = .{
        .law = a.law(),
        .under = &views[b.view],
        .interior = pair.interior,
    } }, center) orelse error.Refine;
}

/// Grants and bands are resolved before constructing a depth pair.
/// Domain gates still decide which parts of the equation are visible.
pub fn joint(self: *const Cell, id: usize, center: g.Point) !?Joint {
    const views = self.views.items;
    if (self.cuts.items[id].divided(self)) return null;
    switch (self.cuts.items[id].support) {
        .fold => |i| return try Joint.init(self.ctx, &views[i], .fold, center) orelse error.Refine,
        .lateral => |s| return self.offset(s, center),
        .depth => |s| return try self.depthJoint(s.rows(), center),
        else => return null,
    }
}

pub fn add(self: *Cell, support: Support, field: Field) !Literal {
    if (!field.value.finite()) return error.Refine;
    if (field.value.low > 0) return 1;
    if (field.value.high < 0) return -1;
    if (support == .section) {
        const p = support.section;
        try self.ctx.debit(self.cuts.items.len);
        for (self.cuts.items, 0..) |*prev, i| {
            if (prev.support != .section or !p.sameLine(prev.support.section.*)) continue;
            const ref: Literal = @intCast(i + 2);
            return if (p.normal.dot(prev.support.section.normal) > 0) ref else -ref;
        }
    }
    if (self.cuts.items.len >= std.math.maxInt(Literal) - 1) return error.GeometryWorkLimit;
    try self.cuts.append(self.a, .{ .support = support, .enclosure = field });
    return @intCast(self.cuts.items.len + 1);
}

fn order(self: *Cell, over: usize, under: usize) !Literal {
    const x = self.terms.items[over];
    const y = self.terms.items[under];
    // No open sector can satisfy complementary section literals.
    if (Domain.disjoint(x.sections(), y.sections())) return -1;
    const a = &self.views.items[x.view];
    const b = &self.views.items[y.view];
    const p = a.height.value;
    const q = b.height.value;
    if (x.source.band == .ink) {
        if (p.low == p.high and q.low == q.high and p.low == q.low)
            return if (x.source.winsTie(y.source)) 1 else -1;
    } else {
        if ((x.view == y.view and !a.chart.uncertain) or p.high <= q.low) return -1;
    }
    const difference = x.difference(a.clearance(a.lateral, true), a.height, b.height);
    if (a.chart.uncertain or b.chart.uncertain) return self.add(.uncertain, difference);
    if (x.source.band == .ink and difference.value.contains(0) and !difference.graph()) {
        if (try @import("implicit.zig").constantOrder(self, x.view, y.view)) |ord| {
            return if (ord == .gt or (ord == .eq and x.source.winsTie(y.source))) 1 else -1;
        }
    }
    return Comparison.add(self, over, under, difference);
}

pub fn build(self: *Cell, xy: g.BBox, seeds: []const Chart) !void {
    self.cuts.clearRetainingCapacity();
    self.views.clearRetainingCapacity();
    if (self.levels.capacity == 0) self.levels = .initBuffer(&self.initial_levels);
    self.levels.clearRetainingCapacity();
    self.terms.clearRetainingCapacity();
    self.rules.clearRetainingCapacity();
    self.projection = Chart.box(xy);
    const p = self.projection;
    {
        // Partial candidate lists must never reach either child.
        errdefer self.views.clearRetainingCapacity();
        for (seeds) |seed| try seed.collect(self.ctx, self.a, &self.views, p);
    }
    if (self.stencil) |*s| {
        s.targets.clearRetainingCapacity();
        self.inks = 0;
        if (try s.irrelevant(self)) return;
    }
    // No view is moved or appended after collection. Section cuts
    // reference the gates in this cell until its next build.
    var lowest = std.math.inf(f64);
    for (self.views.items, 0..) |*v, i| {
        const tile = (try self.ctx.ribbon.tile(v.chart.patch, .ink)).?;
        const ink = try Term.project(self, i, tile, null) orelse continue;
        try self.terms.append(self.a, ink);
        lowest = @min(lowest, v.height.value.low);
    }
    self.inks = self.terms.items.len;
    if (self.inks == 0) return;
    // Authorizations are specific to the target material. Apply
    // them before any reduction to local ink winners.
    try self.clearance(lowest);
    const front = self.policy.mode == .front and self.inks > 1;
    try Level.publish(self);
    var kept: usize = 0;
    for (self.rules.items) |rule| {
        const condition = try self.order(rule.over, rule.under);
        if (condition == -1) continue;
        self.rules.items[kept] = .{ .over = rule.over, .under = rule.under, .condition = condition };
        kept += 1;
    }
    self.rules.shrinkRetainingCapacity(kept);
    if (!front and self.cuts.items.len == 0) return;
    if (self.cuts.items.len <= patterns.len) {
        for (self.cuts.items, 0..) |*cut, i| cut.positive = patterns[i];
        try self.label();
    } else if (front) {
        for (self.terms.items[0..self.inks]) |*t| t.visible = all;
    }
    if (front) try self.merge(0, self.inks);
    try self.prune(all);
}

fn clearance(self: *Cell, lowest: f64) !void {
    if (self.policy.grants) |grants| if (grants.len == 0) return;
    if (self.views.items.len == 1 and !self.views.items[0].chart.uncertain) return;
    var next: usize = 0;
    const r = self.ctx.ribbon;
    for (self.views.items, 0..) |*v, i| {
        const patch = r.patches[v.chart.patch];
        const width = patch.width(r);
        if (width.radius == width.outer) continue;
        const high = v.height.value.sub(B.point(width.radius).divPositive(B.point(width.outer))).high;
        if (high <= lowest) continue;
        const sides = [_]Ribbon.Band{ .negative_halo, .positive_halo };
        var bands: [sides.len]Ribbon.Tile = undefined;
        var count: usize = 0;
        for (sides) |side| {
            const tile = try r.tile(v.chart.patch, side) orelse continue;
            if (Chart.intersect(v.lateral.value, tile.u) == null) continue;
            bands[count] = tile;
            count += 1;
        }
        if (count == 0) continue;
        while (next < self.inks and self.terms.items[next].view < i) next += 1;
        var faces: ?Domain.Guards = if (next < self.inks and self.terms.items[next].view == i) self.terms.items[next].sections().* else null;
        // Grants name a path and optionally a patch. Authorize each
        // pair once, then keep each participating side's own law.
        const src: Visibility.Source = .{ .patch = v.chart.patch, .path = patch.path, .band = bands[0].band };
        const first = self.terms.items.len;
        for (0..self.inks) |j| {
            try self.ctx.debit(1);
            const target = self.terms.items[j];
            if ((i == target.view and !v.chart.uncertain) or high <= self.views.items[target.view].height.value.low) continue;
            if (!try self.policy.allows(src, target.source, &self.ctx.remaining)) continue;
            if (self.terms.items.len == first) {
                for (bands[0..count]) |tile| {
                    const term = try Term.project(self, i, tile, faces) orelse continue;
                    faces = term.sections().*;
                    try self.terms.append(self.a, term);
                }
                if (self.terms.items.len == first) break;
            }
            for (first..self.terms.items.len) |k| {
                try self.rules.append(self.a, .{ .over = k, .under = j, .condition = 1 });
            }
        }
    }
}

const all = std.math.maxInt(u64);

fn testSign(self: *const Cell, lit: Literal, comptime cube: bool) u64 {
    const yes = if (@abs(lit) == 1) all else if (cube) patterns[@abs(lit) - 2] else self.cuts.items[@abs(lit) - 2].positive;
    return if (lit > 0) yes else ~yes;
}

pub fn presence(self: *const Cell, gates: [4]Literal, comptime cube: bool) u64 {
    var bits: u64 = all;
    for (gates) |gate| bits &= self.testSign(gate, cube);
    return bits;
}

/// Every bit represents one assignment (during construction) or one
/// actual sector. A halo only competes against an authorized target.
fn apply(self: *Cell, rule: Rule) void {
    const x = &self.terms.items[rule.over];
    const y = &self.terms.items[rule.under];
    const above = self.testSign(rule.condition, false);
    const hide = x.visible & above;
    if (self.stencil) |*s| {
        s.targets.items[rule.under].erased |= hide;
        if (rule.over < self.inks) s.targets.items[rule.over].erased |= y.visible & ~above;
    }
    y.visible &= ~hide;
    if (rule.over < self.inks) x.visible &= ~(y.visible & ~above);
}

/// Merge two local upper envelopes in postorder. Each child retains
/// the original terms which can still win in at least one sector.
/// Keep distinct preimages of one path: a third material may lie
/// between them. A loser discarded here cannot beat a later winner
/// by transitivity of the order on surviving ink.
fn merge(self: *Cell, lo: usize, hi: usize) !void {
    if (hi - lo <= 1) return;
    const mid = lo + (hi - lo) / 2;
    try self.merge(lo, mid);
    try self.merge(mid, hi);
    try self.ctx.debit(hi - mid);
    for (mid..hi) |i| {
        const x = &self.terms.items[i];
        if (self.stencil == null and x.visible == 0) continue;
        for (lo..mid) |j| {
            try self.ctx.debit(1);
            const y = &self.terms.items[j];
            if (x.source.path == y.source.path) continue;
            // A clip extends the domain of targets only. An expanded
            // target never participates as a source of occlusion.
            if (if (self.stencil == null) x.visible & y.visible == 0 else x.visible | y.visible == 0) continue;
            const rule = Rule{ .over = i, .under = j, .condition = try self.order(i, j) };
            try self.rules.append(self.a, rule);
            // A new variable repeats the old truth table on both
            // halves. Once it no longer fits, freeze the masks as
            // conservative supersets and replay all remaining rules.
            if (self.cuts.items.len <= patterns.len) {
                if (@abs(rule.condition) > 1) {
                    const k = @abs(rule.condition) - 2;
                    self.cuts.items[k].positive = patterns[k];
                }
                self.apply(rule);
                if (self.stencil == null and x.visible == 0) break;
            }
        }
    }
}

pub fn label(self: *Cell) !void {
    try self.ctx.debit(self.terms.items.len + self.rules.items.len);
    if (self.stencil) |*s| for (s.targets.items) |*t| {
        t.erased = 0;
    };
    for (self.terms.items) |*term| term.visible = self.presence(term.gates, false);
    for (self.rules.items) |rule| self.apply(rule);
}

pub fn coverage(self: *const Cell, path: u32) u64 {
    var bits: u64 = 0;
    for (self.terms.items[0..self.inks]) |*t| {
        if (t.source.path == path) bits |= t.visible;
    }
    return bits;
}

pub fn output(self: *const Cell, path: u32) u64 {
    const visible = self.coverage(path);
    return if (self.stencil) |*s| s.removed(self, path, visible, false) else visible;
}

pub const patterns = [_]u64{ 0xaaaaaaaaaaaaaaaa, 0xcccccccccccccccc, 0xf0f0f0f0f0f0f0f0, 0xff00ff00ff00ff00, 0xffff0000ffff0000, 0xffffffff00000000 };

/// Evaluate every assignment simultaneously when the local truth table
/// fits one word. An irrelevant bit cannot affect any path in any sector,
/// on its admissible assignments. Larger cells retain every constraint.
fn prune(self: *Cell, possible: u64) !void {
    if (self.cuts.items.len == 0 or self.cuts.items.len > patterns.len) return;
    // Before tracing, ink signs still hold their complete truth tables.
    // A domain gate cannot change the order of the same height fields.
    // Test it only on acyclic orders. Test ink signs themselves on the
    // full cube so mutually dependent comparisons cannot erase each other.
    const orders = if (possible == all) try Comparison.orderMask(self, patterns.len) else all;
    // Each output has one truth table. Compute its Boolean
    // differences for all remaining variables in the same pass.
    var pending: usize = 0;
    var pairs: [patterns.len]u64 = undefined;
    for (self.cuts.items, 0..) |*cut, i| {
        if (!cut.active) continue;
        cut.active = false;
        const stride: u6 = @intCast(@as(usize, 1) << @intCast(i));
        const ink = cut.support == .depth and cut.support.depth.over < self.inks;
        pairs[i] = possible & (possible >> stride) & ~patterns[i] & (if (ink) all else orders);
        if (pairs[i] != 0) pending |= stride;
        if (possible == all) cut.positive = 0;
    }
    var previous: ?u32 = null;
    for (self.terms.items[0..self.inks]) |*term| {
        if (pending == 0) break;
        const path = term.source.path;
        if (previous == path) continue;
        previous = path;
        try self.ctx.debit(self.inks + @popCount(pending));
        var bits = self.coverage(path);
        var hidden: u64 = 0;
        if (self.stencil) |*s| {
            try self.ctx.debit(self.inks);
            hidden = s.removed(self, path, bits, true);
            if (s.witnessed(path)) bits = 0;
        }
        var scan = pending;
        while (scan != 0) : (scan &= scan - 1) {
            const i = @ctz(scan);
            const stride: u6 = @intCast(@as(usize, 1) << @intCast(i));
            const change = (bits ^ (bits >> stride)) | (hidden ^ (hidden >> stride));
            if (change & pairs[i] != 0) {
                self.cuts.items[i].active = true;
                pending &= ~@as(usize, stride);
            }
        }
    }
}

/// Before sector labeling the original path truth tables are still
/// live. A graph with no exits and a strict derivative is constant
/// in sign. Restrict the assignments and retire every gate whose
/// two signs now give identical path labels, even if already traced.
pub fn fix(self: *Cell, i: usize, possible: *u64) !void {
    if (self.cuts.items.len > patterns.len or self.cuts.items.len == 1) return;
    const mask = patterns[i];
    possible.* &= if (self.cuts.items[i].positive != 0) mask else ~mask;
    try self.prune(possible.*);
}
