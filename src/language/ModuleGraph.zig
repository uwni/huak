//! File-independent source graph. The host resolves paths and owns filesystem policy.
const std = @import("std");
const ast = @import("ast.zig");
const Parser = @import("Parser.zig");
const source = @import("source.zig");
const builtins = @import("builtin.zig");
pub const lexical = @import("scope.zig");
const Namespace = builtins.Namespace;
const loading = @import("module_graph/loading.zig");
pub const packages = @import("module_graph/packages.zig");

pub const ResolvedSource = struct { name: []const u8, source: []const u8 };
pub const ImportResolver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub inline fn resolve(self: ImportResolver, allocator: std.mem.Allocator, importer: []const u8, path: []const u8) anyerror!ResolvedSource {
        return self.vtable.resolve(self.ptr, allocator, importer, path);
    }

    pub inline fn package(self: ImportResolver, allocator: std.mem.Allocator, importer: []const u8, path: []const u8, failure: *?source.Diagnostic) anyerror!ResolvedSource {
        const resolvePackage = self.vtable.package orelse return error.PackagesUnsupported;
        return resolvePackage(self.ptr, allocator, importer, path, failure);
    }

    pub const VTable = struct {
        /// A quoted file path, relative to the importing module's name.
        resolve: *const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8) anyerror!ResolvedSource,
        /// A package path, `@namespace/name`, for the importing module's name.
        /// On failure the host may set the diagnostic to say why: one with a
        /// source file is reported there, for instance at a manifest field,
        /// and one without at the import. Hosts without packages leave it out.
        package: ?*const fn (*anyopaque, std.mem.Allocator, []const u8, []const u8, *?source.Diagnostic) anyerror!ResolvedSource = null,
    };
};

pub const Import = struct { scope: Parser.ScopeId, form: ast.ImportForm, initializer: u32, target: u32, span: source.Span };
/// A single-name export can document its own spelling of an existing symbol.
/// Keep that source location on the export route, separate from the definition.
pub const ExportDoc = struct { module: u32, span: source.Span };
pub const PublicSymbol = struct {
    identity: lexical.Identity,
    mixfix: lexical.Forms = .{ &.{}, &.{} },
    doc: ?ExportDoc = null,
};
pub const Unit = struct {
    pub const value_export = "value";
    index: u32,
    name: []const u8,
    source_text: []const u8,
    script: ast.Script,
    headers: Parser.Headers,
    scopes: []lexical.Symbols,
    imports: std.ArrayList(Import) = .empty,
    public_names: std.array_hash_map.String(PublicSymbol) = .empty,
    loading: bool = true,
    native_namespace: ?Namespace = null,
    file_value: ?@import("data.zig").FileValue = null,
    root_import: ?source.Span = null,

    pub fn resolver(self: *const Unit) lexical.Resolver {
        return .{ .headers = &self.headers, .symbols = self.scopes };
    }
    pub fn resolverAt(self: *const Unit, position: usize) lexical.Resolver {
        return .{ .headers = &self.headers, .symbols = self.scopes, .position = position };
    }
    pub fn scopeAt(self: *const Unit, offset: usize) Parser.ScopeId {
        return self.headers.scopeAt(offset);
    }

    /// The resolved target module index of the import statement starting at `span_start`.
    pub fn importTargetAt(self: *const Unit, span_start: usize) ?u32 {
        for (self.imports.items) |entry| if (entry.span.start == span_start) return entry.target;
        return null;
    }

    /// The exported templates headed by this word, for calls written with
    /// the module's namespace.
    pub fn publicTemplates(self: *const Unit, allocator: std.mem.Allocator, head: []const u8, role: usize) ![]const Parser.MixfixLookup.Binding {
        const scoped = self.scopes[0].get(head) orelse return &.{};
        var found: std.ArrayList(Parser.MixfixLookup.Binding) = .empty;
        for (scoped.operators[role]) |binding| {
            if (self.public_names.get(binding.name)) |entry| if (carries(entry.mixfix[role], binding.form)) {
                try found.append(allocator, .{ .form = binding.form.*, .target = binding.name });
                continue;
            };
            // A module can re-export the same callable under a different name.
            var exports = self.public_names.iterator();
            while (exports.next()) |entry| if (carries(entry.value_ptr.mixfix[role], binding.form)) {
                try found.append(allocator, .{ .form = binding.form.*, .target = entry.key_ptr.* });
                break;
            };
        }
        return found.items;
    }

    fn carries(forms: []const *const ast.MixfixForm, form: *const ast.MixfixForm) bool {
        return std.mem.findScalar(*const ast.MixfixForm, forms, form) != null;
    }
};
const ModuleGraph = @This();

