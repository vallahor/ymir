//! Settings > Plugins: the installed plugins of the project's working tree with their state
//! (`x-ymir/plugin/inspect`), and the user's install, trust, enable and disable of each one
//! (`x-ymir/plugin/set`: the calls of `ymir-server plugin`). The host answers with no session.
//! The note, the empty text and the state words are the reference's Plugins page
//! (src/gui/app_settings_plugins.odin, src/i18n/i18n.odin:2370-2380). Install and Trust follow
//! the decision "plugin-manager-ui-install-from-a-folder-or-file-enable-each-p": Install copies
//! the folder, an installed plugin is not trusted and disabled, and each plugin has its switch.
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const controls = @import("settings_controls.zig");

const wire = ymir_client.wire;
const TextBuffer = ymui.text_input.TextBuffer;

pub const Error = ymui.context.Error || std.mem.Allocator.Error;

/// The plugins the page keeps: the server's limit of plugins (plugin/registry.zig).
pub const PLUGINS_MAX = 32;
const ID_BYTES_MAX = 64;
const VERSION_BYTES_MAX = 32;
const ERROR_BYTES_MAX = 240;
pub const PATH_BYTES_MAX = 1024;
const MESSAGE_BYTES_MAX = 240;
const DESCRIPTION_BYTES_MAX = 384;
/// The install field's width: the Providers key field's.
const PATH_FIELD_WIDTH = 336;

// src/i18n/i18n.odin:2371-2380
const NOTE = "Plugins installed with `ymir plugin install`. Each runs its io and os calls in " ++
    "the session's sandbox; the switch turns that off for one plugin.";
const NONE = "No plugins installed.";
const ACTIVE = "active";
const INACTIVE = "not active";
const UNTRUSTED = "not trusted";
const DISABLED = "disabled";
const SANDBOX_LABEL = "Sandbox";
const SANDBOX_OFF_TAG = "sandbox off";
const SANDBOX_OFF_CONFIRM = "Turn sandbox off";
const SANDBOX_OFF_WARN =
    "Turn the sandbox off for {s}? Its io and os calls will run with your rights: it can " ++
    "write any file you can, read hidden files and secrets, and run processes outside the " ++
    "plugin sandbox. ymir's own state stays hidden: where an OS sandbox exists, its processes " ++
    "run in one that keeps it hidden and blocks moving the project root, .ymir and the folders " ++
    "above them. There setuid programs fail (macOS; Linux bwrap: expected, no_new_privs), and " ++
    "on macOS so do tools that make their own sandbox. The other plugins stay sandboxed.";
// No reference text: the reference page has no install or trust control.
const INSTALL_TITLE = "Install a plugin";
const INSTALL_NOTE = "Install copies a plugin folder into ymir's plugin folder. " ++
    "It is not trusted and disabled until you trust and enable it.";
// No reference text: the reference page has no scope (docs/plugins.md, `--global`).
const SCOPE_TITLE = "Trust and enable for";
const SCOPE_NOTE = "All projects holds for every working tree; " ++
    "a project's own choice wins over it.";
const SCOPE_LABELS = [_][]const u8{ "All projects", "This project" };

comptime {
    std.debug.assert(VERSION_BYTES_MAX + ERROR_BYTES_MAX + 64 <= DESCRIPTION_BYTES_MAX);
}

/// What the page asks of the server.
pub const Call = union(enum) {
    /// `x-ymir/plugin/inspect`.
    list,
    /// `x-ymir/plugin/set` `install` of the typed or chosen folder.
    install,
    /// `x-ymir/plugin/set` for the plugin at this index.
    trust: u8,
    enable: u8,
    disable: u8,

    pub fn action(call: Call) ?wire.PluginAction {
        return switch (call) {
            .list => null,
            .install => .install,
            .trust => .trust,
            .enable => .enable,
            .disable => .disable,
        };
    }
};

