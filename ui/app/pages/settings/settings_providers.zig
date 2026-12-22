//! Settings > Providers: each built-in provider with the source of its key, and a form that sets
//! or removes its key in ymir's env file (`x-ymir/providers/key`). A key exported in the shell
//! wins over the file's. A provider that signs in in the browser (ChatGPT) has "Sign in" and
//! "Sign out" instead (`x-ymir/providers/signin`). The strings are the reference's Providers page.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const palette_file = @import("../../layouts/overlays/palette.zig");
const state_file = @import("../../state/state.zig");
const Status = @import("../../layouts/status/status.zig").Status;
const controls = @import("settings_controls.zig");
const PageColumn = titan.components.PageColumn;
const SettingsRow = titan.components.SettingsRow;
pub const settings_pool = @import("settings_pool.zig");

const wire = ymir_client.wire;
const TextBuffer = titan.TextField.TextBuffer;

pub const native_subscription = @import("native_subscription").NATIVE_SUBSCRIPTION;

pub const Error = titan.context.Error || std.mem.Allocator.Error;

/// The providers the page keeps; more do not show.
pub const PROVIDERS_MAX = 32;
pub const CUSTOM_MAX = 32;
const ID_BYTES_MAX = 48;
const NAME_BYTES_MAX = 64;
const ENV_BYTES_MAX = 64;
const PATH_BYTES_MAX = 512;
const CUSTOM_URL_BYTES_MAX = 256;
const CUSTOM_MODELS_BYTES_MAX = 512;
const CLAUDE_STR_BYTES_MAX = 128;
/// The longest key the server takes.
pub const KEY_BYTES_MAX = 4096;
const MESSAGE_BYTES_MAX = 240;
/// The bytes of the env file's path that the note shows: its end, after "…".
const PATH_SHOWN_MAX = 47;
/// Maximum byte budget for the session handoff summary (reference: app_providers.odin:32).
pub const HANDOFF_MAX = 6000;

const NOTE = "Who can run your sessions, signed in by ymir. Keys and login tokens go in {s} " ++
    "(only you can read it; a variable exported in your shell wins), each checked with its " ++
    "provider first. A subscription runs through its own agent (Claude Code)";
const SAVED = "Saved (this provider has nothing ymir can check it with)";
const KEY_NOTE = "Saved as {s} in ymir's env file once the provider accepts it";
const SHELL_KEY = "{s} is set in your shell: it is the one used";
const CHATGPT_KIND = "Your ChatGPT plan, through OpenAI's own sign-in";
const CHATGPT_NOTE = "Signs in in your browser with OpenAI's plan-sharing access (the way " ++
    "other apps use a ChatGPT plan). The tokens go in ymir's env file and are refreshed by ymir";
const CHATGPT_CONNECT = "Connect here in ymir. Models appear after discovery.";
const CHATGPT_WAIT = "Waiting for the browser…";
const KIND_OAUTH = "Sign in with your account";
const CHATGPT_IN = "Signed in to ChatGPT";
const CHECKING = "Checking…";
const ZAI_NOTE = "Use a key for this endpoint. GLM 5.3 is listed as a published fallback; " ++
    "availability depends on your account. Coding Plan and API keys are separate.";
const CUSTOM_TITLE = "Custom URL (OpenAI-compatible)";
const CUSTOM_KIND = "Any OpenAI-compatible server (Ollama, LM Studio, vLLM, a proxy)";
const CUSTOM_NOTE = "A server that speaks OpenAI's API (Ollama, LM Studio, vLLM, a proxy): " ++
    "ymir asks its /models first, then saves it in its env file";
const CUSTOM_URL_NOTE = "Up to /v1 (requests go to <base>/chat/completions)";
const CUSTOM_KEY_NOTE = "Empty for a local server";
const CUSTOM_MODELS_NOTE = "Model ids, comma separated";
const VERIFIED_SAVED = "Checked and saved";
/// The open page asks for the list again this often.
pub const PROV_CHECK_MS: u64 = 60_000;
/// The key field's width: the settings value field's 240 by 1.4.
const KEY_FIELD_WIDTH = 336;
const NOTE_BYTES_MAX = 512;
/// The longest sign-in page URL that the page opens.
pub const URL_BYTES_MAX = 2048;
/// While a sign-in waits, the page asks for the list this often.
pub const POLL_MS: u64 = 1000;

comptime {
    std.debug.assert(NOTE.len + PATH_SHOWN_MAX + 3 <= NOTE_BYTES_MAX);
    std.debug.assert(KEY_NOTE.len + ENV_BYTES_MAX <= NOTE_BYTES_MAX);
}

/// How a provider is authenticated (reference: src/gui/app_providers.odin:508).
pub const ProvAuth = enum(u8) { none, login, shell, file };

/// What the page asks of the server.
pub const Call = union(enum) {
    /// `x-ymir/providers/list`.
    list,
    /// `x-ymir/providers/key` with the typed key, for the provider at this index.
    set: u8,
    /// `x-ymir/providers/key` with no key: the env file's key of this provider goes.
    remove: u8,
    /// `x-ymir/providers/signin` `sign_in`, for the provider at this index.
    sign_in: u8,
    /// `x-ymir/providers/signin` `cancel`: the sign-in stops waiting.
    cancel: u8,
    /// `x-ymir/providers/signin` `sign_out`: the login leaves ymir's env file.
    sign_out: u8,
    /// `x-ymir/providers/custom` to test and save the custom provider form.
    custom_save,
    /// `x-ymir/providers/custom` with `remove = true` for `custom_remove_name()`.
    custom_remove,
    /// `x-ymir/providers/models` for the provider at this index.
    models: u8,
};

