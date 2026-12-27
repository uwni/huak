//! Typst requests: capture operands, batching adjacent text assignments, and typ.module values.
const std = @import("std");
const bytecode = @import("../bytecode.zig");
const types = @import("../types.zig");
const Value = types.Value;
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const interpreter = @import("interpreter.zig");
const failures = @import("failures.zig");
const validation = @import("validation.zig");
const TypstBinding = Machine.TypstBinding;
const TypstShow = Machine.TypstShow;
const Error = Machine.Error;
const TypstRequest = Machine.TypstRequest;
const TypstBatchDiagnostic = Machine.TypstBatchDiagnostic;
const TypstOrigin = Machine.TypstOrigin;
const text_result = bytecode.Op.typst.contract().fixedResult();

const invalid_captures = "Typst code can read finite numbers, bool, UTF-8 strings, lengths, colors and typ.module values from huak; typ.show requires typ.module values";

/// Captured operands split into data bindings and the shows marked by a
/// leading '.' before their member path. Both slices are allocated in one
/// allocator.
const Captures = struct {
    bindings: []TypstBinding,
    shows: []TypstShow,

    pub fn deinit(self: Captures, allocator: std.mem.Allocator) void {
        allocator.free(self.bindings);
        allocator.free(self.shows);
    }
};

/// Null rejects malformed operands and values Typst cannot receive.
fn captures(allocator: std.mem.Allocator, operands: []const Value) std.mem.Allocator.Error!?Captures {
    if (operands.len % 2 != 0) return null;
    var shows: usize = 0;
    var index: usize = 0;
    while (index < operands.len) : (index += 2) {
        const name = operands[index];
        if (name != .string or name.string.len == 0 or !std.unicode.utf8ValidateSlice(name.string)) return null;
        const value = operands[index + 1];
        if (name.string[0] == '.') {
            if (name.string.len == 1 or value != .handle or value.handle.kind != .typst_module) return null;
            shows += 1;
            continue;
        }
        if (!value.isTypstPassable()) return null;
    }
    const bindings = try allocator.alloc(TypstBinding, operands.len / 2 - shows);
    errdefer allocator.free(bindings);
    const rules = try allocator.alloc(TypstShow, shows);
    var named: usize = 0;
    var shown: usize = 0;
    index = 0;
    while (index < operands.len) : (index += 2) {
        const name = operands[index].string;
        if (name[0] == '.') {
            rules[shown] = .{ .value = operands[index + 1], .path = name[1..] };
            shown += 1;
        } else {
            bindings[named] = .{ .name = name, .value = operands[index + 1] };
            named += 1;
        }
    }
    return .{ .bindings = bindings, .shows = rules };
}

pub fn execute(self: *Machine, instruction: bytecode.Instruction, frame_index: usize, batch_scope: ?*const bytecode.Function, ip: usize, frame: View) Error!void {
    const args = try frame.inputs(instruction.dst, instruction.arity().?.consumed);
    const destination = self.frames.items[frame_index].base + instruction.dst;
    const value = switch (instruction.op) {
        .typst => blk: {
            if (batch_scope) |function| {
                if (try typesetBatch(self, frame_index, function, ip, frame, args)) return;
            }
            break :blk try typesetBlock(self, instruction, args);
        },
        .typst_module => try createModule(self, instruction, args),
        .typst_metrics => try textMetrics(self, args),
        else => unreachable,
    };
    self.registers.put(destination, try validation.coerceExternal(self, value, instruction.op.contract().fixedResult()));
}

fn typesetBlock(self: *Machine, instruction: bytecode.Instruction, args: []const Value) Error!Value {
    const text = try interpreter.stringConstant(self, instruction.a);
    if (self.host.vtable.typst == null) return self.fail("Typst content requires a host", .{});
    const operands = instruction.typstCaptures();
    const captured = (try captures(self.gpa, args)) orelse return self.fail(invalid_captures, .{});
    defer captured.deinit(self.gpa);
    return failures.nativeValue(self, self.host.typeset(self.arena.allocator(), .{ .source = text, .bindings = captured.bindings, .shows = captured.shows, .whole = operands.whole }));
}

/// The font metrics of the text style that typ content starts in under the
/// captured shows.
fn textMetrics(self: *Machine, args: []const Value) Error!Value {
    if (self.host.vtable.typstMetrics == null) return self.fail("typ.metrics requires a Typst host", .{});
    const captured = (try captures(self.gpa, args)) orelse return self.fail(invalid_captures, .{});
    defer captured.deinit(self.gpa);
    if (captured.bindings.len != 0) return self.fail("invalid Typst capture operands", .{});
    return failures.nativeValue(self, self.host.typstMetrics(self.arena.allocator(), captured.shows));
}

