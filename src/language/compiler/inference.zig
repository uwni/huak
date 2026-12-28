//! Refine the declared result while each argument's lexical environment
//! and narrowing are still current. This accumulator lives for one call.
const Context = @import("Context.zig");
const TypeEnv = @import("TypeEnv.zig");
const Forward = @import("Forward.zig");
const builtin = @import("../builtin.zig");
const Type = @import("../bytecode.zig").Type;

pub const Result = struct {
    id: builtin.Id,
    kind: Type,
    first: Type = .any,
    callbacks: builtin.Callbacks,
    invokes_script: bool = false,
    guard: ?*Forward.Proof = null,

    pub fn init(signature: builtin.Signature) Result {
        return .{ .id = signature.id, .kind = signature.result, .callbacks = .of(signature.id) };
    }

    /// Slots are formal indices. Only explicit actuals contribute facts.
    /// Positional slots arrive in order even when named arguments follow.
    pub fn observe(self: *Result, slot: usize, actual: Type) void {
        switch (self.id) {
            .copy, .reverse, .closed => self.kind = actual,
            .unit, .lerp, .apply => if (self.kind.is(.any) and actual.isVector()) {
                self.kind = actual;
            },
            .rectangle, .circle, .ellipse, .arc, .bezier, .path => {
                if (self.kind.is(.path_or_shape)) self.kind = curveType(actual) orelse return;
            },
            .joined, .region_union, .region_intersection, .region_difference => {
                if (slot == 0) self.first = actual;
                if (slot == 1) {
                    if (self.first.is(.shape) or actual.is(.shape)) self.kind = .shape;
                    if (self.first.is(.path) and actual.is(.path)) self.kind = .path;
                }
            },
            else => {},
        }
    }
};

/// Inspecting a back edge must not trigger diagnostics out of order.
/// A global contract belongs to its declaration, whether or not a
/// preceding use already requested it.
pub fn mayInvokeBinding(context: *Context, binding: @import("symbols.zig").Binding, span: @import("../source.zig").Span) !bool {
    const compiler = context.compiler;
    const symbol = binding.symbol;
    const known = Forward.observed(compiler, binding) orelse null;
    if (known) |kind| if (!kind.is(.any)) return builtin.Callbacks.callable(kind);
    const source = if (context.entry and context.uses != null) context.uses.?.types.get(TypeEnv.keyOf(binding)) else null;
    const proof = if (source) |ordinal|
        try compiler.forward.scanning.callback(ordinal)
    else if (known == null and !binding.local and symbol.index >= compiler.global_base)
        try Forward.Proof.create(context.localAllocator(), .{ .callback_global = .{ .index = symbol.index, .span = span } })
    else
        return true;
    try context.type_env.invalidateUnless(context, proof);
    return false;
}

pub fn argument(context: *Context, expr: *@import("../ast.zig").Expr, expected: Type, slot: usize, result: ?*Result) anyerror!Context.Ref {
    const previous = context.demand;
    defer context.demand = previous;
    const callback = result != null and result.?.callbacks.mayInvoke(slot, .any);
    const track = callback and context.entry and (context.uses != null or context.compiler.projection != null);
    const ordinal = if (track and context.compiler.projection != null) context.compiler.projection.?.next_write else 0;
    if (track) context.demand = try context.writeDemand();
    const actual = try @import("expressions.zig").compileExpressionWithExpected(context.compiler, context, expr, expected);
    try context.compiler.require(expected, actual.kind, expr.span);
    if (track) context.capture(context.demand, actual.kind);
    if (result) |r| {
        r.observe(slot, actual.kind);
        if (callback and builtin.Callbacks.callable(actual.kind)) {
            if (track and actual.kind.is(.any)) {
                const proof = if (context.uses) |uses| blk: {
                    const id = context.demand.write;
                    const guard = try context.compiler.forward.scanning.callback(id);
                    uses.inputs.items[id].proof = guard;
                    break :blk guard;
                } else context.compiler.projection.?.proof(ordinal);
                if (proof) |guard| {
                    r.guard = try TypeEnv.combine(context.localAllocator(), r.guard, guard);
                    return actual;
                }
            }
            r.invokes_script = true;
        }
    }
    return actual;
}

pub fn curveType(point: Type) ?Type {
    return if (point.is(.vec2)) .path else if (point.is(.vec3)) .shape else null;
}
