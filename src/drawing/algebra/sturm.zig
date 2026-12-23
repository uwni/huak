//! Distinct real zeros of a nonzero rational polynomial. Sign variations
//! are evaluated from both sides, including at multiple roots. No epsilon
//! or rounded coefficient enters a root count.
const std = @import("std");
const algebra = @import("../algebra.zig");
const Q = algebra.Rational;
const Allocator = std.mem.Allocator;
const Coefficients = []const Q;
pub const Error = Allocator.Error || error{ NonFinite, DivisionByZero, WorkLimit, OutputTooSmall, InvalidDomain };

pub const Detail = enum { distinct, multiplicities };

/// Within a binary64 cell, store only the additional cuts needed to
/// distinguish roots. Endpoints are exact dyadics in original coordinates.
/// Equal endpoints denote a singleton, otherwise the interval is open.
pub const Local = struct {
    low: Q,
    high: Q,

    // The two endpoints can borrow limbs from different cuts. Move
    // both together before reclaiming the preceding scratch buffer.
    pub fn midpoint(buffer: *std.heap.ArenaAllocator, lo: *Q, hi: *Q) !Q {
        _ = buffer.reset(.retain_capacity);
        const a = buffer.allocator();
        lo.* = try lo.copy(a);
        hi.* = try hi.copy(a);
        return (try lo.add(hi.*)).mul(try Q.from(a, 0.5));
    }
};

pub const Root = struct {
    low: f64,
    high: f64,
    multiplicity: ?usize = null,
    /// Non-null iff the binary64 cell contains more than one distinct
    /// root. Borrowed from the coefficient arena for its lifetime.
    local: ?*const Local = null,

    /// True only for a root exactly representable in binary64.
    pub fn exact(self: Root) bool {
        return self.low == self.high;
    }
};
pub fn derivative(a: Allocator, p: Coefficients) !Coefficients {
    if (p.len == 0) return &.{};
    const result = try a.alloc(Q, p.len - 1);
    for (result, 1..) |*v, i| v.* = try p[i].mul(try Q.from(a, @floatFromInt(i)));
    return result;
}

const Signs = struct {
    changes: usize = 0,
    previous: ?bool = null,
    fn add(self: *Signs, negative: bool) void {
        if (self.previous != null and self.previous.? != negative) self.changes += 1;
        self.previous = negative;
    }
};
const Cut = struct {
    before: usize,
    after: usize,
    multiplicity: usize,
    last_negative: bool,
};

const Member = struct {
    coefficients: Coefficients,
    filter: []const algebra.Bounds,
};

/// Every coefficient is converted once. The hot sign scan reads only
/// the contiguous bounds until an enclosure includes zero.
fn sequence(a: Allocator, p: Coefficients) ![]const Member {
    const chain = try a.alloc(Member, p.len);
    chain[0].coefficients = p;
    chain[1].coefficients = try derivative(a, p);
    var n: usize = 2;
    while (chain[n - 1].coefficients.len > 1) {
        const rem = try algebra.power.negRemainder(a, chain[n - 2].coefficients, chain[n - 1].coefficients);
        if (rem.len == 0) break;
        chain[n].coefficients = rem;
        n += 1;
    }
    for (chain[0..n]) |*member| {
        const c = member.coefficients;
        // Constants are read directly without evaluating a polynomial.
        const filter = try a.alloc(algebra.Bounds, if (c.len > 1) c.len else 0);
        for (filter, 0..) |*v, i| v.* = .rational(c[i]);
        member.filter = filter;
    }
    return chain[0..n];
}

