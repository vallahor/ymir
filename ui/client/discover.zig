//! How a client finds the host: the socket of the state folder, or a host it starts. A started
//! host prints `ready unix:PATH` when its socket listens.

const std = @import("std");
const builtin = @import("builtin");
const client_module = @import("client.zig");
const wire = @import("wire.zig");
const state_paths = @import("state_paths");

const Io = std.Io;
const Client = client_module.Client;

/// A host on Windows listens on a named pipe (`host_pipe.zig`).
pub const READY_PREFIX = if (builtin.os.tag == .windows) "ready pipe:" else "ready unix:";
pub const START_TIMEOUT_MS: u32 = 10_000;
/// The longest line `wait_line` reads.
pub const LINE_BYTES_MAX: u32 = 4096;
/// The lines `wait_line` skips before it gives up.
pub const LINES_MAX: u32 = 256;
/// The arguments after `--host`.
pub const HOST_ARGS_MAX: u32 = 16;
pub const SERVER_NAME = if (builtin.os.tag == .windows) "ymir-server.exe" else "ymir-server";
pub const STATE_ENV = "YMIR_STATE_DIR";
pub const HOST_MODE_ENV = "YMIR_HOST_MODE";
/// The longest real path of a project root that `project_of` resolves.
const ROOT_BYTES_MAX = 4096;

/// Closed set of client-to-host connection topologies.
pub const HostMode = enum {
    /// Private per-instance host (`--ephemeral --exit-with-parent`) with an isolated socket.
    ephemeral,
    /// Shared daemon at `STATE/run/host/server.sock`.
    shared,
};

/// Resolves the host mode from `YMIR_HOST_MODE`: `"shared"` selects `.shared`, unset or
/// `"ephemeral"` selects `.ephemeral` (the default).
pub fn host_mode_from_env(environ_map: *const std.process.Environ.Map) HostMode {
    const raw = environ_map.get(HOST_MODE_ENV) orelse return .ephemeral;
    return std.meta.stringToEnum(HostMode, raw) orelse .ephemeral;
}

pub const WaitLineError = error{ Timeout, Closed, LineTooLong, TooManyLines, ConcurrencyUnavailable, Canceled };

/// The host socket of the state layout: `STATE/run/host/server.sock`. STATE is YMIR_STATE_DIR,
/// else `~/.ymir` (macOS, Linux) or `%LOCALAPPDATA%\ymir` (Windows).
pub const SocketPathError = error{ NoStateFolder, NoSpaceLeft, RealUserStateInTest };

pub fn default_socket_path(
    buffer: []u8,
    environ_map: *const std.process.Environ.Map,
) SocketPathError![]const u8 {
    const separator: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var state_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const state_dir: []const u8 = blk: {
        if (environ_map.get(STATE_ENV)) |state| {
            if (state.len > 0) break :blk state;
        }
        if (builtin.os.tag == .windows) {
            const local = environ_map.get("LOCALAPPDATA") orelse return error.NoStateFolder;
            if (local.len == 0) return error.NoStateFolder;
            break :blk try std.mem.print(&state_buf, "{s}\\ymir", .{local});
        }
        const home = environ_map.get("HOME") orelse return error.NoStateFolder;
        if (home.len == 0) return error.NoStateFolder;
        break :blk try std.mem.print(&state_buf, "{s}/.ymir", .{home});
    };
    const harness_set = environ_map.get(state_paths.HARNESS_ENV) != null or
        state_paths.has_harness_env();
    if (state_paths.should_refuse_real_user_state(builtin.is_test, harness_set)) {
        var scratch: [16 * 1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        state_paths.refuse_real_user_state_for_path(
            fba.allocator(),
            .native,
            state_dir,
        ) catch |err| switch (err) {
            error.OutOfMemory => {
                var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
                defer arena.deinit();
                state_paths.refuse_real_user_state_for_path(
                    arena.allocator(),
                    .native,
                    state_dir,
                ) catch return error.RealUserStateInTest;
            },
            else => return error.RealUserStateInTest,
        };
    }
    return std.mem.print(
        buffer,
        "{s}{c}run{c}host{c}server.sock",
        .{ state_dir, separator, separator, separator },
    );
}

pub const FolderError = error{ NoSuchFolder, NotAFolder, Unreadable };

/// The real path of the folder at `path`, in `buffer`: the project folder a client names.
pub fn real_folder(io: Io, path: []const u8, buffer: []u8) FolderError![]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.NoSuchFolder,
        error.NotDir => return error.NotAFolder,
        else => return error.Unreadable,
    };
    defer dir.close(io);
    const length = dir.realPath(io, buffer) catch return error.Unreadable;
    return buffer[0..length];
}

/// The line a client prints when `real_folder` fails, with no newline.
pub fn folder_error_text(buffer: []u8, path: []const u8, err: FolderError) []const u8 {
    const text = switch (err) {
        error.NoSuchFolder => std.mem.print(buffer, "no such folder: {s}", .{path}),
        error.NotAFolder => std.mem.print(buffer, "not a folder: {s}", .{path}),
        error.Unreadable => std.mem.print(buffer, "the folder {s} cannot be read", .{path}),
    };
    return text catch buffer[0..0];
}

