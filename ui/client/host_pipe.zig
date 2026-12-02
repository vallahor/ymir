//! The client side of the host's Windows transport. A host on Windows listens on a named pipe
//! that only its own user can open: `\\.\pipe\ymir-<user SID>-<first 16 hex digits of the
//! SHA-256 of the real state folder path>` (`server/src/loop/named_pipe.zig` makes it). The
//! client imports no server code, so it computes the same name here. It also checks that the
//! process that serves the pipe runs as the same user, so a pipe that another user made first
//! gets no request.

const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

pub const PIPE_PREFIX = "\\\\.\\pipe\\";
/// The longest pipe name in UTF-8 bytes; the server's limit is 256 UTF-16 units of ASCII.
pub const NAME_BYTES_MAX = 256;
const SID_TEXT_MAX = 184;
/// Room for a TOKEN_USER and the largest SID (68 bytes).
const TOKEN_USER_BYTES = 128;
/// The wait between two checks of the pipe for bytes: the pipe has no handle that the client's
/// timed read can wait on (std leaves an overlapped read pending after its timeout).
pub const POLL_MS = 2;

pub const ConnectError = error{
    FileNotFound,
    WouldBlock,
    AccessDenied,
    SystemResources,
    SocketPathTooLong,
};

/// The state folder of the socket path `STATE/run/host/server.sock` (either separator); null
/// when `path` has another shape.
pub fn state_of_socket(path: []const u8) ?[]const u8 {
    const tail = "run/host/server.sock";
    if (path.len <= tail.len) return null;
    const end = path[path.len - tail.len ..];
    for (end, tail) |byte, want| {
        const same = if (want == '/') byte == '/' or byte == '\\' else byte == want;
        if (!same) return null;
    }
    const before = path[0 .. path.len - tail.len];
    const last = before[before.len - 1];
    if (last != '/' and last != '\\') return null;
    if (before.len == 1) return before;
    return before[0 .. before.len - 1];
}

/// The pipe name for the SID text `sid` and the real state folder path `state_root`.
pub fn format_name(
    buffer: []u8,
    sid: []const u8,
    state_root: []const u8,
) error{NameTooLong}![]const u8 {
    if (sid.len > SID_TEXT_MAX) return error.NameTooLong;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(state_root, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    return std.mem.print(buffer, PIPE_PREFIX ++ "ymir-{s}-{s}", .{ sid, &hex }) catch
        error.NameTooLong;
}

/// The pipe name of the host for `path`: `path` itself when it names a pipe (a host's ready
/// line), else the name of the state folder of the socket path `path`.
pub fn name_for(io: Io, buffer: []u8, path: []const u8) ConnectError![]const u8 {
    comptime std.debug.assert(is_windows);
    if (std.mem.startsWith(u8, path, PIPE_PREFIX)) {
        if (path.len > buffer.len) return error.SocketPathTooLong;
        @memcpy(buffer[0..path.len], path);
        return buffer[0..path.len];
    }
    const state = state_of_socket(path) orelse return error.FileNotFound;
    var real_buffer: [std.fs.max_path_bytes]u8 = undefined;
    // No state folder: no host made a pipe for it yet.
    const real_len = std.Io.Dir.cwd().realPathFile(io, state, &real_buffer) catch
        return error.FileNotFound;
    const real = display_path(real_buffer[0..real_len]);
    var own: TokenUser = .{};
    try process_user(GetCurrentProcess(), &own);
    var sid_wide: ?[*:0]u16 = null;
    if (ConvertSidToStringSidW(own.sid(), &sid_wide) == 0) return error.SystemResources;
    defer _ = LocalFree(sid_wide);
    var sid_buffer: [SID_TEXT_MAX * 3]u8 = undefined;
    const wide = std.mem.span(sid_wide.?);
    if (wide.len > SID_TEXT_MAX) return error.SocketPathTooLong;
    const sid_len = std.unicode.utf16LeToUtf8(&sid_buffer, wide) catch
        return error.SystemResources;
    return format_name(buffer, sid_buffer[0..sid_len], real) catch error.SocketPathTooLong;
}

/// The host writes its state root as a display path: `\\?\C:\x` is `C:\x`. A UNC root keeps its
/// prefix here, so the name differs and the client starts its own host.
fn display_path(path: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, "\\\\?\\UNC\\")) return path;
    if (std.mem.startsWith(u8, path, "\\\\?\\")) return path[4..];
    return path;
}

