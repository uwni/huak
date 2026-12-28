//! Declaration worklist. A missing type suspends the requesting query;
//! independent declarations finish before their caller uses the answer.
const std = @import("std");
const symbols = @import("symbols.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Forward = @import("Forward.zig");
const Type = @import("../bytecode.zig").Type;
const TypeQuery = @This();

/// Nested type expressions and inferred bodies can see completed stores
/// in the caller. An unexamined initializer is evaluated only if read.
pub const Projection = struct {
    statement: *Forward.Statement,
    definitions: std.AutoHashMapUnmanaged(u32, ?Type) = .{},
    needed: ?[]const bool,
    next_write: u32 = 0,
    requested_write: u32,
    write_type: ?Type = null,
    /// A detached initializer resumes at the original first-store order.
    before: ?u32 = null,

    pub fn seen(self: *const Projection, flow: *const Forward, index: u32) ??Type {
        if (self.before) |position| if (flow.inferred.get(index).?.position < position)
            return @as(?Type, null);
        return self.definitions.get(index);
    }
};

pub const Result = struct {
    kind: Type,
    availability: symbols.Availability = .{},
};

/// Only completed subqueries give a caller credit to retain a native
/// frame. Linear chains stay on the worklist. Doubling the required
/// work at each retained level bounds nesting by log2(completed jobs)
/// while keeping a wide expression from replaying each operand prefix.
pub const Frame = struct {
    arena: std.heap.ArenaAllocator,
    next: ?*Frame = null,
    pending: ?TypeQuery = null,
    active: std.ArrayList(Declaration) = .empty,
    threshold: usize = 0,
    template_depth: usize = 0,

    fn reopen(self: *Frame, start: usize) void {
        while (self.active.items.len > start) switch (self.active.pop().?) {
            .function => |decl| decl.state = if (decl.state == .inferring) .declared else .pending,
            .record => |decl| decl.state = .pending,
            .parameters => |template| template.resolving_parameters = false,
            .defaults => |template| template.defaults = .pending,
        };
    }
};

/// Keep declarations under resolution while a dependency runs. A
/// back-edge must report the original cycle and its original source.
/// Reopen only the unfinished declarations of a resuming query.
const Declaration = union(enum) {
    function: *@import("declarations.zig").Function,
    record: *@import("declarations.zig").Record,
    parameters: *@import("specialize.zig").Template,
    defaults: *@import("specialize.zig").Template,
};

pub fn enter(owner: *Compiler, declaration: Declaration) !void {
    if (owner.query) |q| try q.active.append(owner.build.syntax_allocator, declaration);
}

pub fn leave(owner: *Compiler) bool {
    const q = owner.query orelse return true;
    if (q.pending != null) return false;
    _ = q.active.pop();
    return true;
}

completed: usize = 0,
job: union(enum) {
    annotation: u32,
    output: struct { statement: *Forward.Statement, ordinal: u32 },
},

fn evaluate(self: TypeQuery, owner: *Compiler, site: ?*Context) anyerror!Result {
    return switch (self.job) {
        .annotation => |index| .{ .kind = try symbols.annotationType(owner, site, index) },
        .output => |item| item.statement.evaluate(owner, item.ordinal),
    };
}

/// The caller has marked this key in progress. Only a *new* query
/// suspends its parent. A second read sees a cached answer or a real
/// back-edge. A nested job owns no pointers into the suspended scratch.
pub fn run(self: TypeQuery, owner: *Compiler, site: ?*Context) anyerror!Result {
    const parent = owner.query;
    if (parent) |frame| {
        // A specialization owns its explicit instantiation limit and
        // generated bodies. Never unwind it to retry an outer query.
        if (frame.template_depth == owner.instantiation_depth and frame.threshold == 0) {
            frame.pending = self;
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
    var stack: std.ArrayList(struct { task: TypeQuery, start: usize }) = .empty;
    defer stack.deinit(allocator);
    var current = self;
    while (true) {
        defer _ = frame.arena.reset(.retain_capacity);
        const start = frame.active.items.len;
        frame.threshold = if (current.completed >= required) required *| 2 else 0;
        const value = current.evaluate(owner, if (stack.items.len == 0) site else null) catch |err| {
            if (err != error.TypeDependency) return err;
            try stack.append(allocator, .{ .task = current, .start = start });
            current = frame.pending.?;
            frame.pending = null;
            continue;
        };
        const completed = current.completed + 1;
        const prior = stack.pop() orelse return value;
        frame.reopen(prior.start);
        current = prior.task;
        current.completed += completed;
    }
}
