//! The Claude Code backend: the session's turns run in one `claude` child that speaks
//! stream-json on its stdin and stdout (one socket pair end). The runner pulls the child's
//! lines through `next`: they become the same agent outputs as the native agent's. Claude runs
//! its own tools, so ymir's policy reaches it through three levers:
//! - the `--settings` file: the floor and the deny and ask rules Claude's syntax can say, and
//!   `disableBypassPermissionsMode` when any ask exists;
//! - `can_use_tool`: each permission prompt of Claude goes through the policy check first; a
//!   deny or an allow answers at once, an ask opens the user's card. The check runs on its own
//!   thread with the turn's stop, so a subagent's ask that waits up its chain does not hold the
//!   runner's thread, and an abort ends it at once as a deny;
//! - the child starts under the shells' sandbox profile, with the network on and Claude's own
//!   config trees writable.
//! The child starts at the session's open; a start failure is kept, and the next prompt tries
//! one new start: the prompt fails only when that start fails too. Claude's session id is kept (the
//! `SessionKeep` seam) and given back with
//! `--resume` to the next child: a crash ends the child, and the next prompt starts a new one.
//! A cancel sends Claude's interrupt control request; only a child that does not end its turn
//! within `interrupt_wait_ms` is ended.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const protocol = @import("../wire/protocol.zig");
const anthropic = @import("../providers/anthropic.zig");
const codec = @import("../wire/codec.zig");
const agent_module = @import("agent.zig");
const Output = agent_module.Output;
const stdio = @import("../mcp/stdio.zig");
const paths = @import("../platform/paths.zig");
const policy_layers = @import("../policy/layers.zig");
const Clock = @import("../clock.zig").Clock;
const secret_mask = @import("../agent/secret_mask.zig");
const claude_settings = @import("claude_settings.zig");
const products = @import("../backend/products.zig");
const notes = @import("../agent/notes.zig");
const claude_catalog = @import("claude_catalog.zig");

const IS_WINDOWS = builtin.os.tag == .windows;
const Fd = stdio.Fd;

/// The agent backends of a session (`--backend`, session/create's `backend`); the tags are
/// the wire names.
pub const Backend = agent_module.Backend;

/// The backend of a wire name; the empty name is the default, ymir.
pub fn backend_of(text: []const u8) error{Backend}!Backend {
    if (text.len == 0) return .ymir;
    return std.meta.stringToEnum(Backend, text) orelse error.Backend;
}

/// Resolves the target backend for a `provider/id` model name, or null if `model` does not have
/// a valid `provider/id` shape. A `claude-code/<id>` model always runs in Claude Code (lesson
/// 165; a0301b53d src/agent/claude.odin:13).
pub fn backend_for_model(model: []const u8) ?Backend {
    const slash = std.mem.findScalar(u8, model, '/') orelse return null;
    if (slash == 0 or slash + 1 >= model.len) return null;
    const provider = model[0..slash];
    if (products.parse_id(provider)) |id| {
        return switch (id) {
            .@"claude-code" => .@"claude-code",
            .antigravity => .antigravity,
            .codex => .codex,
        };
    }
    return .ymir;
}

/// The provider name the backend reports in its stats.
pub const PROVIDER = "claude-code";
/// The context window that the backend reports for each of Claude's models (the app's
/// CLAUDE_WINDOW).
pub const WINDOW: i64 = 200_000;
/// The seed of Claude Code's model list (`claude-code/<id>`): shown only while the route has no
/// cache file (`claude_catalog`). It never gates use: any valid id is sent.
pub const MODELS = [_]agent_module.Model{
    .{
        .provider = PROVIDER,
        .id = "sonnet",
        .name = "Claude Sonnet (Claude Code)",
        .context_window = WINDOW,
    },
    .{
        .provider = PROVIDER,
        .id = "opus",
        .name = "Claude Opus (Claude Code)",
        .context_window = WINDOW,
    },
    .{
        .provider = PROVIDER,
        .id = "haiku",
        .name = "Claude Haiku (Claude Code)",
        .context_window = WINDOW,
    },
    .{
        .provider = PROVIDER,
        .id = "claude-fable-5-2",
        .name = "Claude Fable 5.2 (Claude Code)",
        .context_window = WINDOW,
    },
};
/// The model id that a claude-code session shows before Claude names its own: Claude's
/// `--model` alias of its default.
pub const DEFAULT_MODEL = "default";
pub const MISSING_TEXT = "Claude Code did not start: Claude Code (claude) is not on PATH.\n" ++
    "Install it and log in (claude auth login), then send the prompt again.";
const START_FAILED_TEXT = "Claude Code did not start";
const UNSUPPORTED_TEXT = "Claude Code did not start: this system cannot run the claude child yet";
const SETTINGS_FAILED_TEXT =
    "Claude Code did not start: ymir's policy settings file was not written";
const ENDED_TEXT = "Claude Code ended before the turn was done";
const WRITE_FAILED_TEXT = "Claude Code did not take the input: its stdin is closed";
const LINE_LIMIT_TEXT = "Claude Code sent a line over the size limit";
const USER_DENIED_TEXT = "the user denied it";
const INTERRUPTED_TEXT = "the turn was interrupted";
/// The warning of each steer the child had on its stdin and did not answer when it ended.
const STEER_LOST_TEXT = "Claude Code ended before it read this message; send it again: ";
/// The bytes of a steer's text that its warning keeps.
const STEER_TEXT_BYTES_MAX: u16 = 4096;
/// The unanswered steers of one turn that get a warning; an older one goes first.
const STEERS_MAX: u32 = 256;
/// A cancel waits at most this long for Claude to end its turn, then ends the child.
pub const INTERRUPT_WAIT_MS: u32 = 2000;
/// The settings file, beside the session's session.db.
pub const SETTINGS_FILE = "claude-settings.json";
/// The longest line from Claude.
const LINE_BYTES_MAX: usize = 16 << 20;
/// Lines one pull reads at most before it returns.
const LINES_PER_PULL_MAX: u32 = 256;
const READ_CHUNK: usize = 64 * 1024;
/// A write to Claude's stdin waits at most this long for room.
const SEND_WAIT_MS: u32 = 2000;
const POLL_MS: i32 = 10;
/// The most arguments of the claude child.
pub const ARGV_MAX = 24;

/// Claude's permission modes, as its `--permission-mode` and `set_permission_mode` name them.
pub const PermissionMode = enum {
    default,
    acceptEdits,
    plan,
    bypassPermissions,
    auto,
};

/// The Claude mode of ymir's security mode. `full` is bypass, unless an ask rule disabled the
/// bypass: then Claude's `auto` mode.
pub fn permission_mode_of(mode: policy_layers.Mode, bypass_off: bool) PermissionMode {
    return switch (mode) {
        .read_only => .plan,
        .ask => .default,
        .auto => .acceptEdits,
        .full => if (bypass_off) .auto else .bypassPermissions,
    };
}

/// The argv of the claude child, in Claude's flag order. `exe`: the program; `settings`: the
/// settings file (empty: none); `bypass_off`: the settings disable the bypass mode.
pub fn claude_argv(
    buffer: *[ARGV_MAX][]const u8,
    exe: []const u8,
    settings: []const u8,
    bypass_off: bool,
    mode: ?PermissionMode,
    model: []const u8,
    resume_id: []const u8,
) []const []const u8 {
    var list: std.ArrayList([]const u8) = .initBuffer(buffer);
    list.appendSliceAssumeCapacity(&.{
        exe,
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--permission-prompt-tool",
        "stdio",
    });
    if (settings.len > 0) list.appendSliceAssumeCapacity(&.{ "--settings", settings });
    if (!bypass_off) list.appendAssumeCapacity("--allow-dangerously-skip-permissions");
    if (mode) |value| list.appendSliceAssumeCapacity(&.{ "--permission-mode", @tagName(value) });
    if (model.len > 0) list.appendSliceAssumeCapacity(&.{ "--model", model });
    if (resume_id.len > 0) list.appendSliceAssumeCapacity(&.{ "--resume", resume_id });
    return list.items;
}

