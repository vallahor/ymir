//! Layer 6 (product descriptors): static descriptors, file template rendering, environment
//! helpers, and `/usage` passthrough for Claude Code (`claude-code`) and Antigravity (`antigravity`).
//!
//! Every product runs with Ymir's codemode MCP server as the sole effect path. Built-in write and
//! shell tools are disabled, user config is excluded, API-key environment variables are stripped so
//! the product keeps its own subscription login, and all paths stay confined to the per-session
//! folder.

const std = @import("std");
const prompt_texts = @import("../prompts/texts.zig");
const Allocator = std.mem.Allocator;
const descriptor = @import("descriptor.zig");
const Descriptor = descriptor.Descriptor;
const ArgvPart = descriptor.ArgvPart;
const EnvSet = descriptor.EnvSet;
const FileSpec = descriptor.FileSpec;
const Levers = descriptor.Levers;
const PlaceholderValues = descriptor.PlaceholderValues;
const RulesPlace = descriptor.RulesPlace;
const TemplateId = descriptor.TemplateId;
const BackendChild = @import("child.zig");
const SessionFile = BackendChild.SessionFile;
const wire = @import("wire.zig");
const Session = @import("session.zig");
const fold = @import("fold.zig");
const host = @import("../host/host.zig");

/// Closed set of built-in backend product identifiers.
pub const ProductId = enum {
    @"claude-code",
    antigravity,
    codex,

    pub fn id(self: ProductId) []const u8 {
        return switch (self) {
            .@"claude-code" => CLAUDE_CODE_ID,
            .antigravity => ANTIGRAVITY_ID,
            .codex => CODEX_ID,
        };
    }
};

pub const CLAUDE_CODE_ID = "claude-code";
pub const ANTIGRAVITY_ID = "antigravity";
pub const CODEX_ID = "codex";

/// Environment variable set on Claude Code ONLY when the user explicitly configured an OAuth
/// token in Ymir's settings (`claude setup-token`).
pub const CLAUDE_OAUTH_TOKEN_ENV = "CLAUDE_CODE_OAUTH_TOKEN";

/// MCP tool call timeout (ms) passed to Claude Code; codemode enforces its own bounds.
pub const CLAUDE_MCP_TOOL_TIMEOUT_MS = "86400000";

/// Maximum MCP output tokens passed to Claude Code; exceeds codemode's output bound.
pub const CLAUDE_MAX_MCP_OUTPUT_TOKENS = "200000";
/// Maximum MCP tool description length kept by Claude Code before it silently truncates.
pub const CLAUDE_MAX_MCP_TOOL_DESCRIPTION_BYTES: u32 = 4_096;

/// Compact MCP `tools/list` description used when a product's MCP tool-description cap moves the
/// full codemode contract into `system.md`.
pub const MCP_SYSTEM_POINTER_DESCRIPTION = prompt_texts.embedded(.tools, .codemode_pointer);

comptime {
    std.debug.assert(MCP_SYSTEM_POINTER_DESCRIPTION.len <= CLAUDE_MAX_MCP_TOOL_DESCRIPTION_BYTES);
}

/// ACP `clientInfo.name` sent to `agy` 1.5+.
pub const CLIENT_NAME = "ymir";

/// ACP `clientInfo.version` sent to `agy` 1.5+.
pub const CLIENT_VERSION = host.VERSION;

/// Brief bridge prepended before Ymir's system prompt when running through Antigravity ACP with
/// the codemode MCP server.
pub const AGY_YMIR_BRIDGE =
    "You are running inside Ymir. Ymir's `codemode` tool is exposed as the eager MCP tool " ++
    "`mcp_ymir_codemode`; built-in Antigravity file, search, shell, artifact, and subagent tools " ++
    "are disabled. Use `mcp_ymir_codemode` for all reading, searching, editing, shell, ask_user, " ++
    "planning, and subagent actions, and follow the Ymir instructions below over any " ++
    "conflicting generic harness instructions.\n\n" ++
    "Its `code` argument is a Lua 5.4 script, never Python: " ++
    "`local r = read{path=\"src/a.zig\"}; text(r)`. Write no Python anywhere: no " ++
    "`print(default_api...)`, `import`, `def` or f-strings, no inline Python flags or heredocs " ++
    "in run{}, no scratch scripts. Process data in Lua (json.decode, read{..., json=true}, " ++
    "string.*, re.*, loops). Ignore the harness's <artifacts> scratch-script guidance, its " ++
    "list_resources/read_resource tools and its rule to link files and symbols with file:// " ++
    "links and line ranges: plain paths are enough, and never spend a call to find line numbers. " ++
    "Keep `toolAction` and `toolSummary` to a few words.\n\n";

/// Claude Code backend descriptor (`claude-code`, verified against Claude Code 2.1.332).
/// Never passes `--bare`, `--no-session-persistence`, `--allow-dangerously-skip-permissions`,
/// `--dangerously-skip-permissions`, or `--settings`.
pub const CLAUDE_CODE: Descriptor = .{
    .id = CLAUDE_CODE_ID,
    .product = "Claude Code",
    .exe_names = &.{"claude"},
    .exe_paths = &.{},
    .version_args = &.{"--version"},
    .min_version = .{ .major = 2, .minor = 1, .patch = 332 },
    .wire = .stream_json,
    .files = &.{
        .{ .path = "mcp.json", .template = .mcp_json },
        .{ .path = "system.md", .template = .system_md },
    },
    .argv = &.{
        .{ .tokens = &.{
            "-p",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--permission-prompt-tool",
            "stdio",
            "--tools",
            "",
            "--mcp-config",
            "{mcp_config}",
            "--strict-mcp-config",
            "--setting-sources",
            "",
            "--disable-slash-commands",
            "--system-prompt-file",
            "{system_file}",
            "--allowedTools",
            "mcp__ymir__codemode",
        } },
        .{ .tokens = &.{ "--model", "{model}" }, .optional = true },
        .{ .tokens = &.{ "--effort", "{effort}" }, .optional = true },
        .{ .tokens = &.{ "--resume", "{resume}" }, .optional = true },
        .{ .tokens = &.{ "--autocompact", "{autocompact}" }, .optional = true },
    },
    .env_drop = &.{
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_BASE_URL",
        "CLAUDE_CONFIG_DIR",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_VERTEX",
    },
    .env_drop_prefix = &.{"ANTHROPIC_"},
    .env_set = &.{
        .{ .key = "MCP_TOOL_TIMEOUT", .value = CLAUDE_MCP_TOOL_TIMEOUT_MS },
        .{ .key = "MAX_MCP_OUTPUT_TOKENS", .value = CLAUDE_MAX_MCP_OUTPUT_TOKENS },
        .{ .key = "CLAUDE_CODE_DISABLE_AUTO_MEMORY", .value = "1" },
        .{ .key = "CLAUDE_CODE_DISABLE_CLAUDE_MDS", .value = "1" },
        .{ .key = "DISABLE_TELEMETRY", .value = "1" },
    },
    .tool_name = "mcp__ymir__codemode",
    .inert_tools = &.{},
    .levels = &.{ "low", "medium", "high", "xhigh", "max" },
    .level_config = "--effort",
    .window_default = 200_000,
    .login_hint = "claude auth login",
    .rules_place = .system,
    .call_filters = &.{},
    .max_children = descriptor.DEFAULT_MAX_CHILDREN,
    .sandbox_trees = &.{
        "~/.claude",
        "~/.claude.json",
        "~/.local/share/claude",
        "~/.local/state/claude",
        "~/.cache/claude",
    },
    .levers = Levers.ALL,
    // Claude Code CLI silently truncates MCP tool descriptions at 4,096 chars.
    // Embedding the full contract in `system.md` (`--system-prompt-file`, no 4 KB cap) preserves
    // all Core tools, query/edit/tests/plan docs while keeping the MCP description compact.
    .mcp_max_tool_description_bytes = CLAUDE_MAX_MCP_TOOL_DESCRIPTION_BYTES,
};

