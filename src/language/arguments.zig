//! Borrowed parameter metadata and the binding of explicit arguments. Only
//! the caller decides how (or whether) a missing default may be evaluated.
const std = @import("std");
const bc = @import("bytecode.zig");
const builtin = @import("builtin.zig");
const Allocator = std.mem.Allocator;
const Label = ?[]const u8;

pub const Parameters = struct {
    names: []const []const u8,
    kinds: []const bc.Type,
    positional_count: usize,
    variadic: ?bc.Type = null,
    defaults: []const ?bc.Value = &.{},
    default_functions: []const ?u32 = &.{},
    native_minimum: ?usize = null,

    pub fn bytecode(f: bc.Function) Parameters {
        const fixed = f.fixedCount();
        return .{
            .names = f.parameter_names[0..fixed],
            .kinds = f.parameters[0..fixed],
            .positional_count = f.positionalCount(),
            .variadic = f.variadic,
            .defaults = f.defaults,
            .default_functions = f.default_functions,
        };
    }

    pub fn native(s: builtin.Signature) Parameters {
        return .{ .names = s.parameter_names, .kinds = s.args, .positional_count = s.positional_count, .variadic = s.variadic, .native_minimum = s.minimum };
    }

    pub fn init(program: *const bc.Program, target: bc.types.Function.Target) !Parameters {
        switch (target) {
            .bytecode => |index| {
                if (index >= program.functions.len) return error.InvalidFunction;
                const f = &program.functions[index];
                if (!f.hasValidPositionalCount()) return error.InvalidPositionalCount;
                if (f.parameter_names.len < f.fixedCount()) return error.InvalidParameterNames;
                return bytecode(f.*);
            },
            .native => |index| {
                const id = builtin.idAt(index) orelse return error.InvalidNativeFunction;
                return native(builtin.signature(id));
            },
        }
    }

    fn parameter(self: *const Parameters, slot: usize) ?bc.types.ParameterSlot {
        return bc.types.ParameterSlot.resolve(self.kinds, self.variadic, self.native_minimum, slot);
    }

    pub fn kind(self: Parameters, slot: usize) bc.Type {
        return self.parameter(slot).?.kind;
    }

    pub fn name(self: Parameters, slot: usize) Label {
        return if (slot < self.names.len) self.names[slot] else null;
    }

    pub const Default = union(enum) { constant: bc.Value, call: u32, omitted, required };

    pub fn missing(self: Parameters, i: usize) Default {
        if (i < self.default_functions.len) if (self.default_functions[i]) |callee| return .{ .call = callee };
        if (i < self.defaults.len) if (self.defaults[i]) |v| return .{ .constant = v };
        if (self.parameter(i)) |p| if (p.allows_omitted) return .omitted;
        return .required;
    }

    fn resolve(self: Parameters, start: usize, label: []const u8) error{ PositionalOnlyArgument, UnknownArgument }!usize {
        for (self.names[start..], start..) |n, i| if (std.mem.eql(u8, n, label)) return i;
        for (self.names[0..start]) |n| if (std.mem.eql(u8, n, label)) return error.PositionalOnlyArgument;
        return error.UnknownArgument;
    }
};

/// One slot per destination. The compiler needs only occupancy (void),
/// analysis can keep indices, and callers may hold values across register
/// storage growth. A new named argument may replace a prior binding once.
pub fn Binding(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Slot = union(enum) {
            empty,
            bound: T,
            supplied: T,

            pub fn value(slot: Slot) ?T {
                return switch (slot) {
                    .empty => null,
                    .bound, .supplied => |v| v,
                };
            }
        };

        params: Parameters,
        slots: []Slot,
        used: usize = 0,
        count: usize,
        positional: usize = 0,
        rest: usize,

        pub fn init(a: Allocator, params: Parameters, prior: []const Label, n: usize, labels: []const Label) !Self {
            if ((labels.len != 0 and labels.len != n) or params.positional_count > params.names.len) return error.InvalidArguments;
            var capacity = params.names.len;
            if (params.variadic != null) {
                for (prior) |label| if (label == null) {
                    capacity += 1;
                };
                if (labels.len == 0) {
                    capacity += n;
                } else for (labels) |label| if (label == null) {
                    capacity += 1;
                };
            }
            const slots = try a.alloc(Slot, capacity);
            @memset(slots, .empty);
            // Only fixed parameters have slots before any values are supplied.
            // A variadic minimum constrains invocation, including after .with().
            const fixed = params.names.len;
            const count = @min(fixed, params.native_minimum orelse fixed);
            return .{ .params = params, .slots = slots, .count = count, .rest = fixed };
        }

        fn put(self: *Self, slot: usize, value: Slot) void {
            if (self.slots[slot] == .empty) self.used += 1;
            self.count = @max(self.count, slot + 1);
            self.slots[slot] = value;
        }

        fn nextRest(self: *Self) !usize {
            if (self.rest >= self.slots.len) return error.TooManyArguments;
            self.rest += 1;
            return self.rest - 1;
        }

        /// .with stores the labels of positional as well as named slots.
        /// Only its variadic tail remains unlabelled.
        pub fn priorArgument(self: *Self, label: Label, value: T) !void {
            const slot = if (label) |l| try self.params.resolve(0, l) else self.nextRest() catch return error.InvalidArguments;
            if (self.slots[slot] != .empty) return error.InvalidArguments;
            self.put(slot, .{ .bound = value });
        }

        pub fn supply(self: *Self, label: Label, value: T) !usize {
            const end = self.params.positional_count;
            const slot = if (label) |l| try self.params.resolve(end, l) else blk: {
                while (self.positional < end and self.slots[self.positional] != .empty) self.positional += 1;
                if (self.positional == end) break :blk try self.nextRest();
                self.positional += 1;
                break :blk self.positional - 1;
            };
            if (self.slots[slot] == .supplied) return error.DuplicateArgument;
            self.put(slot, .{ .supplied = value });
            return slot;
        }

        pub fn order(a: Allocator, params: Parameters, prior: []const T, prior_names: []const Label, incoming: []const T, labels: []const Label) !Self {
            if (prior.len != prior_names.len) return error.InvalidArguments;
            var result = try init(a, params, prior_names, incoming.len, labels);
            errdefer a.free(result.slots);
            for (prior, prior_names) |value, label| try result.priorArgument(label, value);
            for (incoming, 0..) |value, i| _ = try result.supply(if (labels.len == 0) null else labels[i], value);
            return result;
        }
    };
}