pub const CustomEntry = struct {
    name_bytes: [NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    url_bytes: [CUSTOM_URL_BYTES_MAX]u8 = undefined,
    url_len: u16 = 0,

    pub fn name(entry: *const CustomEntry) []const u8 {
        return entry.name_bytes[0..entry.name_len];
    }

    pub fn url(entry: *const CustomEntry) []const u8 {
        return entry.url_bytes[0..entry.url_len];
    }
};

pub const ClaudeLoginState = struct {
    known: bool = false,
    logged_in: bool = false,
    method_bytes: [CLAUDE_STR_BYTES_MAX]u8 = undefined,
    method_len: u8 = 0,
    email_bytes: [CLAUDE_STR_BYTES_MAX]u8 = undefined,
    email_len: u8 = 0,
    plan_bytes: [CLAUDE_STR_BYTES_MAX]u8 = undefined,
    plan_len: u8 = 0,

    pub fn method(c: *const ClaudeLoginState) []const u8 {
        return c.method_bytes[0..c.method_len];
    }

    pub fn email(c: *const ClaudeLoginState) []const u8 {
        return c.email_bytes[0..c.email_len];
    }

    pub fn plan(c: *const ClaudeLoginState) []const u8 {
        return c.plan_bytes[0..c.plan_len];
    }
};

const View = union(enum) { list, provider: u8, native_subscription, custom };

const Outcome = enum(u8) { none, saved, removed, signed_in, failed };

const Provider = struct {
    id_bytes: [ID_BYTES_MAX]u8 = undefined,
    id_len: u8 = 0,
    name_bytes: [NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    env_bytes: [ENV_BYTES_MAX]u8 = undefined,
    env_len: u8 = 0,
    key: wire.KeySource = .none,
    sign_in: bool = false,
    verify: bool = false,

    fn id(provider: *const Provider) []const u8 {
        return provider.id_bytes[0..provider.id_len];
    }

    fn name(provider: *const Provider) []const u8 {
        return provider.name_bytes[0..provider.name_len];
    }

    /// The variable of its key; empty: the provider takes no key (a sign-in).
    fn env(provider: *const Provider) []const u8 {
        return provider.env_bytes[0..provider.env_len];
    }
};

/// The page's state: the last list of the server, the open form and its typed key.
pub const Providers = struct {
    /// The list came (or its call was refused); false: the page asks for it.
    loaded: bool = false,
    /// A call is out: the page waits for its reply.
    asked: bool = false,
    /// The call the link makes after the frame (`take_wanted`).
    wanted: ?Call = null,
    providers: [PROVIDERS_MAX]Provider = undefined,
    count: u8 = 0,
    env_file_bytes: [PATH_BYTES_MAX]u8 = undefined,
    env_file_len: u16 = 0,
    view: View = .list,
    /// Index in the last host reply. The setup view does not require a row.
    native_index: ?u8 = null,
    key_bytes: [KEY_BYTES_MAX]u8 = undefined,
    key_len: u32 = 0,
    outcome: Outcome = .none,
    message_bytes: [MESSAGE_BYTES_MAX]u8 = undefined,
    message_len: u8 = 0,
    /// The server's sign-in state, from the last list.
    signin: wire.SigninPhase = .none,
    /// When the page asks for the list again while a sign-in waits.
    poll_at_ms: u64 = 0,
    /// When the page last asked for the list; it asks again `PROV_CHECK_MS` later.
    read_at_ms: u64 = 0,
    /// A key is out to be saved: "Checking…" shows until the reply.
    checking: bool = false,
    /// The sign-in page to open after the frame (`take_web_url`); empty: none.
    web_url_bytes: [URL_BYTES_MAX:0]u8 = undefined,
    web_url_len: u16 = 0,
    /// Claude Code login state from the host.
    claude: ClaudeLoginState = .{},
    /// Saved custom OpenAI-compatible providers.
    custom: [CUSTOM_MAX]CustomEntry = undefined,
    custom_count: u8 = 0,
    /// Custom provider form inputs.
    custom_name_bytes: [NAME_BYTES_MAX]u8 = undefined,
    custom_name_len: u32 = 0,
    custom_url_bytes: [CUSTOM_URL_BYTES_MAX]u8 = undefined,
    custom_url_len: u32 = 0,
    custom_models_bytes: [CUSTOM_MODELS_BYTES_MAX]u8 = undefined,
    custom_models_len: u32 = 0,
    /// Pending custom provider name to remove.
    custom_remove_bytes: [NAME_BYTES_MAX]u8 = undefined,
    custom_remove_len: u8 = 0,
    /// Index of provider currently refreshing its model catalog.
    models_refreshing: ?u8 = null,
    /// Focused text input ids in the active form (prevents `/` search steal).
    field_ids: [4]titan.Id = @splat(.none),
    /// Pending terminal command requested via "Run in Terminal" (`take_run_cmd`).
    run_cmd_bytes: [64]u8 = undefined,
    run_cmd_len: u8 = 0,
    /// Collapsible multi-key / multi-subscription credential pool & failover section.
    pool: settings_pool.Pool = .{},
    /// Add-account inputs inside the Claude Subscription form.
    account_label_bytes: [settings_pool.ID_BYTES_MAX]u8 = @splat(0),
    account_label_len: u32 = 0,
    account_token_bytes: [settings_pool.SECRET_BYTES_MAX + 1]u8 = @splat(0),
    account_token_len: u32 = 0,
    account_field_ids: [2]titan.Id = @splat(.none),

    /// Opens the setup view even before the host has sent its list.
    pub fn open_native_subscription(providers: *Providers) void {
        providers.view = .native_subscription;
        providers.clear_editor();
        if (providers.native_index == null and !providers.asked) providers.loaded = false;
    }

    pub fn open_custom(providers: *Providers) void {
        providers.view = .custom;
        providers.clear_editor();
    }

    pub fn has_focused_field(providers: *const Providers, focus: titan.Id) bool {
        if (focus == .none) return false;
        if (providers.view == .list) return providers.pool.has_focused_field(focus);
        if (providers.view == .native_subscription) {
            for (providers.account_field_ids) |fid| {
                if (fid == focus) return true;
            }
        }
        for (providers.field_ids) |fid| {
            if (fid == focus) return true;
        }
        return false;
    }

    fn clear_key(providers: *Providers) void {
        @memset(&providers.key_bytes, 0);
        providers.key_len = 0;
    }

    fn clear_custom_fields(providers: *Providers) void {
        providers.custom_name_len = 0;
        providers.custom_url_len = 0;
        providers.custom_models_len = 0;
        providers.clear_key();
    }

    fn clear_account_fields(providers: *Providers) void {
        @memset(&providers.account_label_bytes, 0);
        providers.account_label_len = 0;
        @memset(&providers.account_token_bytes, 0);
        providers.account_token_len = 0;
    }

    /// Wipes in-memory secret buffers when Settings closes.
    pub fn clear_secrets(providers: *Providers) void {
        providers.clear_key();
        providers.clear_account_fields();
        providers.pool.clear_slot_secret();
        if (!providers.pool.asked) providers.pool.clear_pending_secret();
    }

    fn clear_editor(providers: *Providers) void {
        providers.clear_custom_fields();
        providers.clear_account_fields();
        providers.outcome = .none;
        providers.message_len = 0;
        providers.field_ids = @splat(.none);
        providers.account_field_ids = @splat(.none);
    }

    /// The call the page asked for, once.
    pub fn take_wanted(providers: *Providers) ?Call {
        const call = providers.wanted orelse return null;
        providers.wanted = null;
        return call;
    }

    /// A command requested via "Run in Terminal", once.
    pub fn take_run_cmd(providers: *Providers) ?[]const u8 {
        if (providers.run_cmd_len == 0) return null;
        const len = providers.run_cmd_len;
        providers.run_cmd_len = 0;
        return providers.run_cmd_bytes[0..len];
    }

    /// The call goes after this frame; the page waits for its reply.
    fn ask(providers: *Providers, call: Call) void {
        providers.asked = true;
        providers.wanted = call;
        if (call != .models) providers.outcome = .none;
        providers.checking = call == .set or call == .custom_save;
        providers.models_refreshing = switch (call) {
            .models => |idx| idx,
            else => null,
        };
    }

    /// Escape in a provider's form: back to the list. False: the list shows already.
    pub fn escape(providers: *Providers) bool {
        if (providers.view == .list) return false;
        providers.view = .list;
        providers.clear_editor();
        return true;
    }

    /// Only a Claude subscription login, not Claude Code configured with an API key
    /// (reference: src/gui/app_providers.odin:530).
    pub fn subscription_login_ready(providers: *const Providers) bool {
        return providers.claude.logged_in and std.mem.eql(u8, providers.claude.method(), "claude.ai");
    }

    /// True when Claude Code is logged in or its subscription token is configured
    /// (reference: src/gui/app_providers.odin:330).
    pub fn claude_ready(providers: *const Providers) bool {
        if (providers.claude.logged_in) return true;
        if (providers.native_index) |idx| {
            if (idx < providers.count and providers.providers[idx].key != .none) return true;
        }
        return false;
    }

    /// Authentication source for built-in provider at `index`
    /// (reference: src/gui/app_providers.odin:510).
    pub fn provider_state(providers: *const Providers, index: u8) ProvAuth {
        std.debug.assert(index < providers.count);
        const provider = &providers.providers[index];
        return switch (provider.key) {
            .shell => .shell,
            .file => .file,
            .none => if (providers.native_index == index and providers.subscription_login_ready())
                .login
            else
                .none,
        };
    }

    /// Authentication source for the Custom (OpenAI-compatible) tile.
    pub fn custom_state(providers: *const Providers) ProvAuth {
        return if (providers.custom_count > 0) .file else .none;
    }

    /// True on first run when every provider's state is known and none has credentials
    /// (reference: src/gui/app_providers.odin:523).
    pub fn providers_none(providers: *const Providers) bool {
        if (!providers.loaded or !providers.claude.known or providers.claude_ready()) return false;
        if (providers.custom_count > 0) return false;
        for (0..providers.count) |i| {
            if (providers.provider_state(@intCast(i)) != .none) return false;
        }
        return true;
    }

    pub fn custom_name(providers: *const Providers) []const u8 {
        return std.mem.trim(u8, providers.custom_name_bytes[0..providers.custom_name_len], " \t\r\n");
    }

    pub fn custom_url(providers: *const Providers) []const u8 {
        return std.mem.trimEnd(
            u8,
            std.mem.trim(u8, providers.custom_url_bytes[0..providers.custom_url_len], " \t\r\n"),
            "/",
        );
    }

    pub fn custom_models(providers: *const Providers) []const u8 {
        return std.mem.trim(u8, providers.custom_models_bytes[0..providers.custom_models_len], " \t\r\n");
    }

    pub fn custom_remove_name(providers: *const Providers) []const u8 {
        return providers.custom_remove_bytes[0..providers.custom_remove_len];
    }

    fn find(providers: *const Providers, provider_id: []const u8) ?*const Provider {
        for (providers.providers[0..providers.count]) |*provider| {
            if (std.mem.eql(u8, provider.id(), provider_id)) return provider;
        }
        return null;
    }

    fn native_key_index(providers: *const Providers) ?u8 {
        const index = providers.native_index orelse return null;
        const provider = &providers.providers[index];
        if (provider.sign_in) return null;
        if (!std.mem.eql(u8, provider.env(), native_subscription.key_env)) return null;
        return index;
    }

    /// The name the server gave the provider `provider_id`; null: not listed.
    pub fn name_of(providers: *const Providers, provider_id: []const u8) ?[]const u8 {
        return (providers.find(provider_id) orelse return null).name();
    }

    /// The provider takes a key, and neither the shell nor the env file sets it.
    pub fn key_missing(providers: *const Providers, provider_id: []const u8) bool {
        const provider = providers.find(provider_id) orelse return false;
        return provider.key == .none and provider.env().len > 0;
    }

    pub fn id(providers: *const Providers, index: u8) []const u8 {
        std.debug.assert(index < providers.count);
        return providers.providers[index].id();
    }

    /// Keeps a started sign-in's page for `take_web_url`; a longer URL does not open.
    pub fn want_web_url(providers: *Providers, url: []const u8) void {
        if (url.len > URL_BYTES_MAX) return;
        @memcpy(providers.web_url_bytes[0..url.len], url);
        providers.web_url_bytes[url.len] = 0;
        providers.web_url_len = @intCast(url.len);
    }

    /// The sign-in page to open in the browser, once.
    pub fn take_web_url(providers: *Providers) ?[:0]const u8 {
        if (providers.web_url_len == 0) return null;
        const len = providers.web_url_len;
        providers.web_url_len = 0;
        return providers.web_url_bytes[0..len :0];
    }

    /// The typed key, with no space around it.
    pub fn key(providers: *const Providers) []const u8 {
        return std.mem.trim(u8, providers.key_bytes[0..providers.key_len], " \t\r\n");
    }

    fn env_file(providers: *const Providers) []const u8 {
        return providers.env_file_bytes[0..providers.env_file_len];
    }

    fn message(providers: *const Providers) []const u8 {
        return providers.message_bytes[0..providers.message_len];
    }

    /// Keeps the server's list, the reply of `call`. A provider with a longer id or variable
    /// than the page keeps does not show.
    pub fn fill(providers: *Providers, result: wire.ProvidersResult, call: Call) void {
        providers.loaded = true;
        providers.asked = false;
        providers.checking = false;
        providers.count = 0;
        providers.native_index = null;
        providers.models_refreshing = null;
        for (result.providers) |listed| {
            if (providers.count == PROVIDERS_MAX) break;
            if (listed.id.len > ID_BYTES_MAX or listed.key_env.len > ENV_BYTES_MAX) continue;
            const provider = &providers.providers[providers.count];
            provider.* = .{
                .key = listed.key,
                .sign_in = listed.sign_in,
                .verify = listed.verify,
            };
            const shown = if (listed.name.len > 0) listed.name else listed.id;
            provider.id_len = copy(&provider.id_bytes, listed.id);
            provider.name_len = copy(&provider.name_bytes, shown);
            provider.env_len = copy(&provider.env_bytes, listed.key_env);
            if (std.mem.eql(u8, listed.id, native_subscription.id)) {
                providers.native_index = providers.count;
            }
            providers.count += 1;
        }
        providers.custom_count = 0;
        for (result.custom) |entry| {
            if (providers.custom_count == CUSTOM_MAX) break;
            const dst = &providers.custom[providers.custom_count];
            dst.* = .{};
            dst.name_len = copy(&dst.name_bytes, entry.name);
            dst.url_len = copy_u16(&dst.url_bytes, entry.url);
            providers.custom_count += 1;
        }
        if (result.claude.known or call == .list) {
            providers.claude.known = result.claude.known;
            providers.claude.logged_in = result.claude.logged_in;
            providers.claude.method_len = copy(&providers.claude.method_bytes, result.claude.method);
            providers.claude.email_len = copy(&providers.claude.email_bytes, result.claude.email);
            providers.claude.plan_len = copy(&providers.claude.plan_bytes, result.claude.plan);
        }
        const path = result.env_file[0..@min(result.env_file.len, PATH_BYTES_MAX)];
        @memcpy(providers.env_file_bytes[0..path.len], path);
        providers.env_file_len = @intCast(path.len);
        if (providers.view == .provider) {
            const index = providers.view.provider;
            if (index >= providers.count or providers.native_index == index) {
                providers.view = .list;
                providers.clear_editor();
            }
        }
        if (providers.view == .native_subscription and providers.native_key_index() == null) {
            providers.clear_key();
        }
        switch (call) {
            .list, .models => {},
            .set => {
                providers.outcome = .saved;
                providers.message_len = copy(&providers.message_bytes, result.message);
                providers.clear_key();
            },
            .custom_save => {
                providers.outcome = .saved;
                providers.message_len = copy(
                    &providers.message_bytes,
                    if (result.message.len > 0) result.message else VERIFIED_SAVED,
                );
                providers.clear_custom_fields();
            },
            .remove, .sign_out, .custom_remove => {
                providers.outcome = .removed;
                providers.message_len = copy(&providers.message_bytes, result.message);
            },
            .sign_in, .cancel => {},
        }
        // A sign-in that ends (or fails at its start) shows its outcome once.
        const was = providers.signin;
        providers.signin = result.signin.phase;
        if (was != .waiting and call != .sign_in) return;
        switch (result.signin.phase) {
            .none, .waiting => {},
            .signed_in => providers.outcome = .signed_in,
            .failed => providers.outcome = .failed,
        }
        if (providers.outcome == .none) return;
        providers.message_len = copy(&providers.message_bytes, result.signin.message);
    }

    /// Receives the reply of `x-ymir/providers/models`.
    pub fn fill_models(providers: *Providers, result: wire.ProviderModelsResult) void {
        providers.asked = false;
        providers.checking = false;
        providers.models_refreshing = null;
        if (result.message.len > 0) {
            providers.outcome = .failed;
            providers.message_len = copy(&providers.message_bytes, result.message);
        }
    }

    /// The server refused the call: the reason shows. A refused list shows an empty page.
    pub fn refused(providers: *Providers, reason: []const u8) void {
        providers.loaded = true;
        providers.asked = false;
        providers.checking = false;
        providers.models_refreshing = null;
        providers.outcome = .failed;
        providers.message_len = copy(&providers.message_bytes, reason);
    }
};

/// Whether `provider_id` has an API-fetched model catalog that supports "Refresh models"
/// (reference: server/src/runner/api_catalog.zig:25, src/gui/app_providers.odin:755).
pub fn api_catalog_managed(provider_id: []const u8) bool {
    const managed = [_][]const u8{
        "openai",
        "openai-chatgpt",
        "openai-codex",
        "zai",
        "zai-api",
    };
    for (managed) |id| {
        if (std.mem.eql(u8, provider_id, id)) return true;
    }
    return false;
}

/// True when `models` already contains `(provider, model_id)`
/// (reference: src/gui/app_providers.odin:548).
pub fn has_model(models: []const wire.ModelInfo, provider: []const u8, model_id: []const u8) bool {
    for (models) |m| {
        if (std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, model_id)) return true;
    }
    return false;
}

/// Merges refreshed provider models into `list`, replacing stale entries for `provider`
/// (reference: src/gui/app_providers.odin:538). Returns true when `list` changed.
pub fn merge_models(
    gpa: std.mem.Allocator,
    list: *std.ArrayList(wire.ModelInfo),
    provider: []const u8,
    incoming: []const wire.ModelInfo,
) std.mem.Allocator.Error!bool {
    if (incoming.len == 0) return false;
    var changed = false;
    var i: usize = list.items.len;
    while (i > 0) {
        i -= 1;
        const m = list.items[i];
        if (!std.mem.eql(u8, m.provider, provider)) continue;
        var keep = false;
        for (incoming) |v| {
            if (std.mem.eql(u8, v.id, m.id) and std.mem.eql(u8, v.name, m.name) and
                v.context_window == m.context_window)
            {
                keep = true;
                break;
            }
        }
        if (!keep) {
            _ = list.orderedRemove(i);
            changed = true;
        }
    }
    for (incoming) |m| {
        if (has_model(list.items, m.provider, m.id)) continue;
        try list.append(gpa, m);
        changed = true;
    }
    return changed;
}

/// One session item summarized by `handoff_text`.
pub const HandoffItem = union(enum) {
    user: []const u8,
    assistant: []const u8,
    edit_file: []const u8,
    bash,
};

/// Summarizes session requests, changed files, command count, and last answer for a backend
/// handoff (reference: src/gui/app_providers.odin:613).
pub fn handoff_text(
    writer: *std.Io.Writer,
    driver_name: []const u8,
    items: []const HandoffItem,
) std.Io.Writer.Error!void {
    var written: usize = 0;
    const head_prefix = "[Continued from a session that ";
    const head_suffix = " ran. What it did:]";
    try writer.writeAll(head_prefix);
    try writer.writeAll(driver_name);
    try writer.writeAll(head_suffix);
    written += head_prefix.len + driver_name.len + head_suffix.len;

    var asks_buf: [64][]const u8 = undefined;
    var asks_count: usize = 0;
    var files_buf: [64][]const u8 = undefined;
    var files_count: usize = 0;
    var cmds: usize = 0;
    var last: []const u8 = "";

    for (items) |item| {
        switch (item) {
            .user => |raw| {
                var t = std.mem.trim(u8, raw, " \t\r\n");
                if (std.mem.findScalar(u8, t, '\n')) |nl| t = t[0..nl];
                if (asks_count < asks_buf.len) {
                    asks_buf[asks_count] = t;
                    asks_count += 1;
                } else {
                    std.mem.copyForwards([]const u8, asks_buf[0 .. asks_buf.len - 1], asks_buf[1..]);
                    asks_buf[asks_buf.len - 1] = t;
                }
            },
            .assistant => |raw| {
                if (raw.len > 0) last = raw;
            },
            .edit_file => |path| {
                if (path.len == 0) continue;
                var seen = false;
                for (files_buf[0..files_count]) |f| {
                    if (std.mem.eql(u8, f, path)) {
                        seen = true;
                        break;
                    }
                }
                if (!seen and files_count < files_buf.len) {
                    files_buf[files_count] = path;
                    files_count += 1;
                }
            },
            .bash => cmds += 1,
        }
    }

    const req_hdr = "\n\nRequests:\n";
    try writer.writeAll(req_hdr);
    written += req_hdr.len;
    const start_ask = asks_count -| 20;
    for (asks_buf[start_ask..asks_count]) |ask| {
        try writer.writeAll("- ");
        written += 2;
        if (ask.len > 200) {
            var cut: usize = 200;
            while (cut > 0 and (ask[cut] & 0xc0) == 0x80) cut -= 1;
            try writer.writeAll(ask[0..cut]);
            try writer.writeAll("…");
            written += cut + 3;
        } else {
            try writer.writeAll(ask);
            written += ask.len;
        }
        try writer.writeByte('\n');
        written += 1;
    }

    if (files_count > 0) {
        const fh = "\nFiles changed: ";
        try writer.writeAll(fh);
        written += fh.len;
        for (files_buf[0..files_count], 0..) |f, i| {
            if (i > 0) {
                try writer.writeAll(", ");
                written += 2;
            }
            try writer.writeAll(f);
            written += f.len;
        }
        try writer.writeByte('\n');
        written += 1;
    }

    if (cmds > 0) {
        var cmd_buf: [64]u8 = undefined;
        const line = std.mem.print(&cmd_buf, "Commands run: {d}\n", .{cmds}) catch unreachable;
        try writer.writeAll(line);
        written += line.len;
    }

    if (last.len > 0) {
        const room: usize = @max(HANDOFF_MAX -| written -| 40, 200);
        try writer.writeAll("\nLast answer:\n");
        if (last.len > room) {
            var start = last.len - room;
            while (start < last.len and (last[start] & 0xc0) == 0x80) start += 1;
            try writer.writeAll("…");
            try writer.writeAll(last[start..]);
        } else {
            try writer.writeAll(last);
        }
        try writer.writeByte('\n');
    }
}

fn copy_u16(dest: []u8, source: []const u8) u16 {
    std.debug.assert(dest.len <= std.math.maxInt(u16));
    var len = @min(source.len, dest.len);
    while (len < source.len and len > 0 and source[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(dest[0..len], source[0..len]);
    return @intCast(len);
}

/// Copies the start of `source` that fits in `dest`, cut at a codepoint boundary.
fn copy(dest: []u8, source: []const u8) u8 {
    std.debug.assert(dest.len <= std.math.maxInt(u8));
    var len = @min(source.len, dest.len);
    while (len < source.len and len > 0 and source[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(dest[0..len], source[0..len]);
    return @intCast(len);
}

/// Draws the page in the Settings content column. Its calls go through the link after the
/// frame (`Providers.take_wanted`), so it returns no action.
pub fn draw(
    ctx: *titan.Context,
    palette: *palette_file.Palette,
    status: *const Status,
) Error!?palette_file.Action {
    _ = status;
    const providers = &palette.providers;
    if (!providers.loaded and !providers.asked) {
        providers.read_at_ms = ctx.now_ms;
        providers.ask(.list);
    }
    if (providers.signin == .waiting and !providers.asked) {
        // The server's sign-in ends on its own: the page asks how it is going.
        if (ctx.now_ms >= providers.poll_at_ms) {
            providers.poll_at_ms = ctx.now_ms + POLL_MS;
            providers.ask(.list);
        } else ctx.wake_at(providers.poll_at_ms, @src());
    }
    if (!providers.asked) {
        // A key or a login can change outside ymir: the open page reads the list again.
        const again = providers.read_at_ms + PROV_CHECK_MS;
        if (ctx.now_ms >= again) {
            providers.read_at_ms = ctx.now_ms;
            // Not `ask`: the outcome on the page stays.
            providers.asked = true;
            providers.wanted = .list;
        } else ctx.wake_at(again, @src());
    }
    try page_providers(ctx, providers);
    return null;
}

/// One provider's form, or the providers in two sections: "Connected" (a key is set) and
/// "Add a provider".
fn page_providers(ctx: *titan.Context, providers: *Providers) Error!void {
    switch (providers.view) {
        .native_subscription => return native_form(ctx, providers),
        .provider => |index| return provider_form(ctx, providers, index),
        .custom => return custom_form(ctx, providers),
        .list => if (!providers.loaded) {
            _ = try titan.label(ctx, @src(), "Loading…", .{ .color = .muted, .wrap = .none });
            return;
        },
    }
    const path = providers.env_file();
    var path_buffer: [PATH_SHOWN_MAX + 3]u8 = undefined;
    const shown_path = if (path.len > PATH_SHOWN_MAX)
        std.mem.print(&path_buffer, "…{s}", .{path[path.len - PATH_SHOWN_MAX ..]}) catch
            unreachable
    else
        path;
    var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
    const note = std.mem.print(&note_buffer, NOTE, .{shown_path}) catch unreachable;
    _ = try titan.label(ctx, @src(), note, .{ .tag = "providers_note", .color = .muted });
    const show_custom_tile = providers.count > 0 or providers.custom_count > 0;
    const custom_connected = providers.custom_state() != .none;
    for ([_]bool{ true, false }) |connected| {
        const section: titan.element.LabelOptions = .{
            .key = .{ .number = @intFromBool(connected) },
            .role = .small,
            .color = .accent,
        };
        const heading = if (connected) "Connected" else "Add a provider";
        _ = try titan.label(ctx, @src(), heading, section);
        var shown: u32 = 0;
        for (providers.providers[0..providers.count], 0..) |*provider, index| {
            const provider_index: u8 = @intCast(index);
            const auth = providers.provider_state(provider_index);
            if ((auth != .none) != connected) continue;
            shown += 1;
            const native = providers.native_index == provider_index;
            if (try provider_tile(ctx, provider, provider_index, auth, native, &providers.claude)) {
                if (native) {
                    providers.open_native_subscription();
                } else {
                    providers.view = .{ .provider = provider_index };
                    providers.clear_editor();
                }
                ctx.focus = .none;
                ctx.refresh(@src());
            }
        }
        if (show_custom_tile and custom_connected == connected) {
            shown += 1;
            if (try custom_tile(ctx, providers, connected)) {
                providers.open_custom();
                ctx.focus = .none;
                ctx.refresh(@src());
            }
        }
        if (shown == 0) {
            const empty = if (connected) "None yet" else "All of them are connected";
            const options: titan.element.LabelOptions = .{
                .key = .{ .number = @intFromBool(connected) },
                .color = .muted,
            };
            _ = try titan.label(ctx, @src(), empty, options);
        }
    }
    try outcome_line(ctx, providers);
    try settings_pool.draw(ctx, &providers.pool);
}

/// A provider's settings row: its name, how it is connected under it, and "Manage" or
/// "Connect". True on the button (reference: src/gui/app_providers.odin:683).
fn provider_tile(
    ctx: *titan.Context,
    provider: *const Provider,
    index: u8,
    auth: ProvAuth,
    native: bool,
    claude: *const ClaudeLoginState,
) Error!bool {
    var how_buffer: [CLAUDE_STR_BYTES_MAX * 2 + 32]u8 = undefined;
    const how = switch (auth) {
        .none => if (native) KIND_OAUTH else if (provider.sign_in)
            CHATGPT_KIND
        else if (provider.env().len == 0) KIND_OAUTH else "API key",
        .login => std.mem.print(
            &how_buffer,
            "Claude Code · {s} · {s}",
            .{ claude.plan(), claude.email() },
        ) catch unreachable,
        .shell => std.mem.print(&how_buffer, "API key from {s}", .{provider.env()}) catch
            unreachable,
        .file => if (provider.sign_in) CHATGPT_IN else "Key in ymir's env file",
    };
    const row = try SettingsRow.new(provider.name())
        .key(.{ .number = index })
        .description(how)
        .begin(ctx, @src());
    const opened = try titan.Button.wide(ctx, @src(), if (auth != .none) "Manage" else "Connect", .{
        .key = .{ .number = index },
        .tag = "provider_open",
    });
    SettingsRow.end(ctx);
    return opened or row_clicked(ctx, row.id);
}

/// The "Custom URL (OpenAI-compatible)" tile (reference: src/gui/app_providers.odin:692, :698).
fn custom_tile(ctx: *titan.Context, providers: *const Providers, connected: bool) Error!bool {
    var desc_buf: [256]u8 = undefined;
    const desc: []const u8 = if (providers.custom_count > 0) blk: {
        var writer: std.Io.Writer = .fixed(&desc_buf);
        writer.writeAll("Custom: ") catch {};
        for (providers.custom[0..providers.custom_count], 0..) |*entry, idx| {
            if (idx > 0) writer.writeAll(", ") catch break;
            writer.writeAll(entry.name()) catch break;
        }
        break :blk writer.buffered();
    } else CUSTOM_KIND;
    const row = try SettingsRow.new(CUSTOM_TITLE)
        .key(.{ .text = "custom" })
        .description(desc)
        .begin(ctx, @src());
    const opened = try titan.Button.wide(ctx, @src(), if (connected) "Manage" else "Connect", .{
        .key = .{ .text = "custom" },
        .tag = "provider_custom_open",
    });
    SettingsRow.end(ctx);
    return opened or row_clicked(ctx, row.id);
}

/// True when a left click landed on the provider settings row itself (outside its button).
fn row_clicked(ctx: *titan.Context, id: titan.Id) bool {
    const target = ctx.target_of(id) orelse return false;
    var fired = false;
    for (ctx.frame_events()) |*event| {
        if (event.data != .mouse or ctx.match(event, target, @src()) != .yes) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .left or mouse.action != .press) continue;
        ctx.handle(event, @src());
        fired = true;
    }
    return fired;
}
/// One labeled provider text field with optional masking (reference: src/gui/app_providers.odin:729).
fn prov_field(
    ctx: *titan.Context,
    providers: *Providers,
    slot: usize,
    title: []const u8,
    note: []const u8,
    tag: []const u8,
    bytes: []u8,
    len: *u32,
    hint: []const u8,
    mask: bool,
) Error!bool {
    _ = try SettingsRow.new(title).key(.{ .text = tag }).description(note).begin(ctx, @src());
    defer SettingsRow.end(ctx);
    var buffer: TextBuffer = .{ .bytes = bytes, .len = len.* };
    const typed = try titan.TextField.new(.{ .text = tag }).value(&buffer)
        .tag(tag)
        .placeholder(hint)
        .presentation(if (mask) .password else .plain)
        .width(.{ .fixed = controls.px(ctx, KEY_FIELD_WIDTH, 34) })
        .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
        .show(ctx, @src());
    len.* = buffer.len;
    if (slot < providers.field_ids.len) providers.field_ids[slot] = typed.id;
    return typed.submitted;
}

/// True when the user goes back to the list.
fn back_button(ctx: *titan.Context, providers: *Providers) Error!bool {
    if (!try titan.Button.wide(ctx, @src(), "← Providers", .{
        .tag = "providers_back",
    })) return false;
    providers.view = .list;
    providers.clear_editor();
    ctx.focus = .none;
    ctx.refresh(@src());
    return true;
}

fn native_form(ctx: *titan.Context, providers: *Providers) Error!void {
    if (try back_button(ctx, providers)) return;
    _ = try titan.label(ctx, @src(), native_subscription.name, .{ .role = .bold, .wrap = .none });
    if (providers.claude.logged_in) {
        var login_buf: [CLAUDE_STR_BYTES_MAX * 2 + 32]u8 = undefined;
        const login_text = std.mem.print(
            &login_buf,
            "Claude Code · {s} · {s}",
            .{ providers.claude.plan(), providers.claude.email() },
        ) catch unreachable;
        _ = try titan.label(ctx, @src(), login_text, .{ .color = .success });
    }
    try native_accounts_section(ctx, providers);
    const manual = "Run this command yourself in a terminal with Claude Code:";
    _ = try titan.label(ctx, @src(), manual, .{ .color = .muted });
    {
        const cmd = "claude setup-token";
        _ = try SettingsRow.new("Command").description(cmd).begin(ctx, @src());
        if (try titan.Button.wide(ctx, @src(), "Run in Terminal", .{ .tag = "provider_run" })) {
            providers.run_cmd_len = copy(&providers.run_cmd_bytes, cmd);
            ctx.refresh(@src());
        }
        if (try titan.Button.wide(ctx, @src(), "Copy", .{ .tag = "provider_copy" })) {
            ctx.extras.clipboard = try ctx.add_text(cmd);
            ctx.refresh(@src());
        }
        SettingsRow.end(ctx);
    }
    const help = "Set " ++ native_subscription.key_env ++ " in the environment that starts " ++
        "your ymir host.";
    _ = try titan.label(ctx, @src(), help, .{ .color = .muted });
    if (providers.native_key_index()) |index| {
        const save_help = "Or paste the token here to save it in ymir's env file.";
        _ = try titan.label(ctx, @src(), save_help, .{ .color = .muted });
        try key_form(ctx, providers, index, true);
        return form_end(ctx, providers);
    }
    const no_row = "Token editing needs a provider entry from your ymir host.";
    _ = try titan.label(ctx, @src(), no_row, .{ .color = .muted });
    try outcome_line(ctx, providers);
}

fn native_accounts_section(ctx: *titan.Context, providers: *Providers) Error!void {
    const pool = &providers.pool;
    if (pool.unsupported) return;
    pool.request_list();

    _ = try titan.label(ctx, @src(), "Accounts", .{ .role = .small, .color = .accent });
    const now_ms: i64 = @intCast(ctx.now_ms);
    var shown: u32 = 0;
    for (pool.slots[0..pool.slot_count], 0..) |*slot, idx| {
        if (!settings_pool.is_claude_subscription_slot(slot)) continue;
        shown += 1;
        const slot_idx: u8 = @intCast(idx);
        var status_buf: [64]u8 = undefined;
        const status_text = settings_pool.format_slot_status(slot, now_ms, &status_buf);
        _ = try SettingsRow.new(slot.id())
            .key(.{ .number = idx })
            .description(status_text)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (slot.auth_failed) {
            if (try titan.Button.wide(ctx, @src(), "Clear auth", .{
                .key = .{ .number = idx },
                .tag = "native_account_clear_auth",
                .variant = .subtle,
                .disabled = pool.asked,
            })) {
                pool.ask(.{ .clear_auth = slot_idx });
                ctx.refresh(@src());
            }
        }
        if (try titan.Button.wide(ctx, @src(), "Remove", .{
            .key = .{ .number = idx },
            .tag = "native_account_remove",
            .variant = .subtle,
            .disabled = pool.asked,
        })) {
            pool.ask(.{ .remove_slot = slot_idx });
            ctx.refresh(@src());
        }
    }
    if (shown == 0) {
        _ = try titan.label(
            ctx,
            @src(),
            "No extra accounts added yet. Add accounts here to rotate on 5-hour limits.",
            .{ .tag = "native_accounts_empty", .color = .muted },
        );
    }

    var label_buf: TextBuffer = .{
        .bytes = &providers.account_label_bytes,
        .len = providers.account_label_len,
    };
    _ = try SettingsRow.new("Account label")
        .key(.{ .text = "native_account_label" })
        .description("Short name for this account (e.g. claude2)")
        .begin(ctx, @src());
    const label_field = try titan.TextField.new(.{ .text = "native_account_label" })
        .value(&label_buf)
        .tag("native_account_label")
        .placeholder("claude2")
        .width(.{ .fixed = controls.px(ctx, KEY_FIELD_WIDTH, 30) })
        .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
        .disabled(pool.asked)
        .show(ctx, @src());
    SettingsRow.end(ctx);
    providers.account_label_len = label_buf.len;
    providers.account_field_ids[0] = label_field.id;

    var tok_buf: TextBuffer = .{
        .bytes = &providers.account_token_bytes,
        .len = providers.account_token_len,
    };
    _ = try SettingsRow.new("OAuth token")
        .key(.{ .text = "native_account_token" })
        .description("Token from claude setup-token (hidden)")
        .begin(ctx, @src());
    const tok_field = try titan.TextField.new(.{ .text = "native_account_token" })
        .value(&tok_buf)
        .tag("native_account_token")
        .placeholder("Paste setup token")
        .presentation(.password)
        .width(.{ .fixed = controls.px(ctx, KEY_FIELD_WIDTH, 30) })
        .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
        .disabled(pool.asked)
        .show(ctx, @src());
    SettingsRow.end(ctx);
    providers.account_token_len = tok_buf.len;
    providers.account_field_ids[1] = tok_field.id;

    const label_slice = std.mem.trim(
        u8,
        providers.account_label_bytes[0..providers.account_label_len],
        " \t\r\n",
    );
    const tok_slice = std.mem.trim(
        u8,
        providers.account_token_bytes[0..providers.account_token_len],
        " \t\r\n",
    );
    const ready = label_slice.len > 0 and tok_slice.len > 0;
    _ = try SettingsRow.new("").begin(ctx, @src());
    try titan.spacer(ctx, @src(), .none);
    const add_clicked = try titan.Button.wide(ctx, @src(), "Add account", .{
        .tag = "native_account_add",
        .variant = .secondary,
        .disabled = !ready or pool.asked,
    });
    SettingsRow.end(ctx);
    if (!pool.asked and ready and (add_clicked or label_field.submitted or tok_field.submitted)) {
        if (pool.submit_subscription_account(label_slice, tok_slice)) {
            providers.clear_account_fields();
        }
        ctx.refresh(@src());
    }
    const msg = pool.message();
    if (msg.len > 0) {
        _ = try titan.label(ctx, @src(), msg, .{
            .tag = "native_account_message",
            .color = if (pool.message_is_error) .danger else .muted,
        });
    }
}

/// Custom OpenAI-compatible providers form (reference: src/gui/app_providers.odin:836-863).
fn custom_form(ctx: *titan.Context, providers: *Providers) Error!void {
    if (try back_button(ctx, providers)) return;
    _ = try titan.label(ctx, @src(), CUSTOM_TITLE, .{ .role = .bold, .wrap = .none });
    _ = try titan.label(ctx, @src(), CUSTOM_NOTE, .{ .role = .small, .color = .muted });
    const s0 = try prov_field(
        ctx,
        providers,
        0,
        "Name",
        "",
        "provider_custom_name",
        &providers.custom_name_bytes,
        &providers.custom_name_len,
        "ollama",
        false,
    );
    const s1 = try prov_field(
        ctx,
        providers,
        1,
        "Base URL",
        CUSTOM_URL_NOTE,
        "provider_custom_url",
        &providers.custom_url_bytes,
        &providers.custom_url_len,
        "http://localhost:11434/v1",
        false,
    );
    const s2 = try prov_field(
        ctx,
        providers,
        2,
        "API key",
        CUSTOM_KEY_NOTE,
        "provider_key",
        &providers.key_bytes,
        &providers.key_len,
        "",
        true,
    );
    const s3 = try prov_field(
        ctx,
        providers,
        3,
        "Models",
        CUSTOM_MODELS_NOTE,
        "provider_custom_models",
        &providers.custom_models_bytes,
        &providers.custom_models_len,
        "qwen2.5-coder:7b, llama3.1",
        false,
    );
    const ready = providers.custom_name().len > 0 and providers.custom_url().len > 0;
    _ = try SettingsRow.new("").begin(ctx, @src());
    try titan.spacer(ctx, @src(), .none);
    const save = try titan.Button.wide(ctx, @src(), "Test & save", .{
        .tag = "provider_save",
        .disabled = !ready or providers.asked,
    });
    SettingsRow.end(ctx);
    if (!providers.asked and ready and (save or s0 or s1 or s2 or s3)) {
        providers.ask(.custom_save);
        ctx.refresh(@src());
    }
    var remove_idx: ?u8 = null;
    for (providers.custom[0..providers.custom_count], 0..) |*entry, idx| {
        _ = try SettingsRow.new(entry.name())
            .key(.{ .text = entry.name() })
            .description(entry.url())
            .begin(ctx, @src());
        if (try titan.Button.wide(ctx, @src(), "Remove key", .{
            .key = .{ .text = entry.name() },
            .tag = "provider_custom_remove",
            .disabled = providers.asked,
        })) {
            remove_idx = @intCast(idx);
        }
        SettingsRow.end(ctx);
    }
    if (remove_idx) |idx| {
        providers.custom_remove_len = copy(&providers.custom_remove_bytes, providers.custom[idx].name());
        providers.ask(.custom_remove);
        ctx.refresh(@src());
    }
    try form_end(ctx, providers);
}

/// A provider's form: back, its name, its note, its sign-in or key, then the check or outcome.
fn provider_form(ctx: *titan.Context, providers: *Providers, index: u8) Error!void {
    if (try back_button(ctx, providers)) return;
    const provider = &providers.providers[index];
    _ = try titan.label(ctx, @src(), provider.name(), .{ .role = .bold, .wrap = .none });
    const auth = providers.provider_state(index);
    if (api_catalog_managed(provider.id()) and auth != .none) {
        const refreshing = providers.models_refreshing == index;
        const label = if (refreshing) "Refreshing models…" else "Refresh models";
        if (try titan.Button.wide(ctx, @src(), label, .{
            .tag = "provider_models_refresh",
            .disabled = providers.asked,
        }) and !providers.asked) {
            providers.ask(.{ .models = index });
            ctx.refresh(@src());
        }
    }
    const note: titan.element.LabelOptions = .{ .role = .small, .color = .muted };
    const id = provider.id();
    if (std.mem.eql(u8, id, "zai") or std.mem.eql(u8, id, "zai-api")) {
        _ = try titan.label(ctx, @src(), ZAI_NOTE, note);
    }
    if (provider.sign_in) {
        try signin_form(ctx, providers, index);
    } else if (provider.env().len == 0) {
        _ = try titan.label(ctx, @src(), KIND_OAUTH, note);
    } else try key_form(ctx, providers, index, false);
    try form_end(ctx, providers);
}

/// "Checking…" while a key is out to be saved, else how the last call ended.
fn form_end(ctx: *titan.Context, providers: *const Providers) Error!void {
    if (!providers.checking) return outcome_line(ctx, providers);
    _ = try titan.label(ctx, @src(), CHECKING, .{ .tag = "providers_checking", .color = .muted });
}

/// Both credentials use the same save and remove calls. Only the setup token is paste-only.
fn key_form(ctx: *titan.Context, providers: *Providers, index: u8, native: bool) Error!void {
    const provider = &providers.providers[index];
    const env = provider.env();
    var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
    if (provider.key == .shell) {
        const shell = std.mem.print(&note_buffer, SHELL_KEY, .{env}) catch unreachable;
        _ = try titan.label(ctx, @src(), shell, .{ .color = .success });
    }
    const submitted = if (native) try token_input(ctx, providers) else typed: {
        const note = std.mem.print(&note_buffer, KEY_NOTE, .{env}) catch unreachable;
        break :typed try prov_field(
            ctx,
            providers,
            0,
            "API key",
            note,
            "provider_key",
            &providers.key_bytes,
            &providers.key_len,
            "sk-…",
            true,
        );
    };
    _ = try SettingsRow.new("").begin(ctx, @src());
    try titan.spacer(ctx, @src(), .none);
    const empty = providers.key().len == 0;
    const save_label = if (provider.verify) "Verify & save" else "Save";
    const save = try titan.Button.wide(ctx, @src(), save_label, .{
        .tag = "provider_save",
        .disabled = empty or providers.asked,
    });
    const remove = provider.key == .file and try titan.Button.wide(ctx, @src(), "Remove key", .{
        .tag = "provider_remove",
        .disabled = providers.asked,
    });
    SettingsRow.end(ctx);
    if (providers.asked) return;
    var call: ?Call = null;
    if ((save or submitted) and !empty) call = .{ .set = index };
    if (remove) call = .{ .remove = index };
    providers.ask(call orelse return);
    ctx.refresh(@src());
}

/// The edit control never gets the token bytes. A new paste replaces the whole token.
fn token_input(ctx: *titan.Context, providers: *Providers) Error!bool {
    var empty: [0]u8 = .{};
    var buffer: TextBuffer = .init(&empty);
    const input = try titan.TextField.new(.none).value(&buffer)
        .tag("provider_key")
        .placeholder("Paste setup token")
        .placeholder_focused(true)
        .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
        .disabled(providers.asked)
        .paste_hook(.{ .context = providers, .function = token_paste })
        .show(ctx, @src());
    if (input.changed) ctx.refresh(@src());
    if (providers.key_len > 0) {
        _ = try titan.label(ctx, @src(), "Token ready to save (hidden)", .{
            .color = .muted,
            .wrap = .none,
        });
    }
    return input.submitted;
}

fn token_paste(context: *anyopaque, pasted: []const u8) ?[]const u8 {
    const providers: *Providers = @ptrCast(@alignCast(context));
    if (providers.asked) return "";
    providers.clear_editor();
    const token = std.mem.trim(u8, pasted, " \t\r\n");
    if (token.len > KEY_BYTES_MAX) {
        providers.outcome = .failed;
        providers.message_len = copy(&providers.message_bytes, "The setup token is too long");
    } else {
        @memcpy(providers.key_bytes[0..token.len], token);
        providers.key_len = @intCast(token.len);
    }
    return "";
}

/// The form of a provider that signs in in the browser: "Sign in with ChatGPT" (or "Cancel"
/// while it waits) and, for a login in the env file, "Sign out".
fn signin_form(ctx: *titan.Context, providers: *Providers, index: u8) Error!void {
    const provider = &providers.providers[index];
    _ = try titan.label(ctx, @src(), CHATGPT_NOTE, .{ .color = .muted });
    _ = try titan.label(ctx, @src(), CHATGPT_CONNECT, .{ .color = .muted });
    if (provider.key == .shell) {
        var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
        const shell = std.mem.print(&note_buffer, SHELL_KEY, .{provider.env()}) catch
            unreachable;
        _ = try titan.label(ctx, @src(), shell, .{ .color = .success });
    }
    const waiting = providers.signin == .waiting;
    _ = try SettingsRow.new("").begin(ctx, @src());
    try titan.spacer(ctx, @src(), .none);
    var cancel = false;
    var sign_in = false;
    if (waiting) {
        cancel = try titan.Button.wide(ctx, @src(), "Cancel", .{
            .tag = "provider_cancel",
            .disabled = providers.asked,
        });
    } else sign_in = try titan.Button.wide(ctx, @src(), "Sign in with ChatGPT", .{
        .tag = "provider_signin",
        .disabled = providers.asked,
    });
    const sign_out = provider.key == .file and try titan.Button.wide(ctx, @src(), "Sign out", .{
        .tag = "provider_signout",
        .disabled = providers.asked or waiting,
    });
    SettingsRow.end(ctx);
    if (waiting) {
        _ = try titan.label(
            ctx,
            @src(),
            CHATGPT_WAIT,
            .{ .tag = "provider_wait", .color = .muted },
        );
    }
    if (providers.asked) return;
    var call: ?Call = null;
    if (sign_in) call = .{ .sign_in = index };
    if (cancel) call = .{ .cancel = index };
    if (sign_out) call = .{ .sign_out = index };
    providers.ask(call orelse return);
    ctx.refresh(@src());
}

fn outcome_line(ctx: *titan.Context, providers: *const Providers) Error!void {
    const options: titan.element.LabelOptions = .{ .tag = "providers_outcome", .color = .success };
    switch (providers.outcome) {
        .none => {},
        .saved => _ = try titan.label(
            ctx,
            @src(),
            if (providers.message().len > 0) providers.message() else SAVED,
            options,
        ),
        .removed => _ = try titan.label(
            ctx,
            @src(),
            if (providers.message().len > 0) providers.message() else "Key removed",
            options,
        ),
        .signed_in => _ = try titan.label(ctx, @src(), providers.message(), options),
        .failed => {
            var failed = options;
            failed.color = .danger;
            _ = try titan.label(ctx, @src(), providers.message(), failed);
        },
    }
}

const testing = std.testing;

test "settings providers: the page asks for the list, then sets and removes a key" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const listed = [_]wire.ProviderInfo{
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY" },
        .{ .id = "zai", .name = "Z.ai Coding Plan", .key_env = "ZAI_API_KEY", .key = .shell },
        .{ .id = "openai-chatgpt", .name = "", .key_env = "" },
    };
    providers.fill(.{ .providers = &listed, .env_file = "/home/u/.ymir/env" }, .list);
    try testing.expect(providers.loaded);
    try testing.expectEqual(null, providers.take_wanted());
    try testing.expectEqual(3, providers.count);
    try testing.expectEqualStrings("zai", providers.id(1));
    // A provider with no name shows its id.
    try testing.expectEqualStrings("openai-chatgpt", providers.providers[2].name());
    try testing.expectEqual(wire.KeySource.shell, providers.providers[1].key);
    // The typed key goes with no space around it; the reply of a set clears it.
    const typed = "  zk-123 \n";
    @memcpy(providers.key_bytes[0..typed.len], typed);
    providers.key_len = typed.len;
    try testing.expectEqualStrings("zk-123", providers.key());
    providers.view = .{ .provider = 0 };
    providers.ask(.{ .set = 0 });
    try testing.expectEqual(Call{ .set = 0 }, providers.take_wanted().?);
    try testing.expectEqual(null, providers.take_wanted());
    providers.fill(.{ .providers = &listed }, .{ .set = 0 });
    try testing.expectEqual(Outcome.saved, providers.outcome);
    try testing.expectEqual(0, providers.key_len);
    try testing.expect(!providers.asked);
    try testing.expectEqual(View{ .provider = 0 }, providers.view);
    providers.fill(.{ .providers = &listed }, .{ .remove = 0 });
    try testing.expectEqual(Outcome.removed, providers.outcome);
    // A refusal keeps its reason.
    providers.refused("key: one line of printable ASCII with no space or quote");
    try testing.expectEqual(Outcome.failed, providers.outcome);
    try testing.expectEqualStrings(
        "key: one line of printable ASCII with no space or quote",
        providers.message(),
    );
    // A shorter list closes a form past its end.
    providers.view = .{ .provider = 2 };
    providers.fill(.{ .providers = listed[0..1] }, .list);
    try testing.expect(providers.view == .list);
}

test "settings providers: a sign-in opens its page once and shows how it ended" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const listed = [_]wire.ProviderInfo{
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY" },
        .{
            .id = "openai-chatgpt",
            .name = "ChatGPT",
            .key_env = "CHATGPT_ACCESS_TOKEN",
            .sign_in = true,
        },
    };
    const waiting: wire.Signin = .{ .phase = .waiting };
    providers.fill(.{ .providers = &listed, .signin = waiting }, .{ .sign_in = 1 });
    try testing.expect(providers.providers[1].sign_in);
    try testing.expect(!providers.providers[0].sign_in);
    try testing.expectEqual(wire.SigninPhase.waiting, providers.signin);
    try testing.expectEqual(Outcome.none, providers.outcome);
    // The page's URL opens once; a URL past the limit does not open.
    try testing.expectEqual(null, providers.take_web_url());
    providers.want_web_url("https://auth.openai.com/oauth/authorize?x=1");
    const url = providers.take_web_url().?;
    try testing.expectEqualStrings("https://auth.openai.com/oauth/authorize?x=1", url);
    try testing.expectEqual(0, url.ptr[url.len]);
    try testing.expectEqual(null, providers.take_web_url());
    const long: [URL_BYTES_MAX + 1]u8 = @splat('a');
    providers.want_web_url(&long);
    try testing.expectEqual(null, providers.take_web_url());
    // A list while it waits shows nothing; the list after its end shows the outcome.
    providers.fill(.{ .providers = &listed, .signin = waiting }, .list);
    try testing.expectEqual(Outcome.none, providers.outcome);
    const signed: wire.Signin = .{ .phase = .signed_in, .message = "Signed in to ChatGPT" };
    providers.fill(.{ .providers = &listed, .signin = signed }, .list);
    try testing.expectEqual(Outcome.signed_in, providers.outcome);
    try testing.expectEqualStrings("Signed in to ChatGPT", providers.message());
    // A later list does not show it again.
    providers.outcome = .none;
    providers.fill(.{ .providers = &listed, .signin = signed }, .list);
    try testing.expectEqual(Outcome.none, providers.outcome);
    // A sign-in that fails at its start shows why.
    const busy: wire.Signin = .{
        .phase = .failed,
        .message = "The provider refused it (Port 1455 is taken: another sign-in is open)",
    };
    providers.fill(.{ .providers = &listed, .signin = busy }, .{ .sign_in = 1 });
    try testing.expectEqual(Outcome.failed, providers.outcome);
    try testing.expectEqualStrings(busy.message, providers.message());
    // A sign-out shows "Key removed", as a removed key does.
    providers.fill(.{ .providers = &listed }, .{ .sign_out = 1 });
    try testing.expectEqual(Outcome.removed, providers.outcome);
    try testing.expectEqual(wire.SigninPhase.none, providers.signin);
}

const PageProbe = struct {
    palette: *palette_file.Palette,

    pub fn run(probe: PageProbe, ctx: *titan.Context) Error!void {
        _ = try PageColumn.new().max_width(null).begin(ctx, @src());
        defer PageColumn.end(ctx);
        _ = try draw(ctx, probe.palette, &.{});
    }
};

test "settings providers: native setup works without a host row" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(testing.allocator, .cells(100, 32));
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };

    providers.open_native_subscription();
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .list = {} }, providers.take_wanted().?);
    try testing.expect(!providers.loaded);
    try testing.expectEqual(0, providers.count);
    try testing.expect(std.mem.find(u8, screen.recorded(), native_subscription.name) != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "claude setup-token") != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), native_subscription.key_env) != null);
    try testing.expect(ctx.find_tag("provider_key") == null);
    try testing.expect(ctx.find_tag("provider_save") == null);
    try testing.expect(ctx.find_tag("provider_remove") == null);

    providers.refused("No open session");
    _ = try screen.settle(ctx, probe);
    try testing.expect(std.mem.find(u8, screen.recorded(), "claude setup-token") != null);
    try testing.expect(ctx.find_tag("provider_save") == null);
    try testing.expectEqual(null, providers.take_wanted());
    try screen.click_tag(ctx, "providers_back");
    _ = try screen.settle(ctx, probe);
    try testing.expect(ctx.find_tag("providers_note") != null);
    try testing.expect(ctx.find_tag("provider_open") == null);
}

