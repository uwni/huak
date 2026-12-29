//! Observe complete trips around one source loop, including its back edge.
//! The benchmark supplies an anchor in the frozen source, never PC numbers.
const std = @import("std");
const l = @import("huak").language;
const Loop = @This();
const Id = @FieldType(@FieldType(l.bytecode.Export, "target"), "builtin");

pub const Counts = struct {
    dispatches: u64 = 0,
    instructions: u64 = 0,
    absorbed: u64 = 0,
    vm_steps: u64 = 0,

    pub fn add(self: *Counts, delta: Counts) void {
        inline for (@typeInfo(Counts).@"struct".field_names) |name| @field(self, name) += @field(delta, name);
    }
};

const Trips = struct {
    count: u64 = 0,
    min: Counts = .{},
    max: Counts = .{},

    fn record(self: *Trips, trip: Counts) void {
        if (self.count == 0) self.min = trip;
        self.count += 1;
        inline for (@typeInfo(Counts).@"struct".field_names) |name| {
            const value = @field(trip, name);
            const low = &@field(self.min, name);
            const high = &@field(self.max, name);
            low.* = @min(low.*, value);
            high.* = @max(high.*, value);
        }
    }
};

const Target = enum { pi, fib, poly, mat, mandel, trig };
const Goal = struct {
    anchor: []const u8,
    min: u64,
    max: u64,

    fn status(self: Goal, high: u64) enum { below, within, above } {
        return if (high > self.max) .above else if (high < self.min) .below else .within;
    }
};

const goals = std.EnumArray(Target, ?Goal).init(.{
    .pi = .{ .anchor = "for i in", .min = 8, .max = 12 },
    .fib = .{ .anchor = "for i in", .min = 4, .max = 6 },
    .poly = .{ .anchor = "for i in", .min = 9, .max = 13 },
    .mat = .{ .anchor = "for k in", .min = 9, .max = 14 },
    .mandel = .{ .anchor = "while count", .min = 14, .max = 20 },
    // The trigonometric sum has a reduction contract but no dispatch cap.
    .trig = null,
});

pub const target_count = std.enums.values(Target).len;

/// Both unary calls in the frozen sum execute normally on the last trip.
fn checkTrig(pcs: anytype, n: usize) !void {
    const expected = [_]Id{ .sin, .cos };
    var calls: usize = 0;
    for (pcs) |row| {
        if (row.op != .call_builtin) continue;
        if (calls == expected.len or row.a != @backingInt(expected[calls])) return error.UnexpectedBuiltin;
        if (row.work.dispatches != 1 or row.work.instructions != 1 or row.work.absorbed != n - 1)
            return error.MissingReductionOrTail;
        calls += 1;
    }
    if (calls != expected.len) return error.MissingBuiltin;
}

target: Target,
first: usize,
last: usize,
limit_pc: ?usize = null,
escape_pc: ?usize = null,
normal: Trips = .{},
escaped: Trips = .{},
capped: Trips = .{},
current: Counts = .{},

// A comparison can share a PC with its branch. The edge belongs to
// the final event, even when the comparison has a narrower span.
fn edgeStart(entry: *const l.bytecode.Function, pc: usize) usize {
    return entry.eventLocation(pc, entry.code[pc].address.steps() - 1).span.start;
}

