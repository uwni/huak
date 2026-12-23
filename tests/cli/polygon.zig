const h = @import("harness.zig");

pub fn run(ctx: *h.Harness) !void {
    _ = try ctx.fixture("polygon/lib/regions");
    const drawing = try ctx.fixture("polygon/drawing");
    _ = try ctx.command("check", drawing, &.{}, true);
    const code = try ctx.command("disassemble", drawing, &.{}, true);
    try h.contains(code.stdout, "call_builtin");
    try h.contains(code.stdout, "regions.huak");
    _ = try ctx.command("run", drawing, &.{ "--output", "polygon.svg", "--output", "pic=polygon.pdf" }, true);
    _ = try ctx.svg("polygon.svg");
    try h.contains(try ctx.pdfText("polygon.pdf", false), "Native polygon regions Ω");
    for ([_]struct { name: []const u8, mode: []const u8 = "run", expression: []const u8, message: []const u8 }{
        .{ .name = "open_boolean", .expression = "region_union(path((0,0),(1mm,0)),a)", .message = "OpenPath" },
        .{ .name = "open_offset", .expression = "offset(path((0,0),(1mm,0)),1mm)", .message = "OpenPath" },
        .{ .name = "open_region", .expression = "clip_region(path((0,0),(1mm,0)),(0,0),(2mm,2mm))", .message = "OpenPath" },
        .{ .name = "zero_tolerance", .expression = "region_union(a,b,tolerance:0mm)", .message = "InvalidTolerance" },
        .{ .name = "negative_tolerance", .expression = "clip_lines(path((0,0),(1mm,0)),(0,0),(2mm,2mm),tolerance:-1mm)", .message = "InvalidTolerance" },
        .{ .name = "fill_rule", .expression = "region_xor(a,b,tolerance:0.001mm,fill_rule:\"unknown\")", .message = "InvalidFillRule" },
        .{ .name = "offset_fill_rule", .expression = "offset(a,1mm,join:\"round\",miter_limit:4,tolerance:0.001mm,fill_rule:\"unknown\")", .message = "InvalidFillRule" },
        .{ .name = "clip_fill_rule", .expression = "clip_region(a,(0,0),(10mm,10mm),tolerance:0.001mm,fill_rule:\"unknown\")", .message = "InvalidFillRule" },
        .{ .name = "offset_join", .expression = "offset(a,1mm,join:\"unknown\")", .message = "InvalidJoin" },
        .{ .name = "stroke_cap", .expression = "stroke_path(a,1mm,cap:\"unknown\")", .message = "InvalidCap" },
        .{ .name = "stroke_join", .expression = "stroke_path(a,1mm,cap:\"butt\",join:\"unknown\")", .message = "InvalidJoin" },
        .{ .name = "miter_limit", .expression = "offset(a,1mm,join:\"miter\",miter_limit:0.5)", .message = "InvalidMiterLimit" },
        .{ .name = "negative_width", .expression = "stroke_path(a,-1mm)", .message = "InvalidWidth" },
        .{ .name = "region_rectangle", .expression = "clip_region(a,(5mm,5mm),(1mm,1mm))", .message = "InvalidRectangle" },
        .{ .name = "line_rectangle", .expression = "clip_lines(a,(5mm,5mm),(1mm,1mm))", .message = "InvalidRectangle" },
        .{ .name = "delta_dimension", .mode = "check", .expression = "offset(a,1deg)", .message = "expected length, found angle" },
        .{ .name = "width_dimension", .mode = "check", .expression = "stroke_path(a,1deg)", .message = "expected length, found angle" },
        .{ .name = "tolerance_dimension", .mode = "check", .expression = "region_union(a,b,tolerance:1deg)", .message = "expected length, found angle" },
        .{ .name = "rectangle_dimension", .expression = "clip_region(a,(1deg,1deg),(2deg,2deg))", .message = "DimensionMismatch" },
    }) |case| {
        const source = try ctx.fmt("import paint.{{rectangle, path}};import geometry.{{region_union, region_xor, offset, clip_region, clip_lines}};import pen.stroke_path;a:=rectangle((0,0),10mm,10mm); b:=rectangle((5mm,0),10mm,10mm)\nresult:={s}\n", .{case.expression});
        const file = try ctx.script(try ctx.fmt("polygon/invalid_{s}", .{case.name}), source);
        const failure = try ctx.command(case.mode, file, &.{}, false);
        try h.contains(failure.stderr, try ctx.fmt("{s}:2:", .{file}));
        try h.contains(failure.stderr, case.message);
        try h.output(failure, "");
    }
}
