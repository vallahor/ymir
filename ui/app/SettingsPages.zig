//! Client-owned Settings page controls for General, Appearance, Chat, Security, Projects,
//! Status bar, Advanced, and Skills auto-load (reference: src/gui/app_settings.odin).
const SettingsPages = @This();
const std = @import("std");
const ymui = @import("ymui");
const state = @import("state.zig");
const controls = @import("settings_controls.zig");
const PageColumn = ymui.components.PageColumn;
const SectionHeader = ymui.components.SectionHeader;
const SettingsRow = ymui.components.SettingsRow;
const toasts_file = @import("toasts.zig");

const Context = ymui.Context;
const elements = ymui.elements;
const div = elements.div;
const Error = ymui.context.Error || std.mem.Allocator.Error;
const Allocator = std.mem.Allocator;

pub const FULL_DELAY_MAX_S: i32 = state.FULL_ACCESS_HIGHLIGHT_MAX;
pub const UPDATE_URL_BYTES_MAX: usize = 256;
pub const SETTINGS_WIDTH_DEFAULT: f32 = 960;
pub const SETTINGS_HEIGHT_DEFAULT: f32 = 720;

/// Hard-lock descriptions (reference: src/i18n/i18n.odin:1899).
pub const HARD_LOCKS = [_][]const u8{
    "rm -rf on /, ~, $HOME, .. or the project folder",
    "sudo",
    "git push --force, reset --hard, clean -f, checkout -- .",
    "writes to .git/, ~/.ssh, ~/.aws, .env*",
    "curl | sh, wget | sh",
    "chmod -R 777",
    "dd, mkfs",
    "reading ~/.ssh, ~/.aws, or listing or searching ~ or above",
    "reading or writing ymir's own state: project.db, planner.db, ymir.db, session and run " ++
        "databases, ~/.ymir/settings* and rules (the db{} helper reads them)",
    "reading or writing secrets: ~/.ymir/credentials, ~/.ymir/env*, ~/.gnupg, ~/.netrc, " ++
        "the gh, Claude, Codex, Docker and kube auth files, any file or folder under your " ++
        "home that only you can read (outside the project), the keychain " ++
        "(security find-*-password)",
};

/// Client-side settings edited directly in Settings pages and persisted via state_bridge.zig.
pub const StartAt = enum(u8) { cwd, git_root, home };

pub const Model = enum(u8) { @"parakeet-v3", @"whisper-turbo" };
pub const Language = enum(u8) { auto, en, pt, de, es, fr, it, ja, zh };
pub const Device = enum(u32) { default = 0, _ };
pub const Devices = struct {
    pub const MAX = 32;
    pub const NAME_MAX = 192;
    ids: [MAX]Device = undefined,
    names: [MAX][NAME_MAX]u8 = undefined,
    lengths: [MAX]u8 = undefined,
    count: u8 = 0,
};
pub const ClientSettings = struct {
    mic_enabled: bool = true,
    mic_model: Model = .@"parakeet-v3",
    mic_language: Language = .auto,
    mic_device: Device = .default,
    inputs: Devices = .{},
    start_at: StartAt = .cwd,
    notify: state.NotifyMode = .flash,
    notify_env: bool = false,
    ask: state.AskMode = .on,
    chat_width: state.ChatWidth = .comfortable,
    rail_hidden: bool = false,
    settings_w: f32 = SETTINGS_WIDTH_DEFAULT,
    settings_h: f32 = SETTINGS_HEIGHT_DEFAULT,
    ui_scale: i32 = 100,
    images_folded: bool = false,
    wrap_lines: bool = false,
    tabs_wheel_reverse: bool = false,
    worker_bar_bottom: bool = false,
    send: state.SendKey = .enter,
    triggers: state.TriggerTable = state.TRIGGERS_DEFAULT,
    full_access_quiet: bool = true,
    full_access_highlight_s: i32 = 10,
    projects_last: bool = false,
    no_tree_sitter: bool = false,
    grammars_auto: bool = false,
    vsync_off: bool = false,
    update_check: bool = false,
    /// Every session opens on the default model (reference st.reopen_default).
    reopen_default: bool = false,
    update_url_bytes: [UPDATE_URL_BYTES_MAX]u8 = undefined,
    update_url_len: u16 = 0,
    // Trigger editor field buffers (UI-only state).
    trig_buf: [state.TRIGGER_ROWS][8]u8 = @splat(@splat(0)),
    trig_len: [state.TRIGGER_ROWS]u32 = @splat(0),
    trig_bad: [state.TRIGGER_ROWS]bool = @splat(false),
    trig_field_id: [state.TRIGGER_ROWS]ymui.Id = @splat(.none),
    // Skills auto-load scope toggle: false = global, true = this project.
    skills_project: bool = false,

    pub fn update_url(cs: *const ClientSettings) []const u8 {
        return cs.update_url_bytes[0..cs.update_url_len];
    }

    pub fn set_update_url(cs: *ClientSettings, url: []const u8) void {
        const len = @min(url.len, UPDATE_URL_BYTES_MAX);
        @memcpy(cs.update_url_bytes[0..len], url[0..len]);
        cs.update_url_len = @intCast(len);
    }

    pub fn has_focused_trigger(cs: *const ClientSettings, focus: ymui.Id) bool {
        if (focus == .none) return false;
        for (cs.trig_field_id) |id| {
            if (id == focus) return true;
        }
        return false;
    }

    pub fn reset_triggers(cs: *ClientSettings) void {
        cs.triggers = state.TRIGGERS_DEFAULT;
        cs.trig_bad = @splat(false);
        for (cs.triggers, 0..) |trig, idx| {
            var encoded: [4]u8 = undefined;
            const s = format_codepoint(trig.symbol, &encoded);
            @memcpy(cs.trig_buf[idx][0..s.len], s);
            cs.trig_len[idx] = @intCast(s.len);
        }
    }
};