const Search = struct {
    chain: []const Member,
    arena: Allocator,
    temp: *std.heap.ArenaAllocator,
    remaining: *usize,
    output: []Root,
    count: usize = 0,

    /// A cut only needs a pair of signs for each sequence member.
    /// Keep the original coefficient work charge on both arithmetic paths.
    pub fn at(self: *Search, x: anytype) Error!Cut {
        var before: Signs = .{};
        var after: Signs = .{};
        var multiplicity: usize = 0;
        const a = self.temp.allocator();
        var point: ?Q = null;
        defer if (point != null) {
            _ = self.temp.reset(.retain_capacity);
        };
        for (self.chain, 0..) |member, i| {
            var p = member.coefficients;
            if (!algebra.takeWork(self.remaining, p.len)) return error.WorkLimit;
            const sign: ?std.math.Order = if (p.len == 1)
                (if (p[0].negative()) .lt else .gt)
            else if (@TypeOf(x) == f64)
                algebra.Bounds.polynomialSign(member.filter, x)
            else
                null;
            if (sign) |s| {
                before.add(s == .lt);
                after.add(s == .lt);
                continue;
            }
            if (point == null) point = if (@TypeOf(x) == f64) try Q.from(a, x) else try x.copy(a);
            var odd = false;
            // Synthetic division until the first nonzero remainder.
            // Its sign and the parity give both one-sided limits.
            const work = try a.alloc(Q, p.len);
            while (true) {
                var value = try p[p.len - 1].copy(a);
                var j = p.len - 1;
                while (j > 0) {
                    j -= 1;
                    const c = try p[j].copy(a);
                    work[j] = value;
                    value = try (try value.mul(point.?)).add(c);
                }
                if (!value.zero()) {
                    before.add(value.negative() != odd);
                    after.add(value.negative());
                    break;
                }
                if (i == 0) multiplicity += 1;
                odd = !odd;
                p = work[0 .. p.len - 1];
                if (!algebra.takeWork(self.remaining, p.len)) return error.WorkLimit;
            }
        }
        return .{ .before = before.changes, .after = after.changes, .multiplicity = multiplicity, .last_negative = after.previous.? };
    }

    pub fn append(self: *Search, lo: f64, hi: f64, multiplicity: ?usize) !void {
        if (self.count == self.output.len) return error.OutputTooSmall;
        self.output[self.count] = .{ .low = lo, .high = hi, .multiplicity = multiplicity };
        self.count += 1;
    }

    fn between(self: *Search, lo: u64, hi: u64, left: usize, right: usize) Error!void {
        if (left == right) return;
        if (left - right > self.output.len - self.count) return error.OutputTooSmall;
        if (hi - lo == 1) {
            const a = algebra.fromOrderedBits(lo);
            const b = algebra.fromOrderedBits(hi);
            if (left == right + 1) return self.append(a, b, null);
            return self.cluster(a, b, left, right);
        }
        const k = lo + (hi - lo) / 2;
        const x = algebra.fromOrderedBits(k);
        const mid = try self.at(x);
        try self.between(lo, k, left, mid.before);
        if (mid.multiplicity != 0) try self.append(x, x, mid.multiplicity);
        try self.between(k, hi, mid.after, right);
    }

    const Group = struct {
        low: Q,
        high: Q,
        left: usize,
        right: usize,
    };

    // Descend through empty siblings without growing the stack or retaining
    // the discarded midpoint limbs. Only separating cuts escape this search.
    fn separator(self: *Search, group: Group, buffers: *[2]std.heap.ArenaAllocator) !struct { Q, Cut } {
        var lo = group.low;
        var hi = group.high;
        var index: u1 = 0;
        while (true) : (index ^= 1) {
            const mid = try Local.midpoint(&buffers[index], &lo, &hi);
            const cut = try self.at(mid);
            if (cut.before == group.right) {
                hi = mid;
            } else if (cut.after == group.left) {
                lo = mid;
            } else return .{ try mid.copy(self.arena), cut };
        }
    }

    // A root's rank is the number of variations lost since the left
    // endpoint. Use that rank to write in order without sorting or recursion.
    noinline fn cluster(self: *Search, lo: f64, hi: f64, left: usize, right: usize) Error!void {
        const n = left - right;
        const result = self.output[self.count..][0..n];
        const local = try self.arena.alloc(Local, n);
        for (result, local) |*r, *b| r.* = .{ .low = lo, .high = hi, .local = b };
        var buffers: [2]std.heap.ArenaAllocator = .{
            .init(self.temp.child_allocator), .init(self.temp.child_allocator),
        };
        defer for (&buffers) |*buf| buf.deinit();
        // Every pending group owns at least one of the n roots.
        const pending = try self.temp.child_allocator.alloc(Group, n);
        defer self.temp.child_allocator.free(pending);
        pending[0] = .{ .low = try Q.from(self.arena, lo), .high = try Q.from(self.arena, hi), .left = left, .right = right };
        var len: usize = 1;
        while (len > 0) {
            len -= 1;
            const g = pending[len];
            if (g.left == g.right + 1) {
                local[left - g.left] = .{ .low = g.low, .high = g.high };
                continue;
            }
            const mid, const cut = try self.separator(g, &buffers);
            if (cut.multiplicity != 0) {
                const index = left - cut.before;
                local[index] = .{ .low = mid, .high = mid };
                result[index].multiplicity = cut.multiplicity;
            }
            if (cut.after > g.right) {
                pending[len] = .{ .low = mid, .high = g.high, .left = cut.after, .right = g.right };
                len += 1;
            }
            if (g.left > cut.before) {
                pending[len] = .{ .low = g.low, .high = mid, .left = g.left, .right = cut.before };
                len += 1;
            }
        }
        self.count += n;
    }

    // A non-singleton bracket contains just one distinct root of p.
    // Counting on its open interior excludes any adjacent endpoint roots.
    // The last nonzero remainder is gcd(p,p'). Each successive gcd removes
    // one copy, so build one sequence per layer for all surviving brackets.
    fn multiplicities(self: *Search) !void {
        const roots = self.output[0..self.count];
        for (roots) |*r| if (r.multiplicity == null) {
            r.multiplicity = 1;
        };
        var level: usize = 1;
        while (true) : (level += 1) {
            const gcd = self.chain[self.chain.len - 1].coefficients;
            if (gcd.len == 1) return;
            var built = false;
            for (roots) |*r| {
                if (r.multiplicity.? != level or r.exact()) continue;
                if (r.local) |b| if (b.low.equal(b.high)) continue;
                if (!built) {
                    self.chain = try sequence(self.arena, gcd);
                    built = true;
                }
                const l = if (r.local) |b| try self.at(b.low) else try self.at(r.low);
                const h = if (r.local) |b| try self.at(b.high) else try self.at(r.high);
                if (l.after > h.before) r.multiplicity = level + 1;
            }
            if (!built) return;
        }
    }
};

