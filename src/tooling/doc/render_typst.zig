//! Generates self-contained Typst documentation source from an extracted
//! `PackageDoc` by embedding `template.typ` and emitting structured calls to
//! its template functions (`huak_doc`, `huak_item`, `huak_example`, `huak_code`).
const std = @import("std");
const model = @import("model.zig");
const PackageDoc = model.PackageDoc;
const ModuleDoc = model.ModuleDoc;
const Item = model.Item;
const FenceIterator = model.FenceIterator;

const raw_template = @embedFile("template.typ");
const preview_marker = "\n// @huak-doc-preview";

/// Return the reusable preamble of `template.typ` with its standalone VS Code
/// preview section stripped.
pub fn templatePreamble() []const u8 {
    if (std.mem.find(u8, raw_template, preview_marker)) |idx| {
        return raw_template[0..idx];
    }
    return raw_template;
}

/// Figure references are indexed by `example.id - 1`. A null entry leaves the code
/// unillustrated. Pass `&.{}` to show only code throughout the document.
pub fn renderTypst(
    allocator: std.mem.Allocator,
    pkg: PackageDoc,
    figures: []const ?model.Figure,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var cursor: usize = 0;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const syntax = try @import("../editor_grammar.zig").sublimeSyntax(scratch.allocator());
    try out.writer.writeAll("#set raw(syntaxes: bytes(");
    try writeTypstString(&out.writer, syntax);
    try out.writer.writeAll("))\n");
    try writeHeader(&out.writer, pkg.meta);
    try writeModule(&out.writer, pkg.root, 1, figures, &cursor);
    std.debug.assert(cursor == pkg.examples.len);
    return out.toOwnedSlice();
}

fn writeHeader(w: *std.Io.Writer, meta: model.Metadata) !void {
    try w.writeAll(templatePreamble());
    try w.writeAll("\n\n#show: huak_doc.with(\n  name: ");
    try writeTypstString(w, meta.name);
    if (meta.version) |ver| {
        try w.writeAll(",\n  version: ");
        try writeTypstString(w, ver);
    }
    if (meta.description) |desc| {
        try w.writeAll(",\n  description: ");
        try writeTypstString(w, desc);
    }
    if (meta.license) |lic| {
        try w.writeAll(",\n  license: ");
        try writeTypstString(w, lic);
    }
    if (meta.repository) |repo| {
        try w.writeAll(",\n  repository: ");
        try writeTypstString(w, repo);
    }
    try w.writeAll(",\n)\n\n");
}

fn writeModule(
    w: *std.Io.Writer,
    mod: ModuleDoc,
    heading_level: usize,
    figures: []const ?model.Figure,
    cursor: *usize,
) std.Io.Writer.Error!void {
    if (mod.doc) |doc_text| {
        if (heading_level > 1) try w.writeAll("#huak_group[\n");
        try writeDocMarkup(w, doc_text, figures, cursor);
        if (heading_level > 1) try w.writeAll("\n]");
        try w.writeAll("\n\n");
    }
    if (heading_level == 1 and mod.items.len != 0 and mod.items[0].kind == .namespace) {
        try w.writeAll("#huak_modules()\n\n");
    }
    for (mod.items) |item| {
        try writeItem(w, item, heading_level + 1, figures, cursor);
    }
}

fn writeItem(
    w: *std.Io.Writer,
    item: Item,
    heading_level: usize,
    figures: []const ?model.Figure,
    cursor: *usize,
) !void {
    try w.print("#huak_item(\n  level: {d},\n  name: ", .{@min(heading_level, 6)});
    try writeTypstString(w, item.name);
    try w.writeAll(",\n  path: ");
    try writeTypstString(w, item.path);
    if (item.reference) |reference| {
        try w.writeAll(",\n  reference: ");
        try writeTypstString(w, reference);
    }
    try w.writeAll(",\n  kind: ");
    try writeTypstString(w, item.kind.label());
    try w.writeAll(",\n  signature: ");
    try writeTypstString(w, item.signature);

    if (item.mixfix.len != 0) {
        try w.writeAll(",\n  mixfix: (");
        for (item.mixfix) |form| {
            try writeTypstString(w, form);
            try w.writeAll(", ");
        }
        try w.writeByte(')');
    }

    if (item.doc) |doc_text| {
        try w.writeAll(",\n  doc: [\n");
        try writeDocMarkup(w, doc_text, figures, cursor);
        try w.writeAll("\n  ]");
    }

    if (item.fields.len != 0) {
        try w.writeAll(",\n  fields: (\n");
        for (item.fields) |field| {
            try w.writeAll("    (name: ");
            try writeTypstString(w, field.name);
            try w.writeAll(", type: ");
            try writeTypstString(w, field.type_str);
            try w.writeAll(", default: ");
            if (field.default_str) |def| try writeTypstString(w, def) else try w.writeAll("none");
            try w.print(", positional: {}, doc: [", .{field.positional});
            if (field.doc) |doc_text| {
                try writeDocMarkup(w, doc_text, figures, cursor);
            }
            try w.writeAll("]),\n");
        }
        try w.writeAll("  )");
    }

    if (item.commands.len != 0) {
        try w.writeAll(",\n  commands: (\n");
        for (item.commands) |cmd| {
            try w.writeAll("    (syntax: ");
            try writeTypstString(w, cmd.syntax);
            try w.writeAll(", signature: ");
            if (cmd.signature) |cmd_sig| try writeTypstString(w, cmd_sig) else try w.writeAll("none");
            try w.writeAll(", doc: [");
            if (cmd.doc) |cmd_doc| {
                try writeDocMarkup(w, cmd_doc, figures, cursor);
            }
            try w.writeAll("]),\n");
        }
        try w.writeAll("  )");
    }

    try w.writeAll(",\n)\n\n");

    if (item.submodule) |sub| {
        try writeModule(w, sub.*, heading_level, figures, cursor);
    }
}

