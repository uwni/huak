//! Desktop shared library loader (POSIX dlopen / Windows LoadLibrary).
//! Resolve dependencies at open time so an optional backend with a missing
//! function cannot abort the process on its first call.
const std = @import("std");
const builtin = @import("builtin");
const SharedLibrary = @This();

const Impl = if (builtin.os.tag == .windows) Windows else Posix;

handle: *anyopaque,

pub fn open(path: []const u8) error{ InvalidLibraryPath, LibraryNotFound }!SharedLibrary {
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidLibraryPath;
    return .{ .handle = try Impl.open(path) };
}

pub fn lookup(self: *const SharedLibrary, comptime T: type, name: [:0]const u8) ?T {
    const symbol = Impl.lookup(self.handle, name) orelse return null;
    return @ptrCast(@alignCast(symbol));
}

/// The loader owns the pathname for the lifetime of its image.
pub fn imagePath(symbol: *const anyopaque) ?[:0]const u8 {
    return Impl.imagePath(symbol);
}

pub fn close(self: *SharedLibrary) void {
    Impl.close(self.handle);
    self.* = undefined;
}

const Posix = struct {
    const dl = @import("dlfcn");

    fn open(path: []const u8) error{ InvalidLibraryPath, LibraryNotFound }!*anyopaque {
        const name = std.posix.toPosixPath(path) catch return error.InvalidLibraryPath;
        return @call(.never_tail, dl.dlopen, .{ &name, dl.RTLD_NOW | dl.RTLD_LOCAL }) orelse error.LibraryNotFound;
    }

    fn lookup(handle: *anyopaque, name: [:0]const u8) ?*anyopaque {
        return @call(.never_tail, std.c.dlsym, .{ handle, name.ptr });
    }

    fn imagePath(symbol: *const anyopaque) ?[:0]const u8 {
        var info: dl.Dl_info = undefined;
        if (dl.dladdr(symbol, &info) == 0 or info.dli_fname == null) return null;
        return std.mem.span(@as([*:0]const u8, @ptrCast(info.dli_fname)));
    }

    fn close(handle: *anyopaque) void {
        const status = std.c.dlclose(handle);
        std.debug.assert(status == 0);
    }
};

const Windows = struct {
    const w = std.os.windows;
    const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: w.DWORD = 0x00000004;
    const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: w.DWORD = 0x00000002;

    // Cache decoded UTF-8 image paths per loaded HMODULE so repeated calls
    // return the same pointer without leaking memory on every lookup.
    var cache_mutex: std.Io.Mutex = .init;
    var path_cache: std.AutoHashMapUnmanaged(usize, [:0]const u8) = .empty;

    extern "kernel32" fn LoadLibraryW(lpLibFileName: w.LPCWSTR) callconv(.winapi) ?w.HMODULE;
    extern "kernel32" fn GetProcAddress(hModule: w.HMODULE, lpProcName: w.LPCSTR) callconv(.winapi) ?w.FARPROC;
    extern "kernel32" fn FreeLibrary(hLibModule: w.HMODULE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn GetModuleFileNameW(hModule: ?w.HMODULE, lpFilename: [*]w.WCHAR, nSize: w.DWORD) callconv(.winapi) w.DWORD;
    extern "kernel32" fn GetModuleHandleExW(
        dwFlags: w.DWORD,
        lpModuleName: ?*const anyopaque,
        phModule: *?w.HMODULE,
    ) callconv(.winapi) w.BOOL;

    fn open(path: []const u8) error{ InvalidLibraryPath, LibraryNotFound }!*anyopaque {
        var wide_buf: [w.PATH_MAX_WIDE + 1]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&wide_buf, path) catch return error.InvalidLibraryPath;
        if (len >= wide_buf.len) return error.InvalidLibraryPath;
        wide_buf[len] = 0;
        const handle = LoadLibraryW(wide_buf[0..len :0].ptr) orelse return error.LibraryNotFound;
        return @ptrCast(handle);
    }

    fn lookup(handle: *anyopaque, name: [:0]const u8) ?*anyopaque {
        const symbol = GetProcAddress(@ptrCast(handle), name.ptr) orelse return null;
        return @ptrCast(symbol);
    }

    fn imagePath(symbol: *const anyopaque) ?[:0]const u8 {
        var module: ?w.HMODULE = null;
        if (!GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            symbol,
            &module,
        ).toBool()) return null;
        const key = @intFromPtr(module.?);

        std.Io.Threaded.mutexLockUncancelable(&cache_mutex);
        defer std.Io.Threaded.mutexUnlock(&cache_mutex);

        if (path_cache.get(key)) |cached| return cached;

        var wide_buf: [w.PATH_MAX_WIDE + 1]u16 = undefined;
        const len = GetModuleFileNameW(module.?, &wide_buf, wide_buf.len);
        if (len == 0 or len >= wide_buf.len) return null;
        const utf8 = std.unicode.utf16LeToUtf8AllocZ(std.heap.c_allocator, wide_buf[0..len]) catch return null;
        path_cache.put(std.heap.c_allocator, key, utf8) catch {
            std.heap.c_allocator.free(utf8);
            return null;
        };
        return utf8;
    }

    fn close(handle: *anyopaque) void {
        const key = @intFromPtr(handle);
        const status = FreeLibrary(@ptrCast(handle));
        std.debug.assert(status.toBool());

        // Only evict the cached path once the module is actually unmapped.
        var still_loaded: ?w.HMODULE = null;
        if (!GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            handle,
            &still_loaded,
        ).toBool()) {
            std.Io.Threaded.mutexLockUncancelable(&cache_mutex);
            defer std.Io.Threaded.mutexUnlock(&cache_mutex);
            if (path_cache.fetchRemove(key)) |removed| {
                std.heap.c_allocator.free(removed.value);
            }
        }
    }
};
