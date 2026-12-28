const std = @import("std");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Value = bc.Value;
const Span = source.Span;
const modules = @import("modules.zig");
const Compiler = @import("Compiler.zig");
const symbols = @import("symbols.zig");
const control = @import("control.zig");
const blocks = @import("blocks.zig");
const typst = @import("typst.zig");
const TypeEnv = @import("TypeEnv.zig");
const Context = @This();
const Symbol = symbols.Symbol;
const Loop = control.Loop;
const Expansion = blocks.Expansion;
const TypstRead = typst.TypstRead;
const Binding = symbols.Binding;
const Instruction = bc.Instruction;
const Pool = @import("Pool.zig");
const ValueUses = @import("ValueUses.zig");

compiler: *Compiler,
code: std.MultiArrayList(struct { instruction: bc.Instruction, location: bc.Location }) = .empty,
locals: std.AutoHashMapUnmanaged(usize, Symbol) = .{},
local_types: std.ArrayList(Type) = .empty,
type_env: TypeEnv = .{},
loops: std.ArrayList(*Loop) = .empty,
comprehension_loop_base: ?usize = null,
entry: bool,
allow_return: bool,
result: Type,
result_inference: ?*symbols.Inference = null,
local_limits: symbols.TypeLimits = .{},
inferred_result: ?Type = null,
type_only: bool = false,
/// Only a type demand can be blocked by the result of another expression.
/// A discarded expression still contributes stores and call effects.
uses: ?*ValueUses = null,
/// type(expr) borrows a prefix of the caller's local table. Later slots
/// belong to that query alone, including those of nested expansions.
shared_locals: usize = 0,
demand: ValueUses.Demand = .value,

pending: ?*Pool = null,
default_state: enum { none, inferred, candidate, deferred } = .none,
block_depth: usize = 0,
/// First free virtual slot on this control-flow edge. Instructions name
/// their input values explicitly. Only a new, empty window starts here.
next_slot: u32 = 0,
expansion: ?*Expansion = null,
insertion: ?*Expansion = null,
/// Huak values read by Typst code in this body, checked again once its
/// forward declarations are inferred.
typst_reads: std.ArrayList(TypstRead) = .empty,

pub fn init(compiler: *Compiler, entry: bool, allow_return: bool, result: Type) Context {
    return .{
        .compiler = compiler,
        .entry = entry,
        .allow_return = allow_return,
        .result = result,
        .type_only = compiler.forward == .scanning,
        .shared_locals = if (entry) std.math.maxInt(usize) else 0,
    };
}

/// Source checks continue in the staged default, including later
/// arguments and statements. Nested bodies must unwind without caching
/// provisional results. A deferred body is never installed.
pub fn deferDefault(self: *Context, err: anyerror) !void {
    if (err != error.DeferredDefault or (self.default_state != .candidate and self.default_state != .deferred)) return err;
    self.default_state = .deferred;
}

pub fn effectsOnly(self: *const Context) bool {
    return self.compiler.forward == .scanning or (self.type_only and self.compiler.projection != null and self.compiler.projection.?.discarded(self.demand));
}

pub fn infersBindings(self: *const Context) bool {
    return self.entry or self.result_inference != null;
}

const Consumer = struct {
    demand: ValueUses.Demand,
    dependency: ?*symbols.Inference,

    pub fn restore(self: Consumer, ctx: *Context) void {
        ctx.demand = self.demand;
        ctx.compiler.dependency = self.dependency;
    }
};

/// Statements do not supply the enclosing result. A binding or proof
/// starts its own inference. Defaults and type queries keep their owner.
pub fn suspendResult(self: *Context) Consumer {
    const parent: Consumer = .{ .demand = self.demand, .dependency = self.compiler.dependency };
    if (self.infersBindings() and !self.type_only) self.compiler.dependency = null;
    return parent;
}

pub fn typeLimits(self: *Context, binding: Binding) *symbols.TypeLimits {
    return if (binding.local) &self.local_limits else &self.compiler.forward.active.global_limits;
}

pub fn deferResult(self: *const Context) bool {
    if (!self.effectsOnly()) return false;
    if (self.uses) |uses| uses.deferred += 1;
    return true;
}

/// Per-query locals, labels and flow snapshots can be recycled as soon
/// as the query ends. An inferred function body still owns its tables.
pub fn localAllocator(self: *const Context) std.mem.Allocator {
    if (self.type_only and self.compiler.forward != .scanning) if (self.compiler.query) |q| return q.arena.allocator();
    return self.compiler.build.syntax_allocator;
}

/// Associate each definition, including an iteration variable, with
/// the expression supplying its type. Scratch queries only borrow reads.
pub fn writeDemand(self: *Context, input: ValueUses.Source) !ValueUses.Demand {
    if (!self.entry) return if (self.result_inference != null) .value else self.demand;
    if (self.uses) |uses| return uses.begin(self, input);
    if (self.compiler.projection) |probe| return probe.demand();
    return .value;
}

