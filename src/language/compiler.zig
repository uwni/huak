//! Name/type resolution and lowering to a compact, linear instruction stream.
const std = @import("std");
const ast = @import("ast.zig");
const Parser = @import("Parser.zig");
const source = @import("source.zig");
const bc = @import("bytecode.zig");
const ModuleGraph = @import("ModuleGraph.zig");
const optimizer = @import("optimizer.zig");
const task_plan = @import("tasks/plan.zig");
pub const ResolvedSource = ModuleGraph.ResolvedSource;
pub const ImportResolver = ModuleGraph.ImportResolver;
pub const SourceParser = Parser.SourceParser;
const lowering = @import("compiler/lowering.zig");
const testing = @import("tests/compiler/testing.zig");
const lowerGraph = lowering.lowerGraph;
const ModuleTestSources = testing.ModuleTestSources;
pub const CompileOptions = struct {
    source_parser: anyerror!?SourceParser = null,
    import_resolver: ?ImportResolver = null,
    optimize: bool = true,
};
pub const Diagnostic = source.Diagnostic;

/// Module source survives in storage. The AST belongs to syntax. Providers
/// are only borrowed while resolving the root and its imports.
pub fn parseModules(storage: std.mem.Allocator, syntax: std.mem.Allocator, input: []const u8, name: []const u8, options: CompileOptions, diagnostic: *?Diagnostic) !ModuleGraph {
    diagnostic.* = null;
    var graph = ModuleGraph.init(storage, syntax, .{ .source_parser = options.source_parser }, options.import_resolver, diagnostic);
    try graph.root(name, input);
    graph.options = .{};
    graph.resolver = null;
    return graph;
}

/// Run the same parsing, linking and semantic checks without producing an
/// executable Program, optimizing bytecode or scheduling picture tasks.
pub fn check(allocator: std.mem.Allocator, input: []const u8, name: []const u8, options: CompileOptions, diagnostic: *?Diagnostic) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const graph = try parseModules(arena.allocator(), arena.allocator(), input, name, options, diagnostic);
    try checkGraph(allocator, &graph);
}

/// Check a graph already parsed by an editor tool. The check owns its
/// temporary lowering state; the caller keeps the graph and its source ranges.
pub fn checkGraph(allocator: std.mem.Allocator, graph: *const ModuleGraph) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = try lowerGraph(graph, arena.allocator(), arena.allocator());
}

/// Check `graph` once and return the formatted static type of every exported
/// global value in each module, indexed by module index.
/// All temporary lowering storage is released before returning.
pub fn checkGraphExportTypes(
    allocator: std.mem.Allocator,
    out_arena: std.mem.Allocator,
    graph: *const ModuleGraph,
) ![]std.StringHashMapUnmanaged([]const u8) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const build = try lowerGraph(graph, arena.allocator(), arena.allocator());
    const result = try out_arena.alloc(std.StringHashMapUnmanaged([]const u8), build.modules.len);
    @memset(result, .{});
    for (build.modules, 0..) |mod, mod_idx| {
        for (mod.exports) |exposed| {
            if (exposed.target != .global) continue;
            const kind = build.types.items[exposed.target.global];
            const formatted = try out_arena.print("{f}", .{bc.TypeFormatter{
                .kind = kind,
                .records = build.records.items,
                .function_types = build.function_types.items,
            }});
            try result[mod_idx].put(out_arena, exposed.name, formatted);
        }
    }
    return result;
}

