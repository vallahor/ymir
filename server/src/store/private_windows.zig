//! The owner checks of the user's private files on Windows: the consent stores (`mcp.db`,
//! `plugins.db`, `trust.db`) and the plugin packages. A file the server makes gets the
//! protected DACL `D:P(A;;FA;;;<user SID>)`: the user's entry only. A file and its folder are
//! refused when they are a reparse point, the file has more than one link, or the owner or an
//! allow entry with a write right is a SID other than the user, SYSTEM (S-1-5-18) or
//! Administrators (S-1-5-32-544): no other account, group or Everyone. Administrators is a
//! valid owner because an elevated administrator's token makes it the owner of each new file.

const std = @import("std");
const win32 = @import("../loop/win32.zig");
const named_pipe = @import("../loop/named_pipe.zig");
const HANDLE = win32.HANDLE;
const DWORD = win32.DWORD;

pub const Error = error{
    /// A link, another owner, or a write right for another user.
    Unsafe,
    SystemResources,
    NameTooLong,
};

pub const CheckExistingError = Error || error{FileNotFound};

const PATH_UNITS_MAX = 32767;
const GENERIC_READ: DWORD = 0x8000_0000;
const READ_CONTROL: DWORD = 0x0002_0000;
const FILE_READ_ATTRIBUTES: DWORD = 0x80;
const FILE_SHARE_READ: DWORD = 1;
const FILE_SHARE_WRITE: DWORD = 2;
const OPEN_EXISTING: DWORD = 3;
const OPEN_ALWAYS: DWORD = 4;
const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
const FILE_ATTRIBUTE_REPARSE_POINT: DWORD = 0x400;
const FILE_FLAG_OPEN_REPARSE_POINT: DWORD = 0x0020_0000;
const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x0200_0000;
const SE_FILE_OBJECT: c_int = 1;
const OWNER_SECURITY_INFORMATION: DWORD = 1;
const DACL_SECURITY_INFORMATION: DWORD = 4;
const FILE_STANDARD_INFO_CLASS: c_int = 1;
const FILE_ATTRIBUTE_TAG_INFO_CLASS: c_int = 9;
const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;
const WIN_LOCAL_SYSTEM_SID: c_int = 22;
const WIN_BUILTIN_ADMINISTRATORS_SID: c_int = 26;
/// Write data, append, write extended attributes and attributes, delete, change the DACL or
/// the owner, generic write and generic all.
const WRITE_RIGHTS: DWORD = 0x2 | 0x4 | 0x10 | 0x100 |
    0x1_0000 | 0x4_0000 | 0x8_0000 | 0x4000_0000 | 0x1000_0000;

const FileStandardInfo = extern struct {
    AllocationSize: i64,
    EndOfFile: i64,
    NumberOfLinks: DWORD,
    DeletePending: u8,
    Directory: u8,
};

const FileAttributeTagInfo = extern struct {
    FileAttributes: DWORD,
    ReparseTag: DWORD,
};

const AclHeader = extern struct {
    AclRevision: u8,
    Sbz1: u8,
    AclSize: u16,
    AceCount: u16,
    Sbz2: u16,
};

const AllowedAce = extern struct {
    AceType: u8,
    AceFlags: u8,
    AceSize: u16,
    Mask: DWORD,
    SidStart: DWORD,
};

/// Checks the folder and an existing store without creating the file. Returns
/// `error.FileNotFound` when the folder or the file does not exist.
pub fn check_existing(folder: []const u8, path: []const u8) CheckExistingError!void {
    var user: named_pipe.TokenUser = .{};
    named_pipe.process_user(win32.GetCurrentProcess(), &user) catch return error.SystemResources;
    var wide: [PATH_UNITS_MAX + 1]u16 = undefined;
    const folder_handle = try open_handle(
        &wide,
        folder,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        null,
    );
    defer _ = win32.CloseHandle(folder_handle);
    try check(folder_handle, &user, true);

    const handle = try open_handle(&wide, path, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, null);
    defer _ = win32.CloseHandle(handle);
    try check(handle, &user, false);
}

