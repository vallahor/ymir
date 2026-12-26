//! Layer 7 runtime driver connecting the `server/src/backend/` library (L0–L6) to Ymir's
//! runner `Agent` seam, model catalog, codemode policy gate, subagent steers, and session API.
//!
//! Design invariants:
//! - Model routing: `claude-code/<m>` always routes to `.backend(.@"claude-code")` (lesson 165),
//!   offered when L0 discovery finds a valid `claude` binary (`>= min_version`).
//!   `antigravity/<m>` routes to `.backend(.antigravity)` when L0 discovery finds a valid
//!   `agy` binary (`>= min_version`).
//!   API-key providers NEVER route through a backend.
//! - Policy / ask flow: Backend product permission prompts are answered internally by L4
//!   `Session` (codemode auto-allowed, every other tool denied) and NEVER emit an approval card.
//!   When a codemode Lua script invoked over L2 `McpServer` calls a nested tool that triggers
//!   an `ask` rule in Ymir's `Gate`, `NestedPolicy` waits on this driver's `ApprovalWait`, which
//!   emits ONE `Output.approval` to `Runner` and blocks until `answer`/`deny`/`abort`.
//! - Rate limits & usage pricing: `limit` rejected events and turn errors stop the turn with
//!   the product text (no retry, no account switch). Token-bearing calls are recorded to
//!   `usage_ledger` and estimated via `pricer` outside `mu`; explicit backend USD cost updates
//!   `cost`/`reported`, priced calls update `estimated`/`estimates`, and unpriced calls update
//!   `unknown`. Settled prompts with no token counts still count 1 call in `reported`.

const BackendDriver = @This();

const std = @import("std");
const prompt_texts = @import("../prompts/texts.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const backend = @import("../backend/root.zig");
const descriptor = backend.descriptor;
const products = backend.products;
const child_module = backend.child;
const BackendChild = child_module;
const McpServer = backend.mcp_server;
const wire = backend.wire;
const StreamJsonAdapter = backend.wire_stream_json;
const AcpAdapter = backend.wire_acp;
const CodexAdapter = backend.wire_codex;
const Session = backend.session;
const FoldController = backend.fold;
const prompt_guides = @import("../prompts/guides.zig");
const NestedOp = @import("../codemode/NestedOp.zig");
const prompt_system = @import("../prompts/system.zig");

const agent_module = @import("agent.zig");
const Output = agent_module.Output;
const claude_module = @import("claude.zig");
const protocol = @import("../wire/protocol.zig");
const wire_ids = @import("../wire/ids.zig");
const prices = @import("../spend/prices.zig");
const usage_ledger = @import("../spend/usage_ledger.zig");
const settings_layers = @import("../settings/layers.zig");
const notes_module = @import("../agent/notes.zig");
const SkillSession = @import("skill_session.zig");
const thinking_module = @import("../agent/thinking.zig");
const transcript = @import("../agent/transcript.zig");
const agent_fold = @import("../agent/fold.zig");
const telemetry = @import("../telemetry.zig");
const types = @import("../providers/types.zig");
const agent_tools = @import("../agent/tools.zig");
const codemode_module = @import("../codemode/codemode.zig");
const codemode_tool_module = @import("../codemode/agent_tool.zig");
const guard_module = @import("../sandbox/guard.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const Loop = @import("../loop/loop.zig");
const Clock = @import("../clock.zig").Clock;
const FileLock = @import("../platform/file_lock.zig");
const paths = @import("../platform/paths.zig");
const model_catalog = @import("../catalog/model_catalog.zig");
const claude_catalog = @import("claude_catalog.zig");
const codex_catalog = @import("codex_catalog.zig");
pub const ANTIGRAVITY_PROVIDER = products.ANTIGRAVITY_ID;
pub const ANTIGRAVITY_WINDOW: i64 = products.ANTIGRAVITY.window_default;
pub const CODEX_PROVIDER = products.CODEX_ID;
pub const CODEX_WINDOW: i64 = products.CODEX.window_default;
/// The codemode results whose details wait for their tool end at one time.
const CODEMODE_DETAILS_MAX: u32 = 64;
/// Bounded timeout (ms) for serializing Antigravity spawn + ACP initialize across subagents.
pub const AGY_HANDSHAKE_LOCK_TIMEOUT_MS: u32 = 15_000;

/// Maximum bytes included in a cross-backend conversation handoff summary.
pub const HANDOFF_CONTEXT_BYTES_MAX: usize = 16 * 1024;
const HANDOFF_TURNS_MAX: usize = 64;
const HANDOFF_HEADER =
    "Earlier conversation turns in this session (continued on this model; " ++
    "keep replying in the user's language from the summary or recent turns):\n\n";

/// Antigravity model rows (`antigravity/<id>`) when `agy models` gives none; the list of
/// agy 1.5.24. Offered only when L0 discovery succeeds.
pub const ANTIGRAVITY_MODELS = [_]agent_module.Model{
    antigravity_row("gemini-4-neon", "Gemini 4 Neon (Antigravity)"),
    antigravity_row("gemini-4-carbon", "Gemini 4 Carbon (Antigravity)"),
    antigravity_row("gemini-4-hydrogen", "Gemini 4 Hydrogen (Antigravity)"),
    antigravity_row("gemini-pro-orchestrator-neon", "Orchestrator (Neon) (Antigravity)"),
    antigravity_row("gemini-pro-orchestrator", "Orchestrator (Carbon) (Antigravity)"),
    antigravity_row("gemini-pro-orchestrator-argon", "Orchestrator (Argon) (Antigravity)"),
    antigravity_row("claude-opus-5-5", "Claude Opus 5.5 (Antigravity)"),
    antigravity_row("claude-sonnet-5-5", "Claude Sonnet 5.5 (Antigravity)"),
};

fn antigravity_row(id: []const u8, name: []const u8) agent_module.Model {
    return .{
        .provider = ANTIGRAVITY_PROVIDER,
        .id = id,
        .name = name,
        .context_window = ANTIGRAVITY_WINDOW,
    };
}

/// Static Codex CLI model catalog (`codex/<id>`), offered only when L0 discovery succeeds.
pub const CODEX_MODELS = [_]agent_module.Model{
    codex_row("gpt-6-luna", "GPT-6-Luna (Codex)"),
    codex_row("gpt-5.6-luna", "GPT-5.6-Luna (Codex)"),
    codex_row("gpt-6.2-sol", "GPT-6.2-Sol (Codex)"),
};

fn codex_row(id: []const u8, name: []const u8) agent_module.Model {
    return .{
        .provider = CODEX_PROVIDER,
        .id = id,
        .name = name,
        .context_window = CODEX_WINDOW,
    };
}

/// The effort suffixes of `agy models` ids. ACP takes the effort as the `thought_level`
/// option, so a listed `<model>-<effort>` is one `<model>` row for the effort selector.
const AntigravityEffort = enum { none, low, medium, high, xhigh, max };
const ANTIGRAVITY_MODELS_MAX = 64;
pub const ANTIGRAVITY_MODELS_TIMEOUT_MS: u32 = 5_000;

pub const DiscoveryMode = enum { blocking, non_blocking };

/// The `agy models` rows, read once per cache (or from its store); the fixed table when the
/// read gives no row. Under `.non_blocking`, never spawns `agy models`: serves fresh or stale
/// stored text immediately and sets `cache.antigravity_refresh_due` when refresh is needed.
fn antigravity_models(
    arena: Allocator,
    io: std.Io,
    clock: Clock,
    cache: *descriptor.DiscoveryCache,
    exe: []const u8,
    environ: *const std.process.Environ.Map,
    timeout_ms: u32,
    mode: DiscoveryMode,
) Allocator.Error![]const agent_module.Model {
    if (cache.antigravity_models == null) {
        switch (mode) {
            .blocking => {
                cache.antigravity_models = try cache.stored_models(io, clock, exe);
            },
            .non_blocking => switch (try cache.stored_models_state(io, clock, exe)) {
                .fresh => |bytes| cache.antigravity_models = bytes,
                .stale => |bytes| {
                    cache.antigravity_models = bytes;
                    cache.antigravity_refresh_due = true;
                },
                .missing => {
                    cache.antigravity_refresh_due = true;
                    return &ANTIGRAVITY_MODELS;
                },
            },
        }
    }
    if (cache.antigravity_models == null) {
        if (timeout_ms == 0) return &ANTIGRAVITY_MODELS;
        try refresh_antigravity_models_cache(io, clock, cache, exe, environ, timeout_ms);
    }
    const rows = try antigravity_rows(arena, cache.antigravity_models.?);
    if (rows.len == 0) return &ANTIGRAVITY_MODELS;
    return rows;
}

/// Runs `agy models` and writes the disk cache. Called on background refresh threads (or in
/// `.blocking` discovery mode).
pub fn refresh_antigravity_models_cache(
    io: std.Io,
    clock: Clock,
    cache: *descriptor.DiscoveryCache,
    exe: []const u8,
    environ: *const std.process.Environ.Map,
    timeout_ms: u32,
) Allocator.Error!void {
    var memory: std.heap.ArenaAllocator = .init(cache.gpa);
    defer memory.deinit();
    const text = backend.usage.list_models(
        memory.allocator(),
        io,
        exe,
        environ,
        timeout_ms,
    ) catch "";
    const copy = try cache.gpa.dupe(u8, text);
    if (cache.antigravity_models) |old| cache.gpa.free(old);
    cache.antigravity_models = copy;
    if (text.len > 0) cache.store_models(io, clock, exe, text);
}
/// Parses `<id>\t<name>` lines: the effort suffix leaves the id and the name, and one row
/// stays per model, in the listed order.
fn antigravity_rows(arena: Allocator, text: []const u8) Allocator.Error![]agent_module.Model {
    var list: std.ArrayList(agent_module.Model) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (list.items.len >= ANTIGRAVITY_MODELS_MAX) break;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var id, var name = std.mem.cutScalar(u8, line, '\t') orelse continue;
        if (std.mem.findLast(u8, id, "-")) |dash| {
            if (std.meta.stringToEnum(AntigravityEffort, id[dash + 1 ..]) != null) {
                id = id[0..dash];
                if (std.mem.findLast(u8, name, " (")) |paren| name = name[0..paren];
            }
        }
        if (id.len == 0 or name.len == 0) continue;
        for (list.items) |prior| {
            if (std.mem.eql(u8, prior.id, id)) break;
        } else try list.append(arena, .{
            .provider = ANTIGRAVITY_PROVIDER,
            .id = try arena.dupe(u8, id),
            .name = try arena.print("{s} (Antigravity)", .{name}),
            .context_window = ANTIGRAVITY_WINDOW,
        });
    }
    return list.items;
}

/// Closed routing decision for a `provider/model` identifier.
pub const RouteDecision = union(enum) {
    native,
    backend: products.ProductId,
};

/// Resolves whether `model` (`provider/id`) runs on Ymir's native agent or an external product
/// backend. API-key providers ALWAYS resolve to `.native`; `claude-code/<model>` always runs in
/// Claude Code (lesson 165; a0301b53d src/agent/claude.odin:13).
pub fn resolve_route(model: []const u8) RouteDecision {
    const slash = std.mem.findScalar(u8, model, '/') orelse return .native;
    if (slash == 0 or slash + 1 >= model.len) return .native;
    const provider = model[0..slash];
    const id = products.parse_id(provider) orelse return .native;
    return switch (id) {
        .@"claude-code" => .{ .backend = .@"claude-code" },
        .antigravity => .{ .backend = .antigravity },
        .codex => .{ .backend = .codex },
    };
}

/// Maps a `ProductId` to the runner's `Backend` tag.
pub fn backend_for_product(id: products.ProductId) claude_module.Backend {
    return switch (id) {
        .@"claude-code" => .@"claude-code",
        .antigravity => .antigravity,
        .codex => .codex,
    };
}

/// Maps a runner `Backend` tag to a `ProductId`, or null for native/fake backends.
pub fn product_for_backend(b: claude_module.Backend) ?products.ProductId {
    return switch (b) {
        .@"claude-code" => .@"claude-code",
        .antigravity => .antigravity,
        .codex => .codex,
        .ymir, .fake => null,
    };
}

/// Per-product settings overrides read from `settings/layers.zig` (`backends.<id>`).
pub const BackendOverrides = struct {
    claude_code: settings_layers.BackendConfig = .{},
    antigravity: settings_layers.BackendConfig = .{},
    codex: settings_layers.BackendConfig = .{},

    pub fn for_id(self: BackendOverrides, id: products.ProductId) settings_layers.BackendConfig {
        return switch (id) {
            .@"claude-code" => self.claude_code,
            .antigravity => self.antigravity,
            .codex => self.codex,
        };
    }

    pub fn from_stack(
        arena: Allocator,
        stack: *const settings_layers.Stack,
    ) Allocator.Error!BackendOverrides {
        return .{
            .claude_code = try settings_layers.backend_config(arena, stack, .@"claude-code"),
            .antigravity = try settings_layers.backend_config(arena, stack, .antigravity),
            .codex = try settings_layers.backend_config(arena, stack, .codex),
        };
    }
};

/// Returns the static model catalog rows for a backend product.
pub fn models_for(id: products.ProductId) []const agent_module.Model {
    return switch (id) {
        .@"claude-code" => &claude_module.MODELS,
        .antigravity => &ANTIGRAVITY_MODELS,
        .codex => &CODEX_MODELS,
    };
}

/// Discovers installed backend products through L0 `DiscoveryCache` (respecting
/// `backends.<id>.path`) and returns ONLY the model rows whose binary passed validation.
pub fn discovered_models(
    arena: Allocator,
    io: std.Io,
    clock: Clock,
    cache: *descriptor.DiscoveryCache,
    environ: *const std.process.Environ.Map,
    overrides: BackendOverrides,
) Allocator.Error![]const agent_module.Model {
    return discovered_models_with_timeout(
        arena,
        io,
        clock,
        cache,
        environ,
        overrides,
        ANTIGRAVITY_MODELS_TIMEOUT_MS,
    );
}

pub fn discovered_models_with_timeout(
    arena: Allocator,
    io: std.Io,
    clock: Clock,
    cache: *descriptor.DiscoveryCache,
    environ: *const std.process.Environ.Map,
    overrides: BackendOverrides,
    antigravity_timeout_ms: u32,
) Allocator.Error![]const agent_module.Model {
    return discovered_models_with_mode(
        arena,
        io,
        clock,
        cache,
        environ,
        overrides,
        antigravity_timeout_ms,
        .blocking,
    );
}

pub fn discovered_models_with_mode(
    arena: Allocator,
    io: std.Io,
    clock: Clock,
    cache: *descriptor.DiscoveryCache,
    environ: *const std.process.Environ.Map,
    overrides: BackendOverrides,
    antigravity_timeout_ms: u32,
    mode: DiscoveryMode,
) Allocator.Error![]const agent_module.Model {
    const probe_guard = guard_module.detect(arena, io, guard_module.Kind.native());
    const policy: descriptor.DiscoveryCache.DiscoverPolicy = switch (mode) {
        .blocking => .blocking,
        .non_blocking => .prefer_cached,
    };
    var list: std.ArrayList(agent_module.Model) = .empty;
    for ([_]products.ProductId{ .@"claude-code", .antigravity, .codex }) |id| {
        const desc = products.descriptor_for(id);
        const cfg = overrides.for_id(id);
        const found = try cache.discover_with_policy(
            io,
            clock,
            &probe_guard,
            .full,
            desc,
            environ,
            cfg.path,
            policy,
        );
        switch (found) {
            .ready => |ready| switch (id) {
                .@"claude-code" => try list.appendSlice(arena, models_for(id)),
                .codex => try list.appendSlice(
                    arena,
                    try codex_discovered_models(arena, io, clock, cache.store_dir),
                ),
                .antigravity => try list.appendSlice(
                    arena,
                    try antigravity_models(
                        arena,
                        io,
                        clock,
                        cache,
                        ready.exe_path,
                        environ,
                        antigravity_timeout_ms,
                        mode,
                    ),
                ),
            },
            .not_found, .too_old, .probe_failed => {},
        }
    }
    return list.items;
}

/// Returns cached Codex CLI models (`codex/<id>`) from `store_dir/openai-codex.json` when
/// available; falls back to the static `CODEX_MODELS` seed when no cache exists yet.
fn codex_discovered_models(
    arena: Allocator,
    io: std.Io,
    clock: Clock,
    store_dir: []const u8,
) Allocator.Error![]const agent_module.Model {
    if (store_dir.len == 0) return &CODEX_MODELS;
    const cached = (try model_catalog.read(arena, io, store_dir, codex_catalog.ROUTE)) orelse
        return &CODEX_MODELS;
    if (cached.list.entries.len == 0) return &CODEX_MODELS;
    const due = model_catalog.refresh_due(
        &cached.list,
        clock.wall_ms(),
        cached.list.key_tag,
        "",
        model_catalog.REFRESH_INTERVAL_MS,
    );
    const origin: model_catalog.Origin = if (due == null and cached.list.failure == null)
        .live
    else
        .cached;
    return catalog_models_for(arena, CODEX_PROVIDER, &cached.list, origin, CODEX_WINDOW);
}
/// Test callback signature allowing deterministic codemode execution without a full harness.
pub const TestCodemodeFn = *const fn (
    ctx: ?*anyopaque,
    gpa: Allocator,
    parent_call_id: []const u8,
    args_json: []const u8,
    approval: agent_module.ApprovalWait,
    stop: *const std.atomic.Value(bool),
) Allocator.Error!McpServer.CallResult;

/// A system text built on demand on the child thread; `context` lives as long as the driver.
pub const SystemSource = struct {
    context: *const anyopaque,
    build_fn: *const fn (
        context: *const anyopaque,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}![]const u8,
};

pub const Config = struct {
    product: products.ProductId,
    cwd: []const u8,
    home: []const u8 = "",
    ymir_home: []const u8 = "",
    session_id: []const u8 = "session",
    ymir_server_exe: []const u8 = "",
    path_env: []const u8 = "",
    runner_env: []const []const u8 = &.{},
    system_prompt: []const u8 = "",
    /// Builds the system text again at each child start: a text that a census or an install
    /// changed after the open shows at the next start. Null: `system_prompt` counts.
    system_source: ?SystemSource = null,
    rules_block: []const u8 = "",
    codemode_tool: ?*codemode_tool_module = null,
    codemode_description: []const u8 = codemode_tool_module.DESCRIPTION,
    codemode_schema: []const u8 = codemode_tool_module.SCHEMA,
    path_override: ?[]const u8 = null,
    max_children_override: ?u32 = null,
    /// Only set when user configured `CLAUDE_CODE_OAUTH_TOKEN` in Ymir settings.
    oauth_token: ?[]const u8 = null,
    sandbox_guard: ?*const guard_module.Guard = null,
    sandbox_enabled: bool = false,
    fold_at_tokens: u64 = 0,
    fold_keep_tokens: u64 = FoldController.DEFAULT_KEEP_TOKENS,
    /// Optional host-written open user requests ledger source for fold/resume handoffs.
    ledger: ?FoldController.LedgerSource = null,
    default_model: []const u8 = "",
    /// The model catalog folder (`model_catalog.catalogs_dir`); "": the seed rows only.
    catalogs_dir: []const u8 = "",
    /// Bounded wait for `ModelQueryMode.settled` when catalog discovery is in flight.
    catalog_settle_timeout_ms: u32 = CATALOG_SETTLE_TIMEOUT_MS,
    thinking_level: []const u8 = "",
    start_refusal: ?[]const u8 = null,
    /// Subagent mail/steer source (spec 3.8 #3: pushed mail becomes a steer).
    notes: ?notes_module.Sources = null,
    /// Optional session skill tracker flushed after backend tool executions and turns.
    skills: ?*SkillSession = null,
    /// Bounded wait (ms) for an in-browser ACP sign-in before failing the turn.
    auth_wait_ms: u64 = AcpAdapter.AUTH_WAIT_MS,
    /// Optional pricer for estimating USD cost of backend model calls from `model_price`.
    pricer: prices.Pricer = .none,
    /// Optional recorder for persisting backend model call usage into `usage_ledger`.
    usage_recorder: usage_ledger.UsageRecorder = .none,
    /// Optional subagent run id included in `usage_ledger` dedupe keys.
    usage_run_id: []const u8 = "",
    /// Opt-in isolated storage for Antigravity (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`,
    /// `--app-data-dir`, `GEMINI_HOME`). Default `false` preserves OS keyring login.
    isolated_storage: bool = false,
    /// Optional L4 child seam override for deterministic unit/integration tests.
    test_child_ops: ?Session.ChildOps = null,
    /// Optional codemode execution hook for deterministic tests.
    test_codemode_run: ?TestCodemodeFn = null,
    test_codemode_ctx: ?*anyopaque = null,
};

const WireStorage = union(enum) {
    stream_json: StreamJsonAdapter,
    acp: AcpAdapter,
    codex_app_server: CodexAdapter,

    fn init(gpa: Allocator, desc: *const descriptor.Descriptor) Allocator.Error!WireStorage {
        return switch (desc.wire) {
            .stream_json => .{ .stream_json = try StreamJsonAdapter.init(
                gpa,
                desc.tool_name,
            ) },
            .acp => .{ .acp = try AcpAdapter.init(
                gpa,
                desc.tool_name,
                desc.login_hint,
            ) },
            .codex_app_server => .{ .codex_app_server = try CodexAdapter.init(
                gpa,
                desc.tool_name,
            ) },
        };
    }

    fn deinit(self: *WireStorage) void {
        switch (self.*) {
            .stream_json => |*a| a.deinit(),
            .acp => |*a| a.deinit(),
            .codex_app_server => |*a| a.deinit(),
        }
    }

    fn wire_adapter(self: *WireStorage) Session.WireAdapter {
        return switch (self.*) {
            .stream_json => |*a| Session.WireAdapter.from_stream_json(a),
            .acp => |*a| Session.WireAdapter.from_acp(a),
            .codex_app_server => |*a| Session.WireAdapter.from_codex(a),
        };
    }
};

const OwnedOutput = struct {
    arena: std.heap.ArenaAllocator,
    output: Output,

    fn deinit(self: *OwnedOutput) void {
        self.arena.deinit();
    }
};

const PendingApproval = struct {
    nonce: agent_module.ApprovalNonce,
    decided: bool = false,
    outcome: agent_module.ApprovalWait.Outcome = .deny,
};

const PendingUsage = struct {
    ts_ms: i64,
    model: []u8,
    tokens: prices.Tokens,
    reasoning_tokens: u64 = 0,
    reported_cost_usd: ?f64 = null,
    turn_seq: u64,
    call_seq: u64,

    fn deinit(self: *PendingUsage, gpa: Allocator) void {
        gpa.free(self.model);
        self.* = undefined;
    }
};
const PendingNotice = struct {
    text: []u8,
    log_row: ?i64 = null,

    fn deinit(self: *PendingNotice, gpa: Allocator) void {
        gpa.free(self.text);
        self.* = undefined;
    }
};

const PendingToolCall = struct {
    id: []u8,
    name: []u8,
    args_json: []u8,

    fn deinit(self: *PendingToolCall, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.args_json);
        self.* = undefined;
    }
};