/// Encode one Unicode codepoint as UTF-8 text (reference: src/gui/app_settings.odin:718).
pub fn format_codepoint(codepoint: u21, buf: *[4]u8) []const u8 {
    const len = std.unicode.utf8Encode(codepoint, buf) catch return "";
    return buf[0..len];
}

/// Parse one trigger symbol from text; must be exactly one valid non-alphanumeric codepoint.
pub fn parse_trigger_symbol(text: []const u8) ?u21 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return null;
    const seq_len = std.unicode.utf8ByteSequenceLength(trimmed[0]) catch return null;
    if (seq_len != trimmed.len) return null;
    const cp = std.unicode.utf8Decode(trimmed) catch return null;
    if (!state.trigger_symbol_ok(cp)) return null;
    return cp;
}

/// Set trigger row `index` to `symbol` unless another row already uses it.
pub fn set_trigger_symbol(table: *state.TriggerTable, index: usize, symbol: u21) bool {
    if (index >= state.TRIGGER_ROWS or !state.trigger_symbol_ok(symbol)) return false;
    for (table.*, 0..) |entry, i| {
        if (i != index and entry.symbol == symbol) return false;
    }
    table[index].symbol = symbol;
    return true;
}

/// Local dictation needs no host session or provider credential.
pub fn draw_voice(ctx: *Context, cs: *ClientSettings) Error!void {
    const Select = ymui.components.Select;
    try SectionHeader.new("Microphone").show(ctx, @src());
    _ = try SettingsRow.new("Voice input")
        .description("Record into the composer. Audio stays on this device.").begin(ctx, @src());
    if (try ymui.Toggle.draw(ctx, @src(), "", &cs.mic_enabled, .{ .tag = "mic_enabled" }))
        ctx.refresh(@src());
    SettingsRow.end(ctx);

    _ = try SettingsRow.new("Transcription model")
        .description("Uses the local sherpa-onnx engine and models in ~/.ymir.").begin(ctx, @src());
    var model: u32 = @backingInt(cs.mic_model);
    const models = [_][]const u8{ "Parakeet TDT v3", "Whisper Turbo" };
    if ((try Select.new(&model, &models).tag("mic_model").show(ctx, @src())).changed) {
        cs.mic_model = @fromBackingInt(@as(u8, @intCast(model)));
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);

    const inputs = &cs.inputs;
    var labels: [Devices.MAX + 1][]const u8 = undefined;
    labels[0] = "System default";
    var selected: u32 = if (cs.mic_device == .default) 0 else std.math.maxInt(u32);
    for (0..inputs.count) |i| {
        labels[i + 1] = inputs.names[i][0..inputs.lengths[i]];
        if (cs.mic_device == inputs.ids[i]) selected = @intCast(i + 1);
    }
    _ = try SettingsRow.new("Input device").begin(ctx, @src());
    const device_select = Select.new(&selected, labels[0 .. 1 + inputs.count]).tag("mic_device")
        .placeholder("Device unavailable");
    if ((try device_select.show(ctx, @src())).changed) {
        cs.mic_device = if (selected == 0) .default else inputs.ids[selected - 1];
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);

    const languages = [_][]const u8{
        "Automatic", "English", "Portuguese", "German",  "Spanish",
        "French",    "Italian", "Japanese",   "Chinese",
    };
    const whisper = cs.mic_model == .@"whisper-turbo";
    _ = try SettingsRow.new("Language").description("Parakeet detects the language automatically.")
        .begin(ctx, @src());
    var language: u32 = if (whisper) @backingInt(cs.mic_language) else 0;
    const lang_select = Select.new(&language, &languages).tag("mic_language").disabled(!whisper);
    if ((try lang_select.show(ctx, @src())).changed) {
        cs.mic_language = @fromBackingInt(@as(u8, @intCast(language)));
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);
}

/// General page client rows: Notifications and Questions
/// (reference: src/gui/app_settings.odin:419-429).
pub fn draw_general(
    ctx: *Context,
    select_state: *controls.Select,
    cs: *ClientSettings,
) Error!void {
    const start_labels = [_][]const u8{ "Launch folder", "Git root", "Home" };
    const start_row = try SettingsRow.new("Start at")
        // src/gui/app_settings.odin:405
        .description("The working folder of a session opened on a folder: the launch " ++
            "folder (or the DIR given), or its git root. The project root (.ymir, AGENTS.md, " ++
            "settings) is the git root either way. Applies the next time ymir starts")
        .dirty(cs.start_at != .cwd)
        .begin(ctx, @src());
    if (start_row.reset) {
        cs.start_at = .cwd;
        ctx.refresh(@src());
    }
    const start_idx: u32 = @backingInt(cs.start_at);
    if (try controls.select(ctx, @src(), select_state, &start_labels, start_idx, .{
        .tag = "set_start_at",
        .width = 160,
        .text = start_labels[start_idx],
    })) |picked| {
        cs.start_at = @fromBackingInt(@as(u8, @intCast(picked)));
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);

    const notify_labels = [_][]const u8{ "Off", "Flash", "Flash + system" };
    const notify_note = if (cs.notify_env)
        "YMIR_NOTIFY in the environment overrides this"
    else
        "";
    const notify_row = try SettingsRow.new("When the agent needs you or is done")
        .description(notify_note)
        .dirty(cs.notify != .flash)
        .begin(ctx, @src());
    if (notify_row.reset) {
        cs.notify = .flash;
        ctx.refresh(@src());
    }
    var notify_idx: u32 = @backingInt(cs.notify);
    if (try ymui.segmented(ctx, @src(), &notify_labels, &notify_idx, .{
        .tag = "set_notify",
        .accessible_label = "When the agent needs you or is done",
    })) {
        cs.notify = @fromBackingInt(@intCast(@as(u8, @intCast(notify_idx))));
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);

    const ask_labels = [_][]const u8{ "Off", "When needed", "Prefer" };
    const ask_row = try SettingsRow.new("Multiple-choice questions from the agent")
        .description("Applies when the agent starts again (open, switch or a new session)")
        .dirty(cs.ask != .on)
        .begin(ctx, @src());
    if (ask_row.reset) {
        cs.ask = .on;
        ctx.refresh(@src());
    }
    var ask_idx: u32 = @backingInt(cs.ask);
    if (try ymui.segmented(ctx, @src(), &ask_labels, &ask_idx, .{
        .tag = "set_ask",
        .accessible_label = "Multiple-choice questions from the agent",
    })) {
        cs.ask = @fromBackingInt(@intCast(@as(u8, @intCast(ask_idx))));
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);
}

