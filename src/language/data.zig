//! Files imported as a single value. Data is decoded at compile time, while
//! Typst source borrows the Program's buffer until the module initializer runs.
const std = @import("std");
const csvzero = @import("csvzero");
const types = @import("types.zig");
const Value = types.Value;
const Allocator = std.mem.Allocator;

pub const FileValue = union(enum) {
    constant: Value,
    typst_module: []const u8,

    pub fn valueType(self: FileValue) types.Type {
        return switch (self) {
            .constant => |value| value.valueType(),
            .typst_module => .typst_module,
        };
    }
};

pub const Format = enum {
    json,
    csv,
    typ,

    pub fn fromPath(path: []const u8) ?Format {
        const ext = std.Io.Dir.path.extension(path);
        return if (ext.len > 1) std.meta.stringToEnum(Format, ext[1..]) else null;
    }

    pub fn decode(format: Format, memory: Allocator, source: []const u8, offset: *usize) !FileValue {
        const bom = "\xef\xbb\xbf";
        const start: usize = if (std.mem.startsWith(u8, source, bom)) bom.len else 0;
        defer offset.* += start;
        const contents = source[start..];
        switch (format) {
            .json => {
                var scanner = std.json.Scanner.initCompleteInput(memory, contents);
                defer scanner.deinit();
                defer offset.* = scanner.cursor;
                const value = try jsonValue(memory, &scanner, try jsonToken(memory, &scanner), 0);
                if (try jsonToken(memory, &scanner) != .end_of_document) return error.SyntaxError;
                return .{ .constant = value };
            },
            .csv => return .{ .constant = try csvRows(memory, contents, offset) },
            .typ => {
                if (!std.unicode.utf8ValidateSlice(contents)) return error.InvalidUtf8;
                return .{ .typst_module = contents };
            },
        }
    }
};

fn jsonToken(memory: Allocator, scanner: *std.json.Scanner) !std.json.Token {
    return scanner.nextAllocMax(memory, .alloc_if_needed, scanner.input.len);
}

fn jsonValue(memory: Allocator, scanner: *std.json.Scanner, token: std.json.Token, depth: usize) anyerror!Value {
    switch (token) {
        .null => return .unit,
        .true, .false => return .{ .boolean = token == .true },
        .string, .allocated_string => |bytes| return .{ .string = bytes },
        .number, .allocated_number => |bytes| return switch (std.json.Value.parseFromNumberSlice(bytes)) {
            .integer => |n| .{ .int = n },
            .float => |n| .{ .number = n },
            else => error.NumberOutOfRange,
        },
        .array_begin => {
            if (depth > 256) return error.NestingTooDeep;
            var items: types.List.Storage = .{};
            errdefer items.deinit(memory);
            while (true) {
                const next = try jsonToken(memory, scanner);
                if (next == .array_end) return types.templateList(memory, items);
                try items.append(memory, try jsonValue(memory, scanner, next, depth + 1));
            }
        },
        .object_begin => {
            if (depth > 256) return error.NestingTooDeep;
            const dict = try memory.create(types.Dict);
            dict.* = .{};
            while (true) {
                const key = switch (try jsonToken(memory, scanner)) {
                    .object_end => return .{ .dict = dict },
                    .string, .allocated_string => |bytes| bytes,
                    else => return error.SyntaxError,
                };
                const slot = try dict.entries.getOrPut(memory, key);
                if (slot.found_existing) return error.DuplicateField;
                slot.value_ptr.* = try jsonValue(memory, scanner, try jsonToken(memory, scanner), depth + 1);
            }
        },
        else => return error.SyntaxError,
    }
}

