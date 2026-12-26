//! Check only candidate blobs from the index, never unstaged file contents.
const std = @import("std");
const budget = @import("source_size.zig");

pub fn main(init: std.process.Init) !void {
    const paths = try init.minimal.args.toSlice(init.arena.allocator());
    var refused = false;
    for (paths[1..]) |path| {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const index = try a.print(":{s}", .{path});
        const result = try std.process.run(a, init.io, .{
            .argv = &.{ "git", "cat-file", "blob", index },
            .stdout_limit = .unlimited,
        });
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("Commit refused: cannot read staged file {s}.\n{s}", .{ path, result.stderr });
            return error.StagedBlobUnavailable;
        }
        const size = budget.count(path, try a.dupeSentinel(u8, result.stdout, 0));
        if (size <= budget.limit) continue;
        if (!refused) std.debug.print("Commit refused: more than {d} bytes of code (about 5,000 tokens), excluding comments:\n", .{budget.limit});
        refused = true;
        std.debug.print("  {s}: {d} code bytes out of {d} bytes\n", .{ path, size, result.stdout.len });
    }
    if (refused) {
        std.debug.print("Split each file by what it does, then commit again.\n", .{});
        std.process.exit(1);
    }
}