/// Appearance page rows for Chat width, Outline, Interface size, and Contrast
/// (reference: src/gui/app_settings.odin:436-455).
pub fn draw_appearance(ctx: *Context, cs: *ClientSettings, contrast: *i32) Error!void {
    try draw_appearance_layout(ctx, cs);
    try draw_appearance_scale(ctx, cs, contrast);
}

pub fn draw_appearance_layout(ctx: *Context, cs: *ClientSettings) Error!void {
    const width_labels = [_][]const u8{ "Comfortable", "Wide", "Full" };
    const width_row = try SettingsRow.new("Chat width")
        .description("How wide the conversation column gets. ⌘\\ cycles it")
        .dirty(cs.chat_width != .comfortable)
        .begin(ctx, @src());
    if (width_row.reset) {
        cs.chat_width = .comfortable;
        ctx.refresh(@src());
    }
    var width_idx: u32 = @backingInt(cs.chat_width);
    if (try ymui.segmented(ctx, @src(), &width_labels, &width_idx, .{
        .tag = "set_chat_width",
        .accessible_label = "Chat width",
    })) {
        cs.chat_width = @fromBackingInt(@intCast(@as(u8, @intCast(width_idx))));
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);

    const outline_row = try SettingsRow.new("Outline (message rail)")
        .description("A mark per message at the chat's right edge; " ++
            "click one to jump to that message")
        .dirty(cs.rail_hidden)
        .begin(ctx, @src());
    if (outline_row.reset) {
        cs.rail_hidden = false;
        ctx.refresh(@src());
    }
    var outline_on = !cs.rail_hidden;
    if (try ymui.Toggle.draw(ctx, @src(), "", &outline_on, .{ .tag = "set_outline" })) {
        cs.rail_hidden = !outline_on;
        ctx.refresh(@src());
    }
    SettingsRow.end(ctx);
}

pub fn draw_appearance_scale(ctx: *Context, cs: *ClientSettings, contrast: *i32) Error!void {
    var tree = elements.open(ctx);
    const scale_row = try tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.lg).items_center()
        .py(.xs));
    defer scale_row.end(ctx);
    {
        var row_tree = elements.open(ctx);
        const row = try row_tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.sm)
            .items_center().child(elements.text("Interface size").whitespace_nowrap()));
        defer row.end(ctx);
        try ymui.spacer(ctx, @src(), .none);
        var buf: [16]u8 = undefined;
        const label = std.mem.print(&buf, "{d}%", .{cs.ui_scale}) catch unreachable;
        const delta = try text_stepper(
            ctx,
            @src(),
            label,
            cs.ui_scale > state.UI_SCALE_MIN,
            cs.ui_scale < state.UI_SCALE_MAX,
            .{
                .less_tag = "ui_scale_less",
                .more_tag = "ui_scale_more",
                .less_label = "Decrease interface size",
                .more_label = "Increase interface size",
            },
        );
        if (delta != 0) {
            cs.ui_scale = std.math.clamp(
                cs.ui_scale + 5 * delta,
                state.UI_SCALE_MIN,
                state.UI_SCALE_MAX,
            );
            ctx.refresh(@src());
        }
    }
    {
        var row_tree = elements.open(ctx);
        const row = try row_tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.sm)
            .items_center().child(elements.text("Contrast").whitespace_nowrap()));
        defer row.end(ctx);
        try ymui.spacer(ctx, @src(), .none);
        var buf: [16]u8 = undefined;
        const label = std.mem.print(&buf, "{d}%", .{contrast.*}) catch unreachable;
        const delta = try text_stepper(
            ctx,
            @src(),
            label,
            contrast.* > state.CONTRAST_MIN,
            contrast.* < state.CONTRAST_MAX,
            .{
                .less_tag = "contrast_less",
                .more_tag = "contrast_more",
                .less_label = "Decrease contrast",
                .more_label = "Increase contrast",
            },
        );
        if (delta != 0) {
            contrast.* = std.math.clamp(
                contrast.* + 10 * delta,
                state.CONTRAST_MIN,
                state.CONTRAST_MAX,
            );
            ctx.refresh(@src());
        }
    }
}

