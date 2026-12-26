//! A frame-local dispatch loop. Calls, returns and re-entry only retain
//! indices. Source positions refer to the charged PC, not the resume PC.
const std = @import("std");
const numeric = @import("../numeric.zig");
const bytecode = @import("../bytecode.zig");
const Value = bytecode.Value;
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const templates = @import("templates.zig");
const function_calls = @import("function_calls.zig");
const validation = @import("validation.zig");
const operators = @import("operators.zig");
const lists = @import("lists.zig");
const iteration = @import("iteration.zig");
const builtin_calls = @import("builtin_calls.zig");
const failures = @import("failures.zig");
const aggregates = @import("aggregates.zig");
const typst_requests = @import("typst_requests.zig");
const Error = Machine.Error;

pub fn run(self: *Machine, stop: ?*const bytecode.Task) Error!Value {
    dispatch: while (self.frames.items.len != 0) {
        const index = self.frames.items.len - 1;
        const active = self.frames.items[index];
        const function = &self.program.functions[active.function];
        const code = function.code;
        const base = active.base;
        const tasks = if (stop == null and (index == 0 or active.destination == .module_init)) self.host.tasks else null;
        const boundary = if (index == 0) stop else null;
        var frame = View.init(self, base, function);
        var ip = active.ip;
        errdefer if (self.frames.items.len == index + 1) {
            self.frames.items[index].ip = ip;
        };
        while (true) {
            if (boundary) |task| {
                if (ip < task.start or ip > task.end) return self.fail("invalid task region", .{});
            }
            if (ip >= code.len) return self.fail("function '{s}' has no return instruction", .{function.name});
            const ins = code[ip];
            if (tasks) |schedule| {
                if (ins.mode == .tagged) if (taskRegion(self, active.function, ip)) |region| {
                    self.frames.items[index].ip = ip;
                    _ = try schedule.dispatch(self, region);
                    if (self.frames.items[index].ip != ip) continue :dispatch;
                    frame = View.init(self, base, function);
                };
            }
            self.cursor = .{ .instruction = .{ .function = active.function, .ip = ip } };
            try self.tick();
            ip += 1;
            if (ins.mode != .tagged) try checkMode(frame, ins);
            switch (ins.op) {
                .import_module => {
                    self.frames.items[index].ip = ip;
                    try function_calls.importModule(self, ins);
                    continue :dispatch;
                },
                .check_module => try function_calls.checkModule(self, ins),
                .constant => {
                    if (ins.a >= self.program.constants.len) return self.fail("invalid bytecode constant index", .{});
                    // Immutable templates can go directly to native readers.
                    const value = self.program.constants[ins.a];
                    if (value != .omitted) try validation.checkFiniteExternal(self, value);
                    try frame.write(ins.dst, value);
                },
                .load_global => {
                    if (ins.a >= self.globals.len) return self.fail("invalid bytecode global index", .{});
                    if (!self.initialized[ins.a]) return self.fail("variable '{s}' is used before initialization", .{self.program.global_names[ins.a]});
                    try frame.write(ins.dst, self.globals[ins.a]);
                },
                .store_global => {
                    if (ins.a >= self.globals.len) return self.fail("invalid bytecode global index", .{});
                    if (self.program.readonly_globals[ins.a]) return self.fail("parameter '{s}' is read-only", .{self.program.global_names[ins.a]});
                    const value = try validation.coerce(self, try templates.materialize(self, try frame.read(ins.b)), self.program.global_types[ins.a]);
                    if (boundary) |task| {
                        if (ip - 1 != task.end) return self.fail("invalid task region", .{});
                        self.frames.items[index].ip = ip;
                        return value;
                    }
                    self.globals[ins.a] = value;
                    self.initialized[ins.a] = true;
                },
                .load_local => {
                    if (ins.a >= function.local_types.len) return self.fail("invalid bytecode local index", .{});
                    if (!frame.defined[ins.a]) return self.fail("local variable is used before initialization", .{});
                    if (ins.dst != ins.a) try frame.write(ins.dst, frame.values[ins.a]);
                },
                .store_local => {
                    if (ins.a >= function.local_types.len) return self.fail("invalid bytecode local index", .{});
                    frame.put(ins.a, try validation.coerce(self, try templates.materialize(self, try frame.read(ins.b)), function.local_types[ins.a]));
                },
                .pop => _ = try frame.read(ins.b),
                .duplicate => {
                    const value = try templates.materialize(self, try frame.read(ins.b));
                    try frame.writeMany(ins.dst, &.{ value, value });
                },
                .add, .subtract, .multiply, .divide, .remainder, .power => {
                    const left = try frame.read(ins.a);
                    const right = try frame.read(ins.b);
                    try frame.output(ins.dst, 1);
                    const value = try operators.arithmetic(self, ins.op, left, right);
                    if (left == .handle or right == .handle) frame = View.init(self, base, function);
                    frame.put(ins.dst, value);
                },
                .positive => try frame.write(ins.dst, try operators.positive(self, try frame.read(ins.b))),
                .negate => {
                    try frame.output(ins.dst, 1);
                    const value = try operators.negate(self, try frame.read(ins.b));
                    frame = View.init(self, base, function);
                    frame.put(ins.dst, value);
                },
                .logical_not => {
                    const value = try validation.boolean(self, try frame.read(ins.b));
                    try frame.write(ins.dst, .{ .boolean = !value });
                },
                .equal, .not_equal => {
                    try frame.output(ins.dst, 1);
                    const equal = try operators.valuesEqual(self, try frame.read(ins.a), try frame.read(ins.b));
                    frame.put(ins.dst, .{ .boolean = if (ins.op == .equal) equal else !equal });
                },
                .less, .less_equal, .greater, .greater_equal => {
                    const order = try operators.compare(self, try frame.read(ins.a), try frame.read(ins.b));
                    try frame.write(ins.dst, .{ .boolean = numeric.comparisonOp(ins.op).?.matches(order) });
                },
                .jump, .jump_if_false => {
                    if (ins.op == .jump or !try validation.boolean(self, try frame.read(ins.b))) {
                        if (ins.a >= code.len) return self.fail("invalid bytecode jump destination", .{});
                        ip = ins.a;
                    }
                },
                .iterate_init => {
                    if (ins.a > 1) return self.fail("invalid bytecode iteration mode", .{});
                    const args = try frame.inputs(ins.b, ins.arity().?.consumed);
                    const values = try iteration.iterateInit(self, args);
                    try frame.writeMany(ins.dst, &values);
                },
                .iterate_test, .iterate_advance => {
                    const args = (try frame.inputs(ins.b, 3))[0..3];
                    const pair = if (ins.op == .iterate_test) try iteration.iterateTest(self, args) else try iteration.iterateAdvance(self, args);
                    try frame.writeMany(ins.dst, &pair);
                },
                .call, .call_builtin, .call_value, .bind_function => {
                    try frame.output(ins.dst, 1);
                    const destination = base + ins.dst;
                    const count = (ins.arity() orelse return frame.invalid()).consumed;
                    const args = try frame.inputs(ins.dst, count);
                    self.frames.items[index].ip = ip;
                    if (ins.op == .call) {
                        try function_calls.enter(self, ins.a, .{ .window = .{ .base = destination, .count = count } }, .{ .register = destination });
                    } else {
                        const value = if (ins.op == .call_builtin)
                            try builtin_calls.callBuiltin(self, ins.a, args)
                        else
                            try function_calls.indirect(self, ins, destination, args[0]) orelse continue :dispatch;
                        self.registers.put(destination, value);
                    }
                    continue :dispatch;
                },
                .bind_arguments => {
                    try frame.output(ins.dst, ins.b);
                    try function_calls.bindArguments(self, ins.a, try frame.inputs(ins.dst, ins.b));
                },
                .return_value => {
                    if (boundary != null) return self.fail("invalid task return", .{});
                    const result = try validation.coerce(self, try templates.materialize(self, try frame.read(ins.b)), function.result);
                    self.frames.items.len = index;
                    self.registers.release(base);
                    switch (active.destination) {
                        .external => return result,
                        .register => |slot| self.registers.put(slot, result),
                        .module_init => |module| self.module_states[module] = 2,
                        .default => {
                            self.cursor = active.call_site;
                            try function_calls.resumeDefault(self, result);
                        },
                    }
                    continue :dispatch;
                },
                .make_vec3 => {
                    const xyz = (try frame.inputs(ins.b, 3))[0..3];
                    try frame.write(ins.dst, numeric.makeVector(3, xyz.*) catch |err| return failures.numericFailure(self, err));
                },
                .make_vec2 => {
                    const x = try frame.read(ins.a);
                    const y = try frame.read(ins.b);
                    try frame.write(ins.dst, numeric.makeVec2(x, y) catch |err| return failures.numericFailure(self, err));
                },
                .make_list => try frame.write(ins.dst, try lists.literal(self, try frame.inputs(ins.b, ins.a))),
                .make_dict => {
                    const n = ins.arity() orelse return self.fail("invalid bytecode dictionary size", .{});
                    try frame.write(ins.dst, try aggregates.makeDict(self, try frame.inputs(ins.b, n.consumed)));
                },
                .make_record => try frame.write(ins.dst, try aggregates.makeRecord(self, ins.a, try frame.inputs(ins.dst, ins.b))),
                .list_append => try lists.appendList(self, try frame.read(ins.a), try frame.read(ins.b)),
                .list_append_items => try lists.appendListItems(self, frame, ins),
                .index => try frame.write(ins.dst, try aggregates.readIndex(self, try frame.read(ins.a), try frame.read(ins.b))),
                .set_index => {
                    const args = try frame.inputs(ins.b, 3);
                    try aggregates.setIndex(self, args[0], args[1], args[2]);
                },
                .slice => try lists.slice(self, ins, frame),
                .field => {
                    try frame.output(ins.dst, 1);
                    const value = try aggregates.readField(self, ins, try frame.read(ins.dst));
                    frame = View.init(self, base, function);
                    frame.put(ins.dst, value);
                },
                .set_field => {
                    const args = try frame.inputs(ins.dst, 2);
                    try aggregates.writeField(self, ins, args[0], args[1]);
                },
                .typst, .typst_module, .typst_metrics => {
                    try frame.output(ins.dst, 1);
                    self.frames.items[index].ip = ip;
                    // A batch owns complete assignments. A task's terminal
                    // store must instead return a value for deferred publication.
                    const batch_scope = if (boundary == null) function else null;
                    typst_requests.execute(self, ins, index, batch_scope, ip - 1, frame) catch |err| {
                        ip = self.frames.items[index].ip;
                        return err;
                    };
                    continue :dispatch;
                },
                .halt => {
                    if (index != 0 or boundary != null or active.function != self.program.entry or active.destination != .external)
                        return self.fail("halt is only valid in the script", .{});
                    if (self.module_states.len != 0) self.module_states[0] = 2;
                    self.frames.clearRetainingCapacity();
                    self.registers.release(base);
                    return .unit;
                },
            }
        }
    }
    return .unit;
}

