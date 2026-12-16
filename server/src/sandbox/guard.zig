//! The sandbox layer: the one way to start a process for the agent. Every agent process (the
//! warm shells, the cold bash, check commands, plugin processes, the Claude child) starts
//! through `spawn` or `run`. The backend of the OS wraps the argv; a profile that needs a
//! capability the backend lacks fails the start unless the caller passes that the user
//! accepted the missing capability. So a missing boundary is never silent, and a card that
//! relies on the boundary is never skipped where the boundary is not.
//!
//! The policy check does not depend on the backend: it runs above this layer, the same on
//! every system.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const process = @import("../process/root.zig");
const Child = process.Child;
const fd = @import("../loop/fd.zig");
const Loop = @import("../loop/loop.zig");
const Token = @import("../loop/loop.zig").Token;
const Clock = @import("../clock.zig").Clock;
const profile_module = @import("profile.zig");
const Profile = profile_module;
const seatbelt = @import("seatbelt.zig");
const bwrap = @import("bwrap.zig");

pub const Capability = enum(u8) {
    /// Writes only in the write roots.
    file_write,
    /// Reads of hidden and read-denied paths fail.
    file_read_deny,
    /// The network can be closed.
    net_block,
    /// The network can be limited to the proxy.
    net_proxy_only,
    /// Process limits (file size, processes, memory, CPU time).
    limits,
    /// A cancel ends the whole process tree.
    kill_tree,
};

pub const Capabilities = std.EnumSet(Capability);

pub const Kind = enum {
    seatbelt,
    bwrap,
    passthrough,

    /// The backend of the system the server was built for.
    pub fn native() Kind {
        return switch (builtin.os.tag) {
            .macos => .seatbelt,
            .linux => .bwrap,
            else => .passthrough,
        };
    }

    pub fn name(kind: Kind) []const u8 {
        return @tagName(kind);
    }

    /// What the backend provides when it is available.
    pub fn capabilities(kind: Kind) Capabilities {
        return switch (kind) {
            .seatbelt => .full,
            // `net_proxy_only` needs the relay into the network namespace: `Guard.relay_exe`.
            .bwrap => .initMany(
                &.{ .file_write, .file_read_deny, .net_block, .limits, .kill_tree },
            ),
            // A process group (POSIX) or a job object (Windows) ends the tree and holds the limits.
            .passthrough => .initMany(&.{ .limits, .kill_tree }),
        };
    }
};

/// The backend in use and whether it works here. A seam: tests pass the backend and its
/// availability they need; `detect` probes the running system once.
pub const Guard = struct {
    kind: Kind,
    available: bool,
    /// Why the backend is not available (empty when it is).
    why: []const u8 = "",
    /// Seatbelt refused to nest. The outer profile still applies, but is not ours to inspect.
    nested: bool = false,
    /// Answers the bwrap backend's existence questions; null: the file system of `io`.
    probe: ?bwrap.Probe = null,
    /// The running system's I/O, for the bwrap probe of a detected guard.
    io: ?std.Io = null,
    /// The ymir-server binary that runs `net-relay` in a bwrap sandbox; empty: no relay, so an
    /// allowlist is closed there.
    relay_exe: []const u8 = "",
    /// Why there is no relay, for the status and the warning; empty: the default text.
    relay_why: []const u8 = "",
    /// Seatbelt: the folder of the signed `ps` copy that goes first on PATH in the sandbox
    /// (`seatbelt.PS_FOLDER`); empty: none.
    ps_dir: []const u8 = "",
    /// Read end of the setup socket. The runner owns it until all tools stop.
    ps_signal: ?i32 = null,

    /// The capabilities a profile gets here: the backend's when it works, else the
    /// pass-through's.
    pub fn capabilities(guard: *const Guard) Capabilities {
        if (!guard.available) return Kind.passthrough.capabilities();
        var have = guard.kind.capabilities();
        if (guard.kind == .bwrap and guard.relay_exe.len > 0) have.insert(.net_proxy_only);
        return have;
    }

    pub fn status(guard: *const Guard) Status {
        const have = guard.capabilities();
        return .{
            .backend = if (guard.available) guard.kind.name() else Kind.passthrough.name(),
            .capabilities = have,
            .missing = have.complement(),
            .why = if (guard.available) guard.kind_note() else guard.why,
        };
    }

    fn relay_reason(guard: *const Guard) []const u8 {
        return if (guard.relay_why.len > 0) guard.relay_why else NET_CLOSED_NO_RELAY;
    }

    /// True when an allowlist profile reaches the proxy here: the proxy runs (both ports),
    /// the backend can limit the network to it, and under bwrap the relay and the socket exist.
    fn proxy_route(guard: *const Guard, profile: *const Profile) bool {
        const net = profile.net;
        if (net.http_port == 0 or net.socks_port == 0) return false;
        const have = guard.capabilities();
        if (have.contains(.net_block) and !have.contains(.net_proxy_only)) return false;
        if (guard.available and guard.kind == .bwrap) {
            var system: bwrap.SystemProbe = undefined;
            return bwrap.relay_ready(guard.bwrap_probe(&system), profile, guard.relay_exe);
        }
        return true;
    }

    /// The bwrap probe: the seam when set, else a probe of the running system in `system`,
    /// which the caller keeps for the call.
    fn bwrap_probe(guard: *const Guard, system: *bwrap.SystemProbe) bwrap.Probe {
        if (guard.probe) |probe| return probe;
        system.* = .{ .io = guard.io.? };
        return system.probe();
    }

    /// The session's warning when a profile asks for the allowlist and gets a closed network
    /// instead: it names the cause. A proxy that did not start and a missing relay take this
    /// one path. Null when the allowlist works or the profile does not ask for it; `on` stays
    /// open and gets none.
    pub fn net_warning(guard: *const Guard, profile: *const Profile) ?[]const u8 {
        if (profile.net.mode != .allowlist) return null;
        if (profile.net.http_port == 0 or profile.net.socks_port == 0) return NET_CLOSED_NO_PROXY;
        if (guard.proxy_route(profile)) return null;
        if (guard.available and guard.kind == .bwrap) {
            if (guard.relay_exe.len == 0) return guard.relay_reason();
            return NET_CLOSED_NO_SOCKET;
        }
        return null;
    }

    const Publication = enum { pending, installed, failed };

    /// Peek so that every guard observes the same result. EOF means setup failed.
    fn publication(guard: *const Guard, wait: bool) Publication {
        if (builtin.os.tag != .macos) return .installed;
        const signal = guard.ps_signal orelse return .installed;
        const flags: c_int = std.c.MSG.PEEK | @as(c_int, if (wait) 0 else std.c.MSG.DONTWAIT);
        var byte: [1]u8 = undefined;
        const n = std.c.recv(signal, &byte, 1, flags);
        if (n >= 0) return if (n == 1) .installed else .failed;
        return peek_error(std.c.errno(n), wait);
    }

    fn peek_error(err: std.c.E, wait: bool) Publication {
        return switch (err) {
            // The service checks again on its next pass. A blocking start uses the fallback.
            .INTR => if (wait) .failed else .pending,
            .AGAIN => .pending,
            else => .failed,
        };
    }

    pub fn ps_ready(guard: *const Guard) bool {
        return guard.publication(false) != .pending;
    }

    pub fn await_ps(guard: *const Guard) void {
        _ = guard.publication(true);
    }

    fn ps_folder(guard: *const Guard) []const u8 {
        return if (guard.publication(true) == .installed) guard.ps_dir else "";
    }

    fn kind_note(guard: *const Guard) []const u8 {
        return switch (guard.kind) {
            .seatbelt => "",
            .bwrap => if (guard.relay_exe.len > 0) "" else guard.relay_reason(),
            .passthrough => "no OS sandbox on this system: commands run as they are, in a job " ++
                "object",
        };
    }
};

