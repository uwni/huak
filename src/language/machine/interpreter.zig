//! Only indices survive re-entry. Diagnostics use the charged PC.
const numeric = @import("../numeric.zig");
const bytecode = @import("../bytecode.zig");
const Value = bytecode.Value;
const Machine = @import("../Machine.zig");
const View = @import("RegisterFile.zig").View;
const templates = @import("templates.zig");
const function_calls = @import("function_calls.zig");
const validation = @import("validation.zig");
const operands = @import("operands.zig");
const operators = @import("operators.zig");
const scalars = @import("scalars.zig");
const budget = @import("budget.zig");
const lists = @import("lists.zig");
const iteration = @import("iteration.zig");
const builtin_calls = @import("builtin_calls.zig");
const failures = @import("failures.zig");
const aggregates = @import("aggregates.zig");
const typst_requests = @import("typst_requests.zig");
const scheduling = @import("scheduling.zig");
const Error = Machine.Error;

pub fn run(self: *Machine, stop: ?*const bytecode.Task) Error!Value {
    var power: scalars.Power = .{};
    var leaf: @import("InlineCall.zig") = .{};
    var lookup: aggregates.Lookup = .{};
    dispatch: while (self.frames.items.len != 0) {
        const index = self.frames.items.len - 1;
        const id = self.frames.items[index].function;
        const function = &self.program.functions[id];
        const code = function.code;
        const base = self.frames.items[index].base;
        const tasks = if (stop == null and self.program.task_regions.len != 0 and (index == 0 or self.frames.items[index].destination == .module_init)) self.host.tasks else null;
        const boundary = if (index == 0) stop else null;
        const whole_function = boundary == null and tasks == null;
        var ip = self.frames.items[index].ip;
        errdefer if (self.frames.items.len == index + 1) {
            self.frames.items[index].ip = ip;
        };
        if (ip < code.len) self.cursor = .{ .instruction = .{ .function = id, .ip = ip } };
        // Control transfers reconsider task entries. Dynamic charges
        // only end the budget window.
        region: while (true) {
            if (boundary) |task| {
                if (ip < task.start or ip > task.end) return self.fail("invalid task region", .{});
            }
            if (ip >= code.len) return self.fail("function '{s}' has no return instruction", .{function.name});
            const stop_ip = if (tasks) |schedule|
                try @call(.never_inline, scheduling.offer, .{ self, schedule, index, id, ip }) orelse continue :dispatch
            else if (boundary) |task| @min(code.len, @as(usize, task.end) +| 1) else code.len;
            const frame = View.init(self, base, function);
            block: while (ip < stop_ip) {
                var limit = budget.limit(self, ip, stop_ip);
                if (limit == ip) {
                    const first = code[ip];
                    if (self.remaining() < first.fetchCost() + first.address.operationOffset()) {
                        self.selectInstruction(ip);
                        if (self.remaining() == 0) return self.exhausted();
                        ip += 1;
                        return budget.interrupt(frame, first);
                    }
                    limit += 1;
                }
                while (ip < limit) {
                    const ins = code[ip];
                    self.selectInstruction(ip);
                    ip += 1;
                    self.observeInstruction(.dispatch, self.steps);
                    self.steps += ins.fetchCost();
                    if (ins.mode != .tagged) {
                        if (!ins.mode.conversion()) {
                            if (try scalars.execute(frame, function, ins, &power, ip == limit)) {
                                ip = try target(self, code, ins.dst);
                                if (!whole_function) continue :region;
                                continue :block;
                            }
                            if (ins.hints.follow == .bind and ip < stop_ip) try follow(frame, function, ins, &ip, ip < limit);
                            continue;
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
                        inline .constant, .load_global, .load_local => |op| {
                            const source = comptime bytecode.Instruction.Source.fromOp(op).?;
                            const value = try operands.borrow(frame, source, ins.a);
                            if (ins.address.bind != .none) {
                                try operands.bind(frame, function, ins, value.*, ip == limit);
                                continue;
                            }
                            if (source != .local or ins.dst != ins.a) try frame.write(ins.dst, value.*);
                        },
                        .store_global => {
                            if (ins.a >= self.globals.len) return self.fail("invalid bytecode global index", .{});
                            if (self.program.readonly_globals[ins.a]) return self.fail("parameter '{s}' is read-only", .{self.program.global_names[ins.a]});
                            const value = try @call(.always_inline, validation.assign, .{ self, ins.mode, try frame.read(ins.b), self.program.global_types[ins.a] });
                            if (boundary) |task| {
                                if (ip - 1 != task.end) return self.fail("invalid task region", .{});
                                self.frames.items[index].ip = ip;
                                return value;
                            }
                            self.globals[ins.a] = value;
                            self.initialized[ins.a] = true;
                        },
                        .store_local => try operands.store(frame, function, ins),
                        .pop => _ = try frame.borrow(ins.b),
                        .duplicate => {
                            const value = try templates.materialize(self, try frame.read(ins.b));
                            try frame.writeMany(ins.dst, &.{ value, value });
                        },
                        .positive => try frame.write(ins.dst, try operators.positive(self, try frame.read(ins.b))),
                        .add, .subtract, .multiply, .divide, .remainder, .power, .negate, .field => {
                            const result = switch (ins.op) {
                                .field => blk: {
                                    try frame.output(ins.dst, 1);
                                    break :blk try aggregates.readField(self, ins, try frame.read(ins.dst));
                                },
                                .negate => blk: {
                                    try frame.output(ins.dst, 1);
                                    break :blk try operators.negate(self, try frame.read(ins.b));
                                },
                                else => blk: {
                                    const left = try frame.borrow(ins.a);
                                    const right = try frame.borrow(ins.b);
                                    try frame.output(ins.dst, 1);
                                    break :blk try operators.arithmetic(self, ins.op, left, right);
                                },
                            };
                            switch (result) {
                                .local => |value| frame.put(ins.dst, value),
                                .host => |value| {
                                    self.registers.put(base + ins.dst, value);
                                    continue :region;
                                },
                            }
                        },
                        .logical_not => {
                            const value = try validation.boolean(self, try frame.read(ins.b));
                            try frame.write(ins.dst, .{ .boolean = !value });
                        },
                        .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => {
                            const branch = ins.address.bind == .branch;
                            const equality = ins.op == .equal or ins.op == .not_equal;
                            const condition = if (equality) blk: {
                                if (!branch) try frame.output(ins.dst, 1);
                                const equal = try operators.valuesEqual(self, try frame.read(ins.a), try frame.read(ins.b));
                                break :blk if (ins.op == .equal) equal else !equal;
                            } else blk: {
                                const order = try operators.compare(self, try frame.read(ins.a), try frame.read(ins.b));
                                if (!branch) try frame.output(ins.dst, 1);
                                break :blk numeric.comparisonOp(ins.op).?.matches(order);
                            };
                            if (branch) {
                                try operands.next(self, true);
                                if (!condition) {
                                    ip = try target(self, code, ins.dst);
                                    if (!whole_function) continue :region;
                                    continue :block;
                                }
                            } else frame.put(ins.dst, .{ .boolean = condition });
                            if (equality) continue :block;
                        },
                        .jump, .jump_if_false => {
                            if (ins.op == .jump or !try validation.boolean(self, try frame.read(ins.b))) {
                                ip = try target(self, code, ins.a);
                                if (!whole_function) continue :region;
                                continue :block;
                            }
                        },
                        .iterate_init => {
                            const n = ins.arity() orelse return self.fail("invalid bytecode iteration mode", .{});
                            const args = try frame.inputs(ins.b, n.consumed);
                            const values = try iteration.iterateInit(self, args);
                            try frame.writeMany(ins.dst, &values);
                        },
                        .iterate_test, .iterate_advance => {
                            const entry: iteration.Entry = if (ins.op == .iterate_test)
                                try iteration.enter(frame, ins, function, if (boundary == null) stop_ip else 0)
                            else if (try iteration.advance(frame, ins)) .ready else .empty;
                            const more = entry != .empty;
                            if (more == (ins.op == .iterate_advance)) {
                                ip = try target(self, code, ins.a);
                                if (!whole_function) continue :region;
                            }
                            if (entry == .ready and ins.hints.follow != .none and whole_function) try follow(frame, function, ins, &ip, false);
                            continue :block;
                        },
                        .call, .call_builtin, .call_value, .bind_function => {
                            try frame.output(ins.dst, 1);
                            const destination = base + ins.dst;
                            const count = (@call(.always_inline, bytecode.Instruction.arity, .{ins}) orelse return frame.invalid()).consumed;
                            const args = try frame.inputs(ins.dst, count);
                            self.frames.items[index].ip = ip;
                            if (ins.op == .call) {
                                const end = base + function.frame_len;
                                // A self-call proves its target contains a call.
                                if (ins.a == id or !try leaf.attempt(self, ins, args, destination, end)) {
                                    try function_calls.direct(self, ins, destination, end);
                                } else if (ip < stop_ip) {
                                    self.cursor.instruction.function = id;
                                    continue :block;
                                }
                            } else {
                                const value = if (ins.op == .call_builtin)
                                    try builtin_calls.direct(self, ins.a, args)
                                else
                                    try function_calls.indirect(self, ins, destination, args[0]) orelse continue :dispatch;
                                self.registers.put(destination, value);
                            }
                            continue :dispatch;
                        },
                        .bind_arguments => try function_calls.bindArguments(self, ins.a, (try frame.writableInputs(ins)).values),
                        .bind_parameters => {
                            try function_calls.bindParameters(frame, function, ins);
                            continue :block;
                        },
                        .finish_result => {
                            if (ins.a >= self.program.bindings.len) return frame.invalid();
                            try frame.write(ins.dst, try validation.assign(self, .tagged, try frame.read(ins.b), self.program.bindings[ins.a].kind));
                        },
                        .return_value => {
                            if (boundary != null) return self.fail("invalid task return", .{});
                            const result = try @call(.always_inline, validation.assign, .{ self, ins.mode, try frame.read(ins.b), function.result });
                            const destination = self.frames.items[index].destination;
                            self.frames.items.len = index;
                            if (destination != .transfer) self.registers.release(base);
                            switch (destination) {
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
                            try frame.write(ins.dst, numeric.makeVector(3, xyz.*, self.inputs.numericInputs()) catch |err| return failures.numericFailure(self, err));
                        },
                        .make_vec2 => {
                            const x = try frame.read(ins.a);
                            const y = try frame.read(ins.b);
                            try frame.write(ins.dst, numeric.makeVector(2, .{ x, y }, self.inputs.numericInputs()) catch |err| return failures.numericFailure(self, err));
                        },
                        .make_list => try frame.write(ins.dst, try lists.literal(frame, ins)),
                        .make_dict => {
                            const n = ins.arity() orelse return self.fail("invalid bytecode dictionary size", .{});
                            try frame.write(ins.dst, try aggregates.makeDict(self, try frame.inputs(ins.b, n.consumed)));
                        },
                        .make_record => try frame.write(ins.dst, try aggregates.makeRecord(self, ins.a, try frame.inputs(ins.dst, ins.b))),
                        .list_append => try lists.appendList(self, try frame.read(ins.a), try frame.read(ins.b)),
                        .list_append_items => try lists.appendListItems(self, frame, ins),
                        .list_collect => try lists.collect(self, frame, ins),
                        .index => try frame.write(ins.dst, try aggregates.readIndex(self, try frame.read(ins.a), try frame.read(ins.b), &lookup)),
                        .set_index => {
                            const args = try frame.inputs(ins.b, 3);
                            try aggregates.setIndex(self, args[0], args[1], args[2]);
                        },
                        .slice => {
                            try lists.slice(self, ins, frame);
                            continue :block;
                        },
                        .set_field => {
                            const args = try frame.inputs(ins.dst, 2);
                            try aggregates.writeField(self, ins, args[0], args[1]);
                        },
                        .typst, .typst_module, .typst_metrics => {
                            try frame.output(ins.dst, 1);
                            self.frames.items[index].ip = ip;
                            // Tasks defer publication of their final store.
                            const batch_scope = if (boundary == null) function else null;
                            // Keep batch scratch off the native stack of ordinary invocations.
                            @call(.never_inline, typst_requests.execute, .{ self, ins, index, batch_scope, ip - 1, frame }) catch |err| {
                                ip = self.frames.items[index].ip;
                                return err;
                            };
                            continue :dispatch;
                        },
                        .halt => {
                            if (index != 0 or boundary != null or id != self.program.entry or self.frames.items[index].destination != .external)
                                return self.fail("halt is only valid in the script", .{});
                            if (self.module_states.len != 0) self.module_states[0] = 2;
                            self.frames.clearRetainingCapacity();
                            self.registers.release(base);
                            return .unit;
                        },
                    }
                }
            }
        }
    }
    return .unit;
}

inline fn target(self: *Machine, code: []const bytecode.Instruction, to: u32) Error!usize {
    if (to >= code.len) return self.fail("invalid bytecode jump destination", .{});
    return to;
}

/// Preserve both PCs and writes. Stale hints fall through to dispatch.
inline fn follow(frame: View, function: *const bytecode.Function, ins: bytecode.Instruction, ip: *usize, within_limit: bool) Error!void {
    const code = function.code;
    if (ip.* >= code.len) return;
    const next = code[ip.*];
    if (ins.follower(next) != ins.hints.follow) return;
    const vm = frame.machine;
    vm.selectInstruction(ip.*);
    if (within_limit) vm.steps += 1 else try vm.charge(1);
    vm.observeInstruction(.follow, vm.steps - 1);
    ip.* += 1;
    try operands.store(frame, function, next);
}

pub inline fn stringConstant(self: *Machine, index: u32) Error![]const u8 {
    if (index >= self.program.constants.len or self.program.constants[index] != .string) return self.fail("invalid bytecode string constant", .{});
    return self.program.constants[index].string;
}
