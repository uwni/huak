//! Explicit owner of the patch arrays a host's pictures share. Pools attached
//! to the same store reference one copy of each paint's arrays; any other pool
//! copies them for itself. Like an allocator, a store stays at a stable address
//! until every pool attached to it is gone; `deinit` asserts that no arrays are
//! left. Pools on several threads may use one store: it serializes its
//! allocator.
const std = @import("std");
const Store = @This();

allocator: std.mem.Allocator,
mutex: std.Io.Mutex = .init,
live: std.atomic.Value(usize) = .init(0),

pub fn init(allocator: std.mem.Allocator) Store {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Store) void {
    std.debug.assert(self.live.load(.acquire) == 0);
    self.* = undefined;
}

/// Paints whose arrays the store currently holds.
pub fn count(self: *const Store) usize {
    return self.live.load(.acquire);
}

/// Thread-safe allocator serialized by `self.mutex`, matching the backing
/// allocator used when `Shared.release` frees adopted arrays.
pub fn lockedAllocator(self: *Store) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &locked_vtable };
}

const locked_vtable: std.mem.Allocator.VTable = .{
    .alloc = lockedAlloc,
    .resize = lockedResize,
    .remap = lockedRemap,
    .free = lockedFree,
};

fn lockedAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self: *Store = @ptrCast(@alignCast(ctx));
    std.Io.Threaded.mutexLockUncancelable(&self.mutex);
    defer std.Io.Threaded.mutexUnlock(&self.mutex);
    return self.allocator.vtable.alloc(self.allocator.ptr, len, alignment, ret_addr);
}

fn lockedResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *Store = @ptrCast(@alignCast(ctx));
    std.Io.Threaded.mutexLockUncancelable(&self.mutex);
    defer std.Io.Threaded.mutexUnlock(&self.mutex);
    return self.allocator.vtable.resize(self.allocator.ptr, memory, alignment, new_len, ret_addr);
}

fn lockedRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *Store = @ptrCast(@alignCast(ctx));
    std.Io.Threaded.mutexLockUncancelable(&self.mutex);
    defer std.Io.Threaded.mutexUnlock(&self.mutex);
    return self.allocator.vtable.remap(self.allocator.ptr, memory, alignment, new_len, ret_addr);
}

fn lockedFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *Store = @ptrCast(@alignCast(ctx));
    std.Io.Threaded.mutexLockUncancelable(&self.mutex);
    defer std.Io.Threaded.mutexUnlock(&self.mutex);
    self.allocator.vtable.free(self.allocator.ptr, memory, alignment, ret_addr);
}

/// Immutable arrays referenced by pool entries. With a store they
/// come from the store and are shared by its pools; without one they
/// belong to the single pool that copied them.
pub fn Shared(comptime T: type) type {
    return struct {
        const Self = @This();

        references: std.atomic.Value(usize),
        store: ?*Store,
        allocator: std.mem.Allocator,
        digest: u64,
        /// The owned arrays; their own `shared` is null.
        arrays: T,

        fn create(allocator: std.mem.Allocator, store: ?*Store, value: T) !*Self {
            const digest_ = value.digest();
            const heap = if (store) |owner| owner.allocator else allocator;
            if (store) |owner| std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
            defer if (store) |owner| std.Io.Threaded.mutexUnlock(&owner.mutex);
            const arrays = try value.dupe(heap);
            errdefer arrays.free(heap);
            const shared = try heap.create(Self);
            shared.* = .{ .references = .init(1), .store = store, .allocator = heap, .digest = digest_, .arrays = arrays };
            if (store) |owner| _ = owner.live.fetchAdd(1, .monotonic);
            return shared;
        }

        /// Takes ownership of `value` whose slices were already allocated from
        /// `store.lockedAllocator()` (when `store != null`) or `allocator`.
        /// On failure, `value` remains owned by the caller.
        pub fn adopt(allocator: std.mem.Allocator, store: ?*Store, value: T) !*Self {
            var owned = value;
            owned.shared = null;
            const digest_ = owned.digest();
            const heap = if (store) |owner| owner.allocator else allocator;
            if (store) |owner| std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
            defer if (store) |owner| std.Io.Threaded.mutexUnlock(&owner.mutex);
            const shared = try heap.create(Self);
            shared.* = .{ .references = .init(1), .store = store, .allocator = heap, .digest = digest_, .arrays = owned };
            if (store) |owner| _ = owner.live.fetchAdd(1, .monotonic);
            return shared;
        }

        /// Returns a view referencing `value`'s arrays when they already belong
        /// to `store`, or copies them into a new `Self` otherwise.
        pub fn pooled(allocator: std.mem.Allocator, store: ?*Store, value: T) !T {
            if (value.shared) |shared| {
                if (store != null and shared.store == store) {
                    _ = shared.references.fetchAdd(1, .monotonic);
                    return shared.view();
                }
            }
            return (try create(allocator, store, value)).view();
        }

        pub fn view(self: *Self) T {
            var value = self.arrays;
            value.shared = self;
            return value;
        }

        pub fn release(self: *Self) void {
            if (self.references.fetchSub(1, .acq_rel) != 1) return;
            const store = self.store;
            const heap = self.allocator;
            if (store) |owner| std.Io.Threaded.mutexLockUncancelable(&owner.mutex);
            defer if (store) |owner| std.Io.Threaded.mutexUnlock(&owner.mutex);
            self.arrays.free(heap);
            heap.destroy(self);
            if (store) |owner| _ = owner.live.fetchSub(1, .release);
        }

        /// Pool entries referencing these arrays, including the caller's.
        pub fn referenceCount(self: *const Self) usize {
            return self.references.load(.acquire);
        }
    };
}