pub const NET_CLOSED_NO_PROXY =
    "the network proxy did not start: the allowlist network is closed (local addresses only)";
pub const NET_CLOSED_NO_RELAY =
    "the network relay is missing: the allowlist network is closed (only the namespace loopback)";
pub const NET_CLOSED_NO_SOCKET =
    "the proxy socket is missing: the allowlist network is closed (only the namespace loopback)";

/// What `get_state` and the session header show: the backend, what it confines and what it
/// does not, and why.
pub const Status = struct {
    backend: []const u8,
    capabilities: Capabilities,
    missing: Capabilities,
    why: []const u8,

    /// True when writes are confined: a card skip that relies on the boundary needs this.
    pub fn confines_writes(s: Status) bool {
        return s.capabilities.contains(.file_write);
    }

    /// The header text: `sandbox`, `sandbox (writes only)` or `no sandbox`.
    pub fn header(s: Status) []const u8 {
        if (!s.capabilities.contains(.file_write)) return "no sandbox";
        if (!s.capabilities.contains(.net_block)) return "sandbox (writes only)";
        return "sandbox";
    }
};

// The null operation asks whether this process has a Seatbelt profile, not whether a
// specific operation is allowed. Errors and unknown results do not establish confinement.
const SANDBOX_FILTER_NONE: c_int = 0;
extern "c" fn sandbox_check(pid: std.c.pid_t, operation: ?[*:0]const u8, filter: c_int, ...) c_int;

fn inherited_seatbelt() bool {
    if (builtin.os.tag != .macos) return false;
    return sandbox_check(std.c.getpid(), null, SANDBOX_FILTER_NONE) == 1;
}

/// Probes the running system: macOS needs `sandbox-exec` and must not already run inside a
/// sandbox (Seatbelt refuses a second one; the outer one holds); Linux needs bwrap. The probe
/// starts a process, so the caller's thread must not own a loop.
pub fn detect(gpa: std.mem.Allocator, io: std.Io, kind: Kind) Guard {
    switch (kind) {
        .seatbelt => {
            if (!file_exists(io, seatbelt.SANDBOX_EXEC))
                return .{ .kind = kind, .available = false, .why = seatbelt.SANDBOX_EXEC ++
                    " is missing" };
            const probe = run_once(
                gpa,
                io,
                &.{ seatbelt.SANDBOX_EXEC, "-p", "(version 1)(allow default)", "/usr/bin/true" },
                PROBE_TIMEOUT_MS,
            ) catch
                return .{
                    .kind = kind,
                    .available = false,
                    .why = "the sandbox probe could not run",
                };
            defer gpa.free(probe.stdout);
            defer gpa.free(probe.stderr);
            if (probe.term.eql(.success)) return .{ .kind = kind, .available = true };
            // Do not treat unrelated probe failures as proof of an outer sandbox.
            const nested = inherited_seatbelt() and probe.term == .exited and std.mem.eql(
                u8,
                probe.stderr,
                "sandbox-exec: sandbox_apply: Operation not permitted\n",
            );
            if (nested) return .{
                .kind = kind,
                .available = false,
                .why = "already inside a sandbox (its rules apply)",
                .nested = true,
            };
            return .{ .kind = kind, .available = false, .why = "the sandbox probe failed" };
        },
        .bwrap => {
            if (!file_exists(io, bwrap.BWRAP))
                return .{ .kind = kind, .available = false, .why = bwrap.BWRAP ++ " is missing" };
            // A bwrap that cannot make a sandbox makes the guard unavailable: the session then
            // reports the sandbox as missing and refuses sandboxed commands, instead of
            // failing each one with bwrap's own error.
            const probe = run_once(gpa, io, &bwrap.PROBE_ARGV, PROBE_TIMEOUT_MS) catch
                return .{
                    .kind = kind,
                    .available = false,
                    .why = "the sandbox probe could not run",
                };
            defer gpa.free(probe.stdout);
            defer gpa.free(probe.stderr);
            if (!probe.term.eql(.success)) {
                std.log.warn("sandbox: the bwrap probe failed: {s}", .{probe.stderr});
                return .{
                    .kind = kind,
                    .available = false,
                    .why = "bwrap cannot make a sandbox here " ++
                        "(user namespaces or the /proc mount are refused)",
                };
            }
            return .{ .kind = kind, .available = true, .io = io };
        },
        .passthrough => return .{
            .kind = kind,
            .available = false,
            .why = "no OS sandbox on this system: commands run as they are, in a job object",
        },
    }
}

/// Seatbelt: sets `guard.ps_dir` to the folder of the signed `ps` copy under `home`, and makes
/// the copy when it is missing. The folder is allocated in `arena`. Nothing when the copy cannot
/// be made: a command in the sandbox then finds `/bin/ps`, which Seatbelt refuses to run. Starts
/// processes, so the caller's thread must not own a loop.
pub fn add_ps(
    guard: *Guard,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
) error{OutOfMemory}!void {
    const copy = try PsCopy.init(guard, arena, gpa, io, home);
    guard.ps_dir = if (copy.temp.len == 0) copy.dir else copy.install();
}