const Item = struct {
    id_bytes: [ID_BYTES_MAX]u8 = undefined,
    id_len: u8 = 0,
    version_bytes: [VERSION_BYTES_MAX]u8 = undefined,
    version_len: u8 = 0,
    error_bytes: [ERROR_BYTES_MAX]u8 = undefined,
    error_len: u8 = 0,
    runtime: ?wire.PluginRuntime = null,
    roles: ?wire.PluginRoles = null,
    trusted: bool = false,
    enabled: bool = false,
    active: bool = false,
    /// Per-plugin sandbox override tracked in the UI (reference page_plugins).
    sandbox_off: bool = false,

    fn id(item: *const Item) []const u8 {
        return item.id_bytes[0..item.id_len];
    }

    /// "version · runtime · roles · state", then " · error" (reference page_plugins).
    fn description(item: *const Item, buffer: []u8) []const u8 {
        const state = if (!item.trusted)
            UNTRUSTED
        else if (!item.enabled)
            DISABLED
        else if (item.active) ACTIVE else INACTIVE;
        const runtime = if (item.runtime) |runtime| @tagName(runtime) else "";
        const roles = if (item.roles) |roles| @tagName(roles) else "";
        const version = item.version_bytes[0..item.version_len];
        const failure = item.error_bytes[0..item.error_len];
        const separator = if (failure.len == 0) "" else " · ";
        return std.mem.print(buffer, "{s} · {s} · {s} · {s}{s}{s}", .{
            version, runtime, roles, state, separator, failure,
        }) catch unreachable;
    }
};

