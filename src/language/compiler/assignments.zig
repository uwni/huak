//! A write establishes a binding's type or supplies a non-none proof.
const ast = @import("../ast.zig");
const bc = @import("../bytecode.zig");
const Span = @import("../source.zig").Span;
const typst = @import("typst.zig");
const expressions = @import("expressions.zig");
const symbols = @import("symbols.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");

fn setBindingType(self: *Compiler, context: *Context, binding: *symbols.Binding, name: []const u8, kind: bc.Type) !void {
    binding.symbol.kind = kind;
    binding.symbol.inferable = false;
    if (binding.local) {
        const entry = context.locals.getPtr(binding.declaration).?;
        entry.kind = kind;
        entry.inferable = false;
        context.local_types.items[binding.symbol.index] = kind;
    } else if (self.projection) |probe| {
        try probe.definitions.put(probe.scratch, binding.symbol.index, if (context.effectsOnly()) null else kind);
    } else if (context.entry and self.forward != .scanning) {
        symbols.setGlobalType(self, name, kind);
    }
}

pub fn compile(self: *Compiler, context: *Context, name: []const u8, annotation: ?ast.Annotation, value: *ast.Expr, declaration: bool, span: Span) !void {
    const demand = context.demand;
    const target = context.lookup(name, span) orelse return self.fail(span, "name '{s}' is not an assignable value", .{name});
    const write = try context.writeDemand();
    context.demand = write;
    defer context.demand = demand;
    var binding = try context.resolveBinding(target, span);
    if (!declaration and binding.local and span.start < binding.symbol.available_after)
        return self.fail(span, "local variable assigned before its declaration", .{});
    if (binding.symbol.readonly) return self.fail(span, "cannot assign readonly parameter '{s}'", .{name});
    const candidate = context.entry and !binding.local and !binding.symbol.header_visible and binding.symbol.inferable;
    var inference: symbols.Inference = .{};
    const infer = candidate and !context.type_only;
    if (infer) inference.begin(self);
    defer if (infer) inference.end(self, .independent);
    if (binding.symbol.inferable) {
        if (binding.local and declaration and annotation != null) {
            try setBindingType(self, context, &binding, name, try self.typeOfInContext(context, annotation.?));
        } else if (!binding.local and declaration and annotation != null and self.projection == null) {
            // A statement query may need a nested write while ignoring
            // the outer initializer. Only the declaration owns its type.
            _ = try symbols.resolveGlobal(self, context, binding.symbol.index, span);
            binding.symbol = self.environment.globals.get(name).?;
        }
    }
    if (declaration and annotation != null) context.demand = .effects;
    const expected: ?bc.Type = if (binding.symbol.inferable) null else binding.symbol.kind;
    const deferred = if (context.uses) |uses| uses.deferred else 0;
    // A module assigned to a name is named after it, like a file.
    const actual = if (value.value == .typst_module)
        try typst.compileTypstModule(self, context, value.value.typst_module, value.span, name)
    else
        try expressions.compileExpressionWithExpected(self, context, value, expected);
    // The first completed script store establishes an unannotated global.
    // Its enclosing initializer may itself write the same binding.
    if (candidate) {
        binding.symbol = self.environment.globals.get(name).?;
        binding = try context.resolveBinding(binding, span);
    }
    const initial_write = candidate and binding.symbol.inferable;
    const track = context.entry and context.uses != null;
    const may_narrow = !declaration and binding.mayNarrow(self);
    if ((declaration or initial_write) and annotation == null and binding.symbol.inferable) {
        try setBindingType(self, context, &binding, name, actual.kind);
        if (inference.waiting) |dep| try self.unfinished.put(self.build.syntax_allocator, binding.symbol.index, .{ .after = context.statement_end, .dependency = dep });
    } else try self.require(binding.symbol.kind, actual.kind, value.span);
    try context.store(binding, actual, span);
    if (initial_write or (binding.local and declaration)) try context.establish(write, binding, binding.symbol.kind);
    const proof = if (track and (initial_write or may_narrow))
        try self.forward.scanning.remember(binding, initial_write, actual.kind, write.write, context.uses.?.deferred == deferred)
    else
        null;
    try context.type_env.onAssign(context, binding, actual.kind, declaration, proof);
}