/// The runner owns this state and the path strings. Its stack slot never moves. All tools
/// stop before the runner releases the state or its arena.
pub const PsCopy = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8 = "",
    ps: []const u8 = "",
    temp: []const u8 = "",
    signal: ?i32 = null,
    task: ?std.Thread = null,

    pub fn init(
        guard: *const Guard,
        arena: std.mem.Allocator,
        gpa: std.mem.Allocator,
        io: std.Io,
        home: []const u8,
    ) error{OutOfMemory}!PsCopy {
        var copy: PsCopy = .{ .gpa = gpa, .io = io };
        if (builtin.os.tag != .macos or !guard.available or guard.kind != .seatbelt or
            home.len == 0) return copy;
        var parts: [seatbelt.PS_FOLDER.len + 1][]const u8 = undefined;
        parts[0] = home;
        @memcpy(parts[1..], &seatbelt.PS_FOLDER);
        copy.dir = try std.fs.path.join(arena, &parts);
        copy.ps = try std.fs.path.join(arena, &.{ copy.dir, "ps" });
        if (file_exists(io, copy.ps)) return copy;
        copy.temp = try arena.print("{s}.{d}", .{ copy.ps, std.c.getpid() });
        return copy;
    }

    pub fn start(copy: *PsCopy, guard: *Guard) error{ OutOfMemory, SystemResources }!void {
        if (builtin.os.tag != .macos) return;
        guard.ps_dir = copy.dir;
        if (copy.temp.len == 0) return;
        var pair: [2]i32 = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair) != 0)
            return error.SystemResources;
        errdefer fd.close_pair(pair);
        try fd.set_cloexec(pair[0]);
        try fd.set_cloexec(pair[1]);
        copy.task = std.Thread.spawn(.{}, make, .{ copy.*, pair[1] }) catch |err|
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.SystemResources,
            };
        copy.signal = pair[0];
        guard.ps_signal = pair[0];
    }

    fn make(copy: PsCopy, writer: i32) void {
        publish(writer, copy.install().len != 0);
    }

    fn publish(writer: i32, installed: bool) void {
        defer fd.close(writer);
        // The only reader stays open until join. Any failed write publishes EOF, not success.
        if (installed) _ = std.c.write(writer, "1", 1);
    }

    pub fn deinit(copy: *PsCopy) void {
        if (copy.task) |task| task.join();
        if (builtin.os.tag == .macos) if (copy.signal) |signal| fd.close(signal);
        copy.* = undefined;
    }

    fn install(copy: *const PsCopy) []const u8 {
        const gpa = copy.gpa;
        const io = copy.io;
        const dir = copy.dir;
        const ps = copy.ps;
        const temp = copy.temp;
        std.Io.Dir.cwd().createDirPath(io, dir) catch return "";
        const steps = [_][]const []const u8{
            &.{ "/usr/bin/install", "-m", "0755", "/bin/ps", temp },
            &.{ "/usr/bin/codesign", "-s", "-", "-f", temp },
        };
        for (steps) |argv| {
            const result = run_once(gpa, io, argv, PS_STEP_TIMEOUT_MS) catch |err| {
                std.log.debug("sandbox: {s}: {t}", .{ argv[0], err });
                remove_temp(io, temp);
                return "";
            };
            defer gpa.free(result.stdout);
            defer gpa.free(result.stderr);
            if (!result.term.eql(.success)) {
                remove_temp(io, temp);
                return "";
            }
        }
        std.Io.Dir.rename(std.Io.Dir.cwd(), temp, std.Io.Dir.cwd(), ps, io) catch {
            remove_temp(io, temp);
            return "";
        };
        return dir;
    }
};

/// Best effort: a copy that stays is only a stale file next to the `ps` folder.
fn remove_temp(io: std.Io, temp: []const u8) void {
    std.Io.Dir.cwd().deleteFile(
        io,
        temp,
    ) catch |err| std.log.debug("sandbox: remove {s}: {t}", .{ temp, err });
}

/// The time limits and the output limit of the one-shot commands of `detect` and `add_ps`.
const PROBE_TIMEOUT_MS = 10 * std.time.ms_per_s;
const PS_STEP_TIMEOUT_MS = 20 * std.time.ms_per_s;
const ONE_SHOT_OUTPUT_MAX = 64 * 1024;

/// Runs a one-shot command with an empty environment. The caller frees the two streams.
/// These commands start no process tree, so std's run is enough.
fn run_once(
    gpa: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    timeout_ms: i64,
) std.process.RunError!std.process.RunResult {
    const no_environment: std.process.Environ.Map = .init(gpa);
    const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(
        timeout_ms,
    ), .clock = .awake } };
    return std.process.run(gpa, io, .{
        .argv = argv,
        .environ_map = &no_environment,
        .stdout_limit = .limited(ONE_SHOT_OUTPUT_MAX),
        .stderr_limit = .limited(ONE_SHOT_OUTPUT_MAX),
        // One deadline for the whole run, not one per read.
        .timeout = timeout.toDeadline(io),
    });
}

fn file_exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// The capabilities a profile needs: confined writes always; read denial when it hides or
/// read-denies a path; a closed network unless the network is open; the proxy for an
/// allowlist; limits when it sets one.
pub fn required(profile: *const Profile) Capabilities {
    var need: Capabilities = .initOne(.file_write);
    var read_deny = profile.hide.len > 0;
    for (profile.deny) |deny| {
        if (deny.read) read_deny = true;
    }
    if (read_deny) need.insert(.file_read_deny);
    const net = profile.net.effective();
    if (net != .on) need.insert(.net_block);
    if (net == .allowlist) need.insert(.net_proxy_only);
    if (profile.limits.any()) need.insert(.limits);
    return need;
}

/// Is the sandbox on by the `sandbox` setting (its JSON text)? Only `"on"` turns it on;
/// absent or any other value is off (default off). The mode does not enter.
pub fn sandbox_on(sandbox_setting: []const u8) bool {
    const text = sandbox_setting;
    const quoted = text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"';
    const word = if (quoted) text[1 .. text.len - 1] else "";
    return switch (std.meta.stringToEnum(SandboxSwitch, word) orelse .off) {
        .on => true,
        .off => false,
    };
}

/// The words of the `sandbox` setting (`settings/table.zig` SANDBOX_VALUES).
pub const SandboxSwitch = enum { on, off };

/// The most bytes of `switch_header`: the longest mode word and " · no sandbox".
pub const SWITCH_HEADER_MAX = 32;
const MODE_WORD_MAX = 16;

/// The session header of the two switches: `full · sandbox` or `full · no sandbox`.
pub fn switch_header(buffer: *[SWITCH_HEADER_MAX]u8, mode_word: []const u8, on: bool) []const u8 {
    assert(mode_word.len <= MODE_WORD_MAX);
    return std.mem.print(buffer, "{s} \u{b7} {s}", .{ mode_word, if (on)
        "sandbox"
    else
        "no sandbox" }) catch unreachable;
}

pub const SpawnError = Profile.ResolveError || error{CapabilityMissing};

/// How one agent process starts.
pub const Start = struct {
    /// Null: the user turned the sandbox off for this session; the process runs as it is.
    profile: ?*const Profile,
    options: process.Child.Options,
    /// The missing capabilities the user accepted (the Windows safe default: an `exec` card
    /// was answered, or `sandbox_windows_exec_ask` is false).
    accepted: Capabilities = .empty,
    /// The ymir-server binary, for the ssh proxy command in the environment; empty: none.
    self_exe: []const u8 = "",
};

/// The options the process starts with: the argv wrapped by the backend, the environment
/// limited to the profile's keys plus the proxy keys, and the limits. Fails when the profile
/// needs a capability the backend lacks and the caller did not pass that it was accepted;
/// `missing` then holds those capabilities.
pub fn prepare(
    arena: std.mem.Allocator,
    guard: *const Guard,
    start: Start,
    missing: *Capabilities,
) SpawnError!process.Child.Options {
    missing.* = .empty;
    var options = start.options;
    const profile = start.profile orelse return options;
    const have = guard.capabilities();
    // A backend that blocks the network but cannot route it to the proxy (no relay under
    // bwrap) gets a closed network: stricter than the allowlist, so no card is needed, and an
    // allowlist never becomes open by a missing piece. `net_warning` names the cause.
    var effective = try profile.for_launch(arena);
    if (effective.net.effective() == .allowlist and have.contains(.net_block) and
        !guard.proxy_route(profile))
    {
        effective.net.http_port = 0;
        effective.net.socks_port = 0;
    }
    const lacking = required(&effective).differenceWith(have);
    if (!start.accepted.supersetOf(lacking)) {
        missing.* = lacking.differenceWith(start.accepted);
        return error.CapabilityMissing;
    }
    options.env = try environment(arena, &effective, start.options.env, start.self_exe);
    options.limits = profile.limits;
    var system: bwrap.SystemProbe = undefined;
    if (guard.available) {
        options.argv = switch (guard.kind) {
            .seatbelt => try seatbelt.wrap(arena, &effective, options.argv, guard.ps_folder()),
            .bwrap => try bwrap.wrap(
                arena,
                guard.bwrap_probe(&system),
                &effective,
                options.argv,
                guard.relay_exe,
            ),
            .passthrough => options.argv,
        };
    }
    return options;
}