const PendingCall = struct {
    active: bool = false,
    start_wall_ms: i64 = 0,
    start_ns: u64 = 0,
    first_ns: ?u64 = null,
    end_ns: ?u64 = null,
    thinking: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    tool_calls: std.ArrayList(PendingToolCall) = .empty,
    usage: ?wire.UsageEvent = null,
    model: std.ArrayList(u8) = .empty,
    stop: ?types.StopReason = null,
    ttft_ms: ?i64 = null,

    fn has_recordable_data(self: *const PendingCall) bool {
        return self.thinking.items.len > 0 or self.text.items.len > 0 or
            self.tool_calls.items.len > 0 or self.usage != null;
    }

    fn reset(self: *PendingCall, gpa: Allocator) void {
        self.active = false;
        self.start_wall_ms = 0;
        self.start_ns = 0;
        self.first_ns = null;
        self.end_ns = null;
        self.thinking.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        for (self.tool_calls.items) |*tc| tc.deinit(gpa);
        self.tool_calls.clearRetainingCapacity();
        self.usage = null;
        self.model.clearRetainingCapacity();
        self.stop = null;
        self.ttft_ms = null;
    }

    fn deinit(self: *PendingCall, gpa: Allocator) void {
        self.reset(gpa);
        self.thinking.deinit(gpa);
        self.text.deinit(gpa);
        self.tool_calls.deinit(gpa);
        self.model.deinit(gpa);
        self.* = undefined;
    }
};

const CodemodeMeta = struct {
    details: []u8 = &.{},
    ops: []types.NestedOp = &.{},
    ops_dropped: u32 = 0,
    script_calls: u32 = 0,
    refused: bool = false,

    fn deinit(self: *CodemodeMeta, gpa: Allocator) void {
        if (self.details.len > 0) gpa.free(self.details);
        if (self.ops.len > 0) gpa.free(self.ops);
        self.* = undefined;
    }
};

const ChildAction = union(enum) {
    start: struct {
        @"resume": []u8,
        model: []u8,
        effort: []u8,
        fresh_session: bool,
    },
    write_line: []u8,
    stop,
    arm_cancel_timer: u64,
    disarm_cancel_timer,
    arm_auth_wait_timer: u64,
    disarm_auth_wait_timer,
    shutdown,

    fn deinit(self: ChildAction, gpa: Allocator) void {
        switch (self) {
            .start => |s| {
                if (s.@"resume".len > 0) gpa.free(s.@"resume");
                if (s.model.len > 0) gpa.free(s.model);
                if (s.effort.len > 0) gpa.free(s.effort);
            },
            .write_line => |line| gpa.free(line),
            .stop,
            .arm_cancel_timer,
            .disarm_cancel_timer,
            .arm_auth_wait_timer,
            .disarm_auth_wait_timer,
            .shutdown,
            => {},
        }
    }
};

const ACTION_WAKE_TOKEN: Loop.Token = 10;
const CANCEL_TIMER_TOKEN: Loop.Token = 11;
const AUTH_WAIT_TIMER_TOKEN: Loop.Token = 12;
const CHILD_TOKEN_BASE: Loop.Token = 100;

gpa: Allocator,
io: std.Io,
clock: Clock,
desc: *const descriptor.Descriptor,
config: Config,

mu: std.Io.Mutex = .init,
approval_cond: std.Io.Condition = .init,
stop_flag: std.atomic.Value(bool) = .init(false),
wake: agent_module.Wake = .none,

wire_storage: WireStorage = undefined,
session: Session = undefined,
fold_ctrl: FoldController = undefined,
initialized: bool = false,
opened: bool = false,

mcp: ?McpServer = null,
limiter: child_module.Limiter = .{},
discovery: descriptor.DiscoveryCache = undefined,

/// Serializes `open` between the `prewarm` thread and the first prompt.
open_mu: std.Io.Mutex = .init,
/// The background `open` of `prewarm`; `close` joins it.
prewarm_thread: ?std.Thread = null,

/// Background thread driving L1 `BackendChild` + `Loop` when running a real product child.
child_thread: ?std.Thread = null,
child_loop: ?*Loop = null,
child_actions: std.ArrayList(ChildAction) = .empty,
child_shutdown: bool = false,

/// Tracked turn and approval state under `mu`.
turn_active: bool = false,
turn_terminal_emitted: bool = false,
turn_saw_output: bool = false,
/// The driver already continued this prompt after a dropped connection.
transport_continued: bool = false,
runner_message_open: bool = false,
/// Monotonic deadline (ns) for an in-flight ACP browser sign-in wait.
auth_wait_deadline_ns: ?u64 = null,
/// Number of MCP `codemode` tool calls actively executing on the MCP server thread.
mcp_calls_in_flight: u32 = 0,
/// A codemode call's result metadata (`run_codemode_cb`) by its product call id, until its
/// tool end carries `details` in the item's `result` and records `ops` in `agent_message`.
codemode_details: std.hash_map.String(CodemodeMeta) = .empty,
/// Current in-flight proxied model call buffered until its assistant row is written to session.db.
pending_call: PendingCall = .{},
prompt_seq: u64 = 0,
/// Consecutive read-only codemode calls in the current turn (edit-capable roles only).
read_only_streak: u32 = 0,
/// Milestone count queued by `run_codemode_cb` for `post_call_envelope_cb` (0: none).
pending_read_streak_nudge: u32 = 0,
next_approval_nonce: u64 = 1,
pending_approval: ?PendingApproval = null,
/// Per-driver random nonce so resumed or restarted sessions never collide in `dedupe_key`.
usage_nonce: u64 = 0,
/// Turn counter incremented on each `.agent_start` for `usage_ledger` dedupe keys.
usage_turn_seq: u64 = 0,
/// Monotonic per-driver call counter for `usage_ledger` dedupe keys.
usage_call_seq: u64 = 0,
/// Cumulative tokens and reported USD cost already queued for ledger recording and pricing.
recorded_input: u64 = 0,
recorded_output: u64 = 0,
recorded_cache_read: u64 = 0,
recorded_cache_write: u64 = 0,
recorded_thought: u64 = 0,
recorded_cost: f64 = 0,
/// Number of per-call `.model_call_end` usage records queued during the active turn.
recorded_in_turn_calls: u64 = 0,
/// Queued usage items drained and executed (ledger + pricer) outside `mu`.
pending_usage: std.ArrayList(PendingUsage) = .empty,
/// Number of threads currently executing `flush_pending_usage` outside `mu`.
usage_flush_in_flight: u32 = 0,
/// Signaled under `mu` when `usage_flush_in_flight` drops to zero.
usage_flush_cond: std.Io.Condition = .init,
/// True once the active prompt has counted a token-bearing usage update.
turn_usage_reported: bool = false,

/// FIFO outputs for `Runner.step()`, plus the most recent output kept alive until next call.
outputs: std.ArrayList(OwnedOutput) = .empty,
current_output: ?OwnedOutput = null,

/// Selected model (`provider/id`) and cached stats strings owned by the driver.
selected_model: std.ArrayList(u8) = .empty,
stats_model_buf: std.ArrayList(u8) = .empty,
stats_snapshot: agent_module.Stats = .{},
/// Owned thinking/effort level name updated by `set_thinking`.
thinking_level_buf: std.ArrayList(u8) = .empty,
/// Optional spill directory for oversized ACP MCP tool responses.
spill_dir_buf: std.ArrayList(u8) = .empty,
/// Shared session transcript log (`session.db` `agent_message`) for cross-backend continuity.
log: transcript.Log = .none,
/// Highest `agent_message.n` row seen or written by this driver instance.
last_seen_log_row: i64 = 0,
/// Notices received while idle/pre-prompt, drained and prepended on the next `vt_prompt`.
pending_notices: std.ArrayList(PendingNotice) = .empty,

/// The route's cached model list (Claude Code only), under `catalog_mu`. Lock order: `mu`,
/// then `catalog_mu`.
catalog_mu: std.Io.Mutex = .init,
catalog_shown: ?model_catalog.Shown = null,
/// The first `model/list` of the driver checks the list once (a new CLI version shows there).
catalog_checked: bool = false,
/// The ids that got the unlisted warning in this session (gpa-owned keys).
catalog_warned: std.hash_map.String(void) = .empty,
/// The background refresh; `catalog_busy` is true while it runs.
catalog_thread: ?std.Thread = null,
catalog_busy: std.atomic.Value(bool) = .init(false),
/// Discovery of the refresh, apart from the child thread's cache; under `catalog_probe_mu`.
catalog_probe_mu: std.Io.Mutex = .init,
catalog_discovery: ?descriptor.DiscoveryCache = null,
/// The inline budget policy (`YMIR_BUDGET_POLICY` in the runner environment; default `.tier`).
budget_policy: codemode_module.BudgetPolicy = .tier,

pub fn init(
    gpa: Allocator,
    io: std.Io,
    clock: Clock,
    config: Config,
) BackendDriver {
    const desc = products.descriptor_for(config.product);
    var nonce_bytes: [8]u8 = undefined;
    io.random(&nonce_bytes);
    return .{
        .gpa = gpa,
        .io = io,
        .clock = clock,
        .desc = desc,
        .config = config,
        .budget_policy = budget_policy_of(config.runner_env),
        .usage_nonce = std.mem.readInt(u64, &nonce_bytes, .little),
        // The probe results go with the model catalogs: the next runner does not run them.
        .discovery = .{ .gpa = gpa, .store_dir = config.catalogs_dir },
        .stats_snapshot = .{
            .provider = desc.id,
            .context_window = desc.window_default,
        },
    };
}

/// The child's session folder: `<ymir_home>/backends/<id>/<session_id>`.
fn session_folder(
    gpa: Allocator,
    desc: *const descriptor.Descriptor,
    config: *const Config,
) Allocator.Error![]u8 {
    const ymir_home = if (config.ymir_home.len > 0) config.ymir_home else "/tmp/ymir-backends";
    return std.fs.path.join(gpa, &.{ ymir_home, "backends", desc.id, config.session_id });
}

/// Initializes the internal L3/L4/L5 objects in-place (requires a stable pointer to `self`).
pub fn prepare(self: *BackendDriver) Allocator.Error!void {
    if (self.initialized) return;
    self.wire_storage = try WireStorage.init(self.gpa, self.desc);
    errdefer self.wire_storage.deinit();

    const child_ops = self.config.test_child_ops orelse self.real_child_ops();
    const initial_model = strip_provider(self.desc.id, self.config.default_model);
    const initial_level = normalize_backend_effort(if (self.thinking_level_buf.items.len > 0)
        self.thinking_level_buf.items
    else
        self.config.thinking_level);
    // A model proxy works in its private session folder: the project is hidden from it.
    const proxy_folder = switch (self.desc.confinement) {
        .model_proxy => try session_folder(self.gpa, self.desc, &self.config),
        .session_switch => "",
    };
    defer self.gpa.free(proxy_folder);
    self.session = try Session.init(
        self.gpa,
        self.desc,
        self.wire_storage.wire_adapter(),
        child_ops,
        .{
            .cwd = if (proxy_folder.len > 0) proxy_folder else self.config.cwd,
            .model = initial_model,
            .level = initial_level,
            .rules_block = self.config.rules_block,
            .client_name = products.CLIENT_NAME,
            .client_version = products.CLIENT_VERSION,
        },
    );
    errdefer self.session.deinit();

    self.fold_ctrl = FoldController.init(self.gpa, &self.session, .{
        .at_tokens = self.config.fold_at_tokens,
        .keep_tokens = self.config.fold_keep_tokens,
        .ledger = self.config.ledger,
    });
    if (self.config.default_model.len > 0) {
        try self.selected_model.appendSlice(self.gpa, self.config.default_model);
    }
    if (initial_model.len > 0 and self.stats_model_buf.items.len == 0) {
        try self.stats_model_buf.appendSlice(self.gpa, initial_model);
        self.stats_snapshot.model = self.stats_model_buf.items;
    }
    if (self.desc.mcp_max_response_bytes > 0 and self.config.cwd.len > 0) {
        try self.spill_dir_buf.appendSlice(self.gpa, self.config.cwd);
        try self.spill_dir_buf.appendSlice(self.gpa, "/.ymir/local/spill");
    }
    self.initialized = true;
}

/// Starts the MCP server and background child loop (in real-child mode) and opens the L4 session.
pub fn open(self: *BackendDriver) Allocator.Error!void {
    try self.prepare();
    self.open_mu.lockUncancelable(self.io);
    defer self.open_mu.unlock(self.io);
    if (self.opened) return;
    self.opened = true;

    if (self.config.test_child_ops == null) {
        // Start L2 local MCP server in-place so its accept thread keeps a stable pointer.
        _ = self.ensure_mcp() catch |err| {
            std.log.warn("backend_driver: mcp start failed: {t}", .{err});
        };
        // The version probe runs here, not under `mu`: the child start then finds it cached.
        try self.warm_discovery();
        try self.start_child_thread();
    }

    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.session.open() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
        };
        _ = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
}

/// Opens the backend on a background thread (MCP server, discovery, child start and
/// handshake), so the first prompt does not wait for them. A failure only logs: the prompt
/// starts the child again. A start refusal does nothing.
pub fn prewarm(self: *BackendDriver) Allocator.Error!void {
    if (self.config.start_refusal != null or self.prewarm_thread != null) return;
    // On the caller's thread: the other entry points prepare there too.
    try self.prepare();
    self.prewarm_thread = std.Thread.spawn(.{}, prewarm_main, .{self}) catch |err| {
        std.log.warn("backend_driver: prewarm did not start: {t}", .{err});
        return;
    };
}

fn prewarm_main(self: *BackendDriver) void {
    if (self.stop_flag.load(.acquire)) return;
    self.open() catch |err| std.log.warn("backend_driver: prewarm failed: {t}", .{err});
}

/// Fills the discovery cache (stored probe, or one `--version` run) before the child start.
fn warm_discovery(self: *BackendDriver) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env_map = try self.make_env_map(arena);
    const fallback_guard = if (self.config.sandbox_guard == null)
        guard_module.detect(arena, self.io, guard_module.Kind.native())
    else
        undefined;
    _ = try self.discovery.discover(
        self.io,
        self.clock,
        self.config.sandbox_guard orelse &fallback_guard,
        .full,
        self.desc,
        &env_map,
        self.config.path_override,
    );
}

/// Ensures the L2 local MCP server is running and returns its socket path.
pub fn ensure_mcp(self: *BackendDriver) McpServer.StartError![]const u8 {
    if (self.mcp == null) {
        self.mcp = .{};
        errdefer self.mcp = null;
        try self.mcp.?.start(self.gpa, self.io, self.mcp_config());
    }
    return self.mcp.?.socket_path();
}

pub fn set_wake(self: *BackendDriver, wake: agent_module.Wake) void {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    self.wake = wake;
}

pub fn set_notes(self: *BackendDriver, notes: ?notes_module.Sources) void {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    self.config.notes = notes;
}

/// Attaches the shared session transcript log for cross-backend history continuity.
pub fn set_log(self: *BackendDriver, log: transcript.Log) void {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    self.log = log;
}

/// Updates the thinking/effort level in owned storage and forwards it immediately to the
/// initialized session (both before the first turn and mid-session).
fn normalize_backend_effort(raw: []const u8) []const u8 {
    if (raw.len == 0 or std.mem.eql(u8, raw, "adaptive")) return "";
    return raw;
}

pub fn set_thinking(
    self: *BackendDriver,
    level: thinking_module.Level,
) Allocator.Error!void {
    const level_name = normalize_backend_effort(@tagName(level));
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.thinking_level_buf.clearRetainingCapacity();
        try self.thinking_level_buf.appendSlice(self.gpa, level_name);
        self.config.thinking_level = self.thinking_level_buf.items;
        if (self.initialized) {
            try self.session.set_level(level_name);
            _ = try self.drain_session_events_locked();
        }
    }
    self.flush_pending_usage();
}

pub fn close(self: *BackendDriver) void {
    self.stop_flag.store(true, .release);
    // A prewarm that did not open yet does nothing; one that opens ends before the close.
    if (self.prewarm_thread) |thread| {
        thread.join();
        self.prewarm_thread = null;
    }
    self.mu.lockUncancelable(self.io);
    if (self.pending_approval) |*pending| {
        pending.outcome = .stopped;
        pending.decided = true;
        self.approval_cond.broadcast(self.io);
    }
    self.disarm_auth_wait_locked();
    if (self.initialized) {
        self.session.close() catch |err| {
            std.log.warn("backend_driver: session close failed: {t}", .{err});
        };
    }
    self.child_shutdown = true;
    const loop_ptr = self.child_loop;
    self.mu.unlock(self.io);

    if (loop_ptr) |lp| lp.post(ACTION_WAKE_TOKEN) catch |err| {
        std.log.warn("backend_driver: loop post failed: {t}", .{err});
    };
    if (self.child_thread) |thread| {
        thread.join();
        self.child_thread = null;
    }
    if (self.catalog_thread) |thread| {
        thread.join();
        self.catalog_thread = null;
    }
    if (self.mcp) |*srv| {
        srv.set_abort(true);
        srv.deinit();
        self.mcp = null;
    }
    self.opened = false;
}

pub fn deinit(self: *BackendDriver) void {
    self.close();
    if (self.current_output) |*out| {
        out.deinit();
        self.current_output = null;
    }
    for (self.outputs.items) |*item| item.deinit();
    self.outputs.deinit(self.gpa);
    for (self.child_actions.items) |act| act.deinit(self.gpa);
    self.child_actions.deinit(self.gpa);
    self.selected_model.deinit(self.gpa);
    self.stats_model_buf.deinit(self.gpa);
    self.thinking_level_buf.deinit(self.gpa);
    self.spill_dir_buf.deinit(self.gpa);
    if (self.catalog_shown) |*shown| shown.deinit();
    if (self.catalog_discovery) |*cache| cache.deinit();
    var warned = self.catalog_warned.keyIterator();
    while (warned.next()) |key| self.gpa.free(key.*);
    self.catalog_warned.deinit(self.gpa);
    self.clear_codemode_details_locked();
    self.codemode_details.deinit(self.gpa);
    for (self.pending_usage.items) |*item| item.deinit(self.gpa);
    self.pending_usage.deinit(self.gpa);
    for (self.pending_notices.items) |*item| item.deinit(self.gpa);
    self.pending_notices.deinit(self.gpa);
    self.pending_call.deinit(self.gpa);
    if (self.initialized) {
        self.fold_ctrl.deinit();
        self.session.deinit();
        self.wire_storage.deinit();
        self.initialized = false;
    }
    self.limiter.deinit(self.gpa);
    self.discovery.deinit();
}

/// Returns the `runner/agent.zig` `Agent` vtable interface backed by this driver.
pub fn agent(self: *BackendDriver) agent_module.Agent {
    return .{ .context = self, .vtable = &vtable };
}

/// Test/driver entry point: feeds one stdout line from the child through L5 -> L4 -> outputs.
pub fn feed_line(self: *BackendDriver, line: []const u8) Allocator.Error!void {
    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.fold_ctrl.on_line(line);
        should_wake = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    if (should_wake) self.notify_wake();
}

/// Test/driver entry point: feeds one stderr line from the child into L4 -> outputs.
pub fn feed_stderr_line(self: *BackendDriver, line: []const u8) Allocator.Error!void {
    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.session.on_stderr_line(line);
        should_wake = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    if (should_wake) self.notify_wake();
}

/// Test/driver entry point: feeds child exit into L5 -> L4 -> outputs.
pub fn feed_exit(self: *BackendDriver, info: BackendChild.ExitInfo) Allocator.Error!void {
    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.fold_ctrl.on_exit(info.code, info.signal, info.stop_reason);
        should_wake = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    if (should_wake) self.notify_wake();
}

/// Test/driver entry point: fires the 2-second cancel timeout into L4.
/// Returns true while the backend child is still completing its startup handshake.
pub fn handshake_in_progress(self: *BackendDriver) bool {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    return self.initialized and
        self.session.state == .starting and
        self.auth_wait_deadline_ns == null;
}

fn is_starting(self: *BackendDriver) bool {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    return self.initialized and self.session.state == .starting;
}

fn session_ready_for_mcp_gate(self: *BackendDriver) bool {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (!self.initialized) return false;
    return switch (self.session.state) {
        .ready, .in_turn, .cancelling, .folding => true,
        .idle, .starting, .dead => false,
    };
}
/// Acquires the bounded cross-process lock protecting Antigravity spawn + ACP `initialize`.
pub fn acquire_agy_handshake_lock(
    io: std.Io,
    arena: Allocator,
    ymir_home: []const u8,
    timeout_ms: u32,
) (Allocator.Error || FileLock.Error)!FileLock {
    const base = if (ymir_home.len > 0) ymir_home else "/tmp/ymir-backends";
    const lock_dir = try std.fs.path.join(arena, &.{ base, "backends", ANTIGRAVITY_PROVIDER });
    std.Io.Dir.cwd().createDirPath(io, lock_dir) catch return error.Unavailable;
    const lock_path = try std.fs.path.join(arena, &.{ lock_dir, "handshake.lock" });
    return FileLock.acquire(io, lock_path, timeout_ms);
}

pub fn fire_cancel_timeout(self: *BackendDriver) Allocator.Error!void {
    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.session.on_cancel_timeout();
        should_wake = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    if (should_wake) self.notify_wake();
}

/// Checks whether an active ACP sign-in wait exceeded its deadline and wakes the runner.
pub fn check_auth_wait_timeout(self: *BackendDriver) Allocator.Error!void {
    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        should_wake = try self.expire_auth_wait_locked();
    }
    if (should_wake) self.notify_wake();
}