pub fn establish(self: *Context, write: ValueUses.Demand, binding: Binding, kind: Type) !void {
    if (!self.entry or write != .write) return;
    if (binding.local) try ValueUses.locals(self).?.put(self.localAllocator(), binding.symbol.index, write.write);
    try self.capture(write, kind);
}

pub fn capture(self: *Context, write: ValueUses.Demand, kind: Type) !void {
    if (write != .write) return;
    if (self.uses) |uses| return uses.complete(self, write.write);
    if (self.compiler.projection) |probe| if (probe.requested_write == write.write) {
        probe.write_type = kind;
    };
}

/// The slot holds the value observed at this definition, even if a later
/// operand rebinds the same name. For leaves, instruction.a at that PC is
/// the pool or binding index. Joins and type queries have no defining PC.
pub const Ref = struct {
    kind: Type,
    slot: u32,
    origin: ?Origin = null,
    facts: ?*const TypeEnv.Facts = null,

    const Origin = union(Instruction.Source) {
        register: u32,
        local: u32,
        global: u32,
        constant: u32,
    };

    pub fn as(self: Ref, kind: Type) Ref {
        var result = self;
        result.kind = kind;
        return result;
    }

    pub fn join(left: Ref, right: Ref, kind: Type) Ref {
        std.debug.assert(left.slot == right.slot);
        return .{ .slot = left.slot, .kind = kind };
    }

    pub fn window(self: Ref) Window {
        return .{ .base = self.slot, .len = 1 };
    }

    pub fn withArguments(self: Ref, args: Window) Window {
        std.debug.assert(self.slot + 1 == args.base);
        return .{ .base = self.slot, .len = args.len + 1 };
    }
};

/// Ordered expression inputs are adjacent. Accumulate arbitrary-length
/// aggregates and argument lists without retaining a second list of values.
pub const Window = struct {
    base: u32,
    len: u32 = 0,

    pub fn of(refs: []const Ref) Window {
        var result = refs[0].window();
        for (refs[1..]) |ref| result.append(ref);
        return result;
    }

    pub fn append(self: *Window, ref: Ref) void {
        std.debug.assert(ref.slot == self.base + self.len);
        self.len = ref.slot + 1 - self.base;
    }

    /// Builtin input types selected by the operation's immediate fields.
    pub fn nextKind(self: Window, ins: Instruction) Type {
        return Type.fromBuiltin(ins.op.contract().input(ins, self.len).?.kind);
    }

    pub fn suffix(self: *Window, start: u32) Window {
        const tail: Window = .{ .base = self.base + start, .len = self.len - start };
        self.len = start;
        return tail;
    }
};

pub fn window(self: *const Context) Window {
    return .{ .base = self.next_slot };
}

pub const Definition = struct {
    pc: ?u32,
    values: Window,

    pub fn at(self: Definition, index: u32, kind: Type) Ref {
        std.debug.assert(index < self.values.len);
        return .{
            .kind = kind,
            .slot = self.values.base + index,
            .origin = if (self.pc) |pc| .{ .register = pc } else null,
        };
    }
};

pub fn emit(self: *Context, operation: Instruction, inputs: Window, span: Span) !Definition {
    var instruction = operation;
    instruction.dst = inputs.base;
    const arity = instruction.arity() orelse return self.compiler.fail(span, "program exceeds bytecode index capacity", .{});
    std.debug.assert(arity.consumed == inputs.len and inputs.base + inputs.len == self.next_slot);
    self.next_slot = std.math.add(u32, inputs.base, arity.produced) catch
        return self.compiler.fail(span, "program exceeds bytecode index capacity", .{});
    switch (instruction.op.info().effect) {
        .call, .import_module => {
            try self.type_env.invalidateGlobals(self);
        },
        else => {},
    }
    const index = try self.compiler.narrow(self.code.len, span);
    if (!self.type_only) try self.code.append(self.compiler.build.syntax_allocator, .{
        .instruction = instruction,
        .location = .{ .span = span, .module = self.compiler.environment.module_index },
    });
    return .{
        .pc = if (self.type_only) null else index,
        .values = .{ .base = inputs.base, .len = arity.produced },
    };
}

pub fn read(self: *Context, where: Instruction.Source, index: u32, kind: Type, span: Span) !Ref {
    const output = try self.emit(.{ .op = where.op().?, .a = index }, self.window(), span);
    return .{
        .kind = kind,
        .slot = output.values.base,
        .origin = if (output.pc) |pc| switch (where) {
            .register => unreachable,
            inline else => |tag| @unionInit(Ref.Origin, @tagName(tag), pc),
        } else null,
    };
}