/// Starts an agent process on the caller's loop. The child copies what it needs before this
/// returns, so the wrapped argv lives only in a scratch arena here.
pub fn spawn(
    child: *Child,
    gpa: std.mem.Allocator,
    loop: *Loop,
    guard: *const Guard,
    start: Start,
    token_base: Token,
    missing: *Capabilities,
) SpawnError!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const options = try prepare(arena_state.allocator(), guard, start, missing);
    child.start(gpa, loop, options, token_base);
}

pub const RunError = SpawnError || process.Child.RunError;

/// Runs an agent process to its end on a private loop (scripts, tests, check commands).
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    guard: *const Guard,
    start: Start,
    timeout_ns: ?u64,
    missing: *Capabilities,
) RunError!process.Child.Output {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const options = try prepare(arena_state.allocator(), guard, start, missing);
    return process.Child.run(gpa, io, clock, options, timeout_ns);
}

/// The keys of the proxy environment; a caller's value of one of them is replaced.
const PROXY_KEYS = [_][]const u8{
    "HTTP_PROXY", "HTTPS_PROXY", "http_proxy",      "https_proxy", "ALL_PROXY", "all_proxy",
    "NO_PROXY",   "no_proxy",    "GIT_SSH_COMMAND",
};

const PROXY_KEY_SET: std.StaticStringMap(void) = .initComptime(blk: {
    var pairs: [PROXY_KEYS.len]struct { []const u8 } = undefined;
    for (&pairs, PROXY_KEYS) |*pair, key| pair.* = .{key};
    break :blk pairs;
});

/// The process environment: the caller's entries whose key the profile allows, then, for an
/// allowlist with a running proxy, the proxy settings with the shell's token. Tools that
/// honour them go through the proxy; others get no network (the profile allows only the
/// proxy's ports), so the allowlist fails closed.
pub fn environment(
    arena: std.mem.Allocator,
    profile: *const Profile,
    env: []const []const u8,
    self_exe: []const u8,
) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const proxy = profile.net.effective() == .allowlist;
    for (env) |entry| {
        const equals = std.mem.findScalar(u8, entry, '=') orelse continue;
        const key = entry[0..equals];
        if (proxy and is_proxy_key(key)) continue;
        if (profile.env_allow) |keys| {
            if (!contains_key(keys, key)) continue;
        }
        try out.append(arena, entry);
    }
    if (proxy) {
        const net = profile.net;
        const http = try arena.print(
            "http://ymir:{s}@127.0.0.1:{d}",
            .{ net.token, net.http_port },
        );
        const socks = try arena.print(
            "socks5h://ymir:{s}@127.0.0.1:{d}",
            .{ net.token, net.socks_port },
        );
        for ([_][]const u8{ "HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy" }) |key| {
            try out.append(arena, try arena.print("{s}={s}", .{ key, http }));
        }
        try out.append(arena, try arena.print("ALL_PROXY={s}", .{socks}));
        try out.append(arena, try arena.print("all_proxy={s}", .{socks}));
        try out.append(arena, "NO_PROXY=localhost,127.0.0.1,::1");
        try out.append(arena, "no_proxy=localhost,127.0.0.1,::1");
        if (self_exe.len > 0) {
            // ssh reaches the SOCKS port through a stdio relay; ALL_PROXY names the port.
            try out.append(arena, try arena.print(
                "GIT_SSH_COMMAND=ssh -o ProxyCommand='{s} net-connect %h %p'",
                .{self_exe},
            ));
        }
    }
    return out.items;
}

fn is_proxy_key(key: []const u8) bool {
    return PROXY_KEY_SET.has(key);
}

fn contains_key(keys: []const []const u8, key: []const u8) bool {
    for (keys) |k| {
        if (std.mem.eql(u8, k, key)) return true;
    }
    return false;
}

/// The line a failed bash command gets when the sandbox may have refused it, so the model does
/// not retry blindly. The model reads these words: keep them as they are.
pub const HINT = "ymir: the OS sandbox refused an operation (Operation not permitted). bash may " ++
    "write only to the project, its worktrees, the temp dir and tool caches, and cannot read " ++
    "~/.ssh or ymir's credentials. Do not retry the same way: work inside the project, or ask " ++
    "the user to turn the sandbox off (Settings → Security → OS sandbox).\n";

/// The line a refused command gets when its output names no hidden path. It names ask_user{}:
/// only a run with a user card gets it.
pub const ASK_PATH = "ymir: no hidden path shows in the output. If the command needs a file " ++
    "the sandbox hides because only its owner can read it, ask the user for the exact file " ++
    "(ask_user), then read it with the read tool: the user gets a card to allow it.\n";

/// The most output lines the refusal lines read.
const HINT_LINES_MAX = 4096;
/// The most `: ` parts of one refusal line that are tried as paths.
const HINT_PARTS_MAX = 64;
/// The bytes a quote around a path in a refusal line can be.
const QUOTES = "'\"`";
const SPACES = " \t\r\n\x0b\x0c";

/// The text shows a refusal of the sandbox (Seatbelt's words, or bwrap's read-only bind).
pub fn refusal_in(text: []const u8) bool {
    return std.mem.find(u8, text, seatbelt.REFUSED) != null or
        std.mem.find(u8, text, bwrap.REFUSED) != null;
}

/// The hint for a finished command: null when it ran outside the sandbox, passed or shows no
/// refusal.
pub fn hint(sandboxed: bool, exit_ok: bool, stdout: []const u8, stderr: []const u8) ?[]const u8 {
    if (!sandboxed or exit_ok) return null;
    if (!refusal_in(stdout) and !refusal_in(stderr)) return null;
    return HINT;
}

/// The line a bash result gets when the sandbox state changed since the last bash command:
/// the new state, and how many commands and background jobs still run under the old one.
pub fn change_line(
    arena: std.mem.Allocator,
    on: bool,
    net: Profile.NetMode,
    old: u32,
) error{OutOfMemory}![]const u8 {
    const now = if (on) try arena.print("on, network {t}", .{net}) else "off";
    if (old == 0)
        return arena.print("ymir: the OS sandbox changed: {s} for new commands.\n", .{now});
    return arena.print(
        "ymir: the OS sandbox changed: {s} for new commands; {d} command(s) or background " ++
            "job(s) started before keep the old profile until they end.\n",
        .{ now, old },
    );
}

