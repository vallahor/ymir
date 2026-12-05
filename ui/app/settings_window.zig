//! The Settings window: a title bar, the pages at the left (a search field, the groups, an
//! icon each), and the page's rows in a centered column at the right. Each row is a card with
//! its title, a wrapped description, its control and a reset. Every control returns a palette
//! Action; the app's write intent sends it. The window never copies a value into the schema.
const std = @import("std");
const ymui = @import("ymui");
const index = @import("settings_index.zig");
const controls = @import("settings_controls.zig");
const PageColumn = ymui.components.PageColumn;
const SectionHeader = ymui.components.SectionHeader;
const SettingsRow = ymui.components.SettingsRow;
const Spacing = @import("spacing.zig");
const FontSettings = @import("FontSettings.zig");
const settings_fff = @import("settings_fff.zig");
const settings_plugins = @import("settings_plugins.zig");
const settings_about = @import("settings_about.zig");
const model_prices = @import("model_prices.zig");
const thinking_levels = @import("thinking_levels.zig");
const palette_file = @import("palette.zig");
const status_file = @import("status.zig");
const schema_file = @import("schema.zig");
const model_tools = @import("model_tools.zig");
const WindowThemes = @import("WindowThemes.zig");
const WorkerProfiles = @import("WorkerProfiles.zig");
const SandboxView = @import("SandboxView.zig");
const CodeChecks = @import("CodeChecks.zig");
const StoragePage = @import("StoragePage.zig");
const SettingsPages = @import("SettingsPages.zig");
const state_file = @import("state.zig");
const toasts_file = @import("toasts.zig");
const Status = status_file.Status;
const Palette = palette_file.Palette;
const Action = palette_file.Action;
const Error = ymui.context.Error || std.mem.Allocator.Error;
const Context = ymui.Context;
const Page = index.Page;
const Catalog = index.Catalog;
const Location = index.Location;
const Entry = schema_file.Entry;
const FieldMenu = @import("field_menu.zig").Menu;
const Source = std.lang.SourceLocation;
const elements = ymui.elements;
const Element = elements.Element;
const div = elements.div;
const wire = @import("ymir_client").wire;

pub const StatusFormat = @import("status_format_setting.zig");

/// A closed set with this many values or fewer shows as a segmented control, else as a select.
const SEGMENTED_MAX = 4;
/// The width of a text or number field (the reference's value field).
const FIELD_WIDTH: f32 = 240;
/// The width of a model select.
const MODEL_WIDTH: f32 = 240;
/// The models a model select lists; more do not show.
const MODELS_MAX = 256;
const MODEL_LABEL_BYTES_MAX = 96;
/// The frames a jump keeps its row in view while the layout settles.
const REVEAL_FRAMES = 3;
/// How long a jumped-to row stays lit after a search or palette jump (reference SET_FLASH_MS).
pub const SET_FLASH_MS: u64 = 1600;
const FLASH_BYTES_MAX = 128;
const about_file = @import("settings_about.zig");

/// "Settings > PAGE", then Default size (when resized), Restore defaults, and Close.
const TitleBar = struct {
    window: *const Window,
    sizes: Sizes,
    lead_inset: f32,
    default_size_shown: bool,
    restore_shown: bool,
    restore_disabled: bool,
    pressed: Press = .none,

    const Press = enum(u32) { none, default_size, restore, close };

    fn render(bar: *TitleBar, _: *elements.Window, cx: *elements.Cx(TitleBar)) Element {
        const chevron: ymui.command.Icon = .chevron_right;
        const title = if (bar.window.schema_page) |page| page.title() else "About";
        const title_group = div().flex_row().gap(.sm).items_center()
            .child(elements.text("Settings").tag("settings_title")
                .text_color(.muted).whitespace_nowrap())
            .child(elements.text(chevron.glyph()).icon(chevron).icon_size(.small)
                .text_color(.muted).whitespace_nowrap())
            .child(elements.text(title).tag("settings_page").font_bold().whitespace_nowrap());
        const actions = div().flex_row().gap(.sm).items_center();
        if (bar.default_size_shown) {
            _ = actions.child(ymui.components.Button.subtle("settings_default_size")
                .tag("settings_default_size").label("Default size").size(.sm).tab_index(3)
                .on_click(cx.listener_with(press, @backingInt(Press.default_size))));
        }
        if (bar.restore_shown) {
            const restore = if (bar.sizes.narrow)
                ymui.components.IconButton.new("settings_restore", SettingsRow.RESET_ICON).size(.md)
                    .tooltip_with("Restore defaults", .{ .side = .below })
            else
                ymui.components.Button.new("settings_restore").label("Restore defaults");
            _ = actions.child(restore.tag("settings_restore").disabled(bar.restore_disabled)
                .tab_index(3).on_click(cx.listener_with(press, @backingInt(Press.restore))));
        }
        _ = actions.child(ymui.components.Button.new("settings_close").tag("settings_close")
            .label("Close (Esc)").tab_index(0)
            .on_click(cx.listener_with(press, @backingInt(Press.close))));
        return div().tag("settings_header").w_full().h(.{ .fixed = bar.sizes.header })
            .pr(.md).items_center().bg(.raised)
            .child(div().w(.{ .fixed = bar.lead_inset }).h_full())
            .child(title_group)
            .child(div().w_full().h_full())
            .child(actions);
    }

    fn press(bar: *TitleBar, cx: *elements.Cx(TitleBar)) void {
        bar.pressed = @fromBackingInt(cx.tag());
    }
};
const EMPTY_PAGE = "No settings on this page yet: the server has no keys for it.";
// src/i18n/i18n.odin:2051 and :2073-2077
const MODELS_NO_LIST = "The lists are the models of the session on screen: " ++
    "open a session to fill them.";
/// The title of the project's model row when no project folder is known.
const PROJECT_MODEL_TITLE = "Model for this project";
const PROJECT_MODEL_NOTE = "This project's new sessions start on it, over the default model";
const REOPEN_TITLE = "Reopen a session on its own model";
const REOPEN_NOTE = "On: a session goes on with the model picked in it. Off: every session " ++
    "opens on the default model";
/// The keys of the Models rows that have no schema entry of their own, after the row keys.
const PROJECT_MODEL_KEY = 0x100;
const REOPEN_KEY = 0x101;

pub const Motion = struct {
    enabled: bool,
    system_default: bool,
};

pub const MODAL_DEFAULT_W: f32 = SettingsPages.SETTINGS_WIDTH_DEFAULT;
pub const MODAL_DEFAULT_H: f32 = SettingsPages.SETTINGS_HEIGHT_DEFAULT;
pub const MODAL_MIN_W: f32 = 480;
pub const MODAL_MIN_H: f32 = 360;
/// Content fills the modal width up to 2 x 720 logical px, then stops aligned left.
pub const CONTENT_WIDTH_MAX: f32 = 2 * controls.PAGE_WIDTH_MAX;

/// Leave more room for the page in a compact viewport.
pub fn modal_inset(m: *const ymui.Metrics) ymui.metrics.Space {
    return if (m.side_panel_fits()) .xxxl else .sm;
}

pub fn min_modal_size(m: *const ymui.Metrics) ymui.metrics.Size {
    return .{ .width = m.px(MODAL_MIN_W, 40), .height = m.px(MODAL_MIN_H, 16) };
}

pub fn modal_size(
    m: *const ymui.Metrics,
    cs: *const SettingsPages.ClientSettings,
) ymui.metrics.Size {
    if (m.unit != .pixel) return m.modal_max;
    return .{
        .width = m.px(cs.settings_w, m.modal_max.width),
        .height = m.px(cs.settings_h, m.modal_max.height),
    };
}

fn is_custom_size(cs: *const SettingsPages.ClientSettings) bool {
    return @abs(cs.settings_w - MODAL_DEFAULT_W) >= 0.5 or
        @abs(cs.settings_h - MODAL_DEFAULT_H) >= 0.5;
}

const Sizes = struct {
    panel: ymui.metrics.Size,
    header: f32,
    row: f32,
    rail: f32,
    /// A page of the nav, as the reference: 30 logical pixels, 2 between two.
    nav_row: f32,
    nav_gap: f32,
    narrow: bool,
    /// The search row above the body when narrow; 0 when wide.
    search: f32,

    fn of(ctx: *const Context, panel: ymui.metrics.Size) Sizes {
        const m = &ctx.metrics;
        const inset: f32 = @floatFromInt(m.space(.sm));
        const row = m.line + 2 * inset;
        const narrow = panel.width < m.side_panel_frame_min;
        const search_padding: f32 = @floatFromInt(m.space(.xs));
        const scale = m.line / 20;
        const pixel = m.unit == .pixel;
        return .{
            .panel = panel,
            .header = row + 2 * inset,
            .row = row,
            .nav_row = if (pixel) 30 * scale else m.line,
            .nav_gap = m.gap(.xs),
            .narrow = narrow,
            // The icons-only nav of the reference: 52 logical pixels.
            .rail = if (pixel) (if (narrow) @as(f32, 52) else 208) * scale else if (narrow)
                row + inset
            else
                m.side_panel_width,
            .search = if (narrow) row + 2 * search_padding else 0,
        };
    }

    fn rows(s: Sizes, reserve: f32, height: f32) u16 {
        const extent = @max(0, s.panel.height - s.header - s.search - reserve);
        return @intFromFloat(@min(65535, @max(1, @floor(extent / height))));
    }
};

