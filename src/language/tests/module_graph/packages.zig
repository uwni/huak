//! Import routing: `@namespace/name` reaches the host's package entry, quoted
//! file paths its file entry, and bare names only the standard library.
const std = @import("std");
const source = @import("../../source.zig");
const ModuleGraph = @import("../../ModuleGraph.zig");
const ResolvedSource = ModuleGraph.ResolvedSource;

const Host = struct {
    file_requests: usize = 0,
    package_requests: usize = 0,
    importer: []const u8 = "",

    /// The manifest `@uwni/broken` is declared in, which locates its failure.
    const manifest = ".{ .dependencies = .{\n    .{ .name = \"@uwni/broken\", .path = \"../broken\" },\n} }";

    fn file(context: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8) !ResolvedSource {
        const self: *Host = @ptrCast(@alignCast(context));
        self.file_requests += 1;
        if (std.mem.eql(u8, path, "local.huak")) return .{ .name = "/project/local.huak", .source = "import \"@uwni/arrows\" as tips\nexport tips" };
        return error.FileNotFound;
    }

    fn package(context: *anyopaque, _: std.mem.Allocator, importer: []const u8, path: []const u8, failure: *?source.Diagnostic) !ResolvedSource {
        const self: *Host = @ptrCast(@alignCast(context));
        self.package_requests += 1;
        self.importer = importer;
        if (std.mem.eql(u8, path, "@uwni/arrows")) return .{ .name = "/packages/arrows/arrows.huak", .source = "export fn head()->int;return 1;end" };
        if (std.mem.eql(u8, path, "@uwni/broken")) {
            const at = std.mem.find(u8, manifest, "\"../broken\"").?;
            source.Diagnostic.set(failure, .{ .start = at, .end = at + "\"../broken\"".len }, "'../broken' holds package 'other', not 'broken'", .{})
                .setSource("/project/huak.zon", manifest);
            return error.PackageNameMismatch;
        }
        if (std.mem.eql(u8, path, "@uwni/missing")) {
            _ = source.Diagnostic.set(failure, .{ .start = 0, .end = 0 }, "not declared in huak.zon", .{});
            return error.PackageNotDeclared;
        }
        if (std.mem.eql(u8, path, "@uwni/verbose")) {
            const full: [380]u8 = @splat('r');
            _ = source.Diagnostic.set(failure, .{ .start = 0, .end = 0 }, "{s}", .{&full});
            return error.PackageManifestNotFound;
        }
        return error.PackageNotDeclared;
    }

    fn resolver(self: *Host) ModuleGraph.ImportResolver {
        return .{ .ptr = self, .vtable = &.{ .resolve = file, .package = package } };
    }
};

test "package paths reach the package resolver and default to the package's name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var host: Host = .{};
    var diagnostic: ?source.Diagnostic = null;
    var graph = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, host.resolver(), &diagnostic);
    try graph.root("/project/figure.huak",
        \\import "@uwni/arrows"
        \\import "@uwni/arrows" as tips
        \\import "@uwni/arrows".{head as tip}
        \\import "@uwni/arrows".*
        \\import "local.huak".tips as relayed
        \\fn f()->int
        \\    import "@uwni/arrows" as local_tips
        \\    return local_tips.head()+tip()+head()
        \\end
    );
    const unit = graph.units.items[0];
    const arrows = unit.resolver().namespace(0, "arrows").?;
    try std.testing.expectEqualStrings("/packages/arrows/arrows.huak", graph.units.items[arrows].name);
    try std.testing.expectEqual(arrows, unit.resolver().namespace(0, "tips").?);
    try std.testing.expectEqual(arrows, unit.resolver().namespace(0, "relayed").?);
    try std.testing.expectEqual(@as(usize, 1), host.file_requests);
    try std.testing.expectEqual(@as(usize, 6), host.package_requests);
    // Each package import is looked up for the module that writes it.
    try std.testing.expectEqualStrings("/project/figure.huak", host.importer);
}

