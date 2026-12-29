//! The first error ends execution. Its diagnostic belongs to the VM even
//! when synchronous callbacks or worker tasks unwind before the caller.
const std = @import("std");
const Machine = @import("../Machine.zig");
const Error = Machine.Error;
const source = @import("../source.zig");
const Value = @import("../bytecode.zig").Value;

pub const TraceEntry = struct { function: []const u8, span: source.Span, module: u32 = 0 };
pub const RuntimeDiagnostic = struct {
    diagnostic: source.Diagnostic,
    native_message: []const u8 = "",
    /// Innermost first. A failed worker trace allocation can leave only
    /// the enclosing frames captured later by the coordinator.
    trace: []const TraceEntry = &.{},
    /// Record both parts of the origin before allocating a trace. Recursion
    /// can revisit the same event, and a native operation may evaluate an
    /// independent event without entering another frame.
    site: Machine.Cursor = .initial,
    frame_depth: usize = 0,

    pub fn text(self: *const RuntimeDiagnostic) []const u8 {
        return self.diagnostic.text();
    }
};

/// An execution entry can fail before there is a diagnostic or even a
/// bytecode frame. Remember that error before control returns to the host.
pub fn record(self: *Machine, cause: Error) Error {
    if (self.failure_cause) |first| return first;
    self.failure_cause = cause;
    return cause;
}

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

/// Accept a host value for validation only if every nested script succeeded.
pub inline fn nativeValue(self: *Machine, outcome: anyerror!Value) Error!Value {
    try self.checkFailure();
    return outcome catch |err| nativeFailure(self, err, null);
}

/// The host has identified the failing request. Resolve the suspended
/// frame now, even if the remaining budget cannot reach that producer.
pub fn resolveBatchCaller(self: *Machine, producer: usize) void {
    const failure = if (self.failure) |*detail| detail else return;
    const depth = self.frames.items.len;
    const primary = depth == failure.frame_depth;
    if (primary and !std.meta.eql(failure.site, self.cursor)) return;
    var site = self.cursor;
    site.instruction.ip = producer;
    const location = site.location(self.program);
    if (primary) {
        failure.site = site;
        // The new location may have no module source of its own.
        failure.diagnostic.setLocation(&.{ .span = location.span });
        setSource(self, failure, location.module);
    }
    if (depth != 0 and depth <= failure.trace.len) {
        // Readers borrow a const slice. Both capture and task transfer
        // allocate these entries in the execution's own arena.
        const caller: *TraceEntry = @constCast(&failure.trace[failure.trace.len - depth]);
        caller.module = location.module;
        caller.span = location.span;
    }
}

pub fn nativeFailure(self: *Machine, err: anyerror, detail: ?[]const u8) Error {
    if (err == error.OutOfMemory) return record(self, error.OutOfMemory);
    return report(self, detail, "native operation failed: {s}", .{@errorName(err)});
}

/// Stop before asking a host for its last error (null detail), since that
/// hook can re-enter too. Only allocation during this report can change
/// its result to OutOfMemory.
pub noinline fn report(self: *Machine, detail: ?[]const u8, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    if (self.failure_cause) |cause| return cause;
    self.failure_cause = error.RuntimeFailed;
    const location = self.cursor.location(self.program);
    self.failure = .{
        .diagnostic = .{ .span = location.span },
        .site = self.cursor,
        .frame_depth = self.frames.items.len,
    };
    const failure = &self.failure.?;
    failure.diagnostic.writeMessage(format, args);
    capture(self, failure, location.module, detail) catch |err| {
        self.failure_cause = err;
        return err;
    };
    return error.RuntimeFailed;
}

fn setSource(self: *const Machine, failure: *RuntimeDiagnostic, origin: u32) void {
    if (origin < self.program.modules.len) {
        const module_ = self.program.modules[origin];
        failure.diagnostic.setSource(module_.name, module_.source_text);
    }
}

fn capture(self: *Machine, failure: *RuntimeDiagnostic, origin: u32, detail: ?[]const u8) error{OutOfMemory}!void {
    setSource(self, failure, origin);
    const trace = try self.arena.allocator().alloc(TraceEntry, failure.frame_depth);
    if (trace.len != 0) {
        const top = self.frames.items[trace.len - 1];
        trace[0] = .{ .function = self.program.functions[top.function].name, .module = origin, .span = failure.diagnostic.span };
        captureAncestors(self, trace[1..]);
    }
    failure.trace = trace;
    failure.native_message = try self.arena.allocator().dupe(u8, detail orelse self.host.errorMessage());
}

pub fn copyTaskDiagnostic(self: *Machine, detail: *const RuntimeDiagnostic) error{OutOfMemory}!RuntimeDiagnostic {
    var copy = detail.*;
    copy.native_message = try self.arena.allocator().dupe(u8, detail.native_message);
    const ancestors = self.frames.items.len -| 1;
    copy.frame_depth += ancestors;
    const trace = try self.arena.allocator().alloc(TraceEntry, detail.trace.len + ancestors);
    @memcpy(trace[0..detail.trace.len], detail.trace);
    captureAncestors(self, trace[detail.trace.len..]);
    copy.trace = trace;
    return copy;
}

/// A caller's saved PC is the continuation of the call or import. Only a
/// failing execution needs its source map. An isolated worker supplies its
/// own top frame and borrows the same suspended chain on the coordinator.
fn captureAncestors(self: *const Machine, trace: []TraceEntry) void {
    for (trace, 0..) |*entry, index| {
        const frame = self.frames.items[trace.len - 1 - index];
        const function = &self.program.functions[frame.function];
        const site = function.location(frame.ip -| 1);
        entry.* = .{ .function = function.name, .module = site.module, .span = site.span };
    }
}