/// Polls subagent `notes` for pushed steers, mail, and child status and delivers them to the
/// backend session (spec 3.8 #3).
pub fn poll_subagent_steers(self: *BackendDriver) Allocator.Error!u32 {
    var mcp_in_flight = false;
    const sources = blk: {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        mcp_in_flight = self.initialized and self.session.mcp_tool_in_flight;
        break :blk self.config.notes;
    } orelse return 0;

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steers = try sources.vtable.take_steers(sources.context, arena);
    // While an MCP tool call is in flight (including `wait{mail=true}`), leave unread mail and
    // child status in place: `wait{}` consumes mail directly, and non-wait calls piggyback them in
    // `post_call_envelope_cb` when the call finishes.
    const mail: []const []const u8 = if (mcp_in_flight)
        &.{}
    else
        try sources.vtable.take_mail(sources.context, arena);
    const status: []const u8 = if (mcp_in_flight)
        ""
    else
        std.mem.trim(
            u8,
            try sources.vtable.status(sources.context, arena),
            " \t\r\n",
        );
    if (steers.len == 0 and mail.len == 0 and status.len == 0) return 0;
    var delivered: u32 = 0;
    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (steers) |msg| {
            try self.deliver_note_steer_locked(msg, steer_urgency_for_text(msg, true));
            delivered += 1;
        }
        for (mail) |msg| {
            try self.deliver_note_steer_locked(msg, .queued);
            delivered += 1;
        }
        if (status.len > 0) {
            const prefixed = if (std.mem.startsWith(u8, status, "[ymir "))
                status
            else
                try std.fmt.allocPrint(arena, "[ymir status] {s}", .{status});
            try self.deliver_note_steer_locked(prefixed, .queued);
            delivered += 1;
        }
        should_wake = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    if (should_wake) self.notify_wake();
    return delivered;
}

fn is_non_urgent_notice(text: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    const prefixes = [_][]const u8{
        "[ymir disk]",
        "[ymir mail]",
        "[ymir status]",
        "[ymir focus]",
        "[ymir note]",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return true;
    }
    return false;
}

fn steer_urgency_for_text(text: []const u8, default_urgent: bool) Session.SteerUrgency {
    if (is_non_urgent_notice(text)) return .queued;
    return if (default_urgent) .urgent else .queued;
}

fn deliver_note_steer_locked(
    self: *BackendDriver,
    msg: []const u8,
    urgency: Session.SteerUrgency,
) Allocator.Error!void {
    const blocks = [_]wire.Block{.{ .text = msg }};
    self.prompt_seq += 1;
    var id_buf: [32]u8 = undefined;
    const pid = std.fmt.bufPrint(&id_buf, "steer-{d}", .{self.prompt_seq}) catch "steer";
    try self.session.steer_with_options(pid, &blocks, .{ .urgency = urgency });
}

// ---------------------------------------------------------------------------
// Agent VTable implementation
// ---------------------------------------------------------------------------

const vtable: agent_module.Agent.VTable = .{
    .prompt = vt_prompt,
    .steer = vt_steer,
    .steer_pending = vt_steer_pending,
    .abort = vt_abort,
    .next = vt_next,
    .answer = vt_answer,
    .deny_note = vt_deny_note,
    .notice = vt_notice,
    .stats = vt_stats,
    .select_model = vt_select_model,
    .models = vt_models,
    .models_with_mode = vt_models_with_mode,
    .catalogs = vt_catalogs,
    .usable = vt_usable,
    .selected = vt_selected,
    .compact = vt_compact,
};

fn from(context: *anyopaque) *BackendDriver {
    return @ptrCast(@alignCast(context));
}

fn vt_prompt(context: *anyopaque, input: protocol.Input) Allocator.Error!void {
    const self = from(context);
    try self.prepare();
    if (self.config.start_refusal) |why| {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.push_failure_locked(why);
        return;
    }
    try self.open();

    self.stop_flag.store(false, .release);
    if (self.mcp) |*srv| srv.set_abort(false);

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.prepare_handoff_from_log_locked();
        try self.record_user_log_locked(input);
        const blocks = try self.build_prompt_blocks_locked(arena, input);
        self.disarm_auth_wait_locked();
        self.turn_active = true;
        self.turn_terminal_emitted = false;
        self.turn_saw_output = false;
        self.turn_usage_reported = false;
        self.transport_continued = false;
        self.recorded_in_turn_calls = 0;
        self.read_only_streak = 0;
        self.pending_read_streak_nudge = 0;
        self.prompt_seq += 1;
        var id_buf: [32]u8 = undefined;
        const pid = std.fmt.bufPrint(&id_buf, "p-{d}", .{self.prompt_seq}) catch "p";
        try self.session.prompt(pid, blocks);
        self.clear_pending_notices_locked();
        _ = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
}

fn vt_notice(context: *anyopaque, value: agent_module.Notice) Allocator.Error!void {
    const self = from(context);
    if (value.text.len == 0) return;

    var should_wake = false;
    var delivered_mid_turn = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.initialized and self.turn_active) {
            _ = try self.record_notice_log_locked(value.text, true);
            try self.deliver_note_steer_locked(value.text, .queued);
            should_wake = try self.drain_session_events_locked();
            delivered_mid_turn = true;
        } else {
            const copy = try self.gpa.dupe(u8, value.text);
            errdefer self.gpa.free(copy);
            const log_row = try self.record_notice_log_locked(copy, false);
            try self.pending_notices.append(self.gpa, .{
                .text = copy,
                .log_row = log_row,
            });
        }
    }
    if (delivered_mid_turn) {
        self.flush_pending_usage();
        if (should_wake) self.notify_wake();
    }
}

fn build_prompt_blocks_locked(
    self: *BackendDriver,
    arena: Allocator,
    input: protocol.Input,
) Allocator.Error![]const wire.Block {
    var list: std.ArrayList(wire.Block) = .empty;
    for (self.pending_notices.items) |pending| {
        try list.append(arena, .{ .text = try arena.dupe(u8, pending.text) });
    }
    if (input.text.len > 0) {
        try list.append(arena, .{ .text = input.text });
    }
    for (input.images) |img| {
        try list.append(arena, .{ .image = .{
            .media_type = img.mime_type,
            .data = img.base64,
        } });
    }
    if (list.items.len == 0) {
        try list.append(arena, .{ .text = "" });
    }
    return list.items;
}

fn clear_pending_notices_locked(self: *BackendDriver) void {
    for (self.pending_notices.items) |*item| item.deinit(self.gpa);
    self.pending_notices.clearRetainingCapacity();
}

fn vt_steer(context: *anyopaque, input: protocol.Input) Allocator.Error!bool {
    const self = from(context);
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const blocks = try input_to_blocks(arena_state.allocator(), input);

    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.initialized or !self.turn_active) return false;
        try self.record_user_log_locked(input);
        self.prompt_seq += 1;
        var id_buf: [32]u8 = undefined;
        const pid = std.fmt.bufPrint(&id_buf, "s-{d}", .{self.prompt_seq}) catch "s";
        try self.session.steer_with_options(pid, blocks, .{
            .urgency = steer_urgency_for_text(input.text, true),
        });
        _ = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    return true;
}

fn vt_steer_pending(context: *anyopaque) bool {
    const self = from(context);
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (!self.initialized) return false;
    return self.session.has_urgent_steer();
}
fn vt_abort(context: *anyopaque) bool {
    const self = from(context);
    self.stop_flag.store(true, .release);
    // A held `open_mu` is an open in progress: no codemode call runs before it ends.
    if (self.open_mu.tryLock()) {
        defer self.open_mu.unlock(self.io);
        if (self.mcp) |*srv| srv.set_abort(true);
    }

    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.pending_approval) |*pending| {
            pending.outcome = .stopped;
            pending.decided = true;
            self.approval_cond.broadcast(self.io);
        }
        const was_auth_wait = self.auth_wait_deadline_ns != null;
        self.disarm_auth_wait_locked();
        if (!self.initialized or !self.turn_active) return false;
        self.fold_ctrl.cancel() catch |err| {
            std.log.warn("backend_driver: cancel failed: {t}", .{err});
        };
        if (was_auth_wait and self.session.state == .starting) {
            self.session.reset_after_auth_stop() catch |err| {
                std.log.warn("backend_driver: auth abort reset failed: {t}", .{err});
            };
        }
        _ = self.drain_session_events_locked() catch |err| {
            std.log.warn("backend_driver: drain on abort failed: {t}", .{err});
        };
    }
    self.flush_pending_usage();
    return true;
}

fn vt_next(context: *anyopaque) ?Output {
    const self = from(context);
    // Deliver any pushed subagent mail as steers before returning the next step.
    _ = self.poll_subagent_steers() catch |err| {
        std.log.warn("backend_driver: poll steers failed: {t}", .{err});
    };
    self.flush_pending_usage();

    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);

    _ = self.expire_auth_wait_locked() catch |err| {
        std.log.warn("backend_driver: auth wait timeout failed: {t}", .{err});
    };

    if (self.current_output) |*prev| {
        prev.deinit();
        self.current_output = null;
    }
    if (self.outputs.items.len > 0) {
        const is_terminal = switch (self.outputs.items[0].output) {
            .done, .ended, .failure => true,
            else => false,
        };
        if (is_terminal and
            (self.pending_usage.items.len > 0 or self.usage_flush_in_flight > 0))
        {
            return .pending;
        }
        self.current_output = self.outputs.orderedRemove(0);
        return self.current_output.?.output;
    }
    if (self.turn_active or self.usage_flush_in_flight > 0) return .pending;
    return null;
}

fn vt_answer(context: *anyopaque, key: agent_module.ApprovalKey, allow: bool) void {
    const self = from(context);
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (self.pending_approval) |*pending| {
        if (key.nonce == .none or key.nonce == pending.nonce) {
            pending.outcome = if (allow) .allow else .deny;
            pending.decided = true;
            self.approval_cond.broadcast(self.io);
        }
    }
}

fn vt_deny_note(context: *anyopaque, key: agent_module.ApprovalKey, _: []const u8) void {
    vt_answer(context, key, false);
}

fn vt_stats(context: *anyopaque) agent_module.Stats {
    const self = from(context);
    self.flush_pending_usage();
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    while (self.usage_flush_in_flight > 0) {
        self.usage_flush_cond.waitUncancelable(self.io, &self.mu);
    }
    return self.stats_snapshot;
}

fn vt_select_model(context: *anyopaque, model: []const u8) Allocator.Error!void {
    const self = from(context);
    try self.prepare();
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.selected_model.clearRetainingCapacity();
        if (model.len > 0) try self.selected_model.appendSlice(self.gpa, model);
        const bare = strip_provider(self.desc.id, model);
        if (bare.len > 0) {
            const model_changed = !std.mem.eql(u8, self.session.model, bare);
            if (model_changed) {
                try self.session.set_model(bare);
            }
            if (!std.mem.eql(u8, self.stats_model_buf.items, bare)) {
                self.stats_model_buf.clearRetainingCapacity();
                try self.stats_model_buf.appendSlice(self.gpa, bare);
                self.stats_snapshot.model = self.stats_model_buf.items;
            }
            if (model_changed) {
                _ = try self.drain_session_events_locked();
            }
            try self.catalog_warn_locked(bare);
        }
    }
    self.flush_pending_usage();
}

/// Maximum wait for in-flight catalog discovery when a caller requests `.settled` models.
pub const CATALOG_SETTLE_TIMEOUT_MS: u32 = 8_000;

fn seed_models_for(
    arena: Allocator,
    product: products.ProductId,
    pending: bool,
) Allocator.Error![]const agent_module.Model {
    const base = models_for(product);
    const out = try arena.dupe(agent_module.Model, base);
    for (out) |*row| {
        row.origin = .seed;
        row.discovery_pending = pending;
    }
    return out;
}

fn catalog_pending(self: *const BackendDriver, list: ?*const model_catalog.List) bool {
    if (self.catalog_busy.load(.acquire)) return true;
    const shown = list orelse return true;
    const failure = shown.failure orelse return false;
    return switch (failure) {
        .missing_cli, .not_logged_in => false,
        .timeout, .http_status, .bad_output, .refused, .too_old => true,
    };
}

fn wait_catalog_settled(self: *BackendDriver) void {
    const deadline_ns = self.clock.monotonic_ns() +|
        @as(u64, self.config.catalog_settle_timeout_ms) * std.time.ns_per_ms;
    while (self.catalog_busy.load(.acquire)) {
        if (self.clock.monotonic_ns() >= deadline_ns) break;
        self.io.sleep(.fromMilliseconds(10), .awake) catch break;
    }
}

fn vt_models(
    context: *anyopaque,
    arena: Allocator,
) Allocator.Error![]const agent_module.Model {
    return vt_models_with_mode(context, arena, .cached);
}

fn vt_models_with_mode(
    context: *anyopaque,
    arena: Allocator,
    mode: agent_module.ModelQueryMode,
) Allocator.Error![]const agent_module.Model {
    const self = from(context);
    if (!self.catalog_enabled()) return models_for(self.config.product);
    self.catalog_mu.lockUncancelable(self.io);
    defer self.catalog_mu.unlock(self.io);
    var list = try self.catalog_list_locked();
    self.catalog_kick_locked(list);
    if (mode == .settled and (list == null or list.?.entries.len == 0)) {
        if (self.catalog_busy.load(.acquire)) {
            self.catalog_mu.unlock(self.io);
            self.wait_catalog_settled();
            self.catalog_mu.lockUncancelable(self.io);
        }
        list = try self.catalog_list_locked();
    }
    const shown = list orelse
        return seed_models_for(arena, self.config.product, self.catalog_pending(null));
    if (shown.entries.len == 0)
        return seed_models_for(arena, self.config.product, self.catalog_pending(shown));
    const default_window: u32 = switch (self.config.product) {
        .codex => @intCast(CODEX_WINDOW),
        .@"claude-code", .antigravity => model_catalog.WINDOW_DEFAULT,
    };
    return catalog_models_for(
        arena,
        self.catalog_provider(),
        shown,
        self.catalog_origin(shown),
        default_window,
    );
}

fn catalog_origin(
    self: *const BackendDriver,
    list: *const model_catalog.List,
) model_catalog.Origin {
    const due = model_catalog.refresh_due(
        list,
        self.clock.wall_ms(),
        self.catalog_key_tag(),
        "",
        model_catalog.REFRESH_INTERVAL_MS,
    );
    return if (due == null and list.failure == null) .live else .cached;
}

fn vt_catalogs(
    context: *anyopaque,
    arena: Allocator,
) Allocator.Error![]const agent_module.Catalog {
    const self = from(context);
    if (!self.catalog_enabled()) return &.{};
    self.catalog_mu.lockUncancelable(self.io);
    defer self.catalog_mu.unlock(self.io);
    const list = try self.catalog_list_locked();
    const out = try arena.alloc(agent_module.Catalog, 1);
    const provider = self.catalog_provider();
    if (list) |shown| {
        const age_ms = self.clock.wall_ms() - shown.fetched_ms;
        out[0] = .{
            .provider = provider,
            .origin = if (shown.entries.len > 0) self.catalog_origin(shown) else .seed,
            .age_s = if (shown.fetched_ms > 0)
                @divFloor(@max(age_ms, 0), std.time.ms_per_s)
            else
                0,
            .failure = shown.failure,
        };
    } else {
        out[0] = .{
            .provider = provider,
            .origin = .seed,
            .age_s = 0,
            .failure = null,
        };
    }
    return out;
}

fn vt_usable(
    context: *anyopaque,
    _: Allocator,
    model: []const u8,
) Allocator.Error!bool {
    const self = from(context);
    return switch (self.config.product) {
        .@"claude-code" => claude_catalog.usable(model),
        .codex => codex_catalog.usable(model),
        .antigravity => agent_module.listed(models_for(self.config.product), model),
    };
}

// ---------------------------------------------------------------------------
// Model catalog (Claude Code and Codex): the list of the cache file, refreshed in the background.
// ---------------------------------------------------------------------------

/// The ids that get the unlisted warning in one session at most.
const CATALOG_WARNED_MAX = 64;

fn catalog_enabled(self: *const BackendDriver) bool {
    if (self.config.catalogs_dir.len == 0) return false;
    return switch (self.config.product) {
        .@"claude-code", .codex => true,
        .antigravity => false,
    };
}

fn catalog_route(self: *const BackendDriver) []const u8 {
    return switch (self.config.product) {
        .@"claude-code" => claude_catalog.ROUTE,
        .codex => codex_catalog.ROUTE,
        .antigravity => ANTIGRAVITY_PROVIDER,
    };
}

fn catalog_provider(self: *const BackendDriver) []const u8 {
    return switch (self.config.product) {
        .@"claude-code" => claude_catalog.ROUTE,
        .codex => CODEX_PROVIDER,
        .antigravity => ANTIGRAVITY_PROVIDER,
    };
}

fn catalog_key_tag(self: *const BackendDriver) model_catalog.KeyTag {
    return switch (self.config.product) {
        .@"claude-code" => blk: {
            const token = self.config.oauth_token orelse "";
            break :blk model_catalog.key_tag_of(std.mem.trim(u8, token, " \t\r\n"));
        },
        .codex, .antigravity => model_catalog.key_tag_of(""),
    };
}

/// The list of the cache file, read again when the file changed; null: no file.
fn catalog_list_locked(self: *BackendDriver) Allocator.Error!?*const model_catalog.List {
    assert(self.catalog_enabled());
    if (self.catalog_shown == null) self.catalog_shown = .init(self.gpa);
    const shown = &self.catalog_shown.?;
    try shown.reload(self.io, self.config.catalogs_dir, self.catalog_route());
    return shown.get();
}
/// Starts the background refresh when the list is due and no refresh runs. `model/list`
/// never waits for it: the next `model/list` shows the new list.
fn catalog_kick_locked(self: *BackendDriver, list: ?*const model_catalog.List) void {
    const due = model_catalog.refresh_due(
        list,
        self.clock.wall_ms(),
        self.catalog_key_tag(),
        "",
        model_catalog.REFRESH_INTERVAL_MS,
    );
    if (self.catalog_checked and due == null) return;
    if (self.catalog_busy.load(.acquire)) return;
    if (self.catalog_thread) |thread| {
        thread.join();
        self.catalog_thread = null;
    }
    self.catalog_checked = true;
    self.catalog_busy.store(true, .release);
    self.catalog_thread = std.Thread.spawn(.{}, catalog_thread_main, .{self}) catch |err| {
        std.log.warn("backend_driver: model list refresh did not start: {t}", .{err});
        self.catalog_busy.store(false, .release);
        return;
    };
}

fn catalog_thread_main(self: *BackendDriver) void {
    defer self.catalog_busy.store(false, .release);
    _ = self.refresh_catalog(.due) catch |err| {
        std.log.warn("backend_driver: model list refresh failed: {t}", .{err});
    };
}

/// Refreshes the route's model list when it is due (`.due`) or at once (`.now`, the
/// "Refresh models" request). It runs the CLI and blocks; `model/list` calls it only on the
/// background thread.
pub fn refresh_catalog(
    self: *BackendDriver,
    mode: claude_catalog.RefreshMode,
) Allocator.Error!claude_catalog.Outcome {
    assert(self.catalog_enabled());
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env_map = try self.make_env_map(arena);
    const fallback_guard = if (self.config.sandbox_guard == null)
        guard_module.detect(arena, self.io, guard_module.Kind.native())
    else
        undefined;
    const guard = self.config.sandbox_guard orelse &fallback_guard;
    self.catalog_probe_mu.lockUncancelable(self.io);
    const found = found: {
        defer self.catalog_probe_mu.unlock(self.io);
        if (self.catalog_discovery == null) self.catalog_discovery = .{
            .gpa = self.gpa,
            .store_dir = self.config.catalogs_dir,
        };
        // "Refresh models" also probes the CLI again: a new version shows at once.
        switch (mode) {
            .now => self.catalog_discovery.?.refresh(),
            .due => {},
        }
        const result = try self.catalog_discovery.?.discover(
            self.io,
            self.clock,
            guard,
            .full,
            self.desc,
            &env_map,
            self.config.path_override,
        );
        // The cache owns the strings; copy them before the lock is given back.
        break :found switch (result) {
            .ready => |ready| CatalogFound{ .ready = .{
                .exe_path = try arena.dupe(u8, ready.exe_path),
                .version = try arena.dupe(u8, try version_text(arena, ready.version)),
            } },
            .too_old => CatalogFound{ .unavailable = .too_old },
            .not_found, .probe_failed => CatalogFound{ .unavailable = .missing_cli },
        };
    };
    switch (self.config.product) {
        .@"claude-code" => {
            const cli: claude_catalog.Cli = switch (found) {
                .unavailable => |why| .{ .unavailable = why },
                .ready => |ready| cli: {
                    const extra = try products.claude_extra_env(arena, self.config.oauth_token);
                    const tmp = env_map.get("TMPDIR") orelse env_map.get("TEMP") orelse
                        env_map.get("TMP") orelse "";
                    const entries = try child_module.build_env(
                        arena,
                        &env_map,
                        self.desc,
                        if (tmp.len > 0) tmp else "/tmp",
                        extra,
                    );
                    const child_env = try arena.create(std.process.Environ.Map);
                    child_env.* = .init(arena);
                    for (entries) |entry| {
                        const key, const value = std.mem.cutScalar(u8, entry, '=') orelse continue;
                        if (std.process.Environ.Map.validateKeyForPut(key)) {
                            try child_env.put(key, value);
                        }
                    }
                    const home = if (self.config.home.len > 0)
                        self.config.home
                    else
                        env_map.get("HOME") orelse "";
                    const account_home = paths.account_home(arena) catch "";
                    break :cli .{ .ready = .{
                        .exe_path = ready.exe_path,
                        .version = ready.version,
                        .env = child_env,
                        .sandbox = .{
                            .home = home,
                            .account_home = account_home,
                            .project = self.config.cwd,
                            .ymir_home = self.config.ymir_home,
                            .temp_base = tmp,
                        },
                    } };
                },
            };
            return claude_catalog.refresh(arena, self.io, guard, cli, .{
                .dir = self.config.catalogs_dir,
                .key_tag = self.catalog_key_tag(),
                .now_ms = self.clock.wall_ms(),
                .lock_now_ms = std.Io.Clock.real.now(self.io).toMilliseconds(),
                .mode = mode,
            });
        },
        .codex => {
            const cli: codex_catalog.Cli = switch (found) {
                .unavailable => |why| .{ .unavailable = why },
                .ready => |ready| .{ .ready = .{
                    .exe_path = ready.exe_path,
                    .version = ready.version,
                    .env = &env_map,
                    .cwd = self.config.cwd,
                } },
            };
            const codex_mode: codex_catalog.RefreshMode = switch (mode) {
                .due => .due,
                .now => .now,
            };
            const outcome = try codex_catalog.refresh(arena, self.io, .{ .cli = cli }, .{
                .dir = self.config.catalogs_dir,
                .now_ms = self.clock.wall_ms(),
                .lock_now_ms = std.Io.Clock.real.now(self.io).toMilliseconds(),
                .mode = codex_mode,
            });
            return switch (outcome) {
                .fresh => .fresh,
                .refreshed => .refreshed,
                .failed => .failed,
                .locked => .locked,
            };
        },
        .antigravity => unreachable,
    }
}

