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

pub const State = union(enum) { idle, scanning: *Forward, active: *Forward };

owner: *Compiler,
entry: Context,
next: usize = 0,
inferred: std.AutoHashMapUnmanaged(u32, Definition) = .{},
current: ?*Statement = null,
source: *ast.Stmt = undefined,
history: std.AutoHashMapUnmanaged(TypeEnv.Key, std.ArrayList(Change)) = .{},
reads: TypeEnv.Map = .{},
updates: std.AutoHashMapUnmanaged(TypeEnv.Key, void) = .{},
uses: ValueUses,
free: ?*Workspace = null,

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
    kind: ?Type,
    limit: symbols.Availability.Limit = null,
};

/// Reuse the working set across outputs. Nested queries borrow their own
/// arena so an outer mask and its lexical bindings stay live throughout.
const Workspace = struct {
    arena: std.heap.ArenaAllocator,
    next: ?*Workspace = null,
};

fn acquire(self: *Forward) !*Workspace {
    if (self.free) |item| {
        self.free = item.next;
        return item;
    }
    const memory = self.owner.build.syntax_allocator;
    const item = try memory.create(Workspace);
    item.* = .{ .arena = .init(memory) };
    return item;
}

fn release(self: *Forward, item: *Workspace) void {
    _ = item.arena.reset(.retain_capacity);
    item.next = self.free;
    self.free = item;
}

/// Nested type expressions and inferred bodies can see completed stores
/// in the caller. An unexamined initializer is evaluated only if read.
pub const Projection = struct {
    statement: *Statement,
    scratch: std.mem.Allocator,
    definitions: std.AutoHashMapUnmanaged(u32, ?Type) = .{},
    needed: ?[]const bool,
    next_write: u32 = 0,
    requested_write: ?u32,
    write_type: ?Type = null,
};

const Result = struct {
    kind: Type,
    availability: symbols.Availability,
};

const Output = ValueUses.Output;