/// Opens the pipe `name` (UTF-8) and checks that its server runs as this process's user.
pub fn connect(name: []const u8) ConnectError!Io.File {
    comptime std.debug.assert(is_windows);
    var wide: [NAME_BYTES_MAX + 1]u16 = undefined;
    if (name.len > NAME_BYTES_MAX) return error.SocketPathTooLong;
    const wide_len = std.unicode.utf8ToUtf16Le(wide[0..NAME_BYTES_MAX], name) catch
        return error.FileNotFound;
    wide[wide_len] = 0;
    const handle = CreateFileW(
        wide[0..wide_len :0],
        GENERIC_READ | GENERIC_WRITE,
        0,
        null,
        OPEN_EXISTING,
        FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) {
        return switch (GetLastError()) {
            ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.FileNotFound,
            ERROR_PIPE_BUSY => error.WouldBlock,
            ERROR_ACCESS_DENIED => error.AccessDenied,
            else => error.SystemResources,
        };
    }
    errdefer _ = CloseHandle(handle);
    var pid: u32 = 0;
    if (GetNamedPipeServerProcessId(handle, &pid) == 0) return error.SystemResources;
    if (!try process_id_is_same_user(pid)) return error.AccessDenied;
    // FILE_FLAG_OVERLAPPED: std reads and writes the handle with an APC and waits for it.
    return .{ .handle = handle, .flags = .{ .nonblocking = true } };
}

/// The bytes the pipe holds now; error.Closed when the host closed its end.
pub fn available(file: Io.File) error{Closed}!u32 {
    comptime std.debug.assert(is_windows);
    var count: u32 = 0;
    if (PeekNamedPipe(file.handle, null, 0, null, &count, null) == 0) return error.Closed;
    return count;
}

const TokenUser = struct {
    bytes: [TOKEN_USER_BYTES]u8 align(@alignOf(usize)) = undefined,

    fn sid(token_user: *TokenUser) *anyopaque {
        const user: *SID_AND_ATTRIBUTES = @ptrCast(&token_user.bytes);
        return user.Sid.?;
    }
};

fn process_user(process: windows.HANDLE, out: *TokenUser) ConnectError!void {
    var token: ?windows.HANDLE = null;
    if (OpenProcessToken(process, TOKEN_QUERY, &token) == 0) return error.SystemResources;
    defer _ = CloseHandle(token.?);
    var size: u32 = 0;
    const user_class: c_int = 1;
    if (GetTokenInformation(token.?, user_class, &out.bytes, out.bytes.len, &size) == 0)
        return error.SystemResources;
}

fn process_id_is_same_user(pid: u32) ConnectError!bool {
    var own: TokenUser = .{};
    try process_user(GetCurrentProcess(), &own);
    const process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) orelse return false;
    defer _ = CloseHandle(process);
    var peer: TokenUser = .{};
    // A server whose user does not read is not the same user.
    process_user(process, &peer) catch return false;
    return EqualSid(own.sid(), peer.sid()) != 0;
}