/// The line a refused command gets naming the path its output names and the part of the
/// profile that refused it: a denial of the user's policy, a read-only tree, or no writable
/// tree. "": no such path (a hidden one gets `secret_line`). The words of each refusal line
/// are tried, paths first, the nearest to the end first (`touch: x: Operation not permitted`:
/// x, not touch).
pub fn refused_line(
    arena: std.mem.Allocator,
    io: std.Io,
    profile: *const Profile,
    cwd: []const u8,
    stdout: []const u8,
    stderr: []const u8,
) error{OutOfMemory}![]const u8 {
    const text = try std.mem.concat(arena, u8, &.{ stderr, "\n", stdout });
    var lines = std.mem.splitScalar(u8, text, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count >= HINT_LINES_MAX) break;
        if (!refusal_in(line)) continue;
        var parts: [HINT_PARTS_MAX][]const u8 = undefined;
        var parts_count: u32 = 0;
        var split = std.mem.splitSequence(u8, line, ": ");
        while (split.next()) |part| {
            if (parts_count >= HINT_PARTS_MAX) break;
            parts[parts_count] = part;
            parts_count += 1;
        }
        for ([_]bool{ true, false }) |paths_pass| {
            var index = parts_count;
            while (index > 0) {
                index -= 1;
                const word = path_word(parts[index], paths_pass) orelse continue;
                const found = try refused_word(arena, io, profile, cwd, word);
                if (found.len > 0) return found;
            }
        }
    }
    return "";
}

/// The part of a refusal line as a path to try: trimmed and unquoted. Null: empty, the refusal
/// itself, words with a space that are not quoted, or not of this pass (paths with a `/`
/// first).
fn path_word(part: []const u8, paths_pass: bool) ?[]const u8 {
    const trimmed = std.mem.trim(u8, part, SPACES);
    const quoted = trimmed.len >= 2 and std.mem.findScalar(u8, QUOTES, trimmed[0]) != null;
    const word = std.mem.trim(u8, trimmed, QUOTES);
    if (word.len == 0 or refusal_in(word)) return null;
    if (!quoted and std.mem.findScalar(u8, word, ' ') != null) return null;
    if (paths_pass != (std.mem.findScalar(u8, word, '/') != null)) return null;
    return word;
}

fn refused_word(
    arena: std.mem.Allocator,
    io: std.Io,
    profile: *const Profile,
    cwd: []const u8,
    word: []const u8,
) error{OutOfMemory}![]const u8 {
    const absolute = try std.fs.path.resolve(arena, &.{ cwd, word });
    const result = profile_module.resolve_following_path(arena, io, absolute);
    const real = result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathUnresolved => return "",
        error.NotAbsolute => absolute,
    };
    for (profile.hide) |item| {
        if (profile_module.in_tree(real, item.path)) return "";
    }
    // The profile's order: a later denial or rule wins.
    var deny_index = profile.deny.len;
    while (deny_index > 0) {
        deny_index -= 1;
        const deny = profile.deny[deny_index];
        if (!profile_module.in_tree(real, deny.path)) continue;
        return arena.print(
            "ymir: the sandbox refused {s} {s}: {s} denies it. Do not retry another way; " ++
                "ask the user to change that rule.\n",
            .{ if (deny.read) "access to" else "a write to", real, deny.why },
        );
    }
    var rule_index = profile.write_rules.len;
    while (rule_index > 0) {
        rule_index -= 1;
        const rule = profile.write_rules[rule_index];
        if (!profile_module.in_tree(real, rule.path)) continue;
        if (rule.write) return "";
        return arena.print(
            "ymir: the sandbox refused a write to {s}: the profile keeps {s} read-only " ++
                "(ymir's state, git's hooks and config).\n",
            .{ real, rule.path },
        );
    }
    if (profile.writable(real)) return "";
    const named = if (profile.write_named.len > 0) profile.write_named else profile.write_roots;
    return arena.print(
        "ymir: the sandbox refused a write to {s}: it is outside the writable trees ({s}, the " ++
            "temp dir and tool caches).\n",
        .{ real, try std.mem.join(arena, ", ", named) },
    );
}

/// The user's answer for a hidden path a refused command's output names: the grant card's
/// line (the path is allowed now, or why not). A `stop` that turns true ends the wait for the
/// user as a denial.
pub const SecretGrant = struct {
    context: *anyopaque,
    line_fn: *const fn (
        context: *anyopaque,
        arena: std.mem.Allocator,
        path: []const u8,
        command: []const u8,
        stop: *const std.atomic.Value(bool),
    ) error{OutOfMemory}![]const u8,
};

/// The line a refused command gets about the hidden paths: the grant's answer for the hidden
/// path its output names ("" with no grant), else ASK_PATH when the run has ask_user{} ("" when
/// it does not: the line names it).
pub fn secret_line(
    arena: std.mem.Allocator,
    profile: *const Profile,
    grant: ?SecretGrant,
    ask_user: bool,
    command: []const u8,
    stdout: []const u8,
    stderr: []const u8,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}![]const u8 {
    const text = try std.mem.concat(arena, u8, &.{ stderr, "\n", stdout });
    const path = secret_named(text, profile.hide) orelse return if (ask_user) ASK_PATH else "";
    const answer = grant orelse return "";
    return answer.line_fn(answer.context, arena, path, command, stop);
}

/// The hidden path a word of `text` names (a path at or under a hidden tree, or a hidden
/// file); null: none. The words end at spaces, quotes and colons, so
/// `cat: /x/y: Operation not permitted` gives /x/y.
fn secret_named(text: []const u8, hide: []const Profile.Hide) ?[]const u8 {
    var rest = text;
    while (std.mem.findScalar(u8, rest, '/')) |slash| {
        rest = rest[slash..];
        const end = std.mem.findAny(u8, rest, " \t\r\n\"'`:,()<>");
        const word = std.mem.trimEnd(u8, if (end) |at| rest[0..at] else rest, ".;");
        rest = if (end) |at| rest[at..] else "";
        for (hide) |item| {
            if (std.mem.eql(u8, word, item.path)) return item.path;
            if (item.tree and profile_module.in_tree(word, item.path)) return item.path;
        }
    }
    return null;
}

const testing = std.testing;

test "sandbox guard: an interrupted peek is pending; a failed publish gives both readers EOF" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try testing.expectEqual(Guard.Publication.pending, Guard.peek_error(.INTR, false));
    try testing.expectEqual(Guard.Publication.failed, Guard.peek_error(.INTR, true));
    var pair: [2]i32 = undefined;
    try testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair));
    defer fd.close(pair[0]);
    const a: Guard = .{
        .kind = .seatbelt,
        .available = true,
        .ps_signal = pair[0],
        .ps_dir = "ps",
    };
    const b = a;
    // Refuse writes on this socket only. The writer still closes its end on failure.
    const on: c_int = 1;
    const SO_NOSIGPIPE = 0x1022;
    try testing.expectEqual(0, std.c.setsockopt(
        pair[1],
        std.c.SOL.SOCKET,
        SO_NOSIGPIPE,
        std.mem.asBytes(&on),
        @sizeOf(c_int),
    ));
    try testing.expectEqual(0, std.c.shutdown(pair[1], std.c.SHUT.WR));
    PsCopy.publish(pair[1], true);
    try testing.expect(a.ps_ready());
    try testing.expectEqualStrings("", a.ps_folder());
    try testing.expectEqualStrings("", b.ps_folder());
}

