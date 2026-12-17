//! On/off placement of a dash pattern along one line, cubic or arc by physical arc length, with the pattern cursor that carries its phase across segments.
const std = @import("std");
const g = @import("../../geometry.zig");
const Path = @import("../../path/Path.zig");
const Measure = @import("../../path/Measure.zig");
const Options = @import("../outline.zig").Options;
const dash = @import("../dash.zig");

pub fn Placer(comptime mode: Path.Source.Mode) type {
    if (mode == .times) @compileError("Dash placement requires both ends of each source interval");
    const Interval = mode.Interval();
    return struct {
        const Self = @This();
        output: Path.Source.Builder(mode),
        state: State,
        options: Options,
        open: bool = false,
        visits: usize = 0,

        pub fn reset(self: *Self) void {
            self.output.reset();
            self.open = false;
        }

        fn emitCurve(self: *Self, piece: Path.Curve, span: Interval) dash.Error!void {
            switch (piece) {
                .cubic => |c| try self.output.cubicTo(c, span),
                .arc => |a| try self.output.arcTo(a, span),
                .line => unreachable,
            }
        }

        fn visit(self: *Self) dash.Error!void {
            self.visits += 1;
            if (self.visits > self.options.max_segments) return error.StrokeWorkLimit;
        }
        fn zeros(self: *Self, point: g.Point, span: Interval) dash.Error!void {
            while (self.state.remaining == 0) {
                try self.visit();
                if (self.state.on()) {
                    try self.output.moveTo(point, span);
                    try self.output.lineTo(point, span);
                    self.open = false;
                }
                self.state.next();
            }
            if (!self.state.on()) self.open = false;
        }
        pub fn line(self: *Self, start: g.Point, end: g.Point, span: Interval) dash.Error!void {
            const delta = end.sub(start);
            const length = delta.norm();
            if (!delta.isFinite() or !std.math.isFinite(length)) return error.NonFinite;
            try self.zeros(start, mode.point(span, 0));
            if (length == 0) {
                if (self.state.on() and !self.open) {
                    try self.visit();
                    try self.output.moveTo(start, span);
                    try self.output.lineTo(start, span);
                    self.open = true;
                }
                return;
            }
            var consumed: f64 = 0;
            var parameter: f64 = 0;
            var point = start;
            while (consumed < length) {
                try self.visit();
                const next = try self.state.consume(consumed, length);
                const fraction: f64 = if (next >= length) 1 else next / length;
                const finish = if (next >= length) end else start.add(delta.scale(fraction));
                if (point.eql(finish)) return error.PrecisionRange;
                if (self.state.on()) {
                    const part = try mode.cut(span, parameter, fraction);
                    if (!self.open) try self.output.moveTo(point, part);
                    try self.output.lineTo(finish, part);
                    self.open = true;
                } else self.open = false;
                consumed = next;
                if (mode != .none) parameter = fraction;
                point = finish;
                if (self.state.remaining <= 0) {
                    self.state.next();
                    try self.zeros(point, mode.point(span, fraction));
                }
            }
        }
        pub fn curve(self: *Self, source: Path.Curve, measured: Measure, begin: f64, end: f64, time: f64, span: Interval) dash.Error!void {
            const start = source.start();
            const length = end - begin;
            try self.zeros(start, mode.point(span, 0));
            if (length == 0) {
                if (self.state.on()) {
                    try self.visit();
                    if (!self.open) try self.output.moveTo(start, span);
                    try self.emitCurve(source, span);
                    self.open = true;
                }
                return;
            }
            var consumed: f64 = 0;
            var parameter: f64 = 0;
            var point = start;
            while (consumed < length) {
                try self.visit();
                const next = try self.state.consume(consumed, length);
                const finish = if (next >= length) 1 else std.math.clamp((measured.sample(begin + next) catch |err| switch (err) {
                    error.InvalidParameter => return error.PrecisionRange,
                    error.ZeroVector => return error.PrecisionRange,
                    error.EmptyPath => return error.InvalidPath,
                    error.NonFinite => return error.NonFinite,
                }).time - time, 0, 1);
                if (!(finish > parameter)) return error.PrecisionRange;
                const cut = source.subsegment(parameter, finish);
                if (!cut.isFinite()) return error.NonFinite;
                if (cut == .arc and cut.arc.sweep == 0) return error.PrecisionRange;
                if (cut == .cubic and @import("../envelope/prepare.zig").stationary(cut.cubic)) return error.PrecisionRange;
                if (self.state.on()) {
                    const part = try mode.cut(span, parameter, finish);
                    if (!self.open) try self.output.moveTo(cut.start(), part);
                    try self.emitCurve(cut, part);
                    self.open = true;
                } else self.open = false;
                consumed = next;
                parameter = finish;
                point = cut.end();
                if (self.state.remaining <= 0) {
                    self.state.next();
                    try self.zeros(point, mode.point(span, finish));
                }
            }
        }
    };
}
pub const State = struct {
    pattern: []const f64,
    index: usize = 0,
    remaining: f64 = 0,

    // When this pattern element reaches the endpoint, retain the exact
    // length. consumed + (length - consumed) can leave a phantom last step.
    inline fn consume(self: *State, consumed: f64, length: f64) error{PrecisionRange}!f64 {
        const left = length - consumed;
        if (self.remaining >= left) {
            self.remaining -= left;
            return length;
        }
        const finish = consumed + self.remaining;
        if (finish == consumed) return error.PrecisionRange;
        self.remaining = 0;
        return finish;
    }

    fn on(self: State) bool {
        return self.index % 2 == 0;
    }
    fn next(self: *State) void {
        self.index = (self.index + 1) % (if (self.pattern.len % 2 == 0) self.pattern.len else self.pattern.len * 2);
        self.remaining = self.pattern[self.index % self.pattern.len];
    }
    pub fn init(pattern: []const f64, phase: f64, period: f64) State {
        var state: State = .{ .pattern = pattern, .remaining = pattern[0] };
        var offset = @mod(phase, period);
        while (offset > 0) {
            if (offset < state.remaining) {
                state.remaining -= offset;
                break;
            }
            offset -= state.remaining;
            state.next();
        }
        return state;
    }
};
