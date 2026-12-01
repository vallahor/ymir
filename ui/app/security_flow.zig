//! Security mode switching, side-session mode lowering, start model selection, slow-start
//! warning timer, silent command settlement, pre-prompt start sync, and worker folder tracking.
//! reference: src/gui/app_security.odin:19-306
const std = @import("std");
const state_file = @import("state.zig");

const Allocator = std.mem.Allocator;
const SecurityMode = state_file.SecurityMode;
const assert = std.debug.assert;

pub const CLAUDE_BACKEND = "claude-code";
pub const ANTIGRAVITY_BACKEND = "antigravity";
pub const SILENT_PREFIX = "ymir:";
pub const MODE_ID = SILENT_PREFIX ++ "mode:";
pub const SANDBOX_ID = SILENT_PREFIX ++ "sandbox:";
pub const WORKERS_ID = SILENT_PREFIX ++ "workers";
pub const YMIR_START_MS: u64 = 20_000;
pub const WORKERS_SEEN_MAX: u32 = 64;
pub const PATH_BYTES_MAX: u32 = 512;

// reference: src/i18n/i18n.odin
pub const CLAUDE_NO_HOST =
    "Claude Code sessions run on the session host, which this OS does not have yet";
pub const ANTIGRAVITY_NO_HOST =
    "Antigravity sessions run on the session host, which this OS does not have yet";
pub const YMIR_NO_HOST = "Sessions run on the session host, which this OS does not have yet";

pub const BackendDriver = enum(u8) {
    ymir,
    claude,
    antigravity,

    pub fn backend_name(driver: BackendDriver) []const u8 {
        return switch (driver) {
            .ymir => "",
            .claude => CLAUDE_BACKEND,
            .antigravity => ANTIGRAVITY_BACKEND,
        };
    }

    pub fn from_state_driver(driver: state_file.Driver) BackendDriver {
        return switch (driver) {
            .ymir => .ymir,
            .claude => .claude,
        };
    }
};

pub fn is_external_backend(backend: []const u8) bool {
    const Known = enum { @"claude-code", antigravity };
    return std.meta.stringToEnum(Known, backend) != null;
}
pub const START_FAILED = "The agent failed to start";
pub const SANDBOX_CMD_ON = "OS sandbox on for this session";
pub const SANDBOX_CMD_OFF = "OS sandbox off for this session: bash runs without the OS boundary";

pub const ForkSide = enum(u8) {
    none,
    btw,
    oracle,

    pub fn wire_name(side: ForkSide) []const u8 {
        return switch (side) {
            .none => "",
            .btw => "btw",
            .oracle => "oracle",
        };
    }
};

pub const SideStart = struct {
    kind: ForkSide = .none,
    seed: []const u8 = "",
};

pub const ModelInputs = struct {
    want: []const u8 = "",
    project_model: []const u8 = "",
    default_model: []const u8 = "",
    last_model: []const u8 = "",
    reopen: bool = false,
    reopen_default: bool = false,
};

/// Chooses the start model from explicit pick, reopen policy, project default, global default,
/// and last-used model.
/// reference: src/gui/app_security.odin:26 (start_model)
pub fn start_model(inputs: ModelInputs) []const u8 {
    if (inputs.want.len > 0) return inputs.want;
    if (inputs.reopen and !inputs.reopen_default) return "";
    if (inputs.project_model.len > 0) return inputs.project_model;
    if (inputs.default_model.len > 0) return inputs.default_model;
    return inputs.last_model;
}

pub const StartParams = struct {
    cwd: []const u8,
    session: []const u8 = "",
    model: []const u8 = "",
    fallback: []const u8 = "",
    backend: []const u8 = "",
    mode: SecurityMode = .auto,
    fork_of: []const u8 = "",
    fork_side: ForkSide = .none,
    fork_seed: []const u8 = "",
};