pub const Window = struct {
    shown: bool = false,
    /// The modal size computed once by `Dialog.begin` for this frame.
    panel_size: ymui.metrics.Size = .{ .width = 0, .height = 0 },
    /// About reads local credits and has no page in the editable schema.
    schema_page: ?Page = .general,
    /// About's build and folder facts, set once by the GUI loop.
    about: settings_about.AboutInfo = .{},
    /// About's Show in Finder, asked by a click; the GUI loop reveals the state folder.
    reveal_state: bool = false,
    /// The catalog item that a search jumped to.
    anchor: ?u32 = null,
    /// The row of the anchor, from the last frame.
    anchor_id: ymui.Id = .none,
    /// Frames left to keep the anchor in view.
    reveal: u8 = 0,
    /// When the anchor jump happened, for the highlight flash (`controls.FLASH_MS` / `SET_FLASH_MS`).
    flash_at_ms: u64 = 0,
    flash_bytes: [FLASH_BYTES_MAX]u8 = undefined,
    /// The GUI's executable path for the About page, under the home folder as ~ (`set_executable`).
    about_exe_bytes: [about_file.EXE_BYTES_MAX]u8 = undefined,
    about_exe_len: u16 = 0,
    /// The host's built-in grammars for the About page (`set_grammars`).
    about_grammars: about_file.Grammars = .{},
    flash_len: u8 = 0,
    revision: ?u32 = null,
    /// The open list of the page's select fields.
    /// Restore defaults is at work: the next schema row to look at.
    restoring: ?u8 = null,
    /// Restore defaults asks first: the bar under the title names what changes.
    confirm: bool = false,
    bytes: [palette_file.FILTER_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    cursor: u32 = 0,
    /// The search field's edit menu: Cut, Copy, Paste, Select All.
    field_menu: FieldMenu = .{ .prompt = false },
    search_undo: ymui.text_input.Undo = .{},
    fff: settings_fff.State = .{},
    plugins: settings_plugins.Plugins = .{},
    prices: model_prices.PricesUi = .{},
    general_thinking_buf: [thinking_levels.LEVEL_BYTES_MAX]u8 = undefined,
    general_thinking_len: u8 = 0,
    thinking_project: thinking_levels.ProjectThinkingView = .{},
    /// Optional YMIR_TOOLS override value ("all" or "codemode") shown on the Tools row.
    tools_env: ?model_tools.Mode = null,

    fn general_thinking(window: *const Window) []const u8 {
        return window.general_thinking_buf[0..window.general_thinking_len];
    }

    fn set_general_thinking(window: *Window, value: []const u8) void {
        const len = @min(value.len, window.general_thinking_buf.len);
        @memcpy(window.general_thinking_buf[0..len], value[0..len]);
        window.general_thinking_len = @intCast(len);
    }

    fn draw_general_thinking(window: *Window, ctx: *Context, narrow: bool) Error!void {
        if (!narrow) {
            switch (try thinking_levels.draw_general_row(ctx, window.general_thinking())) {
                .none => {},
                .reset => {
                    window.set_general_thinking("");
                    ctx.refresh(@src());
                },
                .set => |val| {
                    window.set_general_thinking(val);
                    ctx.refresh(@src());
                },
            }
            return;
        }
        const current = window.general_thinking();
        const line = try SettingsRow.new("Thinking")
            .tag("thinking_general_row")
            .description("How much the model thinks before it answers; adaptive: the model " ++
                "decides. A session takes it when it starts; its model menu changes a session's own.")
            .dirty(current.len > 0)
            .control_below(true)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (line.reset) {
            window.set_general_thinking("");
            ctx.refresh(@src());
            return;
        }
        const normalized = if (thinking_levels.Level.parse(current)) |lvl| lvl.name() else current;
        if (try thinking_levels.thinking_select(
            ctx,
            "thinking_general",
            "",
            normalized,
        )) |picked| {
            window.set_general_thinking(if (std.mem.eql(u8, picked, "adaptive")) "" else picked);
            ctx.refresh(@src());
        }
    }

    fn ensure_project_thinking_root(window: *Window, project_root: []const u8, now_ms: u64) void {
        const root = if (project_root.len > 0) project_root else "project";
        if (!std.mem.eql(u8, window.thinking_project.root(), root)) {
            window.thinking_project.read(root, "", now_ms);
        }
    }

    pub fn shortcut(key: ymui.event.Key) bool {
        const command: ymui.event.Modifiers = if (@import("builtin").os.tag == .macos)
            .{ .super = true }
        else
            .{ .ctrl = true };
        return key.action == .press and key.code == .codepoint and
            key.codepoint == ',' and key.mods.eql(command);
    }

    pub fn deinit(window: *Window, gpa: std.mem.Allocator) void {
        window.search_undo.deinit(gpa);
        window.prices.deinit(gpa);
        window.* = undefined;
    }

    /// Record the one modal size from `Dialog.begin` and persist user drags into client settings.
    pub fn sync_modal_size(
        window: *Window,
        m: *const ymui.Metrics,
        cs: *SettingsPages.ClientSettings,
        before: ymui.metrics.Size,
        after: ymui.metrics.Size,
        resolved: ymui.metrics.Size,
    ) void {
        window.panel_size = resolved;
        if (m.unit == .pixel and (after.width != before.width or after.height != before.height)) {
            const scale = m.line / 20;
            cs.settings_w = @round(after.width / scale);
            cs.settings_h = @round(after.height / scale);
        }
    }

    pub fn reset(window: *Window) void {
        window.search_undo.clear();
        const saved_prices = window.prices;
        const saved_tools_env = window.tools_env;
        const saved_about = window.about;
        const saved_exe_bytes = window.about_exe_bytes;
        const saved_exe_len = window.about_exe_len;
        const saved_grammars = window.about_grammars;
        window.* = .{
            .search_undo = window.search_undo,
            .prices = saved_prices,
            .tools_env = saved_tools_env,
            .about = saved_about,
            .about_exe_bytes = saved_exe_bytes,
            .about_exe_len = saved_exe_len,
            .about_grammars = saved_grammars,
        };
    }

    pub fn take_reveal_state(window: *Window) bool {
        defer window.reveal_state = false;
        return window.reveal_state;
    }

    /// Keeps the GUI's executable path for the About page, with `home` shown as ~. A path
    /// longer than `EXE_BYTES_MAX` is not kept: the page then shows "ymir".
    /// reference: src/gui/app_settings_nav.odin:508 (home_short(os.args[0])).
    pub fn set_executable(window: *Window, exe_path: []const u8, home: []const u8) void {
        var short_buf: [about_file.EXE_BYTES_MAX]u8 = undefined;
        const shown = about_file.home_short(&short_buf, exe_path, home);
        if (shown.len > about_file.EXE_BYTES_MAX) {
            window.about_exe_len = 0;
            return;
        }
        @memcpy(window.about_exe_bytes[0..shown.len], shown);
        window.about_exe_len = @intCast(shown.len);
    }

    /// Keeps the host's built-in grammars (`server_info.grammars`) for the About page.
    pub fn set_grammars(window: *Window, grammars: []const wire.GrammarLicence) void {
        window.about_grammars.set(grammars);
    }

    fn about_exe(window: *const Window) []const u8 {
        return window.about_exe_bytes[0..window.about_exe_len];
    }

    pub fn open(window: *Window) void {
        window.reset();
        window.shown = true;
    }

    /// Opens Settings at `page` (the command palette's "Settings: PAGE" rows).
    /// reference: src/gui/app_settings_nav.odin:120 (settings_show).
    pub fn open_page(window: *Window, page: Page) void {
        window.open();
        window.schema_page = page;
    }

    /// Opens Settings at `page` and flashes `row_title` for `SET_FLASH_MS`.
    /// reference: src/gui/app_settings_nav.odin:120 (settings_show), :127 (set_jump).
    pub fn open_page_row(window: *Window, page: Page, row_title: []const u8, now_ms: u64) void {
        window.open_page(page);
        window.set_flash(row_title, now_ms);
    }

    /// Records a timed flash for `title` starting at `now_ms`.
    /// reference: src/gui/app_settings_nav.odin:127 (set_jump).
    pub fn set_flash(window: *Window, title: []const u8, now_ms: u64) void {
        const n: u8 = @intCast(@min(title.len, FLASH_BYTES_MAX));
        @memcpy(window.flash_bytes[0..n], title[0..n]);
        window.flash_len = n;
        window.flash_at_ms = now_ms;
        window.reveal = REVEAL_FRAMES;
    }

    pub fn is_flashing(window: *const Window, title: []const u8, now_ms: u64) bool {
        if (window.flash_len == 0) return false;
        if (now_ms >= window.flash_at_ms and now_ms - window.flash_at_ms >= SET_FLASH_MS) return false;
        return std.mem.eql(u8, window.flash_bytes[0..window.flash_len], title);
    }

    pub fn close(window: *Window, ctx: *Context, palette: *Palette) void {
        window.shown = false;
        palette.close();
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    fn pick(window: *Window, ctx: *Context, catalog: *const Catalog, at: ?u32) void {
        window.schema_page = if (at) |i| catalog.page_of(catalog.items[i]) else null;
        window.anchor = at;
        window.anchor_id = .none;
        window.reveal = REVEAL_FRAMES;
        window.flash_at_ms = if (at != null) @max(@as(u64, 1), ctx.now_ms) else 0;
        window.restoring = null;
        window.confirm = false;
        window.search_undo.clear();
        window.len = 0;
        window.cursor = 0;
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    /// The app calls this instead of building the workspace. Its normal write intent handler
    /// consumes the returned action.
    pub fn draw(
        window: *Window,
        gpa: std.mem.Allocator,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        chat_rich_blocks: *bool,
        shadows: *bool,
        motion: *Motion,
        status_format: *StatusFormat,
        spacing: *Spacing,
        fonts: *FontSettings,
        ui_font: *i32,
        code_font: *i32,
        themes: *WindowThemes,
        profiles: *WorkerProfiles,
        worker_opts: *WorkerProfiles.PageOptions,
        sandbox_view: *const SandboxView,
        code_checks: *CodeChecks,
        storage_page: *StoragePage,
        install_skills: *@import("InstallSkills.zig"),
        pulls: *@import("PullRequests.zig"),
        client_settings: *SettingsPages.ClientSettings,
        contrast: *i32,
        hidden_projects: *state_file.StringList,
        hidden_status: *state_file.StringList,
        auto_skills: *state_file.StringList,
        auto_skills_project: *std.array_hash_map.String(state_file.StringList),
        toasts: *const toasts_file.Toasts,
        main_session: bool,
    ) Error!?Action {
        std.debug.assert(window.shown);
        try window.search_undo.reserve(gpa);
        if (window.revision != palette.schema_revision) {
            window.revision = palette.schema_revision;
            window.anchor = null;
            window.cursor = 0;
        }
        // A schema refresh can remove the open field and take the old list back to its root.
        if (palette.shown and palette.level == .settings) palette.close();
        const editing = palette.shown;
        const panel = if (window.panel_size.width > 0 and window.panel_size.height > 0)
            window.panel_size
        else
            ymui.components.Dialog.clamped_size(
                &ctx.metrics,
                modal_size(&ctx.metrics, client_settings),
                modal_inset(&ctx.metrics),
                min_modal_size(&ctx.metrics),
                null,
            );
        const sizes = Sizes.of(ctx, panel);
        // The menu takes its presses and keys before the rows under it.
        _ = window.field_menu.take_input(ctx, !palette.shown);
        const pixel_settings = ctx.metrics.unit == .pixel;
        const local: LocalDiffs = if (pixel_settings) switch (window.schema_page orelse .general) {
            .general => .{
                .notify = client_settings.notify != .flash,
                .ask = client_settings.ask != .on,
            },
            .appearance => .{
                .chat_width = client_settings.chat_width != .comfortable,
                .rail_hidden = client_settings.rail_hidden,
                .ui_scale = client_settings.ui_scale != 100,
                .contrast = contrast.* != 100,
                .theme_ui = themes.selected.get(.interface) != .inherit or themes.editor.dirty,
                .theme_code = themes.selected.get(.code) != .inherit,
                .shadows = !shadows.*,
                .motion = motion.enabled != motion.system_default,
                .spacing = !std.meta.eql(spacing.*, Spacing.DEFAULT),
                .font_ui = fonts.family(.ui).len > 0,
                .font_code = fonts.family(.code).len > 0,
                .ui_font = ui_font.* != Spacing.UI_FONT_DEFAULT,
                .code_font = code_font.* != Spacing.CODE_FONT_DEFAULT,
            },
            .chat => .{
                .images_folded = client_settings.images_folded,
                .wrap_lines = client_settings.wrap_lines,
                .tabs_wheel_reverse = client_settings.tabs_wheel_reverse,
                .worker_bar_bottom = client_settings.worker_bar_bottom,
                .send = client_settings.send != .enter,
                .triggers = !std.meta.eql(client_settings.triggers, state_file.TRIGGERS_DEFAULT),
            },
            .security => .{
                .full_access_quiet = !client_settings.full_access_quiet,
                .full_access_highlight_s = client_settings.full_access_highlight_s != 10,
            },
            .projects => .{
                .projects_last = client_settings.projects_last,
            },
            .status_bar => .{ .status_row = status_format.value().len > 0 },
            .workers => blk: {
                const def = WorkerProfiles.PageOptions.DEFAULT;
                break :blk .{
                    .workers_max = worker_opts.workers_max != def.workers_max,
                    .workers_max_session = worker_opts.workers_max_session !=
                        def.workers_max_session,
                    .workers_extra = worker_opts.workers_extra != def.workers_extra,
                    .worker_quota = worker_opts.worker_quota_confirm != def.worker_quota_confirm,
                    .workers_cleanup = worker_opts.workers_cleanup_s != def.workers_cleanup_s,
                    .quit_workers = worker_opts.quit_workers != def.quit_workers,
                    .prewalk = worker_opts.prewalk != def.prewalk,
                };
            },
            .advanced => .{
                .no_tree_sitter = client_settings.no_tree_sitter,
                .grammars_auto = client_settings.grammars_auto,
                .vsync_off = client_settings.vsync_off,
                .update_check = client_settings.update_check,
            },
            else => .{},
        } else .{};
        const dirty = main_session and page_dirty(palette, window.schema_page orelse .general);
        const asked = try window.title_bar(
            ctx,
            palette,
            client_settings,
            sizes,
            editing,
            local.any() or dirty,
        );
        if (!window.shown) return null;
        if (asked) {
            window.confirm = true;
            ctx.refresh(@src());
        }
        if (editing or !(local.any() or dirty)) window.confirm = false;
        const restore = window.confirm and
            try window.restore_confirm(ctx, palette, local, main_session);
        if (restore) {
            window.restoring = if (main_session) 0 else null;
            if (pixel_settings) switch (window.schema_page orelse .general) {
                .general => {
                    client_settings.notify = .flash;
                    client_settings.ask = .on;
                    ctx.refresh(@src());
                },
                .appearance => {
                    client_settings.chat_width = .comfortable;
                    client_settings.rail_hidden = false;
                    client_settings.ui_scale = 100;
                    contrast.* = 100;
                    shadows.* = true;
                    motion.enabled = motion.system_default;
                    spacing.* = Spacing.DEFAULT;
                    fonts.reset_all();
                    ui_font.* = Spacing.UI_FONT_DEFAULT;
                    code_font.* = Spacing.CODE_FONT_DEFAULT;
                    themes.select(.interface, .inherit);
                    themes.select(.code, .inherit);
                    ctx.refresh(@src());
                },
                .chat => {
                    client_settings.images_folded = false;
                    client_settings.wrap_lines = false;
                    client_settings.tabs_wheel_reverse = false;
                    client_settings.worker_bar_bottom = false;
                    client_settings.send = .enter;
                    client_settings.reset_triggers();
                    ctx.refresh(@src());
                },
                .security => {
                    client_settings.full_access_quiet = true;
                    client_settings.full_access_highlight_s = 10;
                    ctx.refresh(@src());
                },
                .projects => {
                    client_settings.projects_last = false;
                    ctx.refresh(@src());
                },
                .status_bar => status_format.* = .{},
                .workers => {
                    const def = WorkerProfiles.PageOptions.DEFAULT;
                    worker_opts.workers_max = def.workers_max;
                    worker_opts.workers_max_session = def.workers_max_session;
                    worker_opts.workers_extra = def.workers_extra;
                    worker_opts.worker_quota_confirm = def.worker_quota_confirm;
                    worker_opts.workers_cleanup_s = def.workers_cleanup_s;
                    worker_opts.quit_workers = def.quit_workers;
                    worker_opts.prewalk = def.prewalk;
                    ctx.refresh(@src());
                },
                .advanced => {
                    client_settings.no_tree_sitter = false;
                    client_settings.grammars_auto = false;
                    client_settings.vsync_off = false;
                    client_settings.update_check = false;
                    ctx.refresh(@src());
                },
                else => {},
            };
        }
        if (editing) {
            const keyed = palette.take_keys(ctx, status);
            if (palette.shown) {
                const rows = sizes.rows(3 * ctx.metrics.line, ctx.metrics.line);
                return palette.draw_list(ctx, status, true, @min(rows, palette_file.ROWS_SHOWN));
            }
            ctx.refresh(@src());
            return keyed;
        }
        const page_field: ymui.Id = switch (window.schema_page orelse .general) {
            .workers => profiles.field,
            .skills => install_skills.field,
            .plugins => window.plugins.field,
            else => .none,
        };
        const color_popup_open = window.schema_page == .appearance and
            themes.editor.open and themes.editor.open_role != null;
        const popup_open = color_popup_open or ctx.menu_open();
        const page_input_focused = (page_field != .none and ctx.focus == page_field) or
            popup_open or
            (window.schema_page == .chat and client_settings.has_focused_trigger(ctx.focus)) or
            (window.schema_page == .providers and palette.providers.has_focused_field(ctx.focus));
        if (sizes.narrow) {
            // A fixed height: the body is the one box that Clay compresses, to the exact pixel.
            var search_tree = elements.open(ctx);
            const search_row = try search_tree.begin_free(ctx, div().at(@src()).w(.grow)
                .h(.{ .fixed = sizes.search }).px(.sm).py(.xs).bg(.surface));
            try window.search_field(ctx, palette, sizes, page_input_focused, popup_open);
            search_row.end(ctx);
        }
        var body_tree = elements.open(ctx);
        const body = try body_tree.begin_free(ctx, div().at(@src()).w(.grow).h(.grow));
        defer body.end(ctx);
        const searching = window.len > 0;
        var clipped: ?u32 = null;
        // The reference's nav padding: the pages are inset cards, their icons inside them. The
        // terminal keeps a cell around the search field instead.
        const pixel = ctx.metrics.unit == .pixel;
        var nav_tree = elements.open(ctx);
        const nav = try nav_tree.begin_free(ctx, div().at(@src()).flex_col().tag("settings_nav")
            .w(.{ .fixed = sizes.rail }).h(.grow).bg(.surface).overflow_hidden()
            .px(if (pixel) .md else .none).pt(if (pixel) .md else .none)
            .pb(if (pixel) .md else .none));
        if (!sizes.narrow) {
            var search_tree = elements.open(ctx);
            const search_row = try search_tree.begin_free(ctx, div().at(@src()).w(.grow)
                .px(if (pixel) .none else .sm).pt(if (pixel) .none else .sm)
                .pb(if (pixel) .toolbar_pad else .sm));
            try window.search_field(ctx, palette, sizes, page_input_focused, popup_open);
            search_row.end(ctx);
        }
        if (searching and !sizes.narrow) {
            const inner = if (pixel) sizes.rail - 2 * ctx.metrics.gap(.md) else sizes.rail;
            clipped = try window.results(ctx, palette, sizes, inner);
        } else try window.pages(ctx, sizes);
        nav.end(ctx);
        var content_tree = elements.open(ctx);
        const reading = try content_tree.begin_free(ctx, div().at(@src()).flex_col()
            .tag("settings_content").w(.grow).h(.grow));
        defer reading.end(ctx);
        // A clipped hit discloses its full label in the reading area, without another popup.
        if (clipped) |at| try disclosure(ctx, palette, at);
        if (searching and sizes.narrow) {
            const width = sizes.panel.width - sizes.rail;
            if (try window.results(ctx, palette, sizes, width)) |at| {
                try disclosure(ctx, palette, at);
            }
            return null;
        }
        const restored = window.restore_next(palette);
        const chosen = try window.content(
            gpa,
            ctx,
            palette,
            status,
            sizes,
            chat_rich_blocks,
            shadows,
            motion,
            status_format,
            spacing,
            fonts,
            ui_font,
            code_font,
            themes,
            profiles,
            worker_opts,
            sandbox_view,
            code_checks,
            storage_page,
            install_skills,
            pulls,
            client_settings,
            contrast,
            hidden_projects,
            hidden_status,
            auto_skills,
            auto_skills_project,
            toasts,
            main_session,
        );
        if (!window.shown or window.schema_page != .github) pulls.draft.clear();
        return restored orelse chosen;
    }

    /// "Settings > PAGE", then Default size, Restore defaults and Close.
    fn title_bar(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        client_settings: *SettingsPages.ClientSettings,
        sizes: Sizes,
        editing: bool,
        dirty: bool,
    ) Error!bool {
        const md = ctx.metrics.gap(.md);
        const lead_inset = if (!ctx.metrics.side_panel_fits())
            @max(md, ctx.title_inset)
        else
            md;
        var bar: TitleBar = .{
            .window = window,
            .sizes = sizes,
            .lead_inset = lead_inset,
            .default_size_shown = ctx.metrics.unit == .pixel and
                !editing and !window.confirm and is_custom_size(client_settings),
            .restore_shown = window.schema_page != null and !editing and !window.confirm,
            .restore_disabled = window.restoring != null or !dirty,
        };
        try elements.mount(ctx, TitleBar, &bar, TitleBar.render);
        if (bar.pressed == .default_size) {
            client_settings.settings_w = MODAL_DEFAULT_W;
            client_settings.settings_h = MODAL_DEFAULT_H;
            ctx.refresh(@src());
        }
        if (bar.pressed == .close) window.close(ctx, palette);
        return bar.pressed == .restore;
    }

    /// Under the title bar after Restore defaults: what will change, then Cancel and Restore.
    /// True when Restore fired.
    fn restore_confirm(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        local: LocalDiffs,
        main_session: bool,
    ) Error!bool {
        var buffer: [RESTORE_TEXT_BYTES_MAX]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const page = window.schema_page orelse .general;
        restore_text(&writer, palette, page, local, main_session) catch |err| switch (err) {
            // A list longer than the buffer shows its start.
            error.WriteFailed => {},
        };
        var tree = elements.open(ctx);
        var column = try tree.begin(ctx, div().at(@src()).flex_col().w(.grow).px(.lg).pb(.sm));
        defer column.end(ctx);
        const row = try column.begin(ctx, div().tag("settings_confirm").w(.grow).pl(.md)
            .pr(.sm).py(.sm).gap(.md).items_center().bg(.selection).rounded(.card)
            .child(div().flex_col().w(.grow).child(elements.text(writer.buffered()))));
        tree.close();
        defer row.end(ctx);
        // src/i18n/i18n.odin:790 (cancel_btn), :2414 (set_restore_ok)
        if (try ymui.Button.wide(ctx, @src(), "Cancel", .{ .tag = "restore_cancel" })) {
            window.confirm = false;
            ctx.refresh(@src());
        }
        const restore = try ymui.Button.wide(ctx, @src(), "Restore", .{ .tag = "restore_ok" });
        if (restore) {
            window.confirm = false;
            ctx.refresh(@src());
        }
        return restore;
    }

    /// The reset of the next dirty row of the page while Restore defaults is at work; one write
    /// per frame.
    fn restore_next(window: *Window, palette: *const Palette) ?Action {
        const first = window.restoring orelse return null;
        const page = window.schema_page orelse {
            window.restoring = null;
            return null;
        };
        const schema = &palette.schema;
        var row: u8 = first;
        while (row < schema.len) : (row += 1) {
            if (palette.catalog.page_of(.{ .row = row }) != page) continue;
            const entry = &schema.entries[row];
            if (!entry.dirty()) continue;
            window.restoring = row + 1;
            return .{ .chosen = .{ .reset = .{ .entry = row, .scope = reset_scope(entry) } } };
        }
        window.restoring = null;
        return null;
    }

    /// The query field: a text input with its edit menu. Escape, the arrows and Enter act on
    /// the results; `/` gives it the focus.
    fn search_field(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        sizes: Sizes,
        page_input_focused: bool,
        popup_open: bool,
    ) Error!void {
        // The input's id from the last frame: its keys come before the input sees them.
        const id = window.field_menu.field;
        for (ctx.frame_events()) |*event| {
            if (event.handled or !window.shown) continue;
            switch (event.data) {
                .key => |key| {
                    if (shortcut(key)) {
                        window.close(ctx, palette);
                        ctx.handle(event, @src());
                        continue;
                    }
                    if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                    const focused = id != .none and ctx.focus == id;
                    switch (key.code) {
                        // An open list or color picker takes its own Escape.
                        .escape => if (popup_open) {
                            continue;
                        } else if (window.confirm) {
                            window.confirm = false;
                        } else if (focused and window.len > 0) {
                            window.search_undo.clear();
                            window.len = 0;
                            window.cursor = 0;
                        } else if (focused) {
                            ctx.focus = .none;
                        } else if (window.schema_page == .providers and
                            palette.providers.escape())
                        {
                            // A provider's form goes back to the list first.
                            ctx.refresh(@src());
                        } else window.close(ctx, palette),
                        .codepoint => {
                            if (focused or page_input_focused) continue;
                            if (key.codepoint != '/' or id == .none) continue;
                            ctx.focus_from_keyboard(id, @src());
                        },
                        .up, .down, .enter => if (focused) {
                            if (window.len > 0) window.result_key(ctx, palette, key.code);
                        } else continue,
                        else => continue,
                    }
                },
                else => continue,
            }
            ctx.handle(event, @src());
            ctx.refresh(@src());
        }
        try window.search_box(ctx, sizes, id != .none and ctx.focus == id);
    }

    fn search_box(window: *Window, ctx: *Context, sizes: Sizes, focused: bool) Error!void {
        const pixels = ctx.metrics.unit == .pixel;
        const scale = ctx.metrics.line / 20;
        var tree = elements.open(ctx);
        const box = div().tag("settings_search").w(.grow)
            .h(.{ .fixed = if (pixels) 32 * scale else sizes.row }).items_center()
            .px(if (pixels) .md else .sm).gap(if (pixels) .xs else .none)
            .bg(if (pixels) ctx.options.theme.title_fill else .surface).border(.thin)
            .border_color(if (focused) .border_focus else .border).overflow_x_hidden()
            .rounded(if (pixels) .group else .inner);
        if (pixels) {
            const icon: ymui.command.Icon = .search;
            _ = box.overlay_border().child(div().w(.{ .fixed = 14 * scale }).items_center()
                .child(elements.text(icon.glyph()).tag("settings_search_icon").icon(icon)
                .icon_size(.small).text_color(.muted).whitespace_nowrap()));
        }
        const row = try tree.begin_free(ctx, box);
        defer row.end(ctx);
        var buffer: ymui.text_input.TextBuffer = .{ .bytes = &window.bytes, .len = window.len };
        const padding: f32 = @floatFromInt(ctx.metrics.space(.toolbar_pad));
        const line = ctx.label_size(.{ .role = .ui }, " ").height;
        const typed = try window.field_menu.draw(ctx, @src(), ymui.Input.new(.none).value(&buffer)
            .tag("settings_search_input")
            .undo(&window.search_undo)
            .label("Search settings")
            .placeholder("Search settings")
            .placeholder_focused(pixels)
            .embedded(true)
            .embedded_padding(if (pixels) .toolbar_pad else .none)
            .height(if (pixels) .{ .fixed = line + 2 * padding } else .grow), false);
        window.len = buffer.len;
        if (typed.changed) {
            window.cursor = 0;
            ctx.refresh(@src());
        }
        if (pixels and !typed.focused and window.len == 0) {
            _ = try ymui.label(ctx, @src(), "/", .{
                .tag = "settings_search_hint",
                .color = .faint_text,
                .wrap = .none,
            });
        }
    }

    fn result_key(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        key: ymui.event.KeyCode,
    ) void {
        var buffer: [index.COUNT_MAX]u32 = undefined;
        const hits = palette.catalog.search(&palette.schema, window.bytes[0..window.len], &buffer);
        if (hits.len == 0) return;
        const last: u32 = @intCast(hits.len - 1);
        window.cursor = @min(last, window.cursor);
        switch (key) {
            .up => window.cursor -|= 1,
            .down => window.cursor = @min(last, window.cursor + 1),
            .enter => window.pick(ctx, &palette.catalog, hits[window.cursor]),
            else => unreachable,
        }
    }

    fn pages(window: *Window, ctx: *Context, sizes: Sizes) Error!void {
        const NavLine = union(enum) { group: index.Group, page: ?Page };
        const capacity = std.enums.values(Page).len + std.enums.values(index.Group).len + 1;
        var storage: [capacity]NavLine = undefined;
        var lines: std.ArrayList(NavLine) = .initBuffer(&storage);
        var previous: index.Group = .preferences;
        var selected: u32 = 0;
        for (std.enums.values(Page)) |page| {
            if (!sizes.narrow and previous != page.group()) {
                lines.appendAssumeCapacity(.{ .group = page.group() });
            }
            previous = page.group();
            if (page == window.schema_page) selected = @intCast(lines.items.len);
            lines.appendAssumeCapacity(.{ .page = page });
        }
        if (window.schema_page == null) selected = @intCast(lines.items.len);
        lines.appendAssumeCapacity(.{ .page = null });
        // The nav's padding, and the search row at its top when wide; `Sizes.rows` counts the
        // narrow one.
        const m = &ctx.metrics;
        const reserve = if (m.unit == .pixel)
            m.gap(.sm) + m.gap(.md) + if (sizes.narrow) 0 else sizes.row + m.gap(.toolbar_pad)
        else if (sizes.narrow) 0 else sizes.row + 2 * m.gap(.sm);
        const list = try ymui.scroll.scroll_list_begin(ctx, @src(), @intCast(lines.items.len), .{
            .rows = sizes.rows(reserve, sizes.nav_row + sizes.nav_gap),
            .row_height = sizes.nav_row,
            .gap = .menu_row_gap,
            .reveal = selected,
        });
        defer ymui.scroll.scroll_list_end(ctx);
        for (lines.items[list.first..list.end]) |line| {
            if (line == .group) {
                // The heading starts where a page's icon starts.
                var tree = elements.open(ctx);
                defer tree.close();
                const row = div().key(@backingInt(line.group)).w(.grow)
                    .h(.{ .fixed = sizes.nav_row }).items_end()
                    .px(if (m.unit == .pixel) .md else .sm);
                if (line.group.heading()) |heading| _ = row.child(elements.text(heading)
                    .text_role(.small).text_color(.muted).whitespace_nowrap());
                try tree.lower(ctx, row);
                continue;
            }
            var row: NavRow = .{
                .page = line.page,
                .selected = window.schema_page == line.page,
                .narrow = sizes.narrow,
                .height = sizes.nav_row,
            };
            try elements.mount(ctx, NavRow, &row, NavRow.render);
            if (row.clicked) window.open_nav(ctx, line.page);
        }
    }

    fn open_nav(window: *Window, ctx: *Context, page: ?Page) void {
        window.schema_page = page;
        window.anchor = null;
        window.restoring = null;
        window.confirm = false;
        ctx.refresh(@src());
    }

    fn results(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        sizes: Sizes,
        width: f32,
    ) Error!?u32 {
        var buffer: [index.COUNT_MAX]u32 = undefined;
        const catalog = &palette.catalog;
        const hits = catalog.search(&palette.schema, window.bytes[0..window.len], &buffer);
        if (hits.len == 0) {
            _ = try ymui.label(ctx, @src(), "No settings found", .{ .tag = "settings_no_hits" });
            return null;
        }
        const row_height = sizes.row + ctx.metrics.line;
        const rows = sizes.rows(if (sizes.narrow) row_height else 0, row_height);
        const list = try ymui.scroll.scroll_list_begin(ctx, @src(), @intCast(hits.len), .{
            .tag = "settings_hits",
            .rows = rows,
            .row_height = row_height,
            .gap = .menu_row_gap,
            .reveal = window.cursor,
        });
        defer ymui.scroll.scroll_list_end(ctx);
        var clipped: ?u32 = null;
        const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
        for (hits[list.first..list.end], list.first..) |at, ordinal| {
            const selected = window.cursor == ordinal;
            const item = catalog.items[at];
            const title = catalog.title(&palette.schema, item);
            const id = try ctx.make_id(@src(), .{ .number = at });
            const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab_index = 1 });
            try ymui.element.box_open(ctx, id, .{
                .direction = .column,
                .width = .grow,
                .height = .{ .fixed = row_height },
                .tag = if (selected) "settings_hit_selected" else "settings_hit",
                .semantic = .list_item,
                .clip_x = true,
                .padding_x = .md,
                .align_y = .center,
                .fill = look(hit, selected),
                .radius = if (ctx.metrics.unit == .pixel) .round else .none,
            });
            _ = try ymui.label(ctx, @src(), title, .{ .wrap = .none });
            _ = try ymui.label(ctx, @src(), catalog.page_of(item).title(), .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            ymui.box_end(ctx);
            if (hit.hovered and ctx.text_size(.ui, title).width > width - inset * 2) clipped = at;
            if (hit.fired()) window.pick(ctx, catalog, at);
        }
        return clipped;
    }

    fn content(
        window: *Window,
        gpa: std.mem.Allocator,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        sizes: Sizes,
        chat_rich_blocks: *bool,
        shadows: *bool,
        motion: *Motion,
        status_format: *StatusFormat,
        spacing: *Spacing,
        fonts: *FontSettings,
        ui_font: *i32,
        code_font: *i32,
        themes: *WindowThemes,
        profiles: *WorkerProfiles,
        worker_opts: *WorkerProfiles.PageOptions,
        sandbox_view: *const SandboxView,
        code_checks: *CodeChecks,
        storage_page: *StoragePage,
        install_skills: *@import("InstallSkills.zig"),
        pulls: *@import("PullRequests.zig"),
        client_settings: *SettingsPages.ClientSettings,
        contrast: *i32,
        hidden_projects: *state_file.StringList,
        hidden_status: *state_file.StringList,
        auto_skills: *state_file.StringList,
        auto_skills_project: *std.array_hash_map.String(state_file.StringList),
        toasts: *const toasts_file.Toasts,
        main_session: bool,
    ) Error!?Action {
        const page = window.schema_page orelse {
            window.reveal = 0;
            _ = try PageColumn.new()
                .tag("settings_rows")
                .content_tag("settings_column")
                .max_width(CONTENT_WIDTH_MAX)
                .align_x(.start)
                .begin(ctx, @src());
            defer PageColumn.end(ctx);
            // With no path from the arguments, the row shows the executable path that
            // `set_executable` kept (already shortened).
            var about = window.about;
            if (about.exe_path.len == 0) about.exe_path = window.about_exe();
            const reveal_clicked = try settings_about.draw_full(ctx, about, &window.about_grammars);
            if (reveal_clicked) window.reveal_state = true;
            return null;
        };
        const reveal: ?ymui.Id = if (window.reveal > 0 and window.anchor_id != .none)
            window.anchor_id
        else
            null;
        if (window.reveal > 0) {
            window.reveal -= 1;
            ctx.refresh(@src());
        }
        _ = try PageColumn.new()
            .key(.{ .number = @backingInt(page) })
            .tag("settings_rows")
            .content_tag("settings_column")
            .max_width(CONTENT_WIDTH_MAX)
            .align_x(.start)
            .reveal(reveal)
            .begin(ctx, @src());
        defer PageColumn.end(ctx);
        ctx.tab_group_begin(2, false);
        defer ctx.tab_group_end();
        const pixel = ctx.metrics.unit == .pixel;
        if (page == .appearance and pixel) {
            try SectionHeader.new("Display").show(ctx, @src());
            try SettingsPages.draw_appearance_scale(ctx, client_settings, contrast);
            try rich_blocks_row(ctx, chat_rich_blocks);
            try shadows_row(ctx, shadows);
            try reduce_motion_row(ctx, motion);
            const action = if (main_session)
                try window.schema_rows(ctx, palette, status, page)
            else
                null;
            try @import("settings_themes.zig").draw(
                ctx,
                themes,
                status.theme(),
            );
            try @import("spacing_settings.zig").draw(ctx, spacing, fonts, ui_font, code_font);
            try SectionHeader.new("Layout").show(ctx, @src());
            try SettingsPages.draw_appearance_layout(ctx, client_settings);
            return action;
        }
        if (page == .voice and pixel) {
            try SettingsPages.draw_voice(ctx, client_settings);
            return null;
        }
        if (page == .chat and pixel) {
            try SettingsPages.draw_chat(ctx, client_settings);
            if (main_session and page_has_schema_rows(palette, page)) {
                return window.schema_rows(ctx, palette, status, page);
            }
            return null;
        }
        if (page == .projects and pixel) {
            window.ensure_project_thinking_root(worker_opts.project_root, ctx.now_ms);
            const project_name = if (worker_opts.project_root.len > 0)
                std.fs.path.basename(worker_opts.project_root)
            else
                "project";
            switch (try thinking_levels.draw_project_row(
                ctx,
                &window.thinking_project,
                project_name,
                window.general_thinking_of(palette, main_session),
            )) {
                .none => {},
                .reset, .set => ctx.refresh(@src()),
            }
            const action = if (main_session and page_has_schema_rows(palette, page))
                try window.schema_rows(ctx, palette, status, page)
            else
                null;
            try SettingsPages.draw_projects(ctx, gpa, client_settings, hidden_projects);
            return action;
        }
        if (page == .status_bar and pixel) {
            try status_format.draw(ctx);
            try SettingsPages.draw_status_hidden(ctx, gpa, hidden_status);
            return null;
        }
        if (page == .storage and pixel) {
            try storage_page.draw(ctx);
            return null;
        }
        if (page == .skills and pixel) {
            var skill_names: [256][]const u8 = undefined;
            var skill_count: usize = 0;
            for (palette.entries.items) |entry| {
                if (entry.kind != .skill or skill_count == skill_names.len) continue;
                skill_names[skill_count] = palette.text(entry.name);
                skill_count += 1;
            }
            try SettingsPages.draw_auto_skills(
                ctx,
                gpa,
                client_settings,
                worker_opts.project_root,
                skill_names[0..skill_count],
                auto_skills,
                auto_skills_project,
            );
            if (install_skills.available) try install_skills.draw(gpa, ctx);
            return null;
        }
        if (page == .advanced and pixel) {
            const action = if (main_session and page_has_schema_rows(palette, page))
                try window.schema_rows(ctx, palette, status, page)
            else
                null;
            try SettingsPages.draw_advanced_local(ctx, client_settings, toasts);
            return action;
        }
        if (page == .workers and pixel) {
            window.ensure_project_thinking_root(worker_opts.project_root, ctx.now_ms);
            worker_opts.general_thinking = window.general_thinking_of(palette, main_session);
            worker_opts.project_thinking = &window.thinking_project;
            const action = if (main_session)
                try window.schema_rows(ctx, palette, status, page)
            else
                null;
            try profiles.draw(ctx, worker_opts, palette, status);
            return action;
        }
        if (page == .github) {
            try @import("settings_github.zig").draw(pulls, ctx);
            return null;
        }
        // The host answers the Providers page with no session (`x-ymir/providers/list`).
        if (page == .providers) {
            return try @import("settings_providers.zig").draw(ctx, palette, status);
        }
        // The host answers the Plugins page with no session (`x-ymir/plugin/inspect`).
        if (page == .plugins) {
            try settings_plugins.draw(ctx, &window.plugins);
            return null;
        }
        if (page == .keyboard) {
            try @import("settings_keyboard.zig").draw(ctx);
            return null;
        }
        if (page == .code_checks) {
            try code_checks.draw(ctx, gpa);
            return null;
        }
        if (!main_session) {
            if (page == .general and pixel) {
                try SettingsPages.draw_general(ctx, client_settings);
                try window.draw_general_thinking(ctx, sizes.narrow);
            } else if (page == .security and pixel) {
                try SettingsPages.draw_security_local(ctx, client_settings);
            }
            const note = switch (page) {
                // src/i18n/i18n.odin:2050
                .models => MODELS_NO_LIST,
                .chat, .keyboard, .voice => EMPTY_PAGE,
                else => "Open a main session to change its settings",
            };
            _ = try ymui.label(ctx, @src(), note, .{
                .tag = "settings_session_note",
                .color = .muted,
            });
            if (page == .advanced) {
                try toasts_file.draw_recent_errors(toasts, ctx);
            }
            return null;
        }
        const result = switch (page) {
            .general => blk: {
                const schema_action = try window.schema_rows(ctx, palette, status, page);
                if (pixel) {
                    try SettingsPages.draw_general(ctx, client_settings);
                    // The host's thinking row above is the General row when the schema has it.
                    if (palette.schema.find("thinking") == null) {
                        try window.draw_general_thinking(ctx, sizes.narrow);
                    }
                }
                break :blk schema_action;
            },
            .providers => try @import("settings_providers.zig").draw(ctx, palette, status),
            .context => if (palette.schema.context) |settings|
                try window.context_rows(ctx, settings)
            else
                try window.schema_rows(ctx, palette, status, page),
            .security => blk: {
                const schema_action = try window.schema_rows(ctx, palette, status, page);
                if (pixel) try SettingsPages.draw_security_local(ctx, client_settings);
                const sandbox_action: ?Action = if (pixel)
                    if (try sandbox_view.draw(
                        ctx,
                        worker_opts.project_root.len > 0 or main_session,
                        main_session,
                    )) |edit| .{ .chosen = .{ .sandbox = edit } } else null
                else
                    null;
                break :blk schema_action orelse sandbox_action;
            },
            .models => blk: {
                // src/gui/app_settings_models.odin:27: no listed model, a warning note first.
                if (!has_models(palette)) {
                    try controls.note(ctx, @src(), MODELS_NO_LIST, .{
                        .tag = "models_no_list",
                        .color = .warning,
                    });
                }
                break :blk try window.schema_rows_with_dir(ctx, palette, status, page, .{
                    .project_dir = worker_opts.project_root,
                    .client = client_settings,
                    .prices = ctx.metrics.unit == .pixel,
                });
            },
            else => try window.schema_rows(ctx, palette, status, page),
        };
        if (page == .advanced) try @import("toasts.zig").draw_recent_errors(toasts, ctx);
        return result;
    }

    fn rich_blocks_row(ctx: *Context, enabled: *bool) Error!void {
        const row = try SettingsRow.new("Rich blocks in chat")
            .description("Show charts, plots and tables instead of their source text.")
            .dirty(!enabled.*)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) enabled.* = true;
        _ = try ymui.Toggle.draw(ctx, @src(), "", enabled, .{ .tag = "chat_rich_blocks" });
    }

    fn shadows_row(ctx: *Context, enabled: *bool) Error!void {
        const row = try SettingsRow.new("Shadows")
            .description("Show drop shadows under menus, popups, tab bars and cards.")
            .dirty(!enabled.*)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) enabled.* = true;
        _ = try ymui.Toggle.draw(ctx, @src(), "", enabled, .{ .tag = "shadows" });
    }

    fn reduce_motion_row(ctx: *Context, motion: *Motion) Error!void {
        const row = try SettingsRow.new("Reduce motion")
            .description("No shimmer on running work, no pulsing dots, " ++
                "jumps instead of animated scrolls. Starts as macOS's Reduce motion")
            .dirty(motion.enabled != motion.system_default)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) motion.enabled = motion.system_default;
        _ = try ymui.Toggle.draw(ctx, @src(), "", &motion.enabled, .{ .tag = "reduce_motion" });
        // The title and description also activate the switch. Its own control and the reset
        // take presses first. Only the switch is a tab stop.
        if (ctx.target_of(row.id)) |target| {
            if (ymui.element.clicked(ctx, @src(), target)) motion.enabled = !motion.enabled;
        }
    }

    fn context_rows(
        window: *Window,
        ctx: *Context,
        settings: schema_file.ContextSettings,
    ) Error!?Action {
        try SectionHeader.new("Context summary").show(ctx, @src());
        const at = try window.context_limit(ctx, .at, settings.at);
        const keep = try window.context_limit(ctx, .keep, settings.keep);
        return at orelse keep;
    }

    fn context_limit(
        _: *Window,
        ctx: *Context,
        limit: schema_file.ContextLimit,
        tokens: ?i64,
    ) Error!?Action {
        const labels: []const []const u8 = switch (limit) {
            .at => &.{ "≤ 180K (default)", "100K", "150K", "200K", "300K", "500K", "800K" },
            .keep => &.{ "15K (default)", "30K", "60K", "100K" },
        };
        const steps: []const ?i64 = switch (limit) {
            .at => &.{ null, 100_000, 150_000, 200_000, 300_000, 500_000, 800_000 },
            .keep => &.{ null, 30_000, 60_000, 100_000 },
        };
        var selected: ?u32 = null;
        for (steps, 0..) |step, at| {
            if (step == tokens) selected = @intCast(at);
        }
        var buffer: [24]u8 = undefined;
        const shown = if (tokens) |size|
            std.mem.print(&buffer, "{d}K", .{@divTrunc(size, 1000)}) catch unreachable
        else switch (limit) {
            .at => "≤ 180K",
            .keep => "15K",
        };
        const key = switch (limit) {
            .at => "ctx_at",
            .keep => "ctx_keep",
        };
        const row = try SettingsRow.new(switch (limit) {
            .at => "Summarize at",
            .keep => "Keep",
        })
            .key(.{ .number = @backingInt(limit) })
            .tag("settings_row")
            // src/i18n/i18n.odin:1955 (ctx_at_note) and :1958 (ctx_keep_note)
            .description(switch (limit) {
                .at => "Context size where the model writes one summary of the older steps. " ++
                    "The default is the model's window less 15% (at least 16K), as in " ++
                    "opencode, but at most 180K; a set value may go up to that window limit. " ++
                    "Agents and workers read it at their next request",
                .keep => "Tokens of the newest steps that stay as they are after a summary " ++
                    "(opencode: 15K). Agents and workers read it at their next request",
            })
            .dirty(tokens != null)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var chosen_idx: u32 = selected orelse std.math.maxInt(u32);
        const picked = try ymui.components.Select.new(&chosen_idx, labels)
            .tag(key)
            .value_label(shown)
            .tab_navigates(true)
            .show(ctx, @src());
        const value = if (row.reset)
            null
        else if (picked.changed and chosen_idx < steps.len)
            steps[chosen_idx]
        else
            return null;
        if (value == tokens) return null;
        return .{ .chosen = .{ .context = .{ .limit = limit, .value = value } } };
    }

    /// The sections and rows of the schema on `page`, or a line that says there are none.
    fn schema_rows(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        page: Page,
    ) Error!?Action {
        return window.schema_rows_with_dir(ctx, palette, status, page, .{});
    }

    fn schema_rows_with_dir(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        page: Page,
        models: ModelsPage,
    ) Error!?Action {
        const catalog = &palette.catalog;
        var chosen: ?Action = null;
        var shown = false;
        var prices_drawn = false;
        for (catalog.items[0..catalog.count], 0..) |item, ordinal| {
            if (item == .page or catalog.page_of(item) != page) continue;
            shown = true;
            const at: u32 = @intCast(ordinal);
            const item_title = catalog.title(&palette.schema, item);
            const anchored = window.anchor == at or window.is_flashing(item_title, ctx.now_ms);
            switch (item) {
                .page => unreachable,
                .section => try SectionHeader.new(item_title)
                    .key(.{ .number = at })
                    .tag(if (anchored) "settings_anchor" else "settings_section")
                    .show(ctx, @src()),
                .row => |row| {
                    if (sandbox_row_hidden(palette, row)) continue;
                    const action = try window.schema_row_with_dir(
                        ctx,
                        palette,
                        status,
                        row,
                        anchored,
                        models,
                    );
                    if (chosen == null) chosen = action;
                    switch (catalog.field_of(row)) {
                        .search => try window.fff.draw(ctx),
                        // src/gui/app_settings_models.odin:80: the prices after the fallback.
                        .fallback => if (models.prices) {
                            _ = try window.prices.draw_settings(ctx);
                            prices_drawn = true;
                        },
                        .mode => if (mode_description(&palette.schema.entries[row])) |text| {
                            // src/gui/app_settings.odin:537: the mode's description under it.
                            try controls.note(ctx, @src(), text, .{ .gap_bottom = 16 });
                        },
                        .tools_mode => if (palette.model_tools.ready) {
                            const tools = try window.model_tools_rows(ctx, palette, status);
                            if (chosen == null) chosen = tools;
                        },
                        else => {},
                    }
                },
            }
        }
        if (models.prices and !prices_drawn) _ = try window.prices.draw_settings(ctx);
        if (!shown and !(page == .workers and ctx.metrics.unit == .pixel)) {
            // The reference's section of the page, with no rows under it until the server has keys.
            const heading: ?[]const u8 = switch (page) {
                .context => "Context summary",
                else => null,
            };
            if (heading) |text| try SectionHeader.new(text).show(ctx, @src());
            _ = try ymui.label(ctx, @src(), EMPTY_PAGE, .{
                .tag = "settings_empty",
                .color = .muted,
            });
        }
        return chosen;
    }

    /// A card row of the schema entry at `row`: its control fits the entry's kind.
    fn schema_row_with_dir(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        row: u8,
        anchored: bool,
        models: ModelsPage,
    ) Error!?Action {
        const entry = &palette.schema.entries[row];
        const field = palette.catalog.field_of(row);
        if (field == .model) return window.model_rows(ctx, palette, row, anchored, models);
        const lit = window.anchor_lit(ctx, anchored);
        var desc_buf: [256]u8 = undefined;
        const description = if (field == .tools_mode and window.tools_env != null)
            std.mem.print(&desc_buf, "{s}. YMIR_TOOLS={s} in ymir's environment overrides these", .{
                field.description(),
                @tagName(window.tools_env.?),
            }) catch field.description()
        else
            field.description();
        const line = try SettingsRow.new(palette.catalog.title(&palette.schema, .{ .row = row }))
            .key(.{ .number = row })
            .tag("settings_row")
            .description(description)
            .dirty(if (field == .tools_mode and palette.model_tools.ready)
                palette.model_tools.has_default
            else
                entry.dirty())
            .lit(lit)
            .title_tag(if (anchored) "settings_anchor" else "")
            // The thinking select is wide: a narrow window puts it below the title, as
            // `draw_general_thinking` does.
            .control_below(field == .thinking and !ctx.metrics.side_panel_fits())
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (anchored) window.anchor_id = line.id;
        const picked = switch (field) {
            .model, .fallback, .review_model => try window.model_select(ctx, palette, row, .{}),
            .thinking => try window.thinking_choice(ctx, entry, row),
            .tools_mode => if (palette.model_tools.supported) blk: {
                const tools = &palette.model_tools;
                if (!tools.ready) {
                    _ = try ymui.label(ctx, @src(), "Global tools settings unavailable", .{
                        .color = .muted,
                    });
                    break :blk null;
                }
                if (line.reset) return tools_choice(.{ .default = null });
                var mode: u32 = @backingInt(tools.default);
                if (!try ymui.Segmented.new(&mode, &.{ "All tools", "Codemode only" })
                    .tag("tools_mode")
                    .accessible_label("Tools")
                    .show(ctx, @src())) break :blk null;
                break :blk tools_choice(.{ .default = @fromBackingInt(@as(u8, @intCast(mode))) });
            } else try window.value_control(ctx, palette, status, row),
            else => try window.value_control(ctx, palette, status, row),
        };
        if (line.reset) {
            return .{ .chosen = .{ .reset = .{ .entry = row, .scope = reset_scope(entry) } } };
        }
        return picked;
    }

    /// The General row of the thinking level: "adaptive (default)" while unset, and adaptive
    /// unsets it (reference: src/gui/app_thinking_levels.odin:112-124).
    fn thinking_choice(_: *Window, ctx: *Context, entry: *const Entry, row: u8) Error!?Action {
        const current = entry.value() orelse "";
        const normalized = if (thinking_levels.Level.parse(current)) |level|
            level.name()
        else
            current;
        const picked = try thinking_levels.thinking_select(
            ctx,
            entry.key(),
            "",
            normalized,
        ) orelse return null;
        if (thinking_levels.Level.parse(picked) == .adaptive) {
            return .{ .chosen = .{ .reset = .{ .entry = row, .scope = reset_scope(entry) } } };
        }
        const values = status_file.SETTINGS[entry.known].values;
        const at = value_index(values, picked) orelse return null;
        return .{ .chosen = .{ .setting = .{ .setting = entry.known, .value = @intCast(at) } } };
    }

    /// General's thinking value: in a main session the host's `thinking` setting, which the
    /// General row writes; else the value this window keeps.
    fn general_thinking_of(
        window: *const Window,
        palette: *const Palette,
        main_session: bool,
    ) []const u8 {
        if (!main_session) return window.general_thinking();
        const row = palette.schema.find("thinking") orelse return window.general_thinking();
        return palette.schema.entries[row].value() orelse "";
    }

    fn tools_choice(edit: model_tools.Edit) Action {
        return .{ .chosen = .{ .model_tools = edit } };
    }

    fn model_tools_rows(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        status: *const Status,
    ) Error!?Action {
        const tools = &palette.model_tools;
        var storage: [model_tools.ROWS_MAX + 3][]const u8 = undefined;
        var names: std.ArrayList([]const u8) = .initBuffer(&storage);
        for ([_][]const u8{ status.model(), "model", "fallback" }, 0..) |entry, at| {
            const name = if (at == 0) entry else if (palette.schema.find(entry)) |row|
                palette.schema.entries[row].value() orelse ""
            else
                "";
            if (model_tools.Model.parse(name) == null) continue;
            if (!tools_name_shown(names.items, name)) names.appendAssumeCapacity(name);
        }
        for (tools.models[0..tools.count]) |*model| {
            if (tools_name_shown(names.items, model.name())) continue;
            names.appendAssumeCapacity(model.name());
        }
        for (names.items) |name| {
            if (try model_tools_row(ctx, palette, name)) |action| return action;
        }
        if (tools.limited) {
            _ = try ymui.label(ctx, @src(), "More model modes are saved than fit on this page.", .{
                .color = .muted,
            });
        }
        return window.add_model_tools(ctx, palette, names.items);
    }

    fn tools_name_shown(names: []const []const u8, name: []const u8) bool {
        for (names) |shown| if (std.mem.eql(u8, shown, name)) return true;
        return false;
    }

    fn model_tools_row(ctx: *Context, palette: *const Palette, name: []const u8) Error!?Action {
        const tools = &palette.model_tools;
        const own = tools.mode(name);
        var label: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
        var title: [MODEL_LABEL_BYTES_MAX + "Tools for ".len]u8 = undefined;
        const shown = model_label(&label, name, catalog_name(palette, name));
        const row_title = std.mem.print(&title, "Tools for {s}", .{shown}) catch unreachable;
        const line = try SettingsRow.new(row_title)
            .key(.{ .text = name })
            .dirty(own != null)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        const inherited = switch (tools.default) {
            .all => "Default · All",
            .codemode => "Default · Codemode",
        };
        var picked: u32 = if (own) |mode| 1 + @as(u32, @backingInt(mode)) else 0;
        const labels: []const []const u8 = &.{ inherited, "All", "Codemode" };
        const changed = try ymui.Segmented.new(&picked, labels)
            .tag("model_tools_mode")
            .accessible_label(shown)
            .show(ctx, @src());
        if (!line.reset and !changed) return null;
        const mode: ?model_tools.Mode = if (line.reset or picked == 0)
            null
        else
            @fromBackingInt(@as(u8, @intCast(picked - 1)));
        const target = model_tools.Model.parse(name).?;
        return tools_choice(.{ .model = .{ .target = target, .mode = mode } });
    }

    fn add_model_tools(
        _: *Window,
        ctx: *Context,
        palette: *const Palette,
        shown: []const []const u8,
    ) Error!?Action {
        var bytes: [MODELS_MAX][MODEL_LABEL_BYTES_MAX]u8 = undefined;
        var labels: [MODELS_MAX + 1][]const u8 = undefined;
        var models: [MODELS_MAX][]const u8 = undefined;
        labels[0] = "Pick a model";
        var count: u32 = 0;
        for (palette.entries.items) |entry| {
            if (count == MODELS_MAX) break;
            if (entry.kind != .model) continue;
            const name = palette.text(entry.name);
            if (model_tools.Model.parse(name) == null) continue;
            if (tools_name_shown(shown, name)) continue;
            if (tools_name_shown(models[0..count], name)) continue;
            labels[count + 1] = model_label(&bytes[count], name, palette.text(entry.detail));
            models[count] = name;
            count += 1;
        }
        if (count == 0) return null;
        _ = try SettingsRow.new("Tools for another model")
            .description("Adds a row for the model with the other mode")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        const items = labels[0 .. count + 1];
        var picked: u32 = 0;
        const result = try ymui.components.Select.new(&picked, items)
            .tag("model_tools_add")
            .width(controls.px(ctx, MODEL_WIDTH, 20))
            .tab_navigates(true)
            .show(ctx, @src());
        if (!result.changed or picked == 0) return null;
        return tools_choice(.{ .model = .{
            .target = model_tools.Model.parse(models[picked - 1]).?,
            .mode = if (palette.model_tools.default == .all) .codemode else .all,
        } });
    }

    fn catalog_name(palette: *const Palette, name: []const u8) []const u8 {
        for (palette.entries.items) |entry| {
            if (entry.kind != .model) continue;
            if (std.mem.eql(u8, palette.text(entry.name), name)) return palette.text(entry.detail);
        }
        return "";
    }

    /// The control of an entry by its kind: a switch, a segmented control, a select, or a
    /// field that opens the typed value's editor.
    fn value_control(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        row: u8,
    ) Error!?Action {
        const entry = &palette.schema.entries[row];
        const key = entry.key();
        switch (entry.edit) {
            .toggle => {
                const value = entry.value() orelse entry.default() orelse "false";
                var on = std.mem.eql(u8, value, "true");
                if (try ymui.Toggle.draw(ctx, @src(), "", &on, .{ .tag = key })) {
                    return .{ .chosen = .{ .toggle = .{ .entry = row, .on = on } } };
                }
                return null;
            },
            .choices => return window.choices(ctx, entry, status),
            .themes => {
                const ids = comptime std.enums.values(ymui.themes.ThemeId);
                var names: [ids.len][]const u8 = undefined;
                for (ids, &names) |id, *name| name.* = ymui.themes.preset(id).name;
                const current: u32 = @backingInt(status.theme());
                // This base also serves other clients, independently of the window themes.
                var buffer: [128]u8 = undefined;
                const caption = if (ctx.metrics.unit == .pixel)
                    std.mem.print(&buffer, "{s} (server)", .{names[current]}) catch unreachable
                else
                    names[current];
                var at: u32 = current;
                const result = try ymui.components.Select.new(&at, &names)
                    .tag(key)
                    .width(controls.px(ctx, FIELD_WIDTH, 20))
                    .value_label(caption)
                    .tab_navigates(true)
                    .show(ctx, @src());
                if (!result.changed or at >= names.len) return null;
                const chosen: palette_file.Chosen = .{
                    .setting = .{ .setting = entry.known, .value = @intCast(at) },
                };
                return .{ .chosen = chosen };
            },
            .models => return window.model_select(ctx, palette, row, .{}),
            .number, .text => {
                if (!try value_field(ctx, key, entry.value() orelse "unset")) return null;
                ctx.focus = .none;
                ctx.refresh(@src());
                return palette.edit_field(row, status);
            },
        }
    }

    /// A closed set: a switch for on and off, a segmented control for a few values, else a
    /// select.
    fn choices(
        _: *Window,
        ctx: *Context,
        entry: *const Entry,
        status: *const Status,
    ) Error!?Action {
        const values = status_file.SETTINGS[entry.known].values;
        const labels = status_file.SETTINGS[entry.known].labels orelse values;
        const known = entry.known;
        var current: ?u32 = value_index(values, entry.value());
        if (current == null) if (status.current[known]) |at| {
            current = at;
        };
        if (current == null) current = value_index(values, entry.default());
        const on_at = value_index(values, "on");
        if (values.len == 2 and on_at != null and current != null) {
            var on = current.? == on_at.?;
            if (!try ymui.Toggle.draw(ctx, @src(), "", &on, .{ .tag = entry.key() })) return null;
            const next: u8 = @intCast(if (on) on_at.? else 1 - on_at.?);
            return .{ .chosen = .{ .setting = .{ .setting = known, .value = next } } };
        }
        if (values.len <= SEGMENTED_MAX and current != null) {
            var chosen = current.?;
            if (!try ymui.Segmented.new(&chosen, labels)
                .tag(entry.key())
                .accessible_label(entry.key())
                .show(ctx, @src())) return null;
            return .{ .chosen = .{ .setting = .{ .setting = known, .value = @intCast(chosen) } } };
        }
        var at: u32 = current orelse std.math.maxInt(u32);
        const result = try ymui.components.Select.new(&at, labels)
            .tag(entry.key())
            .placeholder(entry.value() orelse "unset")
            .tab_navigates(true)
            .show(ctx, @src());
        if (!result.changed or at >= labels.len) return null;
        return .{ .chosen = .{ .setting = .{ .setting = known, .value = @intCast(at) } } };
    }

    /// What the Models page adds to its schema rows.
    const ModelsPage = struct {
        /// The project folder that names the project's model row.
        project_dir: []const u8 = "",
        /// The client's settings that hold the reopen toggle; null: no toggle.
        client: ?*SettingsPages.ClientSettings = null,
        /// Draw the prices row after the fallback row.
        prices: bool = false,
    };

    /// The rows of the `model` key, as the reference's Models page: the default model, the
    /// project's model, and the reopen row.
    /// reference: src/gui/app_settings_models.odin:19 (page_models).
    fn model_rows(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        row: u8,
        anchored: bool,
        models: ModelsPage,
    ) Error!?Action {
        const entry = &palette.schema.entries[row];
        const project = entry.layer == .project or entry.layer == .project_shared;
        var chosen: ?Action = null;
        const line = try SettingsRow.new(palette.catalog.title(&palette.schema, .{ .row = row }))
            .key(.{ .number = row })
            .tag("settings_row")
            .description(index.Field.model.description())
            .dirty(entry.dirty() and !project)
            .lit(window.anchor_lit(ctx, anchored))
            .title_tag(if (anchored) "settings_anchor" else "")
            .begin(ctx, @src());
        if (anchored) window.anchor_id = line.id;
        const default_pick = try window.model_select(ctx, palette, row, .{
            .scope = .global,
            .shown = .global,
        });
        SettingsRow.end(ctx);
        if (line.reset) {
            chosen = .{ .chosen = .{ .reset = .{ .entry = row, .scope = .global } } };
        } else chosen = default_pick;
        var title_bytes: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
        const label = project_label(models.project_dir);
        // src/gui/app_settings_models.odin:60: "Model for %s" with the project's folder name.
        const project_title = if (label.len == 0)
            PROJECT_MODEL_TITLE
        else
            std.mem.print(&title_bytes, "Model for {s}", .{label}) catch PROJECT_MODEL_TITLE;
        const own = try SettingsRow.new(project_title)
            .key(.{ .number = PROJECT_MODEL_KEY })
            .tag("settings_row")
            .description(PROJECT_MODEL_NOTE)
            .dirty(project)
            .begin(ctx, @src());
        const project_pick = try window.model_select(ctx, palette, row, .{
            .scope = .project,
            .shown = .project,
            .unset = "The default model",
            .tag = "model_project",
        });
        SettingsRow.end(ctx);
        if (own.reset) {
            chosen = .{ .chosen = .{ .reset = .{ .entry = row, .scope = .project } } };
        } else if (project_pick != null) chosen = project_pick;
        if (models.client) |client| try reopen_row(ctx, client);
        return chosen;
    }

    /// The reopen toggle: on, a session goes on with its own model; a client setting.
    /// reference: src/gui/app_settings_models.odin:69
    fn reopen_row(ctx: *Context, client: *SettingsPages.ClientSettings) Error!void {
        const reopen = try SettingsRow.new(REOPEN_TITLE)
            .key(.{ .number = REOPEN_KEY })
            .tag("settings_row")
            .description(REOPEN_NOTE)
            .dirty(client.reopen_default)
            .begin(ctx, @src());
        var reopen_own = !client.reopen_default;
        const flipped = try ymui.Toggle.draw(ctx, @src(), "", &reopen_own, .{
            .tag = "model_reopen",
        });
        SettingsRow.end(ctx);
        if (reopen.reset) {
            client.reopen_default = false;
            ctx.refresh(@src());
        } else if (flipped) {
            client.reopen_default = !reopen_own;
            ctx.refresh(@src());
        }
    }

    const ModelOptions = struct {
        /// The scope of a pick; null: the entry's.
        scope: ?wire.WriteScope = null,
        /// The first item, that resets the key; null: by the key.
        unset: ?[]const u8 = null,
        /// The value the select shows.
        shown: Shown = .in_force,
        /// The tag of the field; empty: the key.
        tag: []const u8 = "",

        const Shown = enum {
            /// The value in force, from any layer.
            in_force,
            /// The value in force when it comes from the global layer, or from an unknown one.
            global,
            /// The value in force when it comes from the project's layer.
            project,
        };
    };

    /// A select of the session's models ("NAME · provider"), with an item first that resets
    /// the key. A pick writes at once.
    fn model_select(
        _: *Window,
        ctx: *Context,
        palette: *const Palette,
        row: u8,
        options: ModelOptions,
    ) Error!?Action {
        const entry = &palette.schema.entries[row];
        const scope = options.scope orelse entry.scope;
        var bytes: [MODELS_MAX * MODEL_LABEL_BYTES_MAX]u8 = undefined;
        var labels: [MODELS_MAX + 2][]const u8 = undefined;
        var models: [MODELS_MAX + 2]?u32 = undefined;
        labels[0] = options.unset orelse unset_text(palette.catalog.field_of(row));
        models[0] = null;
        var count: u32 = 1;
        const value = switch (options.shown) {
            .in_force => entry.value(),
            .global => if (entry.layer) |layer| switch (layer) {
                .global, .default => entry.value(),
                .session, .project, .project_shared => null,
            } else entry.value(),
            .project => if (entry.layer) |layer| switch (layer) {
                .project, .project_shared => entry.value(),
                .session, .global, .default => null,
            } else null,
        };
        var current: ?u32 = if (value == null) 0 else null;
        for (palette.entries.items, 0..) |model, at| {
            if (model.kind != .model or count > MODELS_MAX) continue;
            const name = palette.text(model.name);
            const out = bytes[(count - 1) * MODEL_LABEL_BYTES_MAX ..][0..MODEL_LABEL_BYTES_MAX];
            if (value) |text| {
                if (std.mem.eql(u8, text, name)) current = count;
            }
            labels[count] = model_label(out, name, palette.text(model.detail));
            models[count] = @intCast(at);
            count += 1;
        }
        // Keep an unavailable saved model listed and selected (reference page_models.pick).
        if (current == null and value != null) {
            current = count;
            labels[count] = value.?;
            models[count] = null;
            count += 1;
        }
        var at: u32 = current orelse std.math.maxInt(u32);
        const result = try ymui.components.Select.new(&at, labels[0..count])
            .tag(if (options.tag.len > 0) options.tag else entry.key())
            .width(controls.px(ctx, MODEL_WIDTH, 20))
            .tab_navigates(true)
            .show(ctx, @src());
        if (!result.changed or at >= count) return null;
        if (at == 0) return .{ .chosen = .{ .reset = .{ .entry = row, .scope = scope } } };
        const model_idx = models[at] orelse return null;
        const model_of: palette_file.Chosen = .{
            .model_of = .{ .entry = row, .model = model_idx, .scope = scope },
        };
        return .{ .chosen = model_of };
    }

    fn anchor_lit(window: *const Window, ctx: *Context, anchored: bool) bool {
        if (!anchored) return false;
        if (window.flash_at_ms == 0) return true;
        const until = window.flash_at_ms +| controls.FLASH_MS;
        if (ctx.now_ms < until) {
            ctx.wake_at(until, @src());
            return true;
        }
        return false;
    }
};