fn text_stepper(
    ctx: *Context,
    src: std.lang.SourceLocation,
    value_text: []const u8,
    can_down: bool,
    can_up: bool,
    options: controls.StepperOptions,
) Error!i8 {
    const id = try ctx.make_id(src, options.key);
    var tree = elements.open(ctx);
    const row = try tree.begin_free(ctx, div().with_id(id).gap(.sm).items_center());
    defer row.end(ctx);
    const less = try ymui.Button.wide(ctx, @src(), "−", .{
        .tag = options.less_tag,
        .disabled = !can_down,
    });
    const scale = ctx.metrics.line / 20;
    const pixel = ctx.metrics.unit == .pixel;
    var value_tree = elements.open(ctx);
    defer value_tree.close();
    try value_tree.lower(ctx, div().at(@src()).w(.{ .fixed = if (pixel) 64 * scale else 6 })
        .h(.{ .fixed = if (pixel) 28 * scale else 1 }).justify_center().items_center()
        .child(elements.text(value_text).whitespace_nowrap()));
    const more = try ymui.Button.wide(ctx, @src(), "+", .{
        .tag = options.more_tag,
        .disabled = !can_up,
    });
    if (less) return -1;
    if (more) return 1;
    return 0;
}

/// Chat page: display toggles, send key, and composer triggers
/// (reference: src/gui/app_settings.odin:467-524, :691-720).
pub fn draw_chat(ctx: *Context, cs: *ClientSettings) Error!void {
    {
        const row = try SettingsRow.new("Show images in the chat")
            .description("Attached images, image files a message names and images a tool read " ++
                "show under their chip. Off: chips only; right click one to show it")
            .dirty(cs.images_folded)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var shown = !cs.images_folded;
        if (row.reset) {
            cs.images_folded = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(ctx, @src(), "", &shown, .{ .tag = "set_images" })) {
            cs.images_folded = !shown;
            ctx.refresh(@src());
        }
    }
    {
        const row = try SettingsRow.new("Wrap long lines in the chat")
            .description("Code blocks and tool output. Off: each line stays whole and scrolls " ++
                "sideways (trackpad, Shift + wheel, the bar, or a selection drag to an edge). " ++
                "Each block's Wrap button changes it for that block")
            .dirty(cs.wrap_lines)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.wrap_lines = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(ctx, @src(), "", &cs.wrap_lines, .{ .tag = "set_wrap" })) {
            ctx.refresh(@src());
        }
    }
    {
        const row = try SettingsRow.new("Reverse tab scrolling")
            .description("The wheel over a tab strip that overflows moves its tabs the other way")
            .dirty(cs.tabs_wheel_reverse)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.tabs_wheel_reverse = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(
            ctx,
            @src(),
            "",
            &cs.tabs_wheel_reverse,
            .{ .tag = "set_tabs_wheel" },
        )) {
            ctx.refresh(@src());
        }
    }
    {
        const row = try SettingsRow.new("Worker status on top")
            .description("A worker's transcript is read-only: its bar " ++
                "(status, Back to session) sits above it. Off: at the bottom, " ++
                "in the composer's place")
            .dirty(cs.worker_bar_bottom)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var on_top = !cs.worker_bar_bottom;
        if (row.reset) {
            cs.worker_bar_bottom = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(ctx, @src(), "", &on_top, .{ .tag = "set_worker_bar" })) {
            cs.worker_bar_bottom = !on_top;
            ctx.refresh(@src());
        }
    }
    {
        const send_labels = [_][]const u8{ "Enter", "⌘Enter" };
        const row = try SettingsRow.new("Send with")
            .description("The other key breaks the line. " ++
                "While the agent works, Send queues and ⌘ steers")
            .dirty(cs.send != .enter)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.send = .enter;
            ctx.refresh(@src());
        }
        var send_idx: u32 = @backingInt(cs.send);
        if (try ymui.segmented(ctx, @src(), &send_labels, &send_idx, .{
            .tag = "set_send",
            .accessible_label = "Send with",
        })) {
            cs.send = @fromBackingInt(@intCast(@as(u8, @intCast(send_idx))));
            ctx.refresh(@src());
        }
    }

    // Composer triggers: [symbol] → [action]
    try SectionHeader.new("Composer triggers").tag("sec_triggers").show(ctx, @src());
    try controls.note(
        ctx,
        @src(),
        "A symbol at the start of a word opens a menu while you type: files (@), commands and " ++
            "prompt templates (/, only at the start of the text), skills ($, inserted as " ++
            "/skill:name), or a shell command (!, sent on Enter; !! keeps its output out of the " ++
            "model's context).",
        .{},
    );
    const action_labels = [_][]const u8{ "Off", "Files", "Commands", "Skills", "Bash" };
    for (0..state.TRIGGER_ROWS) |i| {
        const row = try SettingsRow.new("").key(.{ .number = @intCast(i) }).begin(ctx, @src());
        _ = row;
        defer SettingsRow.end(ctx);
        var tree = elements.open(ctx);
        const trigger = try tree.begin_free(ctx, div().key(i).w(.grow).gap(.sm).items_center());
        defer trigger.end(ctx);
        try trig_field(ctx, cs, i);
        _ = try ymui.label(ctx, @src(), "→", .{ .color = .muted, .wrap = .none });
        try ymui.spacer(ctx, @src(), .none);
        var act_tag_buf: [24]u8 = undefined;
        const act_tag = std.mem.print(&act_tag_buf, "trig_action_{d}", .{i}) catch unreachable;
        var act_idx: u32 = @backingInt(cs.triggers[i].action);
        if (try ymui.segmented(ctx, @src(), &action_labels, &act_idx, .{
            .key = .{ .number = @intCast(i) },
            .tag = act_tag,
            .accessible_label = "Trigger action",
        })) {
            cs.triggers[i].action = @fromBackingInt(@intCast(@as(u8, @intCast(act_idx))));
            ctx.refresh(@src());
        }
    }
    for (cs.trig_bad) |bad| {
        if (bad) {
            try controls.note(
                ctx,
                @src(),
                "One character that is not a letter, digit or space, and not used by another row.",
                .{ .tag = "trig_invalid", .color = .danger },
            );
            break;
        }
    }
    if (!std.meta.eql(cs.triggers, state.TRIGGERS_DEFAULT)) {
        var tree = elements.open(ctx);
        const reset = try tree.begin_free(ctx, div().at(@src()).py(.sm));
        defer reset.end(ctx);
        if (try controls.text_button(ctx, @src(), "Reset to defaults", .{ .tag = "trig_reset" })) {
            cs.reset_triggers();
            ctx.refresh(@src());
        }
    }
}