pub fn define(self: *Context, ins: Instruction, inputs: Window, kind: Type, span: Span) !Ref {
    std.debug.assert(Instruction.Source.fromOp(ins.op) == null);
    const output = try self.emit(ins, inputs, span);
    std.debug.assert(output.values.len == 1);
    return output.at(0, kind);
}

pub fn fixed(self: *Context, ins: Instruction, inputs: Window, span: Span) !Ref {
    return self.define(ins, inputs, ins.op.contract().fixedResult(), span);
}

pub fn effect(self: *Context, ins: Instruction, inputs: Window, span: Span) !u32 {
    const output = try self.emit(ins, inputs, span);
    std.debug.assert(output.values.len == 0);
    return output.pc orelse 0;
}

/// Exiting a nested expression still pays for each discarded value.
pub fn discardAfter(self: *Context, base: u32, span: Span) !void {
    var pending: Window = .{ .base = base, .len = self.next_slot - base };
    while (pending.len > 0) _ = try self.effect(.{ .op = .pop }, pending.suffix(pending.len - 1), span);
}
pub fn patch(self: *Context, instruction: u32, destination: usize) !void {
    if (self.type_only) return;
    self.code.items(.instruction)[instruction].a = try self.compiler.narrow(destination, self.code.items(.location)[instruction].span);
}

/// All three columns borrow the syntax arena until register assignment.
/// A specialized default can be lowered before it has a function table slot.
pub const Body = struct {
    code: []bc.Instruction,
    locations: []bc.Location,
    local_types: []const Type,

    pub fn install(self: Body, compiler: *Compiler, index: usize) void {
        const build = compiler.build;
        build.functions.items[index].code = self.code;
        build.functions.items[index].local_types = self.local_types;
        build.locations.items[index] = self.locations;
    }
};

pub fn finish(self: *Context) Body {
    std.debug.assert(self.next_slot == 0);
    return .{
        .code = self.code.items(.instruction),
        .locations = self.code.items(.location),
        .local_types = self.local_types.items,
    };
}

/// Index field a of the instruction at pc. Callers usually construct the
/// next instruction, except for the reserved callee of a template .with.
pub fn immediate(self: *const Context, pc: usize, item: Pool.Item, span: Span) !u32 {
    if (self.type_only) return 0;
    if (self.pending) |pool| {
        try pool.reserve(self.compiler, pc, item, span);
        return 0;
    }
    return item.publish(self.compiler, span);
}

pub fn addConstant(self: *Context, value: Value, span: Span) !u32 {
    return self.immediate(self.code.len, if (self.pending != null) .{ .literal = value } else .{ .constant = value }, span);
}

pub fn callNames(self: *const Context, names: []const ?[]const u8, skip: usize, span: Span) !u32 {
    if (names.len == 0) return 0;
    return self.immediate(self.code.len, .{ .names = names[skip..] }, span);
}

pub fn argumentBinding(self: *const Context, slots: []const u32, span: Span) !u32 {
    return self.immediate(self.code.len, .{ .binding = slots }, span);
}

pub fn payloadAllocator(self: *const Context) std.mem.Allocator {
    return if (self.pending != null or self.type_only) self.compiler.build.syntax_allocator else self.compiler.allocator;
}

pub fn constant(self: *Context, value: Value, span: Span) !Ref {
    const index = try self.addConstant(value, span);
    return self.read(.constant, index, value.valueType(), span);
}

/// A type query borrows the spelling only until constant() returns.
/// Nested specializations emit their own constants in a separate context.
pub fn stringLiteral(self: *Context, text: []const u8, span: Span) !Ref {
    const value = if (self.type_only or self.pending != null) text else try self.compiler.allocator.dupe(u8, text);
    return self.constant(.{ .string = value }, span);
}

/// A nested body inherits declared globals without the caller's narrowing.
pub fn resolve(self: *Context, name: []const u8, span: Span) anyerror!?Binding {
    const binding = self.lookup(name, span) orelse return null;
    return try self.resolveBinding(binding, span, .read);
}

pub fn resolveBinding(self: *Context, target: Binding, span: Span, access: enum { read, write, declare }) anyerror!Binding {
    var binding = target;
    const compiler = self.compiler;
    if (self.uses) |uses| {
        const local = access != .declare and binding.symbol.index < self.shared_locals;
        if (if (binding.local) local else access == .read) try uses.read(binding);
    }
    if (access == .read and compiler.dependency != null and compiler.forward == .active and !self.effectsOnly()) {
        if (self.typeLimits(binding).get(binding.symbol.index)) |deps| try deps.reuse(compiler);
    }
    if (binding.local) {
        if (access != .declare) if (compiler.projection) |p| return p.local(self, binding);
        return binding;
    }
    if (binding.symbol.index < compiler.global_base) return binding;
    const index = binding.symbol.index;
    if (compiler.forward == .scanning and self.uses != null) try compiler.forward.scanning.track(binding);
    if (binding.symbol.header_visible) {
        if (binding.symbol.inferable and !self.effectsOnly()) {
            const site = if (access == .declare and compiler.projection == null) self else null;
            binding.symbol.kind = (try symbols.resolveGlobal(compiler, site, index, span)).?;
            binding.symbol.inferable = false;
        }
    } else {
        const use: symbols.Dependency = .{ .index = index, .span = span };
        if (self.type_only and !self.entry and compiler.forward != .scanning) try compiler.visibility.check(compiler, use);
        try @import("Forward.zig").resolve(self, &binding, use, access != .read);
    }
    return binding;
}