/// Emit Typst doc markup verbatim, replacing ```example``` blocks with
/// `#huak_example(code, asset)` when rendered and other Huak fences with
/// `#huak_code(code)`.
fn writeDocMarkup(
    w: *std.Io.Writer,
    doc_text: []const u8,
    figures: []const ?model.Figure,
    cursor: *usize,
) !void {
    var it: FenceIterator = .{ .text = doc_text };
    var pos: usize = 0;
    while (it.next()) |fence| {
        try w.writeAll(doc_text[pos..fence.start]);
        const ex_index = cursor.*;
        cursor.* += 1;
        const asset = if (fence.kind == .render and ex_index < figures.len) figures[ex_index] else null;
        if (asset) |figure| {
            try w.writeAll("#huak_example(");
            try writeTypstString(w, fence.code);
            try w.writeAll(", ");
            switch (figure) {
                .file => |path| try writeTypstString(w, path),
                .input => |key| {
                    // Measure without the column's width constraint. A scale
                    // specified as an absolute length measures in the column
                    // first, which can hide overflow of a wider drawing.
                    try w.writeAll("layout(size => { let fig = sys.inputs.at(");
                    try writeTypstString(w, key);
                    try w.writeAll(")\n  scale(100% * (size.width / measure(fig).width), reflow: true, fig) })");
                },
            }
            try w.writeByte(')');
        } else {
            try w.writeAll("#huak_code(");
            try writeTypstString(w, fence.code);
            try w.writeByte(')');
        }
        pos = fence.end;
    }
    try w.writeAll(doc_text[pos..]);
}

fn writeTypstString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |ch| switch (ch) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

test "template.typ strips its preview section cleanly" {
    const preamble = templatePreamble();
    try std.testing.expect(preamble.len < raw_template.len);
    try std.testing.expect(std.mem.find(u8, preamble, preview_marker) == null);
    try std.testing.expect(std.mem.find(u8, preamble, "huak-template-preview") == null);
    try std.testing.expect(std.mem.find(u8, preamble, "#let huak_doc(") != null);
}

test "renderTypst emits template calls with side-by-side examples" {
    const pkg: PackageDoc = .{
        .meta = .{ .name = "demo", .version = "1.0.0", .description = "Demo pkg" },
        .root = .{
            .name = "demo",
            .doc = "Intro $alpha + beta$.\n\n```example\ndefault picture(20pt, 20pt)\n```",
            .items = &.{.{
                .name = "Dot",
                .kind = .structure,
                .signature = "struct Dot(r: length = 2pt)\nend",
                .doc = "A circle dot.",
                .mixfix = &.{"dot <r>"},
            }},
        },
        .examples = &.{.{
            .id = 1,
            .owner = "demo",
            .kind = .render,
            .code = "default picture(20pt, 20pt)",
        }},
    };
    const rendered = try renderTypst(std.testing.allocator, pkg, &.{.{ .file = "assets/example-001.svg" }});
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "#show: huak_doc.with(") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "#set raw(syntaxes: bytes(") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "file_extensions: [huak]") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "#huak_example(\"default picture(20pt, 20pt)\", \"assets/example-001.svg\")") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "Intro $alpha + beta$.") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "dot <r>") != null);
    const native = try renderTypst(std.testing.allocator, pkg, &.{.{ .input = "named \"figure\"" }});
    defer std.testing.allocator.free(native);
    try std.testing.expect(std.mem.find(u8, native, "sys.inputs.at(\"named \\\"figure\\\"\")") != null);
    try std.testing.expect(std.mem.find(u8, native, "assets/example-") == null);
}