fn has_models(palette: *const Palette) bool {
    for (palette.entries.items) |entry| {
        if (entry.kind == .model) return true;
    }
    return false;
}

fn page_has_schema_rows(palette: *const Palette, page: Page) bool {
    for (palette.catalog.items[0..palette.catalog.count]) |item| {
        if (item == .page) continue;
        if (palette.catalog.page_of(item) == page) return true;
    }
    return false;
}

/// The scope that a reset writes null at: the layer of the value in force, else the key's
/// write scope.
fn reset_scope(entry: *const Entry) wire.WriteScope {
    const layer = entry.layer orelse return entry.scope;
    return switch (layer) {
        .session => .session,
        .project, .project_shared => .project,
        .global => .global,
        .default => entry.scope,
    };
}

/// The page's client settings that differ from their defaults, in the order that the
/// confirmation names them.
const LocalDiffs = struct {
    notify: bool = false,
    ask: bool = false,
    chat_width: bool = false,
    rail_hidden: bool = false,
    ui_scale: bool = false,
    contrast: bool = false,
    theme_ui: bool = false,
    theme_code: bool = false,
    shadows: bool = false,
    motion: bool = false,
    spacing: bool = false,
    font_ui: bool = false,
    font_code: bool = false,
    ui_font: bool = false,
    code_font: bool = false,
    images_folded: bool = false,
    wrap_lines: bool = false,
    tabs_wheel_reverse: bool = false,
    worker_bar_bottom: bool = false,
    send: bool = false,
    triggers: bool = false,
    full_access_quiet: bool = false,
    full_access_highlight_s: bool = false,
    projects_last: bool = false,
    status_row: bool = false,
    workers_max: bool = false,
    workers_max_session: bool = false,
    workers_extra: bool = false,
    worker_quota: bool = false,
    workers_cleanup: bool = false,
    quit_workers: bool = false,
    prewalk: bool = false,
    no_tree_sitter: bool = false,
    grammars_auto: bool = false,
    vsync_off: bool = false,
    update_check: bool = false,

    /// The row titles of src/gui/app_settings_nav.odin:368 (settings_diffs), EN strings of
    /// src/i18n/i18n.odin. Shadows has no reference row: its own title.
    const LABELS = [_][]const u8{
        "When the agent needs you or is done",
        "Questions",
        "Layout",
        "Turn outline",
        "UI scale",
        "Contrast",
        "Interface theme",
        "Code theme",
        "Shadows",
        "Reduce motion",
        "Spacing",
        "Interface font",
        "Code font",
        "Interface font size",
        "Code font size",
        "Collapse images by default",
        "Wrap long lines",
        "Reverse wheel on tab bar",
        "Worker bar at bottom",
        "Send",
        "Triggers",
        "Highlight full access",
        "Highlight duration",
        "New projects at the end",
        "Status row",
        "Workers at once",
        "Workers at once per session",
        "Extra slots for priority work",
        "Weekly quota confirm",
        "Clean up finished workers",
        "On quit",
        "Plan on Main, edit on Worker",
        "Tree-sitter highlighting",
        "Install grammars automatically",
        "Sync to display (vsync)",
        "Check for updates",
    };

    fn any(diffs: LocalDiffs) bool {
        return !std.meta.eql(diffs, LocalDiffs{});
    }

    fn list(diffs: LocalDiffs) [LABELS.len]bool {
        return .{
            diffs.notify,                  diffs.ask,
            diffs.chat_width,              diffs.rail_hidden,
            diffs.ui_scale,                diffs.contrast,
            diffs.theme_ui,                diffs.theme_code,
            diffs.shadows,                 diffs.motion,
            diffs.spacing,                 diffs.font_ui,
            diffs.font_code,               diffs.ui_font,
            diffs.code_font,               diffs.images_folded,
            diffs.wrap_lines,              diffs.tabs_wheel_reverse,
            diffs.worker_bar_bottom,       diffs.send,
            diffs.triggers,                diffs.full_access_quiet,
            diffs.full_access_highlight_s, diffs.projects_last,
            diffs.status_row,              diffs.workers_max,
            diffs.workers_max_session,     diffs.workers_extra,
            diffs.worker_quota,            diffs.workers_cleanup,
            diffs.quit_workers,            diffs.prewalk,
            diffs.no_tree_sitter,          diffs.grammars_auto,
            diffs.vsync_off,               diffs.update_check,
        };
    }
};