/// Makes a typ.module value from its code and captured bindings.
fn createModule(self: *Machine, instruction: bytecode.Instruction, args: []const Value) Error!Value {
    const code = try interpreter.stringConstant(self, instruction.a);
    if (self.host.vtable.typstModule == null) return self.fail("typ.module requires a Typst host", .{});
    const operands = instruction.typstCaptures();
    const name = args[0];
    if (name != .string or name.string.len == 0 or !std.unicode.utf8ValidateSlice(name.string)) return self.fail("invalid Typst capture operands", .{});
    const captured = (try captures(self.gpa, args[1..])) orelse return self.fail(invalid_captures, .{});
    defer captured.deinit(self.gpa);
    if (captured.shows.len != 0) return self.fail("invalid Typst capture operands", .{});
    const location = self.cursor.location(self.program);
    const origin = typstOrigin(self, location.module, location.span.start);
    return failures.nativeValue(self, self.host.typstModule(self.arena.allocator(), .{ .code = code, .name = name.string, .bindings = captured.bindings, .whole = operands.whole, .origin = origin }));
}

const TextAssignment = struct {
    begin: usize,
    produce: usize,
    end: usize,
    store: bytecode.Instruction,
    loads: []const Value,
    request: TypstRequest,
};

/// Inspect only immutable loads between independent text assignments. Any
/// invalid or uninitialized operand is a barrier, preserving an earlier
/// native error before the ordinary VM reports that later operand error.
fn planText(self: *Machine, allocator: std.mem.Allocator, frame: View, function: *const bytecode.Function, begin: usize, initial: ?[]const Value, previous: []const TextAssignment) Error!?TextAssignment {
    var operands: std.ArrayList(Value) = .empty;
    var first_slot: ?usize = null;
    var position = begin;
    while (position < function.code.len) : (position += 1) {
        const instruction = function.code[position];
        if (instruction.mode != .tagged or instruction.address.direct()) return null;
        _ = instruction.registers(function.frame_len) catch return null;
        if (instruction.op == .typst) break;
        if (initial != null) return null;
        if (instruction.op != .check_module) {
            if (instruction.dst < frame.locals) return null;
            if (first_slot == null) first_slot = instruction.dst;
            if (instruction.dst != first_slot.? + operands.items.len) return null;
        }
        switch (instruction.op) {
            .constant => {
                if (instruction.a >= self.program.constants.len) return null;
                try operands.append(allocator, self.program.constants[instruction.a]);
            },
            .load_global, .load_local => {
                for (previous) |assignment| if (assignment.store.a == instruction.a and
                    ((assignment.store.op == .store_global and instruction.op == .load_global) or
                        (assignment.store.op == .store_local and instruction.op == .load_local))) return null;
                if (instruction.op == .load_global) {
                    if (instruction.a >= self.globals.len or !self.initialized[instruction.a]) return null;
                    try operands.append(allocator, self.globals[instruction.a]);
                } else {
                    if (instruction.a >= frame.locals or frame.status[instruction.a] != .value) return null;
                    try operands.append(allocator, frame.values[instruction.a]);
                }
            },
            .check_module => if (!instruction.moduleReady(self.module_states)) return null,
            else => return null,
        }
    }
    if (position + 1 >= function.code.len) return null;
    const produce = function.code[position];
    if (produce.op != .typst or produce.a >= self.program.constants.len or self.program.constants[produce.a] != .string) return null;
    const count = produce.arity().?.consumed;
    if (produce.dst < frame.locals or (first_slot != null and first_slot.? != produce.dst)) return null;
    const values = initial orelse operands.items;
    if (values.len != count) return null;
    const captured = try captures(allocator, values) orelse return null;
    const store = function.code[position + 1];
    if (store.mode != .tagged or store.b != produce.dst) return null;
    _ = store.registers(function.frame_len) catch return null;
    switch (store.op) {
        .store_global => if (store.a >= self.globals.len or store.a >= self.program.global_types.len or
            self.program.readonly_globals[store.a] or !self.program.global_types[store.a].eql(text_result)) return null,
        .store_local => if (store.a >= function.local_types.len or !function.local_types[store.a].eql(text_result)) return null,
        else => return null,
    }
    return .{ .begin = begin, .produce = position, .end = position + 2, .store = store, .loads = operands.items, .request = .{ .source = self.program.constants[produce.a].string, .bindings = captured.bindings, .shows = captured.shows, .whole = produce.typstCaptures().whole } };
}