/// The agent of the session's backend: `native` (ymir's agent or the fake agent) or the
/// claude child. The backend is settled at the runner's open, before the first call; its
/// stats show which route runs (the claude child's provider is `claude-code`).
pub const BackendAgent = struct {
    backend: Backend = .ymir,
    native: agent_module.Agent,
    claude: *ClaudeAgent,
    /// Optional codemode-only Claude Code driver (`backend_driver.zig`); null uses `claude`.
    claude_driver: ?agent_module.Agent = null,
    /// Optional codemode-only Antigravity driver (`backend_driver.zig`).
    antigravity_driver: ?agent_module.Agent = null,
    /// Optional codemode-only Codex CLI driver (`backend_driver.zig`).
    codex_driver: ?agent_module.Agent = null,
    /// True when `native.models()` already includes discovery-gated external backend catalogs.
    discovered_in_native: bool = false,
    /// True after a non-native backend ran a prompt, so native must reload session.db history.
    native_dirty: bool = false,
    /// Optional callback fired before routing a prompt to native when `native_dirty` is set.
    on_native_resume_ctx: ?*anyopaque = null,
    on_native_resume_fn: ?*const fn (ctx: ?*anyopaque) void = null,

    pub fn has_drivers(backend_agent: *const BackendAgent) bool {
        return backend_agent.claude_driver != null or
            backend_agent.antigravity_driver != null or
            backend_agent.codex_driver != null;
    }

    pub fn agent(backend_agent: *BackendAgent) agent_module.Agent {
        return .{ .context = backend_agent, .vtable = &vtable };
    }

    /// Resolves the target backend for `model` (`provider/id`), verifying that the target
    /// driver exists. Returns null for `.fake` or invalid names.
    pub fn target_backend_of(backend_agent: *BackendAgent, model: []const u8) ?Backend {
        if (backend_agent.backend == .fake) return null;
        const target = backend_for_model(model) orelse return null;
        return switch (target) {
            .ymir => .ymir,
            .fake => null,
            .antigravity => if (backend_agent.antigravity_driver != null) .antigravity else null,
            .codex => if (backend_agent.codex_driver != null) .codex else null,
            .@"claude-code" => if (backend_agent.claude_driver != null)
                .@"claude-code"
            else
                null,
        };
    }

    /// At the session's open and at each turn start: the child of a claude-code session with
    /// no driver starts here.
    pub fn refresh(backend_agent: *BackendAgent) error{OutOfMemory}!void {
        switch (backend_agent.backend) {
            .ymir, .fake, .antigravity, .codex => {},
            .@"claude-code" => if (backend_agent.claude_driver == null) {
                try backend_agent.claude.open();
            },
        }
    }

    /// Exposes backend switching to `Runner`. When external `BackendDriver`s are attached,
    /// enables full mid-session switching across ymir, antigravity, and claude-code; otherwise
    /// preserves the legacy cold claude-code move behavior.
    pub fn backend_sink(backend_agent: *BackendAgent) agent_module.BackendSink {
        if (backend_agent.has_drivers()) {
            return .{
                .context = backend_agent,
                .to_ymir_fn = to_ymir,
                .switch_backend_fn = switch_backend_cb,
                .target_backend_fn = target_backend_cb,
                .native_models_fn = native_models,
            };
        }
        return .{
            .context = backend_agent,
            .to_ymir_fn = to_ymir,
            .native_models_fn = native_models,
        };
    }

    fn native_models(
        context: ?*anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const agent_module.Model {
        return from(context.?).native.models(arena);
    }

    fn target_backend_cb(context: ?*anyopaque, model: []const u8) ?Backend {
        return from(context.?).target_backend_of(model);
    }

    fn switch_backend_cb(context: ?*anyopaque, target: Backend) void {
        from(context.?).switch_backend(target);
    }

    /// Switches the active backend without recreating the session. Idle external drivers stay
    /// parked so returning to them reuses their process; `deinit` closes every driver cleanly.
    pub fn switch_backend(backend_agent: *BackendAgent, target: Backend) void {
        if (backend_agent.backend == target) return;
        const prev = backend_agent.backend;
        backend_agent.backend = target;
        if (prev == .@"claude-code" and backend_agent.claude_driver == null) {
            assert(!backend_agent.claude.running);
            backend_agent.claude.close();
        }
    }

    fn to_ymir(context: ?*anyopaque) void {
        const backend_agent = from(context.?);
        assert(backend_agent.backend == .@"claude-code" or
            backend_agent.backend == .antigravity or
            backend_agent.backend == .codex);
        assert(!backend_agent.claude.running);
        backend_agent.backend = .ymir;
        backend_agent.claude.close();
    }

    const vtable: agent_module.Agent.VTable = .{
        .prompt = forward_prompt,
        .steer = forward_steer,
        .steer_pending = forward_steer_pending,
        .submit = forward_submit,
        .withdraw = forward_withdraw,
        .swap_steers = forward_swap_steers,
        .abort = forward_abort,
        .next = forward_next,
        .answer = forward_answer,
        .deny_note = forward_deny_note,
        .stats = forward_stats,
        .select_model = forward_select_model,
        .models = forward_models,
        .models_with_mode = forward_models_with_mode,
        .catalogs = forward_catalogs,
        .usable = forward_usable,
        .selected = forward_selected,
        .capture = forward_capture,
        .payload = forward_payload,
        .notice = forward_notice,
        .compact = forward_compact,
    };

    fn from(context: *anyopaque) *BackendAgent {
        return @ptrCast(@alignCast(context));
    }

    fn current(backend_agent: *BackendAgent) agent_module.Agent {
        return switch (backend_agent.backend) {
            .ymir, .fake => backend_agent.native,
            .@"claude-code" => backend_agent.claude_driver orelse backend_agent.claude.agent(),
            .antigravity => backend_agent.antigravity_driver orelse backend_agent.native,
            .codex => backend_agent.codex_driver orelse backend_agent.native,
        };
    }

    pub fn uses_native(backend_agent: *const BackendAgent) bool {
        return switch (backend_agent.backend) {
            .ymir, .fake => true,
            .@"claude-code" => false,
            .antigravity => backend_agent.antigravity_driver == null,
            .codex => backend_agent.codex_driver == null,
        };
    }

    fn forward_prompt(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void {
        const backend_agent = from(context);
        if (backend_agent.uses_native()) {
            backend_agent.resume_native();
        } else {
            backend_agent.native_dirty = true;
        }
        return backend_agent.current().prompt(input);
    }

    /// The own backend loads the history again when a turn of another backend came meanwhile.
    fn resume_native(backend_agent: *BackendAgent) void {
        if (!backend_agent.native_dirty) return;
        backend_agent.native_dirty = false;
        if (backend_agent.on_native_resume_fn) |resume_fn| {
            resume_fn(backend_agent.on_native_resume_ctx);
        }
    }

    /// Null (the backend has no `submit`): the runner calls `prompt` or `steer`.
    fn forward_submit(
        context: *anyopaque,
        item: agent_module.UserItem,
        delivery: agent_module.Delivery,
        model_prefix: []const u8,
    ) error{OutOfMemory}!?bool {
        const backend_agent = from(context);
        if (delivery == .prompt and backend_agent.uses_native()) backend_agent.resume_native();
        return backend_agent.current().submit(item, delivery, model_prefix);
    }

    fn forward_withdraw(context: *anyopaque, id: []const u8) agent_module.Withdrawal {
        return from(context).current().withdraw(id);
    }

    fn forward_swap_steers(context: *anyopaque, a: []const u8, b: []const u8) bool {
        return from(context).current().swap_steers(a, b);
    }

    fn forward_steer(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool {
        return from(context).current().steer(input);
    }

    fn forward_steer_pending(context: *anyopaque) bool {
        return from(context).current().steer_pending();
    }

    fn forward_abort(context: *anyopaque) bool {
        return from(context).current().abort();
    }

    fn forward_next(context: *anyopaque) ?Output {
        return from(context).current().next();
    }

    fn forward_answer(context: *anyopaque, key: agent_module.ApprovalKey, allow: bool) void {
        from(context).current().answer(key, allow);
    }

    fn forward_deny_note(
        context: *anyopaque,
        key: agent_module.ApprovalKey,
        note: []const u8,
    ) void {
        from(context).current().deny(key, note);
    }

    fn forward_stats(context: *anyopaque) agent_module.Stats {
        return from(context).current().stats();
    }

    fn forward_capture(context: *anyopaque) i64 {
        return from(context).current().capture();
    }

    fn forward_payload(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const u8 {
        return from(context).current().payload(arena);
    }

    fn forward_notice(
        context: *anyopaque,
        value: agent_module.Notice,
    ) error{OutOfMemory}!void {
        return from(context).current().send_notice(value);
    }

    fn forward_compact(
        context: *anyopaque,
        arena: std.mem.Allocator,
        instructions: []const u8,
    ) std.mem.Allocator.Error!agent_module.Compact {
        return from(context).current().compact_with(arena, instructions);
    }

    /// The runner gives the model at the start of each turn.
    fn forward_select_model(context: *anyopaque, model: []const u8) error{OutOfMemory}!void {
        const backend_agent = from(context);
        try backend_agent.current().select_model(model);
        return backend_agent.refresh();
    }

    fn append_unique_models(
        arena: std.mem.Allocator,
        out: *std.ArrayList(agent_module.Model),
        rows: []const agent_module.Model,
    ) error{OutOfMemory}!void {
        for (rows) |row| {
            const exists = for (out.items) |prior| {
                if (std.mem.eql(u8, prior.provider, row.provider) and
                    std.mem.eql(u8, prior.id, row.id)) break true;
            } else false;
            if (!exists) try out.append(arena, row);
        }
    }

    fn has_provider(rows: []const agent_module.Model, provider: []const u8) bool {
        for (rows) |row| {
            if (std.mem.eql(u8, row.provider, provider)) return true;
        }
        return false;
    }

    fn drop_provider(out: *std.ArrayList(agent_module.Model), provider: []const u8) void {
        var kept: usize = 0;
        for (out.items) |row| {
            if (std.mem.eql(u8, row.provider, provider)) continue;
            out.items[kept] = row;
            kept += 1;
        }
        out.shrinkRetainingCapacity(kept);
    }

    /// Unified model catalog across backends when drivers are attached; preserves the legacy
    /// child-only catalog when running with `ClaudeAgent` alone.
    fn forward_models(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const agent_module.Model {
        return forward_models_with_mode(context, arena, .cached);
    }

    fn forward_models_with_mode(
        context: *anyopaque,
        arena: std.mem.Allocator,
        mode: agent_module.ModelQueryMode,
    ) error{OutOfMemory}![]const agent_module.Model {
        const backend_agent = from(context);
        if (!backend_agent.has_drivers()) {
            return switch (backend_agent.backend) {
                .ymir, .fake => backend_agent.native.models_with_mode(arena, mode),
                .@"claude-code" => &MODELS,
                .antigravity, .codex => backend_agent.native.models_with_mode(arena, mode),
            };
        }
        var out: std.ArrayList(agent_module.Model) = .empty;
        const base_models = try backend_agent.native.models_with_mode(arena, mode);
        try append_unique_models(arena, &out, base_models);
        if (!backend_agent.discovered_in_native) {
            if (backend_agent.claude_driver) |drv| {
                try append_unique_models(arena, &out, try drv.models_with_mode(arena, mode));
            }
            if (backend_agent.antigravity_driver) |drv| {
                try append_unique_models(arena, &out, try drv.models_with_mode(arena, mode));
            }
            if (backend_agent.codex_driver) |drv| {
                try append_unique_models(arena, &out, try drv.models_with_mode(arena, mode));
            }
        } else {
            // Native already includes discovered external backends; ensure the active external
            // backend's catalog stays visible even if started explicitly before discovery.
            // Native lists Claude Code's seed when discovery found claude: the driver's list
            // takes its place (the driver shows the seed while the route has no list).
            if (backend_agent.claude_driver) |drv| {
                const offered = has_provider(out.items, PROVIDER);
                if (offered or backend_agent.backend == .@"claude-code") {
                    drop_provider(&out, PROVIDER);
                    try append_unique_models(arena, &out, try drv.models_with_mode(arena, mode));
                }
            }
            if (backend_agent.codex_driver) |drv| {
                const offered = has_provider(out.items, "codex");
                if (offered or backend_agent.backend == .codex) {
                    drop_provider(&out, "codex");
                    try append_unique_models(arena, &out, try drv.models_with_mode(arena, mode));
                }
            }
            switch (backend_agent.backend) {
                .antigravity => if (backend_agent.antigravity_driver) |drv| {
                    try append_unique_models(arena, &out, try drv.models_with_mode(arena, mode));
                },
                .@"claude-code", .codex, .ymir, .fake => {},
            }
        }
        for (out.items) |*row| {
            row.login = row.login or products.parse_id(row.provider) != null;
        }
        return out.items;
    }

    fn append_unique_catalogs(
        arena: std.mem.Allocator,
        out: *std.ArrayList(agent_module.Catalog),
        rows: []const agent_module.Catalog,
    ) error{OutOfMemory}!void {
        for (rows) |row| {
            const exists = for (out.items) |prior| {
                if (std.mem.eql(u8, prior.provider, row.provider)) break true;
            } else false;
            if (!exists) try out.append(arena, row);
        }
    }

    fn forward_catalogs(
        context: *anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const agent_module.Catalog {
        const backend_agent = from(context);
        if (!backend_agent.has_drivers()) {
            return backend_agent.current().catalogs(arena);
        }
        var out: std.ArrayList(agent_module.Catalog) = .empty;
        try append_unique_catalogs(arena, &out, try backend_agent.native.catalogs(arena));
        if (backend_agent.claude_driver) |drv| {
            try append_unique_catalogs(arena, &out, try drv.catalogs(arena));
        }
        if (backend_agent.antigravity_driver) |drv| {
            try append_unique_catalogs(arena, &out, try drv.catalogs(arena));
        }
        if (backend_agent.codex_driver) |drv| {
            try append_unique_catalogs(arena, &out, try drv.catalogs(arena));
        }
        return out.items;
    }

    fn forward_usable(
        context: *anyopaque,
        arena: std.mem.Allocator,
        model: []const u8,
    ) error{OutOfMemory}!bool {
        const backend_agent = from(context);
        if (!backend_agent.has_drivers()) {
            return switch (backend_agent.backend) {
                .ymir, .fake => backend_agent.native.usable(arena, model),
                .@"claude-code" => claude_catalog.usable(model),
                .antigravity, .codex => backend_agent.native.usable(arena, model),
            };
        }
        if (backend_agent.target_backend_of(model)) |target| {
            return switch (target) {
                .antigravity => if (backend_agent.antigravity_driver) |drv|
                    drv.usable(arena, model)
                else
                    false,
                .codex => if (backend_agent.codex_driver) |drv|
                    drv.usable(arena, model)
                else
                    false,
                .@"claude-code" => if (backend_agent.claude_driver) |drv|
                    drv.usable(arena, model)
                else
                    claude_catalog.usable(model),
                .ymir, .fake => backend_agent.native.usable(arena, model),
            };
        }
        return backend_agent.native.usable(arena, model);
    }

    /// The selected model of the agent of the route; empty: the model of its stats.
    fn forward_selected(context: *anyopaque) []const u8 {
        const route_agent = from(context).current();
        const selected_fn = route_agent.vtable.selected orelse return "";
        return selected_fn(route_agent.context);
    }
};

/// Where Claude's session id goes once its init line names a new one (session.db). `none`
/// keeps nothing.
pub const SessionKeep = struct {
    context: ?*anyopaque = null,
    keep_fn: ?*const fn (context: ?*anyopaque, id: []const u8) void = null,

    pub const none: SessionKeep = .{};

    pub fn keep(sink: SessionKeep, id: []const u8) void {
        const keep_fn = sink.keep_fn orelse return;
        keep_fn(sink.context, id);
    }
};

const Profile = @import("../sandbox/profile.zig");
const Guard = @import("../sandbox/guard.zig").Guard;
const SandboxSwitch = @import("../harness/procs.zig").SandboxSwitch;

pub const ChildSandbox = struct {
    guard: *const Guard,
    base: *const ?Profile,
    own: []const []const u8,
    setting: SandboxSwitch,

    pub fn init(
        guard: *const Guard,
        base: *const ?Profile,
        own: []const []const u8,
        setting: SandboxSwitch,
    ) ChildSandbox {
        return .{ .guard = guard, .base = base, .own = own, .setting = setting };
    }

    fn at_start(
        child: ChildSandbox,
        arena: std.mem.Allocator,
        storage: *Profile,
    ) std.mem.Allocator.Error!?stdio.Sandbox {
        if (!child.setting.on()) return null;
        const base = child.base.* orelse return null;
        storage.* = try claude_settings.sandbox_profile(arena, base, child.own);
        return .{ .guard = child.guard, .profile = storage };
    }
};

test "claude child reads the sandbox switch at launch" {
    const Setting = struct {
        on: bool = false,

        fn read(context: *anyopaque) bool {
            const setting: *@This() = @ptrCast(@alignCast(context));
            return setting.on;
        }
    };
    var setting: Setting = .{};
    const guard: Guard = .{ .kind = .seatbelt, .available = true };
    var base: ?Profile = .{ .sockets_deny = &.{"/old"} };
    const child = ChildSandbox.init(&guard, &base, &.{"/own"}, .{
        .context = &setting,
        .on_fn = Setting.read,
    });
    var storage: Profile = undefined;
    try std.testing.expect((try child.at_start(std.testing.allocator, &storage)) == null);
    base = .{ .sockets_deny = &.{"/new"} };
    setting.on = true;
    const sandbox = (try child.at_start(std.testing.allocator, &storage)) orelse
        return error.TestUnexpectedResult;
    const profile = sandbox.profile orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/new", profile.sockets_deny[0]);
    try std.testing.expectEqualStrings("/own", profile.own[0]);
    try std.testing.expectEqual(Profile.NetMode.on, profile.net.mode);
    setting.on = false;
    try std.testing.expect((try child.at_start(std.testing.allocator, &storage)) == null);
}

pub const Config = struct {
    /// Set when the caller may not start a process that can read the account login.
    start_refusal: ?[]const u8 = null,
    /// The program: `claude`, searched in `path_env`, or a path.
    exe: []const u8 = "claude",
    /// "NAME=value" entries; the child gets exactly these.
    env: []const []const u8,
    path_env: []const u8,
    cwd: ?[]const u8 = null,
    /// The settings file's path; empty: no `--settings`.
    settings_path: []const u8 = "",
    /// The sandbox of the child; null: no sandbox.
    sandbox: ?ChildSandbox = null,
    /// How long a cancel waits for Claude to end its turn.
    interrupt_wait_ms: u32 = INTERRUPT_WAIT_MS,
    /// The values ymir knows to be secret: masked in each tool result with the key shapes,
    /// before the result reaches the session and the event log.
    secrets: ?*secret_mask.Known = null,
    /// Builds `secrets` again before each line of tool results.
    secrets_refresh: secret_mask.Refresh = .none,
    /// The model when the `model` setting names none: the host's `YMIR_MODEL`, as for ymir's
    /// own agent.
    default_model: []const u8 = "",
};

/// The line types of Claude's stream-json output that the backend reads; others are skipped.
const LineType = enum { system, assistant, user, result, stream_event, control_request };
const BlockType = enum { text, tool_use, tool_result };
/// Claude's tools that have a name in ymir. Another tool (NotebookEdit too) keeps its own name.
const ClaudeTool = enum { Bash, Read, Edit, MultiEdit, Write, Glob, Grep, LS, Task, Agent };

pub const ClaudeAgent = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    config: Config,
    gate: agent_module.Gate = .none,
    keep: SessionKeep = .none,
    /// The settings file text (lever 1), owned; empty: no file.
    settings: []u8 = &.{},
    bypass_off: bool = false,
    mode: ?PermissionMode = null,
    model: std.ArrayList(u8) = .empty,
    /// The model of Claude's last init line: the one it runs when `model` is empty.
    init_model: std.ArrayList(u8) = .empty,
    session_id: std.ArrayList(u8) = .empty,
    host: stdio.Host = undefined,
    live: bool = false,
    /// The failure text of the last start; null: none. While it is kept, `open` does not
    /// start the child: the next prompt does.
    start_failure: ?[]const u8 = null,
    /// When a cancel's wait for the end of Claude's turn runs out; null: no cancel waits.
    interrupt_deadline_ms: ?i64 = null,
    fd: Fd = -1,
    /// Bytes read past the last whole line.
    pending: std.ArrayList(u8) = .empty,
    closed: bool = false,
    running: bool = false,
    /// User messages sent in this turn whose result has not come.
    outstanding: u32 = 0,
    /// The steers of this turn that Claude did not answer yet, oldest first: each is a u16
    /// length (little endian) and its text.
    steers: std.ArrayList(u8) = .empty,
    steer_count: u32 = 0,
    /// Claude answered the prompt of this turn: the next result answers the oldest steer.
    prompt_answered: bool = false,
    message_open: bool = false,
    /// Outputs of the last read, handed out in order; their texts live in `arena`.
    outputs: std.ArrayList(Output) = .empty,
    output_head: u32 = 0,
    arena: std.heap.ArenaAllocator,
    /// The permission prompt that waits for the user's answer.
    ask_request: std.ArrayList(u8) = .empty,
    ask_call: std.ArrayList(u8) = .empty,
    ask_input: std.ArrayList(u8) = .empty,
    /// The permission prompt whose policy check runs on its own thread; null: none.
    check: ?Check = null,
    /// The stop of the running check: an abort sets it, and a waiting ask ends as a deny.
    check_stop: std.atomic.Value(bool) = .init(false),
    /// Set by the check's thread when `check_result` is ready.
    check_done: std.atomic.Value(bool) = .init(false),
    /// Written by the check's thread; read after its join.
    check_result: agent_module.GateResult = .allow,
    /// The texts of `check`.
    check_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, clock: Clock, config: Config) ClaudeAgent {
        return .{
            .gpa = gpa,
            .io = io,
            .clock = clock,
            .config = config,
            .arena = .init(gpa),
            .check_arena = .init(gpa),
        };
    }

    pub fn deinit(claude: *ClaudeAgent) void {
        claude.stop_check();
        claude.stop_child();
        claude.gpa.free(claude.settings);
        claude.model.deinit(claude.gpa);
        claude.init_model.deinit(claude.gpa);
        claude.session_id.deinit(claude.gpa);
        claude.pending.deinit(claude.gpa);
        claude.steers.deinit(claude.gpa);
        claude.outputs.deinit(claude.gpa);
        claude.ask_request.deinit(claude.gpa);
        claude.ask_call.deinit(claude.gpa);
        claude.ask_input.deinit(claude.gpa);
        claude.arena.deinit();
        claude.check_arena.deinit();
        claude.* = undefined;
    }

    pub fn agent(claude: *ClaudeAgent) agent_module.Agent {
        return .{ .context = claude, .vtable = &vtable };
    }

    /// The session id that the next child resumes (a stored one at the start).
    pub fn set_session(claude: *ClaudeAgent, id: []const u8) error{OutOfMemory}!void {
        claude.session_id.clearRetainingCapacity();
        try claude.session_id.appendSlice(claude.gpa, id);
    }

    /// The settings for the next child; takes `settings.text` (allocated with `gpa`).
    pub fn set_settings(claude: *ClaudeAgent, settings: claude_settings.Settings) void {
        claude.gpa.free(claude.settings);
        claude.settings = settings.text;
        claude.bypass_off = settings.bypass_off;
    }

    /// The security mode: the next child's `--permission-mode`, and the running child's mode
    /// now. A write that fails shows at the next turn.
    pub fn set_mode(claude: *ClaudeAgent, mode: policy_layers.Mode) void {
        const next_mode = permission_mode_of(mode, claude.bypass_off);
        claude.mode = next_mode;
        if (!claude.live) return;
        var buffer: [256]u8 = undefined;
        const line = std.mem.print(
            &buffer,
            "{{\"type\":\"control_request\",\"request_id\":\"ymir-mode-{d}\",\"request\":{{\"sub" ++
                "type\":\"set_permission_mode\",\"mode\":\"{s}\"}}}}",
            .{ claude.clock.wall_ms(), @tagName(next_mode) },
        ) catch unreachable;
        claude.send(line) catch |err| switch (err) {
            error.Closed => {},
        };
    }

    /// Starts the child when none runs and no start failure waits for a prompt. A start that
    /// fails is kept: the next prompt tries one new start.
    pub fn open(claude: *ClaudeAgent) error{OutOfMemory}!void {
        if (claude.live or claude.start_failure != null) return;
        claude.start_failure = try claude.start_child();
    }

    /// Ends the child when no turn runs: the session moved to another backend.
    pub fn close(claude: *ClaudeAgent) void {
        if (claude.running) return;
        claude.stop_child();
    }

    const vtable: agent_module.Agent.VTable = .{
        .prompt = prompt,
        .steer = steer,
        .abort = abort,
        .next = next,
        .answer = answer,
        .stats = stats,
        .select_model = select_model,
    };

    fn from(context: *anyopaque) *ClaudeAgent {
        return @ptrCast(@alignCast(context));
    }

    fn select_model(context: *anyopaque, model: []const u8) error{OutOfMemory}!void {
        const claude = from(context);
        const named = if (model.len > 0) model else claude.config.default_model;
        // `claude-code/<id>` names one of Claude's models; another provider's model is not
        // Claude's, so Claude keeps its own.
        const prefix = PROVIDER ++ "/";
        const id = if (std.mem.startsWith(u8, named, prefix)) named[prefix.len..] else "";
        if (std.mem.eql(u8, id, claude.model.items)) return;
        claude.model.clearRetainingCapacity();
        try claude.model.appendSlice(claude.gpa, id);
        // The child started at the open: it takes the new model now. A write that fails
        // shows at the next turn. Claude's own default model has no name, so an empty id
        // waits for the next child.
        if (!claude.live or id.len == 0) return;
        var line: std.Io.Writer.Allocating = .init(claude.gpa);
        defer line.deinit();
        line.writer.print(
            "{{\"type\":\"control_request\",\"request_id\":\"ymir-model-{d}\",\"request\":{{\"su" ++
                "btype\":\"set_model\",\"model\":{f}}}}}",
            .{ claude.clock.wall_ms(), std.json.fmt(id, .{}) },
        ) catch return error.OutOfMemory;
        claude.send(line.written()) catch |err| switch (err) {
            error.Closed => {},
        };
    }

    fn stats(context: *anyopaque) agent_module.Stats {
        const claude = from(context);
        const model = if (claude.model.items.len > 0)
            claude.model.items
        else
            claude.init_model.items;
        return .{
            .provider = PROVIDER,
            .model = model,
            .context_window = WINDOW,
        };
    }

    fn prompt(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!void {
        const claude = from(context);
        assert(!claude.running);
        claude.running = true;
        claude.outstanding = 0;
        claude.clear_steers();
        claude.message_open = false;
        claude.clear_outputs();
        try claude.finish_interrupt();
        if (claude.live) {
            // A child that ended while idle: a new one takes the prompt.
            try claude.read_available();
            if (claude.closed) claude.stop_child();
        }
        if (!claude.live) {
            // One new start, also after a failed start at the open. A failure is kept, so
            // the open at the next turn does not start again before its prompt does.
            claude.start_failure = try claude.start_child();
            if (claude.start_failure) |why| return claude.fail(why);
        }
        try claude.send_user(input);
    }

    fn steer(context: *anyopaque, input: protocol.Input) error{OutOfMemory}!bool {
        const claude = from(context);
        if (!claude.running or !claude.live or claude.outstanding == 0) return false;
        try claude.send_user(input);
        if (claude.live) try claude.keep_steer(input.text);
        return claude.live;
    }

    /// Keeps the start of a steer's text for its warning if the child ends first.
    fn keep_steer(claude: *ClaudeAgent, text: []const u8) error{OutOfMemory}!void {
        if (claude.steer_count == STEERS_MAX) claude.drop_steer();
        const kept: u16 = @intCast(@min(text.len, STEER_TEXT_BYTES_MAX));
        try claude.steers.ensureUnusedCapacity(claude.gpa, 2 + kept);
        var length: [2]u8 = undefined;
        std.mem.writeInt(u16, &length, kept, .little);
        claude.steers.appendSliceAssumeCapacity(&length);
        claude.steers.appendSliceAssumeCapacity(text[0..kept]);
        claude.steer_count += 1;
    }

    /// The oldest kept steer's text; it stays kept.
    fn first_steer(claude: *ClaudeAgent) []const u8 {
        assert(claude.steer_count > 0);
        const length = std.mem.readInt(u16, claude.steers.items[0..2], .little);
        return claude.steers.items[2 .. 2 + length];
    }

    fn drop_steer(claude: *ClaudeAgent) void {
        if (claude.steer_count == 0) return;
        const size = 2 + claude.first_steer().len;
        const rest = claude.steers.items.len - size;
        @memmove(claude.steers.items[0..rest], claude.steers.items[size..]);
        claude.steers.shrinkRetainingCapacity(rest);
        claude.steer_count -= 1;
    }

    fn clear_steers(claude: *ClaudeAgent) void {
        claude.steers.clearRetainingCapacity();
        claude.steer_count = 0;
        claude.prompt_answered = false;
    }

    /// The child ended in the turn: one warning for each steer it did not answer, as a new
    /// child does not have them.
    fn warn_steers(claude: *ClaudeAgent) error{OutOfMemory}!void {
        const arena = claude.arena.allocator();
        while (claude.steer_count > 0) {
            claude.push(.{ .warning = try std.mem.concat(
                arena,
                u8,
                &.{ STEER_LOST_TEXT, claude.first_steer() },
            ) });
            claude.drop_steer();
        }
    }

    /// Sends Claude's interrupt control request: Claude ends its turn, and the child stays for
    /// the next prompt, which drops the rest of the interrupted turn first. A failed write
    /// ends the child.
    fn abort(context: *anyopaque) bool {
        const claude = from(context);
        if (!claude.running) return false;
        claude.running = false;
        claude.clear_outputs();
        claude.clear_ask();
        claude.clear_steers();
        claude.stop_check();
        if (!claude.live) return true;
        var buffer: [160]u8 = undefined;
        const line = std.mem.print(
            &buffer,
            "{{\"type\":\"control_request\",\"request_id\":\"ymir-interrupt-{d}\",\"request\":{" ++
                "{\"subtype\":\"interrupt\"}}}}",
            .{claude.clock.wall_ms()},
        ) catch unreachable;
        claude.send(line) catch {
            claude.stop_child();
            return true;
        };
        claude.interrupt_deadline_ms = claude.clock.wall_ms() + claude.config.interrupt_wait_ms;
        return true;
    }

    /// Drops the rest of the interrupted turn, up to Claude's result line. Waits at most until
    /// the cancel's deadline, then ends the child: the next prompt starts a new one.
    fn finish_interrupt(claude: *ClaudeAgent) error{OutOfMemory}!void {
        const deadline = claude.interrupt_deadline_ms orelse return;
        const waits_max = claude.config.interrupt_wait_ms / @as(u32, @intCast(POLL_MS)) + 1;
        var waits: u32 = 0;
        while (waits <= waits_max) : (waits += 1) {
            if (try claude.drop_interrupted()) {
                claude.interrupt_deadline_ms = null;
                return;
            }
            if (IS_WINDOWS or !claude.live or claude.clock.wall_ms() >= deadline) break;
            var poll_fd = [1]std.c.pollfd{.{
                .fd = claude.fd,
                .events = std.c.POLL.IN,
                .revents = 0,
            }};
            _ = std.c.poll(&poll_fd, 1, POLL_MS);
        }
        claude.stop_child();
    }

    /// Reads what Claude sent and drops the lines of the interrupted turn. True: its result
    /// line came. The end of the stream ends the child.
    fn drop_interrupted(claude: *ClaudeAgent) error{OutOfMemory}!bool {
        try claude.read_available();
        var lines: u32 = 0;
        while (lines < LINES_PER_PULL_MAX) : (lines += 1) {
            const arena = claude.arena.allocator();
            const line = try claude.take_line(arena) orelse break;
            if (try claude.drop_line(arena, line)) return true;
        }
        if (claude.pending.items.len > LINE_BYTES_MAX or (lines == 0 and
            claude.closed)) claude.stop_child();
        return false;
    }

    /// One line of an interrupted turn: the session id is kept, a permission prompt is
    /// denied, the rest is dropped. True: Claude's result line, the end of the turn.
    fn drop_line(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        line: []const u8,
    ) error{OutOfMemory}!bool {
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            line,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const object = object_of(value) orelse return false;
        const line_type = std.meta.stringToEnum(
            LineType,
            string_of(object.get("type")) orelse return false,
        ) orelse return false;
        switch (line_type) {
            .system => try claude.keep_session(
                string_of(object.get("session_id")) orelse return false,
            ),
            .result => return true,
            .control_request => {
                const request_id = string_of(object.get("request_id")) orelse return false;
                try claude.send_permission(request_id, .deny, "{}", INTERRUPTED_TEXT);
            },
            .assistant, .user, .stream_event => {},
        }
        return false;
    }

    fn clear_ask(claude: *ClaudeAgent) void {
        claude.ask_request.clearRetainingCapacity();
        claude.ask_call.clearRetainingCapacity();
        claude.ask_input.clearRetainingCapacity();
    }

    fn answer(context: *anyopaque, key: agent_module.ApprovalKey, allow: bool) void {
        const claude = from(context);
        if (!std.mem.eql(u8, key.call_id, claude.ask_call.items)) return;
        const behavior: Behavior = if (allow) .allow else .deny;
        claude.send_permission(
            claude.ask_request.items,
            behavior,
            claude.ask_input.items,
            USER_DENIED_TEXT,
        ) catch |err| std.log.warn("claude: the answer was not sent: {t}", .{err});
        claude.clear_ask();
    }

    fn next(context: *anyopaque) ?Output {
        const claude = from(context);
        if (claude.output_head < claude.outputs.items.len) return claude.take_output();
        if (!claude.running) return null;
        claude.clear_outputs();
        claude.pull() catch claude.push(.{ .failure = .{ .text = "out of memory" } });
        if (claude.output_head < claude.outputs.items.len) return claude.take_output();
        return .pending;
    }

    fn take_output(claude: *ClaudeAgent) Output {
        const output = claude.outputs.items[claude.output_head];

        claude.output_head += 1;
        switch (output) {
            .done, .failure, .ended => claude.running = false,
            else => {},
        }
        return output;
    }

    fn clear_outputs(claude: *ClaudeAgent) void {
        claude.outputs.clearRetainingCapacity();
        claude.output_head = 0;
        _ = claude.arena.reset(.retain_capacity);
    }

    /// Adds one output; out of memory drops it, and the turn ends failed.
    fn push(claude: *ClaudeAgent, output: Output) void {
        claude.outputs.append(claude.gpa, output) catch {
            claude.outputs.clearRetainingCapacity();
            claude.outputs.appendAssumeCapacity(.{ .failure = .{ .text = "out of memory" } });
        };
    }

    /// The turn ends failed with `text`, a static string.
    fn fail(claude: *ClaudeAgent, text: []const u8) error{OutOfMemory}!void {
        try claude.outputs.append(claude.gpa, .{ .failure = .{ .text = text } });
    }

    /// Reads what Claude sent and turns whole lines into outputs. The end of the stream
    /// ends the child and the turn.
    fn pull(claude: *ClaudeAgent) error{OutOfMemory}!void {
        // Claude waits for the answer of a prompt under check: the next lines wait too.
        if (try claude.check_waits(claude.arena.allocator())) return;
        try claude.read_available();
        var lines: u32 = 0;
        while (lines < LINES_PER_PULL_MAX) : (lines += 1) {
            const arena = claude.arena.allocator();
            const line = try claude.take_line(arena) orelse break;
            try claude.handle_line(arena, line);
            if (!claude.running or claude.check != null) return;
        }
        if (claude.pending.items.len > LINE_BYTES_MAX) {
            claude.stop_child();
            return claude.fail(LINE_LIMIT_TEXT);
        }
        if (lines == 0 and claude.closed) {
            claude.stop_child();
            if (claude.running) {
                try claude.warn_steers();
                try claude.outputs.append(claude.gpa, .{ .ended = ENDED_TEXT });
            }
        }
    }

    /// The first whole line read, copied to `arena` and taken out; null: none yet.
    fn take_line(claude: *ClaudeAgent, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        const end = std.mem.findScalar(u8, claude.pending.items, '\n') orelse return null;
        const line = try arena.dupe(u8, std.mem.trimEnd(u8, claude.pending.items[0..end], "\r"));
        const rest = claude.pending.items.len - end - 1;
        @memmove(claude.pending.items[0..rest], claude.pending.items[end + 1 ..]);
        claude.pending.shrinkRetainingCapacity(rest);
        return line;
    }

    fn read_available(claude: *ClaudeAgent) error{OutOfMemory}!void {
        if (IS_WINDOWS or claude.closed or !claude.live) return;
        var reads: u32 = 0;
        // Each pass reads one chunk; the line limit bounds the passes.
        while (claude.pending.items.len <= LINE_BYTES_MAX) : (reads += 1) {
            try claude.pending.ensureUnusedCapacity(claude.gpa, READ_CHUNK);
            const free = claude.pending.unusedCapacitySlice();
            const n = std.c.read(claude.fd, free.ptr, @min(free.len, READ_CHUNK));

            if (n > 0) {
                claude.pending.items.len += @intCast(n);
                continue;
            }
            if (n < 0) switch (std.c.errno(n)) {
                .AGAIN, .INTR => return,
                else => {},
            };
            claude.closed = true;
            return;
        }
    }

    fn handle_line(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        line: []const u8,
    ) error{OutOfMemory}!void {
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            line,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not JSON: Claude's own log text; nothing for the session.
            else => return,
        };
        const object = object_of(value) orelse return;
        const line_type = std.meta.stringToEnum(
            LineType,
            string_of(object.get("type")) orelse return,
        ) orelse return;
        switch (line_type) {
            .system => {
                if (string_of(object.get("model"))) |model| {
                    claude.init_model.clearRetainingCapacity();
                    try claude.init_model.appendSlice(claude.gpa, model);
                }
                try claude.keep_session(string_of(object.get("session_id")) orelse return);
            },
            .stream_event => {
                const event = object_of(object.get("event") orelse return) orelse return;
                // The child owns its transport. This is its first observable request event.
                const delta = object_of(event.get("delta") orelse return) orelse return;
                const text = string_of(delta.get("text")) orelse return;
                if (!claude.message_open) {
                    claude.push(.message_start);
                    claude.message_open = true;
                }
                claude.push(.{ .delta = text });
            },
            .assistant => try claude.assistant_message(arena, object),
            .user => try claude.tool_results(arena, object),
            .result => {
                claude.outstanding -|= 1;
                // Claude answers in order: the prompt first, then each steer.
                if (claude.prompt_answered) claude.drop_steer() else claude.prompt_answered = true;
                if (object.get("is_error")) |flag| if (flag == .bool and flag.bool) {
                    const text = string_of(object.get("result")) orelse
                        string_of(object.get("subtype")) orelse "Claude Code failed";
                    claude.push(.{ .failure = .{ .text = text } });
                    return;
                };
                if (claude.outstanding == 0) claude.push(.done);
            },
            .control_request => try claude.control_request(arena, object),
        }
    }

    fn keep_session(claude: *ClaudeAgent, id: []const u8) error{OutOfMemory}!void {
        if (id.len == 0 or std.mem.eql(u8, id, claude.session_id.items)) return;
        try claude.set_session(id);
        claude.keep.keep(id);
    }

    fn assistant_message(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        object: std.json.ObjectMap,
    ) error{OutOfMemory}!void {
        const message = object_of(object.get("message") orelse return) orelse return;
        const content = message.get("content") orelse return;
        if (content != .array) return;
        for (content.array.items) |item| {
            const block = object_of(item) orelse continue;
            const block_type = std.meta.stringToEnum(
                BlockType,
                string_of(block.get("type")) orelse continue,
            ) orelse continue;
            switch (block_type) {
                .text => {
                    const text = string_of(block.get("text")) orelse continue;
                    if (!claude.message_open) claude.push(.message_start);
                    claude.message_open = false;
                    claude.push(.{ .message_end = text });
                },
                .tool_use => claude.push(.{ .tool_start = .{
                    .call_id = string_of(block.get("id")) orelse "",
                    .name = string_of(block.get("name")) orelse "",
                    .args = try std.json.Stringify.valueAlloc(
                        arena,
                        block.get("input") orelse .null,
                        .{},
                    ),
                } }),
                .tool_result => {},
            }
        }
    }

    fn tool_results(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        object: std.json.ObjectMap,
    ) error{OutOfMemory}!void {
        const message = object_of(object.get("message") orelse return) orelse return;
        const content = message.get("content") orelse return;
        if (content != .array) return;
        claude.config.secrets_refresh.run();
        for (content.array.items) |item| {
            const block = object_of(item) orelse continue;
            const block_type = std.meta.stringToEnum(
                BlockType,
                string_of(block.get("type")) orelse continue,
            ) orelse continue;
            if (block_type != .tool_result) continue;
            const result = block.get("content") orelse .null;
            const raw = string_of(result) orelse try std.json.Stringify.valueAlloc(
                arena,
                result,
                .{},
            );
            // Claude's own model saw the result; the session and the event log get it masked.
            const output = (try secret_mask.mask(arena, raw, claude.config.secrets)).text;
            const is_error = if (block.get("is_error")) |flag| flag == .bool and
                flag.bool else false;
            claude.push(.{ .tool_end = .{
                .call_id = string_of(block.get("tool_use_id")) orelse "",
                .output = output,
                .is_error = is_error,
            } });
        }
    }

    /// Claude's permission prompt: the policy check answers it, or the user does.
    fn control_request(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        object: std.json.ObjectMap,
    ) error{OutOfMemory}!void {
        const request_id = string_of(object.get("request_id")) orelse return;
        const request = object_of(object.get("request") orelse return) orelse return;
        const Subtype = enum { can_use_tool };
        _ = std.meta.stringToEnum(
            Subtype,
            string_of(request.get("subtype")) orelse return,
        ) orelse return;
        const tool_name = string_of(request.get("tool_name")) orelse "";
        const tool_use_id = string_of(request.get("tool_use_id")) orelse request_id;
        const input = if (request.get("input")) |value|
            try std.json.Stringify.valueAlloc(arena, value, .{})
        else
            "{}";
        // A bare shell sleep waits blind: the codemode waits end when a subagent ends or mail
        // comes.
        if (std.meta.stringToEnum(ClaudeTool, tool_name) == .Bash) {
            const fields = object_of(request.get("input") orelse .null);
            const command = if (fields) |map| string_of(map.get("command")) orelse "" else "";
            if (notes.sleep_only_seconds(command) != null)
                return claude.send_permission(request_id, .deny, input, notes.SLEEP_REFUSAL);
        }
        const mapped = try tool_call_of(
            arena,
            tool_name,
            tool_use_id,
            request.get("input") orelse .null,
        );
        if (mapped.checked) return claude.start_check(arena, request_id, input, mapped.call);
        const ask: agent_module.GateResult = .{ .ask = .{
            .call_id = tool_use_id,
            .tool = mapped.call.name,
            .what = mapped.call.args,
        } };
        try claude.answer_prompt(arena, request_id, input, tool_use_id, ask);
    }

    /// Starts the policy check of a permission prompt on its own thread, with the turn's stop.
    /// A thread that does not start leaves the check on the runner's thread.
    fn start_check(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        request_id: []const u8,
        input: []const u8,
        call: agent_module.ToolCall,
    ) error{OutOfMemory}!void {
        assert(claude.check == null);
        _ = claude.check_arena.reset(.retain_capacity);
        const kept = claude.check_arena.allocator();
        const kept_call: agent_module.ToolCall = .{
            .id = try kept.dupe(u8, call.id),
            .name = try kept.dupe(u8, call.name),
            .args = try kept.dupe(u8, call.args),
            .stop = &claude.check_stop,
        };
        const kept_request = try kept.dupe(u8, request_id);
        const kept_input = try kept.dupe(u8, input);
        claude.check_stop.store(false, .release);
        claude.check_done.store(false, .release);
        const thread = std.Thread.spawn(.{}, run_check, .{ claude, kept_call }) catch |err| {
            std.log.warn("claude: the policy check runs on the runner's thread: {t}", .{err});
            const result = claude.gate.check(kept_call);
            return claude.answer_prompt(arena, request_id, input, call.id, result);
        };
        claude.check = .{
            .thread = thread,
            .request_id = kept_request,
            .input = kept_input,
            .call_id = kept_call.id,
        };
    }

    /// The check's thread: one policy check, then the done flag.
    fn run_check(claude: *ClaudeAgent, call: agent_module.ToolCall) void {
        claude.check_result = claude.gate.check(call);
        claude.check_done.store(true, .release);
    }

    /// Answers the prompt under check once its thread ended. True: the check still runs.
    fn check_waits(claude: *ClaudeAgent, arena: std.mem.Allocator) error{OutOfMemory}!bool {
        const check = claude.check orelse return false;
        if (!claude.check_done.load(.acquire)) return true;
        check.thread.join();
        claude.check = null;
        const result = claude.check_result;
        try claude.answer_prompt(arena, check.request_id, check.input, check.call_id, result);
        return false;
    }

    /// Stops the running check and waits for its thread: a subagent's waiting ask ends as the
    /// deny "the run was stopped". Claude gets a deny with the check's text.
    fn stop_check(claude: *ClaudeAgent) void {
        const check = claude.check orelse return;
        claude.check_stop.store(true, .release);
        check.thread.join();
        claude.check = null;
        const why = switch (claude.check_result) {
            .deny => |text| text,
            .allow, .ask => INTERRUPTED_TEXT,
        };
        claude.send_permission(check.request_id, .deny, check.input, why) catch |err|
            std.log.warn("claude: the deny was not sent: {t}", .{err});
    }

    /// The answer of the policy check `result` to permission prompt `request_id`.
    fn answer_prompt(
        claude: *ClaudeAgent,
        arena: std.mem.Allocator,
        request_id: []const u8,
        input: []const u8,
        tool_use_id: []const u8,
        result: agent_module.GateResult,
    ) error{OutOfMemory}!void {
        switch (result) {
            .allow => try claude.send_permission(request_id, .allow, input, ""),
            .deny => |why| try claude.send_permission(request_id, .deny, input, why),
            .ask => |approval| {
                try replace(claude.gpa, &claude.ask_request, request_id);
                try replace(claude.gpa, &claude.ask_call, tool_use_id);
                try replace(claude.gpa, &claude.ask_input, input);
                claude.push(.{ .approval = .{
                    .call_id = claude.ask_call.items,
                    .tool = try arena.dupe(u8, approval.tool),
                    .what = try arena.dupe(u8, approval.what),
                    .policy = try arena.dupe(u8, approval.policy),
                    .audit_id = approval.audit_id,
                    .asked = try arena.dupe(u8, approval.asked),
                } });
            },
        }
    }

    const Behavior = enum { allow, deny };

    /// The control response to permission prompt `request_id`. A failed write shows as the
    /// end of the stream.
    fn send_permission(
        claude: *ClaudeAgent,
        request_id: []const u8,
        behavior: Behavior,
        input: []const u8,
        message: []const u8,
    ) error{OutOfMemory}!void {
        var line: std.Io.Writer.Allocating = .init(claude.gpa);
        defer line.deinit();
        const writer = &line.writer;
        writer.print(
            "{{\"type\":\"control_response\",\"response\":{{\"subtype\":\"success\",\"request_id" ++
                "\":{f},\"response\":{{\"behavior\":\"{s}\"",
            .{ std.json.fmt(request_id, .{}), @tagName(behavior) },
        ) catch return error.OutOfMemory;
        switch (behavior) {
            .allow => writer.print(
                ",\"updatedInput\":{s}",
                .{if (input.len > 0) input else "{}"},
            ) catch return error.OutOfMemory,
            .deny => writer.print(
                ",\"message\":{f}",
                .{std.json.fmt(message, .{})},
            ) catch return error.OutOfMemory,
        }
        writer.writeAll("}}}") catch return error.OutOfMemory;
        claude.send(line.written()) catch |err| switch (err) {
            error.Closed => {},
        };
    }

    fn send_user(claude: *ClaudeAgent, input: protocol.Input) error{OutOfMemory}!void {
        var line: std.Io.Writer.Allocating = .init(claude.gpa);
        defer line.deinit();
        write_user(&line.writer, input) catch return error.OutOfMemory;
        claude.send(line.written()) catch {
            claude.stop_child();
            return claude.fail(WRITE_FAILED_TEXT);
        };
        claude.outstanding += 1;
    }

    fn write_user(out: *std.Io.Writer, input: protocol.Input) std.Io.Writer.Error!void {
        try out.writeAll("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":");
        if (input.images.len == 0) {
            try codec.write_string(out, input.text);
        } else {
            try out.writeByte('[');
            if (input.text.len > 0) {
                try out.writeAll("{\"type\":\"text\",\"text\":");
                try codec.write_string(out, input.text);
                try out.writeAll("},");
            }
            for (input.images, 0..) |image, index| {
                if (index != 0) try out.writeByte(',');
                try anthropic.write_image(out, .{
                    .media_type = image.mime_type,
                    .data = image.base64,
                });
            }
            try out.writeByte(']');
        }
        try out.writeAll("}}");
    }

    /// Writes one line to Claude's stdin; waits at most `SEND_WAIT_MS` for room.
    fn send(claude: *ClaudeAgent, bytes: []const u8) error{Closed}!void {
        if (IS_WINDOWS or !claude.live) return error.Closed;
        assert(std.mem.findScalar(u8, bytes, '\n') == null);
        var parts = [_][]const u8{ bytes, "\n" };
        var waits: u32 = 0;
        for (&parts) |*part| {
            var rest = part.*;
            while (rest.len > 0) {
                const flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;
                const n = std.c.send(claude.fd, rest.ptr, rest.len, flags);
                if (n > 0) {
                    rest = rest[@intCast(n)..];
                    continue;
                }
                switch (std.c.errno(n)) {
                    .INTR => continue,
                    .AGAIN => {
                        waits += 1;
                        if (waits * POLL_MS > SEND_WAIT_MS) return error.Closed;
                        var poll_fd = [1]std.c.pollfd{.{
                            .fd = claude.fd,
                            .events = std.c.POLL.OUT,
                            .revents = 0,
                        }};
                        _ = std.c.poll(&poll_fd, 1, POLL_MS);
                    },
                    else => return error.Closed,
                }
            }
        }
    }

    /// Starts the child. Returns the failure text of a start that did not happen.
    fn start_child(claude: *ClaudeAgent) error{OutOfMemory}!?[]const u8 {
        assert(!claude.live);
        if (claude.config.start_refusal) |why| return why;
        if (IS_WINDOWS) return UNSUPPORTED_TEXT;
        var scratch: std.heap.ArenaAllocator = .init(claude.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        // Under the sandbox wrapper a missing program would start (the wrapper) and end at
        // once: look for it first.
        const exe = try paths.find_program(
            arena,
            claude.io,
            claude.config.path_env,
            claude.config.exe,
        ) orelse return MISSING_TEXT;
        const settings_path = if (claude.settings.len > 0) claude.config.settings_path else "";
        if (settings_path.len > 0) {
            write_settings_no_follow(claude.io, settings_path, claude.settings) catch
                return SETTINGS_FAILED_TEXT;
        }
        var argv_buffer: [ARGV_MAX][]const u8 = undefined;
        const argv = claude_argv(
            &argv_buffer,
            exe,
            settings_path,
            claude.bypass_off,
            claude.mode,
            claude.model.items,
            claude.session_id.items,
        );
        const spawn: stdio.Spawn = .{
            .argv = argv,
            .env = claude.config.env,
            .cwd = claude.config.cwd,
        };
        var storage: Profile = undefined;
        claude.host.start(
            claude.gpa,
            claude.io,
            claude.clock,
            &.{spawn},
            if (claude.config.sandbox) |child| try child.at_start(arena, &storage) else null,
        ) catch return START_FAILED_TEXT;
        const fd = claude.host.socket(0) orelse {
            claude.host.deinit();
            return START_FAILED_TEXT;
        };
        claude.live = true;
        claude.fd = fd;
        claude.closed = false;
        claude.pending.clearRetainingCapacity();
        return null;
    }

    /// Kills and reaps the child and closes its socket.
    fn stop_child(claude: *ClaudeAgent) void {
        if (!claude.live) return;
        claude.host.deinit();
        claude.live = false;
        claude.fd = -1;
        claude.closed = true;
        claude.message_open = false;
        claude.interrupt_deadline_ms = null;
    }
};

/// A permission prompt whose policy check runs on its own thread. The texts live in the
/// agent's `check_arena`.
const Check = struct {
    thread: std.Thread,
    request_id: []const u8,
    input: []const u8,
    call_id: []const u8,
};

fn replace(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    list.clearRetainingCapacity();
    try list.appendSlice(gpa, text);
}

fn object_of(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn string_of(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    return switch (present) {
        .string => |text| text,
        else => null,
    };
}

/// A Claude tool call in ymir's form. `checked`: the policy check knows the tool and decides
/// it; else no rule applies and the user's card asks.
const Mapped = struct { call: agent_module.ToolCall, checked: bool };

/// The ymir form of a Claude tool call: Read, Write, Edit, MultiEdit, Bash, Grep, Glob and LS
/// become ymir's tools for the policy check; Task and Agent become `subagent`; any other tool
/// keeps Claude's name and raw input.
fn tool_call_of(
    arena: std.mem.Allocator,
    name: []const u8,
    id: []const u8,
    input: std.json.Value,
) error{OutOfMemory}!Mapped {
    const raw: Mapped = .{ .call = .{
        .id = id,
        .name = name,
        .args = try std.json.Stringify.valueAlloc(arena, input, .{}),
    }, .checked = false };
    const tool = std.meta.stringToEnum(ClaudeTool, name) orelse return raw;
    const fields = object_of(input) orelse return raw;
    const ymir_name: []const u8, const key: []const u8, const value: []const u8 = switch (tool) {
        .Bash => .{ "bash", "command", string_of(fields.get("command")) orelse return raw },
        .Read => .{ "read", "path", string_of(fields.get("file_path")) orelse return raw },
        .Edit, .MultiEdit => .{
            "edit",
            "path",
            string_of(fields.get("file_path")) orelse return raw,
        },
        .Write => .{ "write", "path", string_of(fields.get("file_path")) orelse return raw },
        .Glob => .{ "find", "path", string_of(fields.get("path")) orelse "." },
        .Grep => .{ "grep", "path", string_of(fields.get("path")) orelse "." },
        .LS => .{ "ls", "path", string_of(fields.get("path")) orelse "." },
        .Task, .Agent => {
            // Claude's subagents are not ymir's subagents: no rule applies to them.
            const args = try arena.print("{{\"task\":{f},\"agent\":{f}}}", .{ std.json.fmt(
                string_of(fields.get("prompt")) orelse "",
                .{},
            ), std.json.fmt(string_of(fields.get("subagent_type")) orelse "", .{}) });
            return .{ .call = .{ .id = id, .name = "subagent", .args = args }, .checked = false };
        },
    };
    const args = try arena.print("{{\"{s}\":{f}}}", .{ key, std.json.fmt(value, .{}) });
    return .{ .call = .{ .id = id, .name = ymir_name, .args = args }, .checked = true };
}

/// The mapped call of Claude's tool `name` with input `input_json`, as "name args checked".
fn mapped_test(arena: std.mem.Allocator, name: []const u8, input_json: []const u8) ![]const u8 {
    const input = try std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{});
    const mapped = try tool_call_of(arena, name, "t1", input);
    return arena.print("{s} {s} {}", .{ mapped.call.name, mapped.call.args, mapped.checked });
}

test "image input: Claude Code receives a base64 image content block" {
    const testing = std.testing;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try ClaudeAgent.write_user(&out.writer, .{
        .text = " look [Image #1]\n ",
        .images = &.{.{ .mime_type = "image/png", .base64 = "iVBORw0KGgo=" }},
    });
    try testing.expectEqualStrings(
        "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":[" ++
            "{\"type\":\"text\",\"text\":\" look [Image #1]\\n \"}," ++
            "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\"," ++
            "\"data\":\"iVBORw0KGgo=\"}}]}}",
        out.written(),
    );
}

test "runner claude: tool map: Task becomes subagent with its task and agent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        "subagent {\"task\":\"find x\",\"agent\":\"Explore\"} false",
        try mapped_test(
            arena_state.allocator(),
            "Task",
            "{\"prompt\":\"find x\",\"subagent_type\":\"Explore\"}",
        ),
    );
}

test "runner claude: tool map: Agent becomes subagent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        "subagent {\"task\":\"go\",\"agent\":\"\"} false",
        try mapped_test(arena_state.allocator(), "Agent", "{\"prompt\":\"go\"}"),
    );
}

test "runner claude: tool map: NotebookEdit is not mapped: it keeps its name and raw input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectEqualStrings(
        "NotebookEdit {\"notebook_path\":\"/p/a.ipynb\"} false",
        try mapped_test(
            arena_state.allocator(),
            "NotebookEdit",
            "{\"notebook_path\":\"/p/a.ipynb\"}",
        ),
    );
}

test "runner claude: lever verdicts: the policy check answers each prompt; refusals audited" {
    const testing = std.testing;
    const PolicyGate = @import("../policy/gate.zig");
    const sqlite = @import("../store/sqlite.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const policy = try policy_layers.Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes\"}," ++
            "{\"allow\":\"exec git status\"}," ++
            "{\"ask\":\"exec npm publish *\"},{\"deny\":\"file.write secret/**\"}," ++
            "{\"deny\":\"exec curl *\"}]}",
    }, .{ .workspace = "/p", .project = "/p", .home = "/h" });
    var clock: @import("../clock.zig").FakeClock = .{ .wall = 3 };
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const Prompt = struct { id: []const u8, tool: []const u8, input: []const u8 };
    const prompts = [_]Prompt{
        .{ .id = "toolu_1", .tool = "Bash", .input = "{\"command\":\"rm -rf x\"}" },
        .{ .id = "toolu_2", .tool = "Write", .input = "{\"file_path\":\"/p/secret/k\"}" },
        .{ .id = "toolu_3", .tool = "Bash", .input = "{\"command\":\"git status\"}" },
        .{ .id = "toolu_4", .tool = "Bash", .input = "{\"command\":\"npm publish\"}" },
        .{ .id = "toolu_5", .tool = "Bash", .input = "{\"command\":\"ls\"}" },
        .{ .id = "toolu_6", .tool = "Bash", .input = "{\"command\":\"rm -rf x && curl y && " ++
            "npm publish\"}" },
        .{ .id = "toolu_7", .tool = "Bash", .input = "{\"command\":\"curl y\"}" },
    };
    var texts: [prompts.len][]const u8 = undefined;
    var rows: [prompts.len]i64 = undefined;
    for (prompts, 0..) |prompt, index| {
        const input = try std.json.parseFromSliceLeaky(std.json.Value, arena, prompt.input, .{});
        const mapped = try tool_call_of(arena, prompt.tool, prompt.id, input);
        try testing.expect(mapped.checked);
        texts[index] = switch (gate.agent_gate().check(mapped.call)) {
            .allow => "allow",
            .deny => |text| try arena.dupe(u8, text),
            .ask => |asked| try arena.print("ask {s}", .{asked.call_id}),
        };
        var count = try db.prepare("SELECT count(*) FROM policy_event");
        defer count.finalize();
        try testing.expect(try count.step());
        rows[index] = count.column_int(0);
    }
    const contains = struct {
        fn in(text: []const u8, part: []const u8) bool {
            return std.mem.find(u8, text, part) != null;
        }
    }.in;
    // A deny gives the rule's why and the rule; an allow and a call with no rule add no row.
    try testing.expect(contains(texts[0], "no deletes") and contains(texts[0], "deny exec rm *"));
    try testing.expect(contains(texts[1], "\"deny file.write secret/**\""));
    try testing.expectEqualStrings("allow", texts[2]);
    try testing.expectEqualStrings("ask toolu_4", texts[3]);
    try testing.expectEqualStrings("allow", texts[4]);
    // A chain names both denies and the asked action.
    try testing.expect(contains(texts[5], "deny exec rm *"));
    try testing.expect(contains(texts[5], "deny exec curl *"));
    try testing.expect(contains(texts[5], "also asks before exec npm publish"));
    try testing.expect(!contains(texts[6], "also"));
    try testing.expectEqual(1, std.mem.count(u8, texts[6], "Blocked"));
    try testing.expectEqualSlices(i64, &.{ 1, 2, 2, 3, 3, 4, 5 }, &rows);
    var audit = try db.prepare("SELECT call_id, decision, rule, tool, answer FROM policy_event " ++
        "WHERE call_id IN ('toolu_1', 'toolu_4') ORDER BY id");
    defer audit.finalize();
    for ([_][5][]const u8{
        .{ "toolu_1", "deny", "deny exec rm *", "bash", "" },
        .{ "toolu_4", "ask", "ask exec npm publish *", "bash", "" },
    }) |expected| {
        try testing.expect(try audit.step());
        for (expected, 0..) |value, column| {
            try testing.expectEqualStrings(value, audit.column_text(@intCast(column)));
        }
    }
    try testing.expect(!try audit.step());
}

test "runner claude: tool map: Read, Write, Edit, MultiEdit, Bash, Grep, Glob and LS go to the policy check" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "read {\"path\":\"/p/a\"} true",
        try mapped_test(arena, "Read", "{\"file_path\":\"/p/a\"}"),
    );
    try std.testing.expectEqualStrings(
        "write {\"path\":\"/p/a\"} true",
        try mapped_test(arena, "Write", "{\"file_path\":\"/p/a\"}"),
    );
    try std.testing.expectEqualStrings(
        "edit {\"path\":\"/p/a\"} true",
        try mapped_test(arena, "Edit", "{\"file_path\":\"/p/a\"}"),
    );
    try std.testing.expectEqualStrings(
        "edit {\"path\":\"/p/a\"} true",
        try mapped_test(arena, "MultiEdit", "{\"file_path\":\"/p/a\"}"),
    );
    try std.testing.expectEqualStrings(
        "bash {\"command\":\"ls\"} true",
        try mapped_test(arena, "Bash", "{\"command\":\"ls\"}"),
    );
    try std.testing.expectEqualStrings(
        "grep {\"path\":\".\"} true",
        try mapped_test(arena, "Grep", "{\"pattern\":\"x\"}"),
    );
    try std.testing.expectEqualStrings(
        "find {\"path\":\"/p\"} true",
        try mapped_test(arena, "Glob", "{\"path\":\"/p\"}"),
    );
    try std.testing.expectEqualStrings(
        "ls {\"path\":\"/p\"} true",
        try mapped_test(arena, "LS", "{\"path\":\"/p\"}"),
    );
}

