//! Pick one public path per declaration before collecting any examples.
//! A module may follow its re-exports in the book. Prefer its own entry
//! when reachable and otherwise keep the first public spelling.
const std = @import("std");
const ModuleGraph = @import("../../language/ModuleGraph.zig");
const builtins = @import("../../language/builtin.zig");
const Identity = ModuleGraph.lexical.Identity;
const Index = @This();

const Context = struct {
    pub fn hash(_: Context, id: Identity) u64 {
        return std.hash.Wyhash.hash(id.module, id.name);
    }
    pub fn eql(_: Context, a: Identity, b: Identity) bool {
        return ModuleGraph.lexical.sameIdentity(a, b);
    }
};

pub const Entry = struct {
    path: []const u8,
    doc: ?ModuleGraph.ExportDoc,
};
arena: std.mem.Allocator,
modules: []?[]const u8,
entries: std.HashMapUnmanaged(Identity, Entry, Context, 80) = .empty,

pub fn init(arena: std.mem.Allocator, graph: *const ModuleGraph) !Index {
    var index: Index = .{ .arena = arena, .modules = try arena.alloc(?[]const u8, graph.units.items.len) };
    @memset(index.modules, null);
    try index.visit(graph, 0, "");
    return index;
}

pub fn path(self: Index, unit: u32, name: []const u8) ![]const u8 {
    const prefix = self.modules[unit].?;
    return if (prefix.len == 0) name else self.arena.print("{s}.{s}", .{ prefix, name });
}

fn visit(self: *Index, graph: *const ModuleGraph, module: u32, prefix: []const u8) !void {
    self.modules[module] = prefix;
    const unit = graph.units.items[module];
    for (unit.public_names.keys(), unit.public_names.values()) |name, symbol| {
        const id = symbol.identity;
        const route = try self.path(module, name);
        const slot = try self.entries.getOrPut(self.arena, id);
        const owned = switch (id.kind) {
            .builtin => unit.native_namespace != null and builtins.identity(id.name).?.namespace == unit.native_namespace,
            .namespace => false,
            else => id.module == module,
        };
        if (!slot.found_existing or owned)
            slot.value_ptr.* = .{ .path = route, .doc = symbol.doc };
        if (id.kind == .namespace and self.modules[id.module] == null)
            try self.visit(graph, id.module, route);
    }
}
