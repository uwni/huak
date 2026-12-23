const std = @import("std");
const t = std.testing;
const compiler = @import("../../compiler.zig");
const Machine = @import("../../Machine.zig");
const Runtime = @import("../../Runtime.zig");

pub fn withVm(source: []const u8, optimize: bool, context: anytype, comptime verify: anytype) !void {
    var diagnostic: ?compiler.Diagnostic = null;
    var program = compiler.compile(t.allocator, source, "symbolic.huak", .{ .optimize = optimize }, &diagnostic) catch |err| {
        if (diagnostic) |d| std.debug.print("{s}\n", .{d.text()});
        return err;
    };
    defer program.deinit();
    var unused_library: @import("libtypst").Library = undefined;
    var rt = try Runtime.init(t.allocator, t.allocator, &unused_library, .{});
    defer rt.deinit();
    var vm = try Machine.init(t.allocator, &program, rt.host(), .{});
    defer vm.deinit();
    _ = try vm.execute(&.{});
    try verify(context, &rt, &vm);
}