const CatalogFound = union(enum) {
    ready: struct { exe_path: []const u8, version: []const u8 },
    unavailable: model_catalog.Failure,
};

fn version_text(arena: Allocator, version: descriptor.Semver) Allocator.Error![]const u8 {
    return arena.print("{d}.{d}.{d}", .{ version.major, version.minor, version.patch });
}

/// One warning per session and id for an id that is not in the route's list. The id is still
/// sent; the route decides (design section 5). A seed id with no list gives no warning.
fn catalog_warn_locked(self: *BackendDriver, bare: []const u8) Allocator.Error!void {
    if (!self.catalog_enabled()) return;
    self.catalog_mu.lockUncancelable(self.io);
    defer self.catalog_mu.unlock(self.io);
    const list = try self.catalog_list_locked();
    const shown: ?*const model_catalog.List = if (list) |found|
        (if (found.entries.len > 0) found else null)
    else
        null;
    if (shown) |found| {
        if (model_catalog.listed(found, bare)) return;
    } else {
        for (models_for(self.config.product)) |row| {
            if (std.mem.eql(u8, row.id, bare)) return;
        }
    }
    if (self.catalog_warned.contains(bare)) return;
    if (self.catalog_warned.count() >= CATALOG_WARNED_MAX) {
        std.log.info("backend_driver: unlisted model {s} not warned: warning limit", .{bare});
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const text = try model_catalog.unlisted_warning(
        arena_state.allocator(),
        bare,
        self.catalog_provider(),
        shown,
        self.clock.wall_ms(),
    );
    const key = try self.gpa.dupe(u8, bare);
    errdefer self.gpa.free(key);
    try self.catalog_warned.put(self.gpa, key, {});
    try self.push_warning_locked(text);
}

/// The rows of a route's list as `model/list` shows them.
fn catalog_models_for(
    arena: Allocator,
    provider: []const u8,
    list: *const model_catalog.List,
    origin: model_catalog.Origin,
    default_window: u32,
) Allocator.Error![]const agent_module.Model {
    const rows = try arena.alloc(agent_module.Model, list.entries.len);
    for (list.entries, rows) |entry, *row| {
        const window = if (entry.window > 0) entry.window else default_window;
        row.* = .{
            .provider = provider,
            .id = try arena.dupe(u8, entry.id),
            .name = try arena.dupe(u8, entry.name),
            .context_window = window,
            .efforts = entry.efforts,
            .default_effort = entry.default_effort,
            .hidden = entry.hidden,
            .origin = origin,
        };
    }
    return rows;
}

fn vt_selected(context: *anyopaque) []const u8 {
    const self = from(context);
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    return self.selected_model.items;
}

fn vt_compact(
    context: *anyopaque,
    _: Allocator,
    _: []const u8,
) Allocator.Error!agent_module.Compact {
    const self = from(context);
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.initialized) return .none;
        try self.fold_ctrl.request_manual_fold();
        _ = try self.drain_session_events_locked();
    }
    self.flush_pending_usage();
    return .none;
}

// ---------------------------------------------------------------------------
// L4 SessionEvent -> Runner Output translation (under `mu`)
// ---------------------------------------------------------------------------

fn sync_stats_model_locked(self: *BackendDriver) Allocator.Error!void {
    if (self.stats_model_buf.items.len == 0 and self.session.model.len > 0) {
        try self.stats_model_buf.appendSlice(self.gpa, self.session.model);
        self.stats_snapshot.model = self.stats_model_buf.items;
    }
}

fn drain_session_events_locked(self: *BackendDriver) Allocator.Error!bool {
    try self.sync_stats_model_locked();
    if (self.auth_wait_deadline_ns != null and
        (self.session.state == .ready or
            self.session.state == .idle or
            self.session.state == .dead))
    {
        self.disarm_auth_wait_locked();
    }
    const events = try self.session.take_events();
    defer self.gpa.free(events);
    if (events.len == 0) return false;

    var emitted = false;
    for (events) |*owned| {
        defer owned.deinit();
        switch (owned.event) {
            .agent_start => {
                self.disarm_auth_wait_locked();
                self.turn_active = true;
                self.turn_terminal_emitted = false;
                self.turn_saw_output = false;
                self.turn_usage_reported = false;
                self.recorded_in_turn_calls = 0;
                self.read_only_streak = 0;
                self.pending_read_streak_nudge = 0;
                self.usage_turn_seq += 1;
                self.runner_message_open = false;
                self.clear_codemode_details_locked();
                self.pending_call.reset(self.gpa);
                self.begin_pending_call_locked();
            },
            .request_start => {
                if (!self.pending_call.has_recordable_data()) {
                    self.begin_pending_call_locked();
                }
            },
            .message_start => {
                // Defer emitting `.message_start` to Runner until visible text arrives so
                // thinking-only pre-tool turns do not create empty `agent_message` items.
            },
            .message_delta => |d| {
                if (d.delta.len > 0) {
                    if (!self.pending_call.active) self.begin_pending_call_locked();
                    if (self.pending_call.first_ns == null) {
                        self.pending_call.first_ns = self.clock.monotonic_ns();
                    }
                    switch (d.kind) {
                        .text => {
                            try self.pending_call.text.appendSlice(self.gpa, d.delta);
                            self.turn_saw_output = true;
                            if (!self.runner_message_open) {
                                try self.push_simple_output_locked(.message_start);
                                self.runner_message_open = true;
                            }
                            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                            errdefer arena_state.deinit();
                            const copy = try arena_state.allocator().dupe(u8, d.delta);
                            try self.outputs.append(self.gpa, .{
                                .arena = arena_state,
                                .output = .{ .delta = copy },
                            });
                            emitted = true;
                        },
                        .thinking => {
                            try self.pending_call.thinking.appendSlice(self.gpa, d.delta);
                            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                            errdefer arena_state.deinit();
                            const copy = try arena_state.allocator().dupe(u8, d.delta);
                            try self.outputs.append(self.gpa, .{
                                .arena = arena_state,
                                .output = .{ .thinking = copy },
                            });
                            emitted = true;
                        },
                    }
                }
            },
            .message_end => |m| {
                if (m.role != .assistant) continue;
                if (m.stop == .@"error") {
                    const msg = if (m.error_message.len > 0)
                        m.error_message
                    else
                        "backend turn failed";
                    self.runner_message_open = false;
                    self.pending_call.reset(self.gpa);
                    try self.push_failure_locked(msg);
                    emitted = true;
                } else if (m.text.len > 0) {
                    self.turn_saw_output = true;
                    if (!self.runner_message_open) {
                        try self.push_simple_output_locked(.message_start);
                    }
                    self.runner_message_open = false;
                    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                    errdefer arena_state.deinit();
                    const copy = try arena_state.allocator().dupe(u8, m.text);
                    try self.outputs.append(self.gpa, .{
                        .arena = arena_state,
                        .output = .{ .message_end = copy },
                    });
                    emitted = true;
                } else if (self.runner_message_open) {
                    self.runner_message_open = false;
                    try self.push_simple_output_locked(.{ .message_end = "" });
                    emitted = true;
                }
            },
            .model_call_end => |mc| {
                if (!self.pending_call.active) self.begin_pending_call_locked();
                self.pending_call.stop = map_message_stop(mc.stop);
                if (mc.usage) |u| {
                    self.pending_call.usage = u;
                    if (u.any_reported()) {
                        const reported_cost = valid_reported_cost(u.cost);
                        try self.queue_usage_locked(
                            mc.model,
                            .{
                                .input = u.input,
                                .output = u.output,
                                .cache_read = u.cache_read,
                                .cache_write = u.cache_write,
                                .cache_write_1h = @min(u.cache_write_1h, u.cache_write),
                            },
                            u.thought,
                            reported_cost,
                        );
                        self.recorded_input += u.input;
                        self.recorded_output += u.output;
                        self.recorded_cache_read += u.cache_read;
                        self.recorded_cache_write += u.cache_write;
                        self.recorded_thought += u.thought;
                        if (reported_cost) |c| self.recorded_cost += c;
                        self.recorded_in_turn_calls += 1;
                        self.turn_usage_reported = true;
                        self.stats_snapshot.input = @max(
                            self.stats_snapshot.input,
                            @as(i64, @intCast(self.recorded_input)),
                        );
                        self.stats_snapshot.output = @max(
                            self.stats_snapshot.output,
                            @as(i64, @intCast(self.recorded_output)),
                        );
                        self.stats_snapshot.cache_read = @max(
                            self.stats_snapshot.cache_read,
                            @as(i64, @intCast(self.recorded_cache_read)),
                        );
                        self.stats_snapshot.cache_write = @max(
                            self.stats_snapshot.cache_write,
                            @as(i64, @intCast(self.recorded_cache_write)),
                        );
                    }
                }
                if (mc.model.len > 0) {
                    self.pending_call.model.clearRetainingCapacity();
                    try self.pending_call.model.appendSlice(self.gpa, mc.model);
                }
                if (mc.ttft_ms) |ttft| self.pending_call.ttft_ms = ttft;
                self.pending_call.end_ns = self.clock.monotonic_ns();
                try self.flush_pending_call_locked();
            },
            .turn_usage => |u| {
                if (self.pending_call.active and u.any_reported()) {
                    self.pending_call.usage = u;
                }
            },
            .tool_execution_start => |t| {
                self.turn_saw_output = true;
                if (!self.pending_call.active) self.begin_pending_call_locked();
                const now_ns = self.clock.monotonic_ns();
                if (self.pending_call.first_ns == null) self.pending_call.first_ns = now_ns;
                if (self.desc.wire == .acp) self.pending_call.end_ns = now_ns;
                self.pending_call.stop = .tool_use;
                if (self.pending_call.tool_calls.items.len < agent_tools.CALLS_MAX) {
                    const id_copy = try self.gpa.dupe(u8, t.call_id);
                    errdefer self.gpa.free(id_copy);
                    const name_copy = try self.gpa.dupe(u8, t.name);
                    errdefer self.gpa.free(name_copy);
                    const args_copy = try self.gpa.dupe(u8, t.args);
                    errdefer self.gpa.free(args_copy);
                    try self.pending_call.tool_calls.append(self.gpa, .{
                        .id = id_copy,
                        .name = name_copy,
                        .args_json = args_copy,
                    });
                }
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                errdefer arena_state.deinit();
                const a = arena_state.allocator();
                const call_id = try a.dupe(u8, t.call_id);
                const name = try a.dupe(u8, t.name);
                const args = try a.dupe(u8, t.args);
                try self.outputs.append(self.gpa, .{
                    .arena = arena_state,
                    .output = .{ .tool_start = .{
                        .call_id = call_id,
                        .name = name,
                        .args = args,
                    } },
                });
                emitted = true;
            },
            .tool_execution_end => |t| {
                self.turn_saw_output = true;
                // Flush the preceding assistant call (with its toolCall block) before writing
                // the toolResult row so session.db keeps native assistant -> toolResult order.
                if (self.pending_call.has_recordable_data()) {
                    if (self.pending_call.stop == null) self.pending_call.stop = .tool_use;
                    try self.flush_pending_call_locked();
                }
                var meta = self.take_codemode_meta_locked(t.call_id);
                defer if (meta) |*m| m.deinit(self.gpa);
                try self.record_tool_result_log_locked(
                    t.call_id,
                    t.name,
                    t.text,
                    t.is_error,
                    if (meta) |*m| m else null,
                );
                try self.flush_skills_locked();
                // The next model call starts after this tool result returns to the backend.
                self.begin_pending_call_locked();

                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                errdefer arena_state.deinit();
                const a = arena_state.allocator();
                const call_id = try a.dupe(u8, t.call_id);
                const output_text = try a.dupe(u8, t.text);
                const details = if (meta) |m|
                    if (m.details.len > 0) try a.dupe(u8, m.details) else ""
                else
                    "";
                try self.outputs.append(self.gpa, .{
                    .arena = arena_state,
                    .output = .{ .tool_end = .{
                        .call_id = call_id,
                        .output = output_text,
                        .is_error = t.is_error,
                        .details = details,
                    } },
                });
                emitted = true;
            },
            .compaction_start => {},
            .compaction_end => |c| {
                if (!c.aborted and c.error_message.len == 0) {
                    self.stats_snapshot.context_tokens = null;
                    if (self.config.codemode_tool) |tool| tool.on_fold();
                    if (self.config.notes) |src| src.vtable.folded(src.context);
                    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                    errdefer arena_state.deinit();
                    const a = arena_state.allocator();
                    const summary = try a.dupe(u8, c.summary);
                    try self.outputs.append(self.gpa, .{
                        .arena = arena_state,
                        .output = .{ .compaction = .{
                            .summary = summary,
                            .tokens_before = @intCast(c.tokens_before),
                            .tokens_after = @intCast(c.tokens_after),
                        } },
                    });
                    emitted = true;
                } else if (c.error_message.len > 0) {
                    try self.push_warning_locked(c.error_message);
                    emitted = true;
                }
            },
            .stats_updated => |s| {
                if (s.model.len > 0) {
                    self.stats_model_buf.clearRetainingCapacity();
                    try self.stats_model_buf.appendSlice(self.gpa, s.model);
                }
                self.stats_snapshot.provider = self.desc.id;
                self.stats_snapshot.model = self.stats_model_buf.items;
                self.stats_snapshot.context_window = @intCast(if (s.context_size > 0)
                    s.context_size
                else
                    self.desc.window_default);
                self.stats_snapshot.streaming = self.turn_active;
                self.stats_snapshot.context_tokens = if (s.context_used > 0)
                    @intCast(s.context_used)
                else
                    null;
                self.stats_snapshot.input = @intCast(s.input);
                self.stats_snapshot.output = @intCast(s.output);
                self.stats_snapshot.cache_read = @intCast(s.cache_read);
                self.stats_snapshot.cache_write = @intCast(s.cache_write);

                const stream_msg_open = self.initialized and
                    self.wire_storage == .stream_json and
                    self.wire_storage.stream_json.message_open;
                if (self.recorded_in_turn_calls > 0) {
                    // Per-call `.model_call_end` already recorded this turn's calls; advance the
                    // cumulative baseline so subsequent turns never double-count aggregate echoes.
                    self.recorded_input = @max(self.recorded_input, s.input);
                    self.recorded_output = @max(self.recorded_output, s.output);
                    self.recorded_cache_read = @max(self.recorded_cache_read, s.cache_read);
                    self.recorded_cache_write = @max(self.recorded_cache_write, s.cache_write);
                    self.recorded_thought = @max(self.recorded_thought, s.thought);
                    if (std.math.isFinite(s.cost) and s.cost > self.recorded_cost) {
                        self.recorded_cost = s.cost;
                    }
                } else if (!stream_msg_open) {
                    try self.queue_stats_delta_locked(s);
                }
            },
            .notice => |n| {
                var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                errdefer arena_state.deinit();
                const copy = try arena_state.allocator().dupe(u8, n.text);
                try self.outputs.append(self.gpa, .{
                    .arena = arena_state,
                    .output = .{ .note = .{
                        .level = map_notice_level(n.level),
                        .text = copy,
                    } },
                });
                emitted = true;
            },
            .auth_required => |auth| {
                if (auth.url.len > 0) {
                    self.arm_auth_wait_locked();
                    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                    errdefer arena_state.deinit();
                    const a = arena_state.allocator();
                    const msg = try std.fmt.allocPrint(
                        a,
                        "{s}: sign in with Google in the browser: {s}",
                        .{ self.desc.product, auth.url },
                    );
                    try self.outputs.append(self.gpa, .{
                        .arena = arena_state,
                        .output = .{ .note = .{
                            .level = .info,
                            .text = msg,
                        } },
                    });
                    emitted = true;
                } else if (auth.waiting) {
                    self.arm_auth_wait_locked();
                } else {
                    self.disarm_auth_wait_locked();
                    try self.session.reset_after_auth_stop();
                    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                    errdefer arena_state.deinit();
                    const a = arena_state.allocator();
                    const hint = if (auth.hint.len > 0) auth.hint else self.desc.login_hint;
                    const msg = try std.fmt.allocPrint(
                        a,
                        "{s}: {s}",
                        .{ self.desc.product, hint },
                    );
                    self.turn_active = false;
                    self.turn_terminal_emitted = true;
                    self.runner_message_open = false;
                    try self.outputs.append(self.gpa, .{
                        .arena = arena_state,
                        .output = .{ .failure = .{ .text = msg } },
                    });
                    emitted = true;
                }
            },
            .limit => |lim| {
                // Spec 3.8 #4: rate-limit / rejected quota stops the turn with product text
                // (no retry and no account switch). Warnings surface as notice without stopping;
                // normal allowed events stay silent (matches src/agent/claude.odin).
                switch (lim.status) {
                    .rejected => {
                        const msg = if (lim.text.len > 0)
                            lim.text
                        else
                            "Rate limit reached";
                        try self.push_failure_locked(msg);
                        emitted = true;
                    },
                    .allowed => {},
                    .allowed_warning, .other => {
                        if (lim.text.len > 0) {
                            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                            errdefer arena_state.deinit();
                            const copy = try arena_state.allocator().dupe(u8, lim.text);
                            try self.outputs.append(self.gpa, .{
                                .arena = arena_state,
                                .output = .{ .note = .{
                                    .level = .warning,
                                    .text = copy,
                                } },
                            });
                            emitted = true;
                        }
                    },
                }
            },
            .agent_end => {},
            .agent_settled => |s| {
                self.disarm_auth_wait_locked();
                if (self.pending_call.has_recordable_data()) {
                    if (self.pending_call.stop == null) {
                        self.pending_call.stop = map_turn_stop(s.stop, s.aborted);
                    }
                    self.pending_call.end_ns = self.clock.monotonic_ns();
                    try self.flush_pending_call_locked();
                } else {
                    self.pending_call.reset(self.gpa);
                }
                try self.flush_skills_locked();
                self.turn_active = false;
                self.runner_message_open = false;
                self.stats_snapshot.streaming = false;
                if (self.recorded_in_turn_calls == 0) {
                    try self.queue_stats_delta_locked(self.session.stats);
                }
                if (!self.turn_terminal_emitted) {
                    if (self.config.product == .antigravity and
                        !s.aborted and
                        s.stop != .@"error")
                    {
                        const maybe_dir = session_folder(
                            self.gpa,
                            self.desc,
                            &self.config,
                        ) catch null;
                        defer if (maybe_dir) |d| self.gpa.free(d);
                        if (maybe_dir) |session_dir| {
                            const sid = self.session.get_state().session_id;
                            switch (verify_agy_turn_completion(
                                self.gpa,
                                session_dir,
                                sid,
                                self.config.isolated_storage,
                            )) {
                                .verified_final, .unavailable => {},
                                .silent_abort => |reason| {
                                    if (reason == .media_budget_exceeded) {
                                        try self.session.reset_for_fresh_conversation();
                                    }
                                    var msg_buf: [160]u8 = undefined;
                                    const msg = std.fmt.bufPrint(
                                        &msg_buf,
                                        "Antigravity turn ended silently ({s})",
                                        .{agy_abort_reason_label(reason)},
                                    ) catch "Antigravity turn ended silently";
                                    if (reason == .transport_error and
                                        self.turn_saw_output and
                                        !self.transport_continued and
                                        !self.stop_flag.load(.acquire))
                                    {
                                        try self.continue_after_drop_locked();
                                        emitted = true;
                                        continue;
                                    }
                                    if (!self.turn_saw_output) {
                                        try self.push_failure_locked(msg);
                                        emitted = true;
                                        continue;
                                    }
                                    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                                    errdefer arena_state.deinit();
                                    const copy = try arena_state.allocator().dupe(u8, msg);
                                    try self.outputs.append(self.gpa, .{
                                        .arena = arena_state,
                                        .output = .{ .note = .{
                                            .level = .warning,
                                            .text = copy,
                                        } },
                                    });
                                },
                            }
                        }
                    }
                    self.turn_terminal_emitted = true;
                    if (!s.aborted and !self.turn_usage_reported) {
                        self.turn_usage_reported = true;
                        self.stats_snapshot.reported += 1;
                    }
                    if (s.aborted) {
                        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
                        errdefer arena_state.deinit();
                        const a = arena_state.allocator();
                        const copy = try a.dupe(u8, "the turn was interrupted");
                        try self.outputs.append(self.gpa, .{
                            .arena = arena_state,
                            .output = .{ .ended = copy },
                        });
                    } else {
                        try self.push_simple_output_locked(.done);
                    }
                    emitted = true;
                }
            },
        }
    }
    return emitted;
}
/// Asks the same session to go on after a dropped connection cut a turn that had output. One time
/// per prompt: a second drop ends the turn with the warning.
fn continue_after_drop_locked(self: *BackendDriver) Allocator.Error!void {
    self.transport_continued = true;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer arena_state.deinit();
    const note = try arena_state.allocator().dupe(u8, TRANSPORT_CONTINUE_NOTE);
    var blocks_arena: std.heap.ArenaAllocator = .init(self.gpa);
    defer blocks_arena.deinit();
    const blocks = try input_to_blocks(blocks_arena.allocator(), .{
        .text = prompt_texts.get(.system, .transport_continue),
    });
    try self.outputs.ensureUnusedCapacity(self.gpa, 1);
    self.prompt_seq += 1;
    var id_buf: [32]u8 = undefined;
    const pid = std.fmt.bufPrint(&id_buf, "p-{d}", .{self.prompt_seq}) catch "p";
    try self.session.prompt(pid, blocks);
    self.turn_active = true;
    self.outputs.appendAssumeCapacity(.{
        .arena = arena_state,
        .output = .{ .note = .{ .level = .warning, .text = note } },
    });
}
fn valid_reported_cost(cost: f64) ?f64 {
    if (std.math.isFinite(cost) and cost > 0) return cost;
    return null;
}

fn strip_any_provider(raw: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.findScalarLast(u8, trimmed, '/')) |slash| {
        const tail = std.mem.trim(u8, trimmed[slash + 1 ..], " \t\r\n");
        if (tail.len > 0) return tail;
    }
    return trimmed;
}