const Inserted = struct { scope: *Expansion, start: usize };

/// Insertion scopes also apply during a loop scan, before slot allocation.
pub fn inserted(self: *Context, name: []const u8, span: Span, outer: ?@import("../scope.zig").Readable) ?Inserted {
    if (outer) |item| if (item == .ordinary and item.ordinary.scope != 0) return null;
    var active = self.expansion;
    while (active) |scope| : (active = scope.parent) {
        if (scope.definition != self.compiler.environment.unit or span.start < scope.definition_body.start or span.start >= scope.definition_body.end) continue;
        if (scope.environment.unit.headers.scopes[scope.scope].ordinary_names.get(name)) |declared|
            return .{ .scope = scope, .start = declared.span.start };
    }
    return null;
}

pub fn lookup(self: *Context, name: []const u8, span: Span) ?Binding {
    const compiler = self.compiler;
    const unit = compiler.environment.unit;
    const readable_ = unit.resolverAt(span.start).readable(unit.scopeAt(span.start), name);
    if (self.inserted(name, span, readable_)) |origin| {
        if (self.uses) |uses| uses.escape(origin.scope.first_write);
        var symbol = origin.scope.locals.get(origin.start) orelse return null;
        symbol.kind = self.local_types.items[symbol.index];
        symbol.inferable = false;
        symbol.available_after = if (origin.scope.inserted) 0 else std.math.maxInt(usize);
        return .{ .symbol = symbol, .local = true };
    }
    if (readable_) |readable| switch (readable) {
        .ordinary => |ordinary| {
            if (ordinary.module) |module| {
                var expansion = self.expansion;
                while (expansion) |scope| : (expansion = scope.parent) {
                    if (scope.definition.index != module) continue;
                    if (scope.definition_locals.get(ordinary.span.start)) |declared| {
                        if (self.uses) |uses| uses.escape(scope.first_write);
                        var symbol = declared;
                        symbol.kind = self.local_types.items[symbol.index];
                        symbol.inferable = false;
                        symbol.available_after = if (declared.available_after <= scope.insertion_position) 0 else std.math.maxInt(usize);
                        return .{ .symbol = symbol, .local = true };
                    }
                }
                return null;
            }
            if (ordinary.scope == 0) {
                if (compiler.environment.globals.get(name)) |symbol| return .{ .symbol = symbol, .local = false };
            } else if (self.locals.get(ordinary.span.start)) |symbol| {
                return .{ .symbol = symbol, .local = true, .declaration = ordinary.span.start };
            }
        },
        .imported => |target| {
            if (target == .namespace) return null;
            const exposed = modules.memberExport(compiler, target.member);
            const index = exposed.target.global;
            return .{ .symbol = .{ .index = index, .kind = compiler.build.types.items[index], .readonly = true }, .local = false, .module = target.member.module, .initializer = target.member.initializer };
        },
    };
    return null;
}
pub fn temporary(self: *Context, kind: Type, span: Span) !u32 {
    const index = try self.compiler.narrow(self.local_types.items.len, span);
    try self.local_types.append(self.localAllocator(), kind);
    return index;
}
pub fn load(self: *Context, binding: Binding, span: Span) !Ref {
    if (binding.local and span.start < binding.symbol.available_after)
        return self.compiler.fail(span, "local variable used before its declaration is complete", .{});
    if (binding.module) |module| try self.checkImport(module, binding.initializer, span);
    return self.read(if (binding.local) .local else .global, binding.symbol.index, try self.type_env.typeOf(self, binding), span);
}
pub fn checkImport(self: *Context, module: u32, initializer: ?u32, span: Span) !void {
    if (initializer) |owner| if (owner != module) {
        _ = try self.effect(.{ .op = .check_module, .a = owner }, self.window(), span);
    };
    _ = try self.effect(.{ .op = .check_module, .a = module }, self.window(), span);
}
pub fn store(self: *Context, binding: Binding, value: Ref, span: Span) !void {
    const op: bc.Op = if (binding.local) .store_local else .store_global;
    _ = try self.effect(.{ .op = op, .a = binding.symbol.index }, value.window(), span);
}
