//! Windows local transport: a named pipe that only the server's own user can open. The
//! listener makes the first instance with FILE_FLAG_FIRST_PIPE_INSTANCE, so a name that
//! another process made first fails instead of letting the server join a squatted pipe. Both
//! sides compare the peer's token user with their own and refuse another user. Every handle
//! is overlapped: the caller associates it with the loop (`Loop.associate`) and issues
//! `ConnectNamedPipe`, `ReadFile` and `WriteFile` with an OVERLAPPED it owns.

const std = @import("std");
const builtin = @import("builtin");
const win32 = @import("win32.zig");
const HANDLE = win32.HANDLE;

/// "\\.\pipe\ymir-" + a SID string (at most 184 characters) + "-" + 16 hex digits.
pub const NAME_MAX = 256;
pub const SID_TEXT_MAX = 184;
/// Room for a TOKEN_USER and the largest SID (68 bytes).
const TOKEN_USER_BYTES = 128;
const OUT_BUFFER = 64 * 1024;
const IN_BUFFER = 64 * 1024;

pub const Error = error{
    SystemResources,
    /// FILE_FLAG_FIRST_PIPE_INSTANCE failed: another process owns the pipe name.
    PipeNameTaken,
    NotFound,
    /// Every instance is in use; the client may retry.
    Busy,
    /// The peer runs as another user.
    OtherUser,
    NameTooLong,
};

pub const Name = struct {
    buffer: [NAME_MAX + 1]u16 = undefined,
    len: u32 = 0,

    pub fn slice(name: *const Name) [:0]const u16 {
        return name.buffer[0..name.len :0];
    }
};

pub const TokenUser = struct {
    bytes: [TOKEN_USER_BYTES]u8 align(@alignOf(usize)) = undefined,

    pub fn sid(token_user: *TokenUser) *anyopaque {
        const user: *win32.SID_AND_ATTRIBUTES = @ptrCast(&token_user.bytes);
        return user.Sid.?;
    }
};

/// The user of the process `process` (a handle with query rights).
pub fn process_user(process: HANDLE, out: *TokenUser) Error!void {
    var token: ?HANDLE = null;
    if (win32.OpenProcessToken(process, win32.TOKEN_QUERY, &token) == 0)
        return error.SystemResources;
    defer _ = win32.CloseHandle(token.?);
    var size: win32.DWORD = 0;
    if (win32.GetTokenInformation(
        token.?,
        win32.TOKEN_INFORMATION_CLASS_USER,
        &out.bytes,
        out.bytes.len,
        &size,
    ) == 0) {
        return error.SystemResources;
    }
}

fn process_id_is_same_user(pid: win32.ULONG) Error!bool {
    var own: TokenUser = .{};
    try process_user(win32.GetCurrentProcess(), &own);
    const process = win32.OpenProcess(win32.PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse
        return false;
    defer _ = win32.CloseHandle(process);
    var peer: TokenUser = .{};
    // A peer whose user does not read is not the same user.
    process_user(process, &peer) catch |err| {
        std.log.debug("named pipe: peer user: {t}", .{err});
        return false;
    };
    return win32.EqualSid(own.sid(), peer.sid()) != 0;
}

/// `\\.\pipe\ymir-<user SID>-<first 16 hex of SHA-256 of state_root>`.
pub fn name_for(state_root: []const u8) Error!Name {
    var own: TokenUser = .{};
    try process_user(win32.GetCurrentProcess(), &own);
    var sid_text: ?[*:0]u16 = null;
    if (win32.ConvertSidToStringSidW(own.sid(), &sid_text) == 0) return error.SystemResources;
    defer _ = win32.LocalFree(sid_text);
    return format_name(std.mem.span(sid_text.?), state_root);
}

/// The pipe name for the SID text `sid` (UTF-16) and `state_root`. It calls no Windows API, so
/// it runs on every host.
fn format_name(sid: []const u16, state_root: []const u8) Error!Name {
    if (sid.len > SID_TEXT_MAX) return error.NameTooLong;

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(state_root, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);

    var name: Name = .{};
    var length: usize = 0;
    const parts = [_][]const u8{ "\\\\.\\pipe\\ymir-", "", "-", &hex };
    for (parts, 0..) |part, index| {
        if (index == 1) {
            @memcpy(name.buffer[length..][0..sid.len], sid);
            length += sid.len;
            continue;
        }
        for (part) |byte| {
            name.buffer[length] = byte;
            length += 1;
        }
    }
    std.debug.assert(length <= NAME_MAX);
    name.buffer[length] = 0;
    name.len = @intCast(length);
    return name;
}

/// A protected DACL that permits only the current token user to open a pipe.
pub const UserSecurity = struct {
    attributes: win32.SECURITY_ATTRIBUTES,

    pub fn init() Error!UserSecurity {
        var own: TokenUser = .{};
        try process_user(win32.GetCurrentProcess(), &own);
        var sid_text: ?[*:0]u16 = null;
        if (win32.ConvertSidToStringSidW(own.sid(), &sid_text) == 0) return error.SystemResources;
        defer _ = win32.LocalFree(sid_text);
        const sid = std.mem.span(sid_text.?);
        if (sid.len > SID_TEXT_MAX) return error.NameTooLong;

        // "D:P(A;;GA;;;<SID>)": a protected DACL with one entry, full access for the user.
        const prefix = std.unicode.utf8ToUtf16LeStringLiteral("D:P(A;;GA;;;");
        var sddl: [prefix.len + SID_TEXT_MAX + 2]u16 = undefined;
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
        ) == 0) return error.SystemResources;
        return .{ .attributes = .{
            .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = descriptor,
            .bInheritHandle = 0,
        } };
    }

    pub fn deinit(security: *UserSecurity) void {
        _ = win32.LocalFree(security.attributes.lpSecurityDescriptor);
        security.* = undefined;
    }
};

