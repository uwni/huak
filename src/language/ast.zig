//! Syntax-only nodes. All slices and nodes belong to the parser arena.
const std = @import("std");
const source = @import("source.zig");
const units = @import("drawing").units;
pub const Span = source.Span;

/// How deeply syntax may nest. Parsing, the regrouping of operators and
/// compiling recurse along the tree, and refuse a deeper one rather than run
/// out of stack.
pub const max_depth = 256;

pub const Unary = enum { negate, positive, logical_not };
pub const Binary = enum { add, subtract, multiply, divide, remainder, power, equal, not_equal, less, less_equal, greater, greater_equal, logical_and, logical_or, coalesce };
pub const PathJoin = enum { straight, smooth };
pub const PathJoinExpr = struct { left: *Expr, right: *Expr, kind: PathJoin };
pub const OperatorName = struct { namespace: ?[]const u8 = null, name: []const u8, span: Span, module: ?u32 = null };
pub const MixfixBinding = struct { target: OperatorName, form: MixfixForm };
/// The head is the first literal in the template. Null parts are argument slots.
pub const MixfixForm = struct {
    /// The most parts a template may have.
    pub const max_parts = 256;

    head: []const u8,
    parts: []const ?[]const u8,
    group: OperatorName,
    /// One argument precedes the function word; parts follow that word.
    leading: bool = false,

    pub fn arity(self: MixfixForm) usize {
        var count: usize = @intFromBool(self.leading);
        for (self.parts) |part| if (part == null) {
            count += 1;
        };
        return count;
    }

    pub fn overlap(self: MixfixForm, other: MixfixForm) Overlap {
        return overlapParts(self.parts, other.parts);
    }

    /// The same written template, whatever its group.
    pub fn eql(self: MixfixForm, other: MixfixForm) bool {
        return self.leading == other.leading and std.mem.eql(u8, self.head, other.head) and self.overlap(other) == .same;
    }
};

/// How two templates of one role and head share it. A call is read without
/// backtracking only when the templates part at a word: an argument where
/// the other has a word, or a template ending where the other goes on, would
/// leave the reading to the argument's contents.
pub const Overlap = enum { same, apart, ambiguous };