test "sandbox guard: the switch is on only for \"on\"; the header names the mode and the switch" {
    try testing.expect(!sandbox_on("\"off\""));
    try testing.expect(sandbox_on("\"on\""));
    try testing.expect(!sandbox_on("\"turbo\""));
    try testing.expect(!sandbox_on("false"));
    var buffer: [SWITCH_HEADER_MAX]u8 = undefined;
    try testing.expectEqualStrings("full \u{b7} sandbox", switch_header(&buffer, "full", true));
    try testing.expectEqualStrings(
        "read-only \u{b7} no sandbox",
        switch_header(&buffer, "read-only", false),
    );
}

test "sandbox guard: capabilities, status and the header" {
    const mac: Guard = .{ .kind = .seatbelt, .available = true };
    try testing.expectEqualStrings("sandbox", mac.status().header());
    try testing.expect(mac.status().missing.count() == 0);
    const nested: Guard = .{
        .kind = .seatbelt,
        .available = false,
        .why = "already inside a sandbox (its rules apply)",
    };
    try testing.expectEqualStrings("no sandbox", nested.status().header());
    try testing.expectEqualStrings("passthrough", nested.status().backend);
    try testing.expectEqualStrings(
        "already inside a sandbox (its rules apply)",
        nested.status().why,
    );
    const linux: Guard = .{ .kind = .bwrap, .available = true };
    try testing.expect(linux.status().missing.contains(.net_proxy_only));
    try testing.expect(linux.status().confines_writes());
    const windows: Guard = .{
        .kind = .passthrough,
        .available = false,
        .why = "no OS sandbox on this system: commands run as they are, in a job object",
    };
    const status = windows.status();
    try testing.expectEqualStrings("no sandbox", status.header());
    try testing.expect(!status.confines_writes());
    try testing.expect(status.capabilities.contains(.kill_tree));
    try testing.expect(status.missing.contains(.file_write));
    try testing.expect(status.missing.contains(.net_block));
}

test "sandbox guard: off by default in every mode; on enables seatbelt with allowlist network" {
    const table = @import("../settings/table.zig");
    const sandbox_default = table.find("sandbox").?.default;
    const net_default = table.find("sandbox_net").?.default;
    try testing.expectEqualStrings("\"off\"", sandbox_default);
    try testing.expect(!sandbox_on(sandbox_default));
    try testing.expectEqualStrings("\"allowlist\"", net_default);
    const net_mode = profile_module.NetMode.parse(net_default[1 .. net_default.len - 1]).?;
    const profile: Profile = .{
        .write_roots = &.{"/w"},
        .net = .{ .mode = net_mode, .http_port = 1, .socks_port = 2, .token = "t" },
    };
    const mac: Guard = .{ .kind = .seatbelt, .available = true };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (table.find("mode").?.choices) |mode| {
        _ = mode;
        try testing.expect(sandbox_on("\"on\""));
        var missing: Capabilities = .empty;
        const options = try prepare(
            arena_state.allocator(),
            &mac,
            .{ .profile = &profile, .options = .{ .argv = &.{"/bin/true"}, .env = &.{} } },
            &missing,
        );
        try testing.expectEqualStrings(seatbelt.SANDBOX_EXEC, options.argv[0]);
    }
    try testing.expect(!sandbox_on("\"off\""));
}

test "sandbox guard: what a profile needs" {
    const plain: Profile = .{ .net = .{ .mode = .on } };
    try testing.expect(required(&plain).eql(.initOne(.file_write)));
    const full: Profile = .{
        .hide = &.{.{ .path = "/h/.ssh", .tree = true }},
        .net = .{ .mode = .allowlist, .http_port = 1, .socks_port = 2 },
        .limits = .{ .file_size_bytes = 1 << 30 },
    };
    try testing.expect(required(
        &full,
    ).eql(.initMany(&.{ .file_write, .file_read_deny, .net_block, .net_proxy_only, .limits })));
    // An allowlist without a proxy only needs the closed network.
    const closed: Profile = .{ .net = .{ .mode = .allowlist } };
    try testing.expect(required(&closed).eql(.initMany(&.{ .file_write, .net_block })));
}

test "sandbox guard: the Windows safe default refuses a start until the user accepts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const windows: Guard = .{ .kind = .passthrough, .available = false, .why = "none" };
    const profile: Profile = .{
        .write_roots = &.{"/w"},
        .net = .{ .mode = .allowlist, .http_port = 7, .socks_port = 8, .token = "tok" },
    };
    const argv = [_][]const u8{ "cmd.exe", "/c", "dir" };
    var missing: Capabilities = .empty;
    try testing.expectError(error.CapabilityMissing, prepare(
        arena,
        &windows,
        .{ .profile = &profile, .options = .{ .argv = &argv, .env = &.{} } },
        &missing,
    ));
    try testing.expect(missing.contains(.file_write));
    try testing.expect(missing.contains(.net_block));
    // Accepted (the exec card was answered): the command runs as it is, with the proxy
    // environment, which tools may honour; nothing forces them.
    const accepted = Capabilities.initMany(&.{ .file_write, .net_block, .net_proxy_only });
    const options = try prepare(
        arena,
        &windows,
        .{
            .profile = &profile,
            .options = .{ .argv = &argv, .env = &.{"PATH=C:\\bin"} },
            .accepted = accepted,
        },
        &missing,
    );
    try testing.expectEqualStrings("cmd.exe", options.argv[0]);
    try testing.expectEqual(@as(usize, 3), options.argv.len);
    var has_proxy = false;
    for (options.env) |entry| {
        if (std.mem.eql(u8, entry, "HTTPS_PROXY=http://ymir:tok@127.0.0.1:7")) has_proxy = true;
    }
    try testing.expect(has_proxy);
    // A partial acceptance is not enough.
    try testing.expectError(error.CapabilityMissing, prepare(arena, &windows, .{
        .profile = &profile,
        .options = .{ .argv = &argv, .env = &.{} },
        .accepted = .initOne(.file_write),
    }, &missing));
    try testing.expect(!missing.contains(.file_write));
    try testing.expect(missing.contains(.net_block));
    // The user turned the sandbox off: no profile, no requirement.
    const off = try prepare(
        arena,
        &windows,
        .{ .profile = null, .options = .{ .argv = &argv, .env = &.{} } },
        &missing,
    );
    try testing.expectEqual(@as(usize, 3), off.argv.len);
}