/// The symbol field of trigger row `i` (reference: src/gui/app_settings.odin:691).
fn trig_field(ctx: *Context, cs: *ClientSettings, i: usize) Error!void {
    var encoded: [4]u8 = undefined;
    const cur = format_codepoint(cs.triggers[i].symbol, &encoded);
    const prev_id = cs.trig_field_id[i];
    const focused = prev_id != .none and ctx.focus == prev_id;
    if (!focused and !std.mem.eql(u8, cs.trig_buf[i][0..cs.trig_len[i]], cur)) {
        @memcpy(cs.trig_buf[i][0..cur.len], cur);
        cs.trig_len[i] = @intCast(cur.len);
        cs.trig_bad[i] = false;
    }
    var tag_buf: [24]u8 = undefined;
    const tag = std.mem.print(&tag_buf, "trig_symbol_{d}", .{i}) catch unreachable;
    var buffer: ymui.text_input.TextBuffer = .{
        .bytes = &cs.trig_buf[i],
        .len = cs.trig_len[i],
    };
    const input = try ymui.Input.new(.{ .number = @intCast(i) }).value(&buffer)
        .tag(tag)
        .label("Trigger symbol")
        .width(.{ .fixed = controls.px(ctx, 56, 4) })
        .height(.{ .fixed = controls.px(ctx, 28, 1) })
        .show(ctx, @src());
    cs.trig_field_id[i] = input.id;
    cs.trig_len[i] = buffer.len;
    const typed = buffer.text();
    var bad = false;
    if (input.focused and !std.mem.eql(u8, typed, cur)) {
        if (parse_trigger_symbol(typed)) |sym| {
            if (set_trigger_symbol(&cs.triggers, i, sym)) {
                ctx.refresh(@src());
            } else {
                bad = true;
            }
        } else {
            bad = true;
        }
    }
    if (cs.trig_bad[i] != bad) {
        cs.trig_bad[i] = bad;
        ctx.refresh(@src());
    }
}

/// Security page client rows: Quiet Full access, highlight duration stepper, and hard-locks list
/// (reference: src/gui/app_settings.odin:555-569).
pub fn draw_security_local(ctx: *Context, cs: *ClientSettings) Error!void {
    {
        const row = try SettingsRow.new("Quiet Full access")
            .description("Use the normal text color after the highlight period; Full access " ++
                "permissions stay unchanged (on by default)")
            .dirty(!cs.full_access_quiet)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.full_access_quiet = true;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(
            ctx,
            @src(),
            "",
            &cs.full_access_quiet,
            .{ .tag = "set_full_quiet" },
        )) {
            ctx.refresh(@src());
        }
    }
    {
        const row = try SettingsRow.new("Full access highlight duration")
            .description("Seconds before Full access uses the normal " ++
                "text color (default 10; 1–300)")
            .dirty(cs.full_access_highlight_s != 10)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.full_access_highlight_s = 10;
            ctx.refresh(@src());
        }
        var buf: [24]u8 = undefined;
        const label = std.mem.print(&buf, "{d} s", .{cs.full_access_highlight_s}) catch unreachable;
        const delta = try controls.stepper(
            ctx,
            @src(),
            label,
            cs.full_access_highlight_s > 1,
            cs.full_access_highlight_s < FULL_DELAY_MAX_S,
            .{
                .less_tag = "full_delay_less",
                .more_tag = "full_delay_more",
                .less_label = "Decrease Full access highlight duration",
                .more_label = "Increase Full access highlight duration",
            },
        );
        if (delta != 0) {
            cs.full_access_highlight_s = std.math.clamp(
                cs.full_access_highlight_s + delta,
                1,
                FULL_DELAY_MAX_S,
            );
            ctx.refresh(@src());
        }
    }
    try controls.note(
        ctx,
        @src(),
        "Always blocked for ymir's agent, in every mode (also in Full access):",
        .{ .tag = "set_locks", .color = .text, .gap_bottom = 2 },
    );
    for (HARD_LOCKS, 0..) |lock_item, idx| {
        var line_buf: [512]u8 = undefined;
        const line = std.mem.print(&line_buf, "• {s}", .{lock_item}) catch lock_item;
        try controls.note(ctx, @src(), line, .{
            .key = .{ .number = @intCast(idx) },
            .color = .text,
            .gap_bottom = 0,
            .indent = 4,
        });
    }
    try controls.note(
        ctx,
        @src(),
        "These are pattern checks on what the agent asks for: best effort, not a sandbox. " ++
            "A determined command can get around them.",
        .{ .tag = "set_locks_note", .color = .warning, .gap_bottom = 0 },
    );
}

