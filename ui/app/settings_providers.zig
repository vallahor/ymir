//! Settings > Providers: each built-in provider with the source of its key, and a form that sets
//! or removes its key in ymir's env file (`x-ymir/providers/key`). A key exported in the shell
//! wins over the file's. A provider that signs in in the browser (ChatGPT) has "Sign in" and
//! "Sign out" instead (`x-ymir/providers/signin`). The strings are the reference's Providers page.
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const palette_file = @import("palette.zig");
const Status = @import("status.zig").Status;
const controls = @import("settings_controls.zig");

const wire = ymir_client.wire;
const TextBuffer = ymui.text_input.TextBuffer;

pub const native_subscription = @import("native_subscription").NATIVE_SUBSCRIPTION;

pub const Error = ymui.context.Error || std.mem.Allocator.Error;

/// The providers the page keeps; more do not show.
pub const PROVIDERS_MAX = 32;
const ID_BYTES_MAX = 48;
const NAME_BYTES_MAX = 64;
const ENV_BYTES_MAX = 64;
const PATH_BYTES_MAX = 512;
/// The longest key the server takes.
pub const KEY_BYTES_MAX = 4096;
const MESSAGE_BYTES_MAX = 240;
/// The bytes of the env file's path that the note shows: its end, after "…".
const PATH_SHOWN_MAX = 47;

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
};