test "settings providers: native setup saves a hidden token and removes it by host index" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    const metrics: titan.Metrics = .pixels(.{ .width = 1000, .height = 600 }, 1);
    var screen: titan.testing.Testing = .init(testing.allocator, metrics);
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };
    const other: wire.ProviderInfo = .{ .id = "other", .key_env = "OTHER_KEY" };
    var native: wire.ProviderInfo = .{
        .id = native_subscription.id,
        .name = native_subscription.name,
        .key_env = native_subscription.key_env,
    };

    providers.open_native_subscription();
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .list = {} }, providers.take_wanted().?);
    providers.fill(.{ .providers = &.{other} }, .list);
    _ = try screen.settle(ctx, probe);
    try testing.expect(ctx.find_tag("provider_key") == null);
    try testing.expectEqual(null, providers.take_wanted());
    var incompatible = native;
    incompatible.key_env = other.key_env;
    providers.fill(.{ .providers = &.{incompatible} }, .list);
    _ = try screen.settle(ctx, probe);
    try testing.expect(ctx.find_tag("provider_key") == null);
    try testing.expectEqual(null, providers.take_wanted());

    providers.fill(.{ .providers = &.{ other, native } }, .list);
    _ = try screen.settle(ctx, probe);
    try testing.expect(ctx.find_tag("provider_remove") == null);
    try screen.click_tag(ctx, "provider_key");
    _ = try screen.settle(ctx, probe);
    const token = "fixture-token-not-a-credential";
    try screen.paste(token ++ "\n");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqualStrings(token, providers.key());
    try testing.expect(std.mem.find(u8, screen.recorded(), token) == null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Token ready to save") != null);
    try testing.expectEqual(null, providers.take_wanted());

    try screen.click_tag(ctx, "provider_save");
    _ = try screen.settle(ctx, probe);
    const save = providers.take_wanted().?;
    try testing.expectEqual(Call{ .set = 1 }, save);
    try testing.expectEqualStrings(native_subscription.id, providers.id(save.set));
    try testing.expectEqualStrings(token, providers.key());
    native.key = .file;
    // A reply can move the row; removal still targets the native provider.
    providers.fill(.{ .providers = &.{ native, other } }, save);
    _ = try screen.settle(ctx, probe);
    try testing.expectEqualStrings("", providers.key());
    try screen.click_tag(ctx, "provider_remove");
    _ = try screen.settle(ctx, probe);
    const remove = providers.take_wanted().?;
    try testing.expectEqual(Call{ .remove = 0 }, remove);
    native.key = .none;
    providers.fill(.{ .providers = &.{ native, other } }, remove);
    _ = try screen.settle(ctx, probe);
    try testing.expect(ctx.find_tag("provider_remove") == null);

    try screen.click_tag(ctx, "provider_key");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(ctx.find_tag("provider_key").?, ctx.focus);
    try screen.paste(token);
    _ = try screen.settle(ctx, probe);
    try testing.expectEqualStrings(token, providers.key());
    try screen.click_tag(ctx, "provider_save");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .set = 0 }, providers.take_wanted().?);
    providers.refused("Fixture refusal");
    providers.open_native_subscription();
    _ = try screen.settle(ctx, probe);
    try testing.expectEqualStrings("", providers.key());
    try testing.expect(providers.outcome == .none);
    try testing.expect(ctx.find_tag("providers_outcome") == null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Token ready to save") == null);
    try testing.expectEqual(null, providers.take_wanted());
}