const RESTORE_TEXT_BYTES_MAX = 2048;

/// "Restore the defaults of: A, B?" (src/i18n/i18n.odin:2413): the page's dirty schema rows,
/// then its client settings.
fn restore_text(
    writer: *std.Io.Writer,
    palette: *const Palette,
    page: Page,
    local: LocalDiffs,
    main_session: bool,
) std.Io.Writer.Error!void {
    try writer.writeAll("Restore the defaults of: ");
    var count: u32 = 0;
    if (main_session) {
        for (palette.schema.slice(), 0..) |*entry, row| {
            const item: Location = .{ .row = @intCast(row) };
            if (palette.catalog.page_of(item) != page or !entry.dirty()) continue;
            if (count > 0) try writer.writeAll(", ");
            try writer.writeAll(palette.catalog.title(&palette.schema, item));
            count += 1;
        }
    }
    for (local.list(), LocalDiffs.LABELS) |differs, label| {
        if (!differs) continue;
        if (count > 0) try writer.writeAll(", ");
        try writer.writeAll(label);
        count += 1;
    }
    try writer.writeAll("?");
}

/// A row of `page` holds a value that is not its default.
fn page_dirty(palette: *const Palette, page: Page) bool {
    for (palette.schema.slice(), 0..) |*entry, row| {
        if (palette.catalog.page_of(.{ .row = @intCast(row) }) != page) continue;
        if (entry.dirty()) return true;
    }
    return false;
}