/// Projects page client rows: New projects at the end + Hidden projects with Unhide
/// (reference: src/gui/app_settings.odin:574-598).
pub fn draw_projects(
    ctx: *Context,
    gpa: Allocator,
    cs: *ClientSettings,
    hidden_projects: *state.StringList,
) Error!void {
    {
        const row = try SettingsRow.new("New projects at the end")
            .description("A project opened for the first time joins the sidebar at the end " ++
                "instead of on top. Drag a project to move it")
            .dirty(cs.projects_last)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.projects_last = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(
            ctx,
            @src(),
            "",
            &cs.projects_last,
            .{ .tag = "set_projects_last" },
        )) {
            ctx.refresh(@src());
        }
    }
    try SectionHeader.new("Hidden projects").tag("sec_hidden_list").show(ctx, @src());
    if (hidden_projects.items.len == 0) {
        try controls.note(ctx, @src(), "No hidden projects", .{ .tag = "no_hidden" });
        return;
    }
    var unhide: ?usize = null;
    for (hidden_projects.items, 0..) |cwd, idx| {
        _ = try SettingsRow.new(cwd).key(.{ .number = @intCast(idx) }).begin(ctx, @src());
        var tag_buf: [32]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "unhide_{d}", .{idx}) catch unreachable;
        if (try controls.text_button(ctx, @src(), "Unhide", .{
            .key = .{ .number = @intCast(idx) },
            .tag = tag,
        })) {
            unhide = idx;
        }
        SettingsRow.end(ctx);
    }
    if (unhide) |idx| {
        gpa.free(hidden_projects.orderedRemove(idx));
        ctx.refresh(@src());
    }
}

/// Status bar hidden items section with Show action (reference: src/gui/app_settings.odin:602-622).
pub fn draw_status_hidden(
    ctx: *Context,
    gpa: Allocator,
    hidden_status: *state.StringList,
) Error!void {
    try SectionHeader.new("Hidden status items").tag("sec_hidden_status").show(ctx, @src());
    if (hidden_status.items.len == 0) {
        try controls.note(
            ctx,
            @src(),
            "None (right-click an item in the status row to hide it)",
            .{ .tag = "no_hidden_status" },
        );
        return;
    }
    var show: ?usize = null;
    for (hidden_status.items, 0..) |item, idx| {
        _ = try SettingsRow.new(item).key(.{ .number = @intCast(idx) }).begin(ctx, @src());
        var tag_buf: [32]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "show_status_{d}", .{idx}) catch unreachable;
        if (try controls.text_button(ctx, @src(), "Show", .{
            .key = .{ .number = @intCast(idx) },
            .tag = tag,
        })) {
            show = idx;
        }
        SettingsRow.end(ctx);
    }
    if (show) |idx| {
        gpa.free(hidden_status.orderedRemove(idx));
        ctx.refresh(@src());
    }
}

/// Advanced page client rows: Tree-sitter, Auto grammars, VSync, Update check, and Recent errors
/// (reference: src/gui/app_settings.odin:625-641).
pub fn draw_advanced_local(
    ctx: *Context,
    cs: *ClientSettings,
    toasts: *const toasts_file.Toasts,
) Error!void {
    {
        const row = try SettingsRow.new("Tree-sitter highlighting")
            .description("Code is coloured by tree-sitter: grammars built in " ++
                "(Odin, C, JSON, Markdown, Bash, Python, JS, TS), others installed " ++
                "from the grammar notice. Off: ymir's own lexer")
            .dirty(cs.no_tree_sitter)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var enabled = !cs.no_tree_sitter;
        if (row.reset) {
            cs.no_tree_sitter = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(ctx, @src(), "", &enabled, .{ .tag = "set_tree_sitter" })) {
            cs.no_tree_sitter = !enabled;
            ctx.refresh(@src());
        }
    }
    {
        const row = try SettingsRow.new("Install grammars automatically")
            .description("A file of a language with no grammar downloads Zed's " ++
                "extension for it, latest version, unpinned and unchecked. Off: " ++
                "a notice offers pinned, verified grammars")
            .dirty(cs.grammars_auto)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.grammars_auto = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(
            ctx,
            @src(),
            "",
            &cs.grammars_auto,
            .{ .tag = "set_grammars_auto" },
        )) {
            ctx.refresh(@src());
        }
    }
    {
        const row = try SettingsRow.new("Sync to display (vsync)")
            .description("Frames wait for the display's refresh: no tearing, " ++
                "animations at its rate (120 Hz on ProMotion). Off: frames are shown " ++
                "as soon as they are drawn")
            .dirty(cs.vsync_off)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var vsync_on = !cs.vsync_off;
        if (row.reset) {
            cs.vsync_off = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(ctx, @src(), "", &vsync_on, .{ .tag = "set_vsync" })) {
            cs.vsync_off = !vsync_on;
            ctx.refresh(@src());
        }
    }
    {
        var note_buf: [512]u8 = undefined;
        const url = if (cs.update_url().len > 0)
            cs.update_url()
        else
            "the update address (none set yet)";
        const desc = std.mem.print(
            &note_buf,
            "Off by default. On: when Ymir starts it asks {s} for the newest " ++
                "version and shows a notice if there is one. It never downloads " ++
                "anything (update_url in state.json changes the address)",
            .{url},
        ) catch unreachable;
        const row = try SettingsRow.new("Check for updates")
            .description(desc)
            .dirty(cs.update_check)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) {
            cs.update_check = false;
            ctx.refresh(@src());
        } else if (try ymui.Toggle.draw(
            ctx,
            @src(),
            "",
            &cs.update_check,
            .{ .tag = "set_update_check" },
        )) {
            ctx.refresh(@src());
        }
    }
    try toasts_file.draw_recent_errors(toasts, ctx);
}