// reference: src/gui/app_providers.odin:691, :695, :697, :700; src/i18n/i18n.odin:1974, 1980,
// 2015, 2017
test "settings providers: each row says how it is connected" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(testing.allocator, .cells(160, 48));
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };
    const listed = [_]wire.ProviderInfo{
        .{
            .id = native_subscription.id,
            .name = native_subscription.name,
            .key_env = native_subscription.key_env,
        },
        .{
            .id = "openai-chatgpt",
            .name = "ChatGPT Subscription (direct API)",
            .key_env = "CHATGPT_ACCESS_TOKEN",
            .key = .file,
            .sign_in = true,
        },
        .{ .id = "zai", .name = "Z.ai Coding Plan", .key_env = "ZAI_API_KEY", .key = .shell },
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY", .key = .file },
    };
    providers.fill(.{ .providers = &listed, .env_file = "/home/u/.ymir/env" }, .list);
    _ = try screen.settle(ctx, probe);
    const shown = screen.recorded();
    try testing.expect(std.mem.find(u8, shown, "Sign in with your account") != null);
    try testing.expect(std.mem.find(u8, shown, "Signed in to ChatGPT") != null);
    try testing.expect(std.mem.find(u8, shown, "API key from ZAI_API_KEY") != null);
    try testing.expect(std.mem.find(u8, shown, "Key in ymir's env file") != null);
    try testing.expect(std.mem.find(u8, shown, "Setup token") == null);
}