/// Compares the parts after a shared head; null parts are argument slots.
pub fn overlapParts(left: []const ?[]const u8, right: []const ?[]const u8) Overlap {
    const shared = @min(left.len, right.len);
    for (left[0..shared], right[0..shared]) |mine, theirs| {
        if (mine == null and theirs == null) continue;
        if (mine == null or theirs == null) return .ambiguous;
        if (!std.mem.eql(u8, mine.?, theirs.?)) return .apart;
    }
    return if (left.len == right.len) .same else .ambiguous;
}
pub const Associativity = enum { left, right, none };
pub const Relation = struct {
    direction: enum { above, below },
    target: OperatorName,
    span: Span,
};
/// The same start[:step]:stop syntax serves loops and list slices. Only a
/// slice may omit stop, in which case its list supplies the final index.
pub const Range = struct { start: *Expr, step: ?*Expr = null, stop: ?*Expr };
pub const Expr = struct {
    span: Span,
    value: union(enum) {
        // Keep the magnitude until semantic analysis so the minimum signed
        // integer can be represented by unary '-' without overflowing first.
        integer: u64,
        float: f64,
        quantity: struct { operand: *Expr, unit: units.Unit },
        boolean: bool,
        none: void,
        string: []const u8,
        name: []const u8,
        list: []const *Expr,
        comprehension: struct { element: *Expr, clauses: []const ComprehensionClause },
        dict: []const DictEntry,
        vector: struct { x: *Expr, y: *Expr, z: ?*Expr = null },
        unary: struct { op: Unary, operand: *Expr },
        binary: struct { op: Binary, left: *Expr, right: *Expr },
        // Raw joins participate in precedence binding. Bound literals are
        // barriers on later compiler visits, just like lowered word calls.
        path_join: PathJoinExpr,
        path_literal: PathJoinExpr,
        cycle: void,
        // Word operators are deliberately unresolved until every module's
        // declarations are available. Parentheses remain a binding barrier.
        // The call keeps the template it was read with: a function can have
        // several, each in its own precedence group.
        mixfix_call: struct { operator: OperatorName, args: []const *Expr, form: *const MixfixForm, leading: bool = false, qualified: ?*const MixfixBinding = null },
        grouped: *Expr,
        // Dot calls use the same node: receiver.f(args) becomes f(receiver, args).
        // Names are empty for entirely positional calls, otherwise aligned with
        // args; positional arguments and the receiver have a null name.
        call: struct { name: []const u8, args: []const *Expr, argument_names: []const ?[]const u8 = &.{}, dot: bool = false, mixed: bool = false, qualified: ?*const OperatorName = null },
        index: struct { object: *Expr, index: *Expr },
        slice: struct { object: *Expr, range: Range },
        member: struct { object: *Expr, name: []const u8 },
        /// Original content block, including its brackets, borrowed from module source.
        typst: Typst,
        /// `typ.module[…]`: the content of a Typst file, including the brackets.
        typst_module: Typst,
        /// `typ.metrics`: the metrics of the font that `typ` content here
        /// starts in, under the `typ.show` rules in scope.
        typst_metrics,
        block: []const *Stmt,
        conditional: Conditional,
        expansion: struct { name: OperatorName, definition: *Stmt, module: u32, args: []const *Expr, argument_names: []const ?[]const u8, args_span: ?Span = null, body: []const *Stmt, scope: u32 },
    },
};
/// The expression inside any parentheses around `expression`, a `*Expr` or
/// `*const Expr`; the result keeps its constness.
pub fn ungroup(expression: anytype) @TypeOf(expression) {
    var current = expression;
    while (current.value == .grouped) current = current.value.grouped;
    return current;
}
/// Typst code borrowed from module source, with the places where it reads
/// Huak values as `huak.name` or `import huak: name`, in source order.
pub const Typst = struct {
    code: []const u8,
    uses: []const TypstUse = &.{},
    /// The code binds `huak` itself, so a use may not name a Huak value.
    rebound: bool = false,
    /// The code also uses `huak` as a whole value, as in `dictionary(huak)`.
    whole: bool = false,
};
/// `name` is the member identifier in the code, borrowed from module source.
pub const TypstUse = struct {
    name: []const u8,
    span: Span,
};
pub const DictEntry = struct {
    key: []const u8,
    value: *Expr,
    span: Span,
};
pub const FunctionTypeParam = struct {
    name: ?[]const u8 = null,
    annotation: *const Annotation,
    span: Span,
    named: bool = false,
    optional: bool = false,
    variadic: bool = false,
};

pub const FunctionTypeAnnotation = struct {
    params: []const FunctionTypeParam,
    result: ?*const Annotation = null,
};

pub const Annotation = struct {
    span: Span,
    optional: bool = false,
    value: union(enum) {
        named: []const u8,
        function: FunctionTypeAnnotation,
        inferred,
        type_of: *Expr,
    },

    pub fn namedType(self: Annotation) ?[]const u8 {
        return switch (self.value) {
            .named => |n| n,
            else => null,
        };
    }

    pub fn format(self: Annotation, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.value) {
            .named => |n| {
                try out.writeAll(n);
                if (self.optional) try out.writeByte('?');
            },
            .inferred => try out.writeByte('_'),
            .type_of => {
                try out.writeAll("type(…)");
                if (self.optional) try out.writeByte('?');
            },
            .function => |sig| {
                if (self.optional) try out.writeByte('(');
                try out.writeAll("fn(");
                var in_named = false;
                for (sig.params, 0..) |param, index| {
                    if (param.named and !in_named) {
                        in_named = true;
                        try out.writeAll("; ");
                    } else if (index != 0) {
                        try out.writeAll(", ");
                    }
                    if (param.name) |n| try out.print("{s}: ", .{n});
                    try out.print("{f}", .{param.annotation.*});
                    if (param.variadic) try out.writeAll("...");
                    if (param.optional) try out.writeAll(" = _");
                }
                try out.writeByte(')');
                if (sig.result) |res| try out.print(" -> {f}", .{res.*});
                if (self.optional) try out.writeAll(")?");
            },
        }
    }
};
pub const Parameter = struct {
    name: []const u8,
    annotation: ?Annotation,
    span: Span,
    variadic: bool = false,
    named: bool = false,
    default: ?*Expr = null,
};

/// Whether a function declaration omits at least one fixed parameter type
/// annotation and is therefore a call-site monomorphized template.
pub fn isPolymorphic(params: []const Parameter) bool {
    for (params) |parameter| if (parameter.annotation == null) return true;
    return false;
}

