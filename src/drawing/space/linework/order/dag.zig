//! Two-tier hard/soft DAG builder and min-heap Kahn solver for `order.zig`.
//!
//! 1. Hard edges capture strict 3D depth separation (d_a + tol < d_b) at
//!    coincident arcs and shared 2D arrangement vertices.
//! 2. Once the hard graph is acyclic, each chain receives its longest-path
//!    `hard_rank`. Soft equal-depth tie-break edges (`source` descending, so
//!    earlier input shapes paint in front) are admitted iff both endpoints share
//!    the same `hard_rank`, guaranteeing every edge in HARD ∪ SOFT strictly
//!    increases `(hard_rank, -source)` (acyclic by construction).
const std = @import("std");
const order = @import("../order.zig");
const Chain = order.Chain;
const confusion = order.confusion;
const none_id = order.none_id;

pub const PassResult = struct { emitted: []usize, remaining: []usize };

pub const Scratch = struct {
    entries: std.ArrayList(KeyEntry) = .empty,
    ends: std.ArrayList(usize) = .empty,
};

const KeyEntry = struct {
    key: usize,
    chain: usize,
    depth: f64,
    tolerance: f64,
    source: usize,
    piece_idx: usize = 0,
};

const SoftGroup = struct { start: usize, end: usize };
const Edge = struct { from: usize, to: usize };

const Graph = struct {
    n: usize,
    barriers: usize = 0,
    edges: std.ArrayList(Edge) = .empty,

    fn chainBarriers(self: *Graph, allocator: std.mem.Allocator, entries: []const KeyEntry, ends: []const usize) !void {
        if (ends.len < 2) return;
        var prev_s: usize = 0;
        for (0..ends.len - 1) |g| {
            const prev_e = ends[g];
            const next_e = ends[g + 1];
            const b = self.n + self.barriers;
            self.barriers += 1;
            for (entries[prev_s..prev_e]) |e| try self.edges.append(allocator, .{ .from = e.chain, .to = b });
            for (entries[prev_e..next_e]) |e| try self.edges.append(allocator, .{ .from = b, .to = e.chain });
            prev_s = prev_e;
        }
    }
};

fn chainLess(chains: []const Chain, a: usize, b: usize) bool {
    const ca = chains[a];
    const cb = chains[b];
    if (ca.rep_depth != cb.rep_depth) return ca.rep_depth < cb.rep_depth;
    if (ca.source != cb.source) return ca.source > cb.source;
    if (ca.tool != cb.tool) return ca.tool < cb.tool;
    if (ca.first != cb.first) return ca.first < cb.first;
    return a < b;
}

const MinHeap = struct {
    items: std.ArrayList(usize) = .empty,

    fn push(self: *MinHeap, allocator: std.mem.Allocator, chains: []const Chain, val: usize) !void {
        try self.items.append(allocator, val);
        var i = self.items.items.len - 1;
        while (i > 0) {
            const p = (i - 1) / 2;
            if (!chainLess(chains, self.items.items[i], self.items.items[p])) break;
            std.mem.swap(usize, &self.items.items[i], &self.items.items[p]);
            i = p;
        }
    }

    fn pop(self: *MinHeap, chains: []const Chain) ?usize {
        if (self.items.items.len == 0) return null;
        const top = self.items.items[0];
        const last = self.items.pop().?;
        if (self.items.items.len > 0) {
            self.items.items[0] = last;
            var i: usize = 0;
            const n = self.items.items.len;
            while (true) {
                const l = 2 * i + 1;
                const r = l + 1;
                var best = i;
                if (l < n and chainLess(chains, self.items.items[l], self.items.items[best])) best = l;
                if (r < n and chainLess(chains, self.items.items[r], self.items.items[best])) best = r;
                if (best == i) break;
                std.mem.swap(usize, &self.items.items[i], &self.items.items[best]);
                i = best;
            }
        }
        return top;
    }
};

fn keyChainLess(_: void, a: KeyEntry, b: KeyEntry) bool {
    return if (a.key != b.key) a.key < b.key else a.chain < b.chain;
}

fn depthLess(_: void, a: KeyEntry, b: KeyEntry) bool {
    if (a.depth != b.depth) return a.depth < b.depth;
    if (a.source != b.source) return a.source > b.source;
    return a.chain < b.chain;
}