const GUI_CURRENT_DIR = "gui-current";
const GUI_RELEASE_PREFIX = "gui-release-";
const MACOS_APP_SUFFIX = "/Contents/MacOS";
const MACOS_SUBDIR = "/MacOS";

const DEFAULT_SYSTEM_DIRS: []const []const u8 = switch (builtin.os.tag) {
    .macos => &.{ "/opt/homebrew/bin", "/usr/local/bin" },
    .linux => &.{ "/usr/local/bin", "/usr/bin" },
    else => &.{},
};

const win_env = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetEnvironmentVariableW(
        lpName: [*:0]const u16,
        lpBuffer: ?[*]u16,
        nSize: u32,
    ) callconv(.winapi) u32;
} else struct {};

pub const SearchOptions = struct {
    exe_dir: []const u8,
    path_env: ?[]const u8 = null,
    home_dir: ?[]const u8 = null,
    local_app_data: ?[]const u8 = null,
    system_dirs: []const []const u8 = &.{},
};

fn is_executable_file(io: Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    if (stat.kind != .file) return false;
    if (comptime builtin.os.tag != .windows) {
        std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    }
    return true;
}

fn join_server(dir: []const u8, buffer: []u8) error{NoSpaceLeft}![]const u8 {
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    const trimmed = std.mem.trimEnd(u8, dir, "/\\");
    if (trimmed.len == 0) {
        return std.mem.print(buffer, "{c}{s}", .{ sep, SERVER_NAME });
    }
    return std.mem.print(buffer, "{s}{c}{s}", .{ trimmed, sep, SERVER_NAME });
}