test "malformed package paths and unknown bare names never reach the host" {
    const cases = [_]struct { input: []const u8, message: []const u8 }{
        .{ .input = "import \"@uwni/Arrows\" as tips", .message = "must be '@namespace/name'" },
        .{ .input = "import \"@uwni/arrows/heads.huak\" as heads", .message = "must be '@namespace/name'" },
        .{ .input = "import \"@arrows\" as tips", .message = "must be '@namespace/name'" },
        .{ .input = "import \"@arrows\"", .message = "must be '@namespace/name'" },
        .{ .input = "import \"@uwni/\"", .message = "must be '@namespace/name'" },
        .{ .input = "import \"@-/--help\" as h", .message = "must be '@namespace/name'" },
        .{ .input = "import arrows", .message = "unknown standard library module 'arrows'" },
        .{ .input = "import local.*", .message = "unknown standard library module 'local'" },
    };
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var host: Host = .{};
        var diagnostic: ?source.Diagnostic = null;
        var graph = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, host.resolver(), &diagnostic);
        try std.testing.expectError(error.LanguageError, graph.root("/project/figure.huak", case.input));
        try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), case.message) != null);
        try std.testing.expectEqual(@as(usize, 0), host.file_requests + host.package_requests);
    }
}

test "hosts without packages and failed package lookups are diagnosed at the import" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var host: Host = .{};
    var diagnostic: ?source.Diagnostic = null;
    const files_only: ModuleGraph.ImportResolver = .{ .ptr = &host, .vtable = &.{ .resolve = Host.file } };
    var without = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, files_only, &diagnostic);
    try std.testing.expectError(error.LanguageError, without.root("/project/figure.huak", "import \"@uwni/arrows\""));
    try std.testing.expect(std.mem.find(u8, diagnostic.?.text(), "this host does not resolve packages") != null);
    try std.testing.expectEqual(error.PackagesUnsupported, diagnostic.?.cause.?.module_import);
    // A host that gives no reason leaves its error's name.
    var undeclared = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, host.resolver(), &diagnostic);
    try std.testing.expectError(error.LanguageError, undeclared.root("/project/figure.huak", "import \"@uwni/plot\""));
    try std.testing.expectEqualStrings("cannot import '@uwni/plot': PackageNotDeclared", diagnostic.?.text());
    try std.testing.expectEqual(error.PackageNotDeclared, diagnostic.?.cause.?.module_import);
    try std.testing.expectEqual(@as(usize, 0), host.file_requests);
    // A near-full host diagnostic truncates cleanly instead of collapsing to the capacity fallback.
    var verbose = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, host.resolver(), &diagnostic);
    try std.testing.expectError(error.LanguageError, verbose.root("/project/figure.huak", "import \"@uwni/verbose\""));
    try std.testing.expect(std.mem.startsWith(u8, diagnostic.?.text(), "cannot import '@uwni/verbose': rrr"));
    try std.testing.expect(std.mem.endsWith(u8, diagnostic.?.text(), "..."));
    try std.testing.expectEqual(error.PackageManifestNotFound, diagnostic.?.cause.?.module_import);
}

test "a host's reason is reported in the file it names, or else at the import" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var host: Host = .{};
    var diagnostic: ?source.Diagnostic = null;
    var located = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, host.resolver(), &diagnostic);
    const broken_src = "value:=1\nimport \"@uwni/broken\"";
    try std.testing.expectError(error.LanguageError, located.root("/project/figure.huak", broken_src));
    try std.testing.expectEqualStrings("cannot import '@uwni/broken': '../broken' holds package 'other', not 'broken'", diagnostic.?.text());
    try std.testing.expectEqualStrings("/project/huak.zon", diagnostic.?.fileName().?);
    try std.testing.expectEqual(source.Diagnostic.Position{ .line = 2, .column = 40 }, diagnostic.?.position(""));
    const import_at = std.mem.find(u8, broken_src, "import").?;
    try std.testing.expectEqual(source.Span{ .start = import_at, .end = broken_src.len }, diagnostic.?.root_span.?);
    try std.testing.expectEqual(error.PackageNameMismatch, diagnostic.?.cause.?.module_import);
    var unlocated = ModuleGraph.init(arena.allocator(), arena.allocator(), .{}, host.resolver(), &diagnostic);
    try std.testing.expectError(error.LanguageError, unlocated.root("/project/figure.huak", "value:=1\nimport \"@uwni/missing\""));
    try std.testing.expectEqualStrings("cannot import '@uwni/missing': not declared in huak.zon", diagnostic.?.text());
    try std.testing.expectEqualStrings("/project/figure.huak", diagnostic.?.fileName().?);
    try std.testing.expectEqual(source.Diagnostic.Position{ .line = 2, .column = 1 }, diagnostic.?.position(""));
    try std.testing.expectEqual(error.PackageNotDeclared, diagnostic.?.cause.?.module_import);
}