/// Index of the variadic parameter in `params`, if any.
pub fn variadicIndex(params: []const Parameter) ?usize {
    for (params, 0..) |parameter, index| if (parameter.variadic) return index;
    return null;
}

/// Number of fixed positional parameters (before ';' and excluding any '...').
pub fn positionalCount(params: []const Parameter) usize {
    var count: usize = 0;
    for (params) |parameter| if (!parameter.named and !parameter.variadic) {
        count += 1;
    };
    return count;
}

/// Slot index of an AST parameter: positional [0..P), named [P..P+K), variadic last.
pub fn parameterSlot(params: []const Parameter, ast_index: usize) usize {
    if (params[ast_index].variadic) return params.len - 1;
    var slot: usize = 0;
    for (params[0..ast_index]) |parameter| if (!parameter.variadic) {
        slot += 1;
    };
    return slot;
}

/// Inverse of `parameterSlot`: returns the AST parameter occupying `slot`.
pub fn parameterAtSlot(params: []const Parameter, slot: usize) Parameter {
    const rest = variadicIndex(params) orelse return params[slot];
    if (slot == params.len - 1) return params[rest];
    return params[if (slot < rest) slot else slot + 1];
}
pub const RecordField = struct { name: []const u8, annotation: Annotation, default: ?*Expr = null, span: Span };
pub const Branch = struct { condition: *Expr, body: []const *Stmt };
pub const Conditional = struct { branches: []const Branch, otherwise: ?[]const *Stmt };
pub const ExportName = struct { name: []const u8, span: Span };
pub const ImportBinding = struct { name: []const u8, alias: []const u8, span: Span };
pub const ImportForm = union(enum) {
    namespace: []const u8,
    all,
    selected: []const ImportBinding,
};
pub const Iterable = union(enum) { range: Range, collection: *Expr };
pub const ComprehensionClause = union(enum) {
    for_clause: struct { name: []const u8, name_span: Span, iterable: Iterable },
    if_clause: *Expr,
};
pub const Stmt = struct {
    span: Span,
    value: union(enum) {
        expression: *Expr,
        assignment: struct { name: []const u8, annotation: ?Annotation, value: *Expr, declaration: bool },
        set: struct { target: *Expr, value: *Expr },
        list_append: struct { name: []const u8, value: *Expr },
        append_to: struct { target: *Expr, value: *Expr },
        parameter: struct { name: []const u8, annotation: ?Annotation, default: ?*Expr },
        function: struct { name: []const u8, params: []const Parameter, result: ?Annotation, body: []const *Stmt, exported: bool = false },
        expand_block: struct { name: []const u8, params: []const Parameter, result: ?Annotation, body: []const *Stmt, exported: bool = false },
        insertion,
        structure: struct { name: []const u8, fields: []const RecordField, positional_count: usize = 0, exported: bool = false },
        while_loop: struct { condition: *Expr, body: []const *Stmt },
        for_loop: struct { name: []const u8, name_span: Span, iterable: Iterable, body: []const *Stmt },
        break_loop,
        continue_loop,
        return_value: ?*Expr,
        exported: struct { names: []const ExportName, value: ?*Expr },
        default_output: *Expr,
        /// `typ.show value.member…`: a member of a typ.module value applied as
        /// a show rule around every `typ` in this lexical scope. The path
        /// starts with Huak names and ends with Typst members.
        typst_show: []const ExportName,
        imported: struct { path: []const u8, bare: bool = false, namespace_path: []const []const u8 = &.{}, form: ImportForm },
        precedence_group: struct { name: []const u8, relations: []const Relation, associativity: Associativity = .none },
        mixfix_binding: MixfixBinding,
    },
};

pub const Script = struct { statements: []const *Stmt };

/// Source-order traversal shared by binding collection and editor tools.
/// Returning false from enter skips a subtree (for example a function scope).
pub const Node = union(enum) { statement: *Stmt, expression: *Expr };

pub fn walkStatements(visitor: anytype, statements: []const *Stmt) anyerror!void {
    for (statements) |statement| try walk(visitor, .{ .statement = statement });
}