/// Antigravity `agy` backend descriptor (`antigravity`, verified against `agy` 1.6.4).
pub const ANTIGRAVITY: Descriptor = .{
    .id = ANTIGRAVITY_ID,
    .product = "Antigravity",
    .exe_names = &.{"agy"},
    .exe_paths = &.{"$HOME/.local/bin/agy"},
    .version_args = &.{"--version"},
    .min_version = .{ .major = 1, .minor = 5, .patch = 20 },
    .wire = .acp,
    .files = &.{
        .{ .path = "config/agents/ymir.md", .template = .agy_agent_md },
        .{ .path = "config/mcp_config.json", .template = .agy_mcp_config_json },
        .{ .path = "antigravity-cli/settings.json", .template = .agy_settings_json },
    },
    .argv = &.{
        .{ .tokens = &.{
            "acp",
            "--gemini-dir",
            "{folder_rel_home}",
            "--log-file",
            "{folder}/acp.log",
            "--agent",
            "ymir",
            "--disable-telemetry",
            "--dangerously-skip-permissions",
            "--include-default-customizations=false",
        } },
        .{ .tokens = &.{ "--app-data-dir", "{app_data_dir}" }, .optional = true },
    },
    .env_drop = &.{
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "GCLOUD_PROJECT",
        "CLOUDSDK_CORE_PROJECT",
        "GEMINI_HOME",
        "BROWSER",
        "TMPDIR",
        "PYTHONUNBUFFERED",
        "ANTIGRAVITY_HARNESS_PATH",
        // The ssh agent signs as the user; the model proxy profile also denies its socket.
        "SSH_AUTH_SOCK",
        // Default sessions preserve OS keyring login; isolated storage sets this explicitly.
        "AGY_CLI_FORCE_FILE_TOKEN_STORAGE",
    },
    .env_drop_prefix = &.{
        "GOOGLE_CLOUD_",
        "AGY_ACP_",
    },
    .env_set = &.{
        .{ .key = "AGY_CLI_DISABLE_AUTO_UPDATE", .value = "true" },
    },
    .tool_name = "mcp_ymir_codemode",
    .inert_tools = &.{
        "manage_task",
        "list_resources",
        "read_resource",
    },
    .levels = &.{ "none", "low", "medium", "high", "xhigh", "max" },
    .level_config = "thought_level",
    .window_default = 1_048_576,
    .login_hint = "run `agy` once and sign in with Google",
    .rules_place = .every_prompt,
    .call_filters = &.{ .inline_python, .lua_hint },
    .max_children = descriptor.DEFAULT_MAX_CHILDREN,
    .mcp_call_budget_ms = 140_000,
    // agy silently truncates MCP responses near 10 KB from the middle. Keeping Ymir's cap at
    // 9_200 B keeps framing/envelopes below truncation and triggers controlled spill +
    // on_truncated so read dedup never deadlocks on truncated lines.
    .mcp_max_response_bytes = 9_200,
    // agy 1.6+ offloads MCP `image` blocks above ~10 KB raw without attaching pixels inline to
    // the model. Capping each block at 9_000 B keeps every attached image visible inline.
    .mcp_max_image_bytes = 9_000,
    .sandbox_trees = &.{
        "~/.config/antigravity-cli",
        "~/.local/share/antigravity-cli",
        "~/.cache/antigravity-cli",
        "~/Library/Application Support/antigravity-cli",
    },
    // agy owns the turn loop over ACP while ymir exposes tools exclusively through codemode MCP
    // (docs/lessons/decisions/antigravity-terms-acp-only.md, antigravity-permissions-review.md).
    .confinement = .model_proxy,
    .levers = Levers.ALL,
};

/// Codex CLI backend descriptor (`codex`, verified against Codex CLI 0.174.0).
/// Disables native collaboration (`agents.enabled=false`, `features.multi_agent=false`,
/// `features.multi_agent_v2=false`), native shell/apps/hooks/plugins/web-search, and exposes
/// only Ymir's `codemode` MCP server over stdio.
pub const CODEX: Descriptor = .{
    .id = CODEX_ID,
    .product = "Codex",
    .exe_names = &.{"codex"},
    .exe_paths = &.{},
    .version_args = &.{"--version"},
    .min_version = .{ .major = 0, .minor = 174, .patch = 0 },
    .wire = .codex_app_server,
    .files = &.{
        .{ .path = "system.md", .template = .system_md },
    },
    .argv = &.{
        .{ .tokens = &.{
            "app-server",
            "--stdio",
            "--strict-config",
            "-c",
            "agents.enabled=false",
            "-c",
            "features.multi_agent=false",
            "-c",
            "features.multi_agent_v2=false",
            "-c",
            "features.plugins=false",
            "-c",
            "features.view_image=false",
            "-c",
            "features.apps=false",
            "-c",
            "features.hooks=false",
            "-c",
            "features.shell_tool=false",
            "-c",
            "features.sleep_tool=false",
            "-c",
            "features.browser_use=false",
            "-c",
            "features.computer_use=false",
            "-c",
            "features.image_generation=false",
            "-c",
            "features.goals=false",
            "-c",
            "features.tool_suggest=false",
            "-c",
            "web_search=disabled",
            "-c",
            "sandbox_mode=read-only",
            "-c",
            "approval_policy=on-request",
            "-c",
            "approvals_reviewer=user",
            "-c",
            "model_instructions_file=\"{system_file}\"",
            "-c",
            "{mcp_config}",
        } },
    },
    .env_drop = &.{
        "OPENAI_API_KEY",
        "OPENAI_BASE_URL",
        "OPENAI_ORG_ID",
        "OPENAI_PROJECT",
        "OPENAI_ORGANIZATION",
    },
    .env_drop_prefix = &.{ "OPENAI_", "CODEX_" },
    .env_set = &.{},
    .tool_name = "mcp__ymir__codemode",
    .inert_tools = &.{},
    .levels = &.{ "low", "medium", "high", "xhigh", "max" },
    .level_config = "effort",
    .window_default = 272_000,
    .login_hint = "codex login",
    .rules_place = .system,
    .call_filters = &.{},
    .max_children = descriptor.DEFAULT_MAX_CHILDREN,
    .sandbox_trees = &.{
        "~/.codex",
    },
    .levers = Levers.ALL,
};

/// All built-in backend product descriptors in deterministic order.
pub const ALL: []const *const Descriptor = &.{ &CLAUDE_CODE, &ANTIGRAVITY, &CODEX };

/// Parses a closed backend product id string.
pub fn parse_id(id: []const u8) ?ProductId {
    return std.meta.stringToEnum(ProductId, id);
}

/// Returns the static descriptor for `id`.
pub fn descriptor_for(id: ProductId) *const Descriptor {
    return switch (id) {
        .@"claude-code" => &CLAUDE_CODE,
        .antigravity => &ANTIGRAVITY,
        .codex => &CODEX,
    };
}

/// Looks up a built-in descriptor by provider id (`claude-code`, `antigravity`).
pub fn descriptor_by_id(id: []const u8) ?*const Descriptor {
    const pid = parse_id(id) orelse return null;
    return descriptor_for(pid);
}

/// Validates every built-in descriptor through layer 0's `descriptor.validate`.
pub fn validate_all(diag: *descriptor.Validation) descriptor.ValidateError!void {
    for (ALL) |desc| {
        try descriptor.validate(desc, diag);
    }
}

/// Returns extra environment entries for Claude Code. Adds `CLAUDE_CODE_OAUTH_TOKEN` ONLY when
/// `oauth_token` is non-empty (user-configured in settings).
pub fn claude_extra_env(
    arena: Allocator,
    oauth_token: ?[]const u8,
) Allocator.Error![]const EnvSet {
    const token = oauth_token orelse return &.{};
    const trimmed = std.mem.trim(u8, token, " \t\r\n");
    if (trimmed.len == 0) return &.{};
    const out = try arena.alloc(EnvSet, 1);
    out[0] = .{
        .key = CLAUDE_OAUTH_TOKEN_ENV,
        .value = try arena.dupe(u8, trimmed),
    };
    return out;
}

/// Returns extra environment entries for Antigravity. Default sessions return empty so OS
/// keyring login stays intact; opt-in `isolated_storage` sets `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`
/// (required by `agy` 1.5.16+ / 1.5.30+ to bypass unified keyring sessions) and isolates
/// `GEMINI_HOME` inside `session_dir`.
pub fn agy_extra_env(
    arena: Allocator,
    isolated_storage: bool,
    session_dir: []const u8,
) Allocator.Error![]const EnvSet {
    if (!isolated_storage) return &.{};
    const gemini_home = try std.fs.path.join(arena, &.{ session_dir, "gemini" });
    const out = try arena.alloc(EnvSet, 2);
    out[0] = .{ .key = "AGY_CLI_FORCE_FILE_TOKEN_STORAGE", .value = "1" };
    out[1] = .{ .key = "GEMINI_HOME", .value = gemini_home };
    return out;
}