fn hasDistinctSource(slice: []const KeyEntry) bool {
    for (slice[1..]) |e| if (e.source != slice[0].source) return true;
    return false;
}

fn isCoincident3D(chains: []const Chain, slice: []const KeyEntry, max_t: f64) bool {
    const p0 = chains[slice[0].chain].pieces[slice[0].piece_idx];
    var lo_min = @min(p0.first_depth, p0.last_depth);
    var lo_max = lo_min;
    var hi_min = @max(p0.first_depth, p0.last_depth);
    var hi_max = hi_min;
    for (slice[1..]) |ent| {
        const pe = chains[ent.chain].pieces[ent.piece_idx];
        const lo = @min(pe.first_depth, pe.last_depth);
        const hi = @max(pe.first_depth, pe.last_depth);
        lo_min = @min(lo_min, lo);
        lo_max = @max(lo_max, lo);
        hi_min = @min(hi_min, hi);
        hi_max = @max(hi_max, hi);
    }
    const span_tol = 2.0 * max_t + confusion;
    return lo_max - lo_min <= span_tol and hi_max - hi_min <= span_tol;
}

/// When two chains run coincident along the same 2D arc and cross in 3D depth
/// inside that stretch (e.g., a curve grazing a silhouette fold across its
/// visibility transition), record the arc index so its stretch-entry endpoints
/// use the stretch's own depth half-span rather than contradicting `mid_depth`.
fn arcCrossesInDepth(chains: []const Chain, group: []const KeyEntry) bool {
    var min_lo: f64 = std.math.inf(f64);
    var max_hi: f64 = -std.math.inf(f64);
    for (group, 0..) |ea, i| {
        const pa = chains[ea.chain].pieces[ea.piece_idx];
        const a_lo = @min(pa.first_depth, pa.last_depth);
        const a_hi = @max(pa.first_depth, pa.last_depth);
        if (i > 0 and a_lo < max_hi and a_hi > min_lo) {
            for (group[0..i]) |eb| {
                const pb = chains[eb.chain].pieces[eb.piece_idx];
                const tol = pa.tolerance + pb.tolerance + confusion;
                const d_lo = @min(pa.first_depth, pa.last_depth) - @min(pb.first_depth, pb.last_depth);
                const d_hi = @max(pa.first_depth, pa.last_depth) - @max(pb.first_depth, pb.last_depth);
                if ((d_lo < -tol and d_hi > tol) or (d_lo > tol and d_hi < -tol)) return true;
                const b_lo = @min(pb.first_depth, pb.last_depth);
                const b_hi = @max(pb.first_depth, pb.last_depth);
                if ((a_lo < b_lo - tol and a_hi > b_hi + tol) or (b_lo < a_lo - tol and b_hi > a_hi + tol)) return true;
            }
        }
        min_lo = @min(min_lo, a_lo);
        max_hi = @max(max_hi, a_hi);
    }
    return false;
}

fn collectConstraints(
    allocator: std.mem.Allocator,
    graph: *Graph,
    chains: []const Chain,
    entries: []KeyEntry,
    check_arc_3d: bool,
    ends: *std.ArrayList(usize),
    soft_buf: *std.ArrayList(KeyEntry),
    soft_groups: *std.ArrayList(SoftGroup),
    crossing_arcs: ?*std.AutoHashMapUnmanaged(usize, void),
) !void {
    if (entries.len < 2) return;
    std.mem.sort(KeyEntry, entries, {}, keyChainLess);

    var b_start: usize = 0;
    while (b_start < entries.len) {
        var b_end = b_start + 1;
        while (b_end < entries.len and entries[b_end].key == entries[b_start].key) : (b_end += 1) {}
        if (b_end - b_start >= 2) {
            const raw = entries[b_start..b_end];
            var unique: usize = 1;
            for (raw[1..]) |e| if (e.chain != raw[unique - 1].chain) {
                raw[unique] = e;
                unique += 1;
            };
            const group = raw[0..unique];
            if (group.len >= 2) {
                if (crossing_arcs) |set| if (arcCrossesInDepth(chains, group)) {
                    try set.put(allocator, group[0].key, {});
                };
                std.mem.sort(KeyEntry, group, {}, depthLess);
                ends.clearRetainingCapacity();
                var s: usize = 0;
                while (s < group.len) {
                    var max_d = group[s].depth;
                    var max_t = group[s].tolerance;
                    var e = s + 1;
                    while (e < group.len and group[e].depth <= max_d + max_t + group[e].tolerance + confusion) : (e += 1) {
                        if (group[e].depth > max_d) max_d = group[e].depth;
                        if (group[e].tolerance > max_t) max_t = group[e].tolerance;
                    }
                    try ends.append(allocator, e);
                    if (e - s >= 2 and hasDistinctSource(group[s..e]) and (!check_arc_3d or isCoincident3D(chains, group[s..e], max_t))) {
                        const gs = soft_buf.items.len;
                        try soft_buf.appendSlice(allocator, group[s..e]);
                        try soft_groups.append(allocator, .{ .start = gs, .end = soft_buf.items.len });
                    }
                    s = e;
                }
                try graph.chainBarriers(allocator, group, ends.items);
            }
        }
        b_start = b_end;
    }
}