/// Skills auto-load section (global or project-scoped skill list)
/// (reference: src/gui/app_settings.odin:651-686).
pub fn draw_auto_skills(
    ctx: *Context,
    gpa: Allocator,
    cs: *ClientSettings,
    project_root: []const u8,
    session_skills: []const []const u8,
    auto_skills: *state.StringList,
    auto_skills_project: *std.array_hash_map.String(state.StringList),
) Error!void {
    try SectionHeader.new("Skills").tag("sec_skills").show(ctx, @src());
    try controls.note(
        ctx,
        @src(),
        "Injected into every session ymir opens or starts, when it is not in its context yet. " ++
            "Nothing is posted in the chat.",
        .{},
    );
    var proj_buf: [160]u8 = undefined;
    const base = if (project_root.len > 0) std.fs.path.basename(project_root) else "";
    const proj_label = std.mem.print(&proj_buf, "This project ({s})", .{base}) catch "This project";
    const scopes = [_][]const u8{ "All projects", proj_label };
    {
        _ = try SettingsRow.new("Applies to")
            .description("Whose list is shown below: every project's, or only this project's")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var scope_idx: u32 = if (cs.skills_project) 1 else 0;
        if (try ymui.segmented(ctx, @src(), &scopes, &scope_idx, .{
            .tag = "skills_scope",
            .accessible_label = "Applies to",
        })) {
            cs.skills_project = scope_idx == 1;
            ctx.refresh(@src());
        }
    }
    const cwd: []const u8 = if (cs.skills_project) project_root else "";
    if (cs.skills_project) {
        var own = auto_skills_project.contains(project_root);
        _ = try SettingsRow.new("Own list for this project")
            .description("On: this project uses only its own list. " ++
                "Off: the list for all projects applies.")
            .begin(ctx, @src());
        if (try ymui.Toggle.draw(ctx, @src(), "", &own, .{ .tag = "skills_own" })) {
            try auto_skills_set_own(gpa, auto_skills, auto_skills_project, project_root, own);
            ctx.refresh(@src());
        }
        SettingsRow.end(ctx);
    }
    const active_list = auto_skills_active(auto_skills, auto_skills_project, cwd);
    var names_storage: [256][]const u8 = undefined;
    var names: std.ArrayList([]const u8) = .initBuffer(&names_storage);
    for (session_skills) |sk| {
        if (names.items.len == names_storage.len) break;
        if (!state.is_pinned(names.items, sk)) names.appendAssumeCapacity(sk);
    }
    for (active_list) |sk| {
        if (names.items.len == names_storage.len) break;
        if (!state.is_pinned(names.items, sk)) names.appendAssumeCapacity(sk);
    }
    if (names.items.len == 0) {
        try controls.note(ctx, @src(), "No skills here.", .{ .tag = "skills_none_listed" });
        return;
    }
    for (names.items, 0..) |name, idx| {
        _ = try SettingsRow.new(name).key(.{ .number = @intCast(idx) }).begin(ctx, @src());
        var is_on = state.is_pinned(active_list, name);
        var tag_buf: [32]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "auto_skill_{d}", .{idx}) catch unreachable;
        if (try ymui.Toggle.draw(ctx, @src(), "", &is_on, .{
            .key = .{ .number = @intCast(idx) },
            .tag = tag,
        })) {
            try auto_skills_toggle(gpa, auto_skills, auto_skills_project, cwd, name, is_on);
            ctx.refresh(@src());
        }
        SettingsRow.end(ctx);
    }
}

pub fn auto_skills_active(
    global: *const state.StringList,
    by_project: *const std.array_hash_map.String(state.StringList),
    cwd: []const u8,
) []const []const u8 {
    if (cwd.len > 0) {
        if (by_project.get(cwd)) |list| return list.items;
    }
    return global.items;
}

pub fn auto_skills_set_own(
    gpa: Allocator,
    global: *const state.StringList,
    by_project: *std.array_hash_map.String(state.StringList),
    cwd: []const u8,
    own: bool,
) Allocator.Error!void {
    if (cwd.len == 0) return;
    if (!own) {
        if (by_project.fetchSwapRemove(cwd)) |kv| {
            var list = kv.value;
            state.free_list(gpa, &list);
            gpa.free(kv.key);
        }
        return;
    }
    if (by_project.contains(cwd)) return;
    var copy_list: state.StringList = .empty;
    errdefer state.free_list(gpa, &copy_list);
    for (global.items) |name| try state.add_pin(gpa, &copy_list, name);
    const key = try gpa.dupe(u8, cwd);
    errdefer gpa.free(key);
    try by_project.put(gpa, key, copy_list);
}

pub fn auto_skills_toggle(
    gpa: Allocator,
    global: *state.StringList,
    by_project: *std.array_hash_map.String(state.StringList),
    cwd: []const u8,
    name: []const u8,
    on: bool,
) Allocator.Error!void {
    if (name.len == 0) return;
    const list: *state.StringList = if (cwd.len > 0) blk: {
        if (by_project.getPtr(cwd)) |ptr| break :blk ptr;
        try auto_skills_set_own(gpa, global, by_project, cwd, true);
        break :blk by_project.getPtr(cwd).?;
    } else global;
    if (on) {
        try state.add_pin(gpa, list, name);
    } else {
        for (list.items, 0..) |item, idx| {
            if (std.mem.eql(u8, item, name)) {
                gpa.free(list.orderedRemove(idx));
                break;
            }
        }
    }
}