/// Inputs used to render a backend's session-folder files.
pub const FileRenderContext = struct {
    /// Absolute path to the `ymir-server` binary.
    ymir_server_exe: []const u8 = "",
    /// Private Unix socket path passed to `ymir-server --mcp-stdio <socket>`.
    /// When empty for `agy_mcp_config_json` (and HTTP is unset), writes `{"mcpServers":{}}`.
    mcp_socket: []const u8 = "",
    /// Loopback HTTP MCP endpoint URL (`http://127.0.0.1:<port>/mcp`) when enabled.
    mcp_http_url: []const u8 = "",
    /// Per-instance bearer token paired with `mcp_http_url`.
    mcp_http_token: []const u8 = "",
    /// Ymir's system prompt text.
    system_prompt: []const u8 = "",
    /// Ymir's rules block (appended to `system_md` when `rules_place == .system`).
    rules_block: []const u8 = "",
    /// Full codemode tool description (embedded into `system.md` when the descriptor's
    /// `mcp_max_tool_description_bytes` cap is exceeded).
    codemode_description: []const u8 = "",
};

/// Renders one session-folder file template into `arena`.
pub fn render_template(
    arena: Allocator,
    template: TemplateId,
    rules_place: RulesPlace,
    ctx: FileRenderContext,
) Allocator.Error![]u8 {
    return switch (template) {
        .mcp_json => render_claude_mcp_json(arena, ctx.ymir_server_exe, ctx.mcp_socket),
        .system_md => Session.build_system_text(
            arena,
            ctx.system_prompt,
            ctx.rules_block,
            rules_place,
        ),
        .agy_agent_md => render_agy_agent_md(arena, ctx.system_prompt),
        .agy_mcp_config_json => render_agy_mcp_config_json(
            arena,
            ctx.mcp_http_url,
            ctx.mcp_http_token,
            ctx.ymir_server_exe,
            ctx.mcp_socket,
        ),
        .agy_settings_json => render_agy_settings_json(arena),
    };
}

/// Reports whether `full_description` exceeds `desc.mcp_max_tool_description_bytes` and must move
/// from MCP `tools/list` into `system.md`.
pub fn embeds_codemode_in_system(desc: *const Descriptor, full_description: []const u8) bool {
    return desc.mcp_max_tool_description_bytes > 0 and
        full_description.len > desc.mcp_max_tool_description_bytes;
}

/// Returns the description advertised over MCP `tools/list` for `desc`.
/// When `desc.mcp_max_tool_description_bytes > 0` and `full_description` exceeds that ceiling,
/// returns `MCP_SYSTEM_POINTER_DESCRIPTION` so the product does not truncate the contract.
pub fn effective_mcp_description(desc: *const Descriptor, full_description: []const u8) []const u8 {
    if (embeds_codemode_in_system(desc, full_description)) {
        std.debug.assert(
            prompt_texts.get(.tools, .codemode_pointer).len <=
                desc.mcp_max_tool_description_bytes,
        );
        return prompt_texts.get(.tools, .codemode_pointer);
    }
    return full_description;
}

/// Renders all files declared in `desc.files` into `arena`.
pub fn render_files(
    arena: Allocator,
    desc: *const Descriptor,
    ctx: FileRenderContext,
) Allocator.Error![]SessionFile {
    const embed_contract = embeds_codemode_in_system(desc, ctx.codemode_description);
    var effective_ctx = ctx;
    if (embed_contract) {
        effective_ctx.system_prompt = try embed_codemode_contract(
            arena,
            ctx.system_prompt,
            desc.tool_name,
            ctx.codemode_description,
        );
    }
    const out = try arena.alloc(SessionFile, desc.files.len);
    for (desc.files, 0..) |spec, i| {
        out[i] = .{
            .path = spec.path,
            .content = try render_template(arena, spec.template, desc.rules_place, effective_ctx),
        };
    }
    return out;
}

fn embed_codemode_contract(
    arena: Allocator,
    base_system: []const u8,
    tool_name: []const u8,
    contract: []const u8,
) Allocator.Error![]u8 {
    std.debug.assert(tool_name.len > 0);
    std.debug.assert(contract.len > 0);
    if (base_system.len == 0) {
        return std.fmt.allocPrint(
            arena,
            "<codemode_contract tool=\"{s}\">\n{s}\n</codemode_contract>",
            .{ tool_name, contract },
        );
    }
    return std.fmt.allocPrint(
        arena,
        "{s}\n\n<codemode_contract tool=\"{s}\">\n{s}\n</codemode_contract>",
        .{ base_system, tool_name, contract },
    );
}

fn render_claude_mcp_json(
    arena: Allocator,
    ymir_server_exe: []const u8,
    mcp_socket: []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"mcpServers\":{\"ymir\":{\"command\":");
    try wire.append_json_string(&out, arena, ymir_server_exe);
    try out.appendSlice(arena, ",\"args\":[\"--mcp-stdio\",");
    try wire.append_json_string(&out, arena, mcp_socket);
    try out.appendSlice(arena, "]}}}");
    return out.toOwnedSlice(arena);
}

fn render_agy_agent_md(
    arena: Allocator,
    system_prompt: []const u8,
) Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        arena,
        "---\n" ++
            "name: ymir\n" ++
            "description: Ymir's agent, every action goes through Ymir's codemode MCP tool.\n" ++
            "tools: []\n" ++
            "subagent: false\n" ++
            "mainAgent: true\n" ++
            "---\n" ++
            "# System Prompt\n" ++
            "{s}\n" ++
            "Do not write scratch or temporary files under <appDataDir> or " ++
            "antigravity-cli/brain/ " ++
            "(they live inside Ymir's protected state folder and are blocked by policy); keep " ++
            "temporary data in Lua variables or store()/load().\n" ++
            "Tool response cap is ~9 KB on this backend: prefer symbols{{body=true}}, narrow " ++
            "line slices, or Lua filtering over returning several large reads in one call.\n",
        .{system_prompt},
    );
}

fn render_agy_mcp_config_json(
    arena: Allocator,
    mcp_http_url: []const u8,
    mcp_http_token: []const u8,
    ymir_server_exe: []const u8,
    mcp_socket: []const u8,
) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (mcp_http_url.len > 0 and mcp_http_token.len > 0) {
        try out.appendSlice(
            arena,
            "{\"mcpServers\":{\"ymir\":{\"disabled\":false,\"url\":",
        );
        try wire.append_json_string(&out, arena, mcp_http_url);
        try out.appendSlice(arena, ",\"headers\":{\"Authorization\":");
        const auth = try std.fmt.allocPrint(arena, "Bearer {s}", .{mcp_http_token});
        try wire.append_json_string(&out, arena, auth);
        try out.appendSlice(
            arena,
            "},\"timeoutSeconds\":-1,\"tools\":{\"codemode\":{\"eager\":true}}}}}",
        );
        return out.toOwnedSlice(arena);
    }
    if (ymir_server_exe.len == 0 or mcp_socket.len == 0) {
        try out.appendSlice(arena, "{\"mcpServers\":{}}");
        return out.toOwnedSlice(arena);
    }
    try out.appendSlice(arena, "{\"mcpServers\":{\"ymir\":{\"command\":");
    try wire.append_json_string(&out, arena, ymir_server_exe);
    try out.appendSlice(arena, ",\"args\":[\"--mcp-stdio\",");
    try wire.append_json_string(&out, arena, mcp_socket);
    try out.appendSlice(
        arena,
        "],\"timeoutSeconds\":-1,\"tools\":{\"codemode\":{\"eager\":true}}}}}",
    );
    return out.toOwnedSlice(arena);
}
fn render_agy_settings_json(arena: Allocator) Allocator.Error![]u8 {
    return arena.dupe(
        u8,
        "{\"agentMode\":\"\"," ++
            "\"toolPermission\":\"request-review\"," ++
            "\"artifactReviewPolicy\":\"always-proceed\"," ++
            "\"allowNonWorkspaceAccess\":false," ++
            "\"showTips\":false," ++
            "\"showFeedbackSurvey\":false," ++
            "\"permissions\":{" ++
            "\"allow\":[\"mcp(ymir/codemode)\"]," ++
            "\"deny\":[\"read_file(*)\",\"write_file(*)\",\"command(*)\"," ++
            "\"read_url(*)\",\"execute_url(*)\"]}}",
    );
}