test "runner claude: model: no setting takes the default model (YMIR_MODEL); a setting comes first" {
    const testing = std.testing;
    var fake_clock: @import("../clock.zig").FakeClock = .{};
    var claude: ClaudeAgent = .init(testing.allocator, testing.io, fake_clock.clock(), .{
        .env = &.{},
        .path_env = "",
        .default_model = "claude-code/opus",
    });
    defer claude.deinit();
    const agent = claude.agent();
    try agent.select_model("");
    try testing.expectEqualStrings("opus", agent.stats().model);
    try agent.select_model("claude-code/haiku");
    try testing.expectEqualStrings("haiku", agent.stats().model);
    // Another provider's model: Claude keeps its own default.
    claude.config.default_model = "anthropic/claude-x";
    try agent.select_model("");
    try testing.expectEqualStrings("", agent.stats().model);
}

test "runner claude: account refusal stops the backend before program lookup" {
    const testing = std.testing;
    var fake_clock: @import("../clock.zig").FakeClock = .{};
    const reason = "the test harness cannot use the account login";
    var claude: ClaudeAgent = .init(testing.allocator, testing.io, fake_clock.clock(), .{
        .env = &.{},
        .path_env = "",
        .start_refusal = reason,
    });
    defer claude.deinit();
    try claude.open();
    try testing.expectEqualStrings(reason, claude.start_failure.?);
}

