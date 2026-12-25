//! The Settings window: a title bar, the pages at the left (a search field, the groups, an
//! icon each), and the page's rows in a centered column at the right. Each row is a card with
//! its title, a wrapped description, its control and a reset. Every control returns a palette
//! Action; the app's write intent sends it. The window never copies a value into the schema.
const std = @import("std");
const titan = @import("titan");
const shortcuts = @import("../../state/shortcuts.zig");
const index = @import("settings_index.zig");
const controls = @import("settings_controls.zig");
const SettingsPage = titan.components.SettingsPage;
const Card = titan.components.Card;
const EmptyState = titan.components.EmptyState;
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
const Spacing = @import("../../layouts/shell/spacing.zig");
const FontSettings = @import("FontSettings.zig");
const settings_fff = @import("settings_fff.zig");
const settings_plugins = @import("settings_plugins.zig");
const page_tabs = @import("page_tabs.zig");
const settings_about = @import("settings_about.zig");
const model_prices = @import("model_prices.zig");
const thinking_levels = @import("../../layouts/status/thinking_levels.zig");
const palette_file = @import("../../layouts/overlays/palette.zig");
const status_file = @import("../../layouts/status/status.zig");
const schema_file = @import("schema.zig");
const WindowThemes = @import("WindowThemes.zig");
const SubagentProfiles = @import("SubagentProfiles.zig");
const SandboxView = @import("SandboxView.zig");
const CodeChecks = @import("../../services/CodeChecks.zig");
const StoragePage = @import("StoragePage.zig");
const SettingsPages = @import("SettingsPages.zig");
const state_file = @import("../../state/state.zig");
const toasts_file = @import("../../layouts/shell/toasts.zig");
const Status = status_file.Status;
const Palette = palette_file.Palette;
const Action = palette_file.Action;
const Error = titan.context.Error || std.mem.Allocator.Error;
const Context = titan.Context;
const Page = index.Page;
const Catalog = index.Catalog;
const Location = index.Location;
const Entry = schema_file.Entry;
const FieldMenu = @import("../../layouts/overlays/field_menu.zig").Menu;
const Source = std.lang.SourceLocation;
const elements = titan.elements;
const Element = elements.Element;
const div = elements.div;
const wire = @import("ymir_client").wire;

pub const StatusFormat = @import("status_format_setting.zig");

/// A closed set with this many values or fewer shows as a segmented control, else as a select.
const SEGMENTED_MAX = 4;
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
    pop_out_shown: bool,
    pressed: Press = .none,

    const Press = enum(u32) { none, default_size, restore, pop_out, close };

    fn render(bar: *TitleBar, _: *elements.Window, cx: *elements.Cx(TitleBar)) Element {
        const chevron: titan.command.Icon = .chevron_right;
        const title = if (bar.window.schema_page) |page| page.title() else "About";
        const title_group = div().flex_row().gap(.sm).items_center()
            .child(elements.text("Settings").tag("settings_title")
                .text_color(.muted).whitespace_nowrap())
            .child(elements.text(chevron.glyph()).icon(chevron).icon_size(.small)
                .text_color(.muted).whitespace_nowrap())
            .child(elements.text(title).tag("settings_page").font_bold().whitespace_nowrap());
        const actions = div().flex_row().gap(.sm).items_center();
        if (bar.default_size_shown) {
            _ = actions.child(titan.components.Button.subtle("settings_default_size")
                .tag("settings_default_size").label("Default size").size(.sm).tab_index(3)
                .on_click(cx.listener_with(press, @backingInt(Press.default_size))));
        }
        if (bar.restore_shown) {
            const restore = if (bar.sizes.narrow)
                titan.components.IconButton.new("settings_restore", SettingsRow.RESET_ICON)
                    .tooltip_with("Restore defaults", .{ .side = .below })
            else
                titan.components.Button.new("settings_restore").label("Restore defaults");
            _ = actions.child(restore.tag("settings_restore").disabled(bar.restore_disabled)
                .tab_index(3).on_click(cx.listener_with(press, @backingInt(Press.restore))));
        }
        if (bar.pop_out_shown) {
            const popped = bar.window.popped;
            _ = actions.child(titan.components.IconButton
                .new("settings_pop_out", page_tabs.pop_icon(popped)).tag("settings_pop_out")
                .tooltip_with(page_tabs.pop_label(popped), .{ .side = .below })
                .accessible_label(page_tabs.pop_label(popped)).tab_index(3)
                .on_click(cx.listener_with(press, @backingInt(Press.pop_out))));
        }
        // The tab of a popped page has the close button.
        if (!bar.window.popped) {
            _ = actions.child(titan.components.Button.new("settings_close").tag("settings_close")
                .label("Close (Esc)").tab_index(0)
                .on_click(cx.listener_with(press, @backingInt(Press.close))));
        }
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
pub const CONTENT_WIDTH_MAX: f32 = SettingsPage.BODY_WIDTH_MAX;

/// Leave more room for the page in a compact viewport.
pub fn modal_inset(m: *const titan.Metrics) titan.metrics.Space {
    return if (m.side_panel_fits()) .xxxl else .sm;
}

pub fn min_modal_size(m: *const titan.Metrics) titan.metrics.Size {
    return .{ .width = m.px(MODAL_MIN_W, 40), .height = m.px(MODAL_MIN_H, 16) };
}

pub fn modal_size(
    m: *const titan.Metrics,
    cs: *const SettingsPages.ClientSettings,
) titan.metrics.Size {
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
    panel: titan.metrics.Size,
    header: f32,
    row: f32,
    rail: f32,
    /// A page of the nav, as the reference: 30 logical pixels, 2 between two.
    nav_row: f32,
    nav_gap: f32,
    narrow: bool,
    /// The search row above the body when narrow; 0 when wide.
    search: f32,

    fn of(ctx: *const Context, panel: titan.metrics.Size) Sizes {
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
            .nav_row = if (pixel) SettingsPage.RAIL_ROW_HEIGHT * scale else m.line,
            .nav_gap = m.gap(.xs),
            .narrow = narrow,
            // The icons-only nav of the reference: 52 logical pixels.
            .rail = if (pixel)
                (if (narrow) SettingsPage.RAIL_WIDTH_NARROW else SettingsPage.RAIL_WIDTH) * scale
            else if (narrow)
                row + inset
            else
                m.side_panel_width,
            .search = if (narrow) row + 2 * search_padding else 0,
        };
    }

    /// The height of a nav row: `nav_row`, or less when that shows every one of `count` rows
    /// at once. A row lower than a control does not help: the list then scrolls.
    fn nav_fit(s: Sizes, reserve: f32, count: u16, m: *const titan.Metrics) f32 {
        std.debug.assert(count > 0);
        if (m.unit != .pixel) return s.nav_row;
        const extent = @max(0, s.panel.height - s.header - s.search - reserve);
        const fit = @floor(extent / @as(f32, @floatFromInt(count))) - s.nav_gap;
        return if (fit < m.control_height(.default)) s.nav_row else @min(fit, s.nav_row);
    }

    fn rows(s: Sizes, reserve: f32, height: f32) u16 {
        const extent = @max(0, s.panel.height - s.header - s.search - reserve);
        return @intFromFloat(@min(65535, @max(1, @floor(extent / height))));
    }
};

pub const SettingsScope = enum(u8) {
    global,
    project,
    session,

    pub fn label(scope: SettingsScope) []const u8 {
        return switch (scope) {
            .global => "Global",
            .project => "Project",
            .session => "Session",
        };
    }
};