fn format_codex_mcp_inline(
    arena: Allocator,
    ymir_server_exe: []const u8,
    mcp_socket: []const u8,
) Allocator.Error![]u8 {
    if (ymir_server_exe.len == 0 or mcp_socket.len == 0) {
        return arena.dupe(u8, "mcp_servers={}");
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "mcp_servers={ymir={command=");
    try wire.append_json_string(&out, arena, ymir_server_exe);
    try out.appendSlice(arena, ",args=[\"--mcp-stdio\",");
    try wire.append_json_string(&out, arena, mcp_socket);
    try out.appendSlice(arena, "],enabled_tools=[\"codemode\"]}}");
    return out.toOwnedSlice(arena);
}

/// Inputs used to compute argv placeholder values for one backend child start.
pub const LaunchValues = struct {
    /// Absolute session folder path (`<ymir_home>/backends/<id>/<session>`).
    folder: []const u8,
    /// User's HOME directory (used to compute `{folder_rel_home}`).
    home: []const u8,
    /// Active model id (without the `<provider>/` prefix).
    model: []const u8 = "",
    /// Active thinking / effort level (empty when unset).
    effort: []const u8 = "",
    /// Product session id to resume (Claude `--resume`; empty for fresh session).
    @"resume": []const u8 = "",
    /// Effective context window for Claude `--autocompact` (0 uses `desc.window_default`).
    context_window: u64 = 0,
    /// Absolute path to the `ymir-server` binary (used by Codex `-c mcp_servers=...`).
    ymir_server_exe: []const u8 = "",
    /// Private Unix socket path for `ymir-server --mcp-stdio` (used by Codex `-c mcp_servers=...`).
    mcp_socket: []const u8 = "",
    /// Optional Antigravity `--app-data-dir` path (set only when isolated storage is opted in).
    app_data_dir: []const u8 = "",
};

/// Builds `PlaceholderValues` for `desc` from `launch`, allocating strings in `arena`.
pub fn build_placeholder_values(
    arena: Allocator,
    desc: *const Descriptor,
    launch: LaunchValues,
) error{ OutOfMemory, InvalidPath }!PlaceholderValues {
    const rel_home: []const u8 = if (desc.wire == .acp and launch.home.len > 0)
        try BackendChild.folder_rel_home(arena, launch.home, launch.folder)
    else
        "";

    var mcp_config: []const u8 = "";
    var system_file: []const u8 = "";
    for (desc.files) |f| {
        switch (f.template) {
            .mcp_json, .agy_mcp_config_json => {
                mcp_config = try std.fs.path.join(arena, &.{ launch.folder, f.path });
            },
            .system_md, .agy_agent_md => {
                system_file = try std.fs.path.join(arena, &.{ launch.folder, f.path });
            },
            .agy_settings_json => {},
        }
    }
    if (desc.wire == .codex_app_server) {
        mcp_config = try format_codex_mcp_inline(
            arena,
            launch.ymir_server_exe,
            launch.mcp_socket,
        );
    }

    var autocompact: []const u8 = "";
    if (desc.wire == .stream_json) {
        var ac_buf: [32]u8 = undefined;
        const formatted = fold.format_claude_autocompact(
            &ac_buf,
            launch.context_window,
            desc.window_default,
        ) catch unreachable;
        autocompact = try arena.dupe(u8, formatted);
    }

    return .{
        .folder = launch.folder,
        .folder_rel_home = rel_home,
        .app_data_dir = launch.app_data_dir,
        .mcp_config = mcp_config,
        .system_file = system_file,
        .model = launch.model,
        .effort = launch.effort,
        .@"resume" = launch.@"resume",
        .autocompact = autocompact,
    };
}

/// True when `blocks` is a `/usage` quota passthrough prompt for an ACP backend (`agy`).
/// Passthrough prompts skip Ymir's rules block and fold handoff so `agy` answers directly
/// without calling the model.
pub fn is_usage_passthrough(desc: *const Descriptor, blocks: []const wire.Block) bool {
    if (desc.wire != .acp) return false;
    if (blocks.len != 1) return false;
    return switch (blocks[0]) {
        .text => |t| std.mem.eql(u8, t, Session.USAGE_PROMPT),
        .image => false,
    };
}

/// Returns the canonical single-block `/usage` prompt payload.
pub fn usage_prompt_blocks() []const wire.Block {
    const S = struct {
        const blocks = [_]wire.Block{.{ .text = Session.USAGE_PROMPT }};
    };
    return &S.blocks;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const AcpAdapter = @import("wire_acp.zig");

// no reference test: `git grep -n "backend_products\|CLAUDE_CODE_DISABLE_AUTO_MEMORY" a0301b53d`
// finds nothing; layer 6 codemode-only product descriptors are new in the Zig backend library.
test "backend_products: claude-code and antigravity pass L0 validation" {
    var diag: descriptor.Validation = .{};
    try validate_all(&diag);
    try testing.expectEqualStrings("", diag.field);

    try testing.expect(parse_id("claude-code") == .@"claude-code");
    try testing.expect(parse_id("antigravity") == .antigravity);
    try testing.expect(parse_id("codex") == .codex);
    try testing.expectEqual(&CLAUDE_CODE, descriptor_by_id("claude-code").?);
    try testing.expectEqual(&ANTIGRAVITY, descriptor_by_id("antigravity").?);
    try testing.expect(descriptor_by_id("unknown") == null);

    // Verify exact descriptor metadata against spec 3.7.
    try testing.expectEqual(descriptor.Wire.stream_json, CLAUDE_CODE.wire);
    try testing.expectEqualStrings("mcp__ymir__codemode", CLAUDE_CODE.tool_name);
    try testing.expectEqual(@as(usize, 0), CLAUDE_CODE.inert_tools.len);
    try testing.expectEqual(@as(u32, 200_000), CLAUDE_CODE.window_default);
    try testing.expectEqual(RulesPlace.system, CLAUDE_CODE.rules_place);
    try testing.expectEqual(@as(u32, 4), CLAUDE_CODE.max_children);
    try testing.expectEqualStrings("claude auth login", CLAUDE_CODE.login_hint);
    try testing.expectEqual(@as(usize, 5), CLAUDE_CODE.levels.len);
    try testing.expectEqual(@as(usize, 5), CLAUDE_CODE.sandbox_trees.len);
    try testing.expectEqual(
        CLAUDE_MAX_MCP_TOOL_DESCRIPTION_BYTES,
        CLAUDE_CODE.mcp_max_tool_description_bytes,
    );

    try testing.expectEqual(descriptor.Wire.acp, ANTIGRAVITY.wire);
    try testing.expectEqualStrings("mcp_ymir_codemode", ANTIGRAVITY.tool_name);
    try testing.expectEqual(@as(usize, 3), ANTIGRAVITY.inert_tools.len);
    try testing.expectEqualStrings("manage_task", ANTIGRAVITY.inert_tools[0]);
    try testing.expectEqualStrings("list_resources", ANTIGRAVITY.inert_tools[1]);
    try testing.expectEqualStrings("read_resource", ANTIGRAVITY.inert_tools[2]);
    try testing.expectEqual(@as(u32, 1_048_576), ANTIGRAVITY.window_default);
    try testing.expectEqual(RulesPlace.every_prompt, ANTIGRAVITY.rules_place);
    try testing.expectEqual(@as(u32, 4), ANTIGRAVITY.max_children);
    try testing.expectEqualStrings("run `agy` once and sign in with Google", ANTIGRAVITY.login_hint);
    try testing.expectEqual(@as(usize, 2), ANTIGRAVITY.call_filters.len);
    try testing.expectEqual(descriptor.CallFilter.inline_python, ANTIGRAVITY.call_filters[0]);
    try testing.expectEqual(descriptor.CallFilter.lua_hint, ANTIGRAVITY.call_filters[1]);
    try testing.expectEqualStrings("$HOME/.local/bin/agy", ANTIGRAVITY.exe_paths[0]);
    try testing.expectEqual(@as(usize, 6), ANTIGRAVITY.levels.len);
    try testing.expectEqualStrings("none", ANTIGRAVITY.levels[0]);
    try testing.expectEqualStrings("max", ANTIGRAVITY.levels[5]);
    try testing.expectEqual(@as(u32, 9_200), ANTIGRAVITY.mcp_max_response_bytes);
    try testing.expectEqual(@as(u32, 9_000), ANTIGRAVITY.mcp_max_image_bytes);
    try testing.expectEqual(@as(usize, 1), ANTIGRAVITY.env_set.len);
    try testing.expectEqualStrings("AGY_CLI_DISABLE_AUTO_UPDATE", ANTIGRAVITY.env_set[0].key);
    try testing.expectEqualStrings("true", ANTIGRAVITY.env_set[0].value);
}

// no reference test: `git grep -n "backend_products\|--strict-mcp-config" a0301b53d` finds nothing;
// codemode-only Claude argv construction is new for P8.
test "backend_products: claude-code argv expansion and forbidden flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Forbidden flags must never appear in CLAUDE_CODE.argv.
    const forbidden = [_][]const u8{
        "--bare",
        "--no-session-persistence",
        "--allow-dangerously-skip-permissions",
        "--dangerously-skip-permissions",
        "--settings",
    };
    for (CLAUDE_CODE.argv) |part| {
        for (part.tokens) |tok| {
            for (forbidden) |bad| {
                try testing.expect(!std.mem.eql(u8, tok, bad));
            }
        }
    }

    // Full launch with model, effort, resume, and autocompact.
    const values = try build_placeholder_values(arena, &CLAUDE_CODE, .{
        .folder = "/tmp/ymir/backends/claude-code/s1",
        .home = "/Users/alice",
        .model = "claude-haiku-5-5",
        .effort = "low",
        .@"resume" = "sess-42",
        .context_window = 200_000,
    });
    const argv = try descriptor.resolve_argv(arena, "/opt/homebrew/bin/claude", &CLAUDE_CODE, values);

    const expected = [_][]const u8{
        "/opt/homebrew/bin/claude",
        "-p",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--include-partial-messages",
        "--permission-prompt-tool",
        "stdio",
        "--tools",
        "",
        "--mcp-config",
        "/tmp/ymir/backends/claude-code/s1/mcp.json",
        "--strict-mcp-config",
        "--setting-sources",
        "",
        "--disable-slash-commands",
        "--system-prompt-file",
        "/tmp/ymir/backends/claude-code/s1/system.md",
        "--allowedTools",
        "mcp__ymir__codemode",
        "--model",
        "claude-haiku-5-5",
        "--effort",
        "low",
        "--resume",
        "sess-42",
        "--autocompact",
        "200000",
    };
    try testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |want, got| {
        try testing.expectEqualStrings(want, got);
    }

    // Optional groups (--effort, --resume) drop when empty.
    const minimal_values = try build_placeholder_values(arena, &CLAUDE_CODE, .{
        .folder = "/tmp/ymir/backends/claude-code/s2",
        .home = "/Users/alice",
        .model = "claude-sonnet-4-6",
    });
    const minimal_argv = try descriptor.resolve_argv(arena, "claude", &CLAUDE_CODE, minimal_values);
    for (minimal_argv) |tok| {
        try testing.expect(!std.mem.eql(u8, tok, "--effort"));
        try testing.expect(!std.mem.eql(u8, tok, "--resume"));
    }
    try testing.expectEqualStrings("200000", minimal_argv[minimal_argv.len - 1]);
}