fn env_posix(name: [:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    return std.mem.span(raw);
}

fn env_windows(comptime name: []const u8, out: []u8) ?[]const u8 {
    var wide: [8192]u16 = undefined;
    const wname = std.unicode.utf8ToUtf16LeStringLiteral(name);
    const len = win_env.GetEnvironmentVariableW(wname, &wide, wide.len);
    if (len == 0 or len >= wide.len) return null;
    const written = std.unicode.utf16LeToUtf8(out, wide[0..len]) catch return null;
    return out[0..written];
}

/// Resolves the ymir-server executable in strict order:
/// 1. `<exe_dir>/<SERVER_NAME>`
/// 2. Dev split-release sibling (`<parent>/current/` then `<parent>/release-<sha>/`)
/// 3. macOS `.app` bundle siblings (`<Contents>/Helpers/` then `<Contents>/Resources/`)
/// 4. Published installs: absolute `PATH` entries, user bin (`$HOME/.local/bin` or
///    `%LOCALAPPDATA%\Ymir`), and `system_dirs`
/// 5. Fallback `<exe_dir>/<SERVER_NAME>` when none exist
pub fn resolve_server(
    io: Io,
    opts: SearchOptions,
    buffer: []u8,
) error{NoSpaceLeft}![]const u8 {
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';

    // 1. Direct sibling next to the running binary.
    const direct = try join_server(opts.exe_dir, buffer);
    if (is_executable_file(io, direct)) return direct;

    // 2. Dev split-release sibling (gui-current or gui-release-<sha>).
    const base = std.fs.path.basename(opts.exe_dir);
    const is_gui_current = std.mem.eql(u8, base, GUI_CURRENT_DIR);
    const is_gui_release = std.mem.startsWith(u8, base, GUI_RELEASE_PREFIX);
    if (is_gui_current or is_gui_release) {
        if (std.fs.path.dirname(opts.exe_dir)) |parent| {
            const current = try std.mem.print(
                buffer,
                "{s}{c}current{c}{s}",
                .{ parent, sep, sep, SERVER_NAME },
            );
            if (is_executable_file(io, current)) return current;

            if (is_gui_release) {
                const sha = base[GUI_RELEASE_PREFIX.len..];
                if (sha.len > 0) {
                    const release = try std.mem.print(
                        buffer,
                        "{s}{c}release-{s}{c}{s}",
                        .{ parent, sep, sha, sep, SERVER_NAME },
                    );
                    if (is_executable_file(io, release)) return release;
                }
            }
        }
    }

    // 3. macOS .app bundle siblings (<App>.app/Contents/MacOS -> Helpers, Resources).
    const trimmed_exe = std.mem.trimEnd(u8, opts.exe_dir, "/");
    if (std.mem.endsWith(u8, trimmed_exe, MACOS_APP_SUFFIX)) {
        const contents = trimmed_exe[0 .. trimmed_exe.len - MACOS_SUBDIR.len];
        const helpers = try std.mem.print(buffer, "{s}/Helpers/{s}", .{ contents, SERVER_NAME });
        if (is_executable_file(io, helpers)) return helpers;
        const resources = try std.mem.print(
            buffer,
            "{s}/Resources/{s}",
            .{ contents, SERVER_NAME },
        );
        if (is_executable_file(io, resources)) return resources;
    }

    // 4a. Absolute directories in PATH (skip relative and empty entries for safety).
    if (opts.path_env) |path_env| {
        var it = std.mem.splitScalar(u8, path_env, std.fs.path.delimiter);
        while (it.next()) |entry| {
            if (entry.len == 0 or !std.fs.path.isAbsolute(entry)) continue;
            const candidate = join_server(entry, buffer) catch continue;
            if (is_executable_file(io, candidate)) return candidate;
        }
    }

    // 4b. Standard user install folder.
    if (comptime builtin.os.tag == .windows) {
        if (opts.local_app_data) |local| {
            if (std.fs.path.isAbsolute(local)) {
                const trimmed = std.mem.trimEnd(u8, local, "/\\");
                const cand = std.mem.print(
                    buffer,
                    "{s}\\Ymir\\{s}",
                    .{ trimmed, SERVER_NAME },
                ) catch null;
                if (cand) |path| if (is_executable_file(io, path)) return path;
            }
        }
    } else {
        if (opts.home_dir) |home| {
            if (std.fs.path.isAbsolute(home)) {
                const trimmed = std.mem.trimEnd(u8, home, "/");
                const cand = std.mem.print(
                    buffer,
                    "{s}/.local/bin/{s}",
                    .{ trimmed, SERVER_NAME },
                ) catch null;
                if (cand) |path| if (is_executable_file(io, path)) return path;
            }
        }
    }

    // 4c. Standard system install folders.
    for (opts.system_dirs) |dir| {
        if (dir.len == 0 or !std.fs.path.isAbsolute(dir)) continue;
        const candidate = join_server(dir, buffer) catch continue;
        if (is_executable_file(io, candidate)) return candidate;
    }

    // 5. Fallback so missing-server diagnostics name <exe_dir>/<SERVER_NAME>.
    return join_server(opts.exe_dir, buffer);
}

/// The ymir-server binary next to this program's binary, in a sibling release or bundle folder,
/// or in a published user/system install location.
pub fn server_next_to_self(
    io: Io,
    buffer: []u8,
) (std.process.ExecutablePathError || error{NoSpaceLeft})![]const u8 {
    var dir_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try std.process.executableDirPath(io, &dir_buffer);
    if (comptime builtin.os.tag == .windows) {
        var path_buf: [8192]u8 = undefined;
        var local_buf: [std.fs.max_path_bytes]u8 = undefined;
        return resolve_server(io, .{
            .exe_dir = dir_buffer[0..length],
            .path_env = env_windows("PATH", &path_buf),
            .local_app_data = env_windows("LOCALAPPDATA", &local_buf),
            .system_dirs = DEFAULT_SYSTEM_DIRS,
        }, buffer);
    }
    return resolve_server(io, .{
        .exe_dir = dir_buffer[0..length],
        .path_env = env_posix("PATH"),
        .home_dir = env_posix("HOME"),
        .system_dirs = DEFAULT_SYSTEM_DIRS,
    }, buffer);
}

/// The project of `folder` (a real path): the one whose root holds it, the deepest when roots
/// nest. A root compares by its real path (macOS: `/tmp` is `/private/tmp`).
pub fn project_of(io: Io, projects: []const wire.ProjectRef, folder: []const u8) ?wire.ProjectRef {
    var found: ?wire.ProjectRef = null;
    var found_len: usize = 0;
    for (projects) |project| {
        var root_buffer: [ROOT_BYTES_MAX]u8 = undefined;
        // A root the client cannot resolve (gone, no access) compares as the host wrote it.
        const root_len = std.Io.Dir.cwd().realPathFile(io, project.root, &root_buffer) catch 0;
        const root = if (root_len > 0) root_buffer[0..root_len] else project.root;
        if (!is_within(folder, root)) continue;
        if (found != null and found_len >= root.len) continue;
        found = project;
        found_len = root.len;
    }
    return found;
}

pub fn is_within(folder: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    if (!std.mem.startsWith(u8, folder, root)) return false;
    if (folder.len == root.len) return true;
    return folder[root.len] == '/' or root[root.len - 1] == '/';
}

/// A host process this client started.
pub const Host = struct {
    child: std.process.Child,
    socket_path_buffer: [client_module.SOCKET_PATH_BYTES_MAX]u8 = undefined,
    socket_path_len: u8 = 0,

    pub fn socket_path(host: *const Host) []const u8 {
        return host.socket_path_buffer[0..host.socket_path_len];
    }

    /// Asks the host to stop (closes its parent-exit pipe if any, sends SIGTERM on POSIX so it
    /// ends its runners and exits 0) and waits for it.
    pub fn stop(host: *Host, io: Io) std.process.Child.WaitError!std.process.Child.Term {
        if (host.child.stdin) |stdin| {
            stdin.close(io);
            host.child.stdin = null;
        }
        if (builtin.os.tag == .windows) {
            host.child.kill(io);
            return .{ .unknown = 0 };
        } else {
            const pid = host.child.id orelse return .{ .unknown = 0 };
            std.posix.kill(pid, .TERM) catch |err| switch (err) {
                error.ProcessNotFound => {},
                error.PermissionDenied, error.Unexpected => {
                    host.child.kill(io);
                    return .{ .unknown = 0 };
                },
            };
            return host.child.wait(io);
        }
    }
};

pub const STDERR_BYTES_MAX = 2048;
const STDERR_READS_MAX = 4096;

pub const StartDiagnostics = struct {
    bytes: [STDERR_BYTES_MAX]u8 = undefined,
    len: u32 = 0,

    pub fn tail(diagnostics: *const StartDiagnostics) []const u8 {
        return std.mem.trim(u8, diagnostics.bytes[0..diagnostics.len], " \t\r\n");
    }

    fn read(io: Io, file: Io.File, deadline: Io.Timeout) StartDiagnostics {
        var result: StartDiagnostics = .{};
        var buffer: [STDERR_BYTES_MAX]u8 = undefined;
        for (0..STDERR_READS_MAX) |_| {
            var vectors = [1][]u8{&buffer};
            const operation = io.operateTimeout(.{
                .file_read_streaming = .{ .file = file, .data = &vectors },
            }, deadline) catch break;
            const count = operation.file_read_streaming catch break;
            if (count == 0) break;
            const keep = @min(result.len, result.bytes.len - count);
            @memmove(result.bytes[0..keep], result.bytes[result.len - keep .. result.len]);
            @memcpy(result.bytes[keep..][0..count], buffer[0..count]);
            result.len = @intCast(keep + count);
        }
        return result;
    }
};

pub const StartOptions = struct {
    /// The ymir-server binary.
    server_path: []const u8,
    /// The arguments after `--host`.
    args: []const []const u8 = &.{},
    /// Null: this process's environment.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Null: this process's working folder.
    cwd: ?[]const u8 = null,
    timeout_ms: u32 = START_TIMEOUT_MS,
    diagnostics: ?*StartDiagnostics = null,
    /// End the started host when this process exits: passes `--exit-with-parent` and keeps the
    /// host's stdin pipe open until `Host.stop` or process exit.
    exit_with_parent: bool = false,
};

pub const StartError = std.process.SpawnError || WaitLineError || error{ TooManyArgs, SocketPathTooLong };

/// The error name alone does not say which file is missing: the diagnostics name it.
fn note_missing(diagnostics: *StartDiagnostics, server_path: []const u8) void {
    const name = std.fs.path.basename(server_path);
    const text = std.mem.print(&diagnostics.bytes, "{s} not found next to ymir ({s})", .{
        name, server_path,
    }) catch "";
    diagnostics.len = @intCast(text.len);
}

/// Windows: `std.process.spawn` calls CreateProcessW with bInheritHandles set, so the child
/// gets every inheritable handle of this process. The standard handles that this process got
/// from its caller (an ssh or a shell pipe) are often inheritable. A host that holds them keeps
/// the caller's pipe open after this process exits, and the caller waits for its end forever.
/// The host gets its own standard handles (`.ignore`, `.pipe`), so these stay out of the spawn.
/// The reference passes only the child's stdio with PROC_THREAD_ATTRIBUTE_HANDLE_LIST
/// (src/spawn/session_windows.odin:44-46 at a0301b53d); std has no option for that list.
const StdHandlesHidden = struct {
    const COUNT = 3;
    /// A handle whose inherit flag `hide` cleared, else null.
    handles: [COUNT]?std.os.windows.HANDLE = @splat(null),
    flags: [COUNT]std.os.windows.OBJECT.HANDLE_FLAG = @splat(.{}),

    /// A handle that cannot be read or changed keeps its flags: the spawn then runs as before.
    fn hide() StdHandlesHidden {
        var hidden: StdHandlesHidden = .{};
        if (builtin.os.tag != .windows) return hidden;
        const windows = std.os.windows;
        const parameters = windows.peb().ProcessParameters;
        const standard = [COUNT]?windows.HANDLE{
            parameters.hStdInput,
            parameters.hStdOutput,
            parameters.hStdError,
        };
        for (standard, 0..) |maybe_handle, index| {
            const handle = maybe_handle orelse continue;
            var flag: windows.OBJECT.HANDLE_FLAG = .{};
            const size = @sizeOf(windows.OBJECT.HANDLE_FLAG);
            if (windows.ntdll.NtQueryObject(handle, .HandleFlag, &flag, size, null) != .SUCCESS)
                continue;
            // The same handle in two slots: the first slot cleared it and restores it.
            if (!flag.INHERIT) continue;
            var private = flag;
            private.INHERIT = false;
            const set = windows.ntdll.NtSetInformationObject(handle, .HandleFlag, &private, size);
            if (set != .SUCCESS) continue;
            hidden.handles[index] = handle;
            hidden.flags[index] = flag;
        }
        return hidden;
    }

    fn restore(hidden: *const StdHandlesHidden) void {
        if (builtin.os.tag != .windows) return;
        const windows = std.os.windows;
        for (hidden.handles, &hidden.flags) |maybe_handle, *flag| {
            const handle = maybe_handle orelse continue;
            const size = @sizeOf(windows.OBJECT.HANDLE_FLAG);
            // A failure leaves the handle private: a later child with `.inherit` gets no such
            // stream, and nothing else changes.
            _ = windows.ntdll.NtSetInformationObject(handle, .HandleFlag, flag, size);
        }
    }
};

/// Starts `ymir-server --host ARGS` and waits for its ready line.
pub fn start_host(io: Io, options: StartOptions) StartError!Host {
    if (options.args.len > HOST_ARGS_MAX) return error.TooManyArgs;
    var argv_buffer: [HOST_ARGS_MAX + 3][]const u8 = undefined;
    argv_buffer[0] = options.server_path;
    argv_buffer[1] = "--host";
    var argc: usize = 2;
    if (options.exit_with_parent) {
        argv_buffer[argc] = "--exit-with-parent";
        argc += 1;
    }
    @memcpy(argv_buffer[argc..][0..options.args.len], options.args);
    argc += options.args.len;
    // no reference test: the hang needs a Windows caller whose standard handles are an
    // inheritable pipe; the proof is `ymir-server -p` over ssh on the Windows VM, before and
    // after (.ymir/local/runs/yw_836e9d227283ef65/wt-report.md).
    const hidden: StdHandlesHidden = .hide();
    defer hidden.restore();
    var host: Host = .{
        .child = std.process.spawn(io, .{
            .argv = argv_buffer[0..argc],
            .environ_map = options.environ_map,
            .cwd = if (options.cwd) |cwd| .{ .path = cwd } else .inherit,
            .stdin = if (options.exit_with_parent) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = if (options.diagnostics != null) .pipe else .ignore,
            // Its own process group: the hang-up of the client's terminal goes to the terminal's
            // foreground group, and the host outlives the client that started it.
            .pgid = if (builtin.os.tag == .windows) null else 0,
        }) catch |err| switch (err) {
            error.FileNotFound => {
                const diagnostics = options.diagnostics orelse return err;
                note_missing(diagnostics, options.server_path);
                return err;
            },
            else => |other| return other,
        },
    };
    errdefer host.child.kill(io);
    var line_buffer: [LINE_BYTES_MAX]u8 = undefined;
    const deadline = timeout_of(io, options.timeout_ms);
    const stdout = host.child.stdout.?;
    const ready = if (options.diagnostics) |diagnostics| read: {
        const stderr = host.child.stderr.?;
        var drain = try io.concurrent(StartDiagnostics.read, .{ io, stderr, deadline });
        const ready = wait_line(io, stdout, READY_PREFIX, &line_buffer, deadline);
        if (ready) |_| {
            _ = drain.cancel(io);
        } else |err| switch (err) {
            // On EOF, let the reader take the final bytes already written by the child.
            error.Closed => diagnostics.* = drain.await(io),
            else => diagnostics.* = drain.cancel(io),
        }
        stderr.close(io);
        host.child.stderr = null;
        break :read ready;
    } else wait_line(io, stdout, READY_PREFIX, &line_buffer, deadline);
    const path = try ready;
    if (path.len > host.socket_path_buffer.len) return error.SocketPathTooLong;
    @memcpy(host.socket_path_buffer[0..path.len], path);
    host.socket_path_len = @intCast(path.len);
    // Nothing reads the host's output after the ready line: a later write gets a closed pipe,
    // never a full one.
    host.child.stdout.?.close(io);
    host.child.stdout = null;
    return host;
}

/// Connects `client` to the host at `socket_path`; when nothing listens there, starts a host
/// with `options` and connects to its socket. Returns the started host, or null.
pub fn connect_or_start(client: *Client, io: Io, socket_path: []const u8, options: StartOptions) (StartError || client_module.ConnectError)!?Host {
    if (client.connect(socket_path)) {
        return null;
    } else |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => {},
        else => |other| return other,
    }
    var host = try start_host(io, options);
    errdefer host.child.kill(io);
    try client.connect(host.socket_path());
    return host;
}