pub const Window = struct {
    shown: bool = false,
    /// The page is a tab of the center, not a modal.
    popped: bool = false,
    /// Active scope filter in the Scoped Settings header (Global -> Project -> Session).
    scope: SettingsScope = .global,
    /// The modal size computed once by `Dialog.begin` for this frame.
    panel_size: titan.metrics.Size = .{ .width = 0, .height = 0 },
    /// About reads local credits and has no page in the editable schema.
    schema_page: ?Page = .general,
    /// About's build and folder facts, set once by the GUI loop.
    about: settings_about.AboutInfo = .{},
    /// About's collapsed disclosure states.
    about_state: settings_about.State = .{},
    /// About's Show in Finder, asked by a click; the GUI loop reveals the state folder.
    reveal_state: bool = false,
    /// Project path removed from Hidden projects via Unhide; drained by App.
    unhidden_project: ?[]const u8 = null,
    /// The catalog item that a search jumped to.
    anchor: ?u32 = null,
    /// The row of the anchor, from the last frame.
    anchor_id: titan.Id = .none,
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
    /// Project-wide override reset is at work: the next schema row across all pages.
    restoring_project: ?u8 = null,
    /// Restore defaults asks first: the bar under the title names what changes.
    confirm: bool = false,
    /// Project-scope override reset asks first before clearing all project-layer overrides.
    confirm_project_reset: bool = false,
    bytes: [palette_file.FILTER_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    cursor: u32 = 0,
    /// The search field's edit menu: Cut, Copy, Paste, Select All.
    field_menu: FieldMenu = .{ .prompt = false },
    /// The text input that has the focus, from the end of the last frame. `/` is text there.
    typing: titan.Id = .none,
    search_undo: titan.TextField.Undo = .{},
    fff: settings_fff.State = .{},
    plugins: settings_plugins.Plugins = .{},
    prices: model_prices.PricesUi = .{},
    general_thinking_buf: [thinking_levels.LEVEL_BYTES_MAX]u8 = undefined,
    general_thinking_len: u8 = 0,
    thinking_project: thinking_levels.ProjectThinkingView = .{},

    fn general_thinking(window: *const Window) []const u8 {
        return window.general_thinking_buf[0..window.general_thinking_len];
    }

    fn set_general_thinking(window: *Window, value: []const u8) void {
        const len = @min(value.len, window.general_thinking_buf.len);
        @memcpy(window.general_thinking_buf[0..len], value[0..len]);
        window.general_thinking_len = @intCast(len);
    }

    fn cached_client_section(
        ctx: *Context,
        comptime tag: []const u8,
        client_settings: *SettingsPages.ClientSettings,
        contrast_ptr: ?*i32,
        narrow: bool,
        comptime body_fn: fn (*Context, *SettingsPages.ClientSettings, ?*i32, bool) Error!void,
    ) Error!void {
        const contrast_val: i32 = if (contrast_ptr) |p| p.* else 0;
        var hasher = std.hash.Wyhash.init(0x5345_5454_5345_4331);
        hasher.update(tag);
        hasher.update(std.mem.asBytes(client_settings));
        hasher.update(std.mem.asBytes(&contrast_val));
        hasher.update(std.mem.asBytes(&narrow));
        hasher.update(std.mem.asBytes(&ctx.metrics.size.width));
        const sec_id = try ctx.make_id(@src(), .{ .text = tag });
        try titan.cached(ctx, .{
            .id = sec_id,
            .version = hasher.final(),
            .constraints = .{
                .avail_width = .{ .definite = ctx.metrics.size.width },
                .avail_height = .max_content,
            },
        }, body_fn, .{ client_settings, contrast_ptr, narrow });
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

    /// Takes the project's own thinking level from the settings of the session. A session value
    /// covers it: then the last known one stays.
    fn sync_project_thinking(
        window: *Window,
        palette: *const Palette,
        main_session: bool,
        project_root: []const u8,
        now_ms: u64,
    ) void {
        const root = if (project_root.len > 0) project_root else "project";
        const view = &window.thinking_project;
        if (!std.mem.eql(u8, view.root(), root)) view.read(root, "", now_ms);
        if (!main_session) return;
        const row = palette.schema.find("thinking") orelse return;
        const entry = &palette.schema.entries[row];
        switch (entry.layer orelse return) {
            .project, .project_shared => view.write(entry.value()),
            .global, .default => view.write(null),
            .session => {},
        }
    }

    pub fn deinit(window: *Window, gpa: std.mem.Allocator) void {
        window.search_undo.deinit(gpa);
        window.prices.deinit(gpa);
        if (window.unhidden_project) |cwd| gpa.free(cwd);
        window.* = undefined;
    }

    /// Record the one modal size from `Dialog.begin` and persist user drags into client settings.
    pub fn sync_modal_size(
        window: *Window,
        m: *const titan.Metrics,
        cs: *SettingsPages.ClientSettings,
        before: titan.metrics.Size,
        after: titan.metrics.Size,
        resolved: titan.metrics.Size,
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
        const saved_about = window.about;
        const saved_exe_bytes = window.about_exe_bytes;
        const saved_exe_len = window.about_exe_len;
        const saved_grammars = window.about_grammars;
        const saved_unhidden = window.unhidden_project;
        const saved_popped = window.popped;
        window.* = .{
            .search_undo = window.search_undo,
            .prices = saved_prices,
            .about = saved_about,
            .about_exe_bytes = saved_exe_bytes,
            .about_exe_len = saved_exe_len,
            .about_grammars = saved_grammars,
            .unhidden_project = saved_unhidden,
            .popped = saved_popped,
        };
    }

    pub fn take_reveal_state(window: *Window) bool {
        defer window.reveal_state = false;
        return window.reveal_state;
    }
    pub fn take_unhidden_project(window: *Window) ?[]const u8 {
        defer window.unhidden_project = null;
        return window.unhidden_project;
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
    /// Wave 3 hook: opens Settings directly at `scope` and optional `page`.
    pub fn open_scoped(window: *Window, scope: SettingsScope, page: ?Page) void {
        window.open();
        window.scope = scope;
        if (page) |target| window.schema_page = target;
    }

    /// Wave 3 hook: switches Settings between modal and center-tab surface.
    pub fn set_surface(window: *Window, as_tab: bool) void {
        window.popped = as_tab;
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
        window.confirm = false;
        window.confirm_project_reset = false;
        window.restoring = null;
        window.restoring_project = null;
        palette.schema.restore_default_scopes();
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
        window.restoring_project = null;
        window.confirm = false;
        window.confirm_project_reset = false;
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
        profiles: *SubagentProfiles,
        subagent_opts: *SubagentProfiles.PageOptions,
        sandbox_view: *SandboxView,
        code_checks: *CodeChecks,
        storage_page: *StoragePage,
        install_skills: *@import("../../layouts/overlays/InstallSkills.zig"),
        pulls: *@import("../source_control/PullRequests.zig"),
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
        if (!palette.shown) palette.schema.restore_default_scopes();
        const editing = palette.shown;
        const panel = if (window.panel_size.width > 0 and window.panel_size.height > 0)
            window.panel_size
        else
            titan.components.Dialog.clamped_size(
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
                .start_at = client_settings.start_at != .cwd,
                .notify = client_settings.notify != .flash,
                .notify_attention_only = client_settings.notify_attention_only,
                .ask = client_settings.ask != .on,
                .utility_surface = client_settings.utility_surface != .modal,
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
                .images_full_resolution = client_settings.images_full_resolution,
                .wrap_lines = client_settings.wrap_lines,
                .tabs_wheel_reverse = client_settings.tabs_wheel_reverse,
                .subagent_bar_bottom = client_settings.subagent_bar_bottom,
                .send = client_settings.send != .enter,
                .word_edit_mode = client_settings.word_edit_mode != .granular,
                .triggers = !std.meta.eql(client_settings.triggers, state_file.TRIGGERS_DEFAULT),
            },
            .security => .{
                .full_access_quiet = !client_settings.full_access_quiet,
                .full_access_highlight_s = client_settings.full_access_highlight_s != 10,
            },
            .projects => .{
                .projects_last = client_settings.projects_last,
            },
            .models => .{ .reopen_default = client_settings.reopen_default },
            .status_bar => .{ .status_row = status_format.value().len > 0 },
            .subagents => blk: {
                const def = SubagentProfiles.PageOptions.DEFAULT;
                break :blk .{
                    .subagents_max = subagent_opts.subagents_max != def.subagents_max,
                    .subagents_max_session = subagent_opts.subagents_max_session !=
                        def.subagents_max_session,
                    .subagents_extra = subagent_opts.subagents_extra != def.subagents_extra,
                    .subagent_quota = subagent_opts.subagent_quota_confirm !=
                        def.subagent_quota_confirm,
                    .subagents_cleanup = subagent_opts.subagents_cleanup_s !=
                        def.subagents_cleanup_s,
                    .quit_subagents = subagent_opts.quit_subagents != def.quit_subagents,
                    .prewalk = subagent_opts.prewalk != def.prewalk,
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
        if (editing or count_overrides(palette, .project, main_session) == 0) {
            window.confirm_project_reset = false;
        }
        const restore = window.confirm and
            try window.restore_confirm(ctx, palette, local, main_session);
        if (window.confirm_project_reset and
            try window.project_reset_confirm(ctx, palette, main_session))
        {
            window.restoring_project = if (main_session) 0 else null;
            ctx.refresh(@src());
        }
        if (restore) {
            window.restoring = if (main_session) 0 else null;
            if (pixel_settings) switch (window.schema_page orelse .general) {
                .general => {
                    client_settings.start_at = .cwd;
                    client_settings.notify = .flash;
                    client_settings.notify_attention_only = false;
                    client_settings.ask = .on;
                    client_settings.utility_surface = .modal;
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
                    client_settings.images_full_resolution = false;
                    client_settings.wrap_lines = false;
                    client_settings.tabs_wheel_reverse = false;
                    client_settings.subagent_bar_bottom = false;
                    client_settings.send = .enter;
                    client_settings.word_edit_mode = .granular;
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
                .models => {
                    client_settings.reopen_default = false;
                    ctx.refresh(@src());
                },
                .status_bar => status_format.* = .{},
                .subagents => {
                    const def = SubagentProfiles.PageOptions.DEFAULT;
                    subagent_opts.subagents_max = def.subagents_max;
                    subagent_opts.subagents_max_session = def.subagents_max_session;
                    subagent_opts.subagents_extra = def.subagents_extra;
                    subagent_opts.subagent_quota_confirm = def.subagent_quota_confirm;
                    subagent_opts.subagents_cleanup_s = def.subagents_cleanup_s;
                    subagent_opts.quit_subagents = def.quit_subagents;
                    subagent_opts.prewalk = def.prewalk;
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
                var edit_tree = elements.open(ctx);
                const edit_box = try edit_tree.begin_free(ctx, div().at(@src())
                    .flex_col().w(.grow).h(.grow));
                defer edit_box.end(ctx);
                const rows = sizes.rows(3 * ctx.metrics.line, ctx.metrics.line);
                return palette.draw_list(ctx, status, true, @min(rows, palette_file.ROWS_SHOWN));
            }
            ctx.refresh(@src());
            return keyed;
        }
        const color_popup_open = window.schema_page == .appearance and
            themes.editor.open and themes.editor.open_role != null;
        const popup_open = color_popup_open or ctx.menu_open() or try titan.Dialog.is_covered(ctx);
        if (sizes.narrow) {
            // A fixed height: the body is the one box that Levi compresses, to the exact pixel.
            var search_tree = elements.open(ctx);
            const search_row = try search_tree.begin_free(ctx, div().at(@src()).w(.grow)
                .h(.{ .fixed = sizes.search }).px(.sm).py(.xs).bg(.surface));
            try window.search_field(ctx, palette, popup_open);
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
        const nav = try SettingsPage.rail_begin(ctx, @src(), .{
            .tag = "settings_nav",
            .width = sizes.rail,
        });
        if (!sizes.narrow) {
            var search_tree = elements.open(ctx);
            const search_row = try search_tree.begin_free(ctx, div().at(@src()).w(.grow)
                .px(if (pixel) .none else .sm).pt(if (pixel) .none else .sm)
                .pb(if (pixel) .toolbar_pad else .sm));
            try window.search_field(ctx, palette, popup_open);
            search_row.end(ctx);
        }
        if (searching and !sizes.narrow) {
            const inner = if (pixel) sizes.rail - 2 * ctx.metrics.gap(.md) else sizes.rail;
            clipped = try window.results(ctx, palette, sizes, inner);
        } else try window.pages(ctx, sizes);
        SettingsPage.rail_end(ctx, nav);
        var content_tree = elements.open(ctx);
        const reading = try content_tree.begin_free(ctx, div().at(@src()).flex_col()
            .tag("settings_content").w(.grow).h(.grow));
        defer reading.end(ctx);
        if (pixel and !searching and window.schema_page != null) {
            try window.draw_scope_bar(ctx, palette, subagent_opts.project_root, main_session);
        }
        // A clipped hit discloses its full label in the reading area, without another popup.
        if (clipped) |at| try disclosure(ctx, palette, at);
        if (searching and sizes.narrow) {
            const width = sizes.panel.width - sizes.rail;
            if (try window.results(ctx, palette, sizes, width)) |at| {
                try disclosure(ctx, palette, at);
            }
            window.page_keys(ctx, palette, profiles, popup_open);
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
            subagent_opts,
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
        window.page_keys(ctx, palette, profiles, popup_open);
        if (!window.shown or window.schema_page != .github) pulls.draft.clear();
        const out = restored orelse chosen;
        if (out) |act| window.apply_action_scope(palette, act);
        return out;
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
                !window.popped and !editing and !window.confirm and
                is_custom_size(client_settings),
            .restore_shown = window.schema_page != null and !editing and !window.confirm,
            .restore_disabled = window.restoring != null or !dirty,
            .pop_out_shown = ctx.metrics.unit == .pixel and !editing,
        };
        try elements.mount(ctx, TitleBar, &bar, TitleBar.render);
        if (bar.pressed == .default_size) {
            client_settings.settings_w = MODAL_DEFAULT_W;
            client_settings.settings_h = MODAL_DEFAULT_H;
            ctx.refresh(@src());
        }
        if (bar.pressed == .pop_out) {
            window.popped = !window.popped;
            ctx.focus = .none;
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
        const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .w(.grow).px(.lg).pb(.sm));
        defer column.end(ctx);
        _ = try Card.new().tag("settings_confirm").variant(.filled)
            .accessible_label("Restore defaults").begin(ctx, @src());
        defer Card.end(ctx);
        _ = try titan.label(ctx, @src(), writer.buffered(), .{});
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .gap(.sm).items_center().justify_end());
        defer row.end(ctx);
        // src/i18n/i18n.odin:790 (cancel_btn), :2414 (set_restore_ok)
        if (try titan.Button.wide(ctx, @src(), "Cancel", .{ .tag = "restore_cancel" })) {
            window.confirm = false;
            ctx.refresh(@src());
        }
        const restore = try titan.Button.wide(ctx, @src(), "Restore", .{ .tag = "restore_ok" });
        if (restore) {
            window.confirm = false;
            ctx.refresh(@src());
        }
        return restore;
    }

    /// Confirm card for resetting all project-layer overrides across all pages.
    fn project_reset_confirm(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        main_session: bool,
    ) Error!bool {
        var buffer: [RESTORE_TEXT_BYTES_MAX]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        project_reset_text(&writer, palette, main_session) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
            .w(.grow).px(.lg).pb(.sm));
        defer column.end(ctx);
        _ = try Card.new().tag("settings_project_confirm").variant(.filled)
            .accessible_label("Reset project overrides").begin(ctx, @src());
        defer Card.end(ctx);
        _ = try titan.label(ctx, @src(), writer.buffered(), .{});
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(.grow)
            .gap(.sm).items_center().justify_end());
        defer row.end(ctx);
        if (try titan.Button.wide(ctx, @src(), "Cancel", .{ .tag = "project_reset_cancel" })) {
            window.confirm_project_reset = false;
            ctx.refresh(@src());
        }
        const ok = try titan.Button.wide(
            ctx,
            @src(),
            "Reset overrides",
            .{ .tag = "project_reset_ok" },
        );
        if (ok) {
            window.confirm_project_reset = false;
            ctx.refresh(@src());
        }
        return ok;
    }

    /// The reset of the next dirty row while Restore defaults or Project reset is at work; one
    /// write per frame.
    fn restore_next(window: *Window, palette: *const Palette) ?Action {
        if (window.restoring_project) |first_proj| {
            const schema = &palette.schema;
            var row: u8 = first_proj;
            while (row < schema.len) : (row += 1) {
                const entry = &schema.entries[row];
                if (!entry_is_override(entry, .project)) continue;
                window.restoring_project = row + 1;
                return .{ .chosen = .{ .reset = .{ .entry = row, .scope = .project } } };
            }
            window.restoring_project = null;
        }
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
    /// The keys that no element of the frame took. Call it after the content, so that a
    /// focused field, an open list and a dialog get each key first. Escape then ends the
    /// innermost step: the restore question, the page's edit, the focus of a field, the window.
    fn page_keys(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        profiles: *SubagentProfiles,
        popup_open: bool,
    ) void {
        window.typing = if (field_focused(ctx)) ctx.focus else .none;
        if (popup_open) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or !window.shown or event.data != .key) continue;
            const key = event.data.key;
            if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
            if (key.code != .escape) continue;
            if (window.confirm or window.confirm_project_reset) {
                window.confirm = false;
                window.confirm_project_reset = false;
            } else if (switch (window.schema_page orelse .general) {
                .subagents => !profiles.escape(),
                .providers => !palette.providers.escape(),
                else => true,
            }) {
                if (field_focused(ctx)) ctx.focus = .none else window.close(ctx, palette);
            }
            ctx.handle(event, @src());
            ctx.refresh(@src());
        }
    }

    /// The query field: a text input with its edit menu. `/` gives it the focus, unless the
    /// user types in another field. While it has the focus, Escape, the arrows and Enter act on
    /// the results; `page_keys` has the Escape of the page.
    fn search_field(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        popup_open: bool,
    ) Error!void {
        // The input's id from the last frame: its keys come before the input sees them.
        const id = window.field_menu.field;
        for (ctx.frame_events()) |*event| {
            if (event.handled or !window.shown) continue;
            switch (event.data) {
                .key => |key| {
                    if (shortcuts.find(key, .empty) == .settings) {
                        window.close(ctx, palette);
                        ctx.handle(event, @src());
                        continue;
                    }
                    if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                    if (id == .none) continue;
                    if (ctx.focus != id) {
                        const typing = window.typing != .none and ctx.focus == window.typing;
                        if (key.code != .codepoint or key.codepoint != '/') continue;
                        if (typing or popup_open) continue;
                        ctx.focus_from_keyboard(id, @src());
                    } else switch (key.code) {
                        // An open list and the restore question come before the query.
                        .escape => if (popup_open or window.confirm) {
                            continue;
                        } else if (window.len > 0) {
                            window.search_undo.clear();
                            window.len = 0;
                            window.cursor = 0;
                        } else {
                            ctx.focus = .none;
                        },
                        .up, .down, .enter => if (window.len > 0) {
                            window.result_key(ctx, palette, key.code);
                        },
                        else => continue,
                    }
                },
                else => continue,
            }
            ctx.handle(event, @src());
            ctx.refresh(@src());
        }
        try window.search_box(ctx, id != .none and ctx.focus == id);
    }

    fn search_box(window: *Window, ctx: *Context, focused: bool) Error!void {
        const box = try SettingsPage.search_begin(ctx, .{
            .tag = "settings_search",
            .focused = focused,
        });
        var buffer: titan.TextField.TextBuffer = .{ .bytes = &window.bytes, .len = window.len };
        const input = titan.TextField.new(.none).value(&buffer).tag("settings_search_input")
            .undo(&window.search_undo);
        const typed = try window.field_menu.draw(
            ctx,
            @src(),
            SettingsPage.search_input(ctx, input),
            false,
        );
        window.len = buffer.len;
        if (typed.changed) {
            window.cursor = 0;
            ctx.refresh(@src());
        }
        try SettingsPage.search_end(ctx, box, .{
            .tag = "settings_search",
            .hint = !typed.focused and window.len == 0,
        });
    }

    fn result_key(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        key: titan.event.KeyCode,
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
        const row_height = sizes.nav_fit(reserve, @intCast(lines.items.len), m);
        const list = try SettingsPage.list_begin(ctx, @src(), @intCast(lines.items.len), .{
            .rows = sizes.rows(reserve, row_height + sizes.nav_gap),
            .row_height = row_height,
            .reveal = selected,
        });
        defer SettingsPage.list_end(ctx);
        for (lines.items[list.first..list.end]) |line| {
            switch (line) {
                .group => |group| {
                    var bytes: [32]u8 = undefined;
                    const tag = std.mem.print(&bytes, "settings_heading_{d}", .{
                        @backingInt(group),
                    }) catch unreachable; // Four groups: two digits at most.
                    try SettingsPage.rail_heading(ctx, .{
                        .key = @backingInt(group),
                        .tag = tag,
                        .text = group.heading(),
                        .height = row_height,
                    });
                },
                .page => |page| {
                    const name = if (page) |p| @tagName(p) else "about";
                    if (try SettingsPage.rail_row(ctx, .{
                        .key = .{ .text = name },
                        .tag = name,
                        .title = if (page) |p| p.title() else "About",
                        .icon = if (page) |p| p.icon() else index.ABOUT_ICON,
                        .selected = window.schema_page == page,
                        .narrow = sizes.narrow,
                        .height = row_height,
                    })) window.open_nav(ctx, page);
                },
            }
        }
    }

    fn open_nav(window: *Window, ctx: *Context, page: ?Page) void {
        window.schema_page = page;
        window.anchor = null;
        window.restoring = null;
        window.restoring_project = null;
        window.confirm = false;
        window.confirm_project_reset = false;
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
            _ = try EmptyState.new("No settings found")
                .variant(.compact)
                .tag("settings_no_hits")
                .show(ctx, @src());
            return null;
        }
        const row_height = sizes.row + ctx.metrics.line;
        const rows = sizes.rows(if (sizes.narrow) row_height else 0, row_height);
        const list = try SettingsPage.list_begin(ctx, @src(), @intCast(hits.len), .{
            .tag = "settings_hits",
            .rows = rows,
            .row_height = row_height,
            .reveal = window.cursor,
        });
        defer SettingsPage.list_end(ctx);
        var clipped: ?u32 = null;
        const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
        for (hits[list.first..list.end], list.first..) |at, ordinal| {
            const selected = window.cursor == ordinal;
            const item = catalog.items[at];
            const title = catalog.title(&palette.schema, item);
            var bytes: [32]u8 = undefined;
            const tag = if (selected)
                "settings_hit_selected"
            else
                std.mem.print(&bytes, "settings_hit_{d}", .{ordinal}) catch unreachable;
            const hit = try SettingsPage.hit_row(ctx, .{
                .key = at,
                .tag = tag,
                .title = title,
                .detail = catalog.page_of(item).title(),
                .selected = selected,
                .height = row_height,
            });
            if (hit.hovered and ctx.text_size(.ui, title).width > width - inset * 2) clipped = at;
            if (hit.fired) window.pick(ctx, catalog, at);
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
        profiles: *SubagentProfiles,
        subagent_opts: *SubagentProfiles.PageOptions,
        sandbox_view: *SandboxView,
        code_checks: *CodeChecks,
        storage_page: *StoragePage,
        install_skills: *@import("../../layouts/overlays/InstallSkills.zig"),
        pulls: *@import("../source_control/PullRequests.zig"),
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
            _ = try SettingsPage.body_begin(ctx, @src(), .{
                .tag = "settings_rows",
                .content_tag = "settings_column",
            });
            defer SettingsPage.body_end(ctx);
            // With no path from the arguments, the row shows the executable path that
            // `set_executable` kept (already shortened).
            var about = window.about;
            if (about.exe_path.len == 0) about.exe_path = window.about_exe();
            const reveal_clicked = try settings_about.draw_full(
                ctx,
                about,
                &window.about_grammars,
                &window.about_state,
            );
            if (reveal_clicked) window.reveal_state = true;
            return null;
        };
        const reveal: ?titan.Id = if (window.reveal > 0 and window.anchor_id != .none)
            window.anchor_id
        else
            null;
        if (window.reveal > 0) {
            window.reveal -= 1;
            ctx.refresh(@src());
        }
        _ = try SettingsPage.body_begin(ctx, @src(), .{
            .key = .{ .number = @backingInt(page) },
            .tag = "settings_rows",
            .content_tag = "settings_column",
            .reveal = reveal,
        });
        defer SettingsPage.body_end(ctx);
        ctx.tab_group_begin(2, false);
        defer ctx.tab_group_end();
        const pixel = ctx.metrics.unit == .pixel;
        var scope_action: ?Action = null;
        if (pixel and window.scope == .project) {
            try window.draw_project_scope_banner(
                ctx,
                palette,
                subagent_opts.project_root,
                main_session,
            );
        } else if (pixel and window.scope == .session) {
            scope_action = try window.draw_session_overrides_card(
                ctx,
                palette,
                status,
                auto_skills.items.len,
                main_session,
            );
        }
        if (page == .appearance and pixel) {
            try cached_client_section(
                ctx,
                "appearance_scale",
                client_settings,
                contrast,
                sizes.narrow,
                struct {
                    fn run(
                        c: *Context,
                        cs: *SettingsPages.ClientSettings,
                        cr: ?*i32,
                        _: bool,
                    ) Error!void {
                        try SectionHeader.new("Display").show(c, @src());
                        try SettingsPages.draw_appearance_scale(c, cs, cr.?);
                    }
                }.run,
            );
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
            try cached_client_section(
                ctx,
                "appearance_layout",
                client_settings,
                null,
                sizes.narrow,
                struct {
                    fn run(
                        c: *Context,
                        cs: *SettingsPages.ClientSettings,
                        _: ?*i32,
                        _: bool,
                    ) Error!void {
                        try SectionHeader.new("Layout").show(c, @src());
                        try SettingsPages.draw_appearance_layout(c, cs);
                    }
                }.run,
            );
            return action;
        }
        if (page == .voice and pixel) {
            try cached_client_section(ctx, "voice", client_settings, null, sizes.narrow, struct {
                fn run(
                    c: *Context,
                    cs: *SettingsPages.ClientSettings,
                    _: ?*i32,
                    _: bool,
                ) Error!void {
                    try SettingsPages.draw_voice(c, cs);
                }
            }.run);
            return scope_action;
        }
        if (page == .chat and pixel) {
            try cached_client_section(ctx, "chat", client_settings, null, sizes.narrow, struct {
                fn run(
                    c: *Context,
                    cs: *SettingsPages.ClientSettings,
                    _: ?*i32,
                    _: bool,
                ) Error!void {
                    try SettingsPages.draw_chat(c, cs);
                }
            }.run);
            if (main_session and page_has_schema_rows(palette, page)) {
                return scope_action orelse try window.schema_rows(ctx, palette, status, page);
            }
            return scope_action;
        }
        if (page == .projects and pixel) {
            window.sync_project_thinking(
                palette,
                main_session,
                subagent_opts.project_root,
                ctx.now_ms,
            );
            const project_name = if (subagent_opts.project_root.len > 0)
                std.fs.path.basename(subagent_opts.project_root)
            else
                "project";
            var action: ?Action = null;
            // The write goes through the main session: with none, the row can keep no value.
            const thinking_row = if (main_session) palette.schema.find("thinking") else null;
            if (thinking_row) |entry| {
                switch (try thinking_levels.draw_project_row(
                    ctx,
                    &window.thinking_project,
                    project_name,
                    window.general_thinking_of(palette, main_session),
                )) {
                    .none => {},
                    .reset => action = .{ .chosen = .{
                        .reset = .{ .entry = entry, .scope = .project },
                    } },
                    .set => |name| if (std.meta.stringToEnum(status_file.Thinking, name)) |level| {
                        action = .{ .chosen = .{
                            .thinking_of = .{ .entry = entry, .level = level, .scope = .project },
                        } };
                    },
                }
            }
            if (main_session and page_has_schema_rows(palette, page)) {
                const picked = try window.schema_rows(ctx, palette, status, page);
                if (action == null) action = picked;
            }
            if (try SettingsPages.draw_projects(
                ctx,
                client_settings,
                hidden_projects,
            )) |cwd| {
                if (window.unhidden_project) |old| gpa.free(old);
                window.unhidden_project = cwd;
            }
            return scope_action orelse action;
        }
        if (page == .status_bar and pixel) {
            try status_format.draw(ctx);
            try SettingsPages.draw_status_hidden(ctx, gpa, hidden_status);
            return scope_action;
        }
        if (page == .storage and pixel) {
            try storage_page.draw(ctx);
            return scope_action;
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
                subagent_opts.project_root,
                skill_names[0..skill_count],
                auto_skills,
                auto_skills_project,
            );
            if (install_skills.available) try install_skills.draw(gpa, ctx);
            return scope_action;
        }
        if (page == .advanced and pixel) {
            const action = if (main_session and page_has_schema_rows(palette, page))
                try window.schema_rows(ctx, palette, status, page)
            else
                null;
            try SettingsPages.draw_advanced_local(ctx, client_settings, toasts);
            return scope_action orelse action;
        }
        if (page == .subagents and pixel) {
            window.sync_project_thinking(
                palette,
                main_session,
                subagent_opts.project_root,
                ctx.now_ms,
            );
            subagent_opts.general_thinking = window.general_thinking_of(palette, main_session);
            subagent_opts.project_thinking = &window.thinking_project;
            const action = if (main_session)
                try window.schema_rows(ctx, palette, status, page)
            else
                null;
            try profiles.draw(ctx, subagent_opts, palette, status);
            return scope_action orelse action;
        }
        if (page == .github) {
            try @import("settings_github.zig").draw(pulls, ctx);
            return scope_action;
        }
        // The host answers the Providers page with no session (`x-ymir/providers/list`).
        if (page == .providers) {
            const providers_action = try @import("settings_providers.zig").draw(
                ctx,
                palette,
                status,
            );
            return scope_action orelse providers_action;
        }
        // The host answers the Plugins page with no session (`x-ymir/plugin/inspect`).
        if (page == .plugins) {
            try settings_plugins.draw(ctx, &window.plugins);
            return scope_action;
        }
        if (page == .keyboard) {
            const keyboard = @import("settings_keyboard.zig");
            try keyboard.draw_with_options(
                ctx,
                switch (client_settings.send) {
                    .enter => .enter,
                    .cmd_enter => .cmd_enter,
                },
                switch (client_settings.word_edit_mode) {
                    .granular => .granular,
                    .default => .default,
                },
            );
            return scope_action;
        }
        if (page == .code_checks) {
            try code_checks.draw(ctx, gpa);
            return scope_action;
        }
        if (!main_session) {
            if (page == .general and pixel) {
                try cached_client_section(
                    ctx,
                    "general_offline",
                    client_settings,
                    null,
                    sizes.narrow,
                    struct {
                        fn run(
                            c: *Context,
                            cs: *SettingsPages.ClientSettings,
                            _: ?*i32,
                            _: bool,
                        ) Error!void {
                            try SettingsPages.draw_general(c, cs);
                        }
                    }.run,
                );
                try window.draw_general_thinking(ctx, sizes.narrow);
            } else if (page == .security and pixel) {
                try cached_client_section(
                    ctx,
                    "security_offline",
                    client_settings,
                    null,
                    sizes.narrow,
                    struct {
                        fn run(
                            c: *Context,
                            cs: *SettingsPages.ClientSettings,
                            _: ?*i32,
                            _: bool,
                        ) Error!void {
                            try SettingsPages.draw_security_local(c, cs);
                        }
                    }.run,
                );
            }
            const note = switch (page) {
                // src/i18n/i18n.odin:2050
                .models => MODELS_NO_LIST,
                .chat, .keyboard, .voice => EMPTY_PAGE,
                else => "Open a main session to change its settings",
            };
            _ = try titan.label(ctx, @src(), note, .{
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
                    try cached_client_section(
                        ctx,
                        "general_online",
                        client_settings,
                        null,
                        sizes.narrow,
                        struct {
                            fn run(
                                c: *Context,
                                cs: *SettingsPages.ClientSettings,
                                _: ?*i32,
                                _: bool,
                            ) Error!void {
                                try SettingsPages.draw_general(c, cs);
                            }
                        }.run,
                    );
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
                const has_project = subagent_opts.project_root.len > 0 or main_session;
                const sb_edit = try sandbox_view.draw(ctx, has_project, main_session);
                if (pixel) try cached_client_section(
                    ctx,
                    "security_online",
                    client_settings,
                    null,
                    sizes.narrow,
                    struct {
                        fn run(
                            c: *Context,
                            cs: *SettingsPages.ClientSettings,
                            _: ?*i32,
                            _: bool,
                        ) Error!void {
                            try SettingsPages.draw_security_local(c, cs);
                        }
                    }.run,
                );
                if (sb_edit) |edit| break :blk @as(?Action, .{ .chosen = .{ .sandbox = edit } });
                break :blk schema_action;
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
                    .project_dir = subagent_opts.project_root,
                    .client = client_settings,
                    .prices = ctx.metrics.unit == .pixel,
                });
            },
            else => try window.schema_rows(ctx, palette, status, page),
        };
        if (page == .advanced)
            try @import("../../layouts/shell/toasts.zig").draw_recent_errors(toasts, ctx);
        return scope_action orelse result;
    }

    fn rich_blocks_row(ctx: *Context, enabled: *bool) Error!void {
        const row = try SettingsRow.new("Rich blocks in chat")
            .description("Show charts, plots and tables instead of their source text.")
            .dirty(!enabled.*)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) enabled.* = true;
        _ = try titan.Toggle.draw(ctx, @src(), "", enabled, .{ .tag = "chat_rich_blocks" });
    }

    fn shadows_row(ctx: *Context, enabled: *bool) Error!void {
        const row = try SettingsRow.new("Shadows")
            .description("Show drop shadows under menus, popups, tab bars and cards.")
            .dirty(!enabled.*)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) enabled.* = true;
        _ = try titan.Toggle.draw(ctx, @src(), "", enabled, .{ .tag = "shadows" });
    }

    fn reduce_motion_row(ctx: *Context, motion: *Motion) Error!void {
        const row = try SettingsRow.new("Reduce motion")
            .description("No shimmer on running work, no pulsing dots, " ++
                "jumps instead of animated scrolls. Starts as macOS's Reduce motion")
            .dirty(motion.enabled != motion.system_default)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (row.reset) motion.enabled = motion.system_default;
        _ = try titan.Toggle.draw(ctx, @src(), "", &motion.enabled, .{ .tag = "reduce_motion" });
        // The title and description also activate the switch. Its own control and the reset
        // take presses first. Only the switch is a tab stop.
        if (ctx.target_of(row.id)) |target| {
            if (titan.element.clicked(ctx, @src(), target)) motion.enabled = !motion.enabled;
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
                    "The default is the model's window less 15% (at least 16K), capped at 180K; " ++
                    "a set value may go up to that window limit. " ++
                    "Agents and subagents read it at their next request",
                .keep => "Tokens of the newest steps that stay as they are after a summary " ++
                    "(default: 15K). Agents and subagents read it at their next request",
            })
            .dirty(tokens != null)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var slider_value: ?i64 = null;
        if (ctx.metrics.unit == .pixel) {
            var ctrl_tree = elements.open(ctx);
            const ctrl = try ctrl_tree.begin_free(ctx, div().at(@src())
                .flex_row().items_center().gap(.sm));
            defer ctrl.end(ctx);

            const default_k: i32 = switch (limit) {
                .at => 180,
                .keep => 15,
            };
            const min_k: f64 = switch (limit) {
                .at => 20,
                .keep => 10,
            };
            const max_k: f64 = switch (limit) {
                .at => 800,
                .keep => 100,
            };
            var k_val: i32 = if (tokens) |size|
                @intCast(std.math.clamp(
                    @divTrunc(size, 1000),
                    @as(i64, @intFromFloat(min_k)),
                    @as(i64, @intFromFloat(max_k)),
                ))
            else
                default_k;
            const slider_tag = switch (limit) {
                .at => "ctx_at_slider",
                .keep => "ctx_keep_slider",
            };
            if (try titan.Slider.new(.{ .number = @backingInt(limit) })
                .value_int(&k_val)
                .min(min_k)
                .max(max_k)
                .step(10)
                .width(.{ .fixed = ctx.metrics.px(120, 12) })
                .tag(slider_tag)
                .show(ctx, @src()))
            {
                slider_value = @as(i64, k_val) * 1000;
            }
            var chosen_idx: u32 = selected orelse std.math.maxInt(u32);
            const picked = try titan.components.Select.new(&chosen_idx, labels)
                .tag(key)
                .value_label(shown)
                .tab_navigates(true)
                .show(ctx, @src());
            const value = if (row.reset)
                null
            else if (slider_value) |sv|
                sv
            else if (picked.changed and chosen_idx < steps.len)
                steps[chosen_idx]
            else
                return null;
            if (value == tokens) return null;
            return .{ .chosen = .{ .context = .{ .limit = limit, .value = value } } };
        }
        var chosen_idx: u32 = selected orelse std.math.maxInt(u32);
        const picked = try titan.components.Select.new(&chosen_idx, labels)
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

    fn write_scope(window: *const Window) wire.WriteScope {
        return switch (window.scope) {
            .global => .global,
            .project => .project,
            .session => .session,
        };
    }

    fn entry_is_override(entry: *const Entry, scope: SettingsScope) bool {
        return switch (scope) {
            .project => entry.layer == .project or entry.layer == .project_shared,
            .session => entry.layer == .session,
            .global => if (entry.layer) |layer| layer == .global else entry.dirty(),
        };
    }

    fn reset_scope_for(window: *const Window, entry: *const Entry) wire.WriteScope {
        return switch (window.scope) {
            .project => if (entry_is_override(entry, .project)) .project else reset_scope(entry),
            .session => if (entry_is_override(entry, .session)) .session else reset_scope(entry),
            .global => if (entry.layer == .global) .global else reset_scope(entry),
        };
    }

    fn apply_action_scope(window: *const Window, palette: *Palette, action: Action) void {
        const chosen = switch (action) {
            .chosen => |c| c,
            else => return,
        };
        const preferred = window.write_scope();
        switch (chosen) {
            .toggle => |t| if (t.entry < palette.schema.len) {
                const e = &palette.schema.entries[t.entry];
                e.scope = e.write_scope_for(preferred);
            },
            .number => |n| if (n.entry < palette.schema.len) {
                const e = &palette.schema.entries[n.entry];
                e.scope = e.write_scope_for(preferred);
            },
            .text => |idx| if (idx < palette.schema.len) {
                const e = &palette.schema.entries[idx];
                e.scope = e.write_scope_for(preferred);
            },
            .setting => |s| {
                if (s.setting < status_file.SETTINGS.len) {
                    const key = status_file.SETTINGS[s.setting].key;
                    if (palette.schema.find(key)) |idx| {
                        const e = &palette.schema.entries[idx];
                        e.scope = e.write_scope_for(preferred);
                    }
                }
            },
            else => {},
        }
    }

    fn count_overrides(palette: *const Palette, scope: SettingsScope, main_session: bool) usize {
        if (!main_session) return 0;
        var total: usize = 0;
        for (palette.schema.slice()) |entry| {
            if (entry_is_override(&entry, scope)) total += 1;
        }
        return total;
    }
    fn project_basename(project_root: []const u8) []const u8 {
        if (project_root.len == 0) return "Workspace";
        const trimmed = std.mem.trimEnd(u8, project_root, "/\\");
        if (trimmed.len == 0) return "Workspace";
        if (std.mem.findScalarLast(u8, trimmed, '/')) |idx| {
            if (idx + 1 < trimmed.len) return trimmed[idx + 1 ..];
        }
        return trimmed;
    }

    fn draw_scope_badge(ctx: *Context, is_override: bool, label_text: []const u8) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var b_tree = elements.open(ctx);
        const b = try b_tree.begin_free(ctx, div().at(@src())
            .px(.xs).rounded(.inner).border_1()
            .fill_override(if (is_override) tokens.badge_accent_bg else tokens.badge_neutral_bg)
            .border_rgba(
            if (is_override) tokens.badge_accent_border else tokens.badge_neutral_border,
        ));
        defer b.end(ctx);
        _ = try titan.label(ctx, @src(), label_text, .{
            .role = .small,
            .ink_override = if (is_override) tokens.badge_accent_fg else tokens.badge_neutral_fg,
            .wrap = .none,
        });
    }

    fn draw_scope_bar(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        project_root: []const u8,
        main_session: bool,
    ) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const overrides = count_overrides(palette, window.scope, main_session);
        var bar_tree = elements.open(ctx);
        const bar = try bar_tree.begin_free(ctx, div().at(@src())
            .tag("settings_scope_bar").flex_row().w(.grow).items_center()
            .px(.md).py(.xs).gap(.sm).border_1().border_sides(.{ .bottom = true })
            .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
        defer bar.end(ctx);

        // Scope pills switcher (Global -> Project -> Session)
        {
            var pills_tree = elements.open(ctx);
            const pills = try pills_tree.begin_free(ctx, div().at(@src())
                .tag("settings_scope_pills").flex_row().items_center().p(.xs).gap(.xs)
                .rounded(.field).border_1()
                .fill_override(tokens.canvas).border_rgba(tokens.border_soft));
            defer pills.end(ctx);

            var proj_buf: [48]u8 = undefined;
            const proj_lbl = std.mem.print(&proj_buf, "Project: {s}", .{
                project_basename(project_root),
            }) catch "Project";

            const scopes = [_]struct {
                scope: SettingsScope,
                tag: []const u8,
                label: []const u8,
            }{
                .{ .scope = .global, .tag = "settings_scope_global", .label = "Global ~/.ymir" },
                .{ .scope = .project, .tag = "settings_scope_project", .label = proj_lbl },
                .{ .scope = .session, .tag = "settings_scope_session", .label = "Session" },
            };

            for (scopes, 0..) |item, idx| {
                const active = window.scope == item.scope;
                const pill_id = try ctx.make_id(@src(), .{ .number = idx });
                const hit = try titan.element.interact(ctx, @src(), pill_id, .{ .tab = null });
                const bg = if (active)
                    tokens.raised
                else if (hit.hovered)
                    tokens.hover
                else
                    tokens.canvas;
                {
                    var p_tree = elements.open(ctx);
                    const p = try p_tree.begin_free(ctx, div().at(@src()).with_id(pill_id)
                        .hit(hit).tag(item.tag).semantic(.button).accessible_label(item.label)
                        .px(.sm).py(.xs).rounded(.inner)
                        .fill_override(bg));
                    defer p.end(ctx);
                    _ = try titan.label(ctx, @src(), item.label, .{
                        .role = .small,
                        .ink_override = if (active) tokens.strong else tokens.muted,
                        .wrap = .none,
                    });
                }
                if (hit.fired()) {
                    window.scope = item.scope;
                    ctx.refresh(@src());
                }
            }
        }

        try titan.spacer(ctx, @src(), .none);

        var badge_buf: [32]u8 = undefined;
        const badge_txt = if (overrides > 0)
            std.mem.print(&badge_buf, "{d} override{s}", .{
                overrides,
                if (overrides == 1) "" else "s",
            }) catch "Overrides"
        else
            "Inherited";
        try draw_scope_badge(ctx, overrides > 0, badge_txt);
    }

    fn draw_project_scope_banner(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        project_root: []const u8,
        main_session: bool,
    ) Error!void {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const overrides = count_overrides(palette, .project, main_session);
        var card_tree = elements.open(ctx);
        const card = try card_tree.begin_free(ctx, div().at(@src())
            .tag("settings_project_scope_card").flex_row().w(.grow).items_center()
            .p(.sm).gap(.sm).rounded(.card).border_1()
            .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
        defer card.end(ctx);

        {
            var t_tree = elements.open(ctx);
            const t = try t_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow));
            defer t.end(ctx);
            var title_buf: [64]u8 = undefined;
            const title = std.mem.print(&title_buf, "Project Scope · {s}", .{
                project_basename(project_root),
            }) catch "Project Scope";
            _ = try titan.label(ctx, @src(), title, .{
                .role = .small,
                .ink_override = tokens.strong,
            });
            const desc = "Overrides stored in .ymir/settings.zon win over Global defaults. " ++
                "Click ↺ on any row to reset to inherited.";
            _ = try titan.label(ctx, @src(), desc, .{
                .role = .small,
                .ink_override = tokens.muted,
            });
        }

        if (overrides > 0) {
            if (try titan.Button.draw(ctx, @src(), "↺ Reset overrides", .{
                .tag = "settings_scope_reset",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                window.confirm_project_reset = true;
                ctx.refresh(@src());
            }
        }
    }
    fn draw_session_overrides_card(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        status: *const Status,
        auto_skills_count: usize,
        main_session: bool,
    ) Error!?Action {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var chosen: ?Action = null;
        const model_val = if (palette.schema.find("model")) |r|
            palette.schema.entries[r].value() orelse "Default"
        else
            "Default";
        const thinking_val = if (palette.schema.find("thinking")) |r|
            palette.schema.entries[r].value() orelse "adaptive"
        else
            "adaptive";
        const mode_val = if (palette.schema.find("mode")) |r|
            palette.schema.entries[r].value() orelse "default"
        else if (status.current[status_file.MODE_SETTING]) |m_idx|
            status_file.SETTINGS[status_file.MODE_SETTING].values[m_idx]
        else
            "default";

        var card_tree = elements.open(ctx);
        const card = try card_tree.begin_free(ctx, div().at(@src())
            .tag("settings_session_overrides_card").flex_col().w(.grow).p(.md).gap(.xs)
            .rounded(.card).border_1()
            .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
        defer card.end(ctx);

        _ = try titan.label(ctx, @src(), "Session Overrides", .{
            .role = .small,
            .ink_override = tokens.strong,
        });
        _ = try titan.label(ctx, @src(), "Temporary overrides for this chat thread only. " ++
            "Project credential isolation cannot be bypassed by a session.", .{
            .role = .small,
            .ink_override = tokens.muted,
        });

        // Row 1: Active Model & Reasoning
        {
            var r1_tree = elements.open(ctx);
            const r1 = try r1_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().py(.xs).gap(.sm)
                .border_1().border_sides(.{ .top = true }).border_rgba(tokens.border_soft));
            defer r1.end(ctx);
            var mv_buf: [96]u8 = undefined;
            const mv = std.mem.print(
                &mv_buf,
                "Model & Reasoning: {s} · {s}",
                .{ model_val, thinking_val },
            ) catch model_val;
            _ = try titan.label(ctx, @src(), mv, .{ .role = .small, .ink_override = tokens.text });
            try titan.spacer(ctx, @src(), .none);
            const model_row = palette.schema.find("model");
            const thinking_row = palette.schema.find("thinking");
            const model_sess = if (model_row) |r|
                entry_is_override(&palette.schema.entries[r], .session)
            else
                false;
            const thinking_sess = if (thinking_row) |r|
                entry_is_override(&palette.schema.entries[r], .session)
            else
                false;
            const mr_override = model_sess or thinking_sess;
            try draw_scope_badge(ctx, mr_override, if (mr_override) "Override" else "Inherited");
            if (main_session and mr_override) {
                const reset_row = if (model_sess) model_row.? else thinking_row.?;
                if (try titan.Button.draw(ctx, @src(), "↺", .{
                    .tag = "settings_session_reset_model",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    chosen = .{ .chosen = .{
                        .reset = .{ .entry = reset_row, .scope = .session },
                    } };
                }
            }
        }

        // Row 2: Execution Policy
        {
            var r2_tree = elements.open(ctx);
            const r2 = try r2_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().py(.xs).gap(.sm)
                .border_1().border_sides(.{ .top = true }).border_rgba(tokens.border_soft));
            defer r2.end(ctx);
            var pm_buf: [64]u8 = undefined;
            const pm = std.mem.print(&pm_buf, "Execution Policy: {s}", .{mode_val}) catch mode_val;
            _ = try titan.label(ctx, @src(), pm, .{ .role = .small, .ink_override = tokens.text });
            try titan.spacer(ctx, @src(), .none);
            const mode_row = palette.schema.find("mode");
            const mode_sess = if (mode_row) |r|
                entry_is_override(&palette.schema.entries[r], .session)
            else
                false;
            try draw_scope_badge(ctx, mode_sess, if (mode_sess) "Override" else "Inherited");
            if (main_session and mode_sess) {
                if (try titan.Button.draw(ctx, @src(), "↺", .{
                    .tag = "settings_session_reset_mode",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    chosen = .{ .chosen = .{
                        .reset = .{ .entry = mode_row.?, .scope = .session },
                    } };
                }
            }
        }
        // Row 3: Active Skills
        {
            var r3_tree = elements.open(ctx);
            const r3 = try r3_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().py(.xs).gap(.sm)
                .border_1().border_sides(.{ .top = true }).border_rgba(tokens.border_soft));
            defer r3.end(ctx);
            var sk_buf: [48]u8 = undefined;
            const sk = std.mem.print(
                &sk_buf,
                "Active Session Skills ({d})",
                .{auto_skills_count},
            ) catch "Active Session Skills";
            _ = try titan.label(ctx, @src(), sk, .{ .role = .small, .ink_override = tokens.text });
            try titan.spacer(ctx, @src(), .none);
            if (try titan.Button.draw(ctx, @src(), "Manage Skills…", .{
                .tag = "settings_session_manage_skills",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                window.schema_page = .skills;
                ctx.refresh(@src());
            }
        }
        return chosen;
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
                        else => {},
                    }
                },
            }
        }
        if (models.prices and !prices_drawn) _ = try window.prices.draw_settings(ctx);
        if (!shown and !(page == .subagents and ctx.metrics.unit == .pixel)) {
            // The reference's section of the page, with no rows under it until the server has keys.
            const heading: ?[]const u8 = switch (page) {
                .context => "Context summary",
                else => null,
            };
            if (heading) |text| try SectionHeader.new(text).show(ctx, @src());
            _ = try EmptyState.new(EMPTY_PAGE)
                .variant(.compact)
                .tag("settings_empty")
                .show(ctx, @src());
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
        const is_override = entry_is_override(entry, window.scope);
        const row_dirty = if (window.scope == .global) entry.dirty() else is_override;
        const line = try SettingsRow.new(palette.catalog.title(&palette.schema, .{ .row = row }))
            .key(.{ .number = row })
            .tag("settings_row")
            .description(field.description())
            .dirty(row_dirty)
            .lit(lit)
            .title_tag(if (anchored) "settings_anchor" else "")
            // The thinking select is wide: a narrow window puts it below the title, as
            // `draw_general_thinking` does.
            .control_below(field == .thinking and !ctx.metrics.side_panel_fits())
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (anchored) window.anchor_id = line.id;
        if (ctx.metrics.unit == .pixel and (window.scope != .global or is_override)) {
            const dirty_lbl = if (is_override) "Override" else "Inherited";
            try draw_scope_badge(ctx, is_override, dirty_lbl);
        }
        const picked = switch (field) {
            .model, .fallback => try window.model_select(ctx, palette, row, .{
                .scope = entry.write_scope_for(window.write_scope()),
            }),
            .thinking => try window.thinking_choice(ctx, entry, row),
            else => try window.value_control(ctx, palette, status, row),
        };
        if (line.reset) {
            return .{ .chosen = .{ .reset = .{
                .entry = row,
                .scope = window.reset_scope_for(entry),
            } } };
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
                if (try titan.Toggle.draw(ctx, @src(), "", &on, .{ .tag = key })) {
                    return .{ .chosen = .{ .toggle = .{ .entry = row, .on = on } } };
                }
                return null;
            },
            .choices => return window.choices(ctx, entry, status),
            .themes => {
                const ids = comptime std.enums.values(titan.themes.ThemeId);
                var names: [ids.len][]const u8 = undefined;
                for (ids, &names) |id, *name| name.* = titan.themes.preset(id).name;
                const current: u32 = @backingInt(status.theme());
                // This base also serves other clients, independently of the window themes.
                var buffer: [128]u8 = undefined;
                const caption = if (ctx.metrics.unit == .pixel)
                    std.mem.print(&buffer, "{s} (server)", .{names[current]}) catch unreachable
                else
                    names[current];
                var at: u32 = current;
                const result = try titan.components.Select.new(&at, &names)
                    .tag(key)
                    .width(controls.control_width(ctx, .long))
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
                const name = palette.catalog.title(&palette.schema, .{ .row = row });
                const value = entry.value() orelse "unset";
                if (!try value_field(ctx, key, name, value)) return null;
                ctx.focus = .none;
                ctx.refresh(@src());
                entry.scope = entry.write_scope_for(window.write_scope());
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
            if (!try titan.Toggle.draw(ctx, @src(), "", &on, .{ .tag = entry.key() })) return null;
            const next: u8 = @intCast(if (on) on_at.? else 1 - on_at.?);
            return .{ .chosen = .{ .setting = .{ .setting = known, .value = next } } };
        }
        if (values.len <= SEGMENTED_MAX and current != null) {
            var chosen = current.?;
            if (!try titan.Segmented.new(&chosen, labels)
                .tag(entry.key())
                .accessible_label(entry.key())
                .show(ctx, @src())) return null;
            return .{ .chosen = .{ .setting = .{ .setting = known, .value = @intCast(chosen) } } };
        }
        var at: u32 = current orelse std.math.maxInt(u32);
        const result = try titan.components.Select.new(&at, labels)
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
        const flipped = try titan.Toggle.draw(ctx, @src(), "", &reopen_own, .{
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
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        row: u8,
        options: ModelOptions,
    ) Error!?Action {
        const entry = &palette.schema.entries[row];
        const scope = options.scope orelse entry.write_scope_for(window.write_scope());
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
        const result = try titan.components.Select.new(&at, labels[0..count])
            .tag(if (options.tag.len > 0) options.tag else entry.key())
            .width(controls.control_width(ctx, .long))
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
    start_at: bool = false,
    notify: bool = false,
    notify_attention_only: bool = false,
    ask: bool = false,
    utility_surface: bool = false,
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
    images_full_resolution: bool = false,
    wrap_lines: bool = false,
    tabs_wheel_reverse: bool = false,
    subagent_bar_bottom: bool = false,
    send: bool = false,
    word_edit_mode: bool = false,
    triggers: bool = false,
    full_access_quiet: bool = false,
    full_access_highlight_s: bool = false,
    projects_last: bool = false,
    status_row: bool = false,
    subagents_max: bool = false,
    subagents_max_session: bool = false,
    subagents_extra: bool = false,
    subagent_quota: bool = false,
    subagents_cleanup: bool = false,
    quit_subagents: bool = false,
    prewalk: bool = false,
    no_tree_sitter: bool = false,
    grammars_auto: bool = false,
    vsync_off: bool = false,
    update_check: bool = false,
    reopen_default: bool = false,

    /// The row titles of src/gui/app_settings_nav.odin:368 (settings_diffs), EN strings of
    /// src/i18n/i18n.odin. Shadows has no reference row: its own title.
    const LABELS = [_][]const u8{
        "Start at",
        "When the agent needs you or is done",
        "Only when attention is needed",
        "Questions",
        "Settings, Usage & Profiler surface",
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
        "Keep full-resolution images",
        "Wrap long lines",
        "Reverse wheel on tab bar",
        "Subagent bar at bottom",
        "Send",
        "Word editing",
        "Triggers",
        "Highlight full access",
        "Highlight duration",
        "New projects at the end",
        "Status row",
        "Subagents at once",
        "Subagents at once per session",
        "Extra slots for priority work",
        "Weekly quota confirm",
        "Clean up finished subagents",
        "On quit",
        "Plan on Main, edit on Subagent",
        "Tree-sitter highlighting",
        "Install grammars automatically",
        "Sync to display (vsync)",
        "Check for updates",
        REOPEN_TITLE,
    };

    fn any(diffs: LocalDiffs) bool {
        return !std.meta.eql(diffs, LocalDiffs{});
    }

    fn list(diffs: LocalDiffs) [LABELS.len]bool {
        return .{
            diffs.start_at,
            diffs.notify,
            diffs.notify_attention_only,
            diffs.ask,
            diffs.utility_surface,
            diffs.chat_width,
            diffs.rail_hidden,
            diffs.ui_scale,
            diffs.contrast,
            diffs.theme_ui,
            diffs.theme_code,
            diffs.shadows,
            diffs.motion,
            diffs.spacing,
            diffs.font_ui,
            diffs.font_code,
            diffs.ui_font,
            diffs.code_font,
            diffs.images_folded,
            diffs.images_full_resolution,
            diffs.wrap_lines,
            diffs.tabs_wheel_reverse,
            diffs.subagent_bar_bottom,
            diffs.send,
            diffs.word_edit_mode,
            diffs.triggers,
            diffs.full_access_quiet,
            diffs.full_access_highlight_s,
            diffs.projects_last,
            diffs.status_row,
            diffs.subagents_max,
            diffs.subagents_max_session,
            diffs.subagents_extra,
            diffs.subagent_quota,
            diffs.subagents_cleanup,
            diffs.quit_subagents,
            diffs.prewalk,
            diffs.no_tree_sitter,
            diffs.grammars_auto,
            diffs.vsync_off,
            diffs.update_check,
            diffs.reopen_default,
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

fn project_reset_text(
    writer: *std.Io.Writer,
    palette: *const Palette,
    main_session: bool,
) std.Io.Writer.Error!void {
    try writer.writeAll("Reset project overrides for: ");
    var count: u32 = 0;
    if (main_session) {
        for (palette.schema.slice(), 0..) |*entry, row| {
            if (!Window.entry_is_override(entry, .project)) continue;
            const item: Location = .{ .row = @intCast(row) };
            if (count > 0) try writer.writeAll(", ");
            try writer.writeAll(palette.catalog.title(&palette.schema, item));
            count += 1;
        }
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
        else => "None",
    };
}

/// "NAME · provider" of a model entry `provider/id` with its display name; the name alone
/// when the entry has no display name.
fn model_label(out: []u8, name: []const u8, display: []const u8) []const u8 {
    const clip = titan.markdown.clip_utf8;
    const provider = name[0 .. std.mem.findScalar(u8, name, '/') orelse name.len];
    if (display.len == 0) return clip(name, out.len);
    return std.mem.print(out, "{s} · {s}", .{ display, provider }) catch clip(display, out.len);
}

/// The element that has the focus is a text input of this frame.
fn field_focused(ctx: *const Context) bool {
    if (ctx.focus == .none) return false;
    for (ctx.data.items) |*item| {
        if (item.id == ctx.focus) return item.semantic == .text_field;
    }
    return false;
}

/// A button that shows a typed value; a click, Enter or Space opens its editor.
fn value_field(
    ctx: *Context,
    tag: []const u8,
    name: []const u8,
    value: []const u8,
) Error!bool {
    const id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{});
    const pixel = ctx.metrics.unit == .pixel;
    try titan.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .accessible_label = name,
        .width = .{ .fixed = controls.control_width(ctx, .long) },
        .height = .{ .fixed = ctx.metrics.control_height(.medium) },
        .align_y = .center,
        .padding_x = .sm,
        .fill = if (pixel) ctx.options.theme.title_fill else .input,
        .border = .thin,
        .border_color = if (hit.ring) .focus else if (hit.hovered) .border_focus else .border,
        .radius = .inner,
        .clip_x = true,
        .overlay_border = true,
    });
    _ = try titan.label(ctx, @src(), value, .{ .wrap = .none });
    titan.box_end(ctx);
    return hit.fired();
}

fn disclosure(ctx: *Context, palette: *const Palette, at: u32) Error!void {
    const item = palette.catalog.items[at];
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().flex_col().tag("settings_hit_detail").w(.grow).bg(.raised).px(.sm)
        .child(elements.text(palette.catalog.title(&palette.schema, item)))
        .child(elements.text(palette.catalog.page_of(item).title()).text_color(.accent_text)));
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

test "settings window: closing Settings wipes token buffers" {
    var palette: Palette = .{};
    const fake_tok = "sk-ant-oat-fake-secret";
    @memcpy(palette.providers.account_token_bytes[0..fake_tok.len], fake_tok);
    palette.providers.account_token_len = fake_tok.len;
    @memcpy(palette.providers.pool.slot_secret_bytes[0..fake_tok.len], fake_tok);
    palette.providers.pool.slot_secret_len = fake_tok.len;

    palette.close();

    try std.testing.expectEqual(@as(u32, 0), palette.providers.account_token_len);
    for (palette.providers.account_token_bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
    try std.testing.expectEqual(@as(u32, 0), palette.providers.pool.slot_secret_len);
    for (palette.providers.pool.slot_secret_bytes) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