fn resolve_usage_model_locked(self: *const BackendDriver, event_model: []const u8) []const u8 {
    const raw = if (event_model.len > 0)
        event_model
    else if (self.stats_model_buf.items.len > 0)
        self.stats_model_buf.items
    else if (self.selected_model.items.len > 0)
        self.selected_model.items
    else if (self.initialized and self.session.model.len > 0)
        self.session.model
    else
        self.config.default_model;
    return strip_any_provider(raw);
}

fn queue_usage_locked(
    self: *BackendDriver,
    event_model: []const u8,
    tokens: prices.Tokens,
    reasoning_tokens: u64,
    reported_cost_usd: ?f64,
) Allocator.Error!void {
    const bare_model = self.resolve_usage_model_locked(event_model);
    const model_copy = try self.gpa.dupe(u8, bare_model);
    errdefer self.gpa.free(model_copy);
    self.usage_call_seq += 1;
    try self.pending_usage.append(self.gpa, .{
        .ts_ms = self.clock.wall_ms(),
        .model = model_copy,
        .tokens = tokens,
        .reasoning_tokens = reasoning_tokens,
        .reported_cost_usd = reported_cost_usd,
        .turn_seq = self.usage_turn_seq,
        .call_seq = self.usage_call_seq,
    });
}

fn queue_stats_delta_locked(self: *BackendDriver, s: Session.Stats) Allocator.Error!void {
    const rem_input = s.input -| self.recorded_input;
    const rem_output = s.output -| self.recorded_output;
    const rem_cache_read = s.cache_read -| self.recorded_cache_read;
    const rem_cache_write = s.cache_write -| self.recorded_cache_write;
    const rem_thought = s.thought -| self.recorded_thought;
    if (rem_input == 0 and rem_output == 0 and rem_cache_read == 0 and
        rem_cache_write == 0 and rem_thought == 0)
    {
        return;
    }
    const rem_cost: ?f64 = if (std.math.isFinite(s.cost) and s.cost > self.recorded_cost)
        s.cost - self.recorded_cost
    else
        null;
    try self.queue_usage_locked(
        s.model,
        .{
            .input = rem_input,
            .output = rem_output,
            .cache_read = rem_cache_read,
            .cache_write = rem_cache_write,
        },
        rem_thought,
        rem_cost,
    );
    self.recorded_input += rem_input;
    self.recorded_output += rem_output;
    self.recorded_cache_read += rem_cache_read;
    self.recorded_cache_write += rem_cache_write;
    self.recorded_thought += rem_thought;
    if (rem_cost) |c| self.recorded_cost += c;
    self.turn_usage_reported = true;
}

/// Drains queued usage items and runs `usage_recorder.record` and `pricer.cost` OUTSIDE `mu`
/// (both may touch `ymir.db`), then folds the cost accounting deltas back into `stats_snapshot`.
fn flush_pending_usage(self: *BackendDriver) void {
    var batch: std.ArrayList(PendingUsage) = .empty;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.pending_usage.items.len == 0) return;
        batch = self.pending_usage;
        self.pending_usage = .empty;
        self.usage_flush_in_flight += 1;
    }
    defer {
        for (batch.items) |*item| item.deinit(self.gpa);
        batch.deinit(self.gpa);
    }

    var add_cost: f64 = 0;
    var add_estimated: f64 = 0;
    var add_cost_estimate: f64 = 0;
    var add_reported: i64 = 0;
    var add_estimates: i64 = 0;
    var add_cost_estimates: i64 = 0;
    var add_unknown: i64 = 0;

    for (batch.items) |item| {
        const model = item.model;
        if (self.config.usage_recorder.record_fn != null and model.len > 0) {
            var dedupe_buf: [384]u8 = undefined;
            const id_max: usize = wire_ids.SESSION_ID_BYTES_MAX;
            const sess = self.config.session_id;
            const run = self.config.usage_run_id;
            const session_part = sess[0..@min(sess.len, id_max)];
            const run_part = run[0..@min(run.len, id_max)];
            const dedupe_key: ?[]const u8 = std.fmt.bufPrint(
                &dedupe_buf,
                "{s}:{s}:{x:0>16}:{d}:{d}:conversation",
                .{
                    session_part,
                    run_part,
                    self.usage_nonce,
                    item.turn_seq,
                    item.call_seq,
                },
            ) catch null;
            self.config.usage_recorder.record(.{
                .ts_ms = item.ts_ms,
                .provider = self.desc.id,
                .model = model,
                .kind = .conversation,
                .tokens = item.tokens,
                .reasoning_tokens = item.reasoning_tokens,
                .reported_cost_usd = item.reported_cost_usd,
                .dedupe_key = dedupe_key,
            });
        }
        const estimate: ?f64 = if (model.len > 0)
            self.config.pricer.cost(self.desc.id, model, item.tokens)
        else
            null;
        if (estimate) |est| {
            add_cost_estimate += est;
            add_cost_estimates += 1;
        }
        if (item.reported_cost_usd) |rep| {
            add_cost += rep;
            add_reported += 1;
        } else if (estimate) |est| {
            add_estimated += est;
            add_estimates += 1;
        } else {
            add_unknown += 1;
        }
    }

    var should_wake = false;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.stats_snapshot.cost += add_cost;
        self.stats_snapshot.estimated += add_estimated;
        self.stats_snapshot.cost_estimate += add_cost_estimate;
        self.stats_snapshot.reported += add_reported;
        self.stats_snapshot.estimates += add_estimates;
        self.stats_snapshot.cost_estimates += add_cost_estimates;
        self.stats_snapshot.unknown += add_unknown;
        self.usage_flush_in_flight -= 1;
        if (self.usage_flush_in_flight == 0) {
            self.usage_flush_cond.broadcast(self.io);
            should_wake = self.outputs.items.len > 0 or !self.turn_active;
        }
    }
    if (should_wake) self.notify_wake();
}

fn push_simple_output_locked(self: *BackendDriver, out: Output) Allocator.Error!void {
    try self.outputs.append(self.gpa, .{
        .arena = .init(self.gpa),
        .output = out,
    });
}

fn push_failure_locked(self: *BackendDriver, text: []const u8) Allocator.Error!void {
    if (self.turn_terminal_emitted) return;
    self.turn_active = false;
    self.runner_message_open = false;
    self.turn_terminal_emitted = true;
    self.stats_snapshot.streaming = false;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer arena_state.deinit();
    const copy = try arena_state.allocator().dupe(u8, text);
    try self.outputs.append(self.gpa, .{
        .arena = arena_state,
        .output = .{ .failure = .{ .text = copy } },
    });
}

fn push_warning_locked(self: *BackendDriver, text: []const u8) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer arena_state.deinit();
    const copy = try arena_state.allocator().dupe(u8, text);
    try self.outputs.append(self.gpa, .{
        .arena = arena_state,
        .output = .{ .warning = copy },
    });
}

fn notify_wake(self: *BackendDriver) void {
    self.mu.lockUncancelable(self.io);
    const wake = self.wake;
    self.mu.unlock(self.io);
    wake.call();
}

// ---------------------------------------------------------------------------
// L2 McpServer integration & Ymir Policy ApprovalWait
// ---------------------------------------------------------------------------

fn effective_context_window(self: *BackendDriver) u64 {
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (self.stats_snapshot.context_window > 0) {
        return @intCast(self.stats_snapshot.context_window);
    }
    return self.desc.window_default;
}

/// The budget policy that `YMIR_BUDGET_POLICY` names in `runner_env` (`KEY=value` entries);
/// `.tier` when it is not set or names no policy.
fn budget_policy_of(runner_env: []const []const u8) codemode_module.BudgetPolicy {
    const key = codemode_module.context_budget.POLICY_ENV ++ "=";
    for (runner_env) |entry| {
        if (!std.mem.startsWith(u8, entry, key)) continue;
        return codemode_module.context_budget.parse_policy(entry[key.len..]) orelse .tier;
    }
    return .tier;
}

/// The inputs of the codemode inline budget: the window, the fold trigger, the context used,
/// the transport ceiling, and the policy.
fn budget_inputs(self: *BackendDriver) codemode_module.BudgetInputs {
    const window = self.effective_context_window();
    self.mu.lockUncancelable(self.io);
    const used = self.stats_snapshot.context_tokens;
    self.mu.unlock(self.io);
    return .{
        .context_window = window,
        .fold_at = self.config.fold_at_tokens,
        .ctx_tokens = if (used) |tokens| @intCast(@max(tokens, 0)) else 0,
        .transport_max = self.desc.mcp_max_response_bytes,
        .policy = self.budget_policy,
    };
}

fn resolve_max_response_bytes_cb(
    ctx: ?*anyopaque,
    kind: codemode_module.PayloadKind,
) u32 {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx.?));
    if (self.desc.mcp_max_response_bytes == 0) return 0;
    var inputs = self.budget_inputs();
    // The response cap clamps to the transport below; the table stays unclamped here.
    inputs.transport_max = 0;
    const budget = codemode_module.ContextBudget.for_budget(inputs);
    return budget.clamped_mcp_response_bytes(kind, self.desc.mcp_max_response_bytes);
}

fn mcp_config(self: *BackendDriver) McpServer.Config {
    return .{
        .codemode_description = products.effective_mcp_description(
            self.desc,
            self.config.codemode_description,
        ),
        .codemode_schema = self.config.codemode_schema,
        .call_filters = self.desc.call_filters,
        .ctx = self,
        .current_call_id = current_call_id_cb,
        .run_codemode = run_codemode_cb,
        .on_result = on_mcp_result_cb,
        .on_truncated = on_mcp_truncated_cb,
        .post_call_envelope = post_call_envelope_cb,
        .resolve_max_response_bytes = if (self.desc.mcp_max_response_bytes > 0)
            resolve_max_response_bytes_cb
        else
            null,
        .spill_dir = self.spill_dir_buf.items,
        .enable_http = (self.config.product == .antigravity),
        .read_only_tool = if (self.config.codemode_tool) |tool| !tool.can_edit() else false,
    };
}

fn on_mcp_truncated_cb(ctx: ?*anyopaque) void {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx.?));
    if (self.config.codemode_tool) |tool| tool.invalidate_latest_read_dedup();
}

fn current_call_id_cb(ctx: ?*anyopaque, buf: []u8) []const u8 {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx.?));
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (!self.initialized) return "";
    const active = self.session.active_codemode_call_id();
    const n = @min(active.len, buf.len);
    @memcpy(buf[0..n], active[0..n]);
    return buf[0..n];
}

fn approval_wait(self: *BackendDriver) agent_module.ApprovalWait {
    return .{
        .context = self,
        .wait = wait_approval_cb,
    };
}

fn wait_approval_cb(
    ctx: *anyopaque,
    approval: agent_module.Approval,
) Allocator.Error!agent_module.ApprovalWait.Outcome {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx));
    if (self.stop_flag.load(.acquire)) return .stopped;

    self.mu.lockUncancelable(self.io);
    if (self.stop_flag.load(.acquire)) {
        self.mu.unlock(self.io);
        return .stopped;
    }

    const nonce: agent_module.ApprovalNonce = @fromBackingInt(@intCast(self.next_approval_nonce));
    self.next_approval_nonce += 1;

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer {
        arena_state.deinit();
        self.mu.unlock(self.io);
    }
    const a = arena_state.allocator();
    const owned_approval: agent_module.Approval = .{
        .call_id = try a.dupe(u8, approval.call_id),
        .tool = try a.dupe(u8, approval.tool),
        .what = try a.dupe(u8, approval.what),
        .policy = try a.dupe(u8, approval.policy),
        .audit_id = approval.audit_id,
        .nonce = nonce,
        .asked = try a.dupe(u8, approval.asked),
        .refused = try a.dupe(u8, approval.refused),
    };
    try self.outputs.append(self.gpa, .{
        .arena = arena_state,
        .output = .{ .approval = owned_approval },
    });
    self.pending_approval = .{ .nonce = nonce };
    const wake = self.wake;
    self.mu.unlock(self.io);

    // Wake runner so it opens the single Ymir policy approval card.
    wake.call();

    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    while (self.pending_approval) |pending| {
        if (pending.decided or self.stop_flag.load(.acquire)) break;
        self.approval_cond.waitUncancelable(self.io, &self.mu);
    }
    const outcome: agent_module.ApprovalWait.Outcome = if (self.stop_flag.load(.acquire))
        .stopped
    else if (self.pending_approval) |pending|
        pending.outcome
    else
        .deny;
    self.pending_approval = null;
    return outcome;
}

fn run_codemode_cb(
    ctx: ?*anyopaque,
    gpa: Allocator,
    parent_call_id: []const u8,
    args_json: []const u8,
    abort: *const std.atomic.Value(bool),
) Allocator.Error!McpServer.CallResult {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx.?));
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.mcp_calls_in_flight += 1;
        if (self.initialized) self.session.set_mcp_tool_in_flight(true);
    }
    defer {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.mcp_calls_in_flight > 0) self.mcp_calls_in_flight -= 1;
        if (self.initialized) {
            self.session.set_mcp_tool_in_flight(self.mcp_calls_in_flight > 0);
        }
    }
    if (self.config.test_codemode_run) |hook| {
        return hook(
            self.config.test_codemode_ctx,
            gpa,
            parent_call_id,
            args_json,
            self.approval_wait(),
            abort,
        );
    }
    const tool = self.config.codemode_tool orelse {
        return .{
            .text = try gpa.dupe(u8, "codemode tool is not attached"),
            .is_error = true,
        };
    };

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const budget_guard = codemode_module.CallBudgetGuard.enter(self.desc.mcp_call_budget_ms);
    defer budget_guard.exit();
    const img_budget_guard = codemode_module.ImageBudgetGuard.enter(self.desc.mcp_max_image_bytes);
    defer img_budget_guard.exit();
    const window_guard = codemode_module.WindowGuard.enter_with_budget(self.budget_inputs());
    defer window_guard.exit();
    const res = tool.tools().run(arena_state.allocator(), .{
        .id = if (parent_call_id.len > 0) parent_call_id else "codemode",
        .name = codemode_tool_module.NAME,
        .args_json = args_json,
        .approval = self.approval_wait(),
    }, abort);
    // The details carry the script's patches; the native agent masks them the same way.
    const arena = arena_state.allocator();
    const masked_details = if (res.details.len > 0)
        (try secret_mask.mask_json(arena, res.details, tool.secrets)).text
    else
        "";
    if (masked_details.len > 0 or res.ops.len > 0 or res.ops_dropped > 0 or
        res.nested.len > 0 or res.refused)
    {
        try self.keep_codemode_meta(parent_call_id, .{
            .details = masked_details,
            .ops = res.ops,
            .ops_dropped = res.ops_dropped,
            .script_calls = @intCast(@min(res.nested.len, std.math.maxInt(u32))),
            .refused = res.refused,
        });
    }
    if (!res.refused and res.ops.len > 0) {
        self.record_codemode_read_streak(res.ops);
    }
    const owned_text = try gpa.dupe(u8, res.text);
    errdefer gpa.free(owned_text);
    var owned_images: []McpServer.OwnedImage = &.{};
    if (res.images.len > 0) {
        const list = try gpa.alloc(McpServer.OwnedImage, res.images.len);
        var built: usize = 0;
        errdefer {
            for (list[0..built]) |*img| img.deinit(gpa);
            gpa.free(list);
        }
        for (res.images, list) |src, *dst| {
            const mt = try gpa.dupe(u8, src.media_type);
            errdefer gpa.free(mt);
            const data = try gpa.dupe(u8, src.data);
            errdefer gpa.free(data);
            const lbl: []u8 = if (src.label.len > 0) try gpa.dupe(u8, src.label) else &.{};
            dst.* = .{ .media_type = mt, .data = data, .label = lbl };
            built += 1;
        }
        owned_images = list;
    }
    return .{
        .text = owned_text,
        .is_error = res.is_error,
        .payload_kind = codemode_module.context_budget.classify_ops(res.ops),
        .images = owned_images,
    };
}

const CodemodeMetaInput = struct {
    details: []const u8 = "",
    ops: []const types.NestedOp = &.{},
    ops_dropped: u32 = 0,
    script_calls: u32 = 0,
    refused: bool = false,
};

/// Keeps codemode result metadata until the tool end of `call_id`.
fn keep_codemode_meta(
    self: *BackendDriver,
    call_id: []const u8,
    input: CodemodeMetaInput,
) Allocator.Error!void {
    if (call_id.len == 0) return;
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (self.take_codemode_meta_locked(call_id)) |old_val| {
        var old = old_val;
        old.deinit(self.gpa);
    }
    // At the limit the tool end has no metadata: the item shows no patch, as before.
    if (self.codemode_details.count() >= CODEMODE_DETAILS_MAX) return;
    const key = try self.gpa.dupe(u8, call_id);
    errdefer self.gpa.free(key);
    const details: []u8 = if (input.details.len > 0)
        try self.gpa.dupe(u8, input.details)
    else
        &.{};
    errdefer if (details.len > 0) self.gpa.free(details);
    const ops: []types.NestedOp = if (input.ops.len > 0)
        try self.gpa.dupe(types.NestedOp, input.ops)
    else
        &.{};
    errdefer if (ops.len > 0) self.gpa.free(ops);
    try self.codemode_details.put(self.gpa, key, .{
        .details = details,
        .ops = ops,
        .ops_dropped = input.ops_dropped,
        .script_calls = input.script_calls,
        .refused = input.refused,
    });
}

/// The kept metadata of `call_id`, now owned by the caller; null: none.
fn take_codemode_meta_locked(self: *BackendDriver, call_id: []const u8) ?CodemodeMeta {
    const entry = self.codemode_details.fetchRemove(call_id) orelse return null;
    self.gpa.free(entry.key);
    return entry.value;
}

fn clear_codemode_details_locked(self: *BackendDriver) void {
    var entries = self.codemode_details.iterator();
    while (entries.next()) |entry| {
        self.gpa.free(entry.key_ptr.*);
        entry.value_ptr.deinit(self.gpa);
    }
    self.codemode_details.clearRetainingCapacity();
}

const MAX_PIGGYBACK_ENVELOPE_BYTES: usize = 1_500;

fn post_call_envelope_cb(
    ctx: ?*anyopaque,
    arena: Allocator,
) Allocator.Error![]const u8 {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx.?));
    var queued: []Session.PiggybackSteer = &.{};
    var sources: ?notes_module.Sources = null;
    var streak_nudge: u32 = 0;
    {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.initialized) return "";
        queued = try self.session.take_queued_steers_for_piggyback(arena);
        sources = self.config.notes;
        streak_nudge = self.pending_read_streak_nudge;
        self.pending_read_streak_nudge = 0;
    }

    var pushed_steers: []const []const u8 = &.{};
    var pushed_mail: []const []const u8 = &.{};
    var status_text: []const u8 = "";
    if (sources) |src| {
        pushed_steers = try src.vtable.take_steers(src.context, arena);
        pushed_mail = try src.vtable.take_mail(src.context, arena);
        status_text = std.mem.trim(
            u8,
            try src.vtable.status(src.context, arena),
            " \t\r\n",
        );
    }

    if (queued.len == 0 and pushed_steers.len == 0 and
        pushed_mail.len == 0 and status_text.len == 0 and streak_nudge == 0)
    {
        return "";
    }

    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "\n---\n");
    for (queued) |st| {
        try append_envelope_line(arena, &buf, "[ymir mail] ", st.text);
    }
    for (pushed_steers) |msg| {
        try append_envelope_line(arena, &buf, "[ymir mail] ", msg);
    }
    for (pushed_mail) |msg| {
        try append_envelope_line(arena, &buf, "[ymir mail] ", msg);
    }
    if (status_text.len > 0) {
        try append_envelope_line(arena, &buf, "[ymir status] ", status_text);
    }
    if (streak_nudge > 0) {
        const nudge_text = try prompt_guides.read_streak(arena, "", streak_nudge);
        try append_envelope_line(arena, &buf, prompt_guides.PREFIX, nudge_text);
    }
    if (buf.items.len <= 5) return "";
    if (pushed_steers.len > 0 or pushed_mail.len > 0 or status_text.len > 0) {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.initialized) {
            try self.session.record_piggyback_note(buf.items);
        }
    }
    return buf.items;
}

fn can_edit(self: *const BackendDriver) bool {
    if (self.config.codemode_tool) |tool| {
        if (!tool.can_edit()) return false;
    }
    if (@import("../agent/prompt.zig").reads_only(self.config.system_prompt)) return false;
    return true;
}

fn record_codemode_read_streak(self: *BackendDriver, ops: []const NestedOp) void {
    const editable = self.can_edit();
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (!editable) {
        self.read_only_streak = 0;
        self.pending_read_streak_nudge = 0;
        return;
    }
    for (ops) |op| {
        if (op.tool.breaks_read_streak()) {
            self.read_only_streak = 0;
            self.pending_read_streak_nudge = 0;
            return;
        }
    }
    self.read_only_streak +|= 1;
    if (prompt_guides.read_streak_milestone(self.read_only_streak)) {
        self.pending_read_streak_nudge = self.read_only_streak;
    }
}

fn append_envelope_line(
    arena: Allocator,
    buf: *std.ArrayList(u8),
    prefix: []const u8,
    raw: []const u8,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    if (buf.items.len >= MAX_PIGGYBACK_ENVELOPE_BYTES) return;
    const use_prefix = !std.mem.startsWith(u8, trimmed, "[ymir ");
    const needed = (if (use_prefix) prefix.len else 0) + trimmed.len + 1;
    const avail = MAX_PIGGYBACK_ENVELOPE_BYTES - buf.items.len;
    if (needed <= avail) {
        if (use_prefix) try buf.appendSlice(arena, prefix);
        try buf.appendSlice(arena, trimmed);
        try buf.append(arena, '\n');
        return;
    }
    if (avail > (if (use_prefix) prefix.len else 0) + 4) {
        if (use_prefix) try buf.appendSlice(arena, prefix);
        const body_cap = MAX_PIGGYBACK_ENVELOPE_BYTES - buf.items.len - 4;
        try buf.appendSlice(arena, trimmed[0..@min(trimmed.len, body_cap)]);
        try buf.appendSlice(arena, "...\n");
    }
}

fn on_mcp_result_cb(
    ctx: ?*anyopaque,
    call_id: []const u8,
    text: []const u8,
    is_error: bool,
) void {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx.?));
    self.mu.lockUncancelable(self.io);
    defer self.mu.unlock(self.io);
    if (!self.initialized) return;
    self.session.on_mcp_result(call_id, text, is_error) catch |err| {
        std.log.warn("backend_driver: on_mcp_result failed: {t}", .{err});
    };
}