/// One immutable chain per equation. All root queries, including
/// refinement below a binary64 cell, debit the same work counter.
pub const Isolation = struct {
    arena: Allocator,
    gpa: Allocator,
    chain: []const Member,
    remaining: *usize,

    pub fn init(arena: Allocator, gpa: Allocator, p: Coefficients, remaining: *usize) !Isolation {
        if (p.len == 0 or p[p.len - 1].zero()) return error.InvalidDomain;
        if (p.len > 1 and remaining.* < p.len) return error.WorkLimit;
        return .{ .arena = arena, .gpa = gpa, .chain = if (p.len == 1) &.{} else try sequence(arena, p), .remaining = remaining };
    }

    /// A single distinct-root query need not keep a global remainder
    /// sequence. The retained defining row is enough to refine simple
    /// roots and to test for a common factor. A new query or an
    /// undecided window constructs the full chain as usual.
    pub fn window(arena: Allocator, gpa: Allocator, p: Coefficients, remaining: *usize, lo: f64, hi: f64, out: []Root) !struct { isolation: Isolation, roots: []const Root } {
        if (p.len > 1 and !p[p.len - 1].zero() and std.math.isFinite(lo) and std.math.isFinite(hi) and lo < hi) {
            const chain = try arena.alloc(Member, 1);
            const filter = try arena.alloc(algebra.Bounds, p.len);
            for (filter, p) |*f, q| f.* = .rational(q);
            chain[0] = .{ .coefficients = p, .filter = filter };
            const iso = Isolation{ .arena = arena, .gpa = gpa, .chain = chain, .remaining = remaining };
            var temp = std.heap.ArenaAllocator.init(gpa);
            defer temp.deinit();
            var s = iso.search(&temp, out);
            if (try @import("descartes.zig").isolate(&s, lo, hi, p.len, true))
                return .{ .isolation = iso, .roots = out[0..s.count] };
        }
        const iso = try init(arena, gpa, p, remaining);
        return .{ .isolation = iso, .roots = try iso.roots(lo, hi, .distinct, out) };
    }

    fn search(self: Isolation, temp: *std.heap.ArenaAllocator, output: []Root) Search {
        return .{ .chain = self.chain, .arena = self.arena, .temp = temp, .remaining = self.remaining, .output = output };
    }

    /// A linear polynomial, or a linear gcd at a repeated root, gives
    /// the exact rational value even when its binary expansion is infinite.
    pub fn rationalRoot(self: Isolation, root: Root) !?Q {
        if (root.exact()) return try Q.from(self.arena, root.low);
        if (root.local) |b| if (b.low.equal(b.high)) return b.low;
        const factor = if ((root.multiplicity orelse 1) > 1) self.chain[self.chain.len - 1].coefficients else self.chain[0].coefficients;
        if (factor.len != 2) return null;
        if (!algebra.takeWork(self.remaining, 2)) return error.WorkLimit;
        return try factor[0].neg().div(factor[1]);
    }

    pub fn roots(self: Isolation, lo: f64, hi: f64, detail: Detail, out: []Root) ![]const Root {
        if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo > hi) return error.InvalidDomain;
        if (self.chain.len == 0) return &.{};
        if (self.chain.len == 1) {
            const full = try init(self.arena, self.gpa, self.chain[0].coefficients, self.remaining);
            return full.roots(lo, hi, detail, out);
        }
        var temp = std.heap.ArenaAllocator.init(self.gpa);
        defer temp.deinit();
        var s = self.search(&temp, out);
        const a = try s.at(lo);
        if (a.multiplicity != 0) try s.append(lo, lo, a.multiplicity);
        if (hi > lo) {
            const b = try s.at(hi);
            try s.between(algebra.orderedBits(lo), algebra.orderedBits(hi), a.after, b.before);
            if (b.multiplicity != 0) try s.append(hi, hi, b.multiplicity);
        }
        if (detail == .multiplicities) try s.multiplicities();
        return out[0..s.count];
    }

    /// Test an exact boundary equation at one of our roots. A common
    /// factor must have a root in this particular isolating interval.
    pub fn vanishes(self: Isolation, root: Root, q: Coefficients) !bool {
        var d = q;
        while (d.len > 0 and d[d.len - 1].zero()) d = d[0 .. d.len - 1];
        if (d.len == 0) return true;
        if (d.len < 2 or try @import("descartes.zig").excludes(self.gpa, d, root.low, root.high, self.remaining)) return false;
        if (root.local) |b| return self.commonRoot(b.low, b.high, d);
        return self.commonRoot(root.low, root.high, d);
    }

    /// Does gcd(p,q) vanish in this open interval or singleton?
    /// Both defining polynomials are trimmed and nonzero. The window
    /// need not itself isolate a root of either polynomial.
    pub fn commonRoot(self: Isolation, low: anytype, high: @TypeOf(low), q: Coefficients) !bool {
        std.debug.assert(q.len > 0 and !q[q.len - 1].zero());
        var p = self.chain[0].coefficients;
        var d = q;
        while (d.len > 1) {
            if (!algebra.takeWork(self.remaining, p.len + d.len)) return error.WorkLimit;
            const r = try algebra.power.negRemainder(self.arena, p, d);
            if (r.len == 0) {
                var temp = std.heap.ArenaAllocator.init(self.gpa);
                defer temp.deinit();
                var s = self.search(&temp, &.{});
                s.chain = try sequence(self.arena, d);
                const a = try s.at(low);
                const point = if (@TypeOf(low) == f64) low == high else low.equal(high);
                if (point) return a.multiplicity > 0;
                const b = try s.at(high);
                return a.after > b.before;
            }
            p = d;
            d = r;
        }
        return false;
    }

    /// Refine a singleton bracket by a requested number of binary cuts.
    /// Cut signs, including at even roots, are established by the same
    /// chain as the original count. No discarded bytes escape the buffers.
    pub fn refine(self: Isolation, root: Root, bits: usize) !Local {
        var lo = if (root.local) |b| b.low else try Q.from(self.arena, root.low);
        var hi = if (root.local) |b| b.high else try Q.from(self.arena, root.high);
        if (lo.equal(hi) or bits == 0) return .{ .low = lo, .high = hi };
        var temp = std.heap.ArenaAllocator.init(self.gpa);
        defer temp.deinit();
        var s = self.search(&temp, &.{});
        // A single odd root separates opposite signs of p. Once the
        // count and parity are known we need no other chain members.
        // Use the right limit in case lo is itself a neighboring root.
        const odd = (root.multiplicity orelse 0) % 2 == 1;
        if (odd) s.chain = self.chain[0..1];
        const left = try s.at(lo);
        var buffers: [2]std.heap.ArenaAllocator = .{ .init(self.gpa), .init(self.gpa) };
        defer for (&buffers) |*buffer| buffer.deinit();
        for (0..bits) |i| {
            const mid = try Local.midpoint(&buffers[i % 2], &lo, &hi);
            const cut = try s.at(mid);
            if (cut.multiplicity != 0) {
                const exact = try mid.copy(self.arena);
                return .{ .low = exact, .high = exact };
            }
            const advance = if (odd) cut.last_negative == left.last_negative else cut.before == left.after;
            if (advance) lo = mid else hi = mid;
        }
        return .{ .low = try lo.copy(self.arena), .high = try hi.copy(self.arena) };
    }
};

/// Trimmed, ascending rational coefficients in the caller's arena.
/// The same arena owns any refined brackets. gpa supplies reclaimable
/// workspace and should use the same byte budget. Ignore out on failure.
pub fn isolate(arena: Allocator, gpa: Allocator, p: Coefficients, lo: f64, hi: f64, remaining: *usize, detail: Detail, out: []Root) ![]const Root {
    if (!std.math.isFinite(lo) or !std.math.isFinite(hi) or lo > hi) return error.InvalidDomain;
    const isolation = try Isolation.init(arena, gpa, p, remaining);
    return isolation.roots(lo, hi, detail, out);
}

test {
    _ = @import("../tests/algebra/sturm.zig");
}