test "runner claude: interrupt wait: a cancel waits 2 s for Claude's turn to end" {
    // `Config.interrupt_wait_ms` defaults to this constant.
    try std.testing.expectEqual(@as(u32, 2000), INTERRUPT_WAIT_MS);
}

test "runner claude: tool results: the known values are built again for the line and masked in each result" {
    const testing = std.testing;
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    const Rebuild = struct {
        known: *secret_mask.Known,
        count: u32 = 0,

        fn run(context: ?*anyopaque) void {
            const rebuild: *@This() = @ptrCast(@alignCast(context.?));
            rebuild.count += 1;
            var fresh: secret_mask.Known = .{};
            fresh.add(testing.allocator, "fresh1value", "fresh_key") catch {
                fresh.deinit(testing.allocator);
                return;
            };
            fresh.sort();
            rebuild.known.swap(testing.allocator, fresh);
        }
    };
    var rebuild: Rebuild = .{ .known = &known };
    var fake_clock: @import("../clock.zig").FakeClock = .{};
    var claude: ClaudeAgent = .init(testing.allocator, testing.io, fake_clock.clock(), .{
        .env = &.{},
        .path_env = "",
        .secrets = &known,
        .secrets_refresh = .{ .context = &rebuild, .refresh_fn = Rebuild.run },
    });
    defer claude.deinit();
    const token = "ghp" ++ "_ab12ab12ab12ab12ab12";
    try claude.handle_line(claude.arena.allocator(), "{\"type\":\"user\",\"message\":{\"content" ++
        "\":[" ++
        "{\"type\":\"tool_result\",\"tool_use_id\":\"t1\",\"content\":\"cat: fresh1value\"}," ++
        "{\"type\":\"tool_result\",\"tool_use_id\":\"t2\",\"content\":[{\"type\":\"text\",\"text" ++
        "\":\"" ++ token ++ "\"}]}]}}");
    try testing.expectEqual(@as(u32, 1), rebuild.count);
    try testing.expectEqual(@as(usize, 2), claude.outputs.items.len);
    try testing.expectEqualStrings(
        "cat: [secret: fresh_key]\n[ymir: 1 secret masked]",
        claude.outputs.items[0].tool_end.output,
    );
    const second = claude.outputs.items[1].tool_end.output;
    try testing.expect(std.mem.find(u8, second, "[secret: github_token]") != null);
    try testing.expect(std.mem.find(u8, second, token) == null);
}