fn csvRows(memory: Allocator, source: []const u8, offset: *usize) !Value {
    var reader = std.Io.Reader.fixed(source);
    var iterator = csvzero.Iterator.init(&reader);
    var rows: std.ArrayList(types.List) = .empty;
    var row: std.ArrayList([]const u8) = .empty;
    while (reader.seek < source.len) {
        offset.* = reader.seek;
        const field = try iterator.next();
        const text = try csvText(memory, field, source[offset.*..reader.seek]);
        try row.append(memory, text);
        if (field.last_column) {
            const entry = try types.templateList(memory, .fromOwnedSlice(.string, try row.toOwnedSlice(memory)));
            try rows.append(memory, entry.list);
        }
    }
    // A delimiter at EOF introduces a final empty field.
    if (row.items.len != 0) {
        try row.append(memory, "");
        const entry = try types.templateList(memory, .fromOwnedSlice(.string, try row.toOwnedSlice(memory)));
        try rows.append(memory, entry.list);
    }
    return types.templateList(memory, .fromOwnedSlice(.list, try rows.toOwnedSlice(memory)));
}

fn csvText(memory: Allocator, parsed: csvzero.Iterator.Field, consumed: []const u8) ![]const u8 {
    var field = parsed;
    if (field.data.ptr != consumed.ptr) {
        // csv-zero can accept a stray CR after a closing quote or consume an
        // escaped quote as the closing quote at EOF. Verify the field boundary.
        if (consumed[0] != '"' or field.data.len + 2 > consumed.len) return error.InvalidQuotes;
        const suffix = consumed[field.data.len + 1 ..];
        if (suffix[0] != '"') return error.InvalidQuotes;
        const ending = suffix[1..];
        if (ending.len != 0 and !std.mem.eql(u8, ending, ",") and !std.mem.eql(u8, ending, "\n") and !std.mem.eql(u8, ending, "\r\n")) return error.InvalidQuotes;
        const trailing = field.data.len - std.mem.trimEnd(u8, field.data, "\"").len;
        if (trailing % 2 != 0) return error.InvalidQuotes;
    }
    if (!std.unicode.utf8ValidateSlice(field.data)) return error.InvalidUtf8;
    if (field.needs_unescape) field.data = try memory.dupe(u8, field.data);
    return field.unescaped();
}

fn expectTemplateColumn(memory: Allocator, format: Format, bytes: []const u8) !*const types.List.Storage {
    var offset: usize = 0;
    const file = try format.decode(memory, bytes, &offset);
    try std.testing.expect(file == .constant);
    try std.testing.expect(file.constant == .list);
    try std.testing.expect(file.constant.list == .template);
    return file.constant.list.template;
}

test "JSON and CSV data imports decode into immutable homogeneous template columns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const memory = arena.allocator();

    const floats = try expectTemplateColumn(memory, .json, "[1.5, 2.5, 3.5]");
    try std.testing.expect(floats.column == .number);
    try std.testing.expectEqualSlices(f64, &.{ 1.5, 2.5, 3.5 }, floats.column.number.items);

    const ints = try expectTemplateColumn(memory, .json, "[1, 2, 3]");
    try std.testing.expect(ints.column == .int);

    const bools = try expectTemplateColumn(memory, .json, "[true, false, true]");
    try std.testing.expect(bools.column == .boolean);

    const nulls = try expectTemplateColumn(memory, .json, "[null, null]");
    try std.testing.expect(nulls.column == .unit and nulls.len() == 2);

    const mixed = try expectTemplateColumn(memory, .json, "[1, 2.5, \"x\"]");
    try std.testing.expect(mixed.column == .mixed and mixed.len() == 3);

    const nested = try expectTemplateColumn(memory, .json, "[[1, 2], [3, 4]]");
    try std.testing.expect(nested.column == .list);
    try std.testing.expect(nested.get(0).list == .template and nested.get(0).list.template.column == .int);

    const csv = try expectTemplateColumn(memory, .csv, "\xef\xbb\xbfa,b\r\n1,\"two,\"\"2\"\"\"\r\n3,");
    try std.testing.expect(csv.column == .list and csv.len() == 3);
    for (0..3) |r| {
        const row = csv.get(r).list;
        try std.testing.expect(row == .template and row.template.column == .string and row.len() == 2);
    }
    try std.testing.expectEqualStrings("two,\"2\"", csv.get(1).list.get(1).string);
    try std.testing.expectEqualStrings("", csv.get(2).list.get(1).string);
}

