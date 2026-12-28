//! A write establishes a binding's type or supplies a non-none proof.
const ast = @import("../ast.zig");
const bc = @import("../bytecode.zig");
const typst = @import("typst.zig");
const expressions = @import("expressions.zig");
const symbols = @import("symbols.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Proof = @import("Forward.zig").Proof;

fn setBindingType(self: *Compiler, context: *Context, binding: *symbols.Binding, name: []const u8, kind: bc.Type) !void {
    binding.symbol.kind = kind;
    binding.symbol.inferable = false;
    if (binding.local) {
        const entry = context.locals.getPtr(binding.declaration).?;
        entry.kind = kind;
        entry.inferable = false;
        context.local_types.items[binding.symbol.index] = kind;
    } else if (self.projection) |probe| {
        try probe.definitions.put(context.localAllocator(), binding.symbol.index, if (context.effectsOnly()) null else kind);
    } else if (context.entry and self.forward != .scanning) {
        symbols.setGlobalType(self, name, kind);
    }
}

pub fn compile(self: *Compiler, context: *Context, name: []const u8, annotation: ?ast.Annotation, value: *ast.Expr, declaration: bool, source: *ast.Stmt) !void {
    const span = source.span;
    const demand = context.demand;
    const target = context.lookup(name, span) orelse return self.fail(span, "name '{s}' is not an assignable value", .{name});
    const probe = if (context.entry) self.projection else null;
    const ordinal = if (probe) |p| p.next_write else 0;
    const write = try context.writeDemand();
    context.demand = write;
    defer context.demand = demand;
    var binding = try context.resolveBinding(target, span, if (declaration) .declare else .write);
    if (!declaration and binding.local and span.start < binding.symbol.available_after)
        return self.fail(span, "local variable assigned before its declaration", .{});
    if (binding.symbol.readonly) return self.fail(span, "cannot assign readonly parameter '{s}'", .{name});
    const candidate = context.entry and !binding.local and !binding.symbol.header_visible and binding.symbol.inferable;
    var inference: symbols.Inference = .{};
    // The type of a later read can depend on this assignment either
    // through its initial type or through a proof of optional presence.
    const initial = candidate or (context.infersBindings() and binding.local and declaration and annotation == null);
    const infer = (initial and !context.type_only) or
        (context.infersBindings() and !declaration and binding.symbol.kind.isOptional() and !context.effectsOnly());
    if (infer) inference.begin(self);
    // For a requested write the RHS is the answer itself. Other writes
    // contribute their availability only through a later read.
    const requested = context.entry and write == .write and self.projection != null and self.projection.?.requested_write == write.write;
    defer if (infer) inference.end(self, if (requested) .dependent else .independent);
    if (binding.local and binding.symbol.inferable and declaration and annotation != null)
        try setBindingType(self, context, &binding, name, try self.typeOfInContext(context, annotation.?));
    if (declaration and annotation != null) context.demand = .effects;
    const expected: ?bc.Type = if (binding.symbol.inferable) null else binding.symbol.kind;
    const deferred = if (context.uses) |uses| uses.deferred else 0;
    const contextual = if (context.uses) |uses| uses.contextual else 0;
    // A module assigned to a name is named after it, like a file.
    const actual = if (value.value == .typst_module)
        try typst.compileTypstModule(self, context, value.value.typst_module, value.span, name)
    else
        try expressions.compileExpressionWithExpected(self, context, value, expected);
    // The first completed script store establishes an unannotated global.
    // Its enclosing initializer may itself write the same binding.
    if (candidate) {
        binding.symbol = self.environment.globals.get(name).?;
        binding = try context.resolveBinding(binding, span, .write);
    }
    const initial_write = candidate and binding.symbol.inferable;
    const track = context.entry and context.uses != null;
    const may_narrow = !declaration and !initial_write and
        (binding.symbol.kind.isOptional() or (binding.symbol.kind.is(.any) and context.effectsOnly()));
    if ((declaration or initial_write) and annotation == null and binding.symbol.inferable) {
        try setBindingType(self, context, &binding, name, actual.kind);
        if (infer) try inference.constrain(context, binding);
    } else try self.require(binding.symbol.kind, actual.kind, value.span);
    try context.store(binding, actual, span);
    if (initial_write or (binding.local and declaration))
        try context.establish(write, binding, binding.symbol.kind)
    else if (context.entry)
        context.capture(write, actual.kind);
    var proof: ?*Proof = null;
    if (track and (initial_write or may_narrow)) {
        // Global reads without a narrowing can be resolved at the original
        // store position. Shared locals and guards require the enclosing flow.
        const uses = context.uses.?;
        const independent = !binding.local and contextual == uses.contextual and write.write + 1 == uses.inputs.items.len and
            context.loops.items.len == 0 and context.expansion == null and context.insertion == null;
        const flow = self.forward.scanning;
        if (independent) {
            const slot = &uses.inputs.items[write.write];
            slot.detached = source;
            slot.position = flow.inferred.count();
        }
        proof = try flow.remember(binding, initial_write, actual.kind, write.write, uses.deferred == deferred);
    } else if (may_narrow and write == .effects and probe != null) {
        proof = probe.?.proof(ordinal);
    } else if (may_narrow and infer and @import("TypeEnv.zig").present(actual.kind) and inference.availability.missing(self) != null) {
        proof = try Proof.create(context.localAllocator(), .{ .established = inference.availability });
    }
    try context.type_env.onAssign(context, binding, actual.kind, may_narrow, proof);
}
