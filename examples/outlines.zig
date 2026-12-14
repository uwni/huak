//! Optional artistic lettering: shaped glyphs become editable huak paths while
//! other labels in the same PDF remain native, selectable text.
const std = @import("std");
const typst = @import("libtypst");
const options = @import("host_options");
const language = @import("huak").language;
const outlines = @import("huak").text.outline;
const backend = @import("huak").backend;
const g = @import("huak").core.geometry;
const DisplayList = @import("huak").core.DisplayList;
const Path = @import("huak").core.Path;
const metrics = @import("drawing_scene").metrics;

const captions = [_][]const u8{
    "#text(size: 25pt, fill: ink)[Editable glyph outlines]",
    "#text(size: 92pt, fill: ink)[huak]",
    "#text(size: 32pt, fill: ink)[$integral_0^1 x^2 dif x = 1/3$]",
    "#text(size: 15pt, fill: ink)[Normal label: select and copy this text.]",
    "#text(size: 13pt, fill: ink)[Per-glyph rotation, scale, colour and Bezier control edits in Zig]",
};

const scheme =
    \\import theme
    \\import palette
    \\import colors.alpha
    \\t := theme.light()
    \\paper := t.paper
    \\ink := t.ink
    \\stroke := t.ink.alpha(0.75)
    \\formula := t.primary
    \\glyph := palette.pick.with(t.series)
;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 1 and args.len != 3) {
        std.debug.print("usage: {s} [TYPST_LIBRARY OUTPUT.svg|OUTPUT.pdf]\n", .{args[0]});
        return error.InvalidArguments;
    }
    const output = if (args.len == 3) args[2] else "target/huak-outlines.svg";
    const is_pdf = std.mem.endsWith(u8, output, ".pdf");
    if (!is_pdf and !std.mem.endsWith(u8, output, ".svg")) return error.InvalidOutputFormat;
    var library = try typst.Library.open(if (args.len == 3) args[1] else options.library_path);
    defer library.deinit();

    // Bind the standard palette once and ask it for each glyph's fill.
    var diagnostic: ?language.compiler.Diagnostic = null;
    var program = try language.compiler.compile(allocator, scheme, "outlines.huak", .{ .source_parser = .init(&library) }, &diagnostic);
    defer program.deinit();
    var runtime = try language.Runtime.init(allocator, allocator, &library, .{});
    defer runtime.deinit();
    var machine = try language.Machine.init(allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    const glyph = machine.getGlobal("glyph").?;
    const stroke = try runtime.color(machine.getGlobal("stroke").?);
    const ink = try runtime.color(machine.getGlobal("ink").?);

    var engine = try library.createEngine();
    defer engine.deinit();
    var value = std.mem.zeroes(typst.c.TypstValueInput);
    value.kind = typst.c.TYPST_VALUE_COLOR;
    value.color = .{ .r = ink.r, .g = ink.g, .b = ink.b, .a = ink.a };
    const bindings = [_]typst.c.TypstBinding{.{ .name = .{ .data = "ink", .len = 3 }, .value = &value }};
    var requests: [captions.len]typst.LayoutRequest = undefined;
    for (&requests, captions) |*request, source| request.* = .{ .source = source, .bindings = &bindings };
    var measured: [requests.len]typst.Metrics = undefined;
    var labels = try engine.layoutContent(&requests, &measured, null);
    defer labels.deinit();
    var frames: [measured.len]typst.FrameRef = undefined;
    for (&frames, 0..) |*frame, index| frame.* = try labels.frame(index);
    var batch = outlines.extract(allocator, &labels) catch |err| {
        var message = try library.lastError();
        defer message.deinit();
        std.debug.print("libtypst outlines: {s}\n", .{message.bytes()});
        return err;
    };
    defer batch.deinit();

    var picture = DisplayList.init(allocator);
    defer picture.deinit();
    const width = 680;
    const height = 390;
    var canvas = Path.init(allocator);
    defer canvas.deinit();
    try canvas.moveTo(.zero);
    try canvas.lineTo(.{ .x = width, .y = 0 });
    try canvas.lineTo(.{ .x = width, .y = height });
    try canvas.lineTo(.{ .x = 0, .y = height });
    try canvas.close();
    try picture.fill(canvas, .{ .color = try runtime.color(machine.getGlobal("paper").?) }, .{});
    try picture.labelAtBaseline(0, metrics(measured[0]), .{ .x = 34, .y = 345 }, .{});
    try picture.labelAtBaseline(4, metrics(measured[4]), .{ .x = 34, .y = 316 }, .{});

    for (batch.labels[1].parts, 0..) |*part, index| {
        if (part.path.segmentCount() == 0) continue;
        // These are ordinary huak control points. No call back to Typst is
        // involved in editing or transforming the extracted glyph geometry.
        for (0..part.path.segments.len) |i| {
            if (part.path.segments.tag(i) != .cubic) continue;
            var curve = part.path.segments.get(i).cubic;
            curve.c1.x += 2.5;
            curve.c2.y *= 1.08;
            part.path.segments.set(i, .{ .cubic = curve });
        }
        const phase: f64 = @floatFromInt(index);
        try part.path.transform(g.Transform.scaling(1.12, 1.2 + 0.12 * @sin(phase)).then(g.Transform.rotation(0.07 * @sin(phase + 1))));
        const fill = try machine.invokeFunction(glyph, &.{.{ .int = @intCast(index) }});
        part.style.fill = .{ .color = try runtime.color(fill) };
        part.style.pen = .{ .paint = .{ .color = stroke }, .width = 0.8, .join = .round };
        part.transform = part.transform.then(.{ .e = phase * 7, .f = 9 * @sin(phase * 1.3) });
    }
    try batch.labels[1].addToPicture(&picture, .{ .e = 40, .f = 210 });

    // Retain each formula part's fill/stroke choice and stroke width, including
    // fraction bars, while recolouring and shearing the editable geometry.
    const formula_color = try runtime.color(machine.getGlobal("formula").?);
    for (batch.labels[2].parts) |*part| {
        if (part.style.fill != null) part.style.fill = .{ .color = formula_color };
        if (part.style.pen) |*pen| pen.paint = .{ .color = formula_color };
    }
    try batch.labels[2].addToPicture(&picture, .{ .c = 0.10, .e = 40, .f = 115 });
    try picture.labelAtBaseline(3, metrics(measured[3]), .{ .x = 34, .y = 42 }, .{});
    var document = try backend.submit(allocator, &library, &picture, width, height, .{ .frames = &frames });
    defer document.deinit();
    var bytes = if (is_pdf) try @import("huak").render.exportPdf(allocator, &document) else try document.exportSvg(0);
    defer bytes.deinit();
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = output, .data = bytes.bytes() });
    std.debug.print("editable lettering: {d} labels, {d} bytes at {s}\n", .{ batch.labels.len, bytes.bytes().len, output });
}
