//! Package management services: registries, archive extraction, content
//! hashing, cache paths, and `add`/`fetch`/`hash` operations.
pub const urls = @import("packages/urls.zig");
pub const hash = @import("packages/hash.zig");
pub const paths = @import("packages/paths.zig");
pub const RegistryEntry = @import("packages/RegistryEntry.zig");
pub const archive = @import("packages/archive.zig");
pub const transport = @import("packages/transport.zig");
pub const operations = @import("packages/operations.zig");

test {
    _ = @import("packages/packages_test.zig");
}