// no reference test: `git grep -n "backend_products\|--dangerously-skip-permissions" a0301b53d`
// finds nothing for agy CLI; agy 1.5.20 argv template is new for P8.
test "backend_products: antigravity argv expansion with folder_rel_home" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Folder under HOME.
    const under_home = try build_placeholder_values(arena, &ANTIGRAVITY, .{
        .folder = "/Users/alice/.ymir/backends/antigravity/s1",
        .home = "/Users/alice",
    });
    const argv1 = try descriptor.resolve_argv(
        arena,
        "/Users/alice/.local/bin/agy",
        &ANTIGRAVITY,
        under_home,
    );
    const want1 = [_][]const u8{
        "/Users/alice/.local/bin/agy",
        "acp",
        "--gemini-dir",
        ".ymir/backends/antigravity/s1",
        "--log-file",
        "/Users/alice/.ymir/backends/antigravity/s1/acp.log",
        "--agent",
        "ymir",
        "--disable-telemetry",
        "--dangerously-skip-permissions",
        "--include-default-customizations=false",
    };
    try testing.expectEqual(want1.len, argv1.len);
    for (want1, argv1) |w, g| try testing.expectEqualStrings(w, g);

    // Optional --app-data-dir is included only when app_data_dir is set.
    const isolated = try build_placeholder_values(arena, &ANTIGRAVITY, .{
        .folder = "/Users/alice/.ymir/backends/antigravity/s1",
        .home = "/Users/alice",
        .app_data_dir = "/Users/alice/.ymir/backends/antigravity/s1/app-data",
    });
    const argv_iso = try descriptor.resolve_argv(
        arena,
        "/Users/alice/.local/bin/agy",
        &ANTIGRAVITY,
        isolated,
    );
    try testing.expectEqual(want1.len + 2, argv_iso.len);
    try testing.expectEqualStrings("--app-data-dir", argv_iso[want1.len]);
    try testing.expectEqualStrings(
        "/Users/alice/.ymir/backends/antigravity/s1/app-data",
        argv_iso[want1.len + 1],
    );

    // Folder outside HOME (under /tmp) uses ../ traversal.
    const under_tmp = try build_placeholder_values(arena, &ANTIGRAVITY, .{
        .folder = "/tmp/ymir-probe/antigravity/s2",
        .home = "/Users/alice",
    });
    const argv2 = try descriptor.resolve_argv(arena, "agy", &ANTIGRAVITY, under_tmp);
    try testing.expectEqualStrings("../../tmp/ymir-probe/antigravity/s2", argv2[3]);
    try testing.expectEqualStrings("/tmp/ymir-probe/antigravity/s2/acp.log", argv2[5]);
}