/// Starts a private per-instance ephemeral host (`--ephemeral --exit-with-parent`), connects
/// `client` to its reported socket, and returns the owned `Host` handle.
pub fn start_ephemeral_host(
    client: *Client,
    io: Io,
    options: StartOptions,
) (StartError || client_module.ConnectError)!Host {
    if (options.args.len + 1 > HOST_ARGS_MAX) return error.TooManyArgs;
    var args_buf: [HOST_ARGS_MAX][]const u8 = undefined;
    args_buf[0] = "--ephemeral";
    @memcpy(args_buf[1..][0..options.args.len], options.args);
    var opts = options;
    opts.args = args_buf[0 .. options.args.len + 1];
    opts.exit_with_parent = true;
    var host = try start_host(io, opts);
    errdefer _ = host.stop(io) catch |err| {
        std.log.debug("ephemeral host errdefer stop failed: {t}", .{err});
    };
    try client.connect(host.socket_path());
    return host;
}
/// Reads lines from `file` until one starts with `prefix`; returns the rest of that line,
/// in `buffer`.
pub fn wait_line(io: Io, file: Io.File, prefix: []const u8, buffer: []u8, deadline: Io.Timeout) WaitLineError![]const u8 {
    var start: usize = 0;
    var end: usize = 0;
    var lines: u32 = 0;
    // Each round takes a line or reads at least one byte into a buffer of fixed size.
    for (0..buffer.len + LINES_MAX + 1) |_| {
        if (std.mem.findScalar(u8, buffer[start..end], '\n')) |offset| {
            const line = std.mem.trimEnd(u8, buffer[start .. start + offset], "\r");
            start += offset + 1;
            if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
            lines += 1;
            if (lines == LINES_MAX) return error.TooManyLines;
            continue;
        }
        if (start > 0) {
            @memmove(buffer[0 .. end - start], buffer[start..end]);
            end -= start;
            start = 0;
        }
        if (end == buffer.len) return error.LineTooLong;
        var vectors = [1][]u8{buffer[end..]};
        const result = io.operateTimeout(.{ .file_read_streaming = .{ .file = file, .data = &vectors } }, deadline) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Canceled,
            error.ConcurrencyUnavailable => return error.ConcurrencyUnavailable,
        };
        const count = result.file_read_streaming catch return error.Closed;
        if (count == 0) return error.Closed;
        end += count;
    }
    return error.TooManyLines;
}

