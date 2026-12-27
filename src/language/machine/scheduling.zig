//! Locate the next handoff in a script or module initializer. Each
//! invocation borrows the sorted plan and keeps its own program counter.
const std = @import("std");
const bc = @import("../bytecode.zig");
const Machine = @import("../Machine.zig");

const Location = struct {
    function: u32,
    ip: usize,

    fn order(key: Location, region: bc.TaskRegion) std.math.Order {
        const by_function = std.math.order(key.function, region.function);
        return if (by_function == .eq) std.math.order(key.ip, @as(usize, region.start)) else by_function;
    }
};

/// Null resumes dispatch with a new frame view after publication. A
/// declined offer executes the region in order, stopping at the next
/// possible entry. Even a malformed plan cannot extend or stall a block.
pub fn offer(vm: *Machine, tasks: Machine.Host.Tasks, index: usize, function: u32, ip: usize) Machine.Error!?usize {
    const code = vm.program.functions[function].code;
    const regions = vm.program.task_regions;
    const key: Location = .{ .function = function, .ip = ip };
    var i = std.sort.lowerBound(bc.TaskRegion, regions, key, Location.order);
    if (i == regions.len or regions[i].function != function) return code.len;
    const region = &regions[i];
    if (region.start == ip) {
        if (code[ip].mode == .tagged) {
            vm.frames.items[index].ip = ip;
            vm.cursor.instruction.ip = ip;
            const paid = vm.steps;
            const accepted = try tasks.dispatch(vm, region);
            if (vm.frames.items.len != index + 1 or vm.frames.items[index].function != function)
                return vm.fail("invalid task continuation", .{});
            const next = vm.frames.items[index].ip;
            if (accepted) {
                if (next != region.end or next <= ip or next > code.len or
                    vm.steps > vm.limits.instructions or vm.steps -| paid < next - ip)
                    return vm.fail("invalid task continuation", .{});
                return null;
            }
            if (next != ip or vm.steps != paid) return vm.fail("invalid task continuation", .{});
        }
        i += 1;
    }
    if (i == regions.len or regions[i].function != function or regions[i].start <= ip) return code.len;
    return @min(code.len, regions[i].start);
}