pub fn resolvePass(
    allocator: std.mem.Allocator,
    chains: []const Chain,
    scratch: *Scratch,
    force_break: bool,
) !PassResult {
    const n = chains.len;
    var graph: Graph = .{ .n = n };
    var soft_buf: std.ArrayList(KeyEntry) = .empty;
    var soft_groups: std.ArrayList(SoftGroup) = .empty;
    var crossing_arcs: std.AutoHashMapUnmanaged(usize, void) = .empty;

    scratch.entries.clearRetainingCapacity();
    for (chains, 0..) |ch, ci| for (ch.pieces, 0..) |p, pi| if (p.arc != none_id) {
        const arc_tol = @max(p.tolerance, @min(p.first_tol, p.last_tol));
        try scratch.entries.append(allocator, .{ .key = p.arc, .chain = ci, .depth = p.mid_depth, .tolerance = arc_tol, .source = ch.source, .piece_idx = pi });
    };
    try collectConstraints(allocator, &graph, chains, scratch.entries.items, true, &scratch.ends, &soft_buf, &soft_groups, &crossing_arcs);

    scratch.entries.clearRetainingCapacity();
    for (chains, 0..) |ch, ci| for (ch.pieces, 0..) |p, pi| {
        const arc_cross = crossing_arcs.contains(p.arc);
        const ft = if (arc_cross) @max(p.first_tol, @abs(p.mid_depth - p.first_depth)) else p.first_tol;
        const lt = if (arc_cross) @max(p.last_tol, @abs(p.last_depth - p.mid_depth)) else p.last_tol;
        if (p.first_vertex != none_id and (pi == 0 or p.first_vertex != ch.pieces[pi - 1].last_vertex)) {
            const d = if (p.last_vertex == p.first_vertex) 0.5 * (p.first_depth + p.last_depth) else p.first_depth;
            const t = if (p.last_vertex == p.first_vertex) @max(ft, lt) else ft;
            try scratch.entries.append(allocator, .{ .key = p.first_vertex, .chain = ci, .depth = d, .tolerance = t, .source = ch.source });
        }
        if (p.last_vertex != none_id and p.last_vertex != p.first_vertex)
            try scratch.entries.append(allocator, .{ .key = p.last_vertex, .chain = ci, .depth = p.last_depth, .tolerance = lt, .source = ch.source });
    };
    try collectConstraints(allocator, &graph, chains, scratch.entries.items, false, &scratch.ends, &soft_buf, &soft_groups, null);

    if (graph.edges.items.len == 0 and soft_groups.items.len == 0) {
        return .{ .emitted = try sortByDepth(allocator, chains), .remaining = &.{} };
    }

    const hard_rank = try allocator.alloc(usize, n);
    @memset(hard_rank, 0);
    if (graph.edges.items.len > 0) {
        const hard_res = try runKahn(allocator, chains, &graph, hard_rank, force_break);
        if (hard_res.remaining.len > 0 or soft_groups.items.len == 0) return hard_res;
    }

    for (soft_groups.items) |sg| {
        const grp = soft_buf.items[sg.start..sg.end];
        std.mem.sort(KeyEntry, grp, hard_rank, struct {
            fn less(ranks: []const usize, a: KeyEntry, b: KeyEntry) bool {
                if (ranks[a.chain] != ranks[b.chain]) return ranks[a.chain] < ranks[b.chain];
                if (a.source != b.source) return a.source > b.source;
                return a.chain < b.chain;
            }
        }.less);
        var rs: usize = 0;
        while (rs < grp.len) {
            var re = rs + 1;
            while (re < grp.len and hard_rank[grp[re].chain] == hard_rank[grp[rs].chain]) : (re += 1) {}
            if (re - rs >= 2 and hasDistinctSource(grp[rs..re])) {
                scratch.ends.clearRetainingCapacity();
                var gs = rs;
                while (gs < re) {
                    var ge = gs + 1;
                    while (ge < re and grp[ge].source == grp[gs].source) : (ge += 1) {}
                    try scratch.ends.append(allocator, ge - rs);
                    gs = ge;
                }
                try graph.chainBarriers(allocator, grp[rs..re], scratch.ends.items);
            }
            rs = re;
        }
    }
    if (graph.edges.items.len == 0) {
        return .{ .emitted = try sortByDepth(allocator, chains), .remaining = &.{} };
    }
    return runKahn(allocator, chains, &graph, null, true);
}

