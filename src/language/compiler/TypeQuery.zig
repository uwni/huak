//! Declaration worklist. A missing type suspends the requesting query;
//! independent declarations finish before their caller uses the answer.
const std = @import("std");
const symbols = @import("symbols.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Forward = @import("Forward.zig");
const Type = @import("../bytecode.zig").Type;
const ValueUses = @import("ValueUses.zig");
const declarations = @import("declarations.zig");
const Span = @import("../source.zig").Span;
const TypeQuery = @This();

/// Nested type expressions and inferred bodies can see completed stores
/// in the caller. An unexamined initializer is evaluated only if read.
pub const Projection = struct {
    statement: *Forward.Statement,
    definitions: std.AutoHashMapUnmanaged(u32, ?Type) = .{},
    origins: ValueUses.Origins = .{},
    next_write: u32 = 0,
    requested_write: u32,
    write_type: ?Type = null,
    /// A detached initializer resumes at the original first-store order.
    before: ?u32 = null,

    const Demand = ValueUses.Demand;

    pub fn demand(self: *Projection) Demand {
        defer self.next_write += 1;
        return .{ .write = self.next_write };
    }

    pub fn discarded(self: *const Projection, write: Demand) bool {
        return write == .effects or (write == .write and self.requested_write != write.write);
    }

    pub fn local(self: *const Projection, context: *Context, binding: symbols.Binding) anyerror!symbols.Binding {
        if (context.effectsOnly()) return binding;
        const source = ValueUses.origin(context, binding) orelse return binding;
        var result = binding;
        result.symbol.kind = try self.statement.resolve(context.compiler, source);
        return result;
    }

    // Replaying a statement revisits the original writes. A conditional
    // proof can be demanded later at a read, independently of its siblings.
    pub fn proof(self: *const Projection, ordinal: u32) ?*Forward.Proof {
        const uses = self.statement.uses orelse return null;
        return uses.inputs[ordinal].source.assignment.proof;
    }

    pub fn seen(self: *const Projection, flow: *const Forward, index: u32) ??Type {
        if (self.before) |position| if (flow.inferred.get(index).?.position < position)
            return @as(?Type, null);
        return self.definitions.get(index);
    }
};

pub const Cycle = struct {
    span: Span,
    kind: enum { assignment, declaration, signature, fields, defaults, inferred },
    name: []const u8 = "",

    pub fn raise(self: Cycle, owner: *Compiler) error{ LanguageError, TypeCycle } {
        if (owner.query) |frame| {
            frame.cycle = self;
            return error.TypeCycle;
        }
        return switch (self.kind) {
            .defaults => owner.fail(self.span, "cyclic type dependency in defaults of '{s}'", .{self.name}),
            .inferred => owner.fail(self.span, "recursive function '{s}' with inferred return type '_' requires an explicit return type", .{self.name}),
            .assignment => owner.fail(self.span, "cyclic type dependency in assignment", .{}),
            .declaration => owner.fail(self.span, "cyclic type dependency in declaration of '{s}'", .{self.name}),
            .signature => owner.fail(self.span, "cyclic type dependency in signature of '{s}'", .{self.name}),
            .fields => owner.fail(self.span, "cyclic type dependency in fields of '{s}'", .{self.name}),
        };
    }
};

pub const Condition = struct { statement: ?*Forward.Statement, ordinal: u32 };

// A refused edge belongs only to the requesting job. It can become
// resolvable as soon as that job finishes; never memoize it globally.
const Blocked = struct {
    choice: Condition,
    cycle: Cycle,
    next: ?*Blocked,
};

/// Only completed subqueries give a caller credit to retain a native
/// frame. Linear chains stay on the worklist. Doubling the required
/// work at each retained level bounds nesting by log2(completed jobs)
/// while keeping a wide expression from replaying each operand prefix.
pub const Frame = struct {
    cycle: ?Cycle = null,
    choice: ?Condition = null,
    blocked: ?*Blocked = null,

    arena: std.heap.ArenaAllocator,
    next: ?*Frame = null,
    pending: ?TypeQuery = null,
    active: std.ArrayList(Declaration) = .empty,
    threshold: usize = 0,
    template_depth: usize = 0,

    pub fn waiting(self: *Frame, condition: Condition) bool {
        var it = self.blocked;
        while (it) |b| : (it = b.next) if (std.meta.eql(b.choice, condition)) {
            self.cycle = b.cycle;
            return true;
        };
        return false;
    }

    fn reopen(self: *Frame, start: usize) void {
        while (self.active.items.len > start) switch (self.active.pop().?) {
            .function => |decl| switch (decl.state) {
                .inferring => decl.state = .declared,
                .resolving => decl.state = .pending,
                else => {},
            },
            .record => |decl| if (decl.state == .resolving) {
                decl.state = .pending;
            },
            .parameters => |template| template.resolving_parameters = false,
            .defaults => |template| if (template.defaults == .resolving) {
                template.defaults = .pending;
            },
        };
    }
};

/// Keep declarations under resolution while a dependency runs. A
/// back-edge must report the original cycle and its original source.
/// Reopen only the unfinished declarations of a resuming query.
const Declaration = union(enum) {
    function: *declarations.Function,
    record: *declarations.Record,
    parameters: *@import("specialize.zig").Template,
    defaults: *@import("specialize.zig").Template,
};

pub fn enter(owner: *Compiler, declaration: Declaration) !void {
    if (owner.query) |q| try q.active.append(owner.build.syntax_allocator, declaration);
}

pub fn leave(owner: *Compiler) bool {
    const q = owner.query orelse return true;
    // A job suspended on a dependency keeps its active declarations.
    // Otherwise release unfinished markers even on a recoverable error.
    if (q.pending == null and q.cycle == null) q.reopen(q.active.items.len - 1);
    return false;
}

// A suspended body inherits the lexical position of its call. Only
// the number of completed first stores survives a scratch arena reset.
const Site = struct {
    point: ?usize,
    statement: ?*Forward.Statement = null,
    before: u32 = 0,
    candidate: bool = false,
    header: bool = false,
};

const TemplateUse = struct { template: *@import("specialize.zig").Template, span: Span };

blocked: ?*Blocked = null,
scope: ?Site = null,
completed: usize = 0,
job: Job,

const Job = union(enum) {
    annotation: u32,
    function: struct { index: u32, span: Span },
    fields: struct { index: u32, span: Span },
    parameters: TemplateUse,
    defaults: TemplateUse,
    output: struct { statement: *Forward.Statement, ordinal: u32 },
};

fn evaluate(self: TypeQuery, owner: *Compiler, site: ?*Context) anyerror!void {
    // Every job publishes into its own declaration. A caller that had
    // to suspend consumes that same entry on resumption.
    const saved = owner.save();
    owner.expression_depth = 0;
    defer saved.restore(owner);
    var projection: Projection = undefined;
    var inference: symbols.Inference = .{};
    if (self.scope) |scope| {
        owner.declaration_point = scope.point;
        owner.projection = null;
        if (scope.statement) |stmt| {
            projection = .{ .statement = stmt, .before = scope.before, .requested_write = 0 };
            owner.projection = &projection;
        }
        inference.candidate = scope.candidate;
        owner.dependency = &inference;
        owner.visibility = if (scope.header) .header else .script;
    }
    switch (self.job) {
        .function => |f| try declarations.resolveFunction(owner, f.index, f.span),
        .fields => |r| _ = try declarations.record(owner, r.index, r.span, false),
        .parameters => |t| _ = try @import("template_calls.zig").prepareTemplateParams(owner, t.template, t.span),
        .defaults => |t| _ = try @import("template_defaults.zig").resolve(owner, t.template, t.span),
        .annotation => |index| try symbols.annotationType(owner, site, index),
        .output => |item| try item.statement.evaluate(owner, item.ordinal),
    }
}

/// The caller has marked this key in progress. Only a *new* query
/// suspends its parent. A second read sees a cached answer or a real
/// back-edge. A nested job owns no pointers into the suspended scratch.
pub fn run(owner: *Compiler, site: ?*Context, job: Job) anyerror!void {
    const self: TypeQuery = .{ .job = job };
    const parent = owner.query;
    if (parent) |frame| {
        // A specialization owns its explicit instantiation limit and
        // generated bodies. Never unwind it to retry an outer query.
        if (frame.template_depth == owner.instantiation_depth and frame.threshold == 0) {
            frame.pending = self;
            if (self.job != .annotation and self.job != .output) {
                var scope: Site = .{ .point = owner.declaration_point, .header = owner.visibility == .header };
                if (owner.projection) |p| {
                    scope.statement = p.statement;
                    scope.before = (p.before orelse p.statement.first_position) + p.definitions.count();
                }
                if (owner.dependency) |d| scope.candidate = d.candidate;
                frame.pending.?.scope = scope;
            }
            return error.TypeDependency;
        }
    }
    const required = if (parent) |p| @max(p.threshold, 1) else 1;
    const allocator = owner.build.syntax_allocator;
    const frame = if (owner.free_queries) |reuse| blk: {
        owner.free_queries = reuse.next;
        break :blk reuse;
    } else blk: {
        const fresh = try allocator.create(Frame);
        fresh.* = .{ .arena = .init(allocator) };
        break :blk fresh;
    };
    frame.template_depth = owner.instantiation_depth;
    owner.query = frame;
    defer {
        frame.reopen(0);
        owner.query = parent;
        frame.next = owner.free_queries;
        owner.free_queries = frame;
    }
    var stack: std.ArrayList(struct { task: TypeQuery, start: usize, choice: ?Condition }) = .empty;
    defer stack.deinit(allocator);
    var current = self;
    while (true) {
        defer _ = frame.arena.reset(.retain_capacity);
        const start = frame.active.items.len;
        frame.threshold = if (current.completed >= required) required *| 2 else 0;
        frame.choice = null;
        frame.blocked = current.blocked;
        current.evaluate(owner, if (stack.items.len == 0) site else null) catch |err| {
            if (frame.cycle != null or err == error.LanguageError or err == error.BlockedOutput) {
                const cycle = frame.cycle;
                var failure = err;
                frame.cycle = null;
                while (true) {
                    // Only completed jobs may be reused. A failed output
                    // blocks its caller without publishing a dynamic type.
                    switch (current.job) {
                        .annotation => |index| owner.global_annotations.getPtr(index).?.resolving = false,
                        .output => |item| {
                            _ = item.statement.answers.remove(item.ordinal);
                            if (failure == error.LanguageError and !owner.globals_ready) {
                                try owner.deferOutput(item.statement.source.span);
                                failure = error.BlockedOutput;
                            }
                        },
                        .function, .fields, .parameters, .defaults => {},
                    }
                    const prior = stack.pop() orelse {
                        owner.query = parent;
                        if (cycle) |reason| return reason.raise(owner);
                        return failure;
                    };
                    frame.reopen(prior.start);
                    current = prior.task;
                    if (cycle != null) if (prior.choice) |condition| {
                        const item = try allocator.create(Blocked);
                        item.* = .{ .choice = condition, .cycle = cycle.?, .next = current.blocked };
                        current.blocked = item;
                        current.completed += 1;
                        break;
                    };
                }
                continue;
            }
            if (err != error.TypeDependency) return err;
            try stack.append(allocator, .{ .task = current, .start = start, .choice = frame.choice });
            current = frame.pending.?;
            frame.pending = null;
            continue;
        };
        const completed = current.completed + 1;
        const prior = stack.pop() orelse return;
        frame.reopen(prior.start);
        current = prior.task;
        current.completed += completed;
    }
}