const View = union(enum) { list, provider: u8, native_subscription };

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

    /// Opens the setup view even before the host has sent its list.
    pub fn open_native_subscription(providers: *Providers) void {
        providers.view = .native_subscription;
        providers.clear_editor();
        if (providers.native_index == null and !providers.asked) providers.loaded = false;
    }

    fn clear_key(providers: *Providers) void {
        @memset(&providers.key_bytes, 0);
        providers.key_len = 0;
    }

    fn clear_editor(providers: *Providers) void {
        providers.clear_key();
        providers.outcome = .none;
        providers.message_len = 0;
    }

    /// The call the page asked for, once.
    pub fn take_wanted(providers: *Providers) ?Call {
        const call = providers.wanted orelse return null;
        providers.wanted = null;
        return call;
    }

    /// The call goes after this frame; the page waits for its reply.
    fn ask(providers: *Providers, call: Call) void {
        providers.asked = true;
        providers.wanted = call;
        providers.outcome = .none;
        providers.checking = call == .set;
    }

    /// Escape in a provider's form: back to the list. False: the list shows already.
    pub fn escape(providers: *Providers) bool {
        if (providers.view == .list) return false;
        providers.view = .list;
        providers.clear_editor();
        return true;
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
        for (result.providers) |listed| {
            if (providers.count == PROVIDERS_MAX) break;
            if (listed.id.len > ID_BYTES_MAX or listed.key_env.len > ENV_BYTES_MAX) continue;
            const provider = &providers.providers[providers.count];
            provider.* = .{ .key = listed.key, .sign_in = listed.sign_in };
            const shown = if (listed.name.len > 0) listed.name else listed.id;
            provider.id_len = copy(&provider.id_bytes, listed.id);
            provider.name_len = copy(&provider.name_bytes, shown);
            provider.env_len = copy(&provider.env_bytes, listed.key_env);
            if (std.mem.eql(u8, listed.id, native_subscription.id)) {
                providers.native_index = providers.count;
            }
            providers.count += 1;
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
            .list => {},
            .set => {
                providers.outcome = .saved;
                providers.clear_key();
            },
            .remove, .sign_out => providers.outcome = .removed,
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

    /// The server refused the call: the reason shows. A refused list shows an empty page.
    pub fn refused(providers: *Providers, reason: []const u8) void {
        providers.loaded = true;
        providers.asked = false;
        providers.checking = false;
        providers.outcome = .failed;
        providers.message_len = copy(&providers.message_bytes, reason);
    }
};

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
    ctx: *ymui.Context,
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
fn page_providers(ctx: *ymui.Context, providers: *Providers) Error!void {
    switch (providers.view) {
        .native_subscription => return native_form(ctx, providers),
        .provider => |index| return provider_form(ctx, providers, index),
        .list => if (!providers.loaded) {
            _ = try ymui.label(ctx, @src(), "Loading…", .{ .color = .muted, .wrap = .none });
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
    _ = try ymui.label(ctx, @src(), note, .{ .tag = "providers_note", .color = .muted });
    for ([_]bool{ true, false }) |connected| {
        const section: ymui.element.LabelOptions = .{
            .key = .{ .number = @intFromBool(connected) },
            .role = .small,
            .color = .accent,
        };
        const heading = if (connected) "Connected" else "Add a provider";
        _ = try ymui.label(ctx, @src(), heading, section);
        var shown: u32 = 0;
        for (providers.providers[0..providers.count], 0..) |*provider, index| {
            if ((provider.key != .none) != connected) continue;
            shown += 1;
            const provider_index: u8 = @intCast(index);
            const native = providers.native_index == provider_index;
            if (try provider_tile(ctx, provider, provider_index, connected, native)) {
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
        if (shown == 0) {
            const empty = if (connected) "None yet" else "All of them are connected";
            const options: ymui.element.LabelOptions = .{
                .key = .{ .number = @intFromBool(connected) },
                .color = .muted,
            };
            _ = try ymui.label(ctx, @src(), empty, options);
        }
    }
    try outcome_line(ctx, providers);
}

/// A provider's settings row: its name, how it is connected under it, and "Manage" or
/// "Connect". True on the button.
fn provider_tile(
    ctx: *ymui.Context,
    provider: *const Provider,
    index: u8,
    connected: bool,
    native: bool,
) Error!bool {
    var how_buffer: [ENV_BYTES_MAX + 32]u8 = undefined;
    const how = switch (provider.key) {
        .none => if (native) KIND_OAUTH else if (provider.sign_in)
            CHATGPT_KIND
        else if (provider.env().len == 0) KIND_OAUTH else "API key",
        .shell => std.mem.print(&how_buffer, "API key from {s}", .{provider.env()}) catch
            unreachable,
        .file => if (provider.sign_in) CHATGPT_IN else "Key in ymir's env file",
    };
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .title = provider.name(),
        .description = how,
    });
    const opened = try ymui.button(ctx, @src(), if (connected) "Manage" else "Connect", .{
        .key = .{ .number = index },
        .tag = "provider_open",
    });
    controls.settings_row_end(ctx);
    return opened;
}

/// True when the user goes back to the list.
fn back_button(ctx: *ymui.Context, providers: *Providers) Error!bool {
    if (!try ymui.button(ctx, @src(), "← Providers", .{ .tag = "providers_back" })) return false;
    providers.view = .list;
    providers.clear_editor();
    ctx.focus = .none;
    ctx.refresh(@src());
    return true;
}

fn native_form(ctx: *ymui.Context, providers: *Providers) Error!void {
    if (try back_button(ctx, providers)) return;
    _ = try ymui.label(ctx, @src(), native_subscription.name, .{ .role = .bold, .wrap = .none });
    const manual = "Run this command yourself in a terminal with Claude Code:";
    _ = try ymui.label(ctx, @src(), manual, .{ .color = .muted });
    _ = try ymui.label(ctx, @src(), "claude setup-token", .{ .role = .mono, .wrap = .none });
    const help = "Set " ++ native_subscription.key_env ++ " in the environment that starts " ++
        "your ymir host.";
    _ = try ymui.label(ctx, @src(), help, .{ .color = .muted });
    if (providers.native_key_index()) |index| {
        const save_help = "Or paste the token here to save it in ymir's env file.";
        _ = try ymui.label(ctx, @src(), save_help, .{ .color = .muted });
        try key_form(ctx, providers, index, true);
        return form_end(ctx, providers);
    }
    const no_row = "Token editing needs a provider entry from your ymir host.";
    _ = try ymui.label(ctx, @src(), no_row, .{ .color = .muted });
    try outcome_line(ctx, providers);
}

/// A provider's form: back, its name, its note, its sign-in or key, then the check or outcome.
fn provider_form(ctx: *ymui.Context, providers: *Providers, index: u8) Error!void {
    if (try back_button(ctx, providers)) return;
    const provider = &providers.providers[index];
    _ = try ymui.label(ctx, @src(), provider.name(), .{ .role = .bold, .wrap = .none });
    const note: ymui.element.LabelOptions = .{ .role = .small, .color = .muted };
    const id = provider.id();
    if (std.mem.eql(u8, id, "zai") or std.mem.eql(u8, id, "zai-api")) {
        _ = try ymui.label(ctx, @src(), ZAI_NOTE, note);
    }
    if (provider.sign_in) {
        try signin_form(ctx, providers, index);
    } else if (provider.env().len == 0) {
        _ = try ymui.label(ctx, @src(), KIND_OAUTH, note);
    } else try key_form(ctx, providers, index, false);
    try form_end(ctx, providers);
}

/// "Checking…" while a key is out to be saved, else how the last call ended.
fn form_end(ctx: *ymui.Context, providers: *const Providers) Error!void {
    if (!providers.checking) return outcome_line(ctx, providers);
    _ = try ymui.label(ctx, @src(), CHECKING, .{ .tag = "providers_checking", .color = .muted });
}

/// Both credentials use the same save and remove calls. Only the setup token is paste-only.
fn key_form(ctx: *ymui.Context, providers: *Providers, index: u8, native: bool) Error!void {
    const provider = &providers.providers[index];
    const env = provider.env();
    var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
    if (provider.key == .shell) {
        const shell = std.mem.print(&note_buffer, SHELL_KEY, .{env}) catch unreachable;
        _ = try ymui.label(ctx, @src(), shell, .{ .color = .success });
    }
    const submitted = if (native) try token_input(ctx, providers) else typed: {
        // The key's settings row: its title and note at the left, the hidden field at the right.
        const note = std.mem.print(&note_buffer, KEY_NOTE, .{env}) catch unreachable;
        _ = try controls.settings_row_begin(ctx, @src(), .{
            .title = "API key",
            .description = note,
        });
        defer controls.settings_row_end(ctx);
        var buffer: TextBuffer = .{ .bytes = &providers.key_bytes, .len = providers.key_len };
        const typed = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
            .tag = "provider_key",
            .placeholder = "sk-…",
            .presentation = .password,
            .width = .{ .fixed = controls.px(ctx, KEY_FIELD_WIDTH, 34) },
            .fill = if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null,
        });
        providers.key_len = buffer.len;
        break :typed typed.submitted;
    };
    _ = try controls.settings_row_begin(ctx, @src(), .{ .title = "" });
    try ymui.spacer(ctx, @src(), .none);
    const empty = providers.key().len == 0;
    const save = try ymui.button(ctx, @src(), "Save", .{
        .tag = "provider_save",
        .disabled = empty or providers.asked,
    });
    const remove = provider.key == .file and try ymui.button(ctx, @src(), "Remove key", .{
        .tag = "provider_remove",
        .disabled = providers.asked,
    });
    controls.settings_row_end(ctx);
    if (providers.asked) return;
    var call: ?Call = null;
    if ((save or submitted) and !empty) call = .{ .set = index };
    if (remove) call = .{ .remove = index };
    providers.ask(call orelse return);
    ctx.refresh(@src());
}

/// The edit control never gets the token bytes. A new paste replaces the whole token.
fn token_input(ctx: *ymui.Context, providers: *Providers) Error!bool {
    var empty: [0]u8 = .{};
    var buffer: TextBuffer = .init(&empty);
    const input = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "provider_key",
        .placeholder = "Paste setup token",
        .placeholder_focused = true,
        .fill = if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null,
        .disabled = providers.asked,
        .paste_hook = .{ .context = providers, .function = token_paste },
    });
    if (input.changed) ctx.refresh(@src());
    if (providers.key_len > 0) {
        _ = try ymui.label(ctx, @src(), "Token ready to save (hidden)", .{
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
fn signin_form(ctx: *ymui.Context, providers: *Providers, index: u8) Error!void {
    const provider = &providers.providers[index];
    _ = try ymui.label(ctx, @src(), CHATGPT_NOTE, .{ .color = .muted });
    _ = try ymui.label(ctx, @src(), CHATGPT_CONNECT, .{ .color = .muted });
    if (provider.key == .shell) {
        var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
        const shell = std.mem.print(&note_buffer, SHELL_KEY, .{provider.env()}) catch
            unreachable;
        _ = try ymui.label(ctx, @src(), shell, .{ .color = .success });
    }
    const waiting = providers.signin == .waiting;
    _ = try controls.settings_row_begin(ctx, @src(), .{ .title = "" });
    try ymui.spacer(ctx, @src(), .none);
    var cancel = false;
    var sign_in = false;
    if (waiting) {
        cancel = try ymui.button(ctx, @src(), "Cancel", .{
            .tag = "provider_cancel",
            .disabled = providers.asked,
        });
    } else sign_in = try ymui.button(ctx, @src(), "Sign in with ChatGPT", .{
        .tag = "provider_signin",
        .disabled = providers.asked,
    });
    const sign_out = provider.key == .file and try ymui.button(ctx, @src(), "Sign out", .{
        .tag = "provider_signout",
        .disabled = providers.asked or waiting,
    });
    controls.settings_row_end(ctx);
    if (waiting) {
        _ = try ymui.label(ctx, @src(), CHATGPT_WAIT, .{ .tag = "provider_wait", .color = .muted });
    }
    if (providers.asked) return;
    var call: ?Call = null;
    if (sign_in) call = .{ .sign_in = index };
    if (cancel) call = .{ .cancel = index };
    if (sign_out) call = .{ .sign_out = index };
    providers.ask(call orelse return);
    ctx.refresh(@src());
}

fn outcome_line(ctx: *ymui.Context, providers: *const Providers) Error!void {
    const options: ymui.element.LabelOptions = .{ .tag = "providers_outcome", .color = .success };
    switch (providers.outcome) {
        .none => {},
        .saved => _ = try ymui.label(ctx, @src(), SAVED, options),
        .removed => _ = try ymui.label(ctx, @src(), "Key removed", options),
        .signed_in => _ = try ymui.label(ctx, @src(), providers.message(), options),
        .failed => {
            var failed = options;
            failed.color = .danger;
            _ = try ymui.label(ctx, @src(), providers.message(), failed);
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

    pub fn run(probe: PageProbe, ctx: *ymui.Context) Error!void {
        _ = try controls.page_column_begin(ctx, @src(), .{ .max_width = controls.PAGE_WIDTH_MAX });
        defer controls.page_column_end(ctx);
        _ = try draw(ctx, probe.palette, &.{});
    }
};

test "settings providers: native setup works without a host row" {
    var palette: palette_file.Palette = .{};
    const providers = &palette.providers;
    const ctx = try ymui.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: ymui.testing.Testing = .init(testing.allocator, .cells(100, 32));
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
    const ctx = try ymui.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    const metrics: ymui.Metrics = .pixels(.{ .width = 1000, .height = 600 }, 1);
    var screen: ymui.testing.Testing = .init(testing.allocator, metrics);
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
    const ctx = try ymui.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: ymui.testing.Testing = .init(testing.allocator, .cells(160, 48));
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
    const ctx = try ymui.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    var screen: ymui.testing.Testing = .init(testing.allocator, .cells(120, 40));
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
    const ctx = try ymui.Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    const metrics: ymui.Metrics = .pixels(.{ .width = 1000, .height = 700 }, 1);
    var screen: ymui.testing.Testing = .init(testing.allocator, metrics);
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
