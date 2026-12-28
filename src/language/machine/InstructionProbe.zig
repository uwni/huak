//! The profiler distinguishes fetched instructions from a fused region's
//! logical events. Neither the callback nor its argument survives in a
//! build without VM profiling.
const enabled = @import("build_options").profile_vm;
const Machine = @import("../Machine.zig");
const Probe = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const Kind = enum { dispatch, follow, absorbed };
pub const VTable = struct {
    visit: *const fn (*anyopaque, u32, usize, Kind, u64) void,
};

pub inline fn observe(vm: *const Machine, id: u32, pc: usize, kind: Kind, before: u64) void {
    if (enabled) {
        if (vm.instruction_probe) |probe| probe.vtable.visit(probe.ptr, id, pc, kind, before);
    }
}

pub inline fn absorbed(vm: *const Machine, id: u32, pc: usize, before: u64) void {
    observe(vm, id, pc, .absorbed, before);
}