pub fn find(name: []const u8, source: []const u8, entry: *const l.bytecode.Function) !?Loop {
    const target = std.meta.stringToEnum(Target, name) orelse return null;
    const anchor = if (target == .trig) "for i in" else goals.get(target).?.anchor;
    const start = std.mem.find(u8, source, anchor) orelse return error.MissingAnchor;
    if (std.mem.find(u8, source[start + anchor.len ..], anchor) != null) return error.AmbiguousAnchor;
    var match: ?Loop = null;
    for (entry.code, 0..) |ins, pc| {
        if (edgeStart(entry, pc) != start) continue;
        for (ins.successors(pc)) |dest| {
            const head = dest orelse continue;
            if (head >= pc) continue;
            if (match != null) return error.AmbiguousBackEdge;
            match = .{ .target = target, .first = head, .last = pc };
        }
    }
    var loop = match orelse return error.MissingBackEdge;
    // Only the while fixture exits before the back edge. Its guard
    // belongs to the while statement. The other exit is the inner break.
    for (loop.first..loop.last) |pc| {
        for (entry.code[pc].successors(pc)) |dest| {
            const next = dest orelse continue;
            if (next >= loop.first and next <= loop.last) continue;
            const slot = if (edgeStart(entry, pc) == start) &loop.limit_pc else &loop.escape_pc;
            if (target != .mandel or slot.* != null) return error.UnexpectedLoopExit;
            slot.* = pc;
        }
    }
    if (target == .mandel and (loop.limit_pc == null or loop.escape_pc == null)) return error.MissingLoopExit;
    return loop;
}

pub fn visit(self: *Loop, pc: usize, next: ?usize, work: Counts) !void {
    if (pc < self.first or pc > self.last) return;
    if ((pc == self.first) != (self.current.instructions + self.current.absorbed == 0)) return error.IncompleteTrip;
    self.current.add(work);
    const dest = next orelse return error.IncompleteTrip;
    if (pc == self.last) {
        // The last range advance also ran, even when it falls through.
        switch (self.target) {
            .pi, .poly, .mat, .trig => {
                const back = dest == self.first;
                if ((self.current.absorbed != 0) != back or (self.current.instructions != 0) == back)
                    return error.MissingReductionOrTail;
            },
            else => {},
        }
        self.normal.record(self.current);
    } else if (dest >= self.first and dest <= self.last) {
        return;
    } else if (pc == self.limit_pc) {
        self.capped.record(self.current);
    } else if (pc == self.escape_pc) {
        self.escaped.record(self.current);
    } else return error.UnexpectedLoopExit;
    self.current = .{};
}

/// Called only after the independent scalar and per-cell result checks.
pub fn verify(self: Loop, n: usize, vm: *const l.Machine, pcs: anytype) !void {
    if (self.current.instructions + self.current.absorbed != 0) return error.IncompleteTrip;
    var capped: u64 = 0;
    var escaped: u64 = 0;
    const normal: u64 = switch (self.target) {
        .pi, .poly, .trig => n,
        .fib => n * 90,
        .mat => n * n * n,
        .mandel => blk: {
            const pixels = vm.getGlobal("out").?.list;
            for (0..pixels.len()) |i| {
                if (pixels.get(i).int == 100) capped += 1 else escaped += 1;
            }
            break :blk @intCast(vm.getGlobal("result").?.int);
        },
    };
    if (normal == 0 or normal != self.normal.count or escaped != self.escaped.count or capped != self.capped.count)
        return error.WrongTripCount;
    if (self.target == .trig) try checkTrig(pcs, n);
}

pub fn passed(self: Loop) bool {
    if (self.normal.count == 0) return false;
    const goal = goals.get(self.target) orelse return true;
    return self.normal.max.dispatches <= goal.max and self.normal.max.instructions <= goal.max;
}

pub fn jsonStringify(self: Loop, writer: *std.json.Stringify) !void {
    const goal = goals.get(self.target);
    try writer.write(.{
        .first_pc = self.first,
        .back_edge_pc = self.last,
        .escape_pc = self.escape_pc,
        .limit_pc = self.limit_pc,
        .normal = self.normal,
        .escaped = self.escaped,
        .capped = self.capped,
        .goal = goal,
        .dispatches = if (goal) |g| g.status(self.normal.max.dispatches) else null,
        .instructions = if (goal) |g| g.status(self.normal.max.instructions) else null,
        .passed = self.passed(),
    });
}

