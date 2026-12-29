//! Compile-time evaluation of constant defaults, and which function defaults need a default function.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const Value = bc.Value;
const units = @import("drawing").units;
const numeric = @import("../numeric.zig");
const modules = @import("modules.zig");
const Compiler = @import("Compiler.zig");
const expressions = @import("expressions.zig");
const namedConstant = expressions.namedConstant;
const ungroup = ast.ungroup;

pub fn integer(self: *Compiler, magnitude: u64, span: bc.Span) !Value {
    const value = std.math.cast(i64, magnitude) orelse return self.fail(span, "integer literal is outside int range", .{});
    return .{ .int = value };
}

/// The sign belongs to the unary expression. Only the negative endpoint
/// permits a magnitude one greater than maxInt(i64).
pub fn signedMinimum(unary: @FieldType(@FieldType(ast.Expr, "value"), "unary")) ?Value {
    if (unary.op != .negate) return null;
    const literal = ungroup(unary.operand);
    if (literal.value != .integer or literal.value.integer != @as(u64, 1) << 63) return null;
    return .{ .int = std.math.minInt(i64) };
}

pub fn unitFactor(self: *Compiler, suffix: @FieldType(@FieldType(ast.Expr, "value"), "quantity"), kind: bc.Type) !Value {
    try self.require(.scalar, kind, suffix.operand.span);
    return .{ .quantity = try units.applyUnit(1, suffix.unit) };
}

fn constantOperator(binary: @FieldType(@FieldType(ast.Expr, "value"), "binary")) ?bc.Op {
    // Concatenation requires execution storage. A nested concatenation
    // marks its entire default dynamic during the reference walk.
    if (binary.op == .add and ungroup(binary.left).value == .string) return null;
    return switch (binary.op) {
        inline .add, .subtract, .multiply, .divide, .remainder, .power => |tag| @field(bc.Op, @tagName(tag)),
        else => null,
    };
}

