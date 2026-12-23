//! Statically linked projection backend. Runtimes borrow its read-only
//! function table for the lifetime of the host process or Wasm instance.
const c = @import("space_c");

pub const VTable = c.HuakProjectionV8;
pub const abi_version = c.HUAK_SPACE_ABI_VERSION;
pub const Model = @import("Model.zig");
pub const linework = @import("linework.zig");

/// Return the statically linked projection table after verifying its ABI
/// version, struct size, and non-null function entries.
pub fn linked() *const VTable {
    const table: ?*const VTable = c.huak_space_api_v8();
    const vtable = table orelse @panic("linked projection backend returned null table");
    check(vtable) catch @panic("incompatible linked projection backend");
    return vtable;
}

/// A table this host can use: the same major version, at least the entries
/// this host knows, and none of them missing.
pub fn check(vtable: *const VTable) error{IncompatibleProjection}!void {
    if (vtable.abi_version >> 16 != c.HUAK_SPACE_ABI_VERSION >> 16 or vtable.size < @sizeOf(VTable)) return error.IncompatibleProjection;
    inline for (@typeInfo(VTable).@"struct".field_names) |name| {
        if (@typeInfo(@TypeOf(@field(vtable, name))) == .optional and @field(vtable, name) == null) return error.IncompatibleProjection;
    }
}