// The Windows SDK declarations this file calls (winbase.h, fileapi.h, namedpipeapi.h,
// processthreadsapi.h, securitybaseapi.h, sddl.h), with their exact signatures.
const ERROR_FILE_NOT_FOUND: u32 = 2;
const ERROR_PATH_NOT_FOUND: u32 = 3;
const ERROR_ACCESS_DENIED: u32 = 5;
const ERROR_PIPE_BUSY: u32 = 231;
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;
const OPEN_EXISTING: u32 = 3;
const FILE_FLAG_OVERLAPPED: u32 = 0x4000_0000;
const SECURITY_IDENTIFICATION: u32 = 0x0001_0000;
const SECURITY_SQOS_PRESENT: u32 = 0x0010_0000;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const TOKEN_QUERY: u32 = 0x0008;

const SID_AND_ATTRIBUTES = extern struct {
    Sid: ?*anyopaque,
    Attributes: u32,
};

extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn LocalFree(hMem: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: u32,
    dwShareMode: u32,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: u32,
    dwFlagsAndAttributes: u32,
    hTemplateFile: ?windows.HANDLE,
) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn GetNamedPipeServerProcessId(
    Pipe: windows.HANDLE,
    ServerProcessId: *u32,
) callconv(.winapi) c_int;
extern "kernel32" fn PeekNamedPipe(
    hNamedPipe: windows.HANDLE,
    lpBuffer: ?*anyopaque,
    nBufferSize: u32,
    lpBytesRead: ?*u32,
    lpTotalBytesAvail: ?*u32,
    lpBytesLeftThisMessage: ?*u32,
) callconv(.winapi) c_int;
extern "kernel32" fn OpenProcess(
    dwDesiredAccess: u32,
    bInheritHandle: c_int,
    dwProcessId: u32,
) callconv(.winapi) ?windows.HANDLE;
extern "advapi32" fn OpenProcessToken(
    ProcessHandle: windows.HANDLE,
    DesiredAccess: u32,
    TokenHandle: *?windows.HANDLE,
) callconv(.winapi) c_int;
extern "advapi32" fn GetTokenInformation(
    TokenHandle: windows.HANDLE,
    TokenInformationClass: c_int,
    TokenInformation: ?*anyopaque,
    TokenInformationLength: u32,
    ReturnLength: *u32,
) callconv(.winapi) c_int;
extern "advapi32" fn EqualSid(pSid1: *anyopaque, pSid2: *anyopaque) callconv(.winapi) c_int;
extern "advapi32" fn ConvertSidToStringSidW(
    Sid: *anyopaque,
    StringSid: *?[*:0]u16,
) callconv(.winapi) c_int;

test "host pipe: the name holds the user SID and 16 hex digits of the state root hash" {
    // no reference test: `git grep -n -i 'named pipe\|pipe_name' a0301b53d -- src` finds none.
    // The expected name is the server's own, from server/src/loop/named_pipe.zig:254.
    var buffer: [NAME_BYTES_MAX]u8 = undefined;
    const name = try format_name(&buffer, "S-1-5-21-1-2-3-1001", "C:\\Users\\dev\\.ymir");
    try std.testing.expectEqualStrings(
        "\\\\.\\pipe\\ymir-S-1-5-21-1-2-3-1001-d1d8c2a6f28ec06d",
        name,
    );
    const long: [SID_TEXT_MAX + 1]u8 = @splat('1');
    try std.testing.expectError(error.NameTooLong, format_name(&buffer, &long, "/state"));
}

test "host pipe: the state folder of a socket path takes either separator" {
    // no reference test: the reference has no Windows transport (same search as above).
    const windows_path = "C:\\ymir\\state\\run\\host\\server.sock";
    try std.testing.expectEqualStrings("C:\\ymir\\state", state_of_socket(windows_path).?);
    try std.testing.expectEqualStrings("C:\\s", state_of_socket("C:\\s/run/host/server.sock").?);
    try std.testing.expectEqualStrings("/s", state_of_socket("/s/run/host/server.sock").?);
    try std.testing.expectEqual(null, state_of_socket("/s/run/host/other.sock"));
    try std.testing.expectEqual(null, state_of_socket("/srun/host/server.sock"));
    try std.testing.expectEqual(null, state_of_socket("run/host/server.sock"));
}