test "empty JSON arrays and CSV files decode as empty list views" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Format{ .json, .csv }, [_][]const u8{ "[]", "" }) |format, bytes| {
        var offset: usize = 0;
        const file = try format.decode(arena.allocator(), bytes, &offset);
        try std.testing.expect(file == .constant and file.constant == .list);
        const list = file.constant.list;
        try std.testing.expect(list == .view);
        try std.testing.expectEqual(0, list.len());
    }
}

test "imported JSON and CSV template constants materialize independently across executions" {
    const compiler = @import("compiler.zig");
    const Machine = @import("Machine.zig");
    const ModuleGraph = @import("ModuleGraph.zig");
    const source = @import("source.zig");
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: Allocator, _: []const u8, path: []const u8) !ModuleGraph.ResolvedSource {
            if (std.mem.eql(u8, path, "nums.json")) return .{ .name = "nums.json", .source = "[1.5, 2.5, 3.5]" };
            if (std.mem.eql(u8, path, "rows.csv")) return .{ .name = "rows.csv", .source = "k,v\nalpha,10\nbeta,20" };
            return error.MissingModule;
        }
    };
    var context: u8 = 0;
    var diagnostic: ?source.Diagnostic = null;
    var program = try compiler.compile(std.testing.allocator,
        \\import "nums.json" as nums
        \\import "rows.csv" as rows
        \\initial_len:=len(nums)
        \\nums+="promoted"
        \\rows[0]+="extra"
        \\saved_nums:=nums
        \\saved_rows:=rows
        \\after_len:=len(nums)
        \\row_len:=len(rows[0])
    , "data-import-test.huak", .{ .import_resolver = .{ .ptr = &context, .vtable = &.{ .resolve = Resolver.resolve } } }, &diagnostic);
    defer program.deinit();

    // Execute twice on the same Program: mutations in run 1 must not leak into run 2.
    for (0..2) |_| {
        var machine = try Machine.init(std.testing.allocator, &program, .{}, .{});
        defer machine.deinit();
        _ = try machine.execute(&.{});
        try std.testing.expectEqual(@as(i64, 3), machine.getGlobal("initial_len").?.int);
        try std.testing.expectEqual(@as(i64, 4), machine.getGlobal("after_len").?.int);
        try std.testing.expectEqual(@as(i64, 3), machine.getGlobal("row_len").?.int);
        try std.testing.expect(machine.getGlobal("saved_nums").?.list.owned.values.column == .mixed);
        try std.testing.expect(machine.getGlobal("saved_rows").?.list.get(1).list.owned.values.column == .string);
    }
    // Verify Program constants remain immutable templates.
    var saw_template = false;
    for (program.constants) |constant| if (constant == .list and constant.list == .template) {
        saw_template = true;
    };
    try std.testing.expect(saw_template);

    // Parallel task planning accepts imported template constants.
    var task_program = try compiler.compile(std.testing.allocator,
        \\import "nums.json" as nums
        \\import "rows.csv" as rows
        \\import paint.{picture, draw}
        \\fn plot(scale:float)->picture
        \\    p:=picture(40,40)
        \\    first_val:float:=nums[0]
        \\    object.append(p, draw((0,0)--(first_val*scale,len(rows)*1.0)))
        \\    return p
        \\end
        \\export first:=plot(1.0)
        \\export second:=plot(2.0)
    , "data-import-tasks.huak", .{ .import_resolver = .{ .ptr = &context, .vtable = &.{ .resolve = Resolver.resolve } } }, &diagnostic);
    defer task_program.deinit();
    try std.testing.expect(task_program.task_regions.len > 0);
}