pub const StartError = error{ NoHost, ClaudeNoHost, AntigravityNoHost, NotADir, StartFailed };

/// Assembles the host launch parameters for `agent_start` / `link_start`.
/// reference: src/gui/app_security.odin:40 (agent_start), :264 (link_start)
pub fn build_start_params(
    s: *const state_file.State,
    cwd: []const u8,
    driver: state_file.Driver,
    want: []const u8,
    fork: []const u8,
    session: []const u8,
    side: SideStart,
    is_btw: bool,
    btw_mode: SecurityMode,
    host_available: bool,
) StartError!StartParams {
    return build_start_params_for(
        s,
        cwd,
        .from_state_driver(driver),
        want,
        fork,
        session,
        side,
        is_btw,
        btw_mode,
        host_available,
    );
}

/// Assembles launch parameters for any backend driver, including Antigravity and Claude Code.
pub fn build_start_params_for(
    s: *const state_file.State,
    cwd: []const u8,
    driver: BackendDriver,
    want: []const u8,
    fork: []const u8,
    session: []const u8,
    side: SideStart,
    is_btw: bool,
    btw_mode: SecurityMode,
    host_available: bool,
) StartError!StartParams {
    const mode = if (is_btw) btw_mode else state_file.project_mode(s, cwd) orelse .auto;
    if (driver != .ymir and fork.len == 0) {
        if (!host_available) {
            return switch (driver) {
                .claude => error.ClaudeNoHost,
                .antigravity => error.AntigravityNoHost,
                .ymir => unreachable,
            };
        }
        return .{
            .cwd = cwd,
            .session = session,
            .model = want,
            .backend = driver.backend_name(),
            .mode = mode,
        };
    }
    if (!host_available) return error.NoHost;
    const project_model = s.project_models.get(cwd) orelse "";
    const chosen = start_model(.{
        .want = want,
        .project_model = project_model,
        .default_model = "",
        .last_model = s.settings.last_model,
        .reopen = session.len > 0 or fork.len > 0,
        .reopen_default = s.settings.reopen_default,
    });
    return .{
        .cwd = cwd,
        .session = session,
        .model = chosen,
        .mode = mode,
        .fork_of = fork,
        .fork_side = side.kind,
        .fork_seed = side.seed,
    };
}

/// Formats the directory or launch failure message for `link_start`.
/// reference: src/gui/app_security.odin:304
pub fn start_failure_text(buffer: *[640]u8, cwd: []const u8, is_dir: bool) []const u8 {
    if (!is_dir) {
        return std.mem.print(buffer, "not a directory: {s}", .{cwd}) catch START_FAILED;
    }
    return START_FAILED;
}

/// Tracks the 20 s slow-start warning timer; warns at most once per start.
/// reference: src/gui/app_security.odin:112 (ymir_start_tick)
pub const StartWatch = struct {
    started_ms: u64 = 0,

    pub fn begin(watch: *StartWatch, now_ms: u64) void {
        watch.started_ms = @max(now_ms, 1);
    }

    pub fn clear(watch: *StartWatch) void {
        watch.started_ms = 0;
    }

    pub const Tick = union(enum) {
        idle,
        wait_until: u64,
        warn_seconds: u64,
    };

    pub fn tick(watch: *StartWatch, starting: bool, now_ms: u64) Tick {
        if (!starting or watch.started_ms == 0) return .idle;
        const deadline = watch.started_ms +| YMIR_START_MS;
        if (now_ms < deadline) return .{ .wait_until = deadline };
        watch.started_ms = 0;
        return .{ .warn_seconds = YMIR_START_MS / 1000 };
    }
};

/// Whether the security mode can be changed right now.
/// reference: src/gui/app_security.odin:125 (mode_usable)
pub fn mode_usable(exited: bool, ext_ok: bool) bool {
    return exited or ext_ok;
}