// reference: src/gui/app_providers.odin:30, :661
test "settings providers: the open page asks for the list again after a minute" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(testing.allocator, .cells(120, 40));
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };
    const listed = [_]wire.ProviderInfo{
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY" },
    };
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .list = {} }, providers.take_wanted().?);
    providers.fill(.{ .providers = &listed }, .{ .remove = 0 });
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(null, providers.take_wanted());
    screen.clock_ms += 60_000;
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .list = {} }, providers.take_wanted().?);
    // The check does not take away the outcome on the page.
    try testing.expectEqual(Outcome.removed, providers.outcome);
}

// reference: src/gui/app_providers.odin:761, :817 (mask), :864; src/i18n/i18n.odin:2004
test "settings providers: a key form notes Z.ai, hides the key and shows the check" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    const metrics: titan.Metrics = .pixels(.{ .width = 1000, .height = 700 }, 1);
    var screen: titan.testing.Testing = .init(testing.allocator, metrics);
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };
    const listed = [_]wire.ProviderInfo{
        .{ .id = "zai", .name = "Z.ai Coding Plan", .key_env = "ZAI_API_KEY" },
    };
    providers.fill(.{ .providers = &listed }, .list);
    providers.view = .{ .provider = 0 };
    _ = try screen.settle(ctx, probe);
    const zai = "Use a key for this endpoint. GLM 5.3 is listed as a published fallback; " ++
        "availability depends on your account. Coding Plan and API keys are separate.";
    try testing.expectEqualStrings(zai, ZAI_NOTE);
    // The note wraps: its first words show.
    try testing.expect(std.mem.find(u8, screen.recorded(), "Use a key for this") != null);
    try screen.click_tag(ctx, "provider_key");
    _ = try screen.settle(ctx, probe);
    try screen.write_text("zk-123");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqualStrings("zk-123", providers.key());
    try testing.expect(std.mem.find(u8, screen.recorded(), "zk-123") == null);
    try screen.click_tag(ctx, "provider_save");
    _ = try screen.settle(ctx, probe);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Checking…") != null);
    try testing.expectEqual(Call{ .set = 0 }, providers.take_wanted().?);
    providers.fill(.{ .providers = &listed }, .{ .set = 0 });
    _ = try screen.settle(ctx, probe);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Checking…") == null);
    try testing.expect(std.mem.find(u8, screen.recorded(), SAVED) != null);
}

