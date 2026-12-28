//! Check the profiling boundary between a paid return and its declaration.
const std = @import("std");
const l = @import("huak").language;
const t = std.testing;

pub fn check(comptime Profile: type) !void {
    const input =
        \\fn id(v:any)->any; v; end
        \\expand_block take(i:int, rest:float...)->float; ...; id(rest[i]); end
        \\answer:=take(0,2) do end
    ;
    var diagnostic: ?l.compiler.Diagnostic = null;
    var p = try l.compiler.compile(t.allocator, input, "binding", .{}, &diagnostic);
    defer p.deinit();
    var limit: u64 = std.math.maxInt(u64);
    for ([_]bool{ true, false }) |complete| {
        var profile = try Profile.init(p.arena.allocator(), &p);
        var vm = try l.Machine.init(t.allocator, &p, .{}, .{ .instructions = limit });
        defer vm.deinit();
        vm.instruction_probe = .{ .ptr = &profile, .vtable = &.{ .visit = Profile.visit } };
        if (complete) {
            _ = try vm.execute(&.{});
            _ = try profile.finish(&vm, 0);
            // Only the global store and halt follow the result.
            limit = vm.steps - 2;
            for (profile.functions[p.entry].pcs) |row| switch (row.op) {
                .bind_parameters => try t.expectEqual(4, row.work.vm_steps),
                .finish_result => try t.expectEqual(0, row.work.vm_steps),
                else => {},
            };
        } else {
            try t.expectError(error.RuntimeFailed, vm.execute(&.{}));
            try t.expectEqual(null, profile.failure);
            const last = profile.previous.?;
            try t.expectEqual(limit, last.before);
            try t.expectEqual(l.bytecode.Op.finish_result, p.functions[last.function].code[last.pc].op);
        }
    }
}