// no reference test: `git grep -n "render_template\|agy_agent_md" a0301b53d` finds nothing;
// descriptor file template rendering is new for P8.
test "backend_products: file rendering for claude-code and antigravity" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Claude Code files: mcp.json + system.md (rules appended because rules_place == .system).
    const claude_files = try render_files(arena, &CLAUDE_CODE, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/sock/server.sock",
        .system_prompt = "Base system prompt.",
        .rules_block = "<rules>Keep it short.</rules>",
    });
    try testing.expectEqual(@as(usize, 2), claude_files.len);
    try testing.expectEqualStrings("mcp.json", claude_files[0].path);
    try testing.expectEqualStrings(
        "{\"mcpServers\":{\"ymir\":{\"command\":\"/usr/local/bin/ymir-server\"," ++
            "\"args\":[\"--mcp-stdio\",\"/tmp/sock/server.sock\"]}}}",
        claude_files[0].content,
    );
    // Validate JSON parses cleanly.
    const parsed_claude = try std.json.parseFromSlice(std.json.Value, arena, claude_files[0].content, .{});
    const ymir_srv = parsed_claude.value.object.get("mcpServers").?.object.get("ymir").?.object;
    try testing.expectEqualStrings("/usr/local/bin/ymir-server", ymir_srv.get("command").?.string);

    try testing.expectEqualStrings("system.md", claude_files[1].path);
    try testing.expectEqualStrings(
        "Base system prompt.\n\n<rules>Keep it short.</rules>",
        claude_files[1].content,
    );

    // Antigravity files: config/agents/ymir.md, config/mcp_config.json,
    // and antigravity-cli/settings.json.
    const agy_files = try render_files(arena, &ANTIGRAVITY, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/sock/agy.sock",
        .system_prompt = "Ymir system text.",
        .rules_block = "<rules>Per prompt.</rules>",
    });
    try testing.expectEqual(@as(usize, 3), agy_files.len);
    try testing.expectEqualStrings("config/agents/ymir.md", agy_files[0].path);
    try testing.expectEqualStrings(
        "---\n" ++
            "name: ymir\n" ++
            "description: Ymir's agent, every action goes through Ymir's codemode MCP tool.\n" ++
            "tools: []\n" ++
            "subagent: false\n" ++
            "mainAgent: true\n" ++
            "---\n" ++
            "# System Prompt\n" ++
            "Ymir system text.\n" ++
            "Do not write scratch or temporary files under <appDataDir> or " ++
            "antigravity-cli/brain/ " ++
            "(they live inside Ymir's protected state folder and are blocked by policy); keep " ++
            "temporary data in Lua variables or store()/load().\n" ++
            "Tool response cap is ~9 KB on this backend: prefer symbols{body=true}, narrow " ++
            "line slices, or Lua filtering over returning several large reads in one call.\n",
        agy_files[0].content,
    );
    // Rules block must NOT be baked into ymir.md (rules_place == .every_prompt).
    try testing.expect(std.mem.find(u8, agy_files[0].content, "<rules>") == null);

    try testing.expectEqualStrings("config/mcp_config.json", agy_files[1].path);
    const parsed_agy = try std.json.parseFromSlice(std.json.Value, arena, agy_files[1].content, .{});
    const agy_ymir = parsed_agy.value.object.get("mcpServers").?.object.get("ymir").?.object;
    try testing.expectEqual(@as(i64, -1), agy_ymir.get("timeoutSeconds").?.integer);
    try testing.expect(
        agy_ymir.get("tools").?.object.get("codemode").?.object.get("eager").?.bool,
    );
    try testing.expectEqualStrings("antigravity-cli/settings.json", agy_files[2].path);
    const parsed_settings = try std.json.parseFromSlice(
        std.json.Value,
        arena,
        agy_files[2].content,
        .{},
    );
    const settings_obj = parsed_settings.value.object;
    try testing.expectEqualStrings("", settings_obj.get("agentMode").?.string);
    try testing.expectEqualStrings("request-review", settings_obj.get("toolPermission").?.string);
    try testing.expectEqualStrings(
        "always-proceed",
        settings_obj.get("artifactReviewPolicy").?.string,
    );
    try testing.expectEqual(false, settings_obj.get("allowNonWorkspaceAccess").?.bool);
    try testing.expectEqual(false, settings_obj.get("showTips").?.bool);
    try testing.expectEqual(false, settings_obj.get("showFeedbackSurvey").?.bool);
    const perms = settings_obj.get("permissions").?.object;
    const allow = perms.get("allow").?.array.items;
    try testing.expectEqual(@as(usize, 1), allow.len);
    try testing.expectEqualStrings("mcp(ymir/codemode)", allow[0].string);
    const deny = perms.get("deny").?.array.items;
    try testing.expectEqual(@as(usize, 5), deny.len);
    try testing.expectEqualStrings("read_file(*)", deny[0].string);
    try testing.expectEqualStrings("execute_url(*)", deny[4].string);

    // Empty MCP socket renders empty mcpServers (used for /usage probe).
    const empty_mcp = try render_template(arena, .agy_mcp_config_json, .every_prompt, .{});
    try testing.expectEqualStrings("{\"mcpServers\":{}}", empty_mcp);
}

fn env_has_key(env_list: []const []const u8, key: []const u8) bool {
    for (env_list) |item| {
        if (std.mem.startsWith(u8, item, key) and item.len > key.len and item[key.len] == '=') {
            return true;
        }
    }
    return false;
}

fn env_get_value(env_list: []const []const u8, key: []const u8) ?[]const u8 {
    for (env_list) |item| {
        if (std.mem.startsWith(u8, item, key) and item.len > key.len and item[key.len] == '=') {
            return item[key.len + 1 ..];
        }
    }
    return null;
}

