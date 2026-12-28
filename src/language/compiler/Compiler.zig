const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Value = bc.Value;
const Span = source.Span;
const ModuleGraph = @import("../ModuleGraph.zig");
const Diagnostic = source.Diagnostic;
const modules = @import("modules.zig");
const groups = @import("groups.zig");
const symbols = @import("symbols.zig");
const lowering = @import("lowering.zig");
const declarations = @import("declarations.zig");
const specialize = @import("specialize.zig");
const Context = @import("Context.zig");
const function_types = @import("../function_types.zig");
const Compiler = @This();
const Environment = symbols.Environment;
const Build = lowering.Build;

/// Templates and expansions may switch the lexical environment while
/// the module owning this part of the build remains the same.
owner: *Environment,
environment: *Environment,
/// Persistent payloads only. Name resolution, loop patch lists and the
/// linked output columns belong to build.syntax_allocator.
allocator: std.mem.Allocator,
diagnostic: *?Diagnostic,
blocked: ?*Blocked = null,
global_annotations: std.AutoHashMapUnmanaged(u32, symbols.GlobalAnnotation) = .{},
forward: @import("Forward.zig").State = .idle,
projection: ?*@import("TypeQuery.zig").Projection = null,
query: ?*@import("TypeQuery.zig").Frame = null,
free_queries: ?*@import("TypeQuery.zig").Frame = null,
first_flow: usize = std.math.maxInt(usize),
functions: std.ArrayList(declarations.Function) = .empty,
records: std.ArrayList(declarations.Record) = .empty,
pending_bodies: std.ArrayList(declarations.PendingBody) = .empty,
dependency: ?*symbols.Inference = null,
visibility: symbols.Visibility = .script,
/// A declaration query can enter an inferred body with its own locals and
/// flow facts. The set of global declarations already available stays put.
declaration_point: ?usize = null,
globals_ready: bool = false,
parameters: std.ArrayList(bc.Parameter) = .empty,
next_parameter: usize = 0,
exports: std.ArrayList(bc.Export) = .empty,
export_names: std.StringHashMapUnmanaged(void) = .{},
default_output: ?bc.Output = null,
expression_depth: usize = 0,
instantiation_depth: usize = 0,
build: *Build,
global_base: u32,
/// The module entry, followed by its source functions and generated bodies.
function_base: u32,

pub fn init(allocator: std.mem.Allocator, diagnostic: *?Diagnostic, unit: *ModuleGraph.Unit, module_index: u32, build: *Build) Compiler {
    const environment = &build.environments[module_index];
    environment.* = .{ .unit = unit, .module_index = module_index };
    return .{ .owner = environment, .environment = environment, .allocator = allocator, .diagnostic = diagnostic, .build = build, .global_base = @intCast(build.types.items.len), .function_base = @intCast(build.functions.items.len) };
}

pub fn enter(self: *Compiler, scope: *Environment) *Environment {
    const previous = self.environment;
    self.environment = scope;
    return previous;
}

/// A script declaration establishes its own type, regardless of the header,
/// module, or inferred body that requested it. Its dependencies must be
/// satisfied at this point and do not leak into the requester's scope.
const Caller = struct {
    depth: usize,
    environment: *Environment,
    projection: ?*@import("TypeQuery.zig").Projection,
    point: ?usize,
    visibility: symbols.Visibility,
    dependency: ?*symbols.Inference,

    pub fn restore(saved: Caller, compiler: *Compiler) void {
        compiler.expression_depth = saved.depth;
        compiler.environment = saved.environment;
        compiler.projection = saved.projection;
        compiler.declaration_point = saved.point;
        compiler.visibility = saved.visibility;
        compiler.dependency = saved.dependency;
    }
};

pub fn save(self: *Compiler) Caller {
    return .{
        .depth = self.expression_depth,
        .environment = self.environment,
        .projection = self.projection,
        .point = self.declaration_point,
        .visibility = self.visibility,
        .dependency = self.dependency,
    };
}

pub fn enterDeclaration(self: *Compiler, point: usize) Caller {
    const saved = self.save();
    self.environment = self.owner;
    // A different declaration starts its own expression tree.
    self.expression_depth = 0;
    self.declaration_point = point;
    self.projection = null;
    self.visibility = .script;
    self.dependency = null;
    return saved;
}

pub fn fail(self: *Compiler, span: Span, comptime format: []const u8, args: anytype) error{LanguageError} {
    const detail = Diagnostic.set(self.diagnostic, span, format, args);
    detail.setSource(self.environment.unit.name, self.environment.unit.source_text);
    return error.LanguageError;
}
pub fn narrow(self: *Compiler, value: usize, span: Span) !u32 {
    return std.math.cast(u32, value) orelse self.fail(span, "program exceeds bytecode index capacity", .{});
}
pub fn internFunctionType(self: *Compiler, sig: function_types.FunctionType) !u32 {
    return function_types.intern(self.allocator, &self.build.function_types, sig);
}