test "sandbox guard: the environment keeps the allowed keys and sets the proxy" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile: Profile = .{
        .net = .{ .mode = .allowlist, .http_port = 4100, .socks_port = 4101, .token = "abc" },
        .env_allow = &.{ "PATH", "HOME", "HTTP_PROXY" },
    };
    const env = try environment(
        arena,
        &profile,
        &.{ "PATH=/bin", "SECRET=x", "HOME=/h", "HTTP_PROXY=http://other" },
        "/opt/ymir-server",
    );
    const joined = try std.mem.join(arena, "\n", env);
    try testing.expect(std.mem.find(u8, joined, "PATH=/bin") != null);
    try testing.expect(std.mem.find(u8, joined, "SECRET") == null);
    try testing.expect(std.mem.find(u8, joined, "http://other") == null);
    try testing.expect(
        std.mem.find(u8, joined, "HTTP_PROXY=http://ymir:abc@127.0.0.1:4100") != null,
    );
    try testing.expect(
        std.mem.find(u8, joined, "ALL_PROXY=socks5h://ymir:abc@127.0.0.1:4101") != null,
    );
    try testing.expect(std.mem.find(u8, joined, "NO_PROXY=localhost,127.0.0.1,::1") != null);
    try testing.expect(std.mem.find(
        u8,
        joined,
        "GIT_SSH_COMMAND=ssh -o ProxyCommand='/opt/ymir-server net-connect %h %p'",
    ) != null);
    // No proxy: no proxy keys.
    const closed: Profile = .{ .net = .{ .mode = .localhost } };
    const plain = try environment(arena, &closed, &.{"PATH=/bin"}, "");
    try testing.expectEqual(@as(usize, 1), plain.len);
}

test "sandbox guard: bwrap gets a closed network for an allowlist" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var system: bwrap.SystemProbe = .{ .io = testing.io };
    const linux: Guard = .{ .kind = .bwrap, .available = true, .probe = system.probe() };
    const profile: Profile = .{
        .write_roots = &.{"/"},
        .net = .{ .mode = .allowlist, .http_port = 7, .socks_port = 8, .token = "t" },
    };
    var missing: Capabilities = .empty;
    const options = try prepare(
        arena,
        &linux,
        .{ .profile = &profile, .options = .{ .argv = &.{"/bin/true"}, .env = &.{} } },
        &missing,
    );
    try testing.expectEqualStrings(bwrap.BWRAP, options.argv[0]);
    var unshared = false;
    for (options.argv) |arg| {
        if (std.mem.eql(u8, arg, "--unshare-net")) unshared = true;
    }
    try testing.expect(unshared);
    try testing.expectEqual(@as(usize, 0), options.env.len);
}

test "sandbox guard: a detected bwrap guard wraps a command with the system probe" {
    // skip: Linux-only test.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = detect(testing.allocator, testing.io, .bwrap);
    // skip: Linux bwrap sandbox unavailable in this environment.
    if (!linux.available) return error.SkipZigTest;
    try testing.expect(linux.probe == null);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profile: Profile = .{
        .write_roots = &.{ "/", "/missing-write-root" },
        .net = .{ .mode = .allowlist, .http_port = 7, .socks_port = 8, .token = "t" },
    };
    var missing: Capabilities = .empty;
    const options = try prepare(
        arena,
        &linux,
        .{ .profile = &profile, .options = .{ .argv = &.{"/bin/true"}, .env = &.{} } },
        &missing,
    );
    const joined = try std.mem.join(arena, " ", options.argv);
    try testing.expect(std.mem.startsWith(u8, joined, bwrap.BWRAP ++ " --ro-bind / /"));
    try testing.expect(std.mem.find(u8, joined, " --bind / / ") != null);
    try testing.expect(std.mem.find(u8, joined, "/missing-write-root") == null);
}

/// A probe that finds every path, as a file.
const AllProbe = struct {
    fn probe(self: *AllProbe) bwrap.Probe {
        return .{ .context = self, .kind_fn = kind_of };
    }

    fn kind_of(context: *anyopaque, path: []const u8) bwrap.Probe.Kind {
        _ = context;
        _ = path;
        return .file;
    }
};

test "sandbox guard: bwrap with the relay routes an allowlist to the proxy; without it, closed with a warning" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var all: AllProbe = .{};
    const profile: Profile = .{ .write_roots = &.{"/w"}, .net = .{
        .mode = .allowlist,
        .http_port = 4100,
        .socks_port = 4101,
        .token = "t",
        .socket = "/run/p.sock",
    } };
    var missing: Capabilities = .empty;

    const relayed: Guard = .{
        .kind = .bwrap,
        .available = true,
        .probe = all.probe(),
        .relay_exe = "/srv/ymir-server",
    };
    try testing.expectEqualStrings("", relayed.status().why);
    try testing.expectEqual(@as(?[]const u8, null), relayed.net_warning(&profile));
    const options = try prepare(
        arena,
        &relayed,
        .{ .profile = &profile, .options = .{ .argv = &.{ "/bin/bash", "-s" }, .env = &.{} } },
        &missing,
    );
    const argv = try std.mem.join(arena, " ", options.argv);
    try testing.expect(std.mem.find(u8, argv, "--bind /run/p.sock /run/p.sock") != null);
    try testing.expect(std.mem.endsWith(
        u8,
        argv,
        "/srv/ymir-server net-relay --socket /run/p.sock --listen 4100,4101 -- /bin/bash -s",
    ));
    // The proxy keys point at the relay's ports inside the namespace.
    const env = try std.mem.join(arena, "\n", options.env);
    try testing.expect(std.mem.find(u8, env, "HTTPS_PROXY=http://ymir:t@127.0.0.1:4100") != null);
    try testing.expect(std.mem.find(u8, env, "ALL_PROXY=socks5h://ymir:t@127.0.0.1:4101") != null);

    // No relay: closed, no proxy keys, and the warning names the cause.
    const bare: Guard = .{ .kind = .bwrap, .available = true, .probe = all.probe() };
    try testing.expectEqualStrings(NET_CLOSED_NO_RELAY, bare.net_warning(&profile).?);
    try testing.expectEqualStrings(NET_CLOSED_NO_RELAY, bare.status().why);
    const closed = try prepare(
        arena,
        &bare,
        .{ .profile = &profile, .options = .{ .argv = &.{"/bin/true"}, .env = &.{} } },
        &missing,
    );
    try testing.expect(
        std.mem.find(u8, try std.mem.join(arena, " ", closed.argv), "net-relay") == null,
    );
    try testing.expectEqual(@as(usize, 0), closed.env.len);
    const told: Guard = .{
        .kind = .bwrap,
        .available = true,
        .probe = all.probe(),
        .relay_why = "the server binary is not readable: the allowlist network is closed",
    };
    try testing.expectEqualStrings(told.relay_why, told.net_warning(&profile).?);
    // A relay but no socket: closed with its own cause.
    var no_socket = profile;
    no_socket.net.socket = "";
    try testing.expectEqualStrings(NET_CLOSED_NO_SOCKET, relayed.net_warning(&no_socket).?);
    // The proxy did not start: the same warning path.
    var no_proxy = profile;
    no_proxy.net.http_port = 0;
    try testing.expectEqualStrings(NET_CLOSED_NO_PROXY, relayed.net_warning(&no_proxy).?);
    // `on` stays open: no namespace, no relay, no warning.
    var open = profile;
    open.net.mode = .on;
    try testing.expectEqual(@as(?[]const u8, null), bare.net_warning(&open));
    const open_options = try prepare(
        arena,
        &bare,
        .{ .profile = &open, .options = .{ .argv = &.{"/bin/true"}, .env = &.{} } },
        &missing,
    );
    const open_argv = try std.mem.join(arena, " ", open_options.argv);
    try testing.expect(std.mem.find(u8, open_argv, "--unshare-net") == null);
    try testing.expect(std.mem.find(u8, open_argv, "net-relay") == null);
}