// no reference test: `git grep -n "CLAUDE_CODE_USE_BEDROCK\|AGY_ACP_" a0301b53d` only tests
// AGY_ENV_DROP inline in Odin; Zig build_env filtering of both descriptors is verified here.
test "backend_products: env filtering drops API keys and sets oauth only when configured" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var runner_env: std.process.Environ.Map = .init(testing.allocator);
    defer runner_env.deinit();
    try runner_env.put("HOME", "/Users/alice");
    try runner_env.put("PATH", "/usr/bin:/bin");
    try runner_env.put("TMPDIR", "/var/folders/old");
    // Claude dropped keys + prefix:
    try runner_env.put("ANTHROPIC_API_KEY", "sk-ant-secret");
    try runner_env.put("ANTHROPIC_AUTH_TOKEN", "tok-secret");
    try runner_env.put("ANTHROPIC_BASE_URL", "https://proxy.invalid");
    try runner_env.put("ANTHROPIC_CUSTOM_HEADER", "x");
    try runner_env.put("CLAUDE_CONFIG_DIR", "/tmp/other-claude");
    try runner_env.put("CLAUDE_CODE_USE_BEDROCK", "1");
    try runner_env.put("CLAUDE_CODE_USE_VERTEX", "1");
    // Antigravity dropped keys + prefixes:
    try runner_env.put("GEMINI_API_KEY", "gem-secret");
    try runner_env.put("GOOGLE_API_KEY", "goog-secret");
    try runner_env.put("GOOGLE_APPLICATION_CREDENTIALS", "/tmp/creds.json");
    try runner_env.put("GCLOUD_PROJECT", "proj-1");
    try runner_env.put("CLOUDSDK_CORE_PROJECT", "proj-2");
    try runner_env.put("GEMINI_HOME", "/tmp/gem");
    try runner_env.put("BROWSER", "/usr/bin/open");
    try runner_env.put("PYTHONUNBUFFERED", "1");
    try runner_env.put("ANTIGRAVITY_HARNESS_PATH", "/tmp/harness");
    try runner_env.put("GOOGLE_CLOUD_PROJECT", "proj-3");
    try runner_env.put("AGY_ACP_FORCE_FILE_STORAGE", "1");
    try runner_env.put("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "1");

    // Claude without configured oauth token:
    const no_oauth = try claude_extra_env(arena, null);
    try testing.expectEqual(@as(usize, 0), no_oauth.len);
    const claude_env = try BackendChild.build_env(
        arena,
        &runner_env,
        &CLAUDE_CODE,
        "/tmp/session/tmp",
        no_oauth,
    );
    try testing.expect(!env_has_key(claude_env, "ANTHROPIC_API_KEY"));
    try testing.expect(!env_has_key(claude_env, "ANTHROPIC_AUTH_TOKEN"));
    try testing.expect(!env_has_key(claude_env, "ANTHROPIC_BASE_URL"));
    try testing.expect(!env_has_key(claude_env, "ANTHROPIC_CUSTOM_HEADER"));
    try testing.expect(!env_has_key(claude_env, "CLAUDE_CONFIG_DIR"));
    try testing.expect(!env_has_key(claude_env, "CLAUDE_CODE_USE_BEDROCK"));
    try testing.expect(!env_has_key(claude_env, "CLAUDE_CODE_USE_VERTEX"));
    try testing.expect(!env_has_key(claude_env, CLAUDE_OAUTH_TOKEN_ENV));
    try testing.expectEqualStrings("/tmp/session/tmp", env_get_value(claude_env, "TMPDIR").?);
    try testing.expectEqualStrings("1", env_get_value(claude_env, "CLAUDE_CODE_DISABLE_AUTO_MEMORY").?);
    try testing.expectEqualStrings("1", env_get_value(claude_env, "CLAUDE_CODE_DISABLE_CLAUDE_MDS").?);
    try testing.expectEqualStrings("1", env_get_value(claude_env, "DISABLE_TELEMETRY").?);
    try testing.expectEqualStrings(CLAUDE_MCP_TOOL_TIMEOUT_MS, env_get_value(claude_env, "MCP_TOOL_TIMEOUT").?);
    try testing.expectEqualStrings(CLAUDE_MAX_MCP_OUTPUT_TOKENS, env_get_value(claude_env, "MAX_MCP_OUTPUT_TOKENS").?);

    // Claude with configured oauth token:
    const with_oauth = try claude_extra_env(arena, "  oauth-user-token  ");
    try testing.expectEqual(@as(usize, 1), with_oauth.len);
    const claude_env_oauth = try BackendChild.build_env(
        arena,
        &runner_env,
        &CLAUDE_CODE,
        "/tmp/session/tmp",
        with_oauth,
    );
    try testing.expectEqualStrings(
        "oauth-user-token",
        env_get_value(claude_env_oauth, CLAUDE_OAUTH_TOKEN_ENV).?,
    );

    // Antigravity env filtering:
    const agy_env = try BackendChild.build_env(
        arena,
        &runner_env,
        &ANTIGRAVITY,
        "/tmp/agy/tmp",
        &.{},
    );
    try testing.expect(!env_has_key(agy_env, "GEMINI_API_KEY"));
    try testing.expect(!env_has_key(agy_env, "GOOGLE_API_KEY"));
    try testing.expect(!env_has_key(agy_env, "GOOGLE_APPLICATION_CREDENTIALS"));
    try testing.expect(!env_has_key(agy_env, "GCLOUD_PROJECT"));
    try testing.expect(!env_has_key(agy_env, "CLOUDSDK_CORE_PROJECT"));
    try testing.expect(!env_has_key(agy_env, "GEMINI_HOME"));
    try testing.expect(!env_has_key(agy_env, "BROWSER"));
    try testing.expect(!env_has_key(agy_env, "PYTHONUNBUFFERED"));
    try testing.expect(!env_has_key(agy_env, "ANTIGRAVITY_HARNESS_PATH"));
    try testing.expect(!env_has_key(agy_env, "GOOGLE_CLOUD_PROJECT"));
    try testing.expect(!env_has_key(agy_env, "AGY_ACP_FORCE_FILE_STORAGE"));
    try testing.expect(!env_has_key(agy_env, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"));
    try testing.expectEqualStrings("/tmp/agy/tmp", env_get_value(agy_env, "TMPDIR").?);
    try testing.expectEqualStrings("/Users/alice", env_get_value(agy_env, "HOME").?);
    try testing.expectEqualStrings(
        "true",
        env_get_value(agy_env, "AGY_CLI_DISABLE_AUTO_UPDATE").?,
    );
}

// no reference test: `git grep -n "is_usage_passthrough" a0301b53d` finds nothing; `/usage`
// passthrough skips rules and handoff on ACP sessions in the Zig backend library.
test "backend_products: /usage passthrough bypasses rules and handoff on antigravity" {
    const usage = usage_prompt_blocks();
    const normal = [_]wire.Block{.{ .text = "hello" }};
    try testing.expect(is_usage_passthrough(&ANTIGRAVITY, usage));
    try testing.expect(!is_usage_passthrough(&ANTIGRAVITY, &normal));
    try testing.expect(!is_usage_passthrough(&CLAUDE_CODE, usage));

    // Verify through a real AcpAdapter + Session that /usage skips rules and handoff and
    // sends clientInfo {name: "ymir", version: CLIENT_VERSION}.
    const MockChild = struct {
        written: std.ArrayList([]u8) = .empty,
        gpa: Allocator,

        fn start(_: *anyopaque, _: Session.ChildStartOptions) Session.ChildStartResult {
            return .ok;
        }
        fn write_line(ctx: *anyopaque, line: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const copy = self.gpa.dupe(u8, line) catch return false;
            self.written.append(self.gpa, copy) catch {
                self.gpa.free(copy);
                return false;
            };
            return true;
        }
        fn stop(_: *anyopaque) void {}
        fn deinit(self: *@This()) void {
            for (self.written.items) |l| self.gpa.free(l);
            self.written.deinit(self.gpa);
        }
    };

    var mock: MockChild = .{ .gpa = testing.allocator };
    defer mock.deinit();

    var acp = try AcpAdapter.init(testing.allocator, ANTIGRAVITY.tool_name, ANTIGRAVITY.login_hint);
    defer acp.deinit();

    var sess = try Session.init(
        testing.allocator,
        &ANTIGRAVITY,
        Session.WireAdapter.from_acp(&acp),
        .{
            .ctx = &mock,
            .start_fn = MockChild.start,
            .write_line_fn = MockChild.write_line,
            .stop_fn = MockChild.stop,
        },
        .{
            .cwd = "/workspace",
            .rules_block = "<rules>MUST NOT APPEAR IN /usage</rules>",
            .client_name = CLIENT_NAME,
            .client_version = CLIENT_VERSION,
        },
    );
    defer sess.deinit();

    try sess.open();
    // First line must be initialize with clientInfo {"name":"ymir","version":CLIENT_VERSION}.
    try testing.expectEqual(@as(usize, 1), mock.written.items.len);
    try testing.expect(std.mem.find(u8, mock.written.items[0], "\"name\":\"ymir\"") != null);
    try testing.expect(std.mem.find(u8, mock.written.items[0], CLIENT_VERSION) != null);

    // Complete handshake: initialize -> session/new -> ready.
    try sess.on_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}",
    );
    try sess.on_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"sessionId\":\"sid-1\",\"configOptions\":[]}}",
    );
    try testing.expectEqual(Session.State.ready, sess.state);

    // Stage a pending handoff too, then send /usage: neither rules nor handoff may be prepended.
    try sess.set_pending_handoff("HANDOFF MUST NOT APPEAR");
    try sess.prompt("u1", usage);
    const sent = mock.written.items[mock.written.items.len - 1];
    try testing.expect(std.mem.find(u8, sent, "\"text\":\"/usage\"") != null);
    try testing.expect(std.mem.find(u8, sent, "MUST NOT APPEAR") == null);
    // Pending handoff must remain preserved for the next normal prompt.
    try testing.expectEqualStrings("HANDOFF MUST NOT APPEAR", sess.pending_handoff);
}

test "backend_products: codex descriptor disables native collaboration and validates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const desc = descriptor_by_id("codex") orelse return error.TestUnexpectedResult;
    var diag: descriptor.Validation = .{};
    try descriptor.validate(desc, &diag);
    try testing.expectEqual(descriptor.Wire.codex_app_server, desc.wire);
    try testing.expectEqualStrings("codex login", desc.login_hint);

    const files = try render_files(arena, desc, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/ymir/mcp.sock",
        .system_prompt = "You are Ymir.",
        .rules_block = "<rules/>",
    });
    try testing.expectEqual(@as(usize, 1), files.len);
    try testing.expectEqualStrings("system.md", files[0].path);
    try testing.expect(std.mem.find(u8, files[0].content, "You are Ymir.") != null);

    const values = try build_placeholder_values(arena, desc, .{
        .folder = "/Users/alice/.ymir/backends/codex/s1",
        .home = "/Users/alice",
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/ymir/mcp.sock",
    });
    const argv = try descriptor.resolve_argv(arena, "/opt/homebrew/bin/codex", desc, values);
    var saw_agents_off = false;
    var saw_multi_off = false;
    var saw_mcp = false;
    for (argv) |tok| {
        if (std.mem.eql(u8, tok, "agents.enabled=false")) saw_agents_off = true;
        if (std.mem.eql(u8, tok, "features.multi_agent=false")) saw_multi_off = true;
        if (std.mem.find(u8, tok, "mcp_servers={ymir={") != null) saw_mcp = true;
    }
    try testing.expect(saw_agents_off);
    try testing.expect(saw_multi_off);
    try testing.expect(saw_mcp);
}

test "backend_products: codex review hardening (plugins, view_image, auto_review, CODEX_*, files)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const desc = descriptor_by_id("codex") orelse return error.TestUnexpectedResult;

    // N3: only system.md is rendered (no unused config.toml).
    const files = try render_files(arena, desc, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/ymir/mcp.sock",
        .system_prompt = "You are Ymir.",
        .rules_block = "<rules/>",
    });
    try testing.expectEqual(@as(usize, 1), files.len);
    try testing.expectEqualStrings("system.md", files[0].path);

    // B1, B2, B3: argv disables plugins, view_image, and forces approvals_reviewer=user.
    const values = try build_placeholder_values(arena, desc, .{
        .folder = "/Users/alice/.ymir/backends/codex/s1",
        .home = "/Users/alice",
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/ymir/mcp.sock",
    });
    const argv = try descriptor.resolve_argv(arena, "/opt/homebrew/bin/codex", desc, values);
    var saw_plugins_off = false;
    var saw_view_image_off = false;
    var saw_reviewer_user = false;
    var saw_mcp = false;
    for (argv) |tok| {
        if (std.mem.find(u8, tok, "features.plugins=false") != null) saw_plugins_off = true;
        if (std.mem.find(u8, tok, "features.view_image=false") != null) saw_view_image_off = true;
        if (std.mem.find(u8, tok, "approvals_reviewer=user") != null) saw_reviewer_user = true;
        if (std.mem.find(u8, tok, "mcp_servers={ymir={") != null) saw_mcp = true;
    }
    try testing.expect(saw_plugins_off);
    try testing.expect(saw_view_image_off);
    try testing.expect(saw_reviewer_user);
    try testing.expect(saw_mcp);

    // N1: every CODEX_* env var is dropped by prefix.
    var runner_env: std.process.Environ.Map = .init(arena);
    try runner_env.put("CODEX_CUSTOM_OVERRIDE", "1");
    try runner_env.put("CODEX_HOME", "/tmp/custom");
    try runner_env.put("OPENAI_EXTRA", "secret");
    try runner_env.put("PATH", "/usr/bin");
    const env = try BackendChild.build_env(arena, &runner_env, desc, "/tmp/t", &.{});
    var saw_path = false;
    for (env) |entry| {
        try testing.expect(!std.mem.startsWith(u8, entry, "CODEX_"));
        try testing.expect(!std.mem.startsWith(u8, entry, "OPENAI_"));
        if (std.mem.startsWith(u8, entry, "PATH=")) saw_path = true;
    }
    try testing.expect(saw_path);
}