/// The page's state: the server's last list, the install folder and the last refusal.
pub const Plugins = struct {
    /// The list came (or its call was refused); false: the page asks for it.
    loaded: bool = false,
    /// A call is out: the page waits for its reply.
    asked: bool = false,
    /// The call the link makes after the frame (`take_wanted`).
    wanted: ?Call = null,
    /// The folder chooser opens after the frame (`take_pick`).
    pick_wanted: bool = false,
    items: [PLUGINS_MAX]Item = undefined,
    count: u8 = 0,
    path_bytes: [PATH_BYTES_MAX]u8 = undefined,
    path_len: u32 = 0,
    message_bytes: [MESSAGE_BYTES_MAX]u8 = undefined,
    message_len: u8 = 0,
    /// The folder field's id from the last frame: while it has the focus, Settings leaves its
    /// keys to it ("/" does not go to the search field).
    field: ymui.Id = .none,
    /// Plugin id currently awaiting confirmation to disable its sandbox.
    confirm_bytes: [ID_BYTES_MAX]u8 = undefined,
    confirm_len: u8 = 0,
    /// The scope of the next trust, enable or disable: "This project" or "All projects".
    scope: wire.PluginScope = .project,

    pub fn confirming_id(plugins: *const Plugins) []const u8 {
        return plugins.confirm_bytes[0..plugins.confirm_len];
    }

    pub fn set_confirm(plugins: *Plugins, plugin_id: []const u8) void {
        plugins.confirm_len = copy(&plugins.confirm_bytes, plugin_id);
    }

    pub fn clear_confirm(plugins: *Plugins) void {
        plugins.confirm_len = 0;
    }

    /// The call the page asked for, once.
    pub fn take_wanted(plugins: *Plugins) ?Call {
        const call = plugins.wanted orelse return null;
        plugins.wanted = null;
        return call;
    }

    /// The folder chooser asked for, once.
    pub fn take_pick(plugins: *Plugins) bool {
        const wanted = plugins.pick_wanted;
        plugins.pick_wanted = false;
        return wanted;
    }

    /// The chooser gave a folder: it goes in the field and installs.
    pub fn chosen(plugins: *Plugins, folder: []const u8) void {
        if (folder.len > PATH_BYTES_MAX or plugins.asked) return;
        @memcpy(plugins.path_bytes[0..folder.len], folder);
        plugins.path_len = @intCast(folder.len);
        plugins.ask(.install);
    }

    fn ask(plugins: *Plugins, call: Call) void {
        plugins.asked = true;
        plugins.wanted = call;
        plugins.message_len = 0;
    }

    /// The typed folder, with no space around it.
    pub fn path(plugins: *const Plugins) []const u8 {
        return std.mem.trim(u8, plugins.path_bytes[0..plugins.path_len], " \t\r\n");
    }

    /// The id of the plugin at `index` in the last list.
    pub fn id(plugins: *const Plugins, index: u8) []const u8 {
        std.debug.assert(index < plugins.count);
        return plugins.items[index].id();
    }

    pub fn message(plugins: *const Plugins) []const u8 {
        return plugins.message_bytes[0..plugins.message_len];
    }

    /// Keeps the server's list, the reply of `call`. A plugin with a longer id than the page
    /// keeps does not show.
    pub fn fill(plugins: *Plugins, result: wire.PluginsResult, call: Call) void {
        plugins.loaded = true;
        plugins.asked = false;
        plugins.count = 0;
        for (result.value.plugins) |listed| {
            if (plugins.count == PLUGINS_MAX) break;
            if (listed.id.len > ID_BYTES_MAX) continue;
            const item = &plugins.items[plugins.count];
            item.* = .{
                .runtime = listed.runtime,
                .roles = listed.roles,
                .trusted = listed.trusted,
                .enabled = listed.enabled,
                .active = listed.active,
            };
            item.id_len = copy(&item.id_bytes, listed.id);
            item.version_len = copy(&item.version_bytes, listed.version);
            item.error_len = copy(&item.error_bytes, listed.@"error");
            plugins.count += 1;
        }
        if (call == .install) plugins.path_len = 0;
    }

    /// The server refused the call: the reason shows; the list stays.
    pub fn refused(plugins: *Plugins, reason: []const u8) void {
        plugins.loaded = true;
        plugins.asked = false;
        plugins.message_len = copy(&plugins.message_bytes, reason);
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

/// Draws the page in the Settings content column (reference page_plugins): the note, the
/// plugins or "No plugins installed.", then the install row and the last refusal. Its calls go
/// through the link after the frame (`Plugins.take_wanted`).
pub fn draw(ctx: *ymui.Context, plugins: *Plugins) Error!void {
    if (!plugins.loaded and !plugins.asked) plugins.ask(.list);
    _ = try ymui.label(ctx, @src(), NOTE, .{ .tag = "plugins_note", .color = .muted });
    if (plugins.loaded and plugins.count == 0) {
        _ = try ymui.label(ctx, @src(), NONE, .{ .tag = "plugins_none", .color = .muted });
    }
    try scope_row(ctx, plugins);
    var call: ?Call = null;
    for (plugins.items[0..plugins.count], 0..) |*item, index| {
        const at: u8 = @intCast(index);
        if (try plugin_row(ctx, plugins, item, at, plugins.asked)) |wanted| call = wanted;
        if (plugins.confirm_len > 0 and std.mem.eql(u8, plugins.confirming_id(), item.id())) {
            try sandbox_confirm_rows(ctx, plugins, item, at);
        }
    }
    if (try install_row(ctx, plugins)) call = .install;
    if (plugins.message_len > 0) {
        _ = try ymui.label(ctx, @src(), plugins.message(), .{
            .tag = "plugins_outcome",
            .color = .danger,
        });
    }
    if (plugins.asked) return;
    plugins.ask(call orelse return);
    ctx.refresh(@src());
}

/// "All projects" or "This project": the scope of the next trust, enable or disable.
fn scope_row(ctx: *ymui.Context, plugins: *Plugins) Error!void {
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .title = SCOPE_TITLE,
        .description = SCOPE_NOTE,
    });
    defer controls.settings_row_end(ctx);
    var chosen: u32 = switch (plugins.scope) {
        .global => 0,
        .project => 1,
    };
    const changed = try ymui.segmented(ctx, @src(), &SCOPE_LABELS, &chosen, .{
        .tag = "plugins_scope",
        .accessible_label = SCOPE_TITLE,
        .disabled = plugins.asked,
    });
    if (!changed) return;
    plugins.scope = if (chosen == 0) .global else .project;
    ctx.refresh(@src());
}

