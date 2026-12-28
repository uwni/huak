//! Each generated body owns its immediates and references to other generated
//! bodies until a caller requires executable code. Publish each dependency
//! once at its first use, across default expressions and module boundaries.
const std = @import("std");
const bc = @import("../bytecode.zig");
const Compiler = @import("Compiler.zig");
const Specialization = @import("specialize.zig").Specialization;
const declarations = @import("declarations.zig");
const arguments = @import("../arguments.zig");
const Span = @import("../source.zig").Span;
const Pool = @This();

const Entry = struct { pc: u32, item: Item };
entries: std.ArrayList(Entry) = .empty,

pub const Item = union(enum) {
    /// Immutable payload already owned by the program.
    constant: bc.Value,
    /// Payload borrowed from syntax until this body is selected.
    literal: bc.Value,
    names: []const ?[]const u8,
    binding: []const u32,
    declaration: bc.Binding,
    call: *Specialization,
    function: *Specialization,
    default: struct { callee: *Specialization, slot: u32 },

    pub fn publish(item: Item, compiler: *Compiler, span: Span) anyerror!u32 {
        const memory = compiler.allocator;
        switch (item) {
            .constant => |value| return compiler.addConstant(value, span),
            .literal => |value| return compiler.addConstant(try retain(memory, value), span),
            .call => |callee| return callee.publish(compiler),
            .function => |callee| return compiler.addConstant(.{ .function = .{ .bytecode = try callee.publish(compiler) } }, span),
            .default => |arg| {
                const callee = declarations.descriptor(compiler, try arg.callee.publish(compiler));
                return switch (arguments.Parameters.bytecode(callee).missing(arg.slot)) {
                    .call => |index| index,
                    .constant => |value| compiler.addConstant(value, span),
                    .required, .omitted => unreachable,
                };
            },
            .names => |names| {
                try compiler.build.argument_names.append(memory, try memory.dupe(?[]const u8, names));
                return compiler.narrow(compiler.build.argument_names.items.len, span);
            },
            .declaration => |decl| {
                const index = try compiler.narrow(compiler.build.bindings.items.len, span);
                try compiler.build.bindings.append(memory, decl);
                return index;
            },
            .binding => |slots| {
                const index = try compiler.narrow(compiler.build.argument_bindings.items.len, span);
                const count = try compiler.narrow(slots.len, span);
                try compiler.build.argument_bindings.append(memory, .{ .slots = try memory.dupe(u32, slots), .parameter_count = count });
                return index;
            },
        }
    }
};

pub fn reserve(self: *Pool, compiler: *Compiler, pc: usize, item: Item, span: Span) !void {
    try self.entries.append(compiler.build.syntax_allocator, .{ .pc = try compiler.narrow(pc, span), .item = item });
}

pub fn publish(self: Pool, compiler: *Compiler, code: []bc.Instruction, locations: []const bc.Location) !void {
    for (self.entries.items) |entry| {
        code[entry.pc].a = try entry.item.publish(compiler, locations[entry.pc].span);
    }
}

/// Compiler literal trees have no aliases or cycles. Copy only the immutable
/// payloads that escape the syntax arena, without evaluating them again.
pub fn retain(memory: std.mem.Allocator, value: bc.Value) std.mem.Allocator.Error!bc.Value {
    switch (value) {
        .string => |s| return .{ .string = try memory.dupe(u8, s) },
        .list => |items| {
            const values = try memory.alloc(bc.Value, items.len());
            for (values, 0..) |*v, i| v.* = try retain(memory, items.get(i));
            return bc.types.listView(values);
        },
        .dict => |dict| {
            const copy = try memory.create(bc.types.Dict);
            copy.* = .{};
            try copy.entries.ensureTotalCapacity(memory, dict.entries.count());
            for (dict.entries.keys(), dict.entries.values()) |key, v| {
                copy.entries.putAssumeCapacityNoClobber(try memory.dupe(u8, key), try retain(memory, v));
            }
            return .{ .dict = copy };
        },
        else => return value,
    }
}
