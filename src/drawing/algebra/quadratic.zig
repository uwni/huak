//! Real quadratic extensions, nested as needed. A node stores a + b√d
//! with d strictly positive. All limbs and nodes live in one scratch
//! arena, as for Rational. No choice of a common square-free basis is
//! needed: identities between generators are resolved by sign(), not
//! by equality of expression trees.
//! https://doc.cgal.org/latest/Number_types/classCGAL_1_1Sqrt__extension.html
const std = @import("std");
const Q = @import("Rational.zig");
const Order = std.math.Order;
const Allocator = std.mem.Allocator;
const RootValue = @import("RootValue.zig");

pub const Real = Extension(Q);

/// A scalar or a polynomial evaluated at a certified real root.
/// The same tower operations serve construction, elimination and
/// validation, including when different generators are dependent.
pub fn Extension(comptime T: type) type {
    return struct {
        const Error = Allocator.Error || error{ NonFinite, SqrtOfNegativeNumber } || (if (T == Q) error{} else T.Error);
        const SignError = Error || (if (T == Q) error{} else @import("sturm.zig").Error);
        const Surd = @This();
        const Evaluation = if (T == Q) void else *RootValue;

        value: union(enum) {
            q: T,
            ext: *const Node,
        },

        const Node = struct { a: Surd, b: Surd, d: Surd };

        pub fn rational(x: T) Surd {
            return .{ .value = .{ .q = x } };
        }

        pub fn arena(x: Surd) Allocator {
            return switch (x.value) {
                .q => |q| q.arena(),
                .ext => |t| t.a.arena(),
            };
        }

        fn literalZero(x: Surd) bool {
            if (x.value != .q) return false;
            if (T == Q) return x.value.q.zero();
            return x.value.q.c.len == 1 and x.value.q.c[0].zero();
        }

        pub fn extend(a: Surd, b: Surd, d: Surd) Error!Surd {
            if (b.literalZero()) return a;
            const t = try a.arena().create(Node);
            t.* = .{ .a = a, .b = b, .d = d };
            return .{ .value = .{ .ext = t } };
        }

        pub fn copy(x: Surd, alloc: Allocator) Error!Surd {
            return switch (x.value) {
                .q => |q| rational(try q.copy(alloc)),
                .ext => |t| extend(try t.a.copy(alloc), try t.b.copy(alloc), try t.d.copy(alloc)),
            };
        }

        /// The leading generator is ordered by its radicand, lexicographically
        /// on (d,a,b), with rationals first. Consequently √x comes after every
        /// generator occurring in x. Structural order is only for aligning
        /// coefficients. It is independent of allocations and *not* real order.
        fn structure(x: Surd, y: Surd) Order {
            if (x.value == .q and y.value == .q) {
                const a: []const Q = if (T == Q) &.{x.value.q} else x.value.q.c;
                const b: []const Q = if (T == Q) &.{y.value.q} else y.value.q.c;
                if (a.len != b.len) return std.math.order(a.len, b.len);
                for (a, b) |p, q| {
                    const n = p.n.order(q.n);
                    if (n != .eq) return n;
                    const d = p.d.order(q.d);
                    if (d != .eq) return d;
                }
                return .eq;
            }
            const g = generator(x, y);
            if (g != .eq or x.value.ext == y.value.ext) return g;
            const cmp = structure(x.value.ext.a, y.value.ext.a);
            return if (cmp == .eq) structure(x.value.ext.b, y.value.ext.b) else cmp;
        }

        fn generator(x: Surd, y: Surd) Order {
            if (x.value == .q) return if (y.value == .q) .eq else .lt;
            if (y.value == .q) return .gt;
            if (x.value.ext == y.value.ext) return .eq;
            return structure(x.value.ext.d, y.value.ext.d);
        }

        pub fn neg(x: Surd) Error!Surd {
            return switch (x.value) {
                .q => |q| if (T == Q) rational(q.neg()) else rational(try q.affine(try Q.fromInt(q.arena(), -1), try Q.fromInt(q.arena(), 0))),
                .ext => |t| extend(try t.a.neg(), try t.b.neg(), t.d),
            };
        }

        pub fn add(x: Surd, y: Surd) Error!Surd {
            if (x.literalZero()) return y;
            if (y.literalZero()) return x;
            switch (generator(x, y)) {
                .lt => return y.add(x),
                .gt => {
                    const p = x.value.ext;
                    return extend(try p.a.add(y), p.b, p.d);
                },
                .eq => {
                    if (x.value == .q) return rational(try x.value.q.add(y.value.q));
                    const p = x.value.ext;
                    const q = y.value.ext;
                    return extend(try p.a.add(q.a), try p.b.add(q.b), p.d);
                },
            }
        }

        pub fn sub(x: Surd, y: Surd) Error!Surd {
            return x.add(try y.neg());
        }

        pub fn mul(x: Surd, y: Surd) Error!Surd {
            if (x.literalZero()) return x;
            if (y.literalZero()) return y;
            switch (generator(x, y)) {
                .lt => return y.mul(x),
                .gt => {
                    const p = x.value.ext;
                    return extend(try p.a.mul(y), try p.b.mul(y), p.d);
                },
                .eq => {
                    if (x.value == .q) return rational(try x.value.q.mul(y.value.q));
                    const p = x.value.ext;
                    const q = y.value.ext;
                    const a = try (try p.a.mul(q.a)).add(try (try p.b.mul(q.b)).mul(p.d));
                    const ab = try p.a.mul(q.b);
                    const ba = if (p == q) ab else try p.b.mul(q.a);
                    return extend(a, try ab.add(ba), p.d);
                },
            }
        }

        pub fn squared(x: Surd) Error!Surd {
            return x.mul(x);
        }

        pub fn affine(x: Surd, k: Q, b: Q) Error!Surd {
            return (try x.mul(rational(k))).add(rational(b));
        }

        fn norm(t: *const Node) Error!Surd {
            return (try t.a.squared()).sub(try (try t.b.squared()).mul(t.d));
        }

        /// Keep the unsquared factors when descending to the base ring.
        /// At an isolated zero of the final polynomial, walk back up:
        /// a²=b²d and d>0 imply a+b√d=0 exactly when sign(a)=-sign(b),
        /// including a=b=0. Each step establishes the next norm equality.
        /// No second construction or gcd of the defining polynomial.
        pub const Elimination = struct {
            const Step = struct { node: *const Node, next: ?*const Step };
            polynomial: T,
            conditions: ?*const Step,

            pub fn acceptsRoot(self: Elimination, t: Evaluation) SignError!bool {
                var step = self.conditions;
                while (step) |s| : (step = s.next) {
                    if (try s.node.a.signAt(t) != (try s.node.b.signAt(t)).invert()) return false;
                }
                return true;
            }
        };

        pub fn eliminate(x: Surd) Error!Elimination {
            var p = x;
            var conditions: ?*const Elimination.Step = null;
            while (p.value == .ext) {
                const step = try x.arena().create(Elimination.Step);
                step.* = .{ .node = p.value.ext, .next = conditions };
                conditions = step;
                p = try norm(step.node);
            }
            return .{ .polynomial = p.value.q, .conditions = conditions };
        }

        pub fn constant(x: Real) Error!Surd {
            return switch (x.value) {
                .q => |q| rational(try T.scalar(q)),
                .ext => |e| extend(try constant(e.a), try constant(e.b), try constant(e.d)),
            };
        }

        pub fn sign(x: Surd) Error!Order {
            return x.signAt({});
        }
        /// As in CGAL Sqrt_extension::sign, compare signs *before* squaring.
        /// When the terms oppose, (a+b√d)(a-b√d) lies strictly below √d and
        /// the second factor has the sign of a. This also proves exact zero
        /// when d is a square in the lower extension.
        pub fn signAt(x: Surd, t0: Evaluation) SignError!Order {
            const t = switch (x.value) {
                .q => |q| return if (T != Q) t0.sign(q.c) else if (q.zero()) .eq else if (q.negative()) .lt else .gt,
                .ext => |e| e,
            };
            const a = try t.a.signAt(t0);
            const b = try t.b.signAt(t0);
            if (a == .eq) return b;
            if (b == .eq or a == b) return a;
            const diff = try norm(t);
            return switch (try diff.signAt(t0)) {
                .lt => b,
                .gt => a,
                .eq => .eq,
            };
        }

        pub fn order(x: Surd, y: Surd) Error!Order {
            if (x.value == .q and y.value == .q) {
                if (x.value.q.equal(y.value.q)) return .eq;
                return if (try x.value.q.less(y.value.q)) .lt else .gt;
            }
            return (try x.sub(y)).sign();
        }

        /// Construct only the non-negative root. A negative radicand has
        /// no real preimage. A zero discriminant has exactly one.
        pub fn sqrt(x: Surd) Error!?Surd {
            switch (try x.sign()) {
                .lt => return null,
                .eq => return rational(try Q.fromInt(x.arena(), 0)),
                .gt => {},
            }
            if (x.value == .q) {
                if (try x.value.q.sqrt()) |r| return rational(r);
            }
            return try extend(rational(try Q.fromInt(x.arena(), 0)), rational(try Q.fromInt(x.arena(), 1)), x);
        }

        pub fn offset(b: Q, k: Q, s: Q) Error!Surd {
            if (k.zero()) return rational(b);
            const root = (try rational(s).sqrt()).?;
            return root.affine(k, b);
        }
    };
}
test "real order across sign choices, extensions and coincident roundings" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const one = try Q.fromInt(a, 1);
    const x = try Real.offset(one, one, try Q.fromInt(a, 2));
    const y = try Real.offset(try Q.fromInt(a, 4), one.neg(), try Q.fromInt(a, 3));
    try t.expectEqual(.gt, try x.order(y));
    try t.expectEqual(.lt, try (try x.neg()).order(try y.neg()));
    const tiny = try Real.offset(one, one, try Q.from(a, 0x1p-160));
    try t.expectEqual(.gt, try tiny.order(Real.rational(one)));
    try t.expectEqual(.lt, try (try tiny.neg()).order(Real.rational(one.neg())));
    for ([_]i64{ -3, -1, 0, 2, 5 }) |i| for ([_]i64{ -4, -1, 0, 1, 2 }) |j| {
        const b = try Real.offset(one, if (i < 0) one.neg() else one, try Q.fromInt(a, i * i));
        const c = try Real.offset(try Q.fromInt(a, 1 + i - j), if (j < 0) one.neg() else one, try Q.fromInt(a, j * j));
        try t.expectEqual(.eq, try b.order(c));
    };
}