/// Pending live mode change state and acknowledgement tracking.
/// reference: src/gui/app_security.odin:131 (mode_set), :144 (mode_keep)
pub const ModeSwitch = struct {
    pending: ?SecurityMode = null,

    pub const Action = union(enum) {
        none,
        /// Agent exited: mode saved directly for next start.
        saved: SecurityMode,
        /// Agent running: send live `/ymir-mode <m>` and keep pending until ACK.
        send_live: SecurityMode,
    };

    pub fn request(
        sw: *ModeSwitch,
        mode: SecurityMode,
        exited: bool,
        ext_ok: bool,
    ) Action {
        if (!mode_usable(exited, ext_ok)) return .none;
        if (exited) {
            sw.pending = null;
            return .{ .saved = mode };
        }
        sw.pending = mode;
        return .{ .send_live = mode };
    }

    pub fn send_failed(sw: *ModeSwitch) void {
        sw.pending = null;
    }
};

pub const SideSession = struct {
    btw: bool = false,
    oracle: bool = false,
    exited: bool = false,
    dir: []const u8 = "",
    btw_mode: SecurityMode = .auto,
};

/// Lowers any open non-oracle /btw session in `dir` that runs in a wider mode than `mode`.
/// Never raises a side session's mode. Returns the count lowered.
/// reference: src/gui/app_security.odin:158 (btw_mode_lower)
pub fn btw_mode_lower(sessions: []SideSession, dir: []const u8, mode: SecurityMode) u32 {
    var lowered: u32 = 0;
    for (sessions) |*side| {
        if (!side.btw or side.oracle) continue;
        if (!std.mem.eql(u8, side.dir, dir)) continue;
        if (@backingInt(mode) < @backingInt(side.btw_mode)) {
            side.btw_mode = mode;
            lowered += 1;
        }
    }
    return lowered;
}

/// Saves an acknowledged project mode (or keeps a side session's own mode) and lowers wider
/// /btw sessions in the same project.
/// reference: src/gui/app_security.odin:144 (mode_keep)
pub fn mode_keep(
    gpa: Allocator,
    s: *state_file.State,
    dir: []const u8,
    mode: SecurityMode,
    current_side: ?*SideSession,
    open_sides: []SideSession,
) Allocator.Error!u32 {
    if (current_side) |side| {
        if (side.btw) {
            side.btw_mode = mode;
            return 0;
        }
    }
    try state_file.set_project_mode(gpa, s, dir, mode);
    return btw_mode_lower(open_sides, dir, mode);
}

pub const SilentResponse = struct {
    id: []const u8,
    command: []const u8 = "",
    ok: bool = true,
    err: []const u8 = "",
};

pub const SilentOutcome = struct {
    handled: bool = false,
    keep_mode: ?SecurityMode = null,
    refresh_sandbox: bool = false,
    toast_info: ?[]const u8 = null,
    error_text: ?[]const u8 = null,
};

/// Settles internal `ymir:` command responses without touching the composer draft.
/// reference: src/gui/app_security.odin:169 (silent_response)
pub fn silent_response(
    sw: *ModeSwitch,
    resp: SilentResponse,
    err_buf: *[256]u8,
) SilentOutcome {
    if (!std.mem.startsWith(u8, resp.id, SILENT_PREFIX)) return .{};
    var out: SilentOutcome = .{ .handled = true };
    if (std.mem.eql(u8, resp.id, WORKERS_ID) and !resp.ok) return out;
    if (std.mem.startsWith(u8, resp.id, MODE_ID)) {
        const suffix = resp.id[MODE_ID.len..];
        if (state_file.mode_parse(suffix)) |mode| {
            if (resp.ok) out.keep_mode = mode;
            if (sw.pending == mode) sw.pending = null;
        }
    }
    if (std.mem.startsWith(u8, resp.id, SANDBOX_ID) and resp.ok) {
        const suffix = resp.id[SANDBOX_ID.len..];
        out.refresh_sandbox = true;
        out.toast_info = if (std.mem.eql(u8, suffix, "on")) SANDBOX_CMD_ON else SANDBOX_CMD_OFF;
    }
    if (!resp.ok) {
        out.error_text = if (resp.err.len > 0)
            resp.err
        else
            std.mem.print(err_buf, "{s} failed", .{resp.command}) catch "command failed";
    }
    return out;
}