allocator: std.mem.Allocator,
syntax: std.mem.Allocator,
options: Parser.Options,
resolver: ?ImportResolver,
diagnostic: *?source.Diagnostic,
units: std.ArrayList(*Unit) = .empty,
compound_heads: std.array_hash_map.String(void) = .empty,
order: std.ArrayList(u32) = .empty,
names: std.StringHashMapUnmanaged(u32) = .{},
active_root_import: ?source.Span = null,

pub fn init(allocator: std.mem.Allocator, syntax: std.mem.Allocator, options: Parser.Options, resolver: ?ImportResolver, diagnostic: *?source.Diagnostic) ModuleGraph {
    return .{ .allocator = allocator, .syntax = syntax, .options = options, .resolver = resolver, .diagnostic = diagnostic };
}
pub fn root(self: *ModuleGraph, name: []const u8, text: []const u8) !void {
    _ = try loading.load(self, .{ .name = name, .source = text }, 0, null);
}

/// An imported name can carry documentation specific to this route. A local
/// or shadowed member must not inherit a same-named export's comment.
pub fn memberDoc(self: *const ModuleGraph, member: lexical.Member) ?ExportDoc {
    if (member.module >= self.units.items.len) return null;
    const entry = self.units.items[member.module].public_names.get(member.name) orelse return null;
    return if (lexical.sameIdentity(entry.identity, member.identity)) entry.doc else null;
}

/// Namespaces remain compile-time references to canonical modules.
pub fn exportedNamespace(self: *const ModuleGraph, module: u32, name: []const u8) ?u32 {
    if (module >= self.units.items.len) return null;
    const exported = self.units.items[module].public_names.get(name) orelse return null;
    return if (exported.identity.kind == .namespace) exported.identity.module else null;
}
pub fn resolveNamespaceAt(self: *const ModuleGraph, unit: *const Unit, initial: Parser.ScopeId, name: []const u8, position: usize) ?u32 {
    var parts = std.mem.splitScalar(u8, name, '.');
    var target = unit.resolverAt(position).namespace(initial, parts.first()) orelse return null;
    while (parts.next()) |part| target = self.exportedNamespace(target, part) orelse return null;
    return target;
}

pub fn fail(self: *ModuleGraph, unit: *const Unit, span: source.Span, comptime format: []const u8, args: anytype) error{LanguageError} {
    const detail = source.Diagnostic.set(self.diagnostic, span, format, args);
    detail.setSource(unit.name, unit.source_text);
    return error.LanguageError;
}