test "elimination validates conjugates and common zeros at the defining root" {
    const sturm = @import("sturm.zig");
    const P = @import("power.zig").Polynomial(5);
    const Z = Extension(P);
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const two = try Q.fromInt(a, 2);
    const three = try Q.fromInt(a, 3);
    const linear = try P.init(a, 2, 1);
    linear.c[1] = try Q.fromInt(a, 8);
    const x = Z.rational(linear);
    const r = (try Real.rational(two).sqrt()).?;
    const s = (try Real.rational(three).sqrt()).?;
    const nested = (try (try Real.rational(three).add(r)).sqrt()).?;
    const y = try x.sub(Z.rational(try P.constant(a, 4)));
    const cases = [_]Z{
        try x.sub(try Z.constant(try r.add(s))),
        try x.sub(try Z.constant(nested)),
        try y.add(try y.mul(try Z.constant(s))),
    };
    for (cases, [_]usize{ 2, 2, 1 }) |expression, count| {
        const eq = try expression.eliminate();
        var work: usize = std.math.maxInt(usize);
        const isolation = try sturm.Isolation.init(a, t.allocator, eq.polynomial.c, &work);
        var buf: [4]sturm.Root = undefined;
        const candidates = try isolation.roots(0, 1, .distinct, &buf);
        try t.expectEqual(count, candidates.len);
        var accepted: usize = 0;
        for (candidates) |candidate| {
            var value = try RootValue.init(isolation, candidate);
            const keep = try eq.acceptsRoot(&value);
            try t.expectEqual(try expression.signAt(&value) == .eq, keep);
            if (keep) accepted += 1;
        }
        try t.expectEqual(1, accepted);
    }
}

