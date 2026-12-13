//! Build a local symbol library from an unpacked DWG tree and matching
//! AutoCAD DXFOUT files. A missing, duplicate or unhandled part is an error.
const std = @import("std");
const dxf = @import("dxf.zig");
const Symbol = @import("Symbol.zig");
const Bytes = dxf.Bytes;
const cwd = std.Io.Dir.cwd();
const Allocator = std.mem.Allocator;

fn earlier(_: void, x: Bytes, y: Bytes) bool {
    return std.mem.lessThan(u8, x, y);
}

fn paths(a: Allocator, io: std.Io, dir: Bytes, ext: Bytes) ![]Bytes {
    var folder = try cwd.openDir(io, dir, .{ .iterate = true });
    defer folder.close(io);
    var walk = try folder.walk(a);
    defer walk.deinit();
    var result: std.ArrayList(Bytes) = .empty;
    while (try walk.next(io)) |e| {
        if (e.kind == .file and std.ascii.endsWithIgnoreCase(e.path, ext))
            try result.append(a, try a.dupe(u8, e.path));
    }
    std.mem.sort(Bytes, result.items, {}, earlier);
    return result.items;
}

const Entry = struct {
    data: Bytes = "",
    index: Bytes = "",
    individual: bool = false,
};

const Catalog = struct {
    a: Allocator,
    io: std.Io,
    entries: std.array_hash_map.String(Entry) = .empty,
    pool: @import("Art.zig").Pool,
    figures: usize = 0,
    templates: usize = 0,
    spacers: usize = 0,
    terminals: usize = 0,
    named: usize = 0,

    fn add(self: *Catalog, a: Allocator, id: Bytes, drawing: dxf.Drawing, records: []const dxf.Record, individual: bool) !void {
        errdefer std.debug.print("Failed to import {s}\n", .{id});
        const entry = self.entries.getPtr(id) orelse return error.UnexpectedSymbol;
        if (!individual and entry.individual) return;
        if (entry.data.len != 0) return error.DuplicateId;
        // A shared AutoCAD document can resolve same-name blocks or line
        // types to an earlier file. Only use batch records without those.
        if (!individual) for (records) |r| {
            const lt = r.text(6);
            if (r.is("INSERT") or (lt.len != 0 and !std.ascii.eqlIgnoreCase(lt, "CONTINUOUS")))
                return error.NeedIndividualDxf;
        };
        var json = std.Io.Writer.Allocating.init(a);
        var out: std.json.Stringify = .{ .writer = &json.writer };
        var sym: Symbol = .{ .a = a, .drawing = drawing, .out = &out, .art = .{ .a = a, .pool = &self.pool } };
        const kind = try sym.write(records);
        switch (kind) {
            .drawing => self.figures += 1,
            .attributes => self.templates += 1,
            .spacer => self.spacers += 1,
        }
        self.terminals += sym.ports;
        if (sym.ports > 0) self.named += 1;
        var index = std.Io.Writer.Allocating.init(a);
        try index.writer.print("{s}\t{s}\t{d}\t{d}\t{d}\t", .{ id, @tagName(kind), sym.shapes, sym.fields, sym.ports });
        var first = true;
        for (sym.anchors.items) |anchor| if (anchor.port) {
            if (!first) try index.writer.writeByte(' ');
            try index.writer.writeAll(anchor.name);
            first = false;
        };
        try index.writer.writeByte('\n');
        entry.* = .{ .data = try self.a.dupe(u8, json.written()), .index = try self.a.dupe(u8, index.written()), .individual = individual };
    }

    fn load(self: *Catalog, dir: Bytes, individual: bool) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        for (try paths(self.a, self.io, dir, ".dxf")) |file| {
            _ = arena.reset(.free_all);
            const temp = arena.allocator();
            errdefer std.debug.print("DXF file {s}\n", .{file});
            const bytes = try cwd.readFileAlloc(self.io, try std.Io.Dir.path.join(temp, &.{ dir, file }), temp, .limited(64 * 1024 * 1024));
            const drawing = try dxf.parse(temp, bytes);
            if (individual) {
                try self.add(temp, file[0 .. file.len - 4], drawing, drawing.model, true);
            } else {
                for (drawing.blocks.values()) |block| {
                    if (!std.mem.startsWith(u8, block.name, "HUAK_")) continue;
                    const id = try std.mem.replaceOwned(u8, temp, block.name[5..], "@", "/");
                    if (!std.mem.eql(f64, &block.base, &.{ 0, 0 })) return error.NonzeroBase;
                    try self.add(temp, id, drawing, block.records, false);
                }
            }
        }
    }

    fn save(self: *Catalog, dir: Bytes) !void {
        var data = std.Io.Writer.Allocating.init(self.a);
        var index = std.Io.Writer.Allocating.init(self.a);
        try index.writer.writeAll("id\tkind\tentities\tfields\tports\tport_names\n");
        try data.writer.writeAll("{\"elements\":");
        try self.pool.write(&data.writer);
        try data.writer.writeAll(",\"blocks\":{\n");
        for (self.entries.keys(), self.entries.values(), 0..) |id, entry, i| {
            if (entry.data.len == 0) {
                std.debug.print("No DXF for {s}\n", .{id});
                return error.IncompleteLibrary;
            }
            if (i > 0) try data.writer.writeAll(",\n");
            try std.json.Stringify.value(id, .{}, &data.writer);
            try data.writer.writeByte(':');
            try data.writer.writeAll(entry.data);
            try index.writer.writeAll(entry.index);
        }
        try data.writer.writeAll("\n}}\n");
        std.debug.print("{d} placements of {d} unique elements.\n", .{ self.pool.placements, self.pool.definitions.count() });
        try cwd.createDirPath(self.io, dir);
        try cwd.writeFile(self.io, .{ .sub_path = try std.Io.Dir.path.join(self.a, &.{ dir, "index.tsv" }), .data = index.written() });
        try cwd.writeFile(self.io, .{ .sub_path = try std.Io.Dir.path.join(self.a, &.{ dir, "iec-60617.json" }), .data = data.written() });
        std.debug.print("{d} DWGs: {d} drawings, {d} attribute templates, {d} spacers. {d} ports in {d} blocks.\n", .{ self.entries.count(), self.figures, self.templates, self.spacers, self.terminals, self.named });
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4 and args.len != 5) {
        std.debug.print("circuit-import DWG_DIRECTORY DXF_DIRECTORY OUTPUT_DIRECTORY [BATCH_DIRECTORY]\n", .{});
        return error.ExpectedDirectories;
    }
    var catalog: Catalog = .{ .a = a, .io = init.io, .pool = .{ .allocator = a } };
    for (try paths(a, init.io, args[1], ".dwg")) |path| {
        const id = path[0 .. path.len - 4];
        if (catalog.entries.contains(id)) return error.DuplicateDrawing;
        try catalog.entries.put(a, id, .{});
    }
    if (catalog.entries.count() == 0) return error.NoDrawings;
    try catalog.load(args[2], true);
    if (args.len == 5) try catalog.load(args[4], false);
    try catalog.save(args[3]);
}
