//! Fixed-size inline MRU window of recent local geometry ranges, plus
//! zero-allocation reservation planning for bulk cross-bank copies.
const std = @import("std");
const Path = @import("../path/Path.zig");
const style = @import("../style.zig");
const Storage = @import("../Storage.zig");
const PathRef = Storage.PathRef;
const Geometry = Storage.Geometry;
const Error = Storage.Error;

const Instances = @This();

pub const capacity = 4;

pub const Entry = struct {
    first: u32 = 0,
    count: u32 = 0,
    annotation: u32 = 0,
};

/// Packed `(count << 32) | fingerprint` for single-word miss rejection.
tags: [capacity]u64 = @splat(0),
entries: [capacity]Entry = @splat(.{}),
order: [capacity]u8 = .{ 0, 1, 2, 3 },
len: u8 = 0,

pub inline fn fingerprint(value: Path.View) u32 {
    const data = value.scalars();
    var h: u64 = @as(u64, value.len) *% 0x9e3779b97f4a7c15;
    if (data.len != 0) {
        h ^= @as(u64, @bitCast(data[0]));
        h ^= @as(u64, @bitCast(data[data.len - 1])) *% 0xbf58476d1ce4e5b9;
        if (data.len >= 2) h ^= @as(u64, @bitCast(data[data.len - 2])) *% 0x94d049bb133111eb;
    }
    return @truncate(h ^ (h >> 32));
}

pub inline fn tagKey(count: usize, fp: u32) u64 {
    return (@as(u64, count) << 32) | fp;
}

pub inline fn normalizedKnots(knots: ?*const Path.KnotTable) ?*const Path.KnotTable {
    const table = knots orelse return null;
    return if (table.entries.items.len == 0) null else table;
}

fn promotePos(self: *Instances, pos: usize) void {
    if (pos == 0) return;
    const slot = self.order[pos];
    var i = pos;
    while (i > 0) : (i -= 1) self.order[i] = self.order[i - 1];
    self.order[0] = slot;
}

pub fn promoteSlot(self: *Instances, slot: u8) void {
    if (self.order[0] == slot) return;
    for (self.order[1..self.len], 1..) |s, pos| {
        if (s == slot) {
            self.promotePos(pos);
            return;
        }
    }
}

pub fn push(self: *Instances, tag: u64, entry: Entry) void {
    const slot: u8 = if (self.len < capacity) blk: {
        const next = self.len;
        self.len += 1;
        break :blk next;
    } else self.order[capacity - 1];
    self.tags[slot] = tag;
    self.entries[slot] = entry;
    var i: usize = self.len - 1;
    while (i > 0) : (i -= 1) self.order[i] = self.order[i - 1];
    self.order[0] = slot;
}

pub fn runOf(storage: *const Storage, entry: Entry, fp: u32) Run {
    const first: usize = entry.first;
    const count: usize = entry.count;
    return .{
        .segments = storage.segments.slice(first, first + count),
        .knots = if (entry.annotation != 0) &storage.annotations.items[entry.annotation - 1].table else null,
        .fingerprint = fp,
    };
}

pub fn find(self: *const Instances, storage: *const Storage, value: Path.View, fp: u32, knots: ?*const Path.KnotTable) ?u8 {
    const key = tagKey(value.len, fp);
    var hit = false;
    for (self.tags[0..self.len]) |tag| {
        if (tag == key) {
            hit = true;
            break;
        }
    }
    if (!hit) return null;
    for (self.order[0..self.len]) |slot| {
        if (self.tags[slot] != key) continue;
        if (runOf(storage, self.entries[slot], fp).holds(value, fp, knots)) return slot;
    }
    return null;
}

pub const Run = struct {
    segments: Path.View = .empty,
    knots: ?*const Path.KnotTable = null,
    fingerprint: ?u32 = null,

    pub fn knotsHold(self: Run, knots: ?*const Path.KnotTable) bool {
        const records = (knots orelse return true).entries.items;
        return (self.knots orelse return false).eql(records);
    }

    pub fn holds(self: Run, value: Path.View, fp: u32, knots: ?*const Path.KnotTable) bool {
        if (value.len != self.segments.len) return false;
        if (!value.sameStart(self.segments)) {
            if (self.fingerprint) |stored| if (fp != stored) return false;
            if (!std.mem.eql(u8, style.bits(self.segments.scalars()), style.bits(value.scalars()))) return false;
            for (0..value.len) |i| if (self.segments.tag(i) != value.tag(i)) return false;
        }
        return self.knotsHold(knots);
    }
};