pub const Statement = struct {
    source: *ast.Stmt,
    incoming: TypeEnv.Map,
    answers: std.AutoHashMapUnmanaged(Output, ?Result) = .{},
    uses: ?*ValueUses = null,

    fn resolve(self: *Statement, owner: *Compiler, output: Output, target: ?Type) anyerror!Result {
        const scratch = owner.build.syntax_allocator;
        const entry = try self.answers.getOrPut(scratch, output);
        if (entry.found_existing)
            return entry.value_ptr.* orelse owner.fail(self.source.span, "cyclic type dependency in assignment", .{});
        entry.value_ptr.* = null;
        const flow = owner.forward.active;
        const workspace = try flow.acquire();
        defer flow.release(workspace);
        const memory = workspace.arena.allocator();
        const caller = owner.enterDeclaration(self.source.span.start);
        defer caller.restore(owner);
        var inference: symbols.Inference = .{};
        inference.begin(owner);
        defer inference.end(owner, .independent);
        var projection: Projection = .{
            .statement = self,
            .scratch = memory,
            .requested_write = if (output.question == .write_type) output.index else null,
            .needed = if (self.uses) |uses| try uses.request(owner, output, memory) else null,
        };
        owner.projection = &projection;
        var context = Context.init(owner, true, false, .unit);
        context.type_only = true;
        context.type_env.narrowed = try self.incoming.clone(memory);
        const body = &[_]*ast.Stmt{self.source};
        try symbols.collectLocals(owner, &context, body);
        try statements.compileStatements(owner, &context, body);
        const kind = switch (output.question) {
            .type => (projection.definitions.get(output.index) orelse null) orelse return owner.fail(self.source.span, "unresolved assignment", .{}),
            .presence => try context.type_env.typeOf(&context, .{ .local = false, .symbol = .{ .kind = target.?, .index = output.index } }),
            .write_type => projection.write_type.?,
        };
        const result: Result = .{ .kind = kind, .availability = inference.availability };
        // A nested request can have relocated the answer table.
        self.answers.getPtr(output).?.* = result;
        return result;
    }

    fn definition(self: *Statement, owner: *Compiler, index: u32) anyerror!Type {
        if (owner.forward.active.inferred.get(index).?.kind) |kind| return kind;
        const result = try self.resolve(owner, .{ .index = index, .question = .type }, null);
        try result.availability.reuse(owner);
        return result.kind;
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
                .write => |id| return (try (Argument{ .statement = self.statement, .source = .{ .write = id } }).kind(compiler)).isOptional(),
                .global => return (try (Argument{ .statement = self.statement, .source = .{ .global = self.index } }).kind(compiler)).isOptional(),
            }
        }
    };

    /// The caller's actual type is queried in its original statement.
    /// Loop entry may refer directly to an earlier declaration; a call
    /// operand has its own ordinal like any other expression supplying a type.
    const Argument = struct {
        statement: *Statement,
        source: union(enum) { write: u32, global: u32 },

        fn kind(self: Argument, owner: *Compiler) anyerror!Type {
            switch (self.source) {
                .write => |index| {
                    const result = try self.statement.resolve(owner, .{ .index = index, .question = .write_type }, null);
                    try result.availability.reuse(owner);
                    return result.kind;
                },
                .global => |index| {
                    const name = owner.global_names.items[index - owner.global_base];
                    const symbol = owner.owner.globals.get(name).?;
                    var context = Context.init(owner, true, false, .unit);
                    const binding = try context.resolveBinding(.{ .symbol = symbol, .local = false }, self.statement.source.span, .read);
                    return binding.symbol.kind;
                },
            }
        }
    };

    pub const Range = struct {
        head: ?*const Proof,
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
        callback: Argument,
        established: symbols.Availability,
        write: Write,
        both: struct { left: *Proof, right: *Proof },
    },
    known: ?struct { present: bool, availability: symbols.Availability } = null,

    pub fn range(self: *const Proof) Range {
        return if (self.origin == .range) self.origin.range else .{ .head = self };
    }

    pub fn resolve(self: *Proof, owner: *Compiler, target: Type) anyerror!bool {
        if (self.known == null) {
            var inference: symbols.Inference = .{};
            inference.begin(owner);
            defer inference.end(owner, .independent);
            const present = switch (self.origin) {
                .since => unreachable,
                .effect, .range => blk: {
                    var conditions = self.range();
                    while (conditions.next()) |guard| {
                        if (!try guard.resolve(owner, target)) break :blk false;
                        if (conditions.stop == null) if (conditions.head) |previous| if (previous.known) |cached| {
                            try cached.availability.reuse(owner);
                            break :blk cached.present;
                        };
                    }
                    break :blk true;
                },
                .callback => |arg| !@import("../builtin.zig").Callbacks.callable(try arg.kind(owner)),
                .established => |deps| blk: {
                    inference.availability = deps;
                    break :blk true;
                },
                .write => |write| blk: {
                    const result = try write.statement.resolve(owner, .{ .index = write.index, .question = .presence }, target);
                    try result.availability.reuse(owner);
                    break :blk TypeEnv.present(result.kind);
                },
                .both => |pair| try pair.left.resolve(owner, target) and try pair.right.resolve(owner, target),
            };
            self.known = .{ .present = present, .availability = inference.availability };
        }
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
            stmt.uses = try self.uses.finish(&self.entry.type_env, &self.updates);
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

pub fn callback(self: *Forward, source: @FieldType(Proof.Argument, "source")) !*Proof {
    const proof = try self.owner.build.syntax_allocator.create(Proof);
    proof.* = .{ .origin = .{ .callback = .{ .statement = try self.statement(), .source = source } } };
    return proof;
}

pub fn remember(self: *Forward, binding: symbols.Binding, initial: bool, actual: Type, ordinal: u32, closed: bool) !?*Proof {
    if (!initial and (TypeEnv.present(actual) or actual.is(.none))) return null;
    const scratch = self.owner.build.syntax_allocator;
    const item = try self.statement();
    if (initial) {
        try self.inferred.put(scratch, binding.symbol.index, .{ .statement = item, .kind = if (closed) actual else null });
        return null;
    }
    const proof = try scratch.create(Proof);
    proof.* = .{ .origin = .{ .write = .{
        .statement = item,
        .index = binding.symbol.index,
        .ordinal = ordinal,
        .source = if (binding.symbol.kind.isOptional()) .optional else if (self.uses.types.get(TypeEnv.keyOf(binding))) |id|
            .{ .write = id }
        else if (binding.local) .dynamic else .global,
    } } };
    return proof;
}

pub fn knownType(self: *Forward, index: u32) ?Type {
    return if (self.inferred.get(index)) |def| def.kind else null;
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
    if (owner.projection) |probe| {
        if (owner.forward.active.initializer(use.index) == probe.statement) {
            const seen = probe.definitions.get(use.index);
            symbol.inferable = seen == null;
            if (first and symbol.inferable) return;
            if (seen) |value| known = value;
        }
    } else if (first) return;
    if (context.effectsOnly()) return;
    if (!symbol.inferable and owner.projection == null) {
        if (owner.dependency != null and owner.forward == .active) {
            if (owner.forward.active.inferred.get(use.index)) |init| if (init.limit) |limit| {
                // The original script also emitted discarded calls. Only
                // sources reaching this value restrict a lexical query.
                if (!limit.use.ready(owner)) _ = try init.statement.definition(owner, use.index);
            };
        }
        return;
    }
    if (required and !use.ready(owner)) return use.unknown(owner);
    if (owner.dependency) |scope| if (scope.candidate and !use.ready(owner)) return context.deferDefault(error.DeferredDefault);
    const flow = try ensure(owner);
    if (!flow.inferred.contains(use.index)) try flow.advance(symbol.available_after);
    const init = flow.initializer(use.index) orelse return use.unknown(owner);
    if (owner.dependency) |scope| try scope.availability.record(owner.build.syntax_allocator, use, init.source.span.end, required);
    symbol.kind = known orelse try init.definition(owner, use.index);
    symbol.inferable = false;
}

/// An alias can capture a fully typed function before its inferred return
/// type is visible to type(expr). Keep that lexical bound on the first store.
pub fn constrain(self: *Forward, index: u32, availability: symbols.Availability) void {
    if (availability.missing(self.owner) != null) self.inferred.getPtr(index).?.limit = availability.body;
}