/// A plugin's row: its id, its description, sandbox indicator/switch, then Trust or enable switch.
/// reference: src/gui/app_settings_plugins.odin:11 (page_plugins).
fn plugin_row(
    ctx: *ymui.Context,
    plugins: *Plugins,
    item: *Item,
    index: u8,
    busy: bool,
) Error!?Call {
    var buffer: [DESCRIPTION_BYTES_MAX]u8 = undefined;
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .title = item.id(),
        .description = item.description(&buffer),
    });
    defer controls.settings_row_end(ctx);
    if (item.sandbox_off) {
        _ = try ymui.label(ctx, @src(), SANDBOX_OFF_TAG, .{
            .key = .{ .number = index },
            .tag = "plugin_sandbox_warn",
            .role = .small,
            .color = .warning,
            .wrap = .none,
        });
    }
    var sandbox_on = !item.sandbox_off;
    const sb_flipped = try ymui.Toggle.draw(ctx, @src(), SANDBOX_LABEL, &sandbox_on, .{
        .key = .{ .number = index },
        .tag = "plugin_sandbox",
        .disabled = busy,
    });
    if (sb_flipped) {
        if (item.sandbox_off) {
            item.sandbox_off = false;
            plugins.clear_confirm();
        } else {
            plugins.set_confirm(item.id());
        }
        ctx.refresh(@src());
    }
    if (!item.trusted) {
        const trust = try ymui.Button.wide(ctx, @src(), "Trust", .{
            .key = .{ .number = index },
            .tag = "plugin_trust",
            .disabled = busy,
        });
        return if (trust) .{ .trust = index } else null;
    }
    var on = item.enabled;
    const flipped = try ymui.Toggle.draw(ctx, @src(), "", &on, .{
        .key = .{ .number = index },
        .tag = "plugin_enable",
        .disabled = busy,
    });
    if (!flipped) return null;
    return if (on) .{ .enable = index } else .{ .disable = index };
}

fn sandbox_confirm_rows(
    ctx: *ymui.Context,
    plugins: *Plugins,
    item: *Item,
    index: u8,
) Error!void {
    var warn_buf: [SANDBOX_OFF_WARN.len + ID_BYTES_MAX]u8 = undefined;
    const warn = std.mem.print(&warn_buf, SANDBOX_OFF_WARN, .{item.id()}) catch SANDBOX_OFF_WARN;
    _ = try ymui.label(ctx, @src(), warn, .{
        .key = .{ .number = index },
        .tag = "plugin_sandbox_confirm_warn",
        .color = .warning,
    });
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .key = .{ .number = 0x200 + @as(u32, index) },
        .title = "",
    });
    defer controls.settings_row_end(ctx);
    if (try ymui.Button.wide(ctx, @src(), SANDBOX_OFF_CONFIRM, .{
        .key = .{ .number = index },
        .tag = "plugin_sandbox_off",
    })) {
        item.sandbox_off = true;
        plugins.clear_confirm();
        ctx.refresh(@src());
    }
    if (try ymui.Button.wide(ctx, @src(), "Cancel", .{
        .key = .{ .number = index },
        .tag = "plugin_sandbox_keep",
    })) {
        plugins.clear_confirm();
        ctx.refresh(@src());
    }
}

/// The folder field with "Choose…" and "Install". True on Install or Enter with a folder.
fn install_row(ctx: *ymui.Context, plugins: *Plugins) Error!bool {
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .title = INSTALL_TITLE,
        .description = INSTALL_NOTE,
    });
    defer controls.settings_row_end(ctx);
    var buffer: TextBuffer = .{ .bytes = &plugins.path_bytes, .len = plugins.path_len };
    const typed = try ymui.Input.new(.none).value(&buffer)
        .tag("plugin_path")
        .placeholder("/path/to/plugin")
        .width(.{ .fixed = controls.px(ctx, PATH_FIELD_WIDTH, 34) })
        .fill(if (ctx.metrics.unit == .pixel) ctx.options.theme.title_fill else null)
        .disabled(plugins.asked)
        .show(ctx, @src());
    plugins.path_len = buffer.len;
    plugins.field = typed.id;
    if (try ymui.Button.wide(ctx, @src(), "Choose…", .{
        .tag = "plugin_choose",
        .disabled = plugins.asked,
    })) plugins.pick_wanted = true;
    const empty = plugins.path().len == 0;
    const install = try ymui.Button.wide(ctx, @src(), "Install", .{
        .tag = "plugin_install",
        .disabled = empty or plugins.asked,
    });
    return (install or typed.submitted) and !empty and !plugins.asked;
}

const testing = std.testing;