/// Checks the folder, then makes the store with the owner-only DACL when it is missing, then
/// checks the store.
pub fn check_or_create(folder: []const u8, path: []const u8) Error!void {
    var user: named_pipe.TokenUser = .{};
    named_pipe.process_user(win32.GetCurrentProcess(), &user) catch return error.SystemResources;
    var wide: [PATH_UNITS_MAX + 1]u16 = undefined;
    const folder_handle = open_handle(
        &wide,
        folder,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,
        null,
    ) catch |err| return map_open_error(err);
    defer _ = win32.CloseHandle(folder_handle);
    try check(folder_handle, &user, true);

    var sid_text: ?[*:0]u16 = null;
    if (win32.ConvertSidToStringSidW(user.sid(), &sid_text) == 0) return error.SystemResources;
    defer _ = win32.LocalFree(sid_text);
    const sid = std.mem.span(sid_text.?);
    if (sid.len > named_pipe.SID_TEXT_MAX) return error.NameTooLong;
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;FA;;;");
    var sddl: [prefix.len + named_pipe.SID_TEXT_MAX + 2]u16 = undefined;
    @memcpy(sddl[0..prefix.len], prefix);
    @memcpy(sddl[prefix.len..][0..sid.len], sid);
    sddl[prefix.len + sid.len] = ')';
    sddl[prefix.len + sid.len + 1] = 0;
    var descriptor: ?*anyopaque = null;
    if (win32.ConvertStringSecurityDescriptorToSecurityDescriptorW(
        sddl[0 .. prefix.len + sid.len + 1 :0],
        win32.SDDL_REVISION_1,
        &descriptor,
        null,
    ) == 0) {
        return error.SystemResources;
    }
    defer _ = win32.LocalFree(descriptor);
    var attributes: win32.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = descriptor,
        .bInheritHandle = 0,
    };
    const handle = open_handle(
        &wide,
        path,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        &attributes,
    ) catch |err| return map_open_error(err);
    defer _ = win32.CloseHandle(handle);
    try check(handle, &user, false);
}

fn map_open_error(err: CheckExistingError) Error {
    return switch (err) {
        error.FileNotFound => error.Unsafe,
        error.Unsafe, error.SystemResources, error.NameTooLong => |e| e,
    };
}

fn open_handle(
    wide: *[PATH_UNITS_MAX + 1]u16,
    path: []const u8,
    disposition: DWORD,
    flags: DWORD,
    attributes: ?*win32.SECURITY_ATTRIBUTES,
) CheckExistingError!HANDLE {
    if (path.len > PATH_UNITS_MAX) return error.NameTooLong;
    const units = std.unicode.wtf8ToWtf16Le(
        wide[0..PATH_UNITS_MAX],
        path,
    ) catch return error.Unsafe;
    wide[units] = 0;
    const handle = win32.CreateFileW(
        wide[0..units :0],
        GENERIC_READ | READ_CONTROL | FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
        attributes,
        disposition,
        flags | FILE_FLAG_OPEN_REPARSE_POINT,
        null,
    );
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) {
        return switch (win32.GetLastError()) {
            win32.ERROR_FILE_NOT_FOUND, win32.ERROR_PATH_NOT_FOUND => error.FileNotFound,
            else => error.Unsafe,
        };
    }
    return handle;
}

fn check(handle: HANDLE, user: *named_pipe.TokenUser, folder: bool) Error!void {
    var tag: FileAttributeTagInfo = undefined;
    if (win32.GetFileInformationByHandleEx(
        handle,
        FILE_ATTRIBUTE_TAG_INFO_CLASS,
        &tag,
        @sizeOf(FileAttributeTagInfo),
    ) == 0) return error.Unsafe;
    if (tag.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0) return error.Unsafe;
    if ((tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0) != folder) return error.Unsafe;
    if (!folder) {
        var standard: FileStandardInfo = undefined;
        if (win32.GetFileInformationByHandleEx(
            handle,
            FILE_STANDARD_INFO_CLASS,
            &standard,
            @sizeOf(FileStandardInfo),
        ) == 0) return error.Unsafe;
        if (standard.NumberOfLinks > 1) return error.Unsafe;
    }
    var owner: ?*anyopaque = null;
    var dacl: ?*anyopaque = null;
    var descriptor: ?*anyopaque = null;
    if (win32.GetSecurityInfo(
        handle,
        SE_FILE_OBJECT,
        OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
        &owner,
        null,
        &dacl,
        null,
        &descriptor,
    ) != 0) {
        return error.Unsafe;
    }
    defer _ = win32.LocalFree(descriptor);
    if (!trusted(owner orelse return error.Unsafe, user)) return error.Unsafe;
    // A null DACL gives everyone every right.
    const list = dacl orelse return error.Unsafe;
    const header: *const AclHeader = @ptrCast(@alignCast(list));
    // The entry count bounds the loop.
    for (0..header.AceCount) |index| {
        var entry: ?*anyopaque = null;
        if (win32.GetAce(list, @intCast(index), &entry) == 0) return error.Unsafe;
        const ace: *AllowedAce = @ptrCast(@alignCast(entry.?));
        if (ace.AceType != ACCESS_ALLOWED_ACE_TYPE or ace.Mask & WRITE_RIGHTS == 0) continue;
        if (!trusted(@ptrCast(&ace.SidStart), user)) return error.Unsafe;
    }
}

/// True when `sid` may own or write a private file: the user, SYSTEM or Administrators.
fn trusted(sid: *anyopaque, user: *named_pipe.TokenUser) bool {
    if (win32.EqualSid(sid, user.sid()) != 0) return true;
    if (win32.IsWellKnownSid(sid, WIN_LOCAL_SYSTEM_SID) != 0) return true;
    return win32.IsWellKnownSid(sid, WIN_BUILTIN_ADMINISTRATORS_SID) != 0;
}
