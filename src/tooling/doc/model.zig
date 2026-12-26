//! Documentation model types and fenced Huak code-block scanner shared by
//! extraction (`extract.zig`) and Typst template rendering (`render_typst.zig`).
const std = @import("std");

/// Either an image file or a content value supplied by the host.
pub const Figure = union(enum) { file: []const u8, input: []const u8 };

pub const Metadata = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    description: ?[]const u8 = null,
    license: ?[]const u8 = null,
    repository: ?[]const u8 = null,
};

pub const ItemKind = enum {
    structure,
    function,
    expand_block,
    value,
    precedence,
    namespace,
    builtin,

    pub fn label(self: ItemKind) []const u8 {
        return switch (self) {
            .structure => "struct",
            .function => "fn",
            .expand_block => "expand_block",
            .value => "value",
            .precedence => "precedence",
            .namespace => "module",
            .builtin => "builtin",
        };
    }
};

pub const FieldDoc = struct {
    name: []const u8,
    type_str: []const u8,
    default_str: ?[]const u8 = null,
    positional: bool = false,
    doc: ?[]const u8 = null,
};

pub const CommandDoc = struct {
    syntax: []const u8,
    signature: ?[]const u8 = null,
    doc: ?[]const u8 = null,
};

pub const Item = struct {
    name: []const u8,
    path: []const u8 = "",
    reference: ?[]const u8 = null,
    kind: ItemKind,
    signature: []const u8,
    doc: ?[]const u8 = null,
    fields: []const FieldDoc = &.{},
    mixfix: []const []const u8 = &.{},
    commands: []const CommandDoc = &.{},
    submodule: ?*const ModuleDoc = null,
};

pub const ModuleDoc = struct {
    name: []const u8,
    doc: ?[]const u8 = null,
    items: []const Item = &.{},
};

pub const ExampleKind = enum {
    check,
    render,
    ignore,

    /// Map a fenced code block language tag in `///` / `//!` doc markup to its
    /// Huak example handling mode, or null for non-Huak fences.
    pub fn fromFenceTag(tag: []const u8) ?ExampleKind {
        if (std.mem.eql(u8, tag, "example")) return .render;
        if (std.mem.eql(u8, tag, "huak")) return .check;
        if (std.mem.eql(u8, tag, "huak-ignore")) return .ignore;
        return null;
    }
};

pub const Example = struct {
    id: usize,
    owner: []const u8,
    kind: ExampleKind,
    code: []const u8,
};

pub const PackageDoc = struct {
    meta: Metadata,
    root: ModuleDoc,
    examples: []const Example,
};

pub const Fence = struct {
    kind: ExampleKind,
    tag: []const u8,
    code: []const u8,
    /// Byte offsets inside the doc text covering the full fenced block (including delimiters).
    start: usize,
    end: usize,
};

/// Scan Typst doc markup for fenced Huak code blocks (`huak`, `example`, `huak-ignore`).
pub const FenceIterator = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn next(self: *FenceIterator) ?Fence {
        while (self.pos < self.text.len) {
            const line_start = self.pos;
            const nl = std.mem.findScalarPos(u8, self.text, line_start, '\n');
            const line_end = nl orelse self.text.len;
            const next_pos = if (nl) |i| i + 1 else self.text.len;
            const line = std.mem.trimEnd(u8, self.text[line_start..line_end], "\r");
            const trimmed = std.mem.trimStart(u8, line, " \t");
            self.pos = next_pos;
            if (!std.mem.startsWith(u8, trimmed, "```")) continue;
            const tag = std.mem.trim(u8, trimmed[3..], " \t");
            const kind = ExampleKind.fromFenceTag(tag) orelse continue;
            const code_start = self.pos;
            var code_end = self.text.len;
            var block_end = self.text.len;
            while (self.pos < self.text.len) {
                const c_start = self.pos;
                const c_nl = std.mem.findScalarPos(u8, self.text, c_start, '\n');
                const c_end = c_nl orelse self.text.len;
                const c_next = if (c_nl) |i| i + 1 else self.text.len;
                const c_line = std.mem.trim(u8, self.text[c_start..c_end], " \t\r");
                self.pos = c_next;
                if (std.mem.eql(u8, c_line, "```")) {
                    code_end = if (c_start > code_start and self.text[c_start - 1] == '\n') c_start - 1 else c_start;
                    if (code_end > code_start and self.text[code_end - 1] == '\r') code_end -= 1;
                    block_end = c_end;
                    break;
                }
            }
            return .{
                .kind = kind,
                .tag = tag,
                .code = self.text[code_start..@max(code_start, code_end)],
                .start = line_start,
                .end = block_end,
            };
        }
        return null;
    }
};