/// The network and bash rows show only with the sandbox on (src/gui/app_settings.odin:544, :549).
fn sandbox_row_hidden(palette: *const Palette, row: u8) bool {
    switch (palette.catalog.field_of(row)) {
        .sandbox_net, .sandbox_bash => {},
        else => return false,
    }
    const at = palette.schema.find("sandbox") orelse return false;
    const entry = &palette.schema.entries[at];
    const values = status_file.SETTINGS[entry.known].values;
    const current = value_index(values, entry.value()) orelse
        value_index(values, entry.default()) orelse return false;
    return current == value_index(values, "off");
}

/// The description of the mode in force (src/gui/app_header.odin:73; texts:
/// src/i18n/i18n.odin:1823-1826), in the order of the mode's values.
fn mode_description(entry: *const Entry) ?[]const u8 {
    const values = status_file.SETTINGS[entry.known].values;
    const current = value_index(values, entry.value()) orelse
        value_index(values, entry.default()) orelse return null;
    const texts = [_][]const u8{
        "No edits; only read-only commands run",
        "Confirm every edit and every command that is not read-only",
        "Edit the project freely; ask for risky commands and paths outside it",
        "No questions, except the hard locks",
    };
    comptime std.debug.assert(texts.len == 4);
    if (values.len != texts.len) return null;
    return texts[current];
}

