//! Reject output aliases before the script or any output file is started.
const std = @import("std");
const builtin = @import("builtin");
const Output = @import("options.zig").Output;
const Report = @import("Report.zig");
const Identity = struct { device: u64, inode: u64 };
const Missing = struct { parent: Identity, basename: []const u8 };
pub const Existing = std.AutoHashMapUnmanaged(Identity, []const u8);

pub fn validate(io: std.Io, allocator: std.mem.Allocator, outputs: []const Output, report: *Report) !Existing {
    var files: Existing = .empty;
    errdefer files.deinit(allocator);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    var paths: std.StringHashMapUnmanaged(void) = .{};
    var missing: std.ArrayList(Missing) = .empty;
    for (outputs) |output| {
        if (try identity(io, output.path)) |file| {
            const entry = try files.getOrPut(allocator, file);
            if (entry.found_existing) return duplicate(output.path, report);
            entry.value_ptr.* = output.path;
            continue;
        }
        // An absent destination needs alias checks only when another output
        // could create it. Its parent is otherwise checked by the writer.
        if (outputs.len < 2) continue;
        const canonical = try destination(io, memory, output.path, 0);
        if ((try paths.getOrPut(memory, canonical)).found_existing) return duplicate(output.path, report);
        const parent = std.Io.Dir.path.dirname(canonical).?;
        const directory = (try identity(io, parent)) orelse return error.FileNotFound;
        const basename = std.Io.Dir.path.basename(canonical);
        for (missing.items) |previous| {
            if (!std.meta.eql(directory, previous.parent)) continue;
            if (std.mem.eql(u8, basename, previous.basename)) return duplicate(output.path, report);
            if (!asciiOnly(basename) or !asciiOnly(previous.basename) or std.ascii.eqlIgnoreCase(basename, previous.basename)) {
                if (try filesystemAliases(io, parent, basename, previous.basename)) return duplicate(output.path, report);
            }
        }
        try missing.append(memory, .{ .parent = directory, .basename = basename });
    }
    return files;
}

pub fn checkInput(io: std.Io, existing: *const Existing, input: []const u8, report: *Report) !void {
    if (existing.count() == 0) return;
    const file = try identity(io, input) orelse return;
    if (existing.get(file)) |output| return report.fail("huak: output '{s}' would overwrite input '{s}'", .{ output, input });
}

fn asciiOnly(name: []const u8) bool {
    for (name) |byte| if (!std.ascii.isAscii(byte)) return false;
    return true;
}

// The filesystem defines Unicode normalization and case equivalence. Probe in
// a private sibling directory, without creating or opening either output name.
fn filesystemAliases(io: std.Io, parent: []const u8, first: []const u8, second: []const u8) !bool {
    const directory = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer directory.close(io);
    var name_buffer: [48]u8 = undefined;
    const name = created: {
        for (0..8) |_| {
            var random: [12]u8 = undefined;
            io.random(&random);
            var encoded: [16]u8 = undefined;
            _ = std.base64.url_safe.Encoder.encode(&encoded, &random);
            const name = try std.mem.print(&name_buffer, ".huak-output-check-{s}", .{encoded});
            const dir_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
            directory.createDir(io, name, dir_permissions) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            break :created name;
        }
        return error.PathAlreadyExists;
    };
    const result = probeNames(io, directory, name, first, second);
    // Cancellation must not strand the private probe directory. Cleanup errors
    // are reported as failures, including when the probe itself failed.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    try directory.deleteTree(io, name);
    return result;
}

fn probeNames(io: std.Io, parent: std.Io.Dir, directory_name: []const u8, first: []const u8, second: []const u8) !bool {
    const directory = try parent.openDir(io, directory_name, .{});
    defer directory.close(io);
    const a = try directory.createFile(io, first, .{ .exclusive = true });
    a.close(io);
    const b = directory.createFile(io, second, .{ .exclusive = true }) catch |err| switch (err) {
        error.PathAlreadyExists => return true,
        else => return err,
    };
    b.close(io);
    return false;
}

fn duplicate(path: []const u8, report: *Report) error{Reported} {
    return report.fail("huak: duplicate output path '{s}'", .{path});
}

fn destination(io: std.Io, allocator: std.mem.Allocator, path: []const u8, links: usize) ![:0]const u8 {
    if (links == 40) return error.SymLinkLoop;
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| switch (err) {
        error.FileNotFound => {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const length = std.Io.Dir.cwd().readLink(io, path, &buffer) catch |link_err| switch (link_err) {
                error.NotLink, error.FileNotFound => {
                    const parent = try std.Io.Dir.cwd().realPathFileAlloc(io, std.Io.Dir.path.dirname(path) orelse ".", allocator);
                    return std.Io.Dir.path.joinZ(allocator, &.{ parent, std.Io.Dir.path.basename(path) });
                },
                else => return link_err,
            };
            const target = buffer[0..length];
            const joined = if (std.Io.Dir.path.isAbsolute(target)) target else try std.Io.Dir.path.join(allocator, &.{ std.Io.Dir.path.dirname(path) orelse ".", target });
            return destination(io, allocator, joined, links + 1);
        },
        else => return err,
    };
}

