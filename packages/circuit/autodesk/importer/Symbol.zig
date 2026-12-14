//! Resolve one drawing into native drawing instructions and named anchors.
//! ATTDEF geometry belongs to a definition. ATTRIB coordinates already
//! include their INSERT transform, so never apply that transform twice.
const std = @import("std");
const dxf = @import("dxf.zig");
const geo = @import("geometry.zig");
const Bytes = dxf.Bytes;
const Record = dxf.Record;
const Point = dxf.Point;
const Frame = geo.Frame;
const Symbol = @This();

a: std.mem.Allocator,
drawing: dxf.Drawing,
out: *std.json.Stringify,
art: @import("Art.zig"),
names: std.StringHashMapUnmanaged(usize) = .empty,
anchors: std.ArrayList(Anchor) = .empty,
hidden: std.array_hash_map.String(Bytes) = .empty,
shapes: usize = 0,
fields: usize = 0,
ports: usize = 0,

const Anchor = struct { name: Bytes, point: Point, port: bool };
pub const Kind = enum { drawing, attributes, spacer };

fn connection(tag: Bytes) bool {
    // 0 is the non-orthogonal connection variant.
    if (tag.len < 7 or tag[0] != 'X' or std.mem.findScalar(u8, "01248", tag[1]) == null) return false;
    return std.mem.startsWith(u8, tag[2..], "TERM") and (std.ascii.isDigit(tag[6]) or tag[6] == '_');
}

fn distinct(self: *Symbol, tag: Bytes) !Bytes {
    const result = try self.names.getOrPut(self.a, tag);
    if (!result.found_existing) result.value_ptr.* = 0;
    result.value_ptr.* += 1;
    if (result.value_ptr.* == 1) return tag;
    return self.a.print("{s}#{d}", .{ tag, result.value_ptr.* });
}

fn attribute(self: *Symbol, r: Record, f: Frame) !void {
    const tag = r.text(2);
    const name = try self.distinct(tag);
    if (tag.len > 2 and tag[0] == 'X' and std.ascii.isDigit(tag[1])) {
        const port = connection(tag);
        if (port) self.ports += 1;
        try self.anchors.append(self.a, .{ .name = name, .point = f.at(try r.point(10)), .port = port });
    }
    if (try r.integer(70) & 1 == 0) {
        try self.text(r, f, name);
        self.fields += 1;
    } else {
        try self.hidden.put(self.a, name, r.text(1));
    }
}

fn text(self: *Symbol, r: Record, f: Frame, tag: Bytes) !void {
    var body = r.text(1);
    var x = try r.integer(72);
    var y = try r.integer(if (r.is("TEXT")) 73 else 74);
    var angle = try r.num(50, 0);
    var aspect = try r.num(41, 1);
    const origin = try r.point(10);
    var pos = origin;
    if (r.is("MTEXT")) {
        const attachment = try r.integer(71);
        if (attachment == 0 or attachment > 9 or r.get(3) != null) return error.UnsupportedMText;
        x = (attachment - 1) % 3;
        y = 3 - (attachment - 1) / 3;
        aspect = 1;
        if (r.get(11) != null) {
            const dir = try r.point(11);
            angle = std.math.radiansToDegrees(std.math.atan2(dir[1], dir[0]));
        }
        // Font selection in the single-run MTEXT found in this library.
        if (std.mem.startsWith(u8, body, "{\\F") and std.mem.endsWith(u8, body, "}")) {
            const split = std.mem.findScalar(u8, body, ';') orelse return error.InvalidMText;
            body = body[split + 1 .. body.len - 1];
        }
    } else {
        if (x != 0 or y != 0) pos = try r.point(11);
        if (x == 4) {
            x = 1;
            y = 2;
        }
        if (x > 2 or y > 3) return error.UnknownTextAlignment;
    }
    try self.art.label(.{
        .tag = tag,
        .body = body,
        .origin = f.at(origin),
        .at = f.at(pos),
        .height = try r.required(40) * f.scale,
        .x = x,
        .y = y,
        .angle = angle + f.angle,
        .aspect = aspect,
    });
}

fn visit(self: *Symbol, records: []const Record, f: Frame, depth: usize, has_attributes: bool) anyerror!void {
    if (depth > 32) return error.CyclicBlock;
    var i: usize = 0;
    while (i < records.len) : (i += 1) {
        const r = records[i];
        errdefer std.debug.print("entity {s} handle {s} tag {s}\n", .{ r.kind, r.text(5), r.text(2) });
        if (try r.num(230, 1) != 1 or try r.num(210, 0) != 0 or try r.num(220, 0) != 0 or try r.num(30, 0) != 0) return error.NotPlanar;
        if (r.is("INSERT")) {
            const block = self.drawing.blocks.get(r.text(2)) orelse return error.UnknownBlock;
            try self.visit(block.records, try f.nested(r, block.base), depth + 1, try r.integer(66) != 0);
        } else if (r.is("ATTDEF") or r.is("ATTRIB")) {
            if (r.is("ATTDEF") and has_attributes and try r.integer(70) & 2 == 0) continue;
            try self.attribute(r, f);
        } else if (r.is("TEXT") or r.is("MTEXT")) {
            try self.text(r, f, "");
            self.shapes += 1;
        } else if (!r.is("SEQEND")) {
            try geo.emit(self.a, &self.art, self.drawing, records, &i, f);
            self.shapes += 1;
        }
    }
}

pub fn write(self: *Symbol, records: []const Record) !Kind {
    try self.out.beginObject();
    try self.out.objectField("items");
    try self.out.beginArray();
    try self.visit(records, .{}, 0, false);
    try self.art.emit(self.out);
    try self.out.endArray();
    try self.out.objectField("anchors");
    try self.out.write(self.anchors.items);
    const kind: Kind = if (self.shapes > 0) .drawing else if (records.len > 0) .attributes else .spacer;
    try self.out.objectField("kind");
    try self.out.write(@tagName(kind));
    try self.out.objectField("metadata");
    try self.out.beginObject();
    for (self.hidden.keys(), self.hidden.values()) |key, value| {
        try self.out.objectField(key);
        try self.out.write(value);
    }
    try self.out.endObject();
    try self.out.endObject();
    return kind;
}

test "only wire terminals are ports" {
    for ([_]Bytes{ "X0TERM01", "X1TERM02", "X4TERM_", "X8TERM01L", "X2TERM01P" }) |v| try std.testing.expect(connection(v));
    for ([_]Bytes{ "X1LINK", "TERM01", "X1TERMDESC01", "X4ERM03", "X1TERM", "X1PIN01" }) |v| try std.testing.expect(!connection(v));
}