fn value_index(values: []const []const u8, value: ?[]const u8) ?u32 {
    const text = value orelse return null;
    for (values, 0..) |candidate, at| {
        if (std.mem.eql(u8, candidate, text)) return @intCast(at);
    }
    return null;
}

/// The first item of a model select: what an unset key means.
fn unset_text(field: index.Field) []const u8 {
    return switch (field) {
        .model => "Last used",
        .review_model => "The worker's provider",
        else => "None",
    };
}

/// "NAME · provider" of a model entry `provider/id` with its display name; the name alone
/// when the entry has no display name.
fn model_label(out: []u8, name: []const u8, display: []const u8) []const u8 {
    const clip = ymui.markdown.clip_utf8;
    const provider = name[0 .. std.mem.findScalar(u8, name, '/') orelse name.len];
    if (display.len == 0) return clip(name, out.len);
    return std.mem.print(out, "{s} · {s}", .{ display, provider }) catch clip(display, out.len);
}

/// A field that shows a typed value; a click, Enter or Space opens its editor.
fn value_field(ctx: *Context, tag: []const u8, value: []const u8) Error!bool {
    const id = try ctx.make_id(@src(), .none);
    const hit = try ymui.element.interact(ctx, @src(), id, .{});
    const pixel = ctx.metrics.unit == .pixel;
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .text_field,
        .accessible_label = value,
        .width = .{ .fixed = if (pixel) FIELD_WIDTH * ctx.metrics.line / 20 else 16 },
        .height = .{ .fixed = if (pixel) 28 * ctx.metrics.line / 20 else 1 },
        .align_y = .center,
        .padding_x = .sm,
        .fill = if (pixel) ctx.options.theme.title_fill else .input,
        .border = .thin,
        .border_color = if (hit.ring) .focus else if (hit.hovered) .border_focus else .border,
        .radius = .inner,
        .clip_x = true,
        .overlay_border = true,
    });
    _ = try ymui.label(ctx, @src(), value, .{ .wrap = .none });
    ymui.box_end(ctx);
    return hit.fired();
}