// std.Io.File.Stat currently exposes the inode without its device. Both are
// required: inode numbers are only unique within one filesystem.
fn identity(io: std.Io, raw_path: []const u8) !?Identity {
    if (builtin.os.tag == .windows) return windowsIdentity(raw_path);
    const posix_path = try std.posix.toPosixPath(raw_path);
    const path = std.mem.sliceTo(&posix_path, 0);
    while (true) {
        const result: struct { code: std.posix.E, file: Identity } = switch (builtin.os.tag) {
            .macos => value: {
                var stat: std.c.Stat = undefined;
                const code = std.c.errno(std.c.fstatat(std.c.AT.FDCWD, path.ptr, &stat, 0));
                break :value .{ .code = code, .file = if (code == .SUCCESS) .{ .device = @bitCast(@as(i64, stat.dev)), .inode = stat.ino } else undefined };
            },
            .linux => value: {
                const linux = std.os.linux;
                var stat: linux.Statx = undefined;
                const code = linux.errno(linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .INO = true }, &stat));
                if (code == .SUCCESS and !stat.mask.INO) return error.FileSystem;
                break :value .{ .code = code, .file = if (code == .SUCCESS) .{ .device = (@as(u64, stat.dev_major) << 32) | stat.dev_minor, .inode = stat.ino } else undefined };
            },
            else => @compileError("huak currently supports macOS, Linux, and Windows"),
        };
        switch (result.code) {
            .SUCCESS => return result.file,
            .NOENT => return null,
            .INTR => try io.checkCancel(),
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .LOOP => return error.SymLinkLoop,
            .NOTDIR => return error.NotDir,
            else => return std.posix.unexpectedErrno(result.code),
        }
    }
}

const ByHandleFileInformation = extern struct {
    file_attributes: std.os.windows.DWORD,
    creation_time: [2]std.os.windows.DWORD,
    last_access_time: [2]std.os.windows.DWORD,
    last_write_time: [2]std.os.windows.DWORD,
    volume_serial_number: std.os.windows.DWORD,
    file_size_high: std.os.windows.DWORD,
    file_size_low: std.os.windows.DWORD,
    number_of_links: std.os.windows.DWORD,
    file_index_high: std.os.windows.DWORD,
    file_index_low: std.os.windows.DWORD,
};

extern "kernel32" fn CreateFileW(
    lpFileName: std.os.windows.LPCWSTR,
    dwDesiredAccess: std.os.windows.DWORD,
    dwShareMode: std.os.windows.DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: std.os.windows.DWORD,
    dwFlagsAndAttributes: std.os.windows.DWORD,
    hTemplateFile: ?std.os.windows.HANDLE,
) callconv(.winapi) std.os.windows.HANDLE;

extern "kernel32" fn GetFileInformationByHandle(
    hFile: std.os.windows.HANDLE,
    lpFileInformation: *ByHandleFileInformation,
) callconv(.winapi) std.os.windows.BOOL;

fn windowsIdentity(raw_path: []const u8) !?Identity {
    const w = std.os.windows;
    var wide_buf: [w.PATH_MAX_WIDE + 1]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(&wide_buf, raw_path) catch return error.NameTooLong;
    if (len >= wide_buf.len) return error.NameTooLong;
    wide_buf[len] = 0;

    const FILE_READ_ATTRIBUTES: w.DWORD = 0x0080;
    const FILE_SHARE_ALL: w.DWORD = 0x00000001 | 0x00000002 | 0x00000004;
    const OPEN_EXISTING: w.DWORD = 3;
    const FILE_FLAG_BACKUP_SEMANTICS: w.DWORD = 0x02000000;
    const handle = CreateFileW(
        wide_buf[0..len :0].ptr,
        FILE_READ_ATTRIBUTES,
        FILE_SHARE_ALL,
        null,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        null,
    );
    if (handle == w.INVALID_HANDLE_VALUE) {
        return switch (w.GetLastError()) {
            .ACCESS_DENIED => error.AccessDenied,
            .CANT_RESOLVE_FILENAME => error.SymLinkLoop,
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => null,
            .INVALID_NAME => error.BadPathName,
            else => |err| w.unexpectedError(err),
        };
    }
    defer w.CloseHandle(handle);

    var info: ByHandleFileInformation = undefined;
    if (!GetFileInformationByHandle(handle, &info).toBool()) {
        return w.unexpectedError(w.GetLastError());
    }
    return .{
        .device = info.volume_serial_number,
        .inode = (@as(u64, info.file_index_high) << 32) | info.file_index_low,
    };
}