// ---------------------------------------------------------------------------
// L1 Background child loop (real subprocess mode)
// ---------------------------------------------------------------------------

fn real_child_ops(self: *BackendDriver) Session.ChildOps {
    return .{
        .ctx = self,
        .start_fn = child_start_cb,
        .write_line_fn = child_write_line_cb,
        .stop_fn = child_stop_cb,
        .arm_cancel_timer_fn = child_arm_cancel_cb,
        .cancel_timer_fn = child_disarm_cancel_cb,
    };
}

fn push_child_action_locked(self: *BackendDriver, action: ChildAction) Allocator.Error!void {
    try self.child_actions.append(self.gpa, action);
    if (self.child_loop) |lp| lp.post(ACTION_WAKE_TOKEN) catch |err| {
        std.log.warn("backend_driver: child loop wake failed: {t}", .{err});
    };
}

fn make_env_map(
    self: *BackendDriver,
    arena: Allocator,
) Allocator.Error!std.process.Environ.Map {
    var env_map: std.process.Environ.Map = .init(arena);
    for (self.config.runner_env) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (eq == 0) continue;
        try env_map.put(entry[0..eq], entry[eq + 1 ..]);
    }
    if (self.config.home.len > 0) try env_map.put("HOME", self.config.home);
    if (self.config.path_env.len > 0) try env_map.put("PATH", self.config.path_env);
    return env_map;
}

fn child_start_cb(
    ctx: *anyopaque,
    opts: Session.ChildStartOptions,
) Session.ChildStartResult {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx));
    // Verify binary discovery up front so missing/too-old products fail with exact L0 text.
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    var env_map = self.make_env_map(arena_state.allocator()) catch {
        return .{ .failed = "out of memory preparing backend environment" };
    };
    const fallback_guard = guard_module.detect(
        arena_state.allocator(),
        self.io,
        guard_module.Kind.native(),
    );
    const found = self.discovery.discover(
        self.io,
        self.clock,
        self.config.sandbox_guard orelse &fallback_guard,
        .full,
        self.desc,
        &env_map,
        self.config.path_override,
    ) catch {
        return .{ .failed = "out of memory probing backend executable" };
    };
    if (!found.is_offered()) {
        return .{ .failed = found.error_message() orelse "backend executable not found" };
    }
    const resume_dup: []u8 = if (opts.@"resume".len > 0)
        self.gpa.dupe(u8, opts.@"resume") catch return .{ .failed = "out of memory" }
    else
        &.{};
    const model_dup: []u8 = if (opts.model.len > 0)
        self.gpa.dupe(u8, opts.model) catch {
            if (resume_dup.len > 0) self.gpa.free(resume_dup);
            return .{ .failed = "out of memory" };
        }
    else
        &.{};
    const effort_dup: []u8 = if (opts.effort.len > 0)
        self.gpa.dupe(u8, opts.effort) catch {
            if (resume_dup.len > 0) self.gpa.free(resume_dup);
            if (model_dup.len > 0) self.gpa.free(model_dup);
            return .{ .failed = "out of memory" };
        }
    else
        &.{};

    self.push_child_action_locked(.{ .start = .{
        .@"resume" = resume_dup,
        .model = model_dup,
        .effort = effort_dup,
        .fresh_session = opts.fresh_session,
    } }) catch {
        if (resume_dup.len > 0) self.gpa.free(resume_dup);
        if (model_dup.len > 0) self.gpa.free(model_dup);
        if (effort_dup.len > 0) self.gpa.free(effort_dup);
        return .{ .failed = "out of memory queuing backend start" };
    };
    return .ok;
}

fn child_write_line_cb(ctx: *anyopaque, line: []const u8) bool {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx));
    const dup = self.gpa.dupe(u8, line) catch return false;
    self.push_child_action_locked(.{ .write_line = dup }) catch {
        self.gpa.free(dup);
        return false;
    };
    return true;
}

fn child_stop_cb(ctx: *anyopaque) void {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx));
    self.push_child_action_locked(.stop) catch |err| {
        std.log.warn("backend_driver: queue stop failed: {t}", .{err});
    };
}

fn child_arm_cancel_cb(ctx: *anyopaque, timeout_ms: u64) void {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx));
    self.push_child_action_locked(.{ .arm_cancel_timer = timeout_ms }) catch |err| {
        std.log.warn("backend_driver: queue cancel timer failed: {t}", .{err});
    };
}

fn child_disarm_cancel_cb(ctx: *anyopaque) void {
    const self: *BackendDriver = @ptrCast(@alignCast(ctx));
    self.push_child_action_locked(.disarm_cancel_timer) catch |err| {
        std.log.warn("backend_driver: queue disarm timer failed: {t}", .{err});
    };
}

fn arm_auth_wait_locked(self: *BackendDriver) void {
    if (self.auth_wait_deadline_ns != null) return;
    const wait_ms = self.config.auth_wait_ms;
    const delay_ns = wait_ms *| std.time.ns_per_ms;
    self.auth_wait_deadline_ns = self.clock.monotonic_ns() +| delay_ns;
    if (self.child_loop != null) {
        self.push_child_action_locked(.{ .arm_auth_wait_timer = wait_ms }) catch |err| {
            std.log.warn("backend_driver: queue auth timer failed: {t}", .{err});
        };
    }
}

fn disarm_auth_wait_locked(self: *BackendDriver) void {
    if (self.auth_wait_deadline_ns == null) return;
    self.auth_wait_deadline_ns = null;
    if (self.child_loop != null) {
        self.push_child_action_locked(.disarm_auth_wait_timer) catch |err| {
            std.log.warn("backend_driver: queue auth disarm failed: {t}", .{err});
        };
    }
}

fn expire_auth_wait_locked(self: *BackendDriver) Allocator.Error!bool {
    const deadline = self.auth_wait_deadline_ns orelse return false;
    if (self.clock.monotonic_ns() < deadline) return false;
    self.disarm_auth_wait_locked();
    if (self.initialized) {
        try self.session.reset_after_auth_stop();
    }
    if (!self.turn_active) return false;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    errdefer arena_state.deinit();
    const a = arena_state.allocator();
    const msg = try std.fmt.allocPrint(
        a,
        "{s}: the sign-in was not finished in the browser; {s}",
        .{ self.desc.product, self.desc.login_hint },
    );
    self.turn_active = false;
    self.turn_terminal_emitted = true;
    self.runner_message_open = false;
    try self.outputs.append(self.gpa, .{
        .arena = arena_state,
        .output = .{ .failure = .{ .text = msg } },
    });
    return true;
}

fn start_child_thread(self: *BackendDriver) Allocator.Error!void {
    if (self.child_thread != null) return;
    self.child_shutdown = false;
    self.child_thread = std.Thread.spawn(.{}, child_thread_main, .{self}) catch {
        return error.OutOfMemory;
    };
}