test "a trig dispatch exchanged with an absorbed call cannot pass on equal totals" {
    const dispatched: Counts = .{ .dispatches = 1, .instructions = 1, .vm_steps = 1 };
    const absorbed: Counts = .{ .absorbed = 1, .vm_steps = 1 };
    for ([_]bool{ true, false }) |back| {
        const next: usize = if (back) 1 else 3;
        const swapped = if (back) dispatched else absorbed;
        for ([_]Counts{ dispatched, absorbed }) |advance| {
            var loop: Loop = .{ .target = .trig, .first = 1, .last = 2 };
            try loop.visit(1, 2, swapped);
            try std.testing.expectError(error.MissingReductionOrTail, loop.visit(2, next, advance));
        }
    }
}

test "identify the while guard by the branch event after register assignment" {
    const t = std.testing;
    const input = @embedFile("mandel.huak");
    var diag: ?l.compiler.Diagnostic = null;
    var program = try l.compiler.compile(t.allocator, input, "mandel", .{ .optimize = true }, &diag);
    defer program.deinit();
    const entry = &program.functions[program.entry];
    const loop = (try find(program.name, input, entry)).?;
    const guard = loop.limit_pc.?;
    try t.expectEqual(.less, entry.code[guard].op);
    try t.expectEqual(.branch, entry.code[guard].address.bind);
    try t.expectEqual(std.mem.find(u8, input, "while count").?, edgeStart(entry, guard));
    try t.expectEqual(std.mem.find(u8, input, "count <").?, entry.location(guard).span.start);
    try t.expectEqual(std.mem.find(u8, input, "break").?, edgeStart(entry, loop.escape_pc.?));
}

test "separate the loop guard, break, ordinary back edge and truncated traces" {
    const t = std.testing;
    var loop: Loop = .{ .target = .mandel, .first = 10, .last = 13, .limit_pc = 10, .escape_pc = 12 };
    const main: Counts = .{ .dispatches = 1, .instructions = 1, .vm_steps = 1 };
    const follower: Counts = .{ .instructions = 1, .vm_steps = 1 };
    try t.expectError(error.IncompleteTrip, loop.visit(11, 12, main));
    try loop.visit(10, 11, main);
    try loop.visit(11, 12, main);
    try loop.visit(12, 13, follower);
    try loop.visit(13, 10, main);
    try loop.visit(10, 11, main);
    try loop.visit(11, 12, main);
    try loop.visit(12, 14, follower);
    try loop.visit(10, 14, main);
    try t.expectEqual(1, loop.normal.count);
    try t.expectEqual(3, loop.normal.max.dispatches);
    try t.expectEqual(4, loop.normal.max.instructions);
    try t.expectEqual(1, loop.escaped.count);
    try t.expectEqual(3, loop.escaped.max.instructions);
    try t.expectEqual(1, loop.capped.count);
    try t.expectEqual(1, loop.capped.max.instructions);
    try t.expectError(error.IncompleteTrip, loop.visit(10, null, main));
}

test "a single long trip cannot hide behind a low average or few dispatches" {
    const t = std.testing;
    var loop: Loop = .{ .target = .fib, .first = 0, .last = 5 };
    try t.expect(!loop.passed());
    loop.normal.record(.{ .dispatches = 2, .instructions = 3, .vm_steps = 21 });
    try t.expect(loop.passed());
    loop.normal.record(.{ .dispatches = 5, .instructions = 6, .vm_steps = 21 });
    try t.expect(loop.passed());
    loop.normal.record(.{ .dispatches = 5, .instructions = 7, .vm_steps = 21 });
    try t.expect(!loop.passed());
}