pub fn typeOf(self: *Compiler, annotation: ast.Annotation) anyerror!Type {
    return typeOfInContext(self, null, annotation);
}

pub fn typeOfInContext(self: *Compiler, context: ?*Context, annotation: ast.Annotation) anyerror!Type {
    if (self.forward == .scanning and annotation.value == .type_of) {
        self.forward.scanning.uses.deferred += 1;
        // A scan records lexical inputs and control flow only. Optionality
        // and type validity belong to the query at the declaration point.
        if (context) |ctx| if (ctx.uses != null) {
            _ = try specialize.evalTypeOf(self, ctx, annotation.value.type_of);
        };
        return .any;
    }
    if (context) |ctx| if (self.forward != .scanning and ctx.effectsOnly()) return .any;
    const base = try baseTypeOf(self, context, annotation);
    if (!annotation.optional) return base;
    if (base.optionalOf()) |opt| return opt;
    if (annotation.namedType()) |raw| return self.fail(annotation.span, "type '{s}' cannot be optional", .{raw});
    return self.fail(annotation.span, "type '{f}' cannot be optional", .{self.fmtType(base)});
}

fn baseTypeOf(self: *Compiler, context: ?*Context, annotation: ast.Annotation) anyerror!Type {
    switch (annotation.value) {
        .inferred => return self.fail(annotation.span, "'_' is only valid as an inferred function return type", .{}),
        .type_of => |expr| return specialize.evalTypeOf(self, context, expr),
        .function => |sig_ann| {
            const syntax = self.build.syntax_allocator;
            var fixed_count: usize = 0;
            var pos_count: usize = 0;
            var variadic: ?Type = null;
            for (sig_ann.params) |p| {
                if (p.variadic) {
                    variadic = try typeOfInContext(self, context, p.annotation.*);
                } else {
                    fixed_count += 1;
                    if (!p.named) pos_count += 1;
                }
            }
            const params = try syntax.alloc(function_types.Param, fixed_count);
            var next: usize = 0;
            for (sig_ann.params) |p| {
                if (p.variadic) continue;
                params[next] = .{
                    .name = if (p.named) p.name else null,
                    .kind = try typeOfInContext(self, context, p.annotation.*),
                    .optional = p.optional,
                };
                next += 1;
            }
            const result = if (sig_ann.result) |res| try typeOfInContext(self, context, res.*) else Type.unit;
            if (self.forward == .scanning) {
                self.forward.scanning.uses.deferred += 1;
                return .function;
            }
            const id = try self.internFunctionType(.{
                .params = params,
                .positional_count = pos_count,
                .variadic = variadic,
                .result = result,
            });
            return Type.functionSignature(id);
        },
        .named => |raw_name| {
            if (Type.parse(raw_name)) |kind| return kind;
            if (std.mem.findScalarLast(u8, raw_name, '.')) |dot| {
                const owner = modules.imported(self, raw_name[0..dot], annotation.span) orelse return self.fail(annotation.span, "unknown type namespace '{s}'", .{raw_name[0..dot]});
                const exposed = try modules.importedExport(self, owner, raw_name[dot + 1 ..], annotation.span);
                if (exposed.target == .record) return Type.record(exposed.target.record);
            } else if (self.environment.unit.resolverAt(annotation.span.start).typeSymbol(self.environment.unit.scopeAt(annotation.span.start), raw_name)) |member| {
                if (member.module == self.environment.module_index) {
                    if (self.environment.records.get(member.name)) |index| return Type.record(index);
                } else {
                    const exposed = modules.memberExport(self, member);
                    if (exposed.target == .record) return Type.record(exposed.target.record);
                }
            }
            return self.fail(annotation.span, "unknown type '{s}'", .{raw_name});
        },
    }
}

pub fn fmtType(self: *const Compiler, kind: Type) bc.TypeFormatter {
    return bc.fmtType(self.build.records.items, self.build.function_types.items, kind);
}

pub fn enterExpression(self: *Compiler, span: Span) !void {
    if (self.expression_depth >= ast.max_depth) return self.fail(span, "expression tree exceeds compilation depth {d}", .{ast.max_depth});
    self.expression_depth += 1;
}

/// A requested future write failed. Its ordinary lowering owns the error
/// order, including any preceding statements ignored by the projection.
/// Retain the failure as a hard stop even if recovery skips its source.
const Blocked = struct { end: usize, detail: Diagnostic };

