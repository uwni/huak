//! Compare the four supported symbols to a local KiCad 10 Device library.
//! Only numeric coordinates reach the Huak fixture. No CAD data is required
//! to render a schematic or to run the regular package tests.
const std = @import("std");
const Bytes = []const u8;
const Point = [2]f64;

// KiCad writes unit definitions as sub-symbols indented by two tabs.
// Restrict this reader to that format and fail if the expected fields change.
fn unit(source: Bytes, comptime name: Bytes) !Bytes {
    const marker = "\n\t\t(symbol \"" ++ name ++ "\"";
    const offset = std.mem.find(u8, source, marker) orelse return error.MissingKiCadUnit;
    const data = source[offset + marker.len ..];
    return data[0 .. std.mem.find(u8, data, "\n\t\t)") orelse return error.IncompleteKiCadUnit];
}

fn number(s: Bytes) !f64 {
    const value = try std.fmt.parseFloat(f64, s);
    if (!std.math.isFinite(value)) return error.InvalidCoordinate;
    return value;
}

fn points(data: Bytes, result: []Point) !void {
    var count: usize = 0;
    var tokens = std.mem.tokenizeAny(u8, data, " \t\n\r()");
    while (tokens.next()) |field| {
        if (!std.mem.eql(u8, field, "xy") and !std.mem.eql(u8, field, "start") and
            !std.mem.eql(u8, field, "mid") and !std.mem.eql(u8, field, "end") and
            !std.mem.eql(u8, field, "at")) continue;
        if (count == result.len) return error.ExtraKiCadPoint;
        const x = try number(tokens.next() orelse return error.MissingX);
        const y = try number(tokens.next() orelse return error.MissingY);
        result[count] = .{ -y, x };
        count += 1;
    }
    if (count != result.len) return error.MissingKiCadPoint;
}

fn pinLength(data: Bytes) !f64 {
    var parts = std.mem.splitSequence(u8, data, "(length ");
    _ = parts.first();
    var lengths: [2]f64 = undefined;
    for (&lengths) |*length| {
        const item = parts.next() orelse return error.MissingPinLength;
        length.* = try number(item[0 .. std.mem.findScalar(u8, item, ')') orelse return error.InvalidPin]);
    }
    if (lengths[0] != lengths[1] or parts.next() != null) return error.AsymmetricPins;
    return lengths[0];
}

fn check(w: *std.Io.Writer, comptime expression: Bytes, p: Point) !void {
    try w.print("near(" ++ expression ++ ", ({d}mm, {d}mm))\n", .{ p[0], p[1] });
}

pub fn checks(a: std.mem.Allocator, source: Bytes) !Bytes {
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    try w.writeAll(
        \\import "@uwni/circuit" as c
        \\import assertions.assert
        \\import geometry.point_at
        \\import object.bounds
        \\fn near(actual:vec2, expected:vec2)
        \\    assert(math.norm(actual-expected) < 0.000001mm, "KiCad library coordinate mismatch")
        \\end
        \\
    );
    inline for (.{ "R", "C", "L", "R_US" }) |name| {
        const body = try unit(source, name ++ "_0_1");
        const ends = try unit(source, name ++ "_1_1");
        var pins: [2]Point = undefined;
        try points(ends, &pins);
        const length = try pinLength(ends);
        try w.writeAll("node" ++ name ++ " := c.kicad(\"Device:" ++ name ++ "\")\n" ++
            "p" ++ name ++ " := (node" ++ name ++ ".content ?? picture()).paths\n");
        try check(w, "node" ++ name ++ ".anchors[0].point", pins[0]);
        try check(w, "node" ++ name ++ ".anchors[1].point", pins[1]);
        const first = Point{ pins[0][0] + length, pins[0][1] };
        const last = Point{ pins[1][0] - length, pins[1][1] };
        if (comptime std.mem.eql(u8, name, "R") or std.mem.eql(u8, name, "C")) {
            const n = if (comptime std.mem.eql(u8, name, "R")) 2 else 4;
            var pts: [n]Point = undefined;
            try points(body, &pts);
            if (n == 2) {
                try check(w, "bounds(pR[0])[0]", .{ pts[1][0], pts[0][1] });
                try check(w, "bounds(pR[0])[1]", .{ pts[0][0], pts[1][1] });
            } else {
                for (pts, 0..) |p, i| try w.print("near(point_at(pC[{d}], {d}), ({d}mm, {d}mm))\n", .{ i / 2, i % 2, p[0], p[1] });
            }
            try check(w, "point_at(p" ++ name ++ "[len(p" ++ name ++ ")-2], 1)", first);
            try check(w, "point_at(p" ++ name ++ "[len(p" ++ name ++ ")-1], 0)", last);
        } else {
            const curve = "p" ++ name ++ "[0]";
            try check(w, "point_at(" ++ curve ++ ", 1)", first);
            try check(w, "point_at(" ++ curve ++ ", len(" ++ curve ++ ")-1)", last);
            if (comptime std.mem.eql(u8, name, "L")) {
                var pts: [12]Point = undefined;
                try points(body, &pts);
                for (pts, 0..) |p, i| try w.print("near(point_at(pL[0], {d}), ({d}mm, {d}mm))\n", .{ 1 + 2 * (i / 3) + i % 3, p[0], p[1] });
            } else {
                var pts: [19]Point = undefined;
                try points(body, &pts);
                // The file splits the zigzag into five polylines. Its
                // intermediate baseline crossings lie halfway along a leg.
                const times = [_]f64{ 2, 1, 2, 3, 3.5, 4, 4.5, 4.5, 5, 5.5, 6, 6.5, 6.5, 7, 7.5, 8, 9, 9, 10 };
                for (pts, times) |p, t| try w.print("near(point_at(pR_US[0], {d}), ({d}mm, {d}mm))\n", .{ t, p[0], p[1] });
            }
        }
    }
    return out.written();
}
