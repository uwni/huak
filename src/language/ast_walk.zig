//! Generic source-order AST traversal shared by compiler analyses and editor tools.
//! Visitors implement `enter(*Visitor, Node) !bool`; returning `false` skips a subtree.
//! Declare `pub const walk_annotations = true;` on a visitor to also descend into
//! expressions inside `type(...)` annotations.
const ast = @import("ast.zig");

pub const Node = union(enum) { statement: *ast.Stmt, expression: *ast.Expr };

pub fn walkStatements(visitor: anytype, statements: []const *ast.Stmt) anyerror!void {
    for (statements) |statement| try walk(visitor, .{ .statement = statement });
}

pub fn walkIterable(visitor: anytype, iterable: ast.Iterable) anyerror!void {
    switch (iterable) {
        .range => |range| {
            try walk(visitor, .{ .expression = range.start });
            if (range.step) |expr| try walk(visitor, .{ .expression = expr });
            try walk(visitor, .{ .expression = range.stop.? });
        },
        .collection => |expr| try walk(visitor, .{ .expression = expr }),
    }
}

pub fn walkComprehensionClauses(visitor: anytype, clauses: []const ast.ComprehensionClause) anyerror!void {
    for (clauses) |clause| switch (clause) {
        .for_clause => |item| try walkIterable(visitor, item.iterable),
        .if_clause => |condition| try walk(visitor, .{ .expression = condition }),
    };
}

pub fn walkAnnotation(visitor: anytype, annotation: ast.Annotation) anyerror!void {
    switch (annotation.value) {
        .type_of => |expr| try walk(visitor, .{ .expression = expr }),
        .function => |sig| {
            for (sig.params) |param| try walkAnnotation(visitor, param.annotation.*);
            if (sig.result) |res| try walkAnnotation(visitor, res.*);
        },
        .named, .inferred => {},
    }
}

pub fn walk(visitor: anytype, node: Node) anyerror!void {
    if (!try visitor.enter(node)) return;
    try walkChildren(visitor, node);
}

pub fn walkChildren(visitor: anytype, node: Node) anyerror!void {
    const visit_annotations = comptime @hasDecl(@TypeOf(visitor.*), "walk_annotations") and @TypeOf(visitor.*).walk_annotations;
    switch (node) {
        .statement => |statement| switch (statement.value) {
            .expression, .default_output => |value| try walk(visitor, .{ .expression = value }),
            .assignment => |value| {
                if (visit_annotations) if (value.annotation) |ann| try walkAnnotation(visitor, ann);
                try walk(visitor, .{ .expression = value.value });
            },
            .list_append => |value| try walk(visitor, .{ .expression = value.value }),
            inline .set, .append_to => |value| {
                try walk(visitor, .{ .expression = value.target });
                try walk(visitor, .{ .expression = value.value });
            },
            .parameter => |value| {
                if (visit_annotations) if (value.annotation) |ann| try walkAnnotation(visitor, ann);
                if (value.default) |expr| try walk(visitor, .{ .expression = expr });
            },
            inline .function, .expand_block => |value| {
                for (value.params) |param| {
                    if (visit_annotations) if (param.annotation) |ann| try walkAnnotation(visitor, ann);
                    if (param.default) |expr| try walk(visitor, .{ .expression = expr });
                }
                if (visit_annotations) if (value.result) |ann| try walkAnnotation(visitor, ann);
                try walkStatements(visitor, value.body);
            },
            .structure => |value| for (value.fields) |field| {
                if (visit_annotations) try walkAnnotation(visitor, field.annotation);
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
            .exported => |value| {
                if (visit_annotations) if (value.annotation) |ann| try walkAnnotation(visitor, ann);
                if (value.value) |expr| try walk(visitor, .{ .expression = expr });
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