pub fn deferOutput(self: *Compiler, span: Span) !void {
    const first = self.blocked orelse try self.build.syntax_allocator.create(Blocked);
    if (self.blocked == null or first.end > span.end)
        first.* = .{ .end = span.end, .detail = self.diagnostic.* orelse return error.LanguageError };
    self.blocked = first;
    self.diagnostic.* = null;
}

pub fn checkBlocked(self: *Compiler, position: usize) !void {
    const failure = self.blocked orelse return;
    if (position < failure.end) return;
    self.diagnostic.* = failure.detail;
    return error.LanguageError;
}

/// Discovery visits calls before their signatures are available. Discard
/// provisional errors and their unfinished control edges only in regions
/// whose value is not requested. Lowering checks them in source order.
pub const Checkpoint = struct {
    slot: u32,
    loops: usize,
    write: u32,

    pub fn save(ctx: *const Context) Checkpoint {
        return .{
            .slot = ctx.next_slot,
            .loops = ctx.loops.items.len,
            .write = if (ctx.compiler.projection) |p| p.next_write else 0,
        };
    }

    pub fn recover(at: Checkpoint, ctx: *Context, err: anyerror) !void {
        if (err != error.LanguageError or !ctx.effectsOnly()) return err;
        const owner = ctx.compiler;
        if (owner.projection) |p| {
            if (at.write <= p.requested_write and p.requested_write < p.next_write) return err;
        }
        if (owner.forward == .scanning) owner.forward.scanning.uses.deferError();
        owner.diagnostic.* = null;
        try at.restore(ctx);
    }

    pub fn restore(at: Checkpoint, ctx: *Context) !void {
        at.unwind(ctx);
        try ctx.type_env.invalidateGlobals(ctx);
    }

    pub fn unwind(at: Checkpoint, ctx: *Context) void {
        ctx.next_slot = at.slot;
        ctx.loops.shrinkRetainingCapacity(at.loops);
    }
};

pub fn incompatibleDimensions(self: *Compiler, span: Span, left: Type, right: Type) error{LanguageError} {
    return self.fail(span, "incompatible dimensions: {f} and {f}", .{ self.fmtType(left), self.fmtType(right) });
}

pub fn requireValue(self: *Compiler, expected: Type, value: Context.Ref, span: Span) !void {
    // An unknown physical dimension still admits either length or angle.
    if (value.refinement == .quantity and expected.unwrap().common(.quantity) != null) return;
    return self.require(expected, value.observed(), span);
}

pub fn require(self: *Compiler, expected: Type, actual: Type, span: Span) !void {
    if (!function_types.acceptsType(self.build.function_types.items, expected, actual, true))
        return self.fail(span, "expected {f}, found {f}", .{ self.fmtType(expected), self.fmtType(actual) });
}
pub fn addConstant(self: *Compiler, value: Value, span: Span) !u32 {
    const index = try self.narrow(self.build.constants.items.len, span);
    try self.build.constants.append(self.build.syntax_allocator, value);
    return index;
}

/// The slot is the function's identity from declaration through publication.
/// Keep both columns aligned even when lowering one signature needs another.
pub fn addFunction(self: *Compiler, function: bc.Function) !u32 {
    const build = self.build;
    const index = try self.narrow(build.functions.items.len, function.span);
    try build.functions.ensureUnusedCapacity(build.syntax_allocator, 1);
    try build.locations.ensureUnusedCapacity(build.syntax_allocator, 1);
    build.functions.appendAssumeCapacity(function);
    build.locations.appendAssumeCapacity(&.{});
    return index;
}

/// Keep the declaration's spelling in the constant pool so the usual
/// runtime slot check can compare identical slices. Equal names from
/// other records, pooled constants or external programs still work.
const Field = struct { slot: u32, name: []const u8, kind: Type };

pub fn recordField(self: *Compiler, context: *Context, kind: Type, name: []const u8, span: Span) !?Field {
    const record_index = kind.recordIndex() orelse return null;
    if (record_index >= self.build.records.items.len) return self.fail(span, "invalid struct type", .{});
    const record = try declarations.record(self, record_index, span, context.deferResult());
    for (record.fields, 0..) |field, index| if (std.mem.eql(u8, field.name, name))
        return .{ .slot = try self.narrow(index + 1, span), .name = field.name, .kind = field.kind };
    return self.fail(span, "type {s} has no field '{s}'", .{ record.name, name });
}

/// The group of the template the call was read with. The template names its
/// group in the module that declares it, wherever the call is.
pub fn operatorGroup(self: *Compiler, mixed: @FieldType(@FieldType(ast.Expr, "value"), "mixfix_call")) anyerror!u32 {
    return groups.groupNamed(self, mixed.form.group);
}