/// Size a bulk copy in traversal order. No index is allocated, even when
/// every path is unique. Borrowed spans are only read before reserve().
pub const Reservation = struct {
    target: *Storage,
    /// Fast path when every cached run belongs to one segment bank: matching a
    /// distinct range in the same bank needs only command-pointer comparison,
    /// without touching the source scalar buffer during the sizing pass.
    commands_ptrs: [capacity][*]const Path.View.Command = undefined,
    recent: [capacity]Run = undefined,
    bank: ?[*]const f64 = null,
    cross_bank: bool = false,
    order: [capacity]u8 = .{ 0, 1, 2, 3 },
    len: u8 = 0,
    commands: usize = 0,
    scalars: usize = 0,

    pub fn init(storage: *Storage) Reservation {
        var result: Reservation = .{ .target = storage, .order = storage.recent.order, .len = storage.recent.len };
        if (storage.recent.len != 0) result.bank = storage.segments.data;
        for (0..storage.recent.len) |slot| {
            const fp: u32 = @truncate(storage.recent.tags[slot]);
            const run = runOf(storage, storage.recent.entries[slot], fp);
            result.recent[slot] = run;
            result.commands_ptrs[slot] = run.segments.commands;
        }
        return result;
    }

    pub fn include(self: *Reservation, geometry: Geometry, reference: PathRef) Error!Path.View {
        const value = try geometry.range(reference);
        const knots = if (reference.annotation == 0) null else try geometry.table(reference);
        return self.includeWithKnots(value, knots);
    }

    pub fn includeRange(self: *Reservation, geometry: Geometry, reference: PathRef) Error!Path.View {
        return self.includeWithKnots(try geometry.range(reference), null);
    }

    fn promoteOrder(self: *Reservation, pos: usize) void {
        if (pos == 0) return;
        const slot = self.order[pos];
        var i = pos;
        while (i > 0) : (i -= 1) self.order[i] = self.order[i - 1];
        self.order[0] = slot;
    }

    fn pushRun(self: *Reservation, value: Path.View, solved: ?*const Path.KnotTable, fp: ?u32) Error!void {
        self.commands = std.math.add(usize, self.commands, value.len) catch return error.InvalidPath;
        self.scalars = std.math.add(usize, self.scalars, value.scalarCount()) catch return error.InvalidPath;
        const slot: u8 = if (self.len < capacity) blk: {
            const next = self.len;
            self.len += 1;
            break :blk next;
        } else self.order[capacity - 1];
        self.commands_ptrs[slot] = value.commands;
        self.recent[slot] = .{ .segments = value, .knots = solved, .fingerprint = fp };
        var i: usize = self.len - 1;
        while (i > 0) : (i -= 1) self.order[i] = self.order[i - 1];
        self.order[0] = slot;
    }

    fn includeCrossBank(self: *Reservation, value: Path.View, solved: ?*const Path.KnotTable) Error!Path.View {
        self.cross_bank = true;
        var fp: ?u32 = null;
        for (self.order[0..self.len], 0..) |slot, pos| {
            const run = &self.recent[slot];
            if (run.segments.len != value.len) continue;
            const matched = if (run.segments.sameStart(value))
                run.knotsHold(solved)
            else if (run.segments.data == value.data)
                // Same bank, distinct range: skip reading scalar data in the
                // sizing pass. By LRU stack-distance inclusion, copy-time
                // content matching can only hit more often, never under-reserve.
                false
            else blk: {
                if (fp == null) fp = fingerprint(value);
                if (run.fingerprint == null) run.fingerprint = fingerprint(run.segments);
                break :blk run.holds(value, fp.?, solved);
            };
            if (matched) {
                self.promoteOrder(pos);
                return value;
            }
        }
        try self.pushRun(value, solved, fp);
        return value;
    }

    fn includeWithKnots(self: *Reservation, value: Path.View, knots: ?*const Path.KnotTable) Error!Path.View {
        const solved = normalizedKnots(knots);
        if (value.len == 0 and solved == null) return value;
        if (!self.cross_bank) {
            if (self.bank == null) self.bank = value.data;
            if (self.bank == value.data) {
                var hit = false;
                for (self.commands_ptrs[0..self.len]) |ptr| {
                    if (ptr == value.commands) {
                        hit = true;
                        break;
                    }
                }
                if (hit) {
                    for (self.order[0..self.len], 0..) |slot, pos| {
                        const run = self.recent[slot];
                        if (run.segments.commands == value.commands and run.segments.len == value.len and run.knotsHold(solved)) {
                            self.promoteOrder(pos);
                            return value;
                        }
                    }
                }
                try self.pushRun(value, solved, null);
                return value;
            }
        }
        return self.includeCrossBank(value, solved);
    }

    pub fn reserve(self: Reservation) Error!void {
        try self.target.segments.ensureUnusedCapacity(self.target.allocator, self.commands, self.scalars);
    }
};
