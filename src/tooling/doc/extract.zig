//! Package documentation extraction over the compiler's `ModuleGraph`,
//! static export types, `///` / `//!` doc comments, `mixfix` templates, and
//! `expand_block` local DSL commands. Rendering-independent.
const std = @import("std");
const ast = @import("../../language/ast.zig");
const source = @import("../../language/source.zig");
const builtins = @import("../../language/builtin.zig");
const parser_doc = @import("../../language/parser/doc.zig");
const compiler = @import("../../language/compiler.zig");
const ModuleGraph = @import("../../language/ModuleGraph.zig");
const Frontend = @import("../Frontend.zig");
const Query = @import("../definition/Query.zig");
const hover = @import("../definition/hover.zig");
const sig = @import("signature.zig");
pub const model = @import("model.zig");
pub const Metadata = model.Metadata;
pub const ItemKind = model.ItemKind;
pub const FieldDoc = model.FieldDoc;
pub const CommandDoc = model.CommandDoc;
pub const Item = model.Item;
pub const ModuleDoc = model.ModuleDoc;
pub const ExampleKind = model.ExampleKind;
pub const Example = model.Example;
pub const PackageDoc = model.PackageDoc;
pub const Fence = model.Fence;
pub const FenceIterator = model.FenceIterator;

/// Parse, check, and extract complete documentation for `entry_path`.
/// Every returned slice lives in `arena`.
pub fn extract(
    frontend: *const Frontend,
    arena: std.mem.Allocator,
    source_text: []const u8,
    entry_path: []const u8,
    meta: Metadata,
    diagnostic: *?source.Diagnostic,
) !PackageDoc {
    const graph = try frontend.graph(arena, source_text, entry_path, diagnostic);
    var export_types = try compiler.checkGraphExportTypes(frontend.allocator, arena, &graph);
    var visited: std.AutoHashMapUnmanaged(u32, void) = .{};
    var examples: std.ArrayList(Example) = .empty;
    var ctx: Extractor = .{
        .arena = arena,
        .graph = &graph,
        .export_types = &export_types,
        .visited = &visited,
        .examples = &examples,
    };
    const root = try ctx.extractModule(0, meta.name, 0);
    return .{
        .meta = meta,
        .root = root,
        .examples = try examples.toOwnedSlice(arena),
    };
}