test "exported namespaces retain canonical identities through nested imports" {
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8) !ResolvedSource {
            if (std.mem.eql(u8, path, "package")) return .{ .name = "package.huak", .source =
            \\import "tools" as tools
            \\export tools
            \\import "private" as hidden
            \\export fn ordinary()->int;return 1;end
            };
            if (std.mem.eql(u8, path, "tools")) return .{ .name = "tools.huak", .source =
            \\import math as numeric
            \\export numeric
            \\mixfix(wrap) wrap _ with _ in unary
            \\export fn wrap(x:int,extra:int=0)->int;return x+extra;end
            };
            if (std.mem.eql(u8, path, "private")) return .{ .name = "private.huak", .source = "export secret:=1" };
            return error.MissingModule;
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var context: u8 = 0;
    var diagnostic: ?source.Diagnostic = null;
    var graph = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, .{ .ptr = &context, .vtable = &.{ .resolve = Resolver.resolve } }, &diagnostic);
    try graph.root("root.huak",
        \\import "package".tools as first
        \\import "package".tools as second
        \\import "package".tools.numeric.{sin as sine, PI as pi}
        \\import "package".tools.*
        \\export first, second
        \\value:=wrap 2
        \\import "package" as package
        \\qualified:=package.tools.wrap 3
        \\templated:=package.tools.wrap 4 with 0
    );
    const unit = graph.units.items[0];
    const first = unit.public_names.get("first").?.identity;
    const second = unit.public_names.get("second").?.identity;
    try std.testing.expectEqual(lexical.Kind.namespace, first.kind);
    try std.testing.expect(lexical.sameIdentity(first, second));
    try std.testing.expectEqualStrings("tools.huak", first.name);
    try std.testing.expectEqual(first.module, unit.resolver().namespace(0, "first").?);
    const numeric = graph.resolveNamespaceAt(unit, 0, "first.numeric", std.math.maxInt(usize)).?;
    try std.testing.expectEqual(Namespace.math, graph.units.items[numeric].native_namespace.?);
    try std.testing.expectEqual(numeric, graph.exportedNamespace(first.module, "numeric").?);
    try std.testing.expectEqual(numeric, unit.imports.items[2].target);
    try std.testing.expectEqualStrings("package.huak", graph.units.items[unit.imports.items[2].initializer].name);
    try std.testing.expect(unit.resolver().callable(0, "sine").member != null);
    try std.testing.expect(unit.resolver().readable(0, "pi").?.imported == .member);
    try std.testing.expect(unit.resolver().callable(0, "wrap").member.?.mixfix[0].len != 0);
    const qualified = unit.script.statements[7].value.assignment.value.value.mixfix_call;
    try std.testing.expectEqualStrings("package.tools", qualified.operator.namespace.?);
    const templated = unit.script.statements[8].value.assignment.value.value.mixfix_call;
    try std.testing.expectEqualStrings("package.tools", templated.operator.namespace.?);
    try std.testing.expect(graph.resolveNamespaceAt(unit, 0, "first.hidden", std.math.maxInt(usize)) == null);
    try std.testing.expect(graph.resolveNamespaceAt(unit, 0, "first.wrap", std.math.maxInt(usize)) == null);

    const invalid = [_][]const u8{
        "import \"package\".hidden.secret",
        "import \"package\".ordinary.member",
        "import \"package\".tools.numeric.private",
        "import \"package\".tools as first;first:=1",
        "import \"package\".tools as first;import \"package\".tools.numeric as first",
    };
    for (invalid) |input| {
        var rejected = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, .{ .ptr = &context, .vtable = &.{ .resolve = Resolver.resolve } }, &diagnostic);
        try std.testing.expectError(error.LanguageError, rejected.root("rejected.huak", input));
        try std.testing.expect(diagnostic != null);
    }
}

fn namespaceAllocationCase(allocator: std.mem.Allocator) !void {
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: []const u8) !ResolvedSource {
            return .{ .name = "package.huak", .source = "import math as numeric;export numeric" };
        }
    };
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var context: u8 = 0;
    var diagnostic: ?source.Diagnostic = null;
    var graph = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, .{ .ptr = &context, .vtable = &.{ .resolve = Resolver.resolve } }, &diagnostic);
    try graph.root("root.huak", "import \"package\".numeric.{sin as sine, PI};import \"package\".numeric as numeric;export numeric");
    try std.testing.expect(graph.resolveNamespaceAt(graph.units.items[0], 0, "numeric", std.math.maxInt(usize)) != null);
}

test "namespace paths and exports release every partial allocation" {
    try namespaceAllocationCase(std.testing.allocator);
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), namespaceAllocationCase, .{});
}

test {
    _ = @import("module_graph/loading.zig");
    _ = packages;
    _ = @import("tests/module_graph/packages.zig");
    _ = @import("module_graph/symbols.zig");
    _ = @import("module_graph/exports.zig");
    _ = @import("module_graph/MixfixContext.zig");
    _ = @import("tests/module_graph/records.zig");
    _ = @import("tests/module_graph/native.zig");
}