const ChildThreadState = struct {
    driver: *BackendDriver,
    loop: *Loop,
    child: BackendChild = undefined,
    child_live: bool = false,
    saw_stderr: bool = false,
    cancel_timer: ?Loop.TimerId = null,
    auth_wait_timer: ?Loop.TimerId = null,
    handshake_lock: ?FileLock = null,
    handshake_lock_deadline_ns: u64 = 0,
    mcp_clients_at_launch: u32 = 0,

    fn callbacks(self: *ChildThreadState) BackendChild.Callbacks {
        return .{
            .ctx = self,
            .on_line = on_line_cb,
            .on_err_line = on_err_line_cb,
            .on_exit = on_exit_cb,
        };
    }

    fn release_handshake_lock(self: *ChildThreadState) void {
        if (self.handshake_lock) |*lock| {
            lock.release(self.driver.io);
            self.handshake_lock = null;
            self.handshake_lock_deadline_ns = 0;
        }
    }

    fn release_handshake_lock_if_done(self: *ChildThreadState) void {
        if (self.handshake_lock == null) return;
        const expired = self.handshake_lock_deadline_ns != 0 and
            self.driver.clock.monotonic_ns() >= self.handshake_lock_deadline_ns;
        if (expired) {
            self.release_handshake_lock();
            return;
        }
        if (self.driver.handshake_in_progress()) return;
        if (self.driver.config.product == .antigravity and
            self.driver.session_ready_for_mcp_gate())
        {
            if (self.driver.mcp) |*srv| {
                if (srv.initialized_clients() <= self.mcp_clients_at_launch) return;
            }
        }
        self.release_handshake_lock();
    }

    fn on_line_cb(ctx: ?*anyopaque, line: []const u8) void {
        const st: *ChildThreadState = @ptrCast(@alignCast(ctx.?));
        st.driver.feed_line(line) catch |err| {
            std.log.warn("backend_driver: feed_line failed: {t}", .{err});
        };
        st.release_handshake_lock_if_done();
    }

    fn on_err_line_cb(ctx: ?*anyopaque, line: []const u8) void {
        const st: *ChildThreadState = @ptrCast(@alignCast(ctx.?));
        if (std.mem.trim(u8, line, " \t\r\n").len > 0) st.saw_stderr = true;
        st.driver.feed_stderr_line(line) catch |err| {
            std.log.warn("backend_driver: feed_stderr_line failed: {t}", .{err});
        };
        st.release_handshake_lock_if_done();
    }

    fn on_exit_cb(ctx: ?*anyopaque, info: BackendChild.ExitInfo) void {
        const st: *ChildThreadState = @ptrCast(@alignCast(ctx.?));
        var exit_info = info;
        var log_diag: ?[]u8 = null;
        defer if (log_diag) |d| st.driver.gpa.free(d);
        const no_reason = exit_info.stop_reason == null or exit_info.stop_reason.?.len == 0;
        if (st.driver.config.product == .antigravity and
            no_reason and
            !st.saw_stderr and
            st.driver.is_starting())
        {
            if (session_folder(st.driver.gpa, st.driver.desc, &st.driver.config)) |dir| {
                defer st.driver.gpa.free(dir);
                const http_token = if (st.driver.mcp) |*srv| srv.http_token() else "";
                log_diag = read_agy_log_diagnostic(
                    st.driver.gpa,
                    st.driver.io,
                    dir,
                    http_token,
                );
                if (log_diag) |diag| exit_info.stop_reason = diag;
            } else |err| {
                std.log.warn(
                    "backend_driver: antigravity session folder lookup failed: {t}",
                    .{err},
                );
            }
        }
        st.driver.feed_exit(exit_info) catch |err| {
            std.log.warn("backend_driver: feed_exit failed: {t}", .{err});
        };
        st.release_handshake_lock();
    }

    fn launch_child(
        self: *ChildThreadState,
        resume_id: []const u8,
        model: []const u8,
        effort: []const u8,
    ) void {
        self.release_handshake_lock();
        self.saw_stderr = false;
        if (self.child_live) {
            self.child.close();
            self.child.deinit();
            self.child_live = false;
        }
        var arena_state: std.heap.ArenaAllocator = .init(self.driver.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const desc = self.driver.desc;
        var env_map = self.driver.make_env_map(arena) catch return;
        const probe_guard = guard_module.detect(arena, self.driver.io, guard_module.Kind.native());
        const found = self.driver.discovery.discover(
            self.driver.io,
            self.driver.clock,
            self.driver.config.sandbox_guard orelse &probe_guard,
            .full,
            desc,
            &env_map,
            self.driver.config.path_override,
        ) catch {
            self.driver.feed_exit(.{
                .failed_start = .{ .reason = .not_found, .code = 0 },
                .stop_reason = "backend discovery failed",
            }) catch |err| {
                std.log.warn("backend_driver: feed_exit failed: {t}", .{err});
            };
            return;
        };
        const exe_path = switch (found) {
            .ready => |r| r.exe_path,
            else => {
                self.driver.feed_exit(.{
                    .failed_start = .{ .reason = .not_found, .code = 0 },
                    .stop_reason = found.error_message() orelse "backend executable not found",
                }) catch |err| {
                    std.log.warn("backend_driver: feed_exit failed: {t}", .{err});
                };
                return;
            },
        };

        const ymir_home = if (self.driver.config.ymir_home.len > 0)
            self.driver.config.ymir_home
        else
            "/tmp/ymir-backends";
        const session_dir = session_folder(arena, desc, &self.driver.config) catch return;

        const mcp_sock = if (self.driver.mcp) |*srv| srv.socket_path() else "";
        const mcp_http_url = if (self.driver.mcp) |*srv| srv.http_url() else "";
        const mcp_http_token = if (self.driver.mcp) |*srv| srv.http_token() else "";
        const system_prompt = if (self.driver.config.system_source) |source|
            source.build_fn(source.context, arena) catch return
        else
            self.driver.config.system_prompt;
        const files = products.render_files(arena, desc, .{
            .ymir_server_exe = self.driver.config.ymir_server_exe,
            .mcp_socket = mcp_sock,
            .mcp_http_url = mcp_http_url,
            .mcp_http_token = mcp_http_token,
            .system_prompt = system_prompt,
            .rules_block = self.driver.config.rules_block,
            .codemode_description = self.driver.config.codemode_description,
        }) catch return;

        const app_data_dir = if (self.driver.config.product == .antigravity and
            self.driver.config.isolated_storage)
            std.fs.path.join(arena, &.{ session_dir, "app-data" }) catch return
        else
            "";
        const values = products.build_placeholder_values(arena, desc, .{
            .folder = session_dir,
            .home = self.driver.config.home,
            .model = model,
            .effort = effort,
            .@"resume" = resume_id,
            .context_window = desc.window_default,
            .ymir_server_exe = self.driver.config.ymir_server_exe,
            .mcp_socket = mcp_sock,
            .app_data_dir = app_data_dir,
        }) catch return;
        const argv = descriptor.resolve_argv(arena, exe_path, desc, values) catch return;

        const extra_env = switch (self.driver.config.product) {
            .@"claude-code" => products.claude_extra_env(
                arena,
                self.driver.config.oauth_token,
            ) catch return,
            .antigravity => products.agy_extra_env(
                arena,
                self.driver.config.isolated_storage,
                session_dir,
            ) catch return,
            .codex => &[_]descriptor.EnvSet{},
        };
        self.mcp_clients_at_launch = if (self.driver.mcp) |*srv|
            srv.initialized_clients()
        else
            0;
        if (self.driver.config.product == .antigravity) {
            if (acquire_agy_handshake_lock(
                self.driver.io,
                arena,
                ymir_home,
                AGY_HANDSHAKE_LOCK_TIMEOUT_MS,
            )) |lock| {
                self.handshake_lock = lock;
                const timeout_ns = @as(u64, AGY_HANDSHAKE_LOCK_TIMEOUT_MS) * std.time.ns_per_ms;
                self.handshake_lock_deadline_ns = self.driver.clock.monotonic_ns() +| timeout_ns;
            } else |err| {
                std.log.warn("backend_driver: antigravity handshake lock skipped: {t}", .{err});
            }
        }

        const fallback_guard: guard_module.Guard = .{ .kind = .passthrough, .available = false };
        var err_buf: [256]u8 = undefined;
        var err_msg: []const u8 = "";
        self.child.start(
            self.driver.gpa,
            self.driver.io,
            self.loop,
            &self.driver.limiter,
            desc,
            .{
                .argv = argv,
                .cwd = self.driver.config.cwd,
                .ymir_home = ymir_home,
                .session_id = self.driver.config.session_id,
                .home = self.driver.config.home,
                .runner_env = &env_map,
                .extra_env_set = extra_env,
                .files = files,
                .bridge_exe = self.driver.config.ymir_server_exe,
                .mcp_socket = mcp_sock,
                .guard = self.driver.config.sandbox_guard orelse &fallback_guard,
                .sandbox_enabled = self.driver.config.sandbox_enabled,
                .max_children_override = self.driver.config.max_children_override,
                .callbacks = self.callbacks(),
            },
            CHILD_TOKEN_BASE,
            &err_buf,
            &err_msg,
        ) catch {
            self.release_handshake_lock();
            const reason = if (err_msg.len > 0) err_msg else "backend child failed to start";
            self.driver.feed_exit(.{
                .failed_start = .{ .reason = .not_found, .code = 0 },
                .stop_reason = reason,
            }) catch |err| {
                std.log.warn("backend_driver: feed_exit failed: {t}", .{err});
            };
            return;
        };
        self.child_live = true;
    }
};

fn child_thread_main(driver: *BackendDriver) void {
    var loop = Loop.init(driver.gpa, driver.io, driver.clock, .{}) catch return;
    defer loop.deinit();

    {
        driver.mu.lockUncancelable(driver.io);
        driver.child_loop = &loop;
        driver.mu.unlock(driver.io);
    }
    defer {
        driver.mu.lockUncancelable(driver.io);
        driver.child_loop = null;
        driver.mu.unlock(driver.io);
    }

    var st: ChildThreadState = .{ .driver = driver, .loop = &loop };
    defer {
        st.release_handshake_lock();
        if (st.cancel_timer) |tid| _ = loop.timer_cancel(tid) catch false;
        if (st.auth_wait_timer) |tid| _ = loop.timer_cancel(tid) catch false;
        if (st.child_live) {
            st.child.close();
            st.child.deinit();
        }
    }

    var events: [16]Loop.Event = undefined;
    while (true) {
        // Drain queued actions from driver.
        var batch: std.ArrayList(ChildAction) = .empty;
        defer {
            for (batch.items) |act| act.deinit(driver.gpa);
            batch.deinit(driver.gpa);
        }
        var should_exit = false;
        {
            driver.mu.lockUncancelable(driver.io);
            defer driver.mu.unlock(driver.io);
            should_exit = driver.child_shutdown;
            batch = driver.child_actions;
            driver.child_actions = .empty;
        }
        for (batch.items) |act| {
            switch (act) {
                .start => |s| st.launch_child(s.@"resume", s.model, s.effort),
                .write_line => |line| if (st.child_live) {
                    st.child.write_line(line) catch |err| {
                        std.log.warn("backend_driver: write_line failed: {t}", .{err});
                    };
                },
                .stop => {
                    st.release_handshake_lock();
                    if (st.auth_wait_timer) |tid| {
                        _ = loop.timer_cancel(tid) catch false;
                        st.auth_wait_timer = null;
                    }
                    if (st.child_live) st.child.stop();
                },
                .arm_cancel_timer => |ms| {
                    if (st.cancel_timer) |tid| _ = loop.timer_cancel(tid) catch false;
                    const delay_ns = ms * std.time.ns_per_ms;
                    st.cancel_timer = loop.timer_after(delay_ns, CANCEL_TIMER_TOKEN) catch null;
                },
                .disarm_cancel_timer => {
                    if (st.cancel_timer) |tid| {
                        _ = loop.timer_cancel(tid) catch false;
                        st.cancel_timer = null;
                    }
                },
                .arm_auth_wait_timer => |ms| {
                    if (st.auth_wait_timer) |tid| _ = loop.timer_cancel(tid) catch false;
                    const delay_ns = ms *| std.time.ns_per_ms;
                    st.auth_wait_timer = loop.timer_after(
                        delay_ns,
                        AUTH_WAIT_TIMER_TOKEN,
                    ) catch null;
                },
                .disarm_auth_wait_timer => {
                    if (st.auth_wait_timer) |tid| {
                        _ = loop.timer_cancel(tid) catch false;
                        st.auth_wait_timer = null;
                    }
                },
                .shutdown => {
                    st.release_handshake_lock();
                    if (st.auth_wait_timer) |tid| {
                        _ = loop.timer_cancel(tid) catch false;
                        st.auth_wait_timer = null;
                    }
                    should_exit = true;
                },
            }
        }
        if (should_exit) break;
        st.release_handshake_lock_if_done();

        const ready = loop.wait(&events, 100 * std.time.ns_per_ms) catch continue;
        for (ready) |ev| {
            if (ev.token == CANCEL_TIMER_TOKEN) {
                st.cancel_timer = null;
                driver.fire_cancel_timeout() catch |err| {
                    std.log.warn("backend_driver: cancel timeout failed: {t}", .{err});
                };
            } else if (ev.token == AUTH_WAIT_TIMER_TOKEN) {
                st.auth_wait_timer = null;
                driver.check_auth_wait_timeout() catch |err| {
                    std.log.warn("backend_driver: auth wait timeout failed: {t}", .{err});
                };
            } else if (st.child_live and st.child.owns(ev.token)) {
                st.child.handle(ev);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn strip_provider(provider: []const u8, full: []const u8) []const u8 {
    if (std.mem.startsWith(u8, full, provider) and
        full.len > provider.len and full[provider.len] == '/')
    {
        return full[provider.len + 1 ..];
    }
    return full;
}

fn input_to_blocks(arena: Allocator, input: protocol.Input) Allocator.Error![]const wire.Block {
    var list: std.ArrayList(wire.Block) = .empty;
    if (input.text.len > 0) {
        try list.append(arena, .{ .text = input.text });
    }
    for (input.images) |img| {
        try list.append(arena, .{ .image = .{
            .media_type = img.mime_type,
            .data = img.base64,
        } });
    }
    if (list.items.len == 0) {
        try list.append(arena, .{ .text = "" });
    }
    return list.items;
}

fn map_notice_level(level: Session.NoticeLevel) protocol.NoticeLevel {
    return switch (level) {
        .info => .info,
        .warning => .warning,
        .@"error" => .@"error",
    };
}

fn truncate_utf8(slice: []const u8, max_len: usize) []const u8 {
    if (slice.len <= max_len) return slice;
    var end = max_len;
    while (end > 0 and (slice[end] & 0xC0) == 0x80) : (end -= 1) {}
    return slice[0..end];
}

fn prepare_handoff_from_log_locked(self: *BackendDriver) Allocator.Error!void {
    const newest = self.log.newest_fn orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Entry = struct {
        role: []const u8,
        text: []const u8,
    };
    const Collector = struct {
        arena: Allocator,
        watermark: i64,
        max_row: i64,
        fold_keep: ?i64 = null,
        latest_note: ?[]const u8 = null,
        entries: std.ArrayList(Entry) = .empty,
        oom: bool = false,
        skip_notices: []const PendingNotice = &.{},

        fn visit(c: *@This()) transcript.Visit {
            return .{ .context = c, .row_fn = take_row };
        }

        fn take_row(ctx: *anyopaque, n: i64, data: []const u8) bool {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            if (n <= c.watermark) return false;
            if (c.fold_keep) |keep| {
                if (n < keep) return false;
            }
            if (n > c.max_row) c.max_row = n;
            for (c.skip_notices) |pending| {
                if (pending.log_row) |row_id| {
                    if (n == row_id) return true;
                }
            }
            if (c.entries.items.len >= HANDOFF_TURNS_MAX) return false;
            const row = transcript.parse_row(c.arena, data, null) catch |err| switch (err) {
                error.OutOfMemory => {
                    c.oom = true;
                    return false;
                },
                error.BadRow => return true,
            };
            const role: []const u8 = switch (row.kind) {
                .user => "User",
                .assistant => "Assistant",
                .tool_result => return true,
            };
            var buf: std.ArrayList(u8) = .empty;
            for (row.blocks) |blk| {
                switch (blk) {
                    .text => |t| {
                        const trimmed = std.mem.trim(u8, t, " \t\r\n");
                        if (trimmed.len == 0) continue;
                        if (buf.items.len > 0) buf.append(c.arena, '\n') catch {
                            c.oom = true;
                            return false;
                        };
                        buf.appendSlice(c.arena, trimmed) catch {
                            c.oom = true;
                            return false;
                        };
                    },
                    else => {},
                }
            }
            if (buf.items.len == 0) return true;
            if (row.fold_keep) |keep| {
                // Respect only the newest fold summary and its keep floor; ignore older notes.
                if (c.latest_note == null) {
                    c.latest_note = buf.items;
                    c.fold_keep = keep;
                }
                return true;
            }
            c.entries.append(c.arena, .{ .role = role, .text = buf.items }) catch {
                c.oom = true;
                return false;
            };
            return true;
        }
    };

    var collector: Collector = .{
        .arena = arena,
        .watermark = self.last_seen_log_row,
        .max_row = self.last_seen_log_row,
        .skip_notices = self.pending_notices.items,
    };
    newest(self.log.context, collector.visit()) catch |err| switch (err) {
        error.LogFailed => {
            std.log.warn("backend_driver: handoff log read failed", .{});
            return;
        },
    };
    if (collector.oom) return error.OutOfMemory;
    if (collector.max_row > self.last_seen_log_row) {
        self.last_seen_log_row = collector.max_row;
    }
    if (collector.entries.items.len == 0 and collector.latest_note == null) return;

    const budget = HANDOFF_CONTEXT_BYTES_MAX -| HANDOFF_HEADER.len;
    const note_reserve: usize = if (collector.latest_note) |note| blk: {
        if (collector.entries.items.len == 0) break :blk budget;
        break :blk @min(note.len + 2, budget / 4);
    } else 0;
    const turns_budget = budget -| note_reserve;

    var kept_turns: std.ArrayList(Entry) = .empty;
    var kept_turns_bytes: usize = 0;
    for (collector.entries.items) |entry| {
        const overhead = entry.role.len + 6;
        const cost = entry.text.len + overhead;
        if (kept_turns_bytes + cost <= turns_budget) {
            try kept_turns.append(arena, entry);
            kept_turns_bytes += cost;
        } else if (kept_turns.items.len == 0 and turns_budget > overhead) {
            const slice = truncate_utf8(entry.text, turns_budget - overhead);
            if (slice.len > 0) {
                try kept_turns.append(arena, .{ .role = entry.role, .text = slice });
                kept_turns_bytes += slice.len + overhead;
            }
            break;
        } else {
            break;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, HANDOFF_HEADER);
    if (collector.latest_note) |note| {
        const remaining = budget -| kept_turns_bytes;
        const note_cap = remaining -| 2;
        if (note_cap > 0) {
            const clipped = try agent_fold.clip_text_to_cap(arena, note, note_cap);
            if (clipped.len > 0) {
                try out.appendSlice(arena, clipped);
                try out.appendSlice(arena, "\n\n");
            }
        }
    }
    var i: usize = kept_turns.items.len;
    while (i > 0) {
        i -= 1;
        const entry = kept_turns.items[i];
        try out.appendSlice(arena, "[");
        try out.appendSlice(arena, entry.role);
        try out.appendSlice(arena, "]: ");
        try out.appendSlice(arena, entry.text);
        try out.appendSlice(arena, "\n\n");
    }
    if (self.config.ledger) |src| {
        const ledger = try src.read_fn(src.context, arena);
        if (ledger.len > 0) {
            try out.appendSlice(arena, ledger);
            try out.appendSlice(arena, "\n\n");
        }
    }
    try self.session.set_pending_handoff(out.items);
}

fn record_user_log_locked(self: *BackendDriver, input: protocol.Input) Allocator.Error!void {
    const append = self.log.append_fn orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var blocks: std.ArrayList(types.Block) = .empty;
    if (input.text.len > 0) {
        try blocks.append(arena, .{ .text = input.text });
    }
    for (input.images) |img| {
        try blocks.append(arena, .{ .image = .{
            .media_type = img.mime_type,
            .data = img.base64,
        } });
    }
    if (blocks.items.len == 0) return;
    const msg: types.Message = .{ .role = .user, .blocks = blocks.items };
    const at_ms = self.clock.wall_ms();
    const rows = try transcript.rows_of(arena, msg, null, .{}, at_ms);
    for (rows) |row| {
        if (append(self.log.context, at_ms, row, 0)) |n| {
            if (n > self.last_seen_log_row) self.last_seen_log_row = n;
        }
    }
}
fn record_notice_log_locked(
    self: *BackendDriver,
    text: []const u8,
    advance_watermark: bool,
) Allocator.Error!?i64 {
    const append = self.log.append_fn orelse return null;
    if (text.len == 0) return null;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const blocks = [_]types.Block{.{ .text = text }};
    const msg: types.Message = .{ .role = .user, .blocks = &blocks };
    const at_ms = self.clock.wall_ms();
    const rows = try transcript.rows_of(arena, msg, null, .{ .notice = true }, at_ms);
    var last_row: ?i64 = null;
    for (rows) |row| {
        if (append(self.log.context, at_ms, row, 0)) |n| {
            last_row = n;
            if (advance_watermark and n > self.last_seen_log_row) {
                self.last_seen_log_row = n;
            }
        }
    }
    return last_row;
}

fn map_message_stop(stop: wire.MessageStop) types.StopReason {
    return switch (stop) {
        .tool_use => .tool_use,
        .length => .length,
        .stop, .other => .end_turn,
    };
}

fn map_turn_stop(stop: wire.TurnStop, aborted: bool) types.StopReason {
    if (aborted) return .cancelled;
    return switch (stop) {
        .length => .length,
        .cancelled => .cancelled,
        .end_turn, .@"error" => .end_turn,
    };
}

fn begin_pending_call_locked(self: *BackendDriver) void {
    self.pending_call.reset(self.gpa);
    self.pending_call.active = true;
    self.pending_call.start_wall_ms = self.clock.wall_ms();
    self.pending_call.start_ns = self.clock.monotonic_ns();
}

fn qualified_call_model_locked(
    self: *const BackendDriver,
    arena: Allocator,
    call_model: []const u8,
) Allocator.Error![]const u8 {
    const session_model = if (self.initialized) self.session.get_state().model else "";
    const raw = if (call_model.len > 0)
        call_model
    else if (self.selected_model.items.len > 0)
        self.selected_model.items
    else if (self.stats_model_buf.items.len > 0)
        self.stats_model_buf.items
    else if (session_model.len > 0)
        session_model
    else
        return self.desc.id;
    if (std.mem.findScalar(u8, raw, '/') != null) return raw;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.desc.id, raw });
}

fn build_request_time_locked(self: *const BackendDriver) types.RequestTime {
    const start_wall = self.pending_call.start_wall_ms;
    const start_ns = self.pending_call.start_ns;
    const end_ns = self.pending_call.end_ns orelse self.clock.monotonic_ns();
    const duration_ns = end_ns -| start_ns;
    const end_ms = start_wall +| @as(i64, @intCast(duration_ns / std.time.ns_per_ms));
    var first_ms: ?i64 = null;
    if (self.pending_call.ttft_ms) |ttft| {
        if (ttft >= 0) {
            const candidate = start_wall +| ttft;
            if (candidate <= end_ms) first_ms = candidate;
        }
    }
    if (first_ms == null) {
        if (self.pending_call.first_ns) |fns| {
            const offset_ns = @min(fns -| start_ns, duration_ns);
            first_ms = start_wall +| @as(i64, @intCast(offset_ns / std.time.ns_per_ms));
        }
    }
    return .{
        .request_start_ms = start_wall,
        .request_end_ms = end_ms,
        .first_token_ms = first_ms,
    };
}

fn flush_pending_call_locked(self: *BackendDriver) Allocator.Error!void {
    defer self.pending_call.reset(self.gpa);
    if (!self.pending_call.has_recordable_data()) return;
    const append = self.log.append_fn orelse return;

    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var blocks: std.ArrayList(types.Block) = .empty;
    if (self.pending_call.thinking.items.len > 0) {
        try blocks.append(arena, .{ .thinking = .{ .text = self.pending_call.thinking.items } });
    }
    if (self.pending_call.text.items.len > 0) {
        try blocks.append(arena, .{ .text = self.pending_call.text.items });
    }
    for (self.pending_call.tool_calls.items) |tc| {
        try blocks.append(arena, .{ .tool_call = .{
            .id = tc.id,
            .name = tc.name,
            .args_json = tc.args_json,
        } });
    }

    const req_time = self.build_request_time_locked();
    const model = try self.qualified_call_model_locked(arena, self.pending_call.model.items);
    const usage: types.Usage = if (self.pending_call.usage) |u| .{
        .input = u.input,
        .output = u.output,
        .cache_read = u.cache_read,
        .cache_write = u.cache_write,
        .cache_write_1h = u.cache_write_1h,
        .reported = .{
            .input = u.reported.input,
            .output = u.reported.output,
            .cache_read = u.reported.cache_read,
            .cache_write = u.reported.cache_write,
        },
    } else .{};
    const thinking_tokens: ?u64 = if (self.pending_call.usage) |u|
        if (u.reported.thought) u.thought else null
    else
        null;
    const stop: types.StopReason = self.pending_call.stop orelse
        if (self.pending_call.tool_calls.items.len > 0) .tool_use else .end_turn;

    const msg: types.Message = .{ .role = .assistant, .blocks = blocks.items };
    const at_ms = req_time.request_end_ms;
    const rows = try transcript.rows_of(arena, msg, null, .{
        .answer = .{
            .model = model,
            .usage = usage,
            .cost = .{ .reported = 0 },
            .stop = stop,
            .request_time = req_time,
            .thinking = thinking_tokens,
            .null_unreported = true,
        },
    }, at_ms);
    const window: u64 = if (self.stats_snapshot.context_window > 0)
        @intCast(self.stats_snapshot.context_window)
    else
        0;
    for (rows) |row| {
        if (append(self.log.context, at_ms, row, window)) |n| {
            if (n > self.last_seen_log_row) self.last_seen_log_row = n;
        }
    }
    self.log.record_request(.answer, req_time);
}

fn flush_skills_locked(self: *BackendDriver) Allocator.Error!void {
    const skills = self.config.skills orelse return;
    if (self.log.append_fn == null) return;
    var scratch: std.heap.ArenaAllocator = .init(self.gpa);
    defer scratch.deinit();
    _ = try skills.flush(scratch.allocator(), self.log, self.clock.wall_ms());
}

fn record_tool_result_log_locked(
    self: *BackendDriver,
    call_id: []const u8,
    tool_name: []const u8,
    result_text: []const u8,
    is_error: bool,
    meta: ?*const CodemodeMeta,
) Allocator.Error!void {
    const append = self.log.append_fn orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parts = [_]types.ResultPart{.{ .text = result_text }};
    const result_blocks = [_]types.Block{.{ .tool_result = .{
        .call_id = call_id,
        .parts = &parts,
        .is_error = is_error,
        .details = if (meta) |m| m.details else "",
        .ops = if (meta) |m| m.ops else &.{},
        .ops_dropped = if (meta) |m| m.ops_dropped else 0,
        .script_calls = if (meta) |m| m.script_calls else 0,
        .refused = if (meta) |m| m.refused else false,
    } }};
    const call_blocks = [_]types.Block{.{ .tool_call = .{
        .id = call_id,
        .name = tool_name,
        .args_json = "{}",
    } }};
    const msg: types.Message = .{ .role = .user, .blocks = &result_blocks };
    const calls: types.Message = .{ .role = .assistant, .blocks = &call_blocks };
    const at_ms = self.clock.wall_ms();
    const rows = try transcript.rows_of(arena, msg, calls, .{}, at_ms);
    for (rows) |row| {
        if (append(self.log.context, at_ms, row, 0)) |n| {
            if (n > self.last_seen_log_row) self.last_seen_log_row = n;
        }
    }
}

const AGY_LOG_TAIL_BYTES: usize = 4096;
const TRANSPORT_CONTINUE_NOTE = "Antigravity turn cut by a network transport error; " ++
    "continuing it once";
const AGY_LOG_DIAG_MAX_BYTES: usize = 240;

fn agy_abort_reason_label(reason: backend.agy_db.AbortReason) []const u8 {
    return switch (reason) {
        .quota => "quota exhausted",
        .media_budget_exceeded => "inline media budget exceeded (24 MiB); fresh session started",
        .transport_error => "network transport error (retryable)",
        .planner_aborted => "planner aborted",
        .error_step => "error step",
        .empty => "empty turn",
    };
}

fn is_safe_agy_session_id(session_id: []const u8) bool {
    if (session_id.len == 0) return false;
    if (std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..")) return false;
    if (std.mem.find(u8, session_id, "..") != null) return false;
    for (session_id) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return false;
    }
    return true;
}

fn verify_agy_turn_completion(
    gpa: Allocator,
    session_dir: []const u8,
    session_id: []const u8,
    isolated_storage: bool,
) backend.agy_db.TurnVerification {
    if (isolated_storage and session_dir.len > 0 and is_safe_agy_session_id(session_id)) {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const db_name = std.fmt.allocPrint(arena, "{s}.db", .{session_id}) catch null;
        const isolated_db = if (db_name) |name|
            std.fs.path.join(
                arena,
                &.{ session_dir, "app-data", "conversations", name },
            ) catch null
        else
            null;
        if (isolated_db) |db_path| {
            const isolated = backend.agy_db.verify_db_path(gpa, db_path);
            if (isolated != .unavailable) return isolated;
        }
    }
    return backend.agy_db.verify_turn_completion(gpa, session_dir, session_id);
}

/// Reads a bounded tail (<= 4 KB) of `<session_dir>/acp.log` and extracts a concise single-line
/// diagnostic with `Bearer <token>` values and any literal `mcp_http_token` redacted.
fn read_agy_log_diagnostic(
    gpa: Allocator,
    io: std.Io,
    session_dir: []const u8,
    mcp_http_token: []const u8,
) ?[]u8 {
    const log_path = std.fs.path.join(gpa, &.{ session_dir, "acp.log" }) catch return null;
    defer gpa.free(log_path);

    const file = std.Io.Dir.cwd().openFile(io, log_path, .{}) catch return null;
    defer file.close(io);

    const stat = file.stat(io) catch return null;
    if (stat.size == 0) return null;

    const start_offset: u64 = if (stat.size > AGY_LOG_TAIL_BYTES)
        stat.size - AGY_LOG_TAIL_BYTES
    else
        0;
    const to_read: usize = @intCast(stat.size - start_offset);
    var raw_buf: [AGY_LOG_TAIL_BYTES]u8 = undefined;
    const got = file.readPositionalAll(io, raw_buf[0..to_read], start_offset) catch return null;
    if (got == 0) return null;

    return extract_agy_log_line(gpa, raw_buf[0..got], mcp_http_token);
}

fn extract_agy_log_line(
    gpa: Allocator,
    tail: []const u8,
    mcp_http_token: []const u8,
) ?[]u8 {
    var line: []const u8 = "";
    var it = std.mem.splitBackwardsScalar(u8, tail, '\n');
    while (it.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len > 0) {
            line = trimmed;
            break;
        }
    }
    if (line.len == 0) return null;

    var bearer_redacted: std.ArrayList(u8) = .empty;
    defer bearer_redacted.deinit(gpa);
    redact_bearer_tokens(gpa, &bearer_redacted, line) catch return null;

    var scrubbed: std.ArrayList(u8) = .empty;
    defer scrubbed.deinit(gpa);
    scrub_literal_token(gpa, &scrubbed, bearer_redacted.items, mcp_http_token) catch return null;

    const clipped = truncate_utf8(scrubbed.items, AGY_LOG_DIAG_MAX_BYTES);
    if (clipped.len == 0) return null;
    return gpa.dupe(u8, clipped) catch null;
}

fn redact_bearer_tokens(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    input: []const u8,
) Allocator.Error!void {
    const prefix = "Bearer";
    var i: usize = 0;
    while (i < input.len) {
        if (i + prefix.len < input.len and
            std.ascii.eqlIgnoreCase(input[i .. i + prefix.len], prefix) and
            (input[i + prefix.len] == ' ' or input[i + prefix.len] == '\t'))
        {
            try out.appendSlice(gpa, "Bearer ");
            i += prefix.len;
            while (i < input.len and (input[i] == ' ' or input[i] == '\t')) : (i += 1) {}
            while (i < input.len and !is_bearer_delim(input[i])) : (i += 1) {}
            try out.appendSlice(gpa, "[redacted]");
            continue;
        }
        try out.append(gpa, input[i]);
        i += 1;
    }
}

fn scrub_literal_token(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    input: []const u8,
    token: []const u8,
) Allocator.Error!void {
    if (token.len == 0) {
        try out.appendSlice(gpa, input);
        return;
    }
    var i: usize = 0;
    while (i < input.len) {
        if (std.mem.find(u8, input[i..], token)) |rel| {
            try out.appendSlice(gpa, input[i .. i + rel]);
            try out.appendSlice(gpa, "[redacted]");
            i += rel + token.len;
        } else {
            try out.appendSlice(gpa, input[i..]);
            break;
        }
    }
}

fn is_bearer_delim(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or
        ch == '"' or ch == '\'' or ch == ',' or ch == '}' or ch == ']' or ch == ')';
}

test "backend_driver: mcp_config enables HTTP only for antigravity" {
    const testing = std.testing;
    const SystemClock = @import("../clock.zig").SystemClock;
    var clk: SystemClock = .{ .io = testing.io };
    var agy = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
    });
    defer agy.deinit();
    try testing.expect(agy.mcp_config().enable_http);

    var claude = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .@"claude-code",
        .cwd = "/tmp",
    });
    defer claude.deinit();
    try testing.expect(!claude.mcp_config().enable_http);

    var codex = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .codex,
        .cwd = "/tmp",
    });
    defer codex.deinit();
    try testing.expect(!codex.mcp_config().enable_http);
}

test "backend_driver: read_agy_log_diagnostic reads bounded tail and redacts Bearer tokens" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir_path);

    // Missing file returns null.
    try testing.expect(
        read_agy_log_diagnostic(testing.allocator, testing.io, dir_path, "") == null,
    );

    // Write > 4 KB prefix followed by a final diagnostic line with single-space, multi-space,
    // tab-separated Bearer tokens, and a raw literal MCP HTTP token.
    const raw_secret = "mcp-raw-secret-token-42";
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(testing.allocator);
    try content.appendNTimes(testing.allocator, 'x', 5000);
    try content.appendSlice(
        testing.allocator,
        "\nERROR: Authorization: Bearer super-secret-999 " ++
            "retry Bearer  double-space-tok " ++
            "and Bearer\ttab-tok " ++
            "raw=" ++ raw_secret ++ " failed\n\n",
    );
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "acp.log", .data = content.items });

    const diag = read_agy_log_diagnostic(
        testing.allocator,
        testing.io,
        dir_path,
        raw_secret,
    ) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(diag);
    try testing.expect(std.mem.find(u8, diag, "super-secret-999") == null);
    try testing.expect(std.mem.find(u8, diag, "double-space-tok") == null);
    try testing.expect(std.mem.find(u8, diag, "tab-tok") == null);
    try testing.expect(std.mem.find(u8, diag, raw_secret) == null);
    try testing.expect(std.mem.find(u8, diag, "Bearer [redacted]") != null);
    try testing.expect(std.mem.find(u8, diag, "raw=[redacted]") != null);
    try testing.expect(std.mem.findScalar(u8, diag, '\n') == null);
}