fn advanceText(self: *Machine, frame_index: usize, end: usize) usize {
    const begin = self.frames.items[frame_index].ip;
    // The scanner validated these consecutive loads and the exact store.
    // A reentrant host may have spent more steps since the plan was made.
    const next = begin + @min(end - begin, self.remaining());
    self.steps += next - begin;
    self.frames.items[frame_index].ip = next;
    self.selectInstruction(if (next == end) next - 1 else next);
    return next;
}

fn prepareProducer(self: *Machine, frame_index: usize, function: *const bytecode.Function, assignment: TextAssignment) Error!void {
    const next = advanceText(self, frame_index, assignment.produce + 1);
    var loads = assignment.loads;
    if (next < assignment.produce) {
        // Only a callback can shorten a planned batch. Replay the paid
        // loads without treating module checks as register writes.
        var count: usize = 0;
        if (next > assignment.begin) {
            for (function.code[assignment.begin..next]) |ins| count += @intFromBool(ins.op != .check_module);
        }
        loads = loads[0..count];
    }
    const first = self.frames.items[frame_index].base + assignment.store.b;
    for (loads, first..) |item, slot| self.registers.put(slot, item);
    if (next <= assignment.produce) return self.exhausted();
}

/// Bounded, dependency-free requests share one host call. Captures remain
/// explicit bytecode operands; planning neither mutates VM bindings nor
/// crosses an effect or an operand that can observe a preceding result.
fn typesetBatch(self: *Machine, frame_index: usize, function: *const bytecode.Function, start: usize, frame: View, initial: []const Value) Error!bool {
    if (self.host.vtable.typstBatch == null) return false;
    const maximum = 64;
    var assignments: [maximum]TextAssignment = undefined;
    var requests: [maximum]TypstRequest = undefined;
    var values: [maximum]Value = undefined;
    var temporary: std.heap.ArenaAllocator = .init(self.gpa);
    defer temporary.deinit();
    const available = self.remaining();
    var cost: u64 = 0;
    var count: usize = 0;
    var next = start;
    while (count < maximum) {
        const assignment = try planText(self, temporary.allocator(), frame, function, next, if (count == 0) initial else null, assignments[0..count]) orelse break;
        const needed = assignment.end - assignment.begin - @intFromBool(count == 0);
        if (needed > available - cost) break;
        assignments[count] = assignment;
        requests[count] = assignment.request;
        cost += needed;
        count += 1;
        next = assignment.end;
    }
    if (count < 2) return false;
    const base = self.frames.items[frame_index].base;
    var diagnostic: TypstBatchDiagnostic = .{};
    var cause: ?anyerror = null;
    self.host.typesetBatch(self.arena.allocator(), requests[0..count], values[0..count], &diagnostic) catch |err| {
        cause = err;
    };
    // A nested script failed before this batch returned. Do not replay a
    // prefix in that case. OOM can interrupt capture of the nested trace.
    self.checkFailure() catch |err| {
        if (cause) |failure| if (failure == error.OutOfMemory) return error.OutOfMemory;
        return err;
    };
    const completed = if (cause != null) diagnostic.completed else count;
    const failed_index = if (cause != null) diagnostic.request_index orelse completed else count;
    if (cause != null and (failed_index < completed or failed_index >= count))
        return self.fail("host returned an invalid Typst batch failure index", .{});
    for (assignments[0..count], 0..) |assignment, index| {
        try prepareProducer(self, frame_index, function, assignment);
        if (index == failed_index) return failures.nativeFailure(self, cause.?, diagnostic.message);
        // A fatal batch can identify a request without returning earlier
        // results. Account for each intervening assignment in PC order,
        // but only completed requests have a value to validate and store.
        const result = if (index < completed) try validation.coerceExternal(self, values[index], text_result) else null;
        if (result) |text| self.registers.put(base + assignment.store.b, text);
        if (advanceText(self, frame_index, assignment.end) != assignment.end) return self.exhausted();
        const text = result orelse continue;
        if (assignment.store.op == .store_global) {
            self.globals[assignment.store.a] = text;
            self.initialized[assignment.store.a] = true;
        } else {
            self.registers.put(base + assignment.store.a, text);
        }
    }
    return true;
}

fn typstOrigin(self: *const Machine, module: u32, offset: usize) TypstOrigin {
    const name, const text = if (module < self.program.modules.len)
        .{ self.program.modules[module].name, self.program.modules[module].source_text }
    else
        .{ self.program.name, self.program.source_text };
    const position = std.zig.findLineColumn(text, @min(offset, text.len));
    return .{ .name = name, .line = position.line, .column = position.column };
}
