//! Settings > Providers: each built-in provider with the source of its key, and a form that sets
//! or removes its key in ymir's env file (`x-ymir/providers/key`). A key exported in the shell
//! wins over the file's. The strings are the reference's Providers page.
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
const NOTE_BYTES_MAX = 512;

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
};

const Outcome = enum(u8) { none, saved, removed, failed };

const Provider = struct {
    id_bytes: [ID_BYTES_MAX]u8 = undefined,
    id_len: u8 = 0,
    name_bytes: [NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    env_bytes: [ENV_BYTES_MAX]u8 = undefined,
    env_len: u8 = 0,
    key: wire.KeySource = .none,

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
            provider.* = .{ .key = listed.key };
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
            .remove => providers.outcome = .removed,
        }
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
        .none => if (provider.env().len == 0) "Sign in with your account" else "API key",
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

fn outcome_line(ctx: *ymui.Context, providers: *const Providers) Error!void {
    const options: ymui.element.LabelOptions = .{ .tag = "providers_outcome", .color = .success };
    switch (providers.outcome) {
        .none => {},
        .saved => _ = try ymui.label(ctx, @src(), SAVED, options),
        .removed => _ = try ymui.label(ctx, @src(), "Key removed", options),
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

test "settings providers: a copy cuts at a codepoint boundary" {
    var bytes: [4]u8 = undefined;
    try testing.expectEqual(2, copy(&bytes, "ab←"));
    try testing.expectEqualStrings("ab", bytes[0..2]);
    try testing.expectEqual(3, copy(&bytes, "abc←"));
    try testing.expectEqual(4, copy(&bytes, "abcd"));
}