const Extractor = struct {
    arena: std.mem.Allocator,
    graph: *const ModuleGraph,
    export_types: *const std.AutoHashMapUnmanaged(u64, []const u8),
    visited: *std.AutoHashMapUnmanaged(u32, void),
    examples: *std.ArrayList(Example),

    fn extractModule(self: *Extractor, unit_index: u32, display_name: []const u8, depth: usize) anyerror!ModuleDoc {
        try self.visited.put(self.arena, unit_index, {});
        const unit = self.graph.units.items[unit_index];
        const mod_doc = if (unit.script.doc) |span| try parser_doc.extractText(self.arena, unit.source_text, span) else null;
        if (mod_doc) |text| try self.collectExamples(display_name, text);

        // Map single-name export / export import statements in this unit so an
        // entry-file `///` overrides or supplements the original definition's doc.
        var override_docs: std.StringHashMapUnmanaged(source.Span) = .{};
        for (unit.script.statements) |stmt| {
            const doc_span = stmt.doc orelse continue;
            switch (stmt.value) {
                .exported => |exp| if (exp.names.len == 1) try override_docs.put(self.arena, exp.names[0].name, doc_span),
                .imported => |imp| if (imp.exported) switch (imp.form) {
                    .namespace => |alias| try override_docs.put(self.arena, alias, doc_span),
                    .selected => |bindings| if (bindings.len == 1) try override_docs.put(self.arena, bindings[0].alias, doc_span),
                    .all => {},
                },
                else => {},
            }
        }

        const query: Query = .{
            .graph = self.graph,
            .unit = unit,
            .token = .{ .kind = .identifier, .span = .{ .start = 0, .end = 0 } },
            .name = "",
        };
        var items: std.ArrayList(Item) = .empty;
        for (unit.public_names.keys(), unit.public_names.values()) |pub_name, pub_sym| {
            const item = try self.extractItem(unit, query, pub_name, pub_sym, override_docs.get(pub_name), depth);
            try items.append(self.arena, item);
        }
        return .{
            .name = display_name,
            .doc = mod_doc,
            .items = try items.toOwnedSlice(self.arena),
        };
    }

    fn extractItem(
        self: *Extractor,
        owner_unit: *const ModuleGraph.Unit,
        owner_query: Query,
        pub_name: []const u8,
        pub_sym: ModuleGraph.PublicSymbol,
        override_doc_span: ?source.Span,
        depth: usize,
    ) anyerror!Item {
        const override_doc = if (override_doc_span) |s| try parser_doc.extractText(self.arena, owner_unit.source_text, s) else null;
        const identity = pub_sym.identity;
        const target = owner_query.targetIdentity(identity);

        // Resolve kind, signature, original doc, struct fields, and expand_block commands.
        var kind: ItemKind = .value;
        var signature: []const u8 = pub_name;
        var orig_doc: ?[]const u8 = null;
        var fields: []const FieldDoc = &.{};
        var commands: []const CommandDoc = &.{};
        var submodule: ?*const ModuleDoc = null;
        var pos_param_names: []const []const u8 = &.{};

        if (identity.kind == .builtin) {
            kind = .builtin;
            if (builtins.identity(identity.name)) |b_sig| {
                signature = try hover.nativeFunctionText(self.arena, b_sig);
                if (b_sig.doc.len != 0) orig_doc = b_sig.doc;
                pos_param_names = b_sig.parameter_names[0..@min(b_sig.positional_count, b_sig.parameter_names.len)];
            }
        } else if (identity.kind == .namespace) {
            kind = .namespace;
            const child_unit = self.graph.units.items[identity.module];
            signature = try self.arena.print("module {s}", .{pub_name});
            if (child_unit.script.doc) |span| orig_doc = try parser_doc.extractText(self.arena, child_unit.source_text, span);
            if (depth < 2 and child_unit.native_namespace == null and child_unit.file_value == null and !self.visited.contains(identity.module)) {
                const sub_ptr = try self.arena.create(ModuleDoc);
                sub_ptr.* = try self.extractModule(identity.module, pub_name, depth + 1);
                submodule = sub_ptr;
            }
        } else if (target) |t| {
            if (t.native) |native| switch (native) {
                .function => |id| {
                    kind = .builtin;
                    const b_sig = builtins.signature(id);
                    signature = try hover.nativeFunctionText(self.arena, b_sig);
                    if (b_sig.doc.len != 0) orig_doc = b_sig.doc;
                    pos_param_names = b_sig.parameter_names[0..@min(b_sig.positional_count, b_sig.parameter_names.len)];
                },
                .constant => |constant| {
                    kind = .value;
                    signature = try hover.nativeConstantText(self.arena, constant);
                },
                .namespace => |ns| {
                    kind = .namespace;
                    signature = try self.arena.print("module {s}", .{ns.name()});
                },
            } else if (Query.statementForTarget(t)) |stmt| {
                if (stmt.doc) |span| orig_doc = try parser_doc.extractText(self.arena, t.unit.source_text, span);
                switch (stmt.value) {
                    .structure => |st| {
                        kind = .structure;
                        signature = try sig.formatStruct(self.arena, t.unit.source_text, stmt, true);
                        fields = try self.extractFields(t.unit.source_text, pub_name, st);
                        pos_param_names = try self.collectStructPositionalNames(st);
                    },
                    .function => |func| {
                        kind = .function;
                        signature = try sig.formatFunction(self.arena, t.unit.source_text, stmt);
                        pos_param_names = try self.collectFnPositionalNames(func.params);
                    },
                    .expand_block => |eb| {
                        kind = .expand_block;
                        signature = try sig.formatFunction(self.arena, t.unit.source_text, stmt);
                        commands = try self.extractBlockCommands(t.unit, owner_query.inUnit(t.unit), eb.body);
                    },
                    .precedence_group => |group| {
                        kind = .precedence;
                        signature = try sig.formatPrecedence(self.arena, group);
                    },
                    .exported => |exp| {
                        const res = try self.extractValueSignature(owner_query.inUnit(t.unit), t.unit, pub_name, exp.annotation, exp.value);
                        kind = res.kind;
                        signature = res.signature;
                    },
                    .assignment => |assign| {
                        const res = try self.extractValueSignature(owner_query.inUnit(t.unit), t.unit, pub_name, assign.annotation, assign.value);
                        kind = res.kind;
                        signature = res.signature;
                    },
                    .parameter => |param| {
                        kind = .value;
                        signature = try sig.formatParam(self.arena, t.unit.source_text, param);
                    },
                    else => {},
                }
            }
        }

        const final_doc = override_doc orelse orig_doc;
        if (final_doc) |text| try self.collectExamples(pub_name, text);
        const mixfix = try sig.formatMixfixForms(self.arena, pub_sym.mixfix, pos_param_names);
        return .{
            .name = pub_name,
            .kind = kind,
            .signature = signature,
            .doc = final_doc,
            .fields = fields,
            .mixfix = mixfix,
            .commands = commands,
            .submodule = submodule,
        };
    }

    fn extractValueSignature(
        self: *Extractor,
        query: Query,
        unit: *const ModuleGraph.Unit,
        name: []const u8,
        annotation: ?ast.Annotation,
        value: ?*const ast.Expr,
    ) !struct { kind: ItemKind, signature: []const u8 } {
        if (value) |expr| {
            if (try sig.formatPartialCall(self.arena, query, name, expr)) |partial_sig| {
                return .{ .kind = .function, .signature = partial_sig };
            }
        }
        var out: std.Io.Writer.Allocating = .init(self.arena);
        try out.writer.writeAll(name);
        if (annotation) |ann| {
            try out.writer.writeAll(": ");
            try sig.writeAnnotation(&out.writer, unit.source_text, ann);
        } else if (self.export_types.get(compiler.exportTypeKey(unit.index, name))) |inferred| {
            try out.writer.print(": {s}", .{inferred});
        }
        if (value) |expr| {
            try out.writer.writeAll(" = ");
            try sig.writeDefault(&out.writer, unit.source_text, expr.span);
        }
        return .{ .kind = .value, .signature = try out.toOwnedSlice() };
    }

    fn extractFields(
        self: *Extractor,
        source_text: []const u8,
        struct_name: []const u8,
        st: @FieldType(@FieldType(ast.Stmt, "value"), "structure"),
    ) ![]const FieldDoc {
        var list: std.ArrayList(FieldDoc) = .empty;
        for (st.fields, 0..) |field, i| {
            const positional = i < st.positional_count;
            if (!positional and sig.isHiddenField(field.name)) continue;
            var type_buf: std.Io.Writer.Allocating = .init(self.arena);
            try sig.writeAnnotation(&type_buf.writer, source_text, field.annotation);
            const default_str: ?[]const u8 = if (field.default) |def| blk: {
                var def_buf: std.Io.Writer.Allocating = .init(self.arena);
                try sig.writeDefault(&def_buf.writer, source_text, def.span);
                break :blk try def_buf.toOwnedSlice();
            } else null;
            const field_doc = if (field.doc) |span| try parser_doc.extractText(self.arena, source_text, span) else null;
            if (field_doc) |text| {
                const owner = try self.arena.print("{s}.{s}", .{ struct_name, field.name });
                try self.collectExamples(owner, text);
            }
            try list.append(self.arena, .{
                .name = field.name,
                .type_str = try type_buf.toOwnedSlice(),
                .default_str = default_str,
                .positional = positional,
                .doc = field_doc,
            });
        }
        return list.toOwnedSlice(self.arena);
    }

    fn extractBlockCommands(
        self: *Extractor,
        unit: *const ModuleGraph.Unit,
        query: Query,
        body: []const *ast.Stmt,
    ) ![]const CommandDoc {
        var bindings: std.StringHashMapUnmanaged(*const ast.Stmt) = .{};
        var list: std.ArrayList(CommandDoc) = .empty;
        for (body) |stmt| {
            if (stmt.value == .insertion) break;
            switch (stmt.value) {
                .assignment => |assign| if (assign.declaration) {
                    try bindings.put(self.arena, assign.name, stmt);
                },
                .mixfix_binding => |binding| {
                    const syntax = try sig.formatOneMixfix(self.arena, binding.form, &.{});
                    var cmd_sig: ?[]const u8 = null;
                    var cmd_doc: ?[]const u8 = if (stmt.doc) |span| try parser_doc.extractText(self.arena, unit.source_text, span) else null;
                    if (binding.target.namespace == null) {
                        if (bindings.get(binding.target.name)) |local_stmt| {
                            cmd_sig = try sig.formatPartialCall(self.arena, query, binding.target.name, local_stmt.value.assignment.value);
                            if (cmd_doc == null) if (local_stmt.doc) |span| {
                                cmd_doc = try parser_doc.extractText(self.arena, unit.source_text, span);
                            };
                        }
                    }
                    try list.append(self.arena, .{ .syntax = syntax, .signature = cmd_sig, .doc = cmd_doc });
                },
                else => {},
            }
        }
        // Also surface documented local bindings not already covered by a mixfix.
        for (body) |stmt| {
            if (stmt.value == .insertion) break;
            if (stmt.value != .assignment or !stmt.value.assignment.declaration) continue;
            const doc_span = stmt.doc orelse continue;
            const name = stmt.value.assignment.name;
            const already = for (body) |other| {
                if (other.value == .insertion) break false;
                if (other.value == .mixfix_binding and other.value.mixfix_binding.target.namespace == null and std.mem.eql(u8, other.value.mixfix_binding.target.name, name)) break true;
            } else false;
            if (already) continue;
            const cmd_sig = try sig.formatPartialCall(self.arena, query, name, stmt.value.assignment.value);
            const cmd_doc = try parser_doc.extractText(self.arena, unit.source_text, doc_span);
            try list.append(self.arena, .{ .syntax = name, .signature = cmd_sig, .doc = cmd_doc });
        }
        return list.toOwnedSlice(self.arena);
    }

    fn collectStructPositionalNames(self: *Extractor, st: @FieldType(@FieldType(ast.Stmt, "value"), "structure")) ![]const []const u8 {
        const names = try self.arena.alloc([]const u8, st.positional_count);
        for (st.fields[0..st.positional_count], names) |field, *slot| slot.* = field.name;
        return names;
    }

    fn collectFnPositionalNames(self: *Extractor, params: []const ast.Parameter) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (params) |p| if (!p.named and !p.variadic) try names.append(self.arena, p.name);
        return names.toOwnedSlice(self.arena);
    }

    fn collectExamples(self: *Extractor, owner: []const u8, doc_text: []const u8) !void {
        var it: FenceIterator = .{ .text = doc_text };
        while (it.next()) |fence| {
            const id = self.examples.items.len + 1;
            const asset_path = try self.arena.print("assets/example-{d:0>3}.svg", .{id});
            try self.examples.append(self.arena, .{
                .id = id,
                .asset_path = asset_path,
                .owner = owner,
                .kind = fence.kind,
                .code = fence.code,
            });
        }
    }
};