test "real reductions respect replacement builtins, budget and domain errors" {
    const t = std.testing;
    const Machine = l.Machine;
    const Value = l.types.Value;
    const compiler = l.compiler;
    const Calls = struct {
        code: []const l.bytecode.Instruction,
        skipped: usize = 0,

        fn visit(ptr: *anyopaque, _: u32, pc: usize, kind: Machine.InstructionProbe.Kind, _: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (kind == .absorbed and self.code[pc].op == .call_builtin) self.skipped += 1;
        }

        fn attach(self: *@This(), vm: *Machine) void {
            vm.instruction_probe = .{ .ptr = self, .vtable = &.{ .visit = @This().visit } };
        }
    };
    const Override = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, _: Id, _: []const Value, _: ?*Machine) anyerror!Value {
            return .{ .number = 1 };
        }
    };
    var library: @import("libtypst").Library = undefined;
    const valid = [_][]const u8{
        "math.sin(x)*math.cos(x)*math.cos(0.25)",
        "math.sqrt(x)",
        "math.abs(x-0.75)",
        "math.log(x)",
        "math.log10(x)",
        "math.floor(x-0.5)",
        "math.ceil(x-0.5)",
        "math.round(j/4-1.0)",
    };
    const invalid = [_][]const u8{
        "math.sqrt(0.95-x)",
        "math.sqrt((x-0.4)*(x-0.6))",
        "math.log(1.0-x)",
        "math.log(0.5-x)",
        "math.log10(1.0-x)",
        "math.log10(0.5-x)",
    };
    for (valid ++ invalid, 0..) |term, i| {
        var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        const host = runtime.host();
        var plain = host.vtable.*;
        plain.allowsUnaryReduction = null;
        var replaced = host.vtable.*;
        replaced.callBuiltin = Override.call;
        const text = try t.allocator.print("s:=0.0\nfor j in 1:17 do\n x:=j/17\n s=s+({s})\nend\nresult:=s\n", .{term});
        defer t.allocator.free(text);
        var diagnostic: ?compiler.Diagnostic = null;
        var p = try compiler.compile(t.allocator, text, "unary.huak", .{}, &diagnostic);
        defer p.deinit();
        const code = p.functions[p.entry].code;
        var calls: usize = 0;
        for (code) |ins| if (ins.op == .call_builtin) {
            calls += 1;
        };
        try t.expect(calls > 0);
        var custom = try Machine.init(t.allocator, &p, .{ .ptr = host.ptr, .vtable = &replaced }, .{});
        defer custom.deinit();
        _ = try custom.execute(&.{});
        try t.expectEqual(17.0, custom.getGlobal("s").?.number);
        for ([_]u64{ 100, 1000 }) |limit| {
            var a = try Machine.init(t.allocator, &p, host, .{ .instructions = limit });
            defer a.deinit();
            var b = try Machine.init(t.allocator, &p, .{ .ptr = host.ptr, .vtable = &plain }, .{ .instructions = limit });
            defer b.deinit();
            var fast: Calls = .{ .code = code };
            var normal: Calls = .{ .code = code };
            fast.attach(&a);
            normal.attach(&b);
            if (i < valid.len and limit == 1000) {
                _ = try a.execute(&.{});
                _ = try b.execute(&.{});
                try t.expectEqual(16 * calls, fast.skipped);
            } else {
                try t.expectError(error.RuntimeFailed, a.execute(&.{}));
                try t.expectError(error.RuntimeFailed, b.execute(&.{}));
                try t.expectEqual(0, fast.skipped);
                try t.expectEqualDeep(b.cursor, a.cursor);
                try t.expectEqualDeep(b.failure.?.trace, a.failure.?.trace);
                try t.expectEqualStrings(b.failure.?.text(), a.failure.?.text());
            }
            try t.expectEqual(0, normal.skipped);
            try t.expectEqual(b.steps, a.steps);
            const expected: u64 = @bitCast(b.getGlobal("s").?.number);
            const actual: u64 = @bitCast(a.getGlobal("s").?.number);
            try t.expectEqual(expected, actual);
        }
        if (i == 0) {
            var outputs = try runtime.takeOutputs(&.{});
            defer outputs.deinit();
            var closed = try Machine.init(t.allocator, &p, host, .{});
            defer closed.deinit();
            try t.expectError(error.RuntimeFailed, closed.execute(&.{}));
            try t.expectEqual(0.0, closed.getGlobal("s").?.number);
        }
    }
}