// reference: src/gui/app_settings.odin:691, :718 (trig_field, string_of_rune)
test "settings pages: trigger symbols validate codepoints and reject duplicates" {
    const testing = std.testing;
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("@", format_codepoint('@', &buf));
    try testing.expectEqualStrings("§", format_codepoint('§', &buf));

    try testing.expectEqual(@as(?u21, '#'), parse_trigger_symbol("#"));
    try testing.expectEqual(@as(?u21, null), parse_trigger_symbol(""));
    try testing.expectEqual(@as(?u21, null), parse_trigger_symbol("ab"));
    try testing.expectEqual(@as(?u21, null), parse_trigger_symbol(" "));

    var table = state.TRIGGERS_DEFAULT;
    // Duplicate of command '/' (index 1) must be rejected for files (index 0).
    try testing.expect(!set_trigger_symbol(&table, 0, '/'));
    try testing.expectEqual(@as(u21, '@'), table[0].symbol);

    // Unique punctuation symbol is accepted.
    try testing.expect(set_trigger_symbol(&table, 0, '^'));
    try testing.expectEqual(@as(u21, '^'), table[0].symbol);
}

// reference: src/gui/app_settings.odin:651 (settings_skills)
test "settings pages: auto-load skills fork global list for project override and reset cleanly" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var global: state.StringList = .empty;
    defer state.free_list(gpa, &global);
    var by_project: std.array_hash_map.String(state.StringList) = .empty;
    defer {
        for (by_project.keys()) |k| gpa.free(k);
        for (by_project.values()) |*v| state.free_list(gpa, v);
        by_project.deinit(gpa);
    }

    try auto_skills_toggle(gpa, &global, &by_project, "", "zig-lang", true);
    try testing.expectEqual(@as(usize, 1), auto_skills_active(&global, &by_project, "").len);
    try testing.expectEqualStrings(
        "zig-lang",
        auto_skills_active(&global, &by_project, "/proj")[0],
    );

    // Switching project to its own list copies global entries, then edits independently.
    try auto_skills_set_own(gpa, &global, &by_project, "/proj", true);
    try auto_skills_toggle(gpa, &global, &by_project, "/proj", "nets", true);
    try testing.expectEqual(@as(usize, 1), global.items.len);
    try testing.expectEqual(@as(usize, 2), auto_skills_active(&global, &by_project, "/proj").len);

    // Reverting project override drops the project map entry and falls back to global.
    try auto_skills_set_own(gpa, &global, &by_project, "/proj", false);
    try testing.expect(!by_project.contains("/proj"));
    try testing.expectEqual(@as(usize, 1), auto_skills_active(&global, &by_project, "/proj").len);
}

// reference: src/gui/app_settings.odin:397, :436, :467, :529, :574, :602, :625 (page_*)
test "settings pages: client pages render controls, hard locks, and restore hidden items" {
    const testing = std.testing;
    const gpa = testing.allocator;
    try testing.expectEqual(@as(usize, 10), HARD_LOCKS.len);

    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 1600 }, 1));
    defer screen.deinit();

    var hidden_projects: state.StringList = .empty;
    defer state.free_list(gpa, &hidden_projects);
    try state.add_pin(gpa, &hidden_projects, "/tmp/demo");

    var hidden_status: state.StringList = .empty;
    defer state.free_list(gpa, &hidden_status);
    try state.add_pin(gpa, &hidden_status, "context");

    var auto_skills: state.StringList = .empty;
    defer state.free_list(gpa, &auto_skills);
    var by_project: std.array_hash_map.String(state.StringList) = .empty;
    defer {
        for (by_project.keys()) |k| gpa.free(k);
        for (by_project.values()) |*v| state.free_list(gpa, v);
        by_project.deinit(gpa);
    }
    var toasts: toasts_file.Toasts = .{};

    const Probe = struct {
        cs: ClientSettings = .{},
        contrast: i32 = 100,
        hidden_projects: *state.StringList,
        hidden_status: *state.StringList,
        auto_skills: *state.StringList,
        by_project: *std.array_hash_map.String(state.StringList),
        toasts: *const toasts_file.Toasts,
        pub fn run(p: *@This(), c: *Context) Error!void {
            _ = try PageColumn.new().begin(c, @src());
            defer PageColumn.end(c);
            var sel: controls.Select = .{};
            try draw_general(c, &sel, &p.cs);
            try draw_appearance(c, &p.cs, &p.contrast);
            try draw_chat(c, &p.cs);
            try draw_security_local(c, &p.cs);
            try draw_projects(c, gpa, &p.cs, p.hidden_projects);
            try draw_status_hidden(c, gpa, p.hidden_status);
            try draw_advanced_local(c, &p.cs, p.toasts);
            try draw_auto_skills(
                c,
                gpa,
                &p.cs,
                "/proj",
                &.{"zig-lang"},
                p.auto_skills,
                p.by_project,
            );
        }
    };
    var probe: Probe = .{
        .hidden_projects = &hidden_projects,
        .hidden_status = &hidden_status,
        .auto_skills = &auto_skills,
        .by_project = &by_project,
        .toasts = &toasts,
    };
    _ = try screen.settle(ctx, &probe);
    try testing.expect(ctx.find_tag("set_notify") != null);
    try testing.expect(ctx.find_tag("set_chat_width") != null);
    try testing.expect(ctx.find_tag("set_images") != null);
    try testing.expect(ctx.find_tag("set_full_quiet") != null);
    try testing.expect(ctx.find_tag("set_projects_last") != null);
    try testing.expect(ctx.find_tag("unhide_0") != null);
    try testing.expect(ctx.find_tag("show_status_0") != null);
    try testing.expect(ctx.find_tag("set_vsync") != null);
    try testing.expect(ctx.find_tag("skills_scope") != null);
    try testing.expect(std.mem.find(u8, screen.recorded(), "curl | sh, wget | sh") != null);
}