test "settings providers: a copy cuts at a codepoint boundary" {
    var bytes: [4]u8 = undefined;
    try testing.expectEqual(2, copy(&bytes, "ab←"));
    try testing.expectEqualStrings("ab", bytes[0..2]);
    try testing.expectEqual(3, copy(&bytes, "abc←"));
    try testing.expectEqual(4, copy(&bytes, "abcd"));
}

// reference: src/gui/app_providers.odin:330, :510, :523, :530, :538, :548
test "settings providers: auth state helpers, model merge, and handoff summary" {
    var p: Providers = .{};
    const listed = [_]wire.ProviderInfo{
        .{ .id = "openai", .name = "OpenAI", .key_env = "OPENAI_API_KEY" },
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY" },
    };
    p.fill(.{ .providers = &listed, .claude = .{ .known = true } }, .list);
    try testing.expect(p.providers_none());
    try testing.expect(!p.claude_ready());
    try testing.expect(!p.subscription_login_ready());
    try testing.expectEqual(ProvAuth.none, p.provider_state(0));
    try testing.expect(api_catalog_managed("openai"));
    try testing.expect(!api_catalog_managed("custom"));

    const signed_in = [_]wire.ProviderInfo{
        .{ .id = "openai", .name = "OpenAI", .key_env = "OPENAI_API_KEY", .key = .shell },
        .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY", .key = .file, .verify = true },
    };
    p.fill(.{
        .providers = &signed_in,
        .claude = .{ .known = true, .logged_in = true, .method = "claude.ai", .email = "u@example.com", .plan = "Max" },
    }, .list);
    try testing.expect(!p.providers_none());
    try testing.expect(p.claude_ready());
    try testing.expect(p.subscription_login_ready());
    try testing.expectEqual(ProvAuth.shell, p.provider_state(0));
    try testing.expectEqual(ProvAuth.file, p.provider_state(1));

    var models: std.ArrayList(wire.ModelInfo) = .empty;
    defer models.deinit(testing.allocator);
    try models.append(testing.allocator, .{ .id = "old-gpt", .provider = "openai", .name = "Old GPT" });
    try models.append(testing.allocator, .{ .id = "claude-4", .provider = "anthropic", .name = "Claude 4" });
    try testing.expect(has_model(models.items, "openai", "old-gpt"));
    try testing.expect(!has_model(models.items, "openai", "gpt-5"));

    const incoming = [_]wire.ModelInfo{
        .{ .id = "gpt-5", .provider = "openai", .name = "GPT-5", .context_window = 200_000 },
    };
    try testing.expect(try merge_models(testing.allocator, &models, "openai", &incoming));
    try testing.expect(!has_model(models.items, "openai", "old-gpt"));
    try testing.expect(has_model(models.items, "openai", "gpt-5"));
    try testing.expect(has_model(models.items, "anthropic", "claude-4"));
    // Merging identical models reports no change.
    try testing.expect(!try merge_models(testing.allocator, &models, "openai", &incoming));
}

