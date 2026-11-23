//! Settings > Providers: each built-in provider with the source of its key, and a form that sets
//! or removes its key in ymir's env file (`x-ymir/providers/key`). A key exported in the shell
//! wins over the file's. A provider that signs in in the browser (ChatGPT) has "Sign in" and
//! "Sign out" instead (`x-ymir/providers/signin`). The strings are the reference's Providers page.
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const palette_file = @import("palette.zig");
const Status = @import("status.zig").Status;

const wire = ymir_client.wire;
const TextBuffer = ymui.text_input.TextBuffer;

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
    /// The provider whose form shows, plus one; 0: the list.
    open: u8 = 0,
    key_bytes: [KEY_BYTES_MAX]u8 = undefined,
    key_len: u32 = 0,
    outcome: Outcome = .none,
    message_bytes: [MESSAGE_BYTES_MAX]u8 = undefined,
    message_len: u8 = 0,
    /// The server's sign-in state, from the last list.
    signin: wire.SigninPhase = .none,
    /// When the page asks for the list again while a sign-in waits.
    poll_at_ms: u64 = 0,
    /// The sign-in page to open after the frame (`take_web_url`); empty: none.
    web_url_bytes: [URL_BYTES_MAX:0]u8 = undefined,
    web_url_len: u16 = 0,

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
    }

    fn find(providers: *const Providers, provider_id: []const u8) ?*const Provider {
        for (providers.providers[0..providers.count]) |*provider| {
            if (std.mem.eql(u8, provider.id(), provider_id)) return provider;
        }
        return null;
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
        providers.count = 0;
        for (result.providers) |listed| {
            if (providers.count == PROVIDERS_MAX) break;
            if (listed.id.len > ID_BYTES_MAX or listed.key_env.len > ENV_BYTES_MAX) continue;
            const provider = &providers.providers[providers.count];
            provider.* = .{ .key = listed.key, .sign_in = listed.sign_in };
            const shown = if (listed.name.len > 0) listed.name else listed.id;
            provider.id_len = copy(&provider.id_bytes, listed.id);
            provider.name_len = copy(&provider.name_bytes, shown);
            provider.env_len = copy(&provider.env_bytes, listed.key_env);
            providers.count += 1;
        }
        const path = result.env_file[0..@min(result.env_file.len, PATH_BYTES_MAX)];
        @memcpy(providers.env_file_bytes[0..path.len], path);
        providers.env_file_len = @intCast(path.len);
        if (providers.open > providers.count) providers.open = 0;
        switch (call) {
            .list => {},
            .set => {
                providers.outcome = .saved;
                providers.key_len = 0;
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
    if (!providers.loaded) {
        if (!providers.asked) providers.ask(.list);
        _ = try ymui.label(ctx, @src(), "Loading…", .{ .color = .muted, .wrap = .none });
        return null;
    }
    if (providers.signin == .waiting and !providers.asked) {
        // The server's sign-in ends on its own: the page asks how it is going.
        if (ctx.now_ms >= providers.poll_at_ms) {
            providers.poll_at_ms = ctx.now_ms + POLL_MS;
            providers.ask(.list);
        } else ctx.wake_at(providers.poll_at_ms, @src());
    }
    if (providers.open > 0) {
        try form(ctx, providers, providers.open - 1);
    } else try list(ctx, providers);
    return null;
}

/// The providers in two sections: "Connected" (a key is set) and "Add a provider".
fn list(ctx: *ymui.Context, providers: *Providers) Error!void {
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
            if (try tile(ctx, provider, @intCast(index), connected)) {
                providers.open = @intCast(index + 1);
                providers.key_len = 0;
                providers.outcome = .none;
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

/// A provider's row: its name, where its key comes from, and "Manage" or "Connect". True on
/// the button.
fn tile(ctx: *ymui.Context, provider: *const Provider, index: u8, connected: bool) Error!bool {
    var how_buffer: [ENV_BYTES_MAX + 32]u8 = undefined;
    const how = switch (provider.key) {
        .none => if (provider.sign_in)
            CHATGPT_KIND
        else if (provider.env().len == 0) "Sign in with your account" else "API key",
        .shell => std.mem.print(&how_buffer, "API key from {s}", .{provider.env()}) catch
            unreachable,
        .file => "Key in ymir's env file",
    };
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .gap = .md,
        .align_y = .center,
        .padding_x = .sm,
    });
    _ = try ymui.label(ctx, @src(), provider.name(), .{ .wrap = .none });
    _ = try ymui.label(ctx, @src(), how, .{ .color = .muted, .wrap = .none });
    try ymui.spacer(ctx, @src(), .none);
    const opened = try ymui.button(ctx, @src(), if (connected) "Manage" else "Connect", .{
        .key = .{ .number = index },
        .tag = "provider_open",
    });
    ymui.row_end(ctx);
    return opened;
}

/// The form of the provider at `index`: its key field, "Save" and, for a key of the env
/// file, "Remove key".
fn form(ctx: *ymui.Context, providers: *Providers, index: u8) Error!void {
    const provider = &providers.providers[index];
    if (try ymui.button(ctx, @src(), "← Providers", .{ .tag = "providers_back" })) {
        providers.open = 0;
        providers.outcome = .none;
        ctx.focus = .none;
        ctx.refresh(@src());
        return;
    }
    _ = try ymui.label(ctx, @src(), provider.name(), .{ .role = .bold, .wrap = .none });
    if (provider.sign_in) return signin_form(ctx, providers, index);
    const env = provider.env();
    if (env.len == 0) {
        const options: ymui.element.LabelOptions = .{ .color = .muted };
        _ = try ymui.label(ctx, @src(), "Sign in with your account", options);
        return;
    }
    var note_buffer: [NOTE_BYTES_MAX]u8 = undefined;
    if (provider.key == .shell) {
        const shell = std.mem.print(&note_buffer, SHELL_KEY, .{env}) catch unreachable;
        _ = try ymui.label(ctx, @src(), shell, .{ .color = .success });
    }
    _ = try ymui.label(ctx, @src(), "API key", .{ .wrap = .none });
    const note = std.mem.print(&note_buffer, KEY_NOTE, .{env}) catch unreachable;
    _ = try ymui.label(ctx, @src(), note, .{ .color = .muted });
    var buffer: TextBuffer = .{ .bytes = &providers.key_bytes, .len = providers.key_len };
    const typed = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "provider_key",
        .placeholder = "sk-…",
        .fill = if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null,
    });
    providers.key_len = buffer.len;
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .md, .align_y = .center });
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
    ymui.row_end(ctx);
    try outcome_line(ctx, providers);
    if (providers.asked) return;
    var call: ?Call = null;
    if ((save or typed.submitted) and !empty) call = .{ .set = index };
    if (remove) call = .{ .remove = index };
    providers.ask(call orelse return);
    ctx.refresh(@src());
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
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .md, .align_y = .center });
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
    ymui.row_end(ctx);
    if (waiting) {
        _ = try ymui.label(ctx, @src(), CHATGPT_WAIT, .{ .tag = "provider_wait", .color = .muted });
    }
    try outcome_line(ctx, providers);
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
    providers.open = 1;
    providers.ask(.{ .set = 0 });
    try testing.expectEqual(Call{ .set = 0 }, providers.take_wanted().?);
    try testing.expectEqual(null, providers.take_wanted());
    providers.fill(.{ .providers = &listed }, .{ .set = 0 });
    try testing.expectEqual(Outcome.saved, providers.outcome);
    try testing.expectEqual(0, providers.key_len);
    try testing.expect(!providers.asked);
    try testing.expectEqual(1, providers.open);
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
    providers.open = 3;
    providers.fill(.{ .providers = listed[0..1] }, .list);
    try testing.expectEqual(0, providers.open);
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

test "settings providers: a copy cuts at a codepoint boundary" {
    var bytes: [4]u8 = undefined;
    try testing.expectEqual(2, copy(&bytes, "ab←"));
    try testing.expectEqualStrings("ab", bytes[0..2]);
    try testing.expectEqual(3, copy(&bytes, "abc←"));
    try testing.expectEqual(4, copy(&bytes, "abcd"));
}