fn sortByDepth(allocator: std.mem.Allocator, chains: []const Chain) ![]usize {
    const out = try allocator.alloc(usize, chains.len);
    for (out, 0..) |*slot, i| slot.* = i;
    std.mem.sort(usize, out, chains, chainLess);
    return out;
}

fn runKahn(
    allocator: std.mem.Allocator,
    chains: []const Chain,
    graph: *const Graph,
    out_rank: ?[]usize,
    force_break: bool,
) !PassResult {
    const n = chains.len;
    const total_nodes = n + graph.barriers;
    const indegree = try allocator.alloc(usize, total_nodes);
    @memset(indegree, 0);
    const out_counts = try allocator.alloc(usize, total_nodes);
    @memset(out_counts, 0);
    for (graph.edges.items) |e| {
        out_counts[e.from] += 1;
        indegree[e.to] += 1;
    }
    const adj_offsets = try allocator.alloc(usize, total_nodes + 1);
    var adj_total: usize = 0;
    for (out_counts, 0..) |cnt, u| {
        adj_offsets[u] = adj_total;
        adj_total += cnt;
    }
    adj_offsets[total_nodes] = adj_total;
    const adj_cur = try allocator.dupe(usize, adj_offsets[0..total_nodes]);
    const adj = try allocator.alloc(usize, adj_total);
    for (graph.edges.items) |e| {
        adj[adj_cur[e.from]] = e.to;
        adj_cur[e.from] += 1;
    }

    const barrier_rank = try allocator.alloc(usize, if (out_rank != null) graph.barriers else 0);
    @memset(barrier_rank, 0);

    const done = try allocator.alloc(bool, n);
    @memset(done, false);
    var heap: MinHeap = .{};
    for (0..n) |i| if (indegree[i] == 0) try heap.push(allocator, chains, i);

    var emitted: std.ArrayList(usize) = .empty;
    try emitted.ensureTotalCapacity(allocator, n);

    while (true) {
        while (heap.pop(chains)) |u| {
            if (done[u]) continue;
            done[u] = true;
            try emitted.append(allocator, u);
            for (adj[adj_offsets[u]..adj_offsets[u + 1]]) |v| {
                if (out_rank) |ranks| {
                    if (v < n) ranks[v] = @max(ranks[v], ranks[u] + 1) else barrier_rank[v - n] = @max(barrier_rank[v - n], ranks[u]);
                }
                indegree[v] -= 1;
                if (indegree[v] != 0) continue;
                if (v < n) {
                    if (!done[v]) try heap.push(allocator, chains, v);
                } else for (adj[adj_offsets[v]..adj_offsets[v + 1]]) |w| {
                    if (out_rank) |ranks| ranks[w] = @max(ranks[w], barrier_rank[v - n] + 1);
                    indegree[w] -= 1;
                    if (indegree[w] == 0 and !done[w]) try heap.push(allocator, chains, w);
                }
            }
        }
        if (emitted.items.len == n or !force_break) break;
        var best: ?usize = null;
        for (0..n) |i| if (!done[i] and (best == null or chainLess(chains, i, best.?))) {
            best = i;
        };
        if (best) |b| try heap.push(allocator, chains, b) else break;
    }

    var remaining: std.ArrayList(usize) = .empty;
    if (emitted.items.len < n) {
        try remaining.ensureTotalCapacity(allocator, n - emitted.items.len);
        for (0..n) |i| if (!done[i]) try remaining.append(allocator, i);
    }
    return .{ .emitted = emitted.items, .remaining = remaining.items };
}