/// Dirty-checked pre-prompt start settings fingerprint for `link_sync_start`.
/// reference: src/gui/app_security.odin:199 (link_sync_start)
pub const StartSync = struct {
    last_hash: u64 = 0,
    synced: bool = false,

    pub fn needs_sync(sync: *StartSync, mode: SecurityMode, prewalk: bool, workers_max: i32) bool {
        var h: std.hash.Wyhash = .init(0);
        const m: u8 = @backingInt(mode);
        const p: u8 = @intFromBool(prewalk);
        h.update(&.{ m, p });
        h.update(std.mem.asBytes(&workers_max));
        const next = h.final();
        if (sync.synced and sync.last_hash == next) return false;
        sync.last_hash = next;
        sync.synced = true;
        return true;
    }
};

/// Bounded deduplicated list of seen host project worker directories.
/// reference: src/gui/app_security.odin:208 (link_workers)
pub const WorkerDirs = struct {
    entries: [WORKERS_SEEN_MAX][PATH_BYTES_MAX]u8 = undefined,
    lens: [WORKERS_SEEN_MAX]u16 = @splat(0),
    count: u32 = 0,

    pub fn remember(dirs: *WorkerDirs, path: []const u8) bool {
        if (path.len == 0 or path.len > PATH_BYTES_MAX) return false;
        for (0..dirs.count) |i| {
            if (std.mem.eql(u8, dirs.entries[i][0..dirs.lens[i]], path)) return false;
        }
        if (dirs.count >= WORKERS_SEEN_MAX) return false;
        @memcpy(dirs.entries[dirs.count][0..path.len], path);
        dirs.lens[dirs.count] = @intCast(path.len);
        dirs.count += 1;
        return true;
    }

    pub fn at(dirs: *const WorkerDirs, index: u32) []const u8 {
        assert(index < dirs.count);
        return dirs.entries[index][0..dirs.lens[index]];
    }
};

const testing = std.testing;

// reference: src/gui/app_security.odin:26
test "security flow: start_model follows want, reopen, project, default, and last policy" {
    try testing.expectEqualStrings("a/pick", start_model(.{
        .want = "a/pick",
        .project_model = "a/proj",
        .default_model = "a/def",
        .last_model = "a/last",
    }));
    // Reopen without reopen_default keeps the session's own model ("").
    try testing.expectEqualStrings("", start_model(.{
        .project_model = "a/proj",
        .default_model = "a/def",
        .reopen = true,
        .reopen_default = false,
    }));
    // Reopen with reopen_default falls through to project -> default -> last.
    try testing.expectEqualStrings("a/proj", start_model(.{
        .project_model = "a/proj",
        .default_model = "a/def",
        .reopen = true,
        .reopen_default = true,
    }));
    try testing.expectEqualStrings("a/last", start_model(.{
        .last_model = "a/last",
    }));
}

// reference: src/gui/app_security.odin:112
test "security flow: start watch warns once at 20 seconds and clears" {
    var watch: StartWatch = .{};
    watch.begin(1000);
    try testing.expectEqual(StartWatch.Tick{ .wait_until = 21_000 }, watch.tick(true, 5000));
    try testing.expectEqual(StartWatch.Tick{ .warn_seconds = 20 }, watch.tick(true, 21_000));
    try testing.expectEqual(StartWatch.Tick.idle, watch.tick(true, 25_000));
}

