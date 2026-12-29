//! A unit's precedence groups and relations, and checking each mixfix binding against its callee.
const std = @import("std");
const ast = @import("../ast.zig");
const Parser = @import("../Parser.zig");
const source = @import("../source.zig");
const builtin = @import("../builtin.zig");
const Span = source.Span;
const precedence = @import("../precedence.zig");
const modules = @import("modules.zig");
const Compiler = @import("Compiler.zig");

pub fn groupNamed(self: *Compiler, name: ast.OperatorName) !u32 {
    const previous = self.environment;
    if (name.module) |module| self.environment = &self.build.environments[module];
    defer self.environment = previous;
    if (name.namespace) |alias| {
        const owner = modules.imported(self, alias, name.span) orelse return self.fail(name.span, "unknown module namespace '{s}'", .{alias});
        const exposed = try modules.importedExport(self, owner, name.name, name.span);
        if (exposed.target != .precedence) return self.fail(name.span, "export '{s}' is not a precedence group", .{name.name});
        return exposed.target.precedence;
    }
    if (self.environment.unit.resolverAt(name.span.start).precedence(self.environment.unit.scopeAt(name.span.start), name.name)) |member| return modules.memberExport(self, member).target.precedence;
    if (self.environment.group_names.get(name.name)) |id| return id;
    return precedence.builtinNamed(name.name) orelse self.fail(name.span, "unknown precedence group '{s}'", .{name.name});
}

pub fn collectPrecedence(self: *Compiler) !void {
    const table = &self.build.precedence;
    const scratch = self.build.syntax_allocator;
    for (self.environment.unit.script.statements) |statement| {
        if (statement.value != .precedence_group) continue;
        const group = statement.value.precedence_group;
        if (self.environment.group_names.contains(group.name)) return self.fail(statement.span, "duplicate precedence group '{s}'", .{group.name});
        if (self.environment.unit.resolverAt(statement.span.start).precedence(0, group.name) != null or modules.imported(self, group.name, statement.span) != null)
            return self.fail(statement.span, "precedence group '{s}' conflicts with an imported name", .{group.name});
        if (precedence.builtinNamed(group.name) != null) return self.fail(statement.span, "cannot redefine builtin precedence group '{s}'", .{group.name});
        const id = table.add(group.name, self.environment.module_index, group.associativity, statement.span) catch |err| {
            if (err == error.OutOfMemory) return err;
            return self.fail(statement.span, "cannot declare precedence group '{s}': {s}", .{ group.name, @errorName(err) });
        };
        try self.environment.group_names.put(scratch, group.name, id);
    }
    if (self.environment.group_names.count() != 0) try linkPrecedenceRelations(self);
    try checkMixfix(self);
}

/// A notation may describe a declared function before a later value
/// shadows its name. Expressions still use the ordinary lexical resolver.
pub fn bindsValue(self: *Compiler, name: []const u8, span: Span) bool {
    const unit = self.environment.unit;
    const readable = unit.resolverAt(span.start).readable(unit.scopeAt(span.start), name) orelse return true;
    if (readable != .ordinary or readable.ordinary.span.start <= span.start) return true;
    return !self.environment.functions.contains(name) and !self.environment.templates.contains(name);
}

/// A notation must be valid before any call is compiled. Use only the
/// declared slots here, since types can depend on later script assignments.
fn checkMixfix(self: *Compiler) !void {
    for (self.environment.unit.headers.operators) |header| {
        const statement = header.statement;
        const binding = statement.value.mixfix_binding;
        const name = binding.target.name;
        const group = binding.form.group;
        const call = self.environment.unit.resolverAt(statement.span.start).callable(header.scope, name);
        var enclosing: ?Parser.ScopeId = header.scope;
        var expansion = false;
        while (enclosing) |id| : (enclosing = self.environment.unit.headers.scopes[id].parent) if (self.environment.unit.headers.scopes[id].kind == .expansion) {
            expansion = true;
            break;
        };
        if (binding.target.namespace == null and expansion) continue;
        if (binding.target.namespace == null and call.shadowed and bindsValue(self, name, statement.span)) {
            _ = try groupNamed(self, group);
            continue;
        }
        const target = if (binding.target.namespace != null) (try modules.qualifiedTarget(self, binding.target)).target else modules.callTarget(self, name, call.member);
        const arity = binding.form.arity();
        const match = if (target) |callee| accepts(self, callee, arity) else null;
        const result = match orelse return self.fail(statement.span, "mixfix binding requires a callable function '{s}'", .{name});
        const record = target.? == .record;
        const kind: []const u8 = if (record) "struct" else "function";
        if (result.required_named) |missing| {
            const slot: []const u8 = if (record) "field" else "parameter";
            return self.fail(statement.span, "mixfix {s} '{s}' has required named {s} '{s}'", .{ kind, name, slot, missing });
        }
        if (!result.accepted)
            return self.fail(statement.span, "mixfix {s} '{s}' does not accept {d} arguments", .{ kind, name, arity });
        _ = try groupNamed(self, group);
    }
}

