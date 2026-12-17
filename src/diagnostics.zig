//! Only successful computations can emit these codes. Native errors and
//! language failures never enter the configurable set.
const std = @import("std");

pub const Severity = enum { off, info, warning, @"error" };
pub const Code = enum {
    flatten_gradient_approximation,
    flatten_stop_precision,
    flatten_mesh_approximation,

    pub fn definition(code: Code) Definition {
        return switch (code) {
            .flatten_gradient_approximation => .{ .message = "flatten_transparency used bounded gradient interpolation where exact linearity could not be established" },
            .flatten_stop_precision => .{ .message = "flatten_transparency could not distinguish adjacent gradient stops at output precision" },
            .flatten_mesh_approximation => .{ .message = "flatten_transparency used bounded mesh interpolation where exact corner colors do not guarantee an exact interior" },
        };
    }
};

pub const Definition = struct {
    default_severity: Severity = .warning,
    message: []const u8,
};

/// One bit per fact per execution, also used by task checkpoints.
pub const Set = std.EnumSet(Code);
/// ZON keys come from the same closed set as the CLI and runtime.
pub const Overrides = std.enums.EnumFieldStruct(Code, ?Severity, @as(?Severity, null));

pub const Policy = struct {
    overrides: std.EnumArray(Code, ?Severity) = .initFill(null),
    warnings_as_errors: bool = false,

    pub fn apply(self: *Policy, layer: Overrides) void {
        inline for (std.enums.values(Code)) |code| {
            if (@field(layer, @tagName(code))) |level| self.overrides.set(code, level);
        }
    }

    pub fn resolve(self: Policy, code: Code) Severity {
        const level = self.overrides.get(code) orelse code.definition().default_severity;
        return if (self.warnings_as_errors and level == .warning) .@"error" else level;
    }

    /// Resolve after worker adoption. The caller sees all reports, including
    /// those following a promoted error, in declaration order.
    pub fn evaluate(self: Policy, emitted: Set) Batch {
        var batch: Batch = .{};
        var iter = emitted.iterator();
        while (iter.next()) |code| {
            const level = self.resolve(code);
            if (level == .off) continue;
            batch.entries[batch.len] = .{ .code = code, .severity = level, .message = code.definition().message };
            batch.len += 1;
            if (level == .@"error") batch.failed = true;
        }
        return batch;
    }
};

pub const Item = struct {
    code: Code,
    severity: Severity,
    message: []const u8,
};

pub const Batch = struct {
    entries: [Set.len]Item = undefined,
    len: usize = 0,
    failed: bool = false,

    pub fn items(self: *const Batch) []const Item {
        return self.entries[0..self.len];
    }
};

test "diagnostic policy resolves each code once and promotes only remaining warnings" {
    var policy: Policy = .{};
    try std.testing.expectEqual(Severity.warning, policy.resolve(.flatten_stop_precision));
    policy.apply(.{ .flatten_gradient_approximation = .off, .flatten_mesh_approximation = .@"error" });
    policy.apply(.{ .flatten_mesh_approximation = .info });
    policy.warnings_as_errors = true;
    const batch = policy.evaluate(.full);
    try std.testing.expect(batch.failed);
    try std.testing.expectEqual(2, batch.items().len);
    try std.testing.expectEqual(Code.flatten_stop_precision, batch.items()[0].code);
    try std.testing.expectEqual(Severity.@"error", batch.items()[0].severity);
    try std.testing.expectEqual(Severity.info, batch.items()[1].severity);
    try std.testing.expect(!policy.evaluate(.initOne(.flatten_mesh_approximation)).failed);
}
