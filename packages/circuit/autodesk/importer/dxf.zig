//! ASCII DXF records from AutoCAD's 16-place DXFOUT. Keep repeated codes
//! (knots, vertices, pattern elements) in file order and preserve empty values.
const std = @import("std");
pub const Bytes = []const u8;
pub const Point = [2]f64;

pub const Field = struct {
    code: u16,
    value: Bytes,

    pub fn number(self: Field) !f64 {
        const f = try std.fmt.parseFloat(f64, std.mem.trim(u8, self.value, " \t"));
        if (!std.math.isFinite(f)) return error.InvalidCoordinate;
        return f;
    }
};

pub const Record = struct {
    kind: Bytes,
    fields: []const Field,

    pub fn is(self: Record, kind: Bytes) bool {
        return std.mem.eql(u8, self.kind, kind);
    }

    pub fn get(self: Record, code: u16) ?Field {
        for (self.fields) |f| if (f.code == code) return f;
        return null;
    }

    pub fn text(self: Record, code: u16) Bytes {
        return (self.get(code) orelse return "").value;
    }

    pub fn num(self: Record, code: u16, fallback: f64) !f64 {
        return (self.get(code) orelse return fallback).number();
    }

    pub fn required(self: Record, code: u16) !f64 {
        return (self.get(code) orelse return error.MissingField).number();
    }

    pub fn point(self: Record, code: u16) !Point {
        return .{ try self.required(code), try self.required(code + 10) };
    }

    pub fn integer(self: Record, code: u16) !u32 {
        const f = self.get(code) orelse return 0;
        return std.fmt.parseInt(u32, std.mem.trim(u8, f.value, " \t"), 10);
    }
};

pub const Block = struct { name: Bytes, base: Point, records: []const Record };
pub const Drawing = struct {
    blocks: std.array_hash_map.String(Block) = .empty,
    types: std.StringHashMapUnmanaged([]const f64) = .empty,
    model: []const Record = &.{},
};

pub fn parse(a: std.mem.Allocator, bytes: Bytes) !Drawing {
    var drawing: Drawing = .{};
    var fields: std.ArrayList(Field) = .empty;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 and lines.peek() == null) break;
        const code = try std.fmt.parseInt(u16, std.mem.trim(u8, raw, " \t\r"), 10);
        const value = std.mem.trimEnd(u8, lines.next() orelse return error.MissingValue, "\r");
        try fields.append(a, .{ .code = code, .value = value });
    }
    var records: std.ArrayList(Record) = .empty;
    var i: usize = 0;
    var in_blocks = false;
    var in_model = false;
    var header: ?Record = null;
    var eof = false;
    while (i < fields.items.len) {
        const start = i;
        if (fields.items[i].code != 0) return error.ExpectedEntity;
        i += 1;
        while (i < fields.items.len and fields.items[i].code != 0) i += 1;
        const r: Record = .{ .kind = fields.items[start].value, .fields = fields.items[start + 1 .. i] };
        if (r.is("EOF")) eof = true;
        if (r.is("SECTION")) {
            in_blocks = std.mem.eql(u8, r.text(2), "BLOCKS");
            in_model = std.mem.eql(u8, r.text(2), "ENTITIES");
            continue;
        }
        if (r.is("ENDSEC")) {
            if (in_model) drawing.model = try records.toOwnedSlice(a);
            in_blocks = false;
            in_model = false;
            continue;
        }
        if (in_model and try r.integer(67) == 0) try records.append(a, r);
        if (r.is("LTYPE")) {
            var dashes: std.ArrayList(f64) = .empty;
            for (r.fields) |f| if (f.code == 49) {
                try dashes.append(a, @abs(try f.number()));
            };
            try drawing.types.put(a, r.text(2), dashes.items);
        }
        if (!in_blocks) continue;
        if (r.is("BLOCK")) {
            if (header != null) return error.NestedBlock;
            header = r;
        } else if (r.is("ENDBLK")) {
            const h = header orelse return error.MissingBlock;
            const name = h.text(2);
            if (drawing.blocks.contains(name)) return error.DuplicateBlock;
            try drawing.blocks.put(a, name, .{ .name = name, .base = try h.point(10), .records = try records.toOwnedSlice(a) });
            header = null;
        } else if (header != null) try records.append(a, r);
    }
    if (header != null or !eof) return error.TruncatedDxf;
    return drawing;
}