pub fn timeout_of(io: Io, timeout_ms: u32) Io.Timeout {
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake } };
    return timeout.toDeadline(io);
}

// no reference test: git grep -Ei 'test.*(cold.connect|start.*stderr)' a0301b53d -- src
test "discover: a failed cold start retains the stderr tail" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "server", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "#!/bin/sh\nprintf 'startup failed\\n' >&2\nexit 1\n");
        try file.setPermissions(io, .fromMode(0o700));
    }
    var buffer: [ROOT_BYTES_MAX]u8 = undefined;
    const path = buffer[0..try tmp.dir.realPathFile(io, "server", &buffer)];
    var diagnostics: StartDiagnostics = .{};
    try std.testing.expectError(error.Closed, start_host(io, .{
        .server_path = path,
        .diagnostics = &diagnostics,
    }));
    try std.testing.expectEqualStrings("startup failed", diagnostics.tail());
}

// no reference test: the reference starts no host process (`git grep -n "next to" a0301b53d --
// src/gui` names no missing server); the user's trial showed only "FileNotFound".
test "discover: a missing server names its file in the diagnostics" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [ROOT_BYTES_MAX]u8 = undefined;
    const folder = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var path_buffer: [ROOT_BYTES_MAX + 16]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}/ymir-server", .{folder});
    var diagnostics: StartDiagnostics = .{};
    try std.testing.expectError(error.FileNotFound, start_host(io, .{
        .server_path = path,
        .diagnostics = &diagnostics,
    }));
    var expected_buffer: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const format = "ymir-server not found next to ymir ({s})";
    const expected = try std.mem.print(&expected_buffer, format, .{path});
    try std.testing.expectEqualStrings(expected, diagnostics.tail());
}

