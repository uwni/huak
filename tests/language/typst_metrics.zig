//! typ.metrics: the font metrics of the text style typ content starts in.
const std = @import("std");
const t = std.testing;
const huak = @import("huak");
const typst = @import("libtypst");
const l = huak.language;
const options = @import("test_options");
const harness = @import("harness.zig");

/// The metrics a typ.metrics value holds, in points.
fn held(runtime: *const l.Runtime, value: l.types.Value) !typst.TextMetrics {
    try t.expect(value == .handle and value.handle.kind == .font_metrics);
    return runtime.font_metrics.items[value.handle.index];
}

test "typ.metrics follows the typ.show rules in scope as typ content does" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    const source =
        \\import assertions.assert
        \\plain: font_metrics := typ.metrics
        \\assert(plain.size == 11pt and plain.descender < 0pt and plain.x_height > 0pt)
        \\large := typ.module[#let style(body) = { set text(size: 22pt); body }]
        \\small := typ.module[#let style(body) = { set text(size: 8pt); body }]
        \\bold := typ.module[#let style(body) = strong(body)]
        \\shown := block
        \\    typ.show large.style
        \\    return typ.metrics
        \\end
        \\// The rule nearer the content takes precedence, as for typ content.
        \\nested := block
        \\    typ.show large.style
        \\    inner := block
        \\        typ.show small.style
        \\        return typ.metrics
        \\    end
        \\    return inner
        \\end
        \\assert(nested.size == 8pt)
        \\strong := block
        \\    typ.show bold.style
        \\    return typ.metrics
        \\end
        \\// A rule applies only within its block.
        \\assert(typ.metrics.size == 11pt)
    ;
    var program = try harness.compile(&library, source);
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try harness.execute(&machine);
    // The style a show rule sets is the one Typst setup code sets.
    var engine = try typst.Engine.init(&library, .{});
    defer engine.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "plain", "" },
        .{ "shown", "set text(size: 22pt)" },
        .{ "strong", "show: strong" },
    }) |case| {
        const expected = try engine.textMetrics(.{ .source = "", .preamble = case[1] });
        try t.expectEqual(expected, try held(&runtime, machine.getGlobal(case[0]).?));
    }
    const plain = try held(&runtime, machine.getGlobal("plain").?);
    try t.expectEqual(@as(f64, 22), (try held(&runtime, machine.getGlobal("shown").?)).size);
    try t.expect((try held(&runtime, machine.getGlobal("strong").?)).x_height != plain.x_height);
}

test "typ.metrics has the five length fields and needs a library that reports them" {
    var library = try typst.Library.open(options.library_path);
    defer library.deinit();
    var diagnostic: ?l.compiler.Diagnostic = null;
    try t.expectError(error.LanguageError, l.compiler.compile(t.allocator, "x := typ.metrics.width", "fields.huak", .{ .source_parser = .init(&library) }, &diagnostic));
    try t.expect(std.mem.find(u8, diagnostic.?.text(), "font_metrics has no member 'width'") != null);
    library.capabilities = library.capabilities.? & ~@as(u64, typst.c.TYPST_CAP_TEXT_METRICS);
    var program = try harness.compile(&library, "x := typ.metrics");
    defer program.deinit();
    var runtime = try l.Runtime.init(t.allocator, t.allocator, &library, .{});
    defer runtime.deinit();
    var machine = try l.Machine.init(t.allocator, &program, runtime.host(), .{});
    defer machine.deinit();
    try t.expectError(error.RuntimeFailed, machine.execute(&.{}));
    try t.expect(std.mem.find(u8, machine.failure.?.native_message, "libtypst does not report text metrics") != null);
}