// reference: src/gui/app_security.odin:131
test "security flow: mode_set, mode_keep, btw_mode_lower, and silent_response" {
    const gpa = testing.allocator;
    var st = state_file.defaults(.{});
    defer st.deinit(gpa);

    var sw: ModeSwitch = .{};
    try testing.expectEqual(ModeSwitch.Action.none, sw.request(.full, false, false));
    try testing.expectEqual(
        ModeSwitch.Action{ .send_live = .ask },
        sw.request(.ask, false, true),
    );
    try testing.expectEqual(@as(?SecurityMode, .ask), sw.pending);

    var err_buf: [256]u8 = undefined;
    const ack = silent_response(&sw, .{ .id = "ymir:mode:ask", .ok = true }, &err_buf);
    try testing.expect(ack.handled);
    try testing.expectEqual(@as(?SecurityMode, .ask), ack.keep_mode);
    try testing.expectEqual(@as(?SecurityMode, null), sw.pending);

    var sides = [_]SideSession{
        .{ .btw = true, .oracle = false, .dir = "/p", .btw_mode = .full },
        .{ .btw = true, .oracle = false, .dir = "/p", .btw_mode = .read_only },
        .{ .btw = true, .oracle = true, .dir = "/p", .btw_mode = .full },
    };
    const lowered = try mode_keep(gpa, &st, "/p", .ask, null, &sides);
    try testing.expectEqual(@as(u32, 1), lowered);
    try testing.expectEqual(SecurityMode.ask, sides[0].btw_mode);
    try testing.expectEqual(SecurityMode.read_only, sides[1].btw_mode);
    try testing.expectEqual(SecurityMode.full, sides[2].btw_mode);

    const sb = silent_response(&sw, .{ .id = "ymir:sandbox:off", .ok = true }, &err_buf);
    try testing.expect(sb.refresh_sandbox);
    try testing.expectEqualStrings(SANDBOX_CMD_OFF, sb.toast_info.?);

    const fail = silent_response(
        &sw,
        .{ .id = "ymir:mode:full", .command = "steer", .ok = false },
        &err_buf,
    );
    try testing.expectEqualStrings("steer failed", fail.error_text.?);
}

// reference: src/gui/app_security.odin:199
test "security flow: link_sync_start deduplicates and link_workers tracks unique dirs" {
    var sync: StartSync = .{};
    try testing.expect(sync.needs_sync(.auto, false, 4));
    try testing.expect(!sync.needs_sync(.auto, false, 4));
    try testing.expect(sync.needs_sync(.ask, false, 4));

    var dirs: WorkerDirs = .{};
    try testing.expect(dirs.remember("/p/.ymir/workers"));
    try testing.expect(!dirs.remember("/p/.ymir/workers"));
    try testing.expect(dirs.remember("/q/.ymir/workers"));
    try testing.expectEqual(@as(u32, 2), dirs.count);
    try testing.expectEqualStrings("/p/.ymir/workers", dirs.at(0));
}

// no reference test: Zig GUI security_flow Antigravity backend start params
test "security flow: antigravity backend start params and external backend check" {
    const gpa = testing.allocator;
    var st: state_file.State = .{};
    defer st.deinit(gpa);
    try testing.expect(is_external_backend(CLAUDE_BACKEND));
    try testing.expect(is_external_backend(ANTIGRAVITY_BACKEND));
    try testing.expect(!is_external_backend("ymir"));

    const params = try build_start_params_for(
        &st,
        "/repo",
        .antigravity,
        "antigravity/default",
        "",
        "",
        .{},
        false,
        .ask,
        true,
    );
    try testing.expectEqualStrings(ANTIGRAVITY_BACKEND, params.backend);
    try testing.expectEqualStrings("antigravity/default", params.model);
    try testing.expectError(error.AntigravityNoHost, build_start_params_for(
        &st,
        "/repo",
        .antigravity,
        "",
        "",
        "",
        .{},
        false,
        .ask,
        false,
    ));
}