test "discover: host_mode_from_env defaults to ephemeral and honors shared" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(HostMode.ephemeral, host_mode_from_env(&env));
    try env.put(HOST_MODE_ENV, "shared");
    try std.testing.expectEqual(HostMode.shared, host_mode_from_env(&env));
    try env.put(HOST_MODE_ENV, "ephemeral");
    try std.testing.expectEqual(HostMode.ephemeral, host_mode_from_env(&env));
    try env.put(HOST_MODE_ENV, "unknown");
    try std.testing.expectEqual(HostMode.ephemeral, host_mode_from_env(&env));
}

test "discover: a missing folder, a file and a folder" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "p");
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    var base_buffer: [ROOT_BYTES_MAX]u8 = undefined;
    const base = base_buffer[0..try tmp.dir.realPath(io, &base_buffer)];
    var path_buffer: [ROOT_BYTES_MAX]u8 = undefined;
    var buffer: [ROOT_BYTES_MAX]u8 = undefined;
    const missing = try std.mem.print(&path_buffer, "{s}/missing/folder", .{base});
    try std.testing.expectError(error.NoSuchFolder, real_folder(io, missing, &buffer));
    var text_buffer: [ROOT_BYTES_MAX + 32]u8 = undefined;
    const text = folder_error_text(&text_buffer, "/missing/folder", error.NoSuchFolder);
    try std.testing.expectEqualStrings("no such folder: /missing/folder", text);
    const file = try std.mem.print(&path_buffer, "{s}/f", .{base});
    try std.testing.expectError(error.NotAFolder, real_folder(io, file, &buffer));
    const folder = try std.mem.print(&path_buffer, "{s}/p", .{base});
    try std.testing.expect(std.mem.endsWith(u8, try real_folder(io, folder, &buffer), "/p"));
}

