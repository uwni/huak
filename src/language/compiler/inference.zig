//! Check relationships between arguments and refine the result as each
//! argument is lowered in its own lexical and flow environment.
const ast = @import("../ast.zig");
const Span = @import("../source.zig").Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const TypeEnv = @import("TypeEnv.zig");
const Forward = @import("Forward.zig");
const builtin = @import("../builtin.zig");
const Type = @import("../bytecode.zig").Type;

pub const Result = struct {
    id: builtin.Id,
    kind: Type,
    first: Type = .any,
    refinement: Context.Ref.Constraint = .unknown,
    callbacks: builtin.Callbacks,
    invokes_script: bool = false,
    guard: ?*Forward.Proof = null,

    pub fn init(signature: builtin.Signature) Result {
        return .{ .id = signature.id, .kind = signature.result, .callbacks = .of(signature.id) };
    }

    /// Slots are formal indices. Only explicit actuals contribute facts.
    /// Positional slots arrive in order even when named arguments follow.
    fn observe(self: *Result, compiler: *Compiler, slot: usize, actual: Type, expr: *ast.Expr) !void {
        switch (self.id) {
            .copy, .reverse, .closed => self.kind = actual,
            .vec2, .vec3 => try coordinate(compiler, &self.first, actual, expr, expr.span),
            .min, .max, .atan2 => {
                if (incompatible(self.first, actual)) return compiler.incompatibleDimensions(expr.span, self.first, actual);
                if (self.id != .atan2) self.refinement = .dimension(@import("../numeric.zig").sharedDimension(self.first, actual));
                self.first = actual;
            },
            .abs => self.refinement = .dimension(actual),
            .pow => if (slot == 0 and (actual.is(.int) or actual.is(.number))) {
                self.refinement = .{ .exact = .number };
            },
            .sqrt => if (actual.scalarDimension()) |d| {
                const dim = @import("drawing").units.Unary.sqrt.resultDimension(d) catch |err| switch (err) {
                    error.InvalidPower => return compiler.fail(expr.span, "square root requires even dimension exponents", .{}),
                    else => return err,
                };
                self.refinement = .{ .exact = Type.fromDimension(dim).builtinKind().? };
            } else if (actual.is(.quantity)) {
                self.refinement = .physical;
            },
            .dot, .lerp => if (actual.isVector()) {
                if (self.first.isVector()) try compiler.require(self.first, actual, expr.span);
                self.first = actual;
                if (self.kind.is(.any)) self.kind = actual;
            },
            .unit, .apply => if (self.kind.is(.any) and actual.isVector()) {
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

/// A number at a join may still carry an integer. Only a materialized
/// float or an operation that guarantees one forces a floating range.
pub fn isReal(context: *Context, value: Context.Ref) bool {
    if (value.refinement == .exact) return value.refinement.exact == .number;
    if (!value.kind.is(.number)) return false;
    if (value.real) return true;
    const origin = value.origin orelse return false;
    return switch (origin) {
        .global, .constant => true,
        .local => |i| context.local_types.items[context.code.items(.instruction)[i].a].is(.number),
        .register => |i| switch (context.code.items(.instruction)[i].op) {
            .call, .finish_result, .divide, .power => true,
            else => false,
        },
    };
}

fn incompatible(a: Type, b: Type) bool {
    return a.isScalar() and b.isScalar() and a.common(b) == null;
}

pub fn coordinate(compiler: *Compiler, known: *Type, actual: Type, expr: *ast.Expr, span: Span) !void {
    known.* = mergeCoordinate(known.*, actual, expr) orelse return compiler.fail(span, "vector coordinates have incompatible dimensions", .{});
}

/// Intersect coordinate constraints, retaining a specific unit through a
/// generic quantity. Supply an expression where a bare zero may adopt the
/// shared unit. Only a known nonzero number then rules out a physical axis.
pub fn mergeCoordinate(known: Type, actual: Type, promotable: ?*ast.Expr) ?Type {
    if (actual.is(.any) or actual.is(.scalar)) return known;
    if (promotable) |expr| if (Type.number.accepts(actual) and !nonzeroLiteral(expr)) return known;
    if (incompatible(known, actual)) return null;
    return if (known.is(.any) or known.is(.quantity)) actual else known;
}

fn nonzeroLiteral(expr: *ast.Expr) bool {
    return switch (ast.ungroup(expr).value) {
        .integer => |value| value != 0,
        .float => |value| value != 0,
        .unary => |unary| unary.op != .logical_not and nonzeroLiteral(unary.operand),
        else => false,
    };
}

/// Inspecting a back edge must not trigger diagnostics out of order.
/// A global contract belongs to its declaration, whether or not a
/// preceding use already requested it.
pub fn mayInvokeBinding(context: *Context, binding: @import("symbols.zig").Binding, span: Span) !bool {
    const compiler = context.compiler;
    const symbol = binding.symbol;
    const known = Forward.observed(compiler, binding) orelse null;
    if (known) |kind| if (!kind.is(.any)) return builtin.Callbacks.callable(kind);
    const proof = if (@import("ValueUses.zig").origin(context, binding)) |ordinal|
        try Forward.callback(context, ordinal)
    else if (known == null and !binding.local and symbol.index >= compiler.global_base)
        try Forward.Proof.create(context.localAllocator(), .{ .callback_global = .{ .index = symbol.index, .span = span } })
    else
        return true;
    try context.type_env.invalidateUnless(context, proof);
    return false;
}

pub fn argument(context: *Context, expr: *ast.Expr, expected: Type, slot: usize, result: ?*Result) anyerror!Context.Ref {
    const previous = context.demand;
    defer context.demand = previous;
    const callback = result != null and result.?.callbacks.mayInvoke(slot, .any);
    const track = callback and context.entry and (context.uses != null or context.compiler.projection != null);
    if (track) context.demand = try context.writeDemand(.{ .argument = .{ .expr = expr, .expected = expected } });
    const actual = try @import("expressions.zig").compileExpressionWithExpected(context.compiler, context, expr, expected);
    try context.compiler.requireValue(expected, actual, expr.span);
    if (track) try context.capture(context.demand, actual.kind);
    if (result) |r| {
        try r.observe(context.compiler, slot, actual.observed(), expr);
        if (callback and builtin.Callbacks.callable(actual.kind)) {
            if (track and actual.kind.is(.any)) {
                const guard = try Forward.callback(context, context.demand.write);
                r.guard = try TypeEnv.combine(context.localAllocator(), r.guard, guard);
            } else r.invokes_script = true;
        }
    }
    return actual;
}

pub fn curveType(point: Type) ?Type {
    return if (point.is(.vec2)) .path else if (point.is(.vec3)) .shape else null;
}