test "backend_driver: antigravity end-of-turn agy_db verification" {
    const testing = std.testing;
    const sqlite = @import("../store/sqlite.zig");
    const StubChild = struct {
        prompts: u32 = 0,
        fn start(_: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
            return .ok;
        }
        fn write_line(ctx: *anyopaque, line: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, line, "\"session/prompt\"") != null) self.prompts += 1;
            return true;
        }
        fn stop(_: *anyopaque) void {}
        fn ops(self: *@This()) Session.ChildOps {
            return .{
                .ctx = self,
                .start_fn = start,
                .write_line_fn = write_line,
                .stop_fn = stop,
            };
        }
    };
    var stub: StubChild = .{};

    const Case = struct {
        sid: []const u8,
        db_sql: ?[:0]const u8,
        send_text: bool,
        expect_failure: bool,
        expect_warning_note: bool,
        expect_reason: ?[]const u8,
        expect_prompts: u32 = 1,
    };
    const cases = [_]Case{
        // 1. Verified plannerFinal -> .done (no warning, no failure).
        .{
            .sid = "sid-final",
            .db_sql =
            \\CREATE TABLE steps (id INTEGER PRIMARY KEY, type TEXT, status TEXT, payload TEXT);
            \\INSERT INTO steps (type, status, payload) VALUES ('plannerFinal', 'completed', 'ok');
            ,
            .send_text = true,
            .expect_failure = false,
            .expect_warning_note = false,
            .expect_reason = null,
        },
        // 2. Silent quota abort with no assistant output -> .failure mentioning reason.
        .{
            .sid = "sid-quota-silent",
            .db_sql =
            \\CREATE TABLE steps (id INTEGER PRIMARY KEY, type TEXT, status TEXT, error TEXT);
            \\INSERT INTO steps (type, status, error)
            \\VALUES ('planner', 'failed', 'RESOURCE_EXHAUSTED');
            ,
            .send_text = false,
            .expect_failure = true,
            .expect_warning_note = false,
            .expect_reason = "quota exhausted",
        },
        // 2b. Silent step_type 17 transport drop -> .failure mentioning retryable transport error.
        .{
            .sid = "sid-transport-silent",
            .db_sql =
            \\CREATE TABLE steps (id INTEGER PRIMARY KEY, step_type INTEGER, data BLOB);
            \\INSERT INTO steps (step_type, data)
            \\VALUES (17, CAST('API error: stream reading error: unexpected EOF' AS BLOB));
            ,
            .send_text = false,
            .expect_failure = true,
            .expect_warning_note = false,
            .expect_reason = "network transport error (retryable)",
        },
        // 2c. Transport drop after partial output -> the turn continues one time; a second drop
        // ends it with the warning.
        .{
            .sid = "sid-transport-partial",
            .db_sql =
            \\CREATE TABLE steps (id INTEGER PRIMARY KEY, step_type INTEGER, data BLOB);
            \\INSERT INTO steps (step_type, data)
            \\VALUES (17, CAST('API error: stream reading error: unexpected EOF' AS BLOB));
            ,
            .send_text = true,
            .expect_failure = false,
            .expect_warning_note = true,
            .expect_reason = "network transport error",
            .expect_prompts = 2,
        },
        // 3. Silent planner_aborted with partial output -> warning .note + .done.
        .{
            .sid = "sid-aborted-partial",
            .db_sql =
            \\CREATE TABLE steps (id INTEGER PRIMARY KEY, type TEXT, status TEXT);
            \\INSERT INTO steps (type, status) VALUES ('plannerAborted', 'aborted');
            ,
            .send_text = true,
            .expect_failure = false,
            .expect_warning_note = true,
            .expect_reason = "planner aborted",
        },
        // 4. Missing DB -> strictly fail-open .done.
        .{
            .sid = "sid-missing-db",
            .db_sql = null,
            .send_text = false,
            .expect_failure = false,
            .expect_warning_note = false,
            .expect_reason = null,
        },
    };

    for (cases) |tc| {
        stub.prompts = 0;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();

        const ymir_home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(ymir_home);

        if (tc.db_sql) |sql| {
            const conv_dir = try std.fs.path.join(testing.allocator, &.{
                ymir_home,
                "backends",
                "antigravity",
                "s1",
                "antigravity-cli",
                "conversations",
            });
            defer testing.allocator.free(conv_dir);
            try std.Io.Dir.cwd().createDirPath(testing.io, conv_dir);

            const db_name = try std.fmt.allocPrint(testing.allocator, "{s}.db", .{tc.sid});
            defer testing.allocator.free(db_name);
            const db_path_z = try std.fs.path.joinZ(testing.allocator, &.{ conv_dir, db_name });
            defer testing.allocator.free(db_path_z);
            var db = try sqlite.Db.open(db_path_z, .read_write_create);
            defer db.close();
            try db.exec(sql);
        }

        const SystemClock = @import("../clock.zig").SystemClock;
        var clk: SystemClock = .{ .io = testing.io };
        var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
            .product = .antigravity,
            .cwd = "/tmp",
            .ymir_home = ymir_home,
            .session_id = "s1",
            .test_child_ops = stub.ops(),
        });
        defer drv.deinit();

        const ag = drv.agent();
        try ag.prompt(.{ .text = "hello" });
        // Complete ACP handshake (initialize -> session/new) with tc.sid.
        try drv.feed_line("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}");
        const sess_line = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{{\"sessionId\":\"{s}\"}}}}",
            .{tc.sid},
        );
        defer testing.allocator.free(sess_line);
        try drv.feed_line(sess_line);

        if (tc.send_text) {
            try drv.feed_line(
                "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
                    "\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
                    "\"content\":{\"type\":\"text\",\"text\":\"partial reply\"}}}}",
            );
        }
        // Finish turn with ACP end_turn (id 3 is session/prompt).
        try drv.feed_line(
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"stopReason\":\"end_turn\"}}",
        );
        if (tc.expect_prompts == 2) {
            try testing.expectEqual(2, stub.prompts);
            try testing.expect(drv.turn_active);
            try drv.feed_line(
                "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{" ++
                    "\"update\":{\"sessionUpdate\":\"agent_message_chunk\"," ++
                    "\"content\":{\"type\":\"text\",\"text\":\"more\"}}}}",
            );
            try drv.feed_line(
                "{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{\"stopReason\":\"end_turn\"}}",
            );
        }
        var saw_done = false;
        var saw_failure = false;
        var saw_warning_note = false;
        while (ag.next()) |out| {
            switch (out) {
                .done => saw_done = true,
                .failure => |f| {
                    saw_failure = true;
                    if (tc.expect_reason) |reason| {
                        try testing.expect(std.mem.find(u8, f.text, reason) != null);
                    }
                },
                .note => |n| {
                    if (n.level == .warning) {
                        saw_warning_note = true;
                        if (tc.expect_reason) |reason| {
                            try testing.expect(std.mem.find(u8, n.text, reason) != null);
                        }
                    }
                },
                else => {},
            }
        }

        if (tc.expect_failure) {
            try testing.expect(saw_failure);
            try testing.expect(!saw_done);
        } else {
            try testing.expect(!saw_failure);
            try testing.expect(saw_done);
        }
        try testing.expectEqual(tc.expect_warning_note, saw_warning_note);
        try testing.expectEqual(tc.expect_prompts, stub.prompts);
    }
}

test "backend_driver: compaction_end resets codemode discovery dedup via on_fold" {
    const testing = std.testing;
    const SystemClock = @import("../clock.zig").SystemClock;
    const catalog_module = @import("../codemode/catalog.zig");
    const NoopCatalog = struct {
        fn list(_: *anyopaque) []const catalog_module.Tool {
            return &.{};
        }
        fn start(
            _: *anyopaque,
            _: []const u8,
            _: []const u8,
            _: catalog_module.StartOptions,
            _: *const std.atomic.Value(bool),
        ) catalog_module.StartError!catalog_module.CallId {
            return error.UnknownTool;
        }
        fn wait(
            _: *anyopaque,
            _: catalog_module.CallId,
            _: std.mem.Allocator,
        ) error{OutOfMemory}!catalog_module.Result {
            return .{ .text = "" };
        }
        const vtable: catalog_module.Catalog.VTable = .{
            .list = list,
            .start = start,
            .wait = wait,
        };
    };
    var dummy: u8 = 0;
    var clk: SystemClock = .{ .io = testing.io };

    var cm_tool: codemode_tool_module = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .catalog = .{ .context = &dummy, .vtable = &NoopCatalog.vtable },
    };
    defer cm_tool.deinit();

    // Seed discovery dedup as if an earlier codemode call already saw signature("db").
    cm_tool.session_store.discovery.generation = 1;
    try testing.expectEqual(
        .full,
        cm_tool.session_store.discovery.lookup(.signature, "db", "db{...}", 1),
    );
    try testing.expectEqual(
        .seen,
        cm_tool.session_store.discovery.lookup(.signature, "db", "db{...}", 2),
    );

    var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .codemode_tool = &cm_tool,
    });
    defer drv.deinit();
    try drv.prepare();
    try drv.session.push_event(.{ .compaction_end = .{
        .reason = .manual,
        .summary = "compacted summary",
        .tokens_before = 1000,
        .tokens_after = 200,
    } });
    try testing.expect(try drv.drain_session_events_locked());

    // After compaction_end, discovery dedup is reset so signature("db") returns full text again.
    try testing.expectEqual(
        .full,
        cm_tool.session_store.discovery.lookup(.signature, "db", "db{...}", 3),
    );
}

test "backend_driver: thinking message_delta emits Output.thinking without opening message" {
    const testing = std.testing;
    const SystemClock = @import("../clock.zig").SystemClock;
    var clk: SystemClock = .{ .io = testing.io };

    var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
    });
    defer drv.deinit();
    try drv.prepare();

    try drv.session.push_event(.{
        .message_delta = .{ .kind = .thinking, .delta = "Inspecting files." },
    });
    try drv.session.push_event(.{
        .message_delta = .{ .kind = .text, .delta = "Done." },
    });
    try testing.expect(try drv.drain_session_events_locked());
    try testing.expectEqual(@as(usize, 3), drv.outputs.items.len);
    try testing.expectEqualStrings("Inspecting files.", drv.outputs.items[0].output.thinking);
    try testing.expectEqual(
        std.meta.Tag(agent_module.Output).message_start,
        std.meta.activeTag(drv.outputs.items[1].output),
    );
    try testing.expectEqualStrings("Done.", drv.outputs.items[2].output.delta);
}

test "backend_driver: tool_execution_end and agent_settled flush SkillSession to session log" {
    const testing = std.testing;
    const SystemClock = @import("../clock.zig").SystemClock;
    const store = @import("../store/store.zig");
    const MessageLog = @import("message_log.zig");
    const skill_catalog = @import("skills.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.md",
        .data = "---\nname: alpha\n---\nALPHA BODY\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "b.md",
        .data = "---\nname: beta\n---\nBETA BODY\n",
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path_a = try tmp.dir.realPathFileAlloc(testing.io, "a.md", arena);
    const path_b = try tmp.dir.realPathFileAlloc(testing.io, "b.md", arena);
    const entries = [_]skill_catalog.Entry{
        .{
            .info = .{ .name = "alpha", .path = path_a, .on = false },
            .hidden = false,
            .sub = false,
        },
        .{
            .info = .{ .name = "beta", .path = path_b, .on = false },
            .hidden = false,
            .sub = false,
        },
    };
    var refusal: store.Refusal = .{};
    var session_db = try store.open(.session, ":memory:", .read_write, &refusal);
    defer session_db.close();
    var message_log: MessageLog = .{ .db = session_db };

    var skills: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer skills.deinit();

    var clk: SystemClock = .{ .io = testing.io };
    var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .skills = &skills,
    });
    defer drv.deinit();
    drv.set_log(message_log.log());
    try drv.prepare();

    // Simulate `skill{load="alpha"}` during a codemode tool call -> tool_execution_end flushes it.
    try testing.expect(!(try skills.call(arena, "{\"load\":\"alpha\"}")).failed);
    try drv.session.push_event(.{ .tool_execution_end = .{
        .call_id = "c1",
        .name = "codemode",
        .text = "Loaded the alpha skill",
        .is_error = false,
    } });
    try testing.expect(try drv.drain_session_events_locked());

    var restored1: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer restored1.deinit();
    try restored1.restore(message_log.log());
    var list1 = [_]protocol.SkillInfo{
        .{ .name = "alpha", .path = path_a, .on = false },
        .{ .name = "beta", .path = path_b, .on = false },
    };
    restored1.mark_loaded(&list1);
    try testing.expect(list1[0].on);
    try testing.expect(!list1[1].on);

    // Simulate another skill loaded later in the turn -> agent_settled flushes it.
    try testing.expect(!(try skills.call(arena, "{\"load\":\"beta\"}")).failed);
    try drv.session.push_event(.{ .agent_settled = .{
        .stop = .end_turn,
        .aborted = false,
    } });
    try testing.expect(try drv.drain_session_events_locked());

    var restored2: SkillSession = .init(testing.allocator, testing.io, &entries);
    defer restored2.deinit();
    try restored2.restore(message_log.log());
    var list2 = [_]protocol.SkillInfo{
        .{ .name = "alpha", .path = path_a, .on = false },
        .{ .name = "beta", .path = path_b, .on = false },
    };
    restored2.mark_loaded(&list2);
    try testing.expect(list2[0].on);
    try testing.expect(list2[1].on);
}

test "backend_driver: compaction_end calls notes.folded to reset lesson_hints" {
    const testing = std.testing;
    const NoteSources = @import("note_sources.zig");
    const store = @import("../store/store.zig");
    const lesson_store = @import("../lessons/store.zig");
    const lesson_mod = @import("../lessons/lesson.zig");
    const Hints = @import("../lessons/hints.zig");
    const FakeClock = @import("../clock.zig").FakeClock;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.zig", .data = "pub fn a() void {}\n" });
    const top = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var clock: FakeClock = .{ .wall = 1767323100000 };
    var s = try lesson_store.open(db, null, testing.io, top, lesson_mod.DEFAULT_DIR, null);
    const saved = (try lesson_store.write(arena, &s, .{
        .topic = "render",
        .title = "Atlas overflow",
        .symptom = "quokka renderer glyph atlas overflowed beyond texture bounds",
        .cause = "the atlas never grows",
        .fix = "grow the atlas",
        .cites = &.{"src/a.zig"},
        .set = .initMany(&.{ .topic, .title, .symptom, .cause, .fix, .cites }),
    }, clock.wall)).saved;

    var note_sources: NoteSources = .{
        .project_hints = .{ .io = testing.io, .root = top },
        .lesson_hints = .init(testing.allocator, testing.io, clock.clock(), db, top),
    };
    defer note_sources.deinit();
    const agent_sources = note_sources.sources();
    const fail_call: notes_module.Call = .{
        .name = "bash",
        .args_json = "{}",
        .text = "error: quokka renderer glyph atlas overflowed beyond texture\n",
        .is_error = true,
    };
    const want = try Hints.line(arena, saved.id, clock.wall, "Atlas overflow", "grow the atlas");
    try testing.expectEqualStrings(
        want,
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
    // Repeat before compaction is deduped.
    try testing.expectEqualStrings(
        "",
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );

    var drv = BackendDriver.init(testing.allocator, testing.io, clock.clock(), .{
        .product = .antigravity,
        .cwd = top,
        .notes = agent_sources,
    });
    defer drv.deinit();
    try drv.prepare();
    try drv.session.push_event(.{ .compaction_end = .{
        .reason = .manual,
        .summary = "compacted summary",
        .tokens_before = 1000,
        .tokens_after = 200,
    } });
    try testing.expect(try drv.drain_session_events_locked());

    // After compaction_end, notes.vtable.folded() reset lesson_hints so the hint resurfaces.
    try testing.expectEqualStrings(
        want,
        try agent_sources.vtable.lesson(agent_sources.context, arena, fail_call),
    );
}

test "backend_driver: read-only streak nudge fires for edit roles and skips read-only roles" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const SystemClock = @import("../clock.zig").SystemClock;
    var clock: SystemClock = .{ .io = testing.io };
    var drv = BackendDriver.init(testing.allocator, testing.io, clock.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .system_prompt = prompt_system.PROMPT_HEAD,
    });
    defer drv.deinit();
    try drv.prepare();

    const ro_ops = [_]NestedOp{.{
        .tool = .{ .builtin = .read },
        .outcome = .ok,
        .duration_ms = 1,
        .bytes_in = 10,
        .bytes_out = 100,
    }};
    for (0..7) |_| {
        drv.record_codemode_read_streak(&ro_ops);
        try testing.expectEqualStrings("", try post_call_envelope_cb(&drv, arena));
    }
    drv.record_codemode_read_streak(&ro_ops);
    const nudge = try post_call_envelope_cb(&drv, arena);
    try testing.expect(std.mem.find(u8, nudge, "[ymir guide] 8 consecutive read-only calls") != null);

    // An edit resets the streak.
    const edit_ops = [_]NestedOp{.{
        .tool = .{ .builtin = .edit },
        .outcome = .ok,
        .duration_ms = 1,
        .bytes_in = 10,
        .bytes_out = 10,
    }};
    drv.record_codemode_read_streak(&edit_ops);
    try testing.expectEqual(@as(u32, 0), drv.read_only_streak);

    // Read-only roles (reviewer/eval/oracle/summarize) NEVER receive the nudge.
    var ro_drv = BackendDriver.init(testing.allocator, testing.io, clock.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .system_prompt = prompt_system.PROMPT_HEAD_READ,
    });
    defer ro_drv.deinit();
    try ro_drv.prepare();
    for (0..12) |_| {
        ro_drv.record_codemode_read_streak(&ro_ops);
        try testing.expectEqualStrings("", try post_call_envelope_cb(&ro_drv, arena));
    }
}
test "backend_driver: send_notice before vt_prompt delivers notices in order once" {
    const testing = std.testing;
    const FakeClock = @import("../clock.zig").FakeClock;
    const store = @import("../store/store.zig");
    const MessageLog = @import("message_log.zig");
    const workflow_context = @import("../subagent/workflow_context.zig");

    const StubChild = struct {
        fn ops() Session.ChildOps {
            return .{
                .ctx = @ptrFromInt(1),
                .start_fn = start_fn,
                .write_line_fn = write_fn,
                .stop_fn = stop_fn,
            };
        }
        fn start_fn(_: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
            return .ok;
        }
        fn write_fn(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn stop_fn(_: *anyopaque) void {}
    };

    var refusal: store.Refusal = .{};
    var session_db = try store.open(.session, ":memory:", .read_write, &refusal);
    defer session_db.close();
    var message_log: MessageLog = .{ .db = session_db };

    var clk: FakeClock = .{ .wall = 123_456 };
    var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .test_child_ops = StubChild.ops(),
    });
    defer drv.deinit();
    drv.set_log(message_log.log());

    const agent_iface = drv.agent();
    const start_notice = "[ymir start] git branch main";
    const wc_notice = workflow_context.HEAD ++ "\nStep 1: implement fix\n</workflow_context>";

    // Empty notices are ignored.
    try agent_iface.send_notice(.{ .text = "", .literal = true });
    try testing.expectEqual(@as(usize, 0), drv.pending_notices.items.len);

    // Queue two notices before the first prompt.
    try agent_iface.send_notice(.{ .text = start_notice, .literal = true });
    try agent_iface.send_notice(.{ .text = wc_notice, .literal = true });
    try testing.expectEqual(@as(usize, 2), drv.pending_notices.items.len);

    // MessageLog records the notice with ymirNotice=true so workflow_context.notice_at finds it.
    const stored_at = try message_log.notice_at(workflow_context.HEAD);
    try testing.expectEqual(@as(?i64, 123_456), stored_at);

    // First prompt drains pending_notices in order ahead of input blocks without handoff dup.
    try agent_iface.prompt(.{ .text = "Do the task." });
    try testing.expectEqual(@as(usize, 0), drv.pending_notices.items.len);
    try testing.expectEqual(@as(usize, 0), drv.session.pending_handoff.len);
    const held = drv.session.held_prompt orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 3), held.blocks.len);
    try testing.expectEqualStrings(start_notice, held.blocks[0].text);
    try testing.expectEqualStrings(wc_notice, held.blocks[1].text);
    try testing.expectEqualStrings("Do the task.", held.blocks[2].text);

    // Second prompt does NOT re-send already-drained notices.
    drv.turn_active = false;
    drv.session.state = .idle;
    try agent_iface.prompt(.{ .text = "Follow-up." });
    const held2 = drv.session.held_prompt orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 1), held2.blocks.len);
    try testing.expectEqualStrings("Follow-up.", held2.blocks[0].text);
}

test "backend_driver: send_notice while turn_active queues non-urgent steer and logs notice" {
    const testing = std.testing;
    const FakeClock = @import("../clock.zig").FakeClock;
    const store = @import("../store/store.zig");
    const MessageLog = @import("message_log.zig");
    const workflow_context = @import("../subagent/workflow_context.zig");

    const StubChild = struct {
        fn ops() Session.ChildOps {
            return .{
                .ctx = @ptrFromInt(1),
                .start_fn = start_fn,
                .write_line_fn = write_fn,
                .stop_fn = stop_fn,
            };
        }
        fn start_fn(_: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
            return .ok;
        }
        fn write_fn(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn stop_fn(_: *anyopaque) void {}
    };

    var refusal: store.Refusal = .{};
    var session_db = try store.open(.session, ":memory:", .read_write, &refusal);
    defer session_db.close();
    var message_log: MessageLog = .{ .db = session_db };

    var clk: FakeClock = .{ .wall = 200_000 };
    var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .test_child_ops = StubChild.ops(),
    });
    defer drv.deinit();
    drv.set_log(message_log.log());

    const agent_iface = drv.agent();
    try agent_iface.prompt(.{ .text = "Initial task." });
    try testing.expect(drv.initialized);
    try testing.expect(drv.turn_active);

    const mid_notice = workflow_context.HEAD ++ "\nRework instructions\n</workflow_context>";
    try agent_iface.send_notice(.{ .text = mid_notice, .literal = true });

    try testing.expectEqual(@as(usize, 0), drv.pending_notices.items.len);
    try testing.expectEqual(@as(usize, 1), drv.session.steer_queue.items.len);
    const queued = drv.session.steer_queue.items[0];
    try testing.expectEqual(Session.SteerUrgency.queued, queued.urgency);
    try testing.expectEqual(@as(usize, 1), queued.blocks.len);
    try testing.expectEqualStrings(mid_notice, queued.blocks[0].text);

    const stored_at = try message_log.notice_at(workflow_context.HEAD);
    try testing.expectEqual(@as(?i64, 200_000), stored_at);
}

test "backend_driver: send_notice before vt_prompt keeps prior handoff without dup" {
    const testing = std.testing;
    const FakeClock = @import("../clock.zig").FakeClock;
    const store = @import("../store/store.zig");
    const MessageLog = @import("message_log.zig");

    const StubChild = struct {
        fn ops() Session.ChildOps {
            return .{
                .ctx = @ptrFromInt(1),
                .start_fn = start_fn,
                .write_line_fn = write_fn,
                .stop_fn = stop_fn,
            };
        }
        fn start_fn(_: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
            return .ok;
        }
        fn write_fn(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn stop_fn(_: *anyopaque) void {}
    };

    var refusal: store.Refusal = .{};
    var session_db = try store.open(.session, ":memory:", .read_write, &refusal);
    defer session_db.close();
    var message_log: MessageLog = .{ .db = session_db };

    // Seed an earlier user message in the shared session log before this driver starts.
    const log = message_log.log();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const prior_blocks = [_]types.Block{.{ .text = "Earlier turn before switch." }};
    const prior_rows = try transcript.rows_of(
        arena_state.allocator(),
        .{ .role = .user, .blocks = &prior_blocks },
        null,
        .{},
        10_000,
    );
    for (prior_rows) |row| {
        try testing.expect(log.append_fn.?(log.context, 10_000, row, 0) != null);
    }

    var clk: FakeClock = .{ .wall = 50_000 };
    var drv = BackendDriver.init(testing.allocator, testing.io, clk.clock(), .{
        .product = .antigravity,
        .cwd = "/tmp",
        .test_child_ops = StubChild.ops(),
    });
    defer drv.deinit();
    drv.set_log(log);

    const agent_iface = drv.agent();
    const notice_text = "<workflow_context>\nFresh notice\n</workflow_context>";
    try agent_iface.send_notice(.{ .text = notice_text, .literal = true });
    try agent_iface.prompt(.{ .text = "Continue work." });

    // Handoff keeps the prior turn and does NOT duplicate the pending notice.
    try testing.expect(
        std.mem.find(u8, drv.session.pending_handoff, "Earlier turn before switch.") != null,
    );
    try testing.expect(std.mem.find(u8, drv.session.pending_handoff, "Fresh notice") == null);

    // The prompt itself carries the notice ahead of the new input.
    const held = drv.session.held_prompt orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), held.blocks.len);
    try testing.expectEqualStrings(notice_text, held.blocks[0].text);
    try testing.expectEqualStrings("Continue work.", held.blocks[1].text);
}