/// The compiler currently emits tagged operations. A typed instruction in
/// external bytecode has to prove its operands as well as its opcode.
fn checkMode(frame: View, ins: bytecode.Instruction) Error!void {
    const regs = ins.registers(@intCast(frame.values.len)) catch return frame.machine.fail("invalid bytecode instruction mode or operands", .{});
    const tag: std.meta.Tag(Value) = if (ins.mode == .int) .int else .number;
    switch (regs.reads) {
        .pair => |pair| for (pair) |slot| {
            if (try frame.read(slot) != tag) return frame.machine.fail("invalid bytecode numeric input", .{});
        },
        .window => |w| for (try frame.inputs(w.base, w.len)) |value| {
            if (value != tag) return frame.machine.fail("invalid bytecode numeric input", .{});
        },
    }
}

fn taskRegion(self: *const Machine, function: u32, ip: usize) ?*const bytecode.TaskRegion {
    // The compiler emits regions ordered by function and starting offset.
    const Location = struct {
        function: u32,
        ip: usize,

        fn order(key: @This(), region: bytecode.TaskRegion) std.math.Order {
            const by_function = std.math.order(key.function, region.function);
            return if (by_function == .eq) std.math.order(key.ip, @as(usize, region.start)) else by_function;
        }
    };
    const index = std.sort.binarySearch(bytecode.TaskRegion, self.program.task_regions, Location{ .function = function, .ip = ip }, Location.order) orelse return null;
    return &self.program.task_regions[index];
}

pub fn stringConstant(self: *Machine, index: u32) Error![]const u8 {
    if (index >= self.program.constants.len or self.program.constants[index] != .string) return self.fail("invalid bytecode string constant", .{});
    return self.program.constants[index].string;
}