test "extract preserves export order, expands mixfix slots, hides _fields, and collects examples" {
    const source_text =
        \\//! Demo package for geometry helpers.
        \\//!
        \\//! ```example
        \\//! default picture(40pt, 40pt)
        \\//! ```
        \\
        \\/// A styled circle.
        \\export struct Dot(
        \\    /// Radius of the dot.
        \\    radius: length = 3pt,
        \\)
        \\    /// Fill color.
        \\    fill: color? = none
        \\    /// Internal discriminant.
        \\    _kind: string = "dot"
        \\end
        \\
        \\mixfix(Dot) dot radius _ in unary
        \\
        \\/// Default spacing constant.
        \\export GAP := 4pt
        \\
        \\fn make_dot(radius: length, label: string = "") -> Dot
        \\    Dot(radius)
        \\end
        \\
        \\/// Quick small dot.
        \\export tiny_dot := make_dot.with(1pt)
        \\
    ;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const frontend: Frontend = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var diagnostic: ?source.Diagnostic = null;
    const pkg = try extract(&frontend, arena.allocator(), source_text, "/tmp/demo.huak", .{ .name = "demo", .version = "0.1.0" }, &diagnostic);
    try std.testing.expectEqual(@as(usize, 3), pkg.root.items.len);
    try std.testing.expectEqualStrings("Dot", pkg.root.items[0].name);
    try std.testing.expectEqual(@as(usize, 2), pkg.root.items[0].fields.len);
    try std.testing.expectEqualStrings("dot radius <radius>", pkg.root.items[0].mixfix[0]);
    try std.testing.expectEqualStrings("GAP", pkg.root.items[1].name);
    try std.testing.expectEqualStrings("GAP: length = 4pt", pkg.root.items[1].signature);
    try std.testing.expectEqualStrings("tiny_dot", pkg.root.items[2].name);
    try std.testing.expectEqualStrings("fn tiny_dot(label: string = \"\") -> Dot", pkg.root.items[2].signature);
    try std.testing.expectEqual(@as(usize, 1), pkg.examples.len);
    try std.testing.expectEqual(ExampleKind.render, pkg.examples[0].kind);
}