pub fn constantValue(self: *Compiler, storage: std.mem.Allocator, expression_: *ast.Expr, function_parameters: ?[]const ast.Parameter) anyerror!Value {
    try self.enterExpression(expression_.span);
    defer self.expression_depth -= 1;
    return switch (expression_.value) {
        .grouped => |inner| constantValue(self, storage, inner, function_parameters),
        .integer => |value| integer(self, value, expression_.span),
        .float => |value| .{ .number = value },
        .quantity => |quantity| blk: {
            const operand = try constantValue(self, storage, quantity.operand, function_parameters);
            const unit = try unitFactor(self, quantity, operand.valueType());
            break :blk numeric.arithmetic(.multiply, operand, unit, .finite) catch |err|
                self.fail(expression_.span, "invalid constant quantity: {s}", .{@errorName(err)});
        },
        .binary => |binary| blk: {
            const op = constantOperator(binary) orelse return self.fail(expression_.span, "parameter default must be a constant literal", .{});
            const left = try constantValue(self, storage, binary.left, function_parameters);
            const right = try constantValue(self, storage, binary.right, function_parameters);
            break :blk numeric.arithmetic(op, left, right, .finite) catch |err| self.fail(expression_.span, "invalid constant parameter default: {s}", .{@errorName(err)});
        },
        .boolean => |value| .{ .boolean = value },
        .none => .none,
        .list => |items| blk: {
            const values = try storage.alloc(Value, items.len);
            for (items, values) |item, *value| value.* = try constantValue(self, storage, item, function_parameters);
            break :blk @import("../types.zig").listView(values);
        },
        .dict => |entries| blk: {
            const dictionary = try storage.create(bc.types.Dict);
            dictionary.* = .{};
            for (entries) |entry| {
                const key = try storage.dupe(u8, entry.key);
                const value = try constantValue(self, storage, entry.value, function_parameters);
                const stored = try dictionary.entries.getOrPut(storage, key);
                if (stored.found_existing) return self.fail(entry.span, "duplicate dictionary key '{s}'", .{key});
                stored.value_ptr.* = value;
            }
            break :blk .{ .dict = dictionary };
        },
        .vector => |v| blk: {
            const x = try constantValue(self, storage, v.x, function_parameters);
            const y = try constantValue(self, storage, v.y, function_parameters);
            break :blk (if (v.z) |z|
                numeric.makeVector(3, .{ x, y, try constantValue(self, storage, z, function_parameters) }, .finite)
            else
                numeric.makeVector(2, .{ x, y }, .finite)) catch |err| self.fail(expression_.span, "invalid constant vector: {s}", .{@errorName(err)});
        },
        .string => |value| .{ .string = try storage.dupe(u8, value) },
        .name => |name| blk: {
            if (function_parameters) |parameters| {
                for (parameters) |parameter| if (std.mem.eql(u8, parameter.name, name))
                    return self.fail(expression_.span, "function default cannot reference parameter '{s}'", .{name});
            }
            if (self.environment.unit.resolverAt(expression_.span.start).readable(0, name)) |readable| {
                if (readable == .imported and readable.imported == .member) {
                    const member = readable.imported.member;
                    if (self.build.graph.units.items[member.module].native_namespace) |native| if (builtin.namespaceConstant(native, member.name)) |value| break :blk value;
                }
                if (function_parameters != null) return self.fail(expression_.span, "function default cannot reference nonconstant binding '{s}'", .{name});
            }
            break :blk namedConstant(name) orelse return self.fail(expression_.span, "parameter default must be a constant literal", .{});
        },
        .member => |member| blk: {
            const object = ungroup(member.object);
            var root = object;
            while (root.value == .member) root = ungroup(root.value.member.object);
            if (root.value == .name) if (function_parameters) |parameters| for (parameters) |parameter| if (std.mem.eql(u8, parameter.name, root.value.name))
                return self.fail(expression_.span, "function default cannot reference parameter '{s}'", .{root.value.name});
            if (modules.moduleExpression(self, object)) |index| if (self.build.graph.units.items[index].native_namespace) |native| {
                if (builtin.namespaceConstant(native, member.name)) |value| break :blk value;
            };
            if (object.value == .name) {
                const name = object.value.name;
                const native = if (modules.imported(self, name, expression_.span)) |index|
                    self.build.graph.units.items[index].native_namespace
                else if (self.environment.unit.resolverAt(expression_.span.start).readable(0, name) == null) builtin.Namespace.parse(name) else null;
                if (native) |domain| if (builtin.namespaceConstant(domain, member.name)) |value| break :blk value;
            }
            return self.fail(expression_.span, "parameter default must be a constant literal", .{});
        },
        .unary => |unary| blk: {
            if (signedMinimum(unary)) |minimum| break :blk minimum;
            const operand = try constantValue(self, storage, unary.operand, function_parameters);
            switch (unary.op) {
                .positive => if (operand.valueType().isScalar() or operand.valueType().isVector()) break :blk operand,
                .negate => break :blk numeric.negateValidated(operand) catch |err|
                    self.fail(expression_.span, "invalid constant parameter default: {s}", .{@errorName(err)}),
                .logical_not => if (operand == .boolean) break :blk .{ .boolean = !operand.boolean },
            }
            return self.fail(expression_.span, "invalid constant parameter default", .{});
        },
        else => return self.fail(expression_.span, "parameter default must be a constant literal", .{}),
    };
}

pub fn defaultLiteral(self: *Compiler, storage: std.mem.Allocator, expression: *ast.Expr, parameters: []const ast.Parameter) !?Value {
    var references: DefaultReferences = .{ .compiler = self, .parameters = parameters, .allocator = self.build.syntax_allocator };
    try ast_walk.walk(&references, .{ .expression = expression });
    if (references.dynamic) return null;
    return try constantValue(self, storage, expression, parameters);
}

const DefaultReferences = struct {
    pub const walk_annotations = true;
    allocator: std.mem.Allocator,
    compiler: *Compiler,
    parameters: []const ast.Parameter,
    dynamic: bool = false,
    pub fn enter(self: *DefaultReferences, node: ast_walk.Node) !bool {
        if (node != .expression) return true;
        const expression = node.expression;
        switch (expression.value) {
            .name => |name| {
                const unit = self.compiler.environment.unit;
                const scope = unit.scopeAt(expression.span.start);
                const readable = unit.resolverAt(expression.span.start).readable(scope, name);
                const local_shadow = readable != null and readable.? == .ordinary and readable.?.ordinary.scope != 0;
                if (!local_shadow) {
                    for (self.parameters) |param| if (std.mem.eql(u8, param.name, name))
                        return self.compiler.fail(expression.span, "function default cannot reference parameter '{s}'", .{name});
                    if (namedConstant(name) == null or unit.resolverAt(expression.span.start).readable(0, name) != null) self.dynamic = true;
                }
            },
            .binary => |binary| if (constantOperator(binary) == null) {
                self.dynamic = true;
            },
            .integer, .float, .quantity, .boolean, .none, .string, .list, .dict, .vector, .unary, .grouped => {},
            else => self.dynamic = true,
        }
        return true;
    }
};