// reference: src/gui/app_providers.odin:613 (handoff_text)
test "settings providers: handoff_text summarizes asks, files, commands, and last answer" {
    var buf: [HANDOFF_MAX + 128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try handoff_text(&w, "Claude Code", &.{
        .{ .user = "Fix the build" },
        .{ .edit_file = "ui/app/settings_providers.zig" },
        .{ .edit_file = "ui/app/settings_providers.zig" },
        .bash,
        .bash,
        .{ .assistant = "Updated provider form and verified tests." },
    });
    const out = w.buffered();
    try testing.expect(std.mem.find(u8, out, "Claude Code ran") != null);
    try testing.expect(std.mem.find(u8, out, "Fix the build") != null);
    try testing.expect(std.mem.find(u8, out, "ui/app/settings_providers.zig") != null);
    try testing.expect(std.mem.find(u8, out, "2") != null);
    try testing.expect(std.mem.find(u8, out, "Updated provider form") != null);
}

// reference: src/gui/app_providers.odin:683, :729, :743 (provider_tile, prov_field, provider_form)
test "settings providers: custom provider CRUD form and Refresh models dispatch calls" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(
        testing.allocator,
        .pixels(.{ .width = 1000, .height = 750 }, 1),
    );
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };

    const listed = [_]wire.ProviderInfo{
        .{ .id = "openai", .name = "OpenAI", .key_env = "OPENAI_API_KEY", .key = .file, .verify = true },
    };
    const custom = [_]wire.CustomProvider{
        .{ .name = "local-vllm", .url = "http://localhost:8000/v1" },
    };
    providers.fill(.{ .providers = &listed, .custom = &custom }, .list);
    _ = try screen.settle(ctx, probe);
    try testing.expect(ctx.find_tag("provider_custom_open") != null);

    // Open OpenAI form: verify=true shows "Verify & save" and "Refresh models".
    providers.view = .{ .provider = 0 };
    _ = try screen.settle(ctx, probe);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Verify & save") != null);
    try testing.expect(ctx.find_tag("provider_models_refresh") != null);
    try screen.click_tag(ctx, "provider_models_refresh");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .models = 0 }, providers.take_wanted().?);
    providers.fill_models(.{ .models = &.{.{ .id = "gpt-5", .provider = "openai" }} });
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(@as(?u8, null), providers.models_refreshing);
    try testing.expect(providers.outcome != .failed);

    // Open Custom provider form: fill name & URL, then Save -> Call.custom_save.
    providers.open_custom();
    _ = try screen.settle(ctx, probe);
    try testing.expect(std.mem.find(u8, screen.recorded(), "local-vllm") != null);
    try screen.click_tag(ctx, "provider_custom_name");
    _ = try screen.settle(ctx, probe);
    try screen.write_text("ollama");
    try screen.click_tag(ctx, "provider_custom_url");
    _ = try screen.settle(ctx, probe);
    try screen.write_text("http://127.0.0.1:11434/v1");
    _ = try screen.settle(ctx, probe);
    try screen.click_tag(ctx, "provider_save");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .custom_save = {} }, providers.take_wanted().?);
    try testing.expectEqualStrings("ollama", providers.custom_name());
    try testing.expectEqualStrings("http://127.0.0.1:11434/v1", providers.custom_url());
}