test "discover: the default socket path follows the state folder" {
    var environ_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ_map.deinit();
    var buffer: [256]u8 = undefined;
    try std.testing.expectError(error.NoStateFolder, default_socket_path(&buffer, &environ_map));
    if (builtin.os.tag == .windows) {
        try environ_map.put("LOCALAPPDATA", "C:\\Users\\u\\AppData\\Local");
        try std.testing.expectEqualStrings("C:\\Users\\u\\AppData\\Local\\ymir\\run\\host\\server.sock", try default_socket_path(&buffer, &environ_map));
    } else {
        try environ_map.put("HOME", "/home/u");
        try std.testing.expectEqualStrings("/home/u/.ymir/run/host/server.sock", try default_socket_path(&buffer, &environ_map));
        try environ_map.put(STATE_ENV, "/s");
        try std.testing.expectEqualStrings("/s/run/host/server.sock", try default_socket_path(&buffer, &environ_map));
        try environ_map.put(STATE_ENV, "");
        try std.testing.expectEqualStrings("/home/u/.ymir/run/host/server.sock", try default_socket_path(&buffer, &environ_map));
    }
}

test "discover: default_socket_path refuses real account state under harness" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const real_home = try state_paths.account_home(gpa);
    defer gpa.free(real_home);
    const real_state = try std.fs.path.join(gpa, &.{ real_home, state_paths.STATE_FOLDER });
    defer gpa.free(real_state);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("YMIR_PROC_HARNESS", "1");
    try env.put("HOME", "/tmp/private-home");
    try env.put(STATE_ENV, real_state);

    var buffer: [512]u8 = undefined;
    try std.testing.expectError(
        error.RealUserStateInTest,
        default_socket_path(&buffer, &env),
    );

    // Also refused when HOME points to the real account home without YMIR_STATE_DIR.
    _ = env.swapRemove(STATE_ENV);
    try env.put("HOME", real_home);
    try std.testing.expectError(
        error.RealUserStateInTest,
        default_socket_path(&buffer, &env),
    );
}

test "discover: spawned binary with YMIR_PROC_HARNESS refuses real user state" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const test_options = @import("test_options");
    // skip: missing test_options.ymir_server build artifact.
    if (test_options.ymir_server.len == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const real_home = try state_paths.account_home(gpa);
    defer gpa.free(real_home);
    const real_state = try std.fs.path.join(gpa, &.{ real_home, state_paths.STATE_FOLDER });
    defer gpa.free(real_state);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(project);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("HOME", project);
    try env.put("TMPDIR", project);
    try env.put(STATE_ENV, real_state);
    try env.put(state_paths.HARNESS_ENV, "1");

    const server_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.ymir_server, gpa);
    defer gpa.free(server_bin);
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ server_bin, "-p", "hello", project },
        .cwd = .{ .path = project },
        .environ_map = &env,
        .timeout = timeout_of(io, 15_000),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try std.testing.expect(!res.term.eql(.success));
    try std.testing.expect(std.mem.find(u8, res.stderr, "real user state") != null);
}

fn create_fake_server(io: Io, dir: Io.Dir, sub_path: []const u8) !void {
    const file = try dir.createFile(io, sub_path, .{ .permissions = .executable_file });
    file.close(io);
}

test "discover: resolve_server finds bundled server directly in exe_dir" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "bin");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(io, tmp.dir, try std.mem.print(&sub_buf, "bin/{s}", .{SERVER_NAME}));

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 32]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}bin", .{ root, sep });
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const resolved = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);

    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "{s}{c}{s}", .{ exe_dir, sep, SERVER_NAME });
    try std.testing.expectEqualStrings(expected, resolved);
}

test "discover: resolve_server prefers current for gui-release-<sha>" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gui-release-abcd1234");
    try tmp.dir.createDirPath(io, "current");
    try tmp.dir.createDirPath(io, "release-abcd1234");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "current/{s}", .{SERVER_NAME}),
    );
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "release-abcd1234/{s}", .{SERVER_NAME}),
    );

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}gui-release-abcd1234", .{ root, sep });
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const resolved = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);

    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "{s}{c}current{c}{s}",
        .{ root, sep, sep, SERVER_NAME },
    );
    try std.testing.expectEqualStrings(expected, resolved);
}

test "discover: resolve_server falls back to release-<sha> without current" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gui-release-abcd1234");
    try tmp.dir.createDirPath(io, "release-abcd1234");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "release-abcd1234/{s}", .{SERVER_NAME}),
    );

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}gui-release-abcd1234", .{ root, sep });
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const resolved = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);

    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "{s}{c}release-abcd1234{c}{s}",
        .{ root, sep, sep, SERVER_NAME },
    );
    try std.testing.expectEqualStrings(expected, resolved);
}

test "discover: resolve_server resolves gui-current to sibling current" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gui-current");
    try tmp.dir.createDirPath(io, "current");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "current/{s}", .{SERVER_NAME}),
    );

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}gui-current", .{ root, sep });
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const resolved = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);

    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "{s}{c}current{c}{s}",
        .{ root, sep, sep, SERVER_NAME },
    );
    try std.testing.expectEqualStrings(expected, resolved);
}