// no reference test: git grep -n 'page_plugins\|plg_' a0301b53d -- 'src/gui/*_test.odin'
// finds none. The state words are src/gui/app_settings_plugins.odin:19-23.
test "settings plugins: the state of each plugin is its consent, then active" {
    var plugins: Plugins = .{};
    const listed = [_]wire.PluginInfo{
        .{ .id = "new", .version = "1", .runtime = .lua, .roles = .server },
        .{ .id = "off", .version = "2", .runtime = .native, .roles = .both, .trusted = true },
        .{
            .id = "on",
            .version = "3",
            .runtime = .lua,
            .roles = .server,
            .trusted = true,
            .enabled = true,
        },
        .{
            .id = "live",
            .version = "4",
            .runtime = .lua,
            .roles = .client,
            .trusted = true,
            .enabled = true,
            .active = true,
            .@"error" = "plugin live: failed",
        },
    };
    plugins.fill(.{ .value = .{ .plugins = &listed } }, .list);
    try testing.expectEqual(4, plugins.count);
    var buffer: [DESCRIPTION_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "1 · lua · server · not trusted",
        plugins.items[0].description(&buffer),
    );
    try testing.expectEqualStrings(
        "2 · native · both · disabled",
        plugins.items[1].description(&buffer),
    );
    try testing.expectEqualStrings(
        "3 · lua · server · not active",
        plugins.items[2].description(&buffer),
    );
    try testing.expectEqualStrings(
        "4 · lua · client · active · plugin live: failed",
        plugins.items[3].description(&buffer),
    );
}

// no reference test: the reference page has no install (decision
// plugin-manager-ui-install-from-a-folder-or-file-enable-each-p).
test "settings plugins: a chosen folder installs; the reply clears it; a refusal shows" {
    var plugins: Plugins = .{};
    plugins.fill(.{ .value = .{} }, .list);
    plugins.chosen("/opt/plugins/claude-subscription");
    try testing.expectEqual(Call.install, plugins.take_wanted().?);
    try testing.expectEqualStrings("/opt/plugins/claude-subscription", plugins.path());
    // A second choice waits for the reply.
    plugins.chosen("/other");
    try testing.expectEqual(null, plugins.take_wanted());
    const listed = [_]wire.PluginInfo{.{ .id = "claude-subscription" }};
    plugins.fill(.{ .value = .{ .plugins = &listed } }, .install);
    try testing.expectEqual(0, plugins.path_len);
    try testing.expect(!plugins.asked);
    plugins.refused("plugin enable: enable needs the trust of the current plugin content");
    try testing.expectEqualStrings(
        "plugin enable: enable needs the trust of the current plugin content",
        plugins.message(),
    );
    try testing.expectEqual(1, plugins.count);
}

// reference: src/gui/app_settings_plugins.odin:11
test "settings plugins: disabling sandbox asks confirmation before toggling off" {
    const gpa = testing.allocator;
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 900, .height = 600 }, 1));
    defer t.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);

    var plugins: Plugins = .{};
    const listed = [_]wire.PluginInfo{
        .{
            .id = "my-plugin",
            .version = "1.0",
            .runtime = .lua,
            .roles = .server,
            .trusted = true,
            .enabled = true,
            .active = true,
        },
    };
    plugins.fill(.{ .value = .{ .plugins = &listed } }, .list);

    const Harness = struct {
        plugins: *Plugins,
        pub fn run(h: *@This(), c: *ymui.Context) Error!void {
            try draw(c, h.plugins);
        }
    };
    var h: Harness = .{ .plugins = &plugins };
    _ = try t.settle(ctx, &h);
    try testing.expect(!plugins.items[0].sandbox_off);
    try testing.expectEqualStrings("", plugins.confirming_id());

    // Clicking the Sandbox toggle requests confirmation instead of disabling immediately.
    try t.click_tag(ctx, "plugin_sandbox");
    _ = try t.settle(ctx, &h);
    try testing.expect(!plugins.items[0].sandbox_off);
    try testing.expectEqualStrings("my-plugin", plugins.confirming_id());
    try testing.expect(std.mem.find(u8, t.recorded(), SANDBOX_OFF_CONFIRM) != null);

    // Confirming disables the sandbox and shows the "sandbox off" warning tag.
    try t.click_tag(ctx, "plugin_sandbox_off");
    _ = try t.settle(ctx, &h);
    try testing.expect(plugins.items[0].sandbox_off);
    try testing.expectEqualStrings("", plugins.confirming_id());
    try testing.expect(std.mem.find(u8, t.recorded(), SANDBOX_OFF_TAG) != null);
}