test "arithmetic and sign descend through dependent and independent generators" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const one = try Q.fromInt(a, 1);
    const two = try Q.fromInt(a, 2);
    const three = try one.add(two);
    const x = try Real.offset(one, one, two);
    const y = try Real.offset(two, one.neg(), try Q.fromInt(a, 8));
    try t.expectEqual(.eq, try (try x.add(y)).order(try Real.offset(three, one.neg(), two)));
    try t.expectEqual(.eq, try (try x.squared()).order(try Real.offset(three, two, two)));
    try t.expectEqual(.eq, try (try x.affine(two.neg(), try two.add(two))).order(y));
    try t.expectEqual(.eq, try (try Real.offset(two, one.neg(), try two.square())).sign());
    const r = (try Real.rational(two).sqrt()).?;
    const s = (try Real.rational(three).sqrt()).?;
    const plus = try r.add(s);
    const minus = try s.sub(r);
    try t.expectEqual(.eq, try (try plus.mul(minus)).order(Real.rational(one)));
    // √(5 ± 2√6) = √3 ± √2, including the less obvious sign.
    const five = try three.add(two);
    const six = try two.mul(three);
    for ([_]Real{ plus, minus }, [_]Q{ two, two.neg() }) |v, k| {
        const w = (try (try Real.offset(five, k, six)).sqrt()).?;
        try t.expectEqual(.eq, try v.order(w));
        const eps = Real.rational(try Q.from(a, 0x1p-160));
        try t.expectEqual(.lt, try (try w.sub(eps)).order(v));
        try t.expectEqual(.gt, try (try w.add(eps)).order(v));
        const z = try w.sub(v);
        try t.expectEqual(.eq, try (try z.sqrt()).?.sign());
        try t.expect(try (try z.sub(eps)).sqrt() == null);
    }
}