pub fn compile(allocator: std.mem.Allocator, input: []const u8, name: []const u8, options: CompileOptions, diagnostic: *?Diagnostic) !bc.Program {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const memory = arena.allocator();
    var syntax_arena: std.heap.ArenaAllocator = .init(allocator);
    defer syntax_arena.deinit();
    const syntax = syntax_arena.allocator();
    var build = lowered: {
        var parser: std.heap.ArenaAllocator = .init(allocator);
        defer parser.deinit();
        const graph = try parseModules(memory, parser.allocator(), input, name, options, diagnostic);
        break :lowered try lowerGraph(&graph, memory, syntax);
    };
    const codes = build.bodies.items(.code);
    const origins = build.bodies.items(.locations);
    if (options.optimize) {
        var pool_index = optimizer.PoolIndex.init(allocator);
        defer pool_index.deinit();
        for (build.functions.items, codes, origins) |function, *code, locations| {
            code.* = try optimizer.optimizeInPlace(syntax, code.*, &build.constants, .{
                .locations = locations,
                .global_types = build.types.items,
                .local_types = function.local_types,
                .argument_bindings = build.argument_bindings.items,
                .bindings = build.bindings.items,
                .scratch_allocator = allocator,
                .pool_index = &pool_index,
            });
        }
    }
    if (options.optimize) try optimizer.compactConstants(allocator, codes, &build.constants);
    for (build.functions.items, codes) |*function, code| function.code = code;
    // Finish every arena allocation before copying its owner into Program.
    // A later allocation can grow the arena and make an earlier owner copy
    // omit the newly allocated block during deinit.
    // Publish only the final instruction, location and local type columns.
    // No discarded lowering buffers or pre-compaction indices survive in Program.
    const functions = try memory.dupe(bc.Function, build.functions.items);
    const parameters = try build.parameters.toOwnedSlice(memory);
    const records = try build.records.toOwnedSlice(memory);
    const function_types = try build.function_types.toOwnedSlice(memory);
    const argument_bindings = try build.argument_bindings.toOwnedSlice(memory);
    const global_names = try memory.alloc([]const u8, build.types.items.len);
    const global_types = try memory.dupe(bc.Type, build.types.items);
    const readonly = try memory.alloc(bool, global_types.len);
    // Global keys borrow stored source or literals. The parser's units are already gone.
    for (build.environments, build.modules) |*env, *module| for (env.globals.keys(), env.globals.values()) |key, *symbol| {
        global_names[symbol.index] = if (env.module_index == 0) key else try memory.print("{s}::{s}", .{ module.name, key });
        readonly[symbol.index] = symbol.readonly;
    };
    // Planning borrows the compacted constants from syntax. Allocate code
    // and source maps first so the pools do not split those large columns
    // across additional arena blocks that would live as long as the program.
    var program: bc.Program = .{
        .arena = undefined,
        .source_text = build.modules[0].source_text,
        .name = build.modules[0].name,
        .functions = build.functions.items,
        .constants = build.constants.items,
        .records = records,
        .function_types = function_types,
        .argument_bindings = argument_bindings,
        .bindings = try build.bindings.toOwnedSlice(memory),
        .parameters = parameters,
        .exports = build.modules[0].exports,
        .outputs = build.outputs,
        .modules = build.modules,
        .global_names = global_names,
        .global_types = global_types,
        .readonly_globals = readonly,
        .entry = build.modules[0].entry,
    };
    program.argument_names = try build.argument_names.toOwnedSlice(memory);
    // Summarize effects on linked expressions, then share each function's
    // transient CFG with the planner. Only the regions survive publication.
    var planner = try task_plan.Builder.init(syntax, allocator, &program);
    // Functions are assigned serially. Reuse one 1 KiB work buffer
    // (64 layout rows) across them and spill larger columns to the caller.
    var buffer: [1024]u8 align(@alignOf(u32)) = undefined;
    for (functions, origins, 0..) |*function, locations, index| {
        var work: std.heap.BufferFirstAllocator = .init(&buffer, allocator);
        const layout = try bc.registers.Layout.init(function, work.allocator());
        defer layout.deinit(work.allocator());
        if (planner) |*p| try p.add(index, layout);
        function.local_types = try memory.dupe(bc.Type, function.local_types);
        function.locations = try .init(memory, function.module, locations[0..function.code.len]);
        try layout.publish(function, &program, memory, work.allocator());
    }
    program.functions = functions;
    program.constants = try memory.dupe(bc.Value, build.constants.items);
    program.groups = try build.precedence.publish(memory);
    if (planner) |*p| program.task_regions = try p.finish(memory);
    // The regions are allocated in memory; copy the arena owner only afterwards.
    program.arena = arena;
    return program;
}

test "check preserves semantic and imported diagnostics without producing a Program" {
    const Resolver = struct {
        fn resolve(_: *anyopaque, _: std.mem.Allocator, _: []const u8, path: []const u8) !ResolvedSource {
            if (std.mem.eql(u8, path, "middle.huak")) return .{ .name = "middle.huak", .source = "import \"broken.huak\" as broken\nexport value:=broken.value" };
            if (std.mem.eql(u8, path, "broken.huak")) return .{ .name = "broken.huak", .source = "export value:=not_declared" };
            return error.FileNotFound;
        }
    };
    var marker: u8 = 0;
    const cases = [_][]const u8{
        "value:=not_declared",
        "value:int:=\"wrong\"",
        "fn bad()->int return true end",
        "export missing",
        "fn broken(",
        "import \"middle.huak\" as middle",
        "typ.show missing.style\nvalue:=typ[]",
        "value:=typ[invalid fixture]",
    };
    for (cases) |input| for ([_]bool{ false, true }) |optimize| {
        var expected: ?Diagnostic = null;
        var actual: ?Diagnostic = null;
        const options: CompileOptions = .{ .optimize = optimize, .source_parser = .{ .ptr = &marker, .vtable = &.{ .block = emptyTypstFixture } }, .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = Resolver.resolve } } };
        try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, input, "check-root.huak", options, &expected));
        try std.testing.expectError(error.LanguageError, check(std.testing.allocator, input, "check-root.huak", options, &actual));
        try std.testing.expectEqualStrings(expected.?.text(), actual.?.text());
        try std.testing.expectEqualStrings(expected.?.fileName().?, actual.?.fileName().?);
        try std.testing.expectEqualDeep(expected.?.span, actual.?.span);
        try std.testing.expectEqualDeep(expected.?.position(""), actual.?.position(""));
    };
    var diagnostic: ?Diagnostic = null;
    try check(std.testing.allocator, "value:=typ[]\npanic(\"checking must not execute\")", "native-block-check.huak", .{ .source_parser = .{ .ptr = &marker, .vtable = &.{ .block = emptyTypstFixture } } }, &diagnostic);
    try std.testing.expect(diagnostic == null);
}

