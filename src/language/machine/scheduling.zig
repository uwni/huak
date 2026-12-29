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
        const entry = code[ip];
        if (entry.op != .finish_result and (entry.mode == .tagged or entry.address.operationOffset() == 2) and
            try handoff(vm, tasks, index, region, code.len)) return null;
        i += 1;
    }
    if (i == regions.len or regions[i].function != function or regions[i].start <= ip) return code.len;
    return @min(code.len, regions[i].start);
}

/// A successful hook may advance only the PC within the suspended frame.
/// Keep the entry by value across re-entry, including for diagnostics when
/// a hook returns a different frame or removes the caller.
fn handoff(vm: *Machine, tasks: Machine.Host.Tasks, index: usize, region: *const bc.TaskRegion, end: usize) Machine.Error!bool {
    vm.frames.items[index].ip = region.start;
    vm.selectInstruction(region.start);
    const caller = vm.frames.items[index];
    const site = vm.cursor;
    const paid = vm.steps;
    const outcome = tasks.dispatch(vm, region);
    try vm.checkFailure();
    const accepted = try outcome;
    var expected = caller;
    if (accepted) expected.ip = region.end;
    const progress = if (accepted)
        region.end > region.start and region.end <= end and
            (region.end == end or vm.program.functions[region.function].code[region.end].op != .finish_result) and
            vm.steps <= vm.limits.instructions and vm.steps -| paid >= region.minimumSteps(vm.program)
    else
        vm.steps == paid;
    vm.cursor = site;
    if (!progress or vm.frames.items.len != index + 1 or !std.meta.eql(expected, vm.frames.items[index])) {
        vm.steps = paid;
        if (vm.frames.items.len >= index and vm.frames.capacity > index) {
            vm.frames.items.len = index + 1;
            vm.frames.items[index] = caller;
        }
        return vm.fail("invalid task continuation", .{});
    }
    if (accepted) vm.selectInstruction(region.end - 1);
    return accepted;
}