fn look(hit: ymui.element.Interaction, selected: bool) ymui.command.ColorToken {
    if (hit.focused and hit.ring) return .hover;
    if (selected) return .selection;
    return if (hit.hovered) .hover else .none;
}

/// A page of the nav: its icon, and its title when wide. The chosen page keeps its fill under
/// the pointer; the keyboard focus shows as the hover fill.
const NavRow = struct {
    page: ?Page,
    selected: bool,
    narrow: bool,
    height: f32,
    clicked: bool = false,

    fn render(row: *NavRow, window: *elements.Window, cx: *elements.Cx(NavRow)) Element {
        const tag = if (row.page) |p| @tagName(p) else "about";
        const icon: ymui.command.Icon = if (row.page) |p| p.icon() else index.ABOUT_ICON;
        const hover: elements.Refine = .{ .bg = .hover };
        const pixel = window.context().metrics.unit == .pixel;
        const box = div().id(tag).tag(tag).semantic(.button).focusable().tab_index(1).w_full()
            .h(.{ .fixed = row.height }).items_center().gap(.md).px(.md).overflow_x_hidden()
            .bg(if (row.selected) .selection else .none).hover(if (row.selected) .{} else hover)
            .focus(hover).rounded(if (pixel) .round else .none).on_click(cx.listener(click))
            .child(elements.text(icon.glyph()).icon(icon).whitespace_nowrap()
            .text_color(if (row.selected) .strong else .muted));
        if (row.narrow) return box;
        const title = if (row.page) |p| p.title() else "About";
        return box.child(elements.text(title).whitespace_nowrap());
    }

    fn click(row: *NavRow, _: *elements.Cx(NavRow)) void {
        row.clicked = true;
    }
};