fn checkAllocationExercise(allocator: std.mem.Allocator) !void {
    var marker: u8 = 0;
    var diagnostic: ?Diagnostic = null;
    try check(allocator,
        \\import "left.huak" as left
        \\import "right.huak" as right
        \\struct Entry value:int=3 end
        \\items:=[]
        \\for i in 0:3 do items+=[Entry(value:i)] end
        \\export result:=left.get()+right.get()
    , "check-allocation.huak", .{ .import_resolver = .{ .ptr = &marker, .vtable = &.{ .resolve = ModuleTestSources.resolve } } }, &diagnostic);
    try std.testing.expect(diagnostic == null);
}

test "check releases both semantic arenas on success and every allocation failure" {
    try checkAllocationExercise(std.testing.allocator);
    var stable = std.testing.FailingAllocator.init(std.testing.allocator, .{ .resize_fail_index = 0 });
    try std.testing.checkAllAllocationFailures(stable.allocator(), checkAllocationExercise, .{});
}

test "precedence metadata survives caller source release and grouped signed minimums" {
    const allocator = std.testing.allocator;
    const original = try allocator.dupe(u8,
        \\precedence stable_group
        \\ below addition
        \\ above path
        \\end
        \\export stable_group
        \\param n=-(9223372036854775808)
        \\answer:=-(9223372036854775808)
    );
    var diagnostic: ?Diagnostic = null;
    var program = compile(allocator, original, "owned-precedence.huak", .{}, &diagnostic) catch |err| {
        allocator.free(original);
        return err;
    };
    allocator.free(original);
    defer program.deinit();
    const group = program.groups[program.exports[0].target.precedence];
    try std.testing.expectEqualStrings("stable_group", group.name);
    try std.testing.expectEqual(ast.Associativity.none, group.associativity);
    var machine = try @import("Machine.zig").init(allocator, &program, .{}, .{});
    defer machine.deinit();
    _ = try machine.execute(&.{});
    try std.testing.expectEqual(std.math.minInt(i64), machine.getGlobal("answer").?.int);
    try std.testing.expectEqual(std.math.minInt(i64), machine.getGlobal("n").?.int);
}

test "signed minimum literal defaults and owned source survive caller storage" {
    var input = "param n:int=-9223372036854775808\nx:=n\n".*;
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, &input, "owned.huak", .{}, &diagnostic);
    defer program.deinit();
    @memset(&input, 'x');
    try std.testing.expectEqual(std.math.minInt(i64), program.parameters[0].default.?.int);
    try std.testing.expectEqualStrings("n", program.parameters[0].name);
    try std.testing.expect(std.mem.startsWith(u8, program.source_text, "param n:"));
    try std.testing.expectError(error.LanguageError, compile(std.testing.allocator, "x:=9223372036854775808\n", "overflow.huak", .{}, &diagnostic));
}

test "decoded strings outlive the temporary syntax arena" {
    var diagnostic: ?Diagnostic = null;
    var program = try compile(std.testing.allocator, "param title:string=\"中文\\n\"\nx:=\"\\u03bb\"\n", "strings.huak", .{}, &diagnostic);
    defer program.deinit();
    try std.testing.expectEqualStrings("中文\n", program.parameters[0].default.?.string);
    try std.testing.expectEqualStrings("λ", program.constants[0].string);
}

// A fixed empty-block fixture exercises compiler lowering only. Real native
// parsing, evaluation and rendering are covered by the integration suites.
fn emptyTypstFixture(_: *anyopaque, input: []const u8) !usize {
    if (!std.mem.startsWith(u8, input, "[]")) return error.UnexpectedTestBlock;
    return 2;
}

test {
    _ = @import("tests/compiler/aggregates.zig");
    _ = @import("tests/compiler/blocks.zig");
    _ = @import("tests/compiler/calls.zig");
    _ = @import("tests/compiler/comprehensions.zig");
    _ = @import("tests/compiler/defaults.zig");
    _ = @import("tests/compiler/dependencies.zig");
    _ = @import("tests/compiler/exports.zig");
    _ = @import("tests/compiler/forward.zig");
    _ = @import("tests/compiler/script_types.zig");
    _ = @import("tests/compiler/results.zig");
    _ = @import("tests/compiler/imports.zig");
    _ = @import("tests/compiler/expressions.zig");
    _ = @import("tests/compiler/references.zig");
    _ = @import("tests/compiler/infix.zig");
    _ = @import("tests/compiler/mixfix.zig");
    _ = @import("tests/compiler/named_params.zig");
    _ = @import("tests/compiler/optional.zig");
    _ = @import("tests/compiler/polymorphism.zig");
    _ = @import("tests/compiler/specialized_defaults.zig");
    _ = @import("tests/compiler/typst_reads.zig");
    _ = @import("tests/compiler/typst_show.zig");
}