test "settings providers: native form lists subscription accounts, adds and removes" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(testing.allocator, .cells(100, 50));
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };

    providers.open_native_subscription();
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(Call{ .list = {} }, providers.take_wanted().?);
    try testing.expectEqual(@as(?settings_pool.Call, .list), providers.pool.take_call());

    const now_ms: i64 = @intCast(ctx.now_ms);
    providers.pool.apply(.{
        .slots = &.{
            .{
                .id = "claude1",
                .provider = "anthropic",
                .kind = .oauth_token,
                .active_leases = 1,
            },
            .{
                .id = "claude2",
                .provider = "claude-subscription",
                .kind = .oauth_token,
                .cooldown_until_ms = now_ms + (4 * 60 + 15) * 60_000,
            },
        },
        .rules = &.{},
        .safety_cap = .{},
    });
    _ = try screen.settle(ctx, probe);
    try testing.expect(std.mem.find(u8, screen.recorded(), "claude1") != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Active") != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "claude2") != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Window reopens in 4h 15m") != null);

    // Add a third account right from the native form.
    @memcpy(providers.account_label_bytes[0..7], "claude3");
    providers.account_label_len = 7;
    @memcpy(providers.account_token_bytes[0..12], "sk-ant-oat-3");
    providers.account_token_len = 12;
    _ = try screen.settle(ctx, probe);
    try screen.click_tag(ctx, "native_account_add");
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(@as(?settings_pool.Call, .add_slot), providers.pool.take_call());
    try testing.expectEqualStrings("claude3", providers.pool.slot_id());
    try testing.expectEqualStrings("claude-subscription", providers.pool.slot_provider());
    try testing.expectEqual(wire.PoolSlotKind.oauth_token, providers.pool.slot_kind);
    try testing.expectEqualStrings("sk-ant-oat-3", providers.pool.pending_secret());
    try testing.expectEqual(@as(u32, 0), providers.account_token_len);
}
test "settings providers: clicking a provider or custom tile row opens its form" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try titan.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: titan.testing.Testing = .init(
        testing.allocator,
        .pixels(.{ .width = 1000, .height = 900 }, 1),
    );
    defer screen.deinit();
    const probe: PageProbe = .{ .palette = &palette };

    providers.fill(.{
        .env_file = "~/.ymir/env",
        .providers = &.{
            .{ .id = "zai", .name = "Z.ai Coding Plan", .key_env = "ZAI_API_KEY" },
        },
        .claude = .{ .known = true, .logged_in = false },
    }, .list);
    _ = try screen.settle(ctx, probe);
    const frame1 = try titan.renderer.run_frame(ctx, &screen, probe);

    try testing.expect(std.mem.find(u8, screen.recorded(), "Add a provider") != null);
    try testing.expect(
        std.mem.find(u8, screen.recorded(), "Custom URL (OpenAI-compatible)") != null,
    );

    // Clicking the row body (not only the Connect button) opens the Z.ai key form.
    var zai_point: ?titan.metrics.Point = null;
    for (frame1.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, frame1.bytes(cmd.kind.text.text), "Z.ai Coding Plan")) {
            zai_point = .{ .x = cmd.box.x + 8, .y = cmd.box.y + cmd.box.height / 2 };
            break;
        }
    }
    try testing.expect(zai_point != null);
    try screen.click(zai_point.?);
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(View{ .provider = 0 }, providers.view);
    try testing.expect(std.mem.find(u8, screen.recorded(), "API key") != null);

    providers.view = .list;
    _ = try screen.settle(ctx, probe);
    const frame2 = try titan.renderer.run_frame(ctx, &screen, probe);
    var custom_point: ?titan.metrics.Point = null;
    for (frame2.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, frame2.bytes(cmd.kind.text.text), "Custom URL (OpenAI-compatible)")) {
            custom_point = .{ .x = cmd.box.x + 8, .y = cmd.box.y + cmd.box.height / 2 };
            break;
        }
    }
    try testing.expect(custom_point != null);
    try screen.click(custom_point.?);
    _ = try screen.settle(ctx, probe);
    try testing.expectEqual(View.custom, providers.view);
    try testing.expect(std.mem.find(u8, screen.recorded(), "Base URL") != null);
}