test "sandbox guard: the change line names the new state and the commands on the old one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "ymir: the OS sandbox changed: on, network off for new commands.\n",
        try change_line(arena, true, .off, 0),
    );
    try testing.expectEqualStrings(
        "ymir: the OS sandbox changed: off for new commands; 2 command(s) or background " ++
            "job(s) started before keep the old profile until they end.\n",
        try change_line(arena, false, .on, 2),
    );
}

test "sandbox guard: the hint goes only on a failed sandboxed command that shows a refusal" {
    const refused = "touch: x: Operation not permitted\n";
    try testing.expectEqualStrings(HINT, hint(true, false, "", refused).?);
    try testing.expectEqualStrings(HINT, hint(true, false, "cp: Operation not permitted", "").?);
    try testing.expectEqual(@as(?[]const u8, null), hint(false, false, "", refused));
    try testing.expectEqual(@as(?[]const u8, null), hint(true, true, "", refused));
    try testing.expectEqual(@as(?[]const u8, null), hint(true, false, "", "No such file"));
    try testing.expectEqualStrings(HINT, hint(true, false, "", "x: Read-only file system").?);
}

test "sandbox guard: the hint names the path and what refused it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const rule = "the project policy rule \"deny file.write locked/**\"";
    const profile: Profile = .{
        .write_roots = &.{"/p"},
        .write_rules = &.{.{ .path = "/p/.ymir/local", .write = false }},
        .deny = &.{.{ .path = "/p/locked", .read = false, .why = rule }},
        .hide = &.{.{ .path = "/h/.tok", .tree = false }},
    };
    const deny_tail = ": " ++ rule ++ " denies it. Do not retry another way; ask the user to " ++
        "change that rule.\n";
    const redirect = "bash: line 1: locked/a: Operation not permitted\n";
    try testing.expectEqualStrings(
        "ymir: the sandbox refused a write to /p/locked/a" ++ deny_tail,
        try refused_line(arena, io, &profile, "/p", "", redirect),
    );
    const python = "PermissionError: [Errno 1] Operation not permitted: '/p/locked/b'\n";
    try testing.expectEqualStrings(
        "ymir: the sandbox refused a write to /p/locked/b" ++ deny_tail,
        try refused_line(arena, io, &profile, "/p", python, ""),
    );
    const bwrap_refusal = "bash: locked/c: Read-only file system\n";
    try testing.expectEqualStrings(
        "ymir: the sandbox refused a write to /p/locked/c" ++ deny_tail,
        try refused_line(arena, io, &profile, "/p", "", bwrap_refusal),
    );
    try testing.expectEqualStrings(
        "ymir: the sandbox refused a write to /p/.ymir/local/x: the profile keeps " ++
            "/p/.ymir/local read-only (ymir's state, git's hooks and config).\n",
        try refused_line(arena, io, &profile, "/p", "", "touch: /p/.ymir/local/x: " ++
            "Operation not permitted\n"),
    );
    try testing.expectEqualStrings(
        "ymir: the sandbox refused a write to /q/x: it is outside the writable trees (/p, the " ++
            "temp dir and tool caches).\n",
        try refused_line(arena, io, &profile, "/p", "", "touch: /q/x: Operation not permitted\n"),
    );
    // A path outside by `..` is resolved first.
    try testing.expect(std.mem.find(u8, try refused_line(arena, io, &profile, "/p", "", "touch: " ++
        "../q/y: Operation not permitted\n"), "refused a write to /q/y: it is outside") != null);
    // A hidden path and a writable one get none.
    try testing.expectEqualStrings("", try refused_line(arena, io, &profile, "/p", "", "cat: " ++
        "/h/.tok: Operation not permitted\n"));
    try testing.expectEqualStrings("", try refused_line(arena, io, &profile, "/p", "", "touch: " ++
        "x: Operation not permitted\n"));
    // A denial of reads names access, not a write.
    const read_rule: Profile = .{
        .write_roots = &.{"/p"},
        .deny = &.{.{ .path = "/p/keys", .read = true, .why = rule }},
    };
    try testing.expectEqualStrings(
        "ymir: the sandbox refused access to /p/keys/a" ++ deny_tail,
        try refused_line(arena, io, &read_rule, "/p", "", "cat: keys/a: Operation not permitted\n"),
    );
}

test "sandbox guard: the secret line offers the grant of a hidden path, else asks for the path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Grant = struct {
        asked: []const u8 = "",
        command: []const u8 = "",
        fn line(
            context: *anyopaque,
            _: std.mem.Allocator,
            path: []const u8,
            command: []const u8,
            _: *const std.atomic.Value(bool),
        ) error{OutOfMemory}![]const u8 {
            const grant: *@This() = @ptrCast(@alignCast(context));
            grant.asked = path;
            grant.command = command;
            return "granted\n";
        }
    };
    var answer: Grant = .{};
    const no_stop: std.atomic.Value(bool) = .init(false);
    const grant: SecretGrant = .{ .context = &answer, .line_fn = Grant.line };
    const profile: Profile = .{ .hide = &.{
        .{ .path = "/h/.cfg/app", .tree = true },
        .{ .path = "/h/.tok", .tree = false },
    } };
    const key = "tool: '/h/.cfg/app/key.json': Operation not permitted\n";
    try testing.expectEqualStrings(
        "granted\n",
        try secret_line(arena, &profile, grant, true, "tool run", "", key, &no_stop),
    );
    try testing.expectEqualStrings("/h/.cfg/app", answer.asked);
    try testing.expectEqualStrings("tool run", answer.command);
    const token = "open /h/.tok: Operation not permitted";
    try testing.expectEqualStrings(
        "granted\n",
        try secret_line(arena, &profile, grant, true, "cat x", token, "", &no_stop),
    );
    try testing.expectEqualStrings("/h/.tok", answer.asked);
    const no_path = "x: Operation not permitted\n";
    try testing.expectEqualStrings(
        ASK_PATH,
        try secret_line(arena, &profile, grant, true, "x", "", no_path, &no_stop),
    );
    // A name prefix is not the path.
    const prefix = "/h/.tokens: Operation not permitted\n";
    try testing.expectEqualStrings(
        ASK_PATH,
        try secret_line(arena, &profile, grant, true, "x", "", prefix, &no_stop),
    );
    // No grant: a hidden path gets no line; a run without ask_user{} is not told to call it.
    const ungranted = try secret_line(arena, &profile, null, true, "x", token, "", &no_stop);
    try testing.expectEqualStrings("", ungranted);
    const no_card = try secret_line(arena, &profile, grant, false, "x", "", no_path, &no_stop);
    try testing.expectEqualStrings("", no_card);
}
