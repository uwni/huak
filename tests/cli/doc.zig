//! Process-level acceptance of native figures in paged docs, embedded SVG in
//! HTML, snippet checks, and example diagnostics.
const std = @import("std");
const h = @import("harness.zig");
const t = std.testing;

pub fn run(context: *h.Harness) !void {
    const dir = context.temporary.dir;
    try dir.createDirPath(t.io, "pkg/pkg");
    try context.write("pkg/huak.zon",
        \\.{
        \\    .name = "shapes",
        \\    .version = "0.2.0",
        \\    .description = "Tiny documented demo package.",
        \\    .license = "MIT",
        \\}
        \\
    );
    try context.write("pkg/pkg/core.huak",
        \\import paint.at
        \\
        \\/// A styled badge with radius $r$.
        \\export struct Badge(
        \\    /// Radius of the circle.
        \\    radius: length = 6pt,
        \\)
        \\    /// Fill color.
        \\    fill: color = color.rgb(0.2, 0.4, 0.8)
        \\    /// Internal tag hidden from public docs.
        \\    _kind: string = "badge"
        \\end
        \\
        \\/// Draw a `Badge` on a fresh picture.
        \\///
        \\/// ```example
        \\/// import "@self/shapes".*
        \\/// default render_badge(badge radius 10pt)
        \\/// ```
        \\export fn render_badge(b: Badge) -> picture
        \\    p := picture(40pt, 40pt)
        \\    object.append(p, object.fill(geometry.circle((20pt, 20pt), b.radius), b.fill))
        \\    object.append(p, at(typ[Ink42], (4pt, 2pt)))
        \\    p
        \\end
        \\
    );
    try context.write("pkg/shapes.huak",
        \\//! Documented shape helpers with math $pi r^2$.
        \\
        \\export import "pkg/core.huak".{Badge, render_badge}
        \\
        \\mixfix(Badge) badge radius _ in unary
        \\
        \\/// Default unit size.
        \\export UNIT: length := 10pt
        \\
        \\/// Check-only snippet.
        \\///
        \\/// ```huak
        \\/// import "@self/shapes".UNIT
        \\/// doubled := UNIT * 2
        \\/// ```
        \\export fn twice(x: length) -> length
        \\    x * 2
        \\end
        \\
    );

    const pkg_dir = try context.path("pkg");
    const pdf_out = try context.path("out/shapes.pdf");
    const html_out = try context.path("out/shapes.html");
    const typ_out = try context.path("src/shapes.typ");

    // A regular file prevents the PDF and HTML exporters from staging figures
    // in an assets directory alongside the document.
    try dir.createDirPath(t.io, "out");
    try context.write("out/assets", "occupied");

    // 1. `--check` validates docs, ```huak```, ```example```, and Typst compilation without writing files.
    _ = try context.invoke(&.{ "doc", pkg_dir, "--check", "--libtypst", context.library }, true);
    try context.absent("out/shapes.pdf");

    // 2. The figure label shares the body font. An imported PDF would
    // introduce a second subset even though both use the same typeface.
    _ = try context.invoke(&.{ "doc", pkg_dir, "--output", pdf_out, "--libtypst", context.library }, true);
    const pdf_bytes = try context.read("out/shapes.pdf");
    try t.expect(std.mem.startsWith(u8, pdf_bytes, "%PDF-"));
    try t.expect(pdf_bytes.len > 1000);
    // Only the body of render_badge supplies the label.
    try h.contains(try context.pdfText("out/shapes.pdf", false), "Ink42");
    const fonts = try context.process(&.{ "pdffonts", pdf_out });
    try t.expect(fonts.term == .exited and fonts.term.exited == 0);
    try t.expectEqual(1, std.mem.count(u8, fonts.stdout, "+LibertinusSerif-Regular"));

    // 3. HTML output emits native MathML and embeds rendered example SVG.
    _ = try context.invoke(&.{ "doc", pkg_dir, "--output", html_out, "--libtypst", context.library }, true);
    const html_bytes = try context.read("out/shapes.html");
    try t.expect(std.mem.startsWith(u8, html_bytes, "<!DOCTYPE html>"));
    try h.contains(html_bytes, "<math");
    try h.contains(html_bytes, "badge radius");
    try h.contains(html_bytes, "<code data-lang=\"huak\">UNIT: length <span");
    try h.contains(html_bytes, ">10pt</span></code>");
    try h.contains(html_bytes, ">import</span>");
    try t.expect(std.mem.find(u8, html_bytes, "_kind") == null);
    try t.expect(std.mem.find(u8, html_bytes, "data:image/svg+xml") != null or std.mem.find(u8, html_bytes, "<svg") != null);
    try h.excludes(html_bytes, "data:application/pdf");
    try t.expectEqualStrings("occupied", try context.read("out/assets"));
    try context.absent("assets");
    try context.absent("pkg/assets");

    // 4. Typst source output writes `.typ` and rendered asset file.
    _ = try context.invoke(&.{ "doc", pkg_dir, "--output", typ_out, "--libtypst", context.library }, true);
    const typ_bytes = try context.read("src/shapes.typ");
    try h.contains(typ_bytes, "#set raw(syntaxes: bytes(");
    try h.contains(typ_bytes, "scope: source.huak");
    try h.contains(typ_bytes, "UNIT: length = 10pt");
    try h.contains(typ_bytes, "#huak_example(");
    try h.contains(typ_bytes, "\"assets/example-001.pdf\"");
    try h.excludes(typ_bytes, "Ink42");
    const asset_pdf = try context.read("src/assets/example-001.pdf");
    try t.expect(std.mem.startsWith(u8, asset_pdf, "%PDF-"));
    try h.contains(try context.pdfText("src/assets/example-001.pdf", false), "Ink42");
    try context.absent("src/assets/example-001.svg");
    try context.absent("src/assets/example-002.pdf");

    // 5. Broken ```huak``` example fails `--check` with a clear diagnostic.
    try context.write("pkg/broken.huak",
        \\/// Broken doc example.
        \\///
        \\/// ```huak
        \\/// bad: int := "not an int"
        \\/// ```
        \\export fn ok() -> int 1 end
        \\
    );
    const broken_file = try context.path("pkg/broken.huak");
    const failed = try context.invoke(&.{ "doc", broken_file, "--check", "--libtypst", context.library }, false);
    try h.contains(failed.stderr, "doc example #1");

    // 6. `--no-examples` skips executing ```example``` blocks and omits rendered assets.
    const no_ex_typ = try context.path("out_no_ex/shapes.typ");
    _ = try context.invoke(&.{ "doc", pkg_dir, "--no-examples", "--output", no_ex_typ, "--libtypst", context.library }, true);
    const no_ex_bytes = try context.read("out_no_ex/shapes.typ");
    try t.expect(std.mem.find(u8, no_ex_bytes, "#huak_example(") == null);
    try context.absent("out_no_ex/assets/example-001.pdf");
    try context.absent("out_no_ex/assets/example-001.svg");

    // 7. Malformed sibling `huak.zon` in single-file mode surfaces its diagnostic instead of being ignored.
    try dir.createDirPath(t.io, "badpkg");
    try context.write("badpkg/huak.zon", ".{ .name = \"badpkg\", .bogus = 1 }\n");
    try context.write("badpkg/badpkg.huak", "export x := 1\n");
    const bad_file = try context.path("badpkg/badpkg.huak");
    const bad_manifest = try context.invoke(&.{ "doc", bad_file, "--check", "--libtypst", context.library }, false);
    try h.contains(bad_manifest.stderr, "bogus");

    // 8. A native module at the top of page two exercises the running header.
    const chapters = try context.script("chapters",
        \\//! Introduction.
        \\//! #pagebreak()
        \\export import math
    );
    _ = try context.invoke(&.{ "doc", chapters, "--check", "--libtypst", context.library }, true);

    // 9. Animated figures remain live in HTML. Paged targets need an explicit frame.
    const motion = try context.script("motion",
        \\//! ```example
        \\//! import paint.*
        \\//! import animating.*
        \\//! p := picture(44,22)
        \\//! dot := append(p,fill(circle((10,11),7),color.rgb(0,0,1)))
        \\//! animating p do
        \\//!     +animate dot translate to (24,0) over 1
        \\//! end
        \\//! default p
        \\//! ```
        \\export unit := 1
    );
    _ = try context.invoke(&.{ "doc", motion, "--format", "html", "--check", "--libtypst", context.library }, true);
    for ([_][]const u8{ "pdf", "typst" }) |format| {
        const animated = try context.invoke(&.{ "doc", motion, "--format", format, "--check", "--libtypst", context.library }, false);
        try h.contains(animated.stderr, "doc example #1");
        try h.contains(animated.stderr, "animation.snapshot");
    }
}