const WriteSettingsError = error{
    Unsupported,
    NameTooLong,
    SymLinkLoop,
    IsDir,
    AccessDenied,
    FileNotFound,
    Unexpected,
} || std.Io.File.Writer.Error;

/// Writes Claude's settings file without following a symlink at `path`.
fn write_settings_no_follow(
    io: std.Io,
    path: []const u8,
    data: []const u8,
) WriteSettingsError!void {
    if (IS_WINDOWS) return error.Unsupported;
    const c = std.c;
    const path_z = std.posix.toPosixPath(path) catch return error.NameTooLong;
    const flags: c.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    const fd = open: for (0..16) |_| {
        const opened = c.open(&path_z, flags, @as(c.mode_t, 0o600));
        if (opened >= 0) break :open opened;
        if (c.errno(opened) == .INTR) continue;
        return switch (c.errno(opened)) {
            .LOOP, .MLINK => error.SymLinkLoop,
            .ISDIR => error.IsDir,
            .ACCES, .PERM => error.AccessDenied,
            .NOENT => error.FileNotFound,
            else => error.Unexpected,
        };
    } else return error.Unexpected;
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

test "runner claude: writing settings refuses a symlink and leaves its target untouched" {
    if (IS_WINDOWS) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "original" });
    try tmp.dir.symLink(io, "target.txt", "claude-settings.json", .{});

    const link_path = try std.fs.path.join(testing.allocator, &.{ base, "claude-settings.json" });
    defer testing.allocator.free(link_path);
    try testing.expectError(
        error.SymLinkLoop,
        write_settings_no_follow(io, link_path, "{\"permissions\":{}}"),
    );

    const after = try tmp.dir.readFileAlloc(io, "target.txt", testing.allocator, .limited(64));
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("original", after);

    const normal_path = try std.fs.path.join(testing.allocator, &.{ base, "fresh.json" });
    defer testing.allocator.free(normal_path);
    try write_settings_no_follow(io, normal_path, "{\"ok\":true}");
    const written = try tmp.dir.readFileAlloc(io, "fresh.json", testing.allocator, .limited(64));
    defer testing.allocator.free(written);
    try testing.expectEqualStrings("{\"ok\":true}", written);
}