fn disclosure(ctx: *Context, palette: *const Palette, at: u32) Error!void {
    const item = palette.catalog.items[at];
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().flex_col().tag("settings_hit_detail").w(.grow).bg(.raised).px(.sm)
        .child(elements.text(palette.catalog.title(&palette.schema, item)))
        .child(elements.text(palette.catalog.page_of(item).title()).text_color(.accent)));
}

/// Returns the folder name of `cwd` for the project model row title.
/// reference: src/gui/app_settings_models.odin:152 (project_label).
pub fn project_label(cwd: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, cwd, "/");
    if (std.mem.findScalarLast(u8, trimmed, '/')) |slash| return trimmed[slash + 1 ..];
    return trimmed;
}

// reference: src/gui/app_settings_models.odin:152
test "settings models: project_label extracts folder basename and trims trailing slashes" {
    try std.testing.expectEqualStrings("ymir", project_label("/Users/alice/projects/ymir"));
    try std.testing.expectEqualStrings("ymir", project_label("/Users/alice/projects/ymir///"));
    try std.testing.expectEqualStrings("repo", project_label("repo"));
}

// reference: src/gui/app_settings_nav.odin:120
test "settings nav: open_page_row flashes target row for SET_FLASH_MS" {
    var win: Window = .{};
    win.open_page_row(.models, "Default model", 1000);
    try std.testing.expect(win.shown);
    try std.testing.expectEqual(@as(?Page, .models), win.schema_page);
    try std.testing.expect(win.is_flashing("Default model", 1500));
    try std.testing.expect(!win.is_flashing("Fallback model", 1500));
    try std.testing.expect(!win.is_flashing("Default model", 1000 + SET_FLASH_MS));
}