test "backend_products: antigravity mcp_config renders HTTP, stdio fallback, and empty" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // HTTP loopback transport takes precedence when URL and token are set.
    const http_json = try render_template(arena, .agy_mcp_config_json, .every_prompt, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/sock/agy.sock",
        .mcp_http_url = "http://127.0.0.1:43210/mcp",
        .mcp_http_token = "tok-secret-123",
    });
    try testing.expectEqualStrings(
        "{\"mcpServers\":{\"ymir\":{\"disabled\":false," ++
            "\"url\":\"http://127.0.0.1:43210/mcp\"," ++
            "\"headers\":{\"Authorization\":\"Bearer tok-secret-123\"}," ++
            "\"timeoutSeconds\":-1,\"tools\":{\"codemode\":{\"eager\":true}}}}}",
        http_json,
    );
    const parsed_http = try std.json.parseFromSlice(std.json.Value, arena, http_json, .{});
    const ymir_http = parsed_http.value.object.get("mcpServers").?.object.get("ymir").?.object;
    try testing.expectEqual(false, ymir_http.get("disabled").?.bool);
    try testing.expectEqualStrings(
        "http://127.0.0.1:43210/mcp",
        ymir_http.get("url").?.string,
    );
    const hdrs = ymir_http.get("headers").?.object;
    try testing.expectEqualStrings("Bearer tok-secret-123", hdrs.get("Authorization").?.string);

    // Falls back to stdio when HTTP fields are empty.
    const stdio_json = try render_template(arena, .agy_mcp_config_json, .every_prompt, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/sock/agy.sock",
    });
    try testing.expectEqualStrings(
        "{\"mcpServers\":{\"ymir\":{\"command\":\"/usr/local/bin/ymir-server\"," ++
            "\"args\":[\"--mcp-stdio\",\"/tmp/sock/agy.sock\"]," ++
            "\"timeoutSeconds\":-1,\"tools\":{\"codemode\":{\"eager\":true}}}}}",
        stdio_json,
    );

    // Emits empty mcpServers when neither HTTP nor stdio is configured (e.g. /usage).
    const empty_json = try render_template(arena, .agy_mcp_config_json, .every_prompt, .{});
    try testing.expectEqualStrings("{\"mcpServers\":{}}", empty_json);
}

test "backend_products: agy_extra_env isolated storage survives env_drop and prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Default (isolated_storage == false) returns empty so macOS Keychain login stays intact.
    const default_env = try agy_extra_env(arena, false, "/tmp/ymir/s1");
    try testing.expectEqual(@as(usize, 0), default_env.len);

    // Opt-in (isolated_storage == true) sets AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 and GEMINI_HOME.
    const iso_env = try agy_extra_env(arena, true, "/tmp/ymir/s1");
    try testing.expectEqual(@as(usize, 2), iso_env.len);
    try testing.expectEqualStrings("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", iso_env[0].key);
    try testing.expectEqualStrings("1", iso_env[0].value);
    try testing.expectEqualStrings("GEMINI_HOME", iso_env[1].key);
    try testing.expectEqualStrings("/tmp/ymir/s1/gemini", iso_env[1].value);

    // Verify BackendChild.build_env drops inherited host GEMINI_HOME, AGY_ACP_*, and
    // AGY_CLI_FORCE_FILE_TOKEN_STORAGE while keeping the explicit extra_env_set overrides.
    var runner_env: std.process.Environ.Map = .init(arena);
    try runner_env.put("GEMINI_HOME", "/host/gemini");
    try runner_env.put("AGY_CLI_FORCE_FILE_TOKEN_STORAGE", "0");
    try runner_env.put("AGY_ACP_INHERITED", "drop-me");
    try runner_env.put("PATH", "/usr/bin");

    const built_default = try BackendChild.build_env(
        arena,
        &runner_env,
        &ANTIGRAVITY,
        "/tmp/t",
        default_env,
    );
    try testing.expect(!env_has_key(built_default, "GEMINI_HOME"));
    try testing.expect(!env_has_key(built_default, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE"));
    try testing.expect(!env_has_key(built_default, "AGY_ACP_INHERITED"));

    const built_iso = try BackendChild.build_env(
        arena,
        &runner_env,
        &ANTIGRAVITY,
        "/tmp/t",
        iso_env,
    );
    try testing.expectEqualStrings(
        "/tmp/ymir/s1/gemini",
        env_get_value(built_iso, "GEMINI_HOME").?,
    );
    try testing.expectEqualStrings(
        "1",
        env_get_value(built_iso, "AGY_CLI_FORCE_FILE_TOKEN_STORAGE").?,
    );
    try testing.expect(!env_has_key(built_iso, "AGY_ACP_INHERITED"));
}
test "backend_products: claude-code moves oversized codemode contract into system.md" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Short description stays on MCP tools/list and is not duplicated in system.md.
    const short_desc = "Short codemode contract.";
    try testing.expect(!embeds_codemode_in_system(&CLAUDE_CODE, short_desc));
    try testing.expectEqualStrings(short_desc, effective_mcp_description(&CLAUDE_CODE, short_desc));
    const short_files = try render_files(arena, &CLAUDE_CODE, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/sock/server.sock",
        .system_prompt = "Base system.",
        .codemode_description = short_desc,
    });
    try testing.expectEqualStrings("Base system.", short_files[1].content);

    // Oversized description (> 4096 B) switches MCP to compact pointer and embeds full contract.
    const big_len = CLAUDE_MAX_MCP_TOOL_DESCRIPTION_BYTES + 128;
    const big_desc = try arena.alloc(u8, big_len);
    @memset(big_desc, 'x');
    const marker = "TAIL_CONTRACT_MARKER";
    @memcpy(big_desc[big_len - marker.len ..], marker);

    try testing.expect(embeds_codemode_in_system(&CLAUDE_CODE, big_desc));
    const mcp_desc = effective_mcp_description(&CLAUDE_CODE, big_desc);
    try testing.expectEqualStrings(MCP_SYSTEM_POINTER_DESCRIPTION, mcp_desc);
    try testing.expect(mcp_desc.len <= CLAUDE_MAX_MCP_TOOL_DESCRIPTION_BYTES);

    const claude_files = try render_files(arena, &CLAUDE_CODE, .{
        .ymir_server_exe = "/usr/local/bin/ymir-server",
        .mcp_socket = "/tmp/sock/server.sock",
        .system_prompt = "Base system.",
        .rules_block = "<rules>Keep it short.</rules>",
        .codemode_description = big_desc,
    });
    const sys_md = claude_files[1].content;
    const header = "<codemode_contract tool=\"mcp__ymir__codemode\">";
    try testing.expect(std.mem.find(u8, sys_md, header) != null);
    try testing.expect(std.mem.find(u8, sys_md, marker) != null);
    try testing.expect(std.mem.find(u8, sys_md, "<rules>Keep it short.</rules>") != null);

    // Antigravity has no 4 KB tool-description cap, so it keeps the full description on MCP.
    try testing.expect(!embeds_codemode_in_system(&ANTIGRAVITY, big_desc));
    try testing.expectEqualStrings(big_desc, effective_mcp_description(&ANTIGRAVITY, big_desc));
}
