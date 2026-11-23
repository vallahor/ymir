//! The user's known folders on Windows through the shell (shell32 `SHGetKnownFolderPath`).
//! Other systems never call these functions.

const std = @import("std");
const builtin = @import("builtin");

const Guid = extern struct { data1: u32, data2: u16, data3: u16, data4: [8]u8 };

/// FOLDERID_Profile {5E6C858F-0E22-4760-9AFE-EA3317B67173}
const FOLDERID_PROFILE: Guid = .{
    .data1 = 0x5E6C858F,
    .data2 = 0x0E22,
    .data3 = 0x4760,
    .data4 = .{ 0x9A, 0xFE, 0xEA, 0x33, 0x17, 0xB6, 0x71, 0x73 },
};
/// FOLDERID_LocalAppData {F1B32785-6FBA-4FCF-9D55-7B8E7F157091}
const FOLDERID_LOCAL_APP_DATA: Guid = .{
    .data1 = 0xF1B32785,
    .data2 = 0x6FBA,
    .data3 = 0x4FCF,
    .data4 = .{ 0x9D, 0x55, 0x7B, 0x8E, 0x7F, 0x15, 0x70, 0x91 },
};

const api = if (builtin.os.tag == .windows) struct {
    extern "shell32" fn SHGetKnownFolderPath(
        id: *const Guid,
        flags: u32,
        token: ?*anyopaque,
        path: *?[*:0]u16,
    ) callconv(.winapi) i32;
    extern "ole32" fn CoTaskMemFree(memory: ?*anyopaque) callconv(.winapi) void;
} else struct {};

pub const Error = error{ NoHome, NoLocalAppData } || std.mem.Allocator.Error;

pub fn profile(gpa: std.mem.Allocator) Error![]u8 {
    return try known_folder(gpa, &FOLDERID_PROFILE) orelse error.NoHome;
}

pub fn local_app_data(gpa: std.mem.Allocator) Error![]u8 {
    return try known_folder(gpa, &FOLDERID_LOCAL_APP_DATA) orelse error.NoLocalAppData;
}

/// The folder as WTF-8; null when the shell has no such folder.
fn known_folder(gpa: std.mem.Allocator, id: *const Guid) std.mem.Allocator.Error!?[]u8 {
    if (builtin.os.tag != .windows) return null;
    var wide: ?[*:0]u16 = null;
    const result = api.SHGetKnownFolderPath(id, 0, null, &wide);
    defer api.CoTaskMemFree(@ptrCast(wide));
    if (result != 0) return null;
    const units = std.mem.span(wide orelse return null);
    return try std.unicode.wtf16LeToWtf8Alloc(gpa, units);
}