test "discover: resolve_server checks macOS .app bundle Helpers and Resources" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Ymir.app/Contents/MacOS");
    try tmp.dir.createDirPath(io, "Ymir.app/Contents/Helpers");
    try tmp.dir.createDirPath(io, "Ymir.app/Contents/Resources");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "Ymir.app/Contents/Resources/{s}", .{SERVER_NAME}),
    );

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}/Ymir.app/Contents/MacOS", .{root});
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;

    // Resources is used when Helpers has no server.
    const from_resources = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);
    const exp_res = try std.mem.print(
        &expected_buf,
        "{s}/Ymir.app/Contents/Resources/{s}",
        .{ root, SERVER_NAME },
    );
    try std.testing.expectEqualStrings(exp_res, from_resources);

    // Helpers takes priority over Resources when present.
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "Ymir.app/Contents/Helpers/{s}", .{SERVER_NAME}),
    );
    const from_helpers = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);
    const exp_help = try std.mem.print(
        &expected_buf,
        "{s}/Ymir.app/Contents/Helpers/{s}",
        .{ root, SERVER_NAME },
    );
    try std.testing.expectEqualStrings(exp_help, from_helpers);
}

test "discover: resolve_server checks absolute PATH entries and skips relative or dirs" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    const delim = std.fs.path.delimiter;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "bad_dir_entry/ymir-server");
    try tmp.dir.createDirPath(io, "good_bin");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "good_bin/{s}", .{SERVER_NAME}),
    );

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 32]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}app", .{ root, sep });
    var path_buf: [ROOT_BYTES_MAX * 2 + 128]u8 = undefined;
    const path_env = try std.mem.print(
        &path_buf,
        ".{c}relative/bin{c}{s}{c}bad_dir_entry{c}{s}{c}good_bin",
        .{ delim, delim, root, sep, delim, root, sep },
    );

    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const resolved = try resolve_server(io, .{
        .exe_dir = exe_dir,
        .path_env = path_env,
    }, &out_buf);
    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const expected = try std.mem.print(
        &expected_buf,
        "{s}{c}good_bin{c}{s}",
        .{ root, sep, sep, SERVER_NAME },
    );
    try std.testing.expectEqualStrings(expected, resolved);
}

test "discover: resolve_server falls back to user and system dirs when PATH is empty" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "sysbin");
    var sub_buf: [64]u8 = undefined;
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "sysbin/{s}", .{SERVER_NAME}),
    );

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 32]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}app", .{ root, sep });
    var sys_buf: [ROOT_BYTES_MAX + 32]u8 = undefined;
    const sys_dir = try std.mem.print(&sys_buf, "{s}{c}sysbin", .{ root, sep });
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;

    // System dir fallback when PATH is empty and user dir has no server.
    const from_sys = try resolve_server(io, .{
        .exe_dir = exe_dir,
        .path_env = "",
        .home_dir = root,
        .local_app_data = root,
        .system_dirs = &.{sys_dir},
    }, &out_buf);
    const exp_sys = try std.mem.print(&expected_buf, "{s}{c}{s}", .{ sys_dir, sep, SERVER_NAME });
    try std.testing.expectEqualStrings(exp_sys, from_sys);

    // User install dir takes priority over system_dirs.
    const user_rel = if (builtin.os.tag == .windows) "Ymir" else ".local/bin";
    try tmp.dir.createDirPath(io, user_rel);
    try create_fake_server(
        io,
        tmp.dir,
        try std.mem.print(&sub_buf, "{s}/{s}", .{ user_rel, SERVER_NAME }),
    );
    const from_user = try resolve_server(io, .{
        .exe_dir = exe_dir,
        .path_env = "",
        .home_dir = root,
        .local_app_data = root,
        .system_dirs = &.{sys_dir},
    }, &out_buf);
    const exp_user = if (builtin.os.tag == .windows)
        try std.mem.print(&expected_buf, "{s}\\Ymir\\{s}", .{ root, SERVER_NAME })
    else
        try std.mem.print(&expected_buf, "{s}/.local/bin/{s}", .{ root, SERVER_NAME });
    try std.testing.expectEqualStrings(exp_user, from_user);
}

test "discover: resolve_server returns exe_dir path when no server exists" {
    const io = std.testing.io;
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gui-release-abcd1234");

    var root_buf: [ROOT_BYTES_MAX]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var exe_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const exe_dir = try std.mem.print(&exe_buf, "{s}{c}gui-release-abcd1234", .{ root, sep });
    var out_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const resolved = try resolve_server(io, .{ .exe_dir = exe_dir }, &out_buf);

    var expected_buf: [ROOT_BYTES_MAX + 64]u8 = undefined;
    const expected = try std.mem.print(&expected_buf, "{s}{c}{s}", .{ exe_dir, sep, SERVER_NAME });
    try std.testing.expectEqualStrings(expected, resolved);
}