/// Makes a listening instance. The first instance (`first`) refuses a name that exists; later
/// instances (one per waiting client) join the server's own pipe. The DACL grants access to
/// the server's user only.
pub fn listen(name: [:0]const u16, first: bool) Error!HANDLE {
    var security = try UserSecurity.init();
    defer security.deinit();

    var open_mode = win32.PIPE_ACCESS_DUPLEX | win32.FILE_FLAG_OVERLAPPED;
    if (first) open_mode |= win32.FILE_FLAG_FIRST_PIPE_INSTANCE;
    const handle = win32.CreateNamedPipeW(
        name,
        open_mode,
        win32.PIPE_TYPE_BYTE | win32.PIPE_READMODE_BYTE | win32.PIPE_WAIT |
            win32.PIPE_REJECT_REMOTE_CLIENTS,
        win32.PIPE_UNLIMITED_INSTANCES,
        OUT_BUFFER,
        IN_BUFFER,
        0,
        &security.attributes,
    );
    if (handle == win32.INVALID_HANDLE_VALUE) {
        return switch (win32.GetLastError()) {
            win32.ERROR_ACCESS_DENIED => error.PipeNameTaken,
            else => error.SystemResources,
        };
    }
    return handle;
}

pub const AcceptStart = enum {
    /// The completion arrives through the loop.
    pending,
    /// A client connected before the call; no completion arrives.
    connected,
};

/// Starts an overlapped accept on a listening instance associated with the loop.
pub fn accept_start(handle: HANDLE, overlapped: *win32.OVERLAPPED) Error!AcceptStart {
    overlapped.* = .{ .hEvent = overlapped.hEvent };
    if (win32.ConnectNamedPipe(handle, overlapped) != 0) return .pending;
    return switch (win32.GetLastError()) {
        win32.ERROR_IO_PENDING => .pending,
        // A client can open and close before ConnectNamedPipe. Hand off the instance
        // so the caller can retire it and give the next client a fresh one.
        win32.ERROR_PIPE_CONNECTED, win32.ERROR_NO_DATA => .connected,
        else => error.SystemResources,
    };
}

/// The server's check of a connected client: false means close the instance with no reply.
/// A client of the same user in another logon session (an ssh logon, with the host in the
/// console session) fails it: that logon's process object grants this logon no query access
/// (OpenProcess gives ERROR_ACCESS_DENIED), so its user does not read and the check fails
/// closed; the client sees "initialize: Closed". This stays: the host serves only a user that
/// it can prove. Reading the client's token instead needs ImpersonateNamedPipeClient, which
/// works only after the first read from the pipe.
pub fn client_is_same_user(handle: HANDLE) Error!bool {
    var pid: win32.ULONG = 0;
    if (win32.GetNamedPipeClientProcessId(handle, &pid) == 0) return error.SystemResources;
    return process_id_is_same_user(pid);
}

/// Opens the pipe as a client and checks that the server runs as the same user.
pub fn connect(name: [:0]const u16) Error!HANDLE {
    const handle = win32.CreateFileW(
        name,
        win32.GENERIC_READ | win32.GENERIC_WRITE,
        0,
        null,
        win32.OPEN_EXISTING,
        win32.FILE_FLAG_OVERLAPPED | win32.SECURITY_SQOS_PRESENT | win32.SECURITY_IDENTIFICATION,
        null,
    );
    if (handle == win32.INVALID_HANDLE_VALUE) {
        return switch (win32.GetLastError()) {
            win32.ERROR_FILE_NOT_FOUND, win32.ERROR_PATH_NOT_FOUND => error.NotFound,
            win32.ERROR_PIPE_BUSY => error.Busy,
            win32.ERROR_ACCESS_DENIED => error.OtherUser,
            else => error.SystemResources,
        };
    }
    errdefer _ = win32.CloseHandle(handle);
    var pid: win32.ULONG = 0;
    if (win32.GetNamedPipeServerProcessId(handle, &pid) == 0) return error.SystemResources;
    if (!try process_id_is_same_user(pid)) return error.OtherUser;
    return handle;
}

pub fn close(handle: HANDLE) void {
    _ = win32.CloseHandle(handle);
}

test "named pipe: the name holds the user SID and 16 hex digits of the state root hash" {
    // no reference test: `git grep -n -i 'named pipe\|pipe_name' a0301b53d -- src` finds only
    // library_roots.odin:238 (a stat comment); the hex is from `shasum -a 256` of the root.
    const sid = std.unicode.utf8ToUtf16LeStringLiteral("S-1-5-21-1-2-3-1001");
    const name = try format_name(sid, "C:\\Users\\dev\\.ymir");
    const want = std.unicode.utf8ToUtf16LeStringLiteral(
        "\\\\.\\pipe\\ymir-S-1-5-21-1-2-3-1001-d1d8c2a6f28ec06d",
    );
    try std.testing.expectEqualSlices(u16, want, name.slice());
    const long: [SID_TEXT_MAX + 1]u16 = @splat('1');
    try std.testing.expectError(error.NameTooLong, format_name(&long, "/state"));
}

test "named pipe: the Windows code is analyzed by a Windows build" {
    // Runtime tests need Windows and are deferred; this keeps the code type-checked.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    _ = &name_for;
    _ = &listen;
    _ = &accept_start;
    _ = &client_is_same_user;
    _ = &connect;
    _ = &close;
}
