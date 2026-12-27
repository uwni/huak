//! A frame-local dispatch loop. Calls, returns and re-entry only retain
//! indices. Source positions refer to the charged PC, not the resume PC.
const numeric = @import("../numeric.zig");
const bytecode = @import("../bytecode.zig");
const Value = bytecode.Value;
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const templates = @import("templates.zig");
const function_calls = @import("function_calls.zig");
const validation = @import("validation.zig");
const operators = @import("operators.zig");
const scalars = @import("scalars.zig");
const lists = @import("lists.zig");
const iteration = @import("iteration.zig");
const builtin_calls = @import("builtin_calls.zig");
const builtin = @import("../builtin.zig");
const failures = @import("failures.zig");
const aggregates = @import("aggregates.zig");
const typst_requests = @import("typst_requests.zig");
const scheduling = @import("scheduling.zig");
const Error = Machine.Error;

pub fn run(self: *Machine, stop: ?*const bytecode.Task) Error!Value {
    var power: scalars.Power = .{};
    dispatch: while (self.frames.items.len != 0) {
        const index = self.frames.items.len - 1;
        const active = self.frames.items[index];
        const function = &self.program.functions[active.function];
        const code = function.code;
        const base = active.base;
        const tasks = if (stop == null and (index == 0 or active.destination == .module_init) and self.program.task_regions.len != 0) self.host.tasks else null;
        const boundary = if (index == 0) stop else null;
        const can_follow = boundary == null and tasks == null;
        var frame = View.init(self, base, function);
        var ip = active.ip;
        errdefer if (self.frames.items.len == index + 1) {
            self.frames.items[index].ip = ip;
        };
        if (ip < code.len) self.cursor = .{ .instruction = .{ .function = active.function, .ip = ip } };
        block: while (true) {
            if (boundary) |task| {
                if (ip < task.start or ip > task.end) return self.fail("invalid task region", .{});
            }
            if (ip >= code.len) return self.fail("function '{s}' has no return instruction", .{function.name});
            var stop_ip = code.len;
            if (boundary) |task| stop_ip = @min(stop_ip, @as(usize, task.end) +| 1);
            if (tasks) |schedule| {
                stop_ip = try scheduling.offer(self, schedule, index, active.function, ip) orelse continue :dispatch;
                frame = View.init(self, base, function);
            }
            // Until an actual branch, extra charge or re-entry, each
            // consecutive PC costs exactly one step. Clip before narrowing
            // to usize. A short budget executes just the affordable prefix.
            const limit = ip + @min(stop_ip - ip, self.remaining());
            while (ip < limit) {
                const ins = code[ip];
                self.cursor.instruction.ip = ip;
                ip += 1;
                self.steps += 1;
                self.observeInstruction(.dispatch);
                if (ins.mode != .tagged) {
                    if (!ins.mode.conversion()) {
                        try scalars.execute(frame, ins, &power);
                        if (ins.follow != .branch and ins.op.info().extra == .none) {
                            if (ins.follow == .bind and ip < limit) try follow(frame, function, ins, &ip, true);
                            continue;
                        }
                        if (ins.follow != .none and can_follow) try follow(frame, function, ins, &ip, false);
                        continue :block;
                    }
                    if (!ins.mode.accepts(ins.op)) return self.fail("invalid bytecode instruction mode or operands", .{});
                }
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
                        switch (value) {
                            .omitted, .int, .boolean, .none, .unit, .string => {},
                            .number, .quantity, .vec2, .vec3 => try validation.checkFiniteLeaf(self, value),
                            else => try validation.checkFiniteExternal(self, value),
                        }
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
                        const value = try validation.assign(self, ins.mode, try frame.read(ins.b), self.program.global_types[ins.a]);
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
                        if (frame.status[ins.a] != .value) return self.fail("local variable is used before initialization", .{});
                        if (ins.dst != ins.a) try frame.write(ins.dst, frame.values[ins.a]);
                    },
                    .store_local => try storeLocal(frame, function, ins),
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
                        if (left == .handle or right == .handle) {
                            frame = View.init(self, base, function);
                            frame.put(ins.dst, value);
                            continue :block;
                        }
                        frame.put(ins.dst, value);
                    },
                    .positive => try frame.write(ins.dst, try operators.positive(self, try frame.read(ins.b))),
                    .negate => {
                        try frame.output(ins.dst, 1);
                        const value = try operators.negate(self, try frame.read(ins.b));
                        frame = View.init(self, base, function);
                        frame.put(ins.dst, value);
                        continue :block;
                    },
                    .logical_not => {
                        const value = try validation.boolean(self, try frame.read(ins.b));
                        try frame.write(ins.dst, .{ .boolean = !value });
                    },
                    .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => {
                        if (ins.op == .equal or ins.op == .not_equal) {
                            try frame.output(ins.dst, 1);
                            const equal = try operators.valuesEqual(self, try frame.read(ins.a), try frame.read(ins.b));
                            frame.put(ins.dst, .{ .boolean = if (ins.op == .equal) equal else !equal });
                        } else {
                            const order = try operators.compare(self, try frame.read(ins.a), try frame.read(ins.b));
                            try frame.write(ins.dst, .{ .boolean = numeric.comparisonOp(ins.op).?.matches(order) });
                        }
                        if (ins.follow != .none and can_follow) try follow(frame, function, ins, &ip, false);
                        continue :block;
                    },
                    .jump, .jump_if_false => {
                        if (ins.op == .jump or !try validation.boolean(self, try frame.read(ins.b))) ip = try target(self, code, ins);
                        continue :block;
                    },
                    .iterate_init => {
                        if (ins.a > 1) return self.fail("invalid bytecode iteration mode", .{});
                        const args = try frame.inputs(ins.b, ins.arity().?.consumed);
                        const values = try iteration.iterateInit(self, args);
                        try frame.writeMany(ins.dst, &values);
                    },
                    .iterate_test, .iterate_advance => {
                        const more = if (ins.op == .iterate_test) try iteration.enter(frame, ins, function.local_types) else try iteration.advance(frame, ins);
                        if (more == (ins.op == .iterate_advance)) ip = try target(self, code, ins);
                        if (more and ins.follow != .none and can_follow) try follow(frame, function, ins, &ip, false);
                        continue :block;
                    },
                    .call, .call_builtin, .call_value, .bind_function => {
                        try frame.output(ins.dst, 1);
                        const destination = base + ins.dst;
                        const count = (@call(.always_inline, bytecode.Instruction.arity, .{ins}) orelse return frame.invalid()).consumed;
                        const args = try frame.inputs(ins.dst, count);
                        self.frames.items[index].ip = ip;
                        if (ins.op == .call) {
                            const result: Machine.Return = if (ins.transfer) .{ .transfer = base + function.frame_len } else .{ .register = destination };
                            try function_calls.enter(self, ins.a, .{ .window = .{ .base = destination, .count = count } }, result);
                        } else {
                            const value = if (ins.op == .call_builtin)
                                try builtin_calls.callBuiltin(self, builtin.idAt(ins.a) orelse return self.fail("invalid bytecode builtin", .{}), args)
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
                        const result = try validation.assign(self, ins.mode, try frame.read(ins.b), function.result);
                        self.frames.items.len = index;
                        if (active.destination != .transfer) self.registers.release(base);
                        switch (active.destination) {
                            .external => return result,
                            .register => |slot| self.registers.put(slot, result),
                            .transfer => |end| {
                                self.registers.restore(base + 1, end);
                                self.registers.put(base, result);
                            },
                            .module_init => |module| self.module_states[module] = 2,
                            .default => try function_calls.resumeDefault(self, result),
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
                    .list_collect => try lists.collect(self, frame, ins),
                    .index => try frame.write(ins.dst, try aggregates.readIndex(self, try frame.read(ins.a), try frame.read(ins.b))),
                    .set_index => {
                        const args = try frame.inputs(ins.b, 3);
                        try aggregates.setIndex(self, args[0], args[1], args[2]);
                    },
                    .slice => {
                        try lists.slice(self, ins, frame);
                        continue :block;
                    },
                    .field => {
                        try frame.output(ins.dst, 1);
                        const value = try aggregates.readField(self, ins, try frame.read(ins.dst));
                        frame = View.init(self, base, function);
                        frame.put(ins.dst, value);
                        continue :block;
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
            if (ip < stop_ip) {
                self.cursor.instruction.ip = ip;
                return self.exhausted();
            }
        }
    }
    return .unit;
}

inline fn target(self: *Machine, code: []const bytecode.Instruction, ins: bytecode.Instruction) Error!usize {
    if (ins.a >= code.len) return self.fail("invalid bytecode jump destination", .{});
    return ins.a;
}

inline fn storeLocal(frame: View, function: *const bytecode.Function, ins: bytecode.Instruction) Error!void {
    if (ins.a >= frame.locals) return frame.machine.fail("invalid bytecode local index", .{});
    frame.put(ins.a, try validation.assign(frame.machine, ins.mode, try frame.read(ins.b), function.local_types[ins.a]));
}

/// Keep both writes and both PCs. A stale hint or a task boundary simply
/// returns control to the normal dispatch of the successor.
inline fn follow(frame: View, function: *const bytecode.Function, ins: bytecode.Instruction, ip: *usize, comptime within_limit: bool) Error!void {
    const code = function.code;
    if (ip.* >= code.len) return;
    const next = code[ip.*];
    if (ins.follower(next) != ins.follow) return;
    const vm = frame.machine;
    vm.cursor.instruction.ip = ip.*;
    if (within_limit) vm.steps += 1 else try vm.charge(1);
    vm.observeInstruction(.follow);
    ip.* += 1;
    switch (ins.follow) {
        .branch => if (!frame.values[ins.dst].boolean) {
            ip.* = try target(vm, code, next);
        },
        .bind => try storeLocal(frame, function, next),
        .none => unreachable,
    }
}

pub inline fn stringConstant(self: *Machine, index: u32) Error![]const u8 {
    if (index >= self.program.constants.len or self.program.constants[index] != .string) return self.fail("invalid bytecode string constant", .{});
    return self.program.constants[index].string;
}