pub fn walkIterable(visitor: anytype, iterable: Iterable) anyerror!void {
    switch (iterable) {
        .range => |range| {
            try walk(visitor, .{ .expression = range.start });
            if (range.step) |expr| try walk(visitor, .{ .expression = expr });
            try walk(visitor, .{ .expression = range.stop.? });
        },
        .collection => |expr| try walk(visitor, .{ .expression = expr }),
    }
}

pub fn walkComprehensionClauses(visitor: anytype, clauses: []const ComprehensionClause) anyerror!void {
    for (clauses) |clause| switch (clause) {
        .for_clause => |item| try walkIterable(visitor, item.iterable),
        .if_clause => |condition| try walk(visitor, .{ .expression = condition }),
    };
}

pub fn walk(visitor: anytype, node: Node) anyerror!void {
    if (!try visitor.enter(node)) return;
    try walkChildren(visitor, node);
}

pub fn walkChildren(visitor: anytype, node: Node) anyerror!void {
    switch (node) {
        .statement => |statement| switch (statement.value) {
            .expression, .default_output => |value| try walk(visitor, .{ .expression = value }),
            inline .assignment, .list_append => |value| try walk(visitor, .{ .expression = value.value }),
            inline .set, .append_to => |value| {
                try walk(visitor, .{ .expression = value.target });
                try walk(visitor, .{ .expression = value.value });
            },
            .parameter => |value| if (value.default) |expr| {
                try walk(visitor, .{ .expression = expr });
            },
            inline .function, .expand_block => |value| {
                for (value.params) |param| if (param.default) |expr| {
                    try walk(visitor, .{ .expression = expr });
                };
                try walkStatements(visitor, value.body);
            },
            .structure => |value| for (value.fields) |field| {
                if (field.default) |expr| try walk(visitor, .{ .expression = expr });
            },
            .while_loop => |value| {
                try walk(visitor, .{ .expression = value.condition });
                try walkStatements(visitor, value.body);
            },
            .for_loop => |value| {
                try walkIterable(visitor, value.iterable);
                try walkStatements(visitor, value.body);
            },
            .return_value => |value| if (value) |expr| {
                try walk(visitor, .{ .expression = expr });
            },
            .exported => |value| if (value.value) |expr| {
                try walk(visitor, .{ .expression = expr });
            },
            else => {},
        },
        .expression => |expression| switch (expression.value) {
            inline .quantity, .unary => |value| try walk(visitor, .{ .expression = value.operand }),
            .grouped => |value| try walk(visitor, .{ .expression = value }),
            .list => |values| for (values) |value| {
                try walk(visitor, .{ .expression = value });
            },
            .comprehension => |comp| {
                try walk(visitor, .{ .expression = comp.element });
                try walkComprehensionClauses(visitor, comp.clauses);
            },
            .dict => |values| for (values) |value| {
                try walk(visitor, .{ .expression = value.value });
            },
            .vector => |value| {
                try walk(visitor, .{ .expression = value.x });
                try walk(visitor, .{ .expression = value.y });
                if (value.z) |z| try walk(visitor, .{ .expression = z });
            },
            inline .binary, .path_join, .path_literal => |value| {
                try walk(visitor, .{ .expression = value.left });
                try walk(visitor, .{ .expression = value.right });
            },
            inline .call, .mixfix_call => |value| for (value.args) |argument| {
                try walk(visitor, .{ .expression = argument });
            },
            .index => |value| {
                try walk(visitor, .{ .expression = value.object });
                try walk(visitor, .{ .expression = value.index });
            },
            .slice => |value| {
                try walk(visitor, .{ .expression = value.object });
                try walk(visitor, .{ .expression = value.range.start });
                if (value.range.step) |expr| try walk(visitor, .{ .expression = expr });
                if (value.range.stop) |expr| try walk(visitor, .{ .expression = expr });
            },
            .member => |value| try walk(visitor, .{ .expression = value.object }),
            .block => |body| try walkStatements(visitor, body),
            .conditional => |value| {
                for (value.branches) |branch| {
                    try walk(visitor, .{ .expression = branch.condition });
                    try walkStatements(visitor, branch.body);
                }
                if (value.otherwise) |otherwise| try walkStatements(visitor, otherwise);
            },
            .expansion => |value| {
                for (value.args) |arg| try walk(visitor, .{ .expression = arg });
                try walkStatements(visitor, value.body);
            },

            else => {},
        },
    }
}
