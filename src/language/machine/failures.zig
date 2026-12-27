//! Runtime diagnostics: the script call trace, and host and numeric errors.
const Machine = @import("../Machine.zig");
const Error = Machine.Error;
const RuntimeDiagnostic = Machine.RuntimeDiagnostic;
const TraceEntry = Machine.TraceEntry;
const Value = @import("../bytecode.zig").Value;

pub fn numericFailure(self: *Machine, err: anyerror) Error {
    return switch (err) {
        error.DivisionByZero => self.fail("division by zero", .{}),
        error.Overflow => self.fail("integer overflow", .{}),
        error.DimensionMismatch => self.fail("incompatible quantity dimensions", .{}),
        error.DimensionOverflow => self.fail("quantity dimension exponent overflow", .{}),
        error.InvalidPower => self.fail("quantity power requires compatible integer dimensions", .{}),
        error.TypeMismatch => self.fail("operator requires compatible numeric or vector operands", .{}),
        else => self.fail("arithmetic produced a non-finite value", .{}),
    };
}

/// Accept a host value for validation only if every nested script
/// succeeded. Batches and task hooks check before publishing any work.
pub inline fn nativeValue(self: *Machine, outcome: anyerror!Value) Error!Value {
    const value = outcome catch |err| return nativeFailure(self, err, null);
    try self.checkFailure();
    return value;
}

/// A reentrant script may already have recorded the original failure.
/// Only a new native failure owns a batch detail or the host's last error.
pub fn nativeFailure(self: *Machine, err: anyerror, detail: ?[]const u8) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (self.failure != null) return error.RuntimeFailed;
    const failure_error = self.fail("native operation failed: {s}", .{@errorName(err)});
    if (failure_error == error.OutOfMemory) return error.OutOfMemory;
    // Record the failure before calling back for the host diagnostic.
    const message = detail orelse self.host.errorMessage();
    if (self.failure) |*failure| failure.native_message = self.arena.allocator().dupe(u8, message) catch return error.OutOfMemory;
    return error.RuntimeFailed;
}

pub fn captureTrace(self: *Machine, failure: *RuntimeDiagnostic, origin: u32) error{OutOfMemory}!void {
    if (origin < self.program.modules.len) {
        const module_ = self.program.modules[origin];
        failure.diagnostic.setSource(module_.name, module_.source_text);
    }
    const trace = try self.arena.allocator().alloc(TraceEntry, self.frames.items.len);
    if (trace.len != 0) {
        const top = self.frames.items[trace.len - 1];
        trace[0] = .{ .function = self.program.functions[top.function].name, .module = origin, .span = failure.diagnostic.span };
        captureAncestors(self, trace[1..]);
    }
    failure.trace = trace;
}

/// A caller's saved PC is the continuation of the call or import. Only a
/// failing execution needs its source map. An isolated worker supplies its
/// own top frame and borrows the same suspended chain on the coordinator.
pub fn captureAncestors(self: *const Machine, trace: []TraceEntry) void {
    for (trace, 0..) |*entry, index| {
        const frame = self.frames.items[trace.len - 1 - index];
        const function = &self.program.functions[frame.function];
        const site = function.location(frame.ip -| 1);
        entry.* = .{ .function = function.name, .module = site.module, .span = site.span };
    }
}
