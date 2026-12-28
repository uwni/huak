//! A declaration can depend on the script state before a later statement.
//! Index writes by their owning script statement. Type that statement in
//! the real compiler, so bindings, expansions, loops and signatures use the
//! same lexical and type identities as ordinary lowering.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const Type = @import("../bytecode.zig").Type;
const TypeEnv = @import("TypeEnv.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const symbols = @import("symbols.zig");
const statements = @import("statements.zig");
const ValueUses = @import("ValueUses.zig");
const Forward = @This();
const TypeQuery = @import("TypeQuery.zig");

pub const State = union(enum) { idle, scanning: *Forward, active: *Forward };

owner: *Compiler,
entry: Context,
next: usize = 0,
inferred: std.AutoHashMapUnmanaged(u32, Definition) = .{},
global_limits: symbols.TypeLimits = .{},
current: ?*Statement = null,
source: *ast.Stmt = undefined,
history: std.AutoHashMapUnmanaged(TypeEnv.Key, std.ArrayList(Change)) = .{},
reads: TypeEnv.Map = .{},
updates: std.AutoHashMapUnmanaged(TypeEnv.Key, void) = .{},
uses: ValueUses,

// A declaration carries only its position. Store a new version when
// evidence changes, never a copy of the entire environment per annotation.
const Change = struct { after: usize, proof: ??*Proof };

pub fn lookup(self: *const Forward, key: TypeEnv.Key, point: usize) ??*Proof {
    const changes = (self.history.get(key) orelse return null).items;
    const end = std.sort.partitionPoint(Change, changes, point, visible);
    return if (end == 0) null else changes[end - 1].proof;
}

fn visible(point: usize, change: Change) bool {
    return change.after <= point;
}

fn update(self: *Forward, key: TypeEnv.Key) !void {
    const proof = self.entry.type_env.narrowed.get(key);
    const previous = self.history.getPtr(key);
    if (previous) |list| {
        if (list.getLast().proof == proof) return;
    } else if (proof == null) return;
    const memory = self.owner.build.syntax_allocator;
    const list = previous orelse (try self.history.getOrPutValue(memory, key, .empty)).value_ptr;
    try list.append(memory, .{ .after = self.source.span.end, .proof = proof });
}

const Definition = struct {
    statement: *Statement,
    position: u32,
    ordinal: u32,
    kind: ?Type,
};

const Result = TypeQuery.Result;

pub const Statement = struct {
    source: *ast.Stmt,
    incoming: TypeEnv.Map,
    answers: std.AutoHashMapUnmanaged(u32, ?Result) = .{},
    uses: ?*ValueUses = null,

    fn resolve(self: *Statement, owner: *Compiler, ordinal: u32) anyerror!Type {
        const entry = try self.answers.getOrPut(owner.build.syntax_allocator, ordinal);
        const result = if (entry.found_existing)
            entry.value_ptr.* orelse return owner.fail(self.source.span, "cyclic type dependency in assignment", .{})
        else blk: {
            entry.value_ptr.* = null;
            const query: TypeQuery = .{ .job = .{ .output = .{ .statement = self, .ordinal = ordinal } } };
            break :blk try query.run(owner, null);
        };
        try result.availability.reuse(owner);
        return result.kind;
    }

    pub fn evaluate(self: *Statement, owner: *Compiler, ordinal: u32) anyerror!Result {
        const memory = owner.query.?.arena.allocator();
        const caller = owner.enterDeclaration(self.source.span.start);
        defer caller.restore(owner);
        var inference: symbols.Inference = .{};
        inference.begin(owner);
        defer inference.end(owner, .independent);
        const slot = if (self.uses) |uses| uses.inputs.items[ordinal] else null;
        const detached = if (slot) |item| item.detached else null;
        var projection: TypeQuery.Projection = .{
            .before = if (detached != null) slot.?.position else null,
            .statement = self,
            .requested_write = ordinal,
            .next_write = if (detached != null) ordinal else 0,
            .needed = if (detached != null) null else if (self.uses) |uses| try uses.request(owner, ordinal, memory) else null,
        };
        owner.projection = &projection;
        var context = Context.init(owner, true, false, .unit);
        context.type_only = true;
        if (detached == null) context.type_env.narrowed = try self.incoming.clone(memory);
        const body = &[_]*ast.Stmt{detached orelse self.source};
        try symbols.collectLocals(owner, &context, body);
        try statements.compileStatements(owner, &context, body);
        const kind = projection.write_type orelse return owner.fail(self.source.span, "unresolved assignment", .{});
        const result: Result = .{ .kind = kind, .availability = inference.availability };
        // A nested request can have relocated the answer table.
        self.answers.getPtr(ordinal).?.* = result;
        return result;
    }

    fn definition(self: *Statement, owner: *Compiler, index: u32) anyerror!Type {
        const init = owner.forward.active.inferred.get(index).?;
        return init.kind orelse self.resolve(owner, init.ordinal);
    }
};

/// TypeEnv owns joins and kills. Preserve the provenance even after
/// resolution, since another output may depend on a subset of the writes.
pub const Proof = struct {
    const Write = struct {
        statement: *Statement,
        index: u32,
        ordinal: u32,
        source: union(enum) { optional, write: u32, global, dynamic },

        // The indexer can see a placeholder until the declaration is
        // resolved. A subsequent assignment only supplies evidence for
        // a binding whose actual type permits narrowing.
        pub fn canNarrow(self: Write, compiler: *Compiler) anyerror!bool {
            switch (self.source) {
                .optional => return true,
                .dynamic => return false,
                .write => |id| return (try self.statement.resolve(compiler, id)).isOptional(),
                .global => return (try globalType(compiler, .{ .index = self.index, .span = self.statement.source.span })).isOptional(),
            }
        }
    };

    /// A loop's back edge can depend on a declaration that has not been
    /// reached yet. Demand it only when a surviving fact is actually read.
    fn globalType(owner: *Compiler, use: symbols.Dependency) anyerror!Type {
        const symbol = owner.owner.globals.values()[use.index - owner.global_base];
        var context = Context.init(owner, true, false, .unit);
        const binding = try context.resolveBinding(.{ .symbol = symbol, .local = false }, use.span, .read);
        return binding.symbol.kind;
    }

    pub const Range = struct {
        head: ?*Proof,
        stop: ?*Proof = null,

        pub fn next(self: *Range) ?*Proof {
            if (self.head == self.stop) return null;
            const node = self.head.?.origin.effect;
            self.head = node.previous;
            return node.condition;
        }
    };

    origin: union(enum) {
        effect: struct { previous: ?*Proof, condition: *Proof, depth: usize },
        since: struct { start: *Proof, value: ?*Proof },
        range: Range,
        callback: struct { statement: *Statement, ordinal: u32 },
        callback_global: symbols.Dependency,
        established: symbols.Availability,
        write: Write,
        both: struct { left: *Proof, right: *Proof },
    },
    known: ?struct { present: bool, availability: symbols.Availability } = null,

    pub fn create(allocator: std.mem.Allocator, origin: @FieldType(Proof, "origin")) !*Proof {
        const proof = try allocator.create(Proof);
        proof.* = .{ .origin = origin };
        return proof;
    }

    pub fn range(self: *Proof) Range {
        return if (self.origin == .range) self.origin.range else .{ .head = self };
    }

    // Flat sequences of statements form joins of unbounded depth on
    // either side. Keep one continuation per unfinished conjunction.
    const Pending = struct {
        parent: *Proof,
        rest: union(enum) { right: ?*Proof, effects: Range },
        availability: symbols.Availability = .{},

        fn next(self: *Pending) ?*Proof {
            switch (self.rest) {
                .right => |right| {
                    self.rest.right = null;
                    return right;
                },
                .effects => |*guards| {
                    if (guards.stop == null) if (guards.head) |p| if (p.known != null) {
                        guards.head = null;
                        return p;
                    };
                    return guards.next();
                },
            }
        }
    };

    fn evaluate(self: *Proof, owner: *Compiler) anyerror!void {
        var inference: symbols.Inference = .{};
        inference.begin(owner);
        defer inference.end(owner, .independent);
        const memory = if (owner.query) |q| q.arena.allocator() else owner.build.syntax_allocator;
        var work: std.ArrayList(Pending) = .empty;
        defer work.deinit(memory);
        var node = self;
        while (true) {
            if (node.known == null) {
                inference.availability = .{};
                const present = switch (node.origin) {
                    .since => unreachable,
                    .both => |pair| {
                        try work.append(memory, .{ .parent = node, .rest = .{ .right = pair.right } });
                        node = pair.left;
                        continue;
                    },
                    .effect, .range => {
                        var guards = node.range();
                        const first = guards.next().?;
                        try work.append(memory, .{ .parent = node, .rest = .{ .effects = guards } });
                        node = first;
                        continue;
                    },
                    .callback => |arg| !@import("../builtin.zig").Callbacks.callable(try arg.statement.resolve(owner, arg.ordinal)),
                    .callback_global => |use| !@import("../builtin.zig").Callbacks.callable(try globalType(owner, use)),
                    .established => |deps| blk: {
                        inference.availability = deps;
                        break :blk true;
                    },
                    .write => |write| TypeEnv.present(try write.statement.resolve(owner, write.ordinal)),
                };
                node.known = .{ .present = present, .availability = inference.availability };
            }
            if (work.items.len == 0) return;
            const result = node.known.?;
            const step = &work.items[work.items.len - 1];
            inference.availability = step.availability;
            try result.availability.reuse(owner);
            if (result.present) if (step.next()) |child| {
                step.availability = inference.availability;
                node = child;
                continue;
            };
            node = work.pop().?.parent;
            node.known = .{ .present = result.present, .availability = inference.availability };
        }
    }

    pub fn resolve(self: *Proof, owner: *Compiler) anyerror!bool {
        if (self.known == null) try self.evaluate(owner);
        const result = self.known.?;
        try result.availability.reuse(owner);
        return result.present;
    }
};

/// During local collection, record the earliest point at which a script
/// could add a flow fact or infer a global. Plain chains of annotations
/// have no such point and use the ordinary declaration resolver directly.
pub fn observe(compiler: *Compiler, node: ast_walk.Node) void {
    const position = switch (node) {
        .statement => |stmt| switch (stmt.value) {
            .assignment => |a| if (!a.declaration or a.annotation == null) stmt.span.start else return,
            .exported => |e| if (e.value != null and e.annotation == null) stmt.span.start else return,
            .while_loop => stmt.span.start,
            else => return,
        },
        .expression => |expr| if (expr.value == .expansion) expr.span.start else return,
    };
    compiler.first_flow = @min(compiler.first_flow, position);
}

/// The indexer borrows the module's declarations. Its entry context has a
/// private flow environment and never publishes types, exports or code.
fn start(owner: *Compiler) !*Forward {
    const scratch = owner.build.syntax_allocator;
    const flow = try scratch.create(Forward);
    flow.* = .{ .owner = owner, .entry = undefined, .uses = .{ .allocator = scratch } };
    owner.forward = .{ .active = flow };
    return flow;
}

fn ensure(owner: *Compiler) !*Forward {
    return switch (owner.forward) {
        .idle => try start(owner),
        .active => |flow| flow,
        .scanning => unreachable,
    };
}

/// A statement needs only incoming facts for globals it actually uses.
/// Preserve the preceding state separately until all branches have joined.
pub fn track(self: *Forward, binding: symbols.Binding) !void {
    const key = TypeEnv.keyOf(binding);
    const scratch = self.owner.build.syntax_allocator;
    try self.updates.put(scratch, key, {});
    if (self.history.get(key)) |list| if (list.getLast().proof) |proof|
        try self.reads.put(scratch, key, proof);
}

fn advance(self: *Forward, point: usize) anyerror!void {
    const owner = self.owner;
    const script = owner.owner.unit.script.statements;
    const caller = owner.enterDeclaration(point);
    defer caller.restore(owner);
    owner.forward = .{ .scanning = self };
    defer owner.forward = .{ .active = self };
    if (self.next == 0) {
        self.entry = try symbols.entryContext(owner);
        self.entry.uses = &self.uses;
    }
    while (self.next < script.len and script[self.next].span.start < point) {
        self.source = script[self.next];
        self.next += 1;
        self.current = null;
        self.uses.reset();
        self.updates.clearRetainingCapacity();
        self.reads.clearRetainingCapacity();
        self.uses.prior_effects = self.entry.type_env.narrowed.get(TypeEnv.effects) orelse null;
        if (self.uses.prior_effects) |guards| try self.reads.put(owner.build.syntax_allocator, TypeEnv.effects, guards);
        try statements.compileStatements(owner, &self.entry, &.{self.source});
        if (self.current) |stmt| {
            stmt.uses = try self.uses.finish();
            stmt.incoming = self.reads;
            self.reads = .{};
        }
        var changes = self.updates.keyIterator();
        while (changes.next()) |key| try self.update(key.*);
    }
}

pub fn before(owner: *Compiler, pending: *symbols.GlobalAnnotation) anyerror!Context {
    const flow = try ensure(owner);
    try flow.advance(pending.start);
    var context = Context.init(owner, true, false, .unit);
    context.type_env.source = .{ .history = .{ .flow = flow, .point = pending.start } };
    return context;
}

fn statement(self: *Forward) !*Statement {
    if (self.current) |item| return item;
    const item = try self.owner.build.syntax_allocator.create(Statement);
    item.* = .{ .source = self.source, .incoming = .{} };
    self.current = item;
    return item;
}

pub fn callback(self: *Forward, ordinal: u32) !*Proof {
    return Proof.create(self.owner.build.syntax_allocator, .{ .callback = .{ .statement = try self.statement(), .ordinal = ordinal } });
}

pub fn remember(self: *Forward, binding: symbols.Binding, initial: bool, actual: Type, ordinal: u32, closed: bool) !?*Proof {
    if (!initial and (TypeEnv.present(actual) or actual.is(.none))) return null;
    const scratch = self.owner.build.syntax_allocator;
    const item = try self.statement();
    if (initial) {
        try self.inferred.put(scratch, binding.symbol.index, .{ .statement = item, .kind = if (closed) actual else null, .position = self.inferred.count(), .ordinal = ordinal });
        return null;
    }
    return try Proof.create(scratch, .{ .write = .{
        .statement = item,
        .index = binding.symbol.index,
        .ordinal = ordinal,
        .source = if (binding.symbol.kind.isOptional()) .optional else if (self.uses.types.get(TypeEnv.keyOf(binding))) |id|
            .{ .write = id }
        else if (binding.local) .dynamic else .global,
    } });
}

/// A missing declaration and an established binding with an unresolved
/// type are different states. Project the same first stores the indexer
/// had seen, even if a later query has since advanced it further.
pub fn observed(owner: *Compiler, binding: symbols.Binding) ??Type {
    const symbol = binding.symbol;
    if (binding.local or symbol.header_visible or symbol.index < owner.global_base or
        (owner.forward != .scanning and owner.projection == null))
        return if (symbol.inferable) null else symbol.kind;

    const flow = if (owner.forward == .scanning) owner.forward.scanning else owner.forward.active;
    const init = flow.inferred.get(symbol.index) orelse return null;
    if (owner.projection) |probe| {
        if (init.statement == probe.statement) {
            const seen = probe.seen(flow, symbol.index) orelse return null;
            if (seen) |kind| return kind;
        } else if (init.statement.source.span.start > probe.statement.source.span.start) return null;
    }
    return init.kind;
}

pub fn initializer(self: *Forward, index: u32) ?*Statement {
    const def = self.inferred.get(index) orelse return null;
    return def.statement;
}

pub fn availableAfter(self: *Forward, index: u32) usize {
    const init = self.initializer(index) orelse return std.math.maxInt(usize);
    return init.source.span.end;
}

/// Keep the type independent of the point at which it is first needed.
/// Only lexical queries check whether every source was already visible.
pub fn resolve(context: *Context, binding: *symbols.Binding, use: symbols.Dependency, writing: bool) anyerror!void {
    const owner = context.compiler;
    const first = context.entry and writing;
    const required = (context.type_only and !context.entry) or context.default_state == .inferred;
    const symbol = &binding.symbol;
    var known: ?Type = null;
    if (owner.forward == .scanning or owner.projection != null) {
        const seen = observed(owner, binding.*);
        symbol.inferable = seen == null;
        known = seen orelse null;
        if (context.effectsOnly()) {
            symbol.kind = known orelse .any;
            return;
        }
        if (first and symbol.inferable) return;
    } else if (first) return;
    if (!symbol.inferable and owner.projection == null) return;
    if (required and !use.ready(owner)) return use.unknown(owner);
    if (owner.dependency) |scope| if (scope.candidate and !use.ready(owner)) return context.deferDefault(error.DeferredDefault);
    const flow = try ensure(owner);
    if (!flow.inferred.contains(use.index)) try flow.advance(symbol.available_after);
    const init = flow.inferred.get(use.index) orelse return use.unknown(owner);
    if (owner.dependency) |scope| try scope.availability.record(owner.build.syntax_allocator, use, init.position, required);
    symbol.kind = known orelse try init.statement.definition(owner, use.index);
    symbol.inferable = false;
}
