//! Public value declarations share source defaults and type spelling in
//! package documentation, hover and completion details.
const std = @import("std");
const ast = @import("../../language/ast.zig");
const sig = @import("signature.zig");
const Query = @import("../definition/Query.zig");
const compiler = @import("../../language/compiler.zig");

pub const Types = []const std.StringHashMapUnmanaged([]const u8);
pub const TypeSource = union(enum) {
    checked: Types,
    hover: std.mem.Allocator,
    completion,
};

pub const Binding = struct { signature: []const u8, callable: bool = false };

pub fn format(
    arena: std.mem.Allocator,
    query: Query,
    name: []const u8,
    original: []const u8,
    annotation: ?ast.Annotation,
    value: ?*const ast.Expr,
    types: TypeSource,
) !Binding {
    if (value) |expr| {
        if (try sig.formatPartialCall(arena, query, name, expr)) |partial|
            return .{ .signature = partial, .callable = true };
    }
    const unit = query.unit;
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll(name);
    if (annotation) |ann| {
        try out.writer.writeAll(": ");
        try ann.writeSource(&out.writer, unit.source_text);
    } else {
        // A completion request visits many candidates, so never recheck the
        // graph per candidate. Incomplete edits must still yield a hover.
        const checked: Types = switch (types) {
            .checked => |known| known,
            .completion => &.{},
            .hover => |allocator| compiler.checkGraphExportTypes(allocator, arena, query.graph) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => &.{},
            },
        };
        if (unit.index < checked.len) {
            if (checked[unit.index].get(original)) |inferred| try out.writer.print(": {s}", .{inferred});
        }
    }
    if (value) |expr| {
        try out.writer.writeAll(" = ");
        try sig.writeDefault(&out.writer, unit.source_text, expr.span);
    }
    return .{ .signature = try out.toOwnedSlice() };
}