const Match = struct {
    accepted: bool,
    required_named: ?[]const u8 = null,

    fn function(params: []const ast.Parameter, arity: usize) Match {
        const layout = ast.ParameterLayout.init(params);
        return slots(params, layout.positional, layout.rest != null, arity);
    }

    fn slots(items: anytype, positional: usize, variadic: bool, arity: usize) Match {
        for (items[positional + @intFromBool(variadic) ..]) |item| {
            if (item.default == null) return .{ .accepted = false, .required_named = item.name };
        }
        // The parser enforces trailing defaults for parameters and fields.
        return .{ .accepted = if (arity < positional) items[arity].default != null else arity == positional or variadic };
    }
};

fn accepts(self: *Compiler, target: modules.CallTarget, arity: usize) ?Match {
    switch (target) {
        .builtin => |id| return .{ .accepted = builtin.signature(id).acceptsPositionalCount(arity) },
        .template => |id| return .function(self.build.templates.items[id].statement.value.function.params, arity),
        .function => |id| {
            if (id >= self.function_base) return .function(self.functions.items[id - self.function_base - 1].statement.value.function.params, arity);
            const f = self.build.functions.items[id];
            return .{ .accepted = f.acceptsPositionalCount(arity), .required_named = f.requiredNamedParameter() };
        },
        .record => |id| {
            const base = self.build.records.items.len - self.records.items.len;
            if (id >= base) {
                const r = self.records.items[id - base].statement.value.structure;
                return .slots(r.fields, r.positional_count, false, arity);
            }
            const r = self.build.records.items[id];
            return .{ .accepted = r.acceptsPositionalCount(arity), .required_named = r.requiredNamedField() };
        },
        else => return null,
    }
}

fn linkPrecedenceRelations(self: *Compiler) !void {
    const table = &self.build.precedence;
    const scratch = self.build.syntax_allocator;
    // A module can insert its groups into an established order, but must
    // not change the meaning of two groups owned by another module.
    const count = table.groups().len;
    var before = try std.bit_set.Dynamic.initEmpty(scratch, count * count);
    defer before.deinit(scratch);
    for (table.groups(), 0..) |left, i| {
        if (left.module == self.environment.module_index) continue;
        for (table.groups()[0..i], 0..) |right, j| {
            if (right.module == self.environment.module_index) continue;
            if ((try table.compare(@intCast(i), @intCast(j))) == .unrelated) before.set(i * count + j);
        }
    }
    var last_span: Span = .{ .start = 0, .end = 0 };
    for (self.environment.unit.script.statements) |statement| {
        if (statement.value != .precedence_group) continue;
        last_span = statement.span;
        const group = statement.value.precedence_group;
        const id = self.environment.group_names.get(group.name).?;
        for (group.relations) |relation| {
            const other = try groupNamed(self, relation.target);
            const higher = if (relation.direction == .above) id else other;
            const lower = if (relation.direction == .above) other else id;
            table.above(higher, lower) catch |err| {
                if (err == error.OutOfMemory) return err;
                return self.fail(relation.span, "invalid precedence relation: {s}", .{@errorName(err)});
            };
        }
    }
    table.validate() catch |err| {
        if (err == error.OutOfMemory) return err;
        return self.fail(last_span, "invalid precedence graph: {s}", .{@errorName(err)});
    };
    for (table.groups(), 0..) |left, i| {
        if (left.module == self.environment.module_index) continue;
        for (table.groups()[0..i], 0..) |right, j| {
            if (right.module == self.environment.module_index or !before.isSet(i * count + j)) continue;
            if ((try table.compare(@intCast(i), @intCast(j))) != .unrelated)
                return self.fail(last_span, "cannot change the precedence relationship between existing groups '{s}' and '{s}'", .{ left.name, right.name });
        }
    }
}
