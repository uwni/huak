//! A default is independent of the supplied arguments. Resolve it once in
//! the defining module. Applicability and the conversion at its return site
//! depend on the concrete parameter type of each specialization.
const std = @import("std");
const TypeQuery = @import("TypeQuery.zig");
const ast = @import("../ast.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Pool = @import("Pool.zig");
const specialize = @import("specialize.zig");
const declarations = @import("declarations.zig");
const function_types = @import("../function_types.zig");
const evaluation = @import("evaluation.zig");
const symbols = @import("symbols.zig");

pub const Expression = struct {
    body: Context.Body,
    pool: Pool,
    published: std.ArrayList(struct { kind: Type, function: u32 }) = .empty,

    fn publish(self: *Expression, compiler: *Compiler, owner: []const u8, param: ast.Parameter, result: Type) !u32 {
        for (self.published.items) |entry| if (entry.kind.eql(result)) return entry.function;
        const index = try declarations.addDefault(compiler, owner, param.name, result, param.span);
        const syntax = compiler.build.syntax_allocator;
        try self.published.append(syntax, .{ .kind = result, .function = index });
        try compiler.pending_bodies.append(syntax, .{ .function = index, .source = .{ .compiled = self } });
        return index;
    }

    pub fn install(self: *Expression, compiler: *Compiler, index: u32) !void {
        const syntax = compiler.build.syntax_allocator;
        var body = self.body;
        if (self.published.items[0].function == index) {
            try self.pool.publish(compiler, body.code, body.locations);
        } else {
            // Another target conversion may optimize differently. It shares
            // the immutable pool indices, never the mutable lowering columns.
            body.code = try syntax.dupe(bc.Instruction, body.code);
            body.locations = try syntax.dupe(bc.Location, body.locations);
        }
        body.install(compiler, index);
    }
};

const Candidate = struct {
    kind: Type,
    refinement: Context.Ref.Constraint = .unknown,
    value: union(enum) {
        literal: struct { value: bc.Value, retained: bool = false },
        expression: Expression,
        /// The annotation supplies the type while a global is still being
        /// inferred. An applicable default must be lowered with its final
        /// binding, just like an ordinary declared expression default.
        deferred: ?u32,
    },
};

pub const Defaults = union(enum) {
    pending,
    resolving,
    resolved: []const ?*Candidate,
};

/// Check the defaults in source order, including ones later ruled out by a
/// different positional argument. The source of a failure is the expression
/// itself, regardless of which call first required its type.
pub fn resolve(compiler: *Compiler, template: *specialize.Template, span: bc.Span) anyerror![]const ?*Candidate {
    const f = template.statement.value.function;
    switch (template.defaults) {
        .resolved => |items| {
            try template.default_availability.reuse(compiler);
            return items;
        },
        .resolving => return (TypeQuery.Cycle{ .span = span, .kind = .defaults, .name = f.name }).raise(compiler),
        .pending => {
            if (compiler.expression_depth != 0) {
                try TypeQuery.run(compiler, null, .{ .defaults = .{ .template = template, .span = span } });
                return template.defaults.resolved;
            }
            template.defaults = .resolving;
        },
    }
    try TypeQuery.enter(compiler, .{ .defaults = template });
    defer _ = TypeQuery.leave(compiler);
    const saved = compiler.enter(&compiler.build.environments[template.module]);
    defer compiler.environment = saved;
    const syntax = compiler.build.syntax_allocator;
    var inference: symbols.Inference = .{};
    inference.begin(compiler);
    defer inference.end(compiler, .signature);
    const info = template.parameters.?;
    var items: []?*Candidate = &.{};
    for (f.params, 0..) |param, i| {
        const expression = param.default orelse continue;
        if (items.len == 0) {
            items = try syntax.alloc(?*Candidate, info.layout.fixed());
            @memset(items, null);
        }
        const slot = info.layout.slot(i);
        const expected = info.declared_kinds[slot];
        const candidate = try syntax.create(Candidate);
        if (try evaluation.defaultLiteral(compiler, syntax, expression, f.params)) |value| {
            const actual = value.valueType();
            if (expected) |kind| try compiler.require(kind, actual, expression.span);
            candidate.* = .{ .kind = actual, .value = .{ .literal = .{ .value = value } } };
        } else {
            var pool: Pool = .{};
            if (specialize.compileDefaultBody(compiler, expression, expected, param.span, &pool)) |compiled| {
                candidate.* = .{ .kind = compiled.kind, .refinement = compiled.refinement, .value = .{ .expression = .{ .body = compiled.body, .pool = pool } } };
            } else |err| switch (err) {
                error.DeferredDefault => candidate.* = .{ .kind = expected.?, .value = .{ .deferred = null } },
                else => return err,
            }
        }
        items[slot] = candidate;
    }
    template.default_availability = inference.availability.asSignature();
    template.defaults = .{ .resolved = items };
    return items;
}

/// Before publication the expression indices are local to this template's
/// resolved defaults. Function subtyping already sees the exact optional
/// slots, without assigning any executable index or retaining literals.
pub fn describe(compiler: *Compiler, template: *specialize.Template, descriptor: *bc.Function, span: bc.Span) !void {
    const items = try resolve(compiler, template, span);
    const info = template.parameters.?;
    const layout = info.layout;
    const syntax = compiler.build.syntax_allocator;
    const parameters = descriptor.parameters;
    var constants: []?bc.Value = &.{};
    var functions: []?u32 = &.{};
    // Resolution checked annotated defaults in source order. Visit named
    // slots independently and stop at the first required positional slot
    // from the right. Only inferred slots need a specialization check.
    var next = items.len;
    while (next != 0) {
        next -= 1;
        const i = next;
        const candidate = items[i] orelse {
            if (i < layout.positional) break;
            continue;
        };
        const actual = candidate.refinement.forTarget(candidate.kind, parameters[i]);
        if (info.declared_kinds[i] == null and !function_types.acceptsType(compiler.build.function_types.items, parameters[i], actual, true)) {
            if (i < layout.positional) break;
            continue;
        }
        switch (candidate.value) {
            .literal => |literal| {
                if (constants.len == 0) constants = try declarations.defaultSlots(syntax, bc.Value, parameters.len);
                constants[i] = literal.value;
            },
            .expression, .deferred => {
                if (functions.len == 0) functions = try declarations.defaultSlots(syntax, u32, parameters.len);
                functions[i] = try compiler.narrow(i, span);
            },
        }
    }
    descriptor.defaults = constants;
    descriptor.default_functions = functions;
}

pub fn publish(compiler: *Compiler, template: *specialize.Template, descriptor: bc.Function, index: u32) anyerror!void {
    const items = template.defaults.resolved;
    const layout = template.parameters.?.layout;
    const owner = template.statement.value.function.name;
    const constants = try compiler.allocator.dupe(?bc.Value, descriptor.defaults);
    const functions = try compiler.allocator.dupe(?u32, descriptor.default_functions);
    for (constants, 0..) |*value, i| {
        if (value.* == null) continue;
        const literal = &items[i].?.value.literal;
        if (!literal.retained) {
            literal.value = try Pool.retain(compiler.allocator, literal.value);
            literal.retained = true;
        }
        value.* = literal.value;
    }
    for (functions) |*target| {
        const i = target.* orelse continue;
        const kind = descriptor.parameters[i];
        target.* = switch (items[i].?.value) {
            .expression => |*expr| try expr.publish(compiler, owner, layout.at(i), kind),
            .deferred => |*pending| blk: {
                if (pending.* == null) pending.* = try declarations.declareDefault(compiler, owner, layout.at(i), kind);
                break :blk pending.*;
            },
            .literal => unreachable,
        };
    }
    compiler.build.functions.items[index].defaults = constants;
    compiler.build.functions.items[index].default_functions = functions;
}
