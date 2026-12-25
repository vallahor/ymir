//! Standalone Usage screen: tokens and cost of model calls by provider, day, type and group,
//! provider rate limits and manual model price overrides. The screen owns its filters and last
//! reply; the GUI loop (link.zig) takes the host calls the screen asks for.
const UsagePage = @This();
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const page_tabs = @import("../settings/page_tabs.zig");
const wire = ymir_client.wire;
const format = ymir_client.usage_format;
const Gap = titan.components.Gap;
const IconButton = titan.components.IconButton;
const PageColumn = titan.components.PageColumn;
const SettingsRow = titan.components.SettingsRow;
const EmptyState = titan.components.EmptyState;
const Tooltip = titan.components.Tooltip;
const LoadingRow = titan.components.LoadingRow;
const SectionHeader = titan.components.SectionHeader;
const DialogHeader = titan.components.DialogHeader;
const elements = titan.elements;
const div = elements.div;
const chart = titan.chart;

pub const Error = titan.context.Error;

/// Utility surface hosting mode (Modal dialog vs Center pane tab, #3355 / #3359).
pub const SurfaceMode = enum { modal, center_tab };

/// Pending surface or cross-utility navigation action consumed by the host shell (`app.zig`).
pub const SurfaceAction = enum { none, expand_to_tab, pop_to_modal, close, open_profiler };

/// Daily/hourly chart presentation mode on the Cost and Tokens views.
pub const ChartStyle = enum { bars, area };

/// The view shown in the standalone Usage screen.
pub const UsageTab = enum { cost, tokens, limits };
/// The state of the summary call.
pub const Fetch = enum(u8) { idle, requested, loading, ready, failed, no_session };

/// The summary filters the link sends. `provider` is null for all providers.
pub const Query = struct {
    scope: wire.UsageScope,
    window: wire.UsageWindow,
    group_by: wire.UsageGroupBy,
    include_subagents: bool,
    provider: ?[]const u8,
};
/// The model details and the model prices, in the same unit.
const DIALOG_MAX_W: f32 = 740;

/// Compact floating modal bounds in logical pixels at scale 1 (`metrics.line == 20`).
pub const MODAL_MAX_W: f32 = 980;
pub const MODAL_MAX_H: f32 = 720;

/// The provider names the Provider control shows besides "All providers".
pub const PROVIDERS_MAX = 15;
/// The days of the daily charts: the last ones when the window has more.
pub const DAYS_MAX = 90;
/// The distinct days a daily chart reads before it keeps the last `DAYS_MAX`.
const DAYS_SCAN_MAX = 512;
/// The breakdown rows the table shows.
pub const ROWS_MAX = 50;
const NAME_MAX = 128;
const MESSAGE_MAX = 240;

const SCOPE_MENU_LABELS = [_][]const u8{ "Global", "Project", "Session", "Model prices" };
const WINDOWS = [_]wire.UsageWindow{ .h24, .d7, .d30, .d90 };
const WINDOW_LABELS_WIDE = [_][]const u8{ "Past 24h", "7 days", "30 days", "90 days" };
const WINDOW_LABELS_COMPACT = [_][]const u8{ "24h", "7d", "30d", "90d" };
const TAB_LABELS = [_][]const u8{ "Cost", "Tokens", "Limits" };

const GROUPS_DAY = [_]wire.UsageGroupBy{ .model, .day };
const GROUP_LABELS_DAY = [_][]const u8{ "Model", "Day" };
const GROUPS_HOUR = [_]wire.UsageGroupBy{ .model, .hour };
const GROUP_LABELS_HOUR = [_][]const u8{ "Model", "Hour" };

const BOTTOM_BORDER: titan.element.Sides = .{
    .left = false,
    .right = false,
    .top = false,
    .bottom = true,
};
const HOUR_MS: i64 = 3600 * 1000;
const DAY_MS: i64 = 24 * HOUR_MS;
const HOURS_MAX: usize = 24;

/// Parameters for a per-model detail summary fetch (for `UsageModelDialog`).
pub const ModelQuery = struct {
    scope: wire.UsageScope,
    window: wire.UsageWindow,
    include_subagents: bool,
    provider: ?[]const u8,
    model: []const u8,
};

const ModelDialog = struct {
    open: bool = false,
    key: Name = .{},
    label: Name = .{},
    provider: Name = .{},
    totals: wire.XUsageTokenTotals = .{},
    cost: wire.XUsageCostTotals = .{},
    cost_share: f64 = 0,
    fetch: Fetch = .idle,
    arena: ?std.heap.ArenaAllocator = null,
    summary: wire.XUsageSummaryResult = .{},

    fn deinit(dialog: *ModelDialog) void {
        if (dialog.arena) |*arena| arena.deinit();
        dialog.arena = null;
        dialog.summary = .{};
        dialog.open = false;
        dialog.fetch = .idle;
    }
};

fn Text(comptime capacity: u16) type {
    return struct {
        const Self = @This();
        bytes: [capacity]u8 = undefined,
        len: u16 = 0,

        fn set(text: *Self, value: []const u8) void {
            const n = @min(value.len, capacity);
            @memcpy(text.bytes[0..n], value[0..n]);
            text.len = @intCast(n);
        }

        /// Writes the formatted text; a long text is cut at the capacity.
        fn print(text: *Self, comptime fmt: []const u8, args: anytype) void {
            var writer: std.Io.Writer = .fixed(&text.bytes);
            writer.print(fmt, args) catch |err| switch (err) {
                error.WriteFailed => {},
            };
            text.len = @intCast(writer.end);
        }

        fn get(text: *const Self) []const u8 {
            return text.bytes[0..text.len];
        }
    };
}

const Name = Text(NAME_MAX);
const Message = Text(MESSAGE_MAX);

/// The fields of the manual price form, in the order of the page.
pub const Field = enum(u8) { provider, model, input, output, cache_read, cache_write };

const FIELD_TITLES = [_][]const u8{
    "Provider",
    "Model",
    "Input $/M",
    "Output $/M",
    "Cache read $/M",
    "Cache write $/M",
};
const FIELD_PLACEHOLDERS = [_][]const u8{
    "Provider name",
    "Model name",
    "Required",
    "Required",
    "Optional",
    "Optional",
};
const FIELD_TAGS = [_][]const u8{
    "usage_ov_provider",
    "usage_ov_model",
    "usage_ov_input",
    "usage_ov_output",
    "usage_ov_cache_read",
    "usage_ov_cache_write",
};

const FIELDS = @typeInfo(Field).@"enum".field_names.len;

/// A manual price that passed the checks of the form.
const Rates = struct {
    input: f64,
    output: f64,
    cache_read: ?f64,
    cache_write: ?f64,
};

pub const OverridesState = enum(u8) { idle, requested, ready, failed };

shown: bool = false,
/// The page is a tab of the center, not a modal.
popped: bool = false,
chart_style: ChartStyle = .bars,
surface_action: SurfaceAction = .none,
scope: wire.UsageScope = .global,
window: wire.UsageWindow = .d30,
group_by: wire.UsageGroupBy = .model,
tab: UsageTab = .cost,
include_subagents: bool = true,
/// Empty: all providers.
provider: Name = .{},
providers: [PROVIDERS_MAX]Name = undefined,
providers_len: u8 = 0,

fetch: Fetch = .idle,
/// Owns the strings of `summary`; null before the first reply.
summary_arena: ?std.heap.ArenaAllocator = null,
summary: wire.XUsageSummaryResult = .{},
/// The wall time of the last reply: the limits count their reset times from it.
fetched_at_ms: i64 = 0,
failure: Message = .{},
/// The result of the last price update.
status: Message = .{},
refresh_prices: bool = false,
/// Set by the status bar Usage popover when it needs a summary fetch from the host.
popover_requested: bool = false,

overrides_open: bool = false,
overrides_state: OverridesState = .idle,
overrides_arena: ?std.heap.ArenaAllocator = null,
overrides: []const wire.XPriceOverrideRow = &.{},
override_call: ?wire.XPriceOverrideAction = null,
pending_provider: Name = .{},
pending_model: Name = .{},
pending_rates: Rates = .{ .input = 0, .output = 0, .cache_read = null, .cache_write = null },
form: [FIELDS]Name = @splat(.{}),
form_error: Message = .{},
override_status: Message = .{},
model_dialog: ModelDialog = .{},

pub fn deinit(page: *UsagePage) void {
    if (page.summary_arena) |*arena| arena.deinit();
    if (page.overrides_arena) |*arena| arena.deinit();
    page.model_dialog.deinit();
    page.* = undefined;
}

/// True when the page waits for a host call.
pub fn wants_call(page: *const UsagePage) bool {
    return page.fetch == .requested or page.override_call != null or page.refresh_prices or
        page.popover_requested or
        (page.model_dialog.open and page.model_dialog.fetch == .requested);
}

/// Opens the standalone Usage screen, optionally switching scope, and always requests a fresh
/// summary so current prices apply immediately on entry.
pub fn modal_max_size(m: *const titan.Metrics) titan.metrics.Size {
    return .{
        .width = m.px(MODAL_MAX_W, m.modal_max.width),
        .height = m.px(MODAL_MAX_H, m.modal_max.height),
    };
}

pub fn open(page: *UsagePage, scope: ?wire.UsageScope, ctx: *titan.Context) void {
    page.shown = true;
    page.surface_action = .none;
    page.overrides_open = false;
    page.model_dialog.deinit();
    if (scope) |next| {
        page.scope = next;
        page.normalize_group_by();
    }
    page.request(ctx);
}

/// Switches to `scope`, opens the screen, and requests a fresh summary from the host.
pub fn open_scope(page: *UsagePage, scope: wire.UsageScope, ctx: *titan.Context) void {
    page.open(scope, ctx);
}

/// Returns whether the Usage dashboard is hosted as a modal dialog or a center pane tab.
pub fn surface_mode(page: *const UsagePage) SurfaceMode {
    return if (page.popped) .center_tab else .modal;
}

/// Switches the hosting surface between `.modal` and `.center_tab` without losing filter state.
pub fn set_surface_mode(page: *UsagePage, mode: SurfaceMode) void {
    page.popped = mode == .center_tab;
}

/// Consumes any pending surface transition or cross-utility navigation request.
pub fn take_surface_action(page: *UsagePage) SurfaceAction {
    const action = page.surface_action;
    page.surface_action = .none;
    return action;
}

/// Draws the Usage dashboard inside its centered modal dialog shell when in `.modal` mode.
pub fn draw_modal(
    page: *UsagePage,
    ctx: *titan.Context,
    inset_px: f32,
) Error!titan.components.Dialog.Result {
    var closed_modal = false;
    const modal = titan.components.Dialog.new()
        .inset(inset_px)
        .max_size(modal_max_size(&ctx.metrics))
        .padding(.none)
        .tag("usage_screen")
        .close_on_escape(false);
    const result = try modal.begin(
        ctx,
        @src(),
        if (page.popped) &closed_modal else &page.shown,
    );
    if (result.card != null) {
        defer modal.end(ctx);
        try page.draw(ctx, result.size.width);
    }
    return result;
}

/// Closes the standalone Usage screen back to the chat workspace.
pub fn close(page: *UsagePage, ctx: *titan.Context) void {
    page.shown = false;
    page.surface_action = .close;
    page.overrides_open = false;
    page.model_dialog.deinit();
    ctx.focus = .none;
    ctx.refresh(@src());
}

/// Opens the Model Detail Dialog for a breakdown row and requests its per-model series.
pub fn open_model_dialog(
    page: *UsagePage,
    row: wire.XUsageBreakdownRow,
    cost_share: f64,
    ctx: *titan.Context,
) void {
    page.model_dialog.deinit();
    page.model_dialog.open = true;
    page.model_dialog.key.set(row.key);
    page.model_dialog.label.set(if (row.label.len > 0) row.label else row.key);
    page.model_dialog.provider.set(row.provider);
    page.model_dialog.totals = row.totals;
    page.model_dialog.cost = row.cost;
    page.model_dialog.cost_share = cost_share;
    page.model_dialog.fetch = .requested;
    ctx.refresh(@src());
}

/// Returns the pending per-model summary query once for the link loop.
pub fn take_model_fetch(page: *UsagePage) ?ModelQuery {
    if (!page.model_dialog.open or page.model_dialog.fetch != .requested) return null;
    page.model_dialog.fetch = .loading;
    return .{
        .scope = page.scope,
        .window = page.window,
        .include_subagents = page.include_subagents,
        .provider = if (page.model_dialog.provider.len == 0)
            null
        else
            page.model_dialog.provider.get(),
        .model = page.model_dialog.label.get(),
    };
}

/// Stores the per-model summary reply for the open `UsageModelDialog`.
pub fn set_model_summary(
    page: *UsagePage,
    arena: std.heap.ArenaAllocator,
    summary: wire.XUsageSummaryResult,
) void {
    if (page.model_dialog.arena) |*old| old.deinit();
    page.model_dialog.arena = arena;
    page.model_dialog.summary = summary;
    page.model_dialog.fetch = .ready;
}

pub fn set_model_failed(page: *UsagePage) void {
    page.model_dialog.fetch = .failed;
}

fn open_overrides_modal(page: *UsagePage, ctx: *titan.Context) void {
    page.overrides_open = true;
    if (page.overrides_state == .idle and page.override_call == null) {
        page.overrides_state = .requested;
        page.override_call = .list;
    }
    ctx.refresh(@src());
}

fn normalize_group_by(page: *UsagePage) void {
    if (page.window == .h24) {
        if (page.group_by == .day) {
            page.group_by = .hour;
            return;
        }
    } else {
        if (page.group_by == .hour) {
            page.group_by = .day;
            return;
        }
    }
    const allowed = groups_for(page.window);
    for (allowed) |group| {
        if (group == page.group_by) return;
    }
    page.group_by = .model;
}

fn groups_for(window: wire.UsageWindow) []const wire.UsageGroupBy {
    return if (window == .h24) &GROUPS_HOUR else &GROUPS_DAY;
}

fn group_labels_for(window: wire.UsageWindow) []const []const u8 {
    return if (window == .h24) &GROUP_LABELS_HOUR else &GROUP_LABELS_DAY;
}

fn request(page: *UsagePage, ctx: *titan.Context) void {
    page.fetch = .requested;
    ctx.refresh(@src());
}

/// The filters of the summary the page asks for, once.
pub fn take_fetch(page: *UsagePage) ?Query {
    if (page.fetch != .requested) return null;
    page.fetch = .loading;
    return .{
        .scope = page.scope,
        .window = page.window,
        .group_by = page.group_by,
        .include_subagents = page.include_subagents,
        .provider = if (page.provider.len == 0) null else page.provider.get(),
    };
}

/// Keeps a reply and the arena that owns it.
pub fn set_summary(
    page: *UsagePage,
    arena: std.heap.ArenaAllocator,
    summary: wire.XUsageSummaryResult,
    now_ms: i64,
) void {
    if (page.summary_arena) |*old| old.deinit();
    page.summary_arena = arena;
    page.summary = summary;
    page.fetched_at_ms = now_ms;
    page.fetch = .ready;
    for (summary.providers) |name| page.add_provider(name);
}

pub fn set_failed(page: *UsagePage, message: []const u8) void {
    page.fetch = .failed;
    page.failure.set(if (message.len > 0) message else "The host did not send usage");
}

/// No session runs: the host reads usage through a session's runner.
pub fn set_no_session(page: *UsagePage) void {
    page.fetch = .no_session;
}

fn add_provider(page: *UsagePage, name: []const u8) void {
    if (name.len == 0) return;
    for (page.providers[0..page.providers_len]) |*known| {
        if (std.mem.eql(u8, known.get(), name)) return;
    }
    if (page.providers_len >= PROVIDERS_MAX) return;
    page.providers[page.providers_len] = .{};
    page.providers[page.providers_len].set(name);
    page.providers_len += 1;
}

/// The manual price call the page asks for, once. The caller sets `session`.
pub fn take_override_call(page: *UsagePage) ?wire.XUsagePriceOverrideParams {
    const action = page.override_call orelse return null;
    page.override_call = null;
    return switch (action) {
        .list => .{ .session = "", .action = .list },
        .delete => .{
            .session = "",
            .action = .delete,
            .provider = page.pending_provider.get(),
            .model = page.pending_model.get(),
        },
        .set => .{
            .session = "",
            .action = .set,
            .provider = page.pending_provider.get(),
            .model = page.pending_model.get(),
            .input = page.pending_rates.input,
            .output = page.pending_rates.output,
            .cache_read = page.pending_rates.cache_read,
            .cache_write = page.pending_rates.cache_write,
        },
    };
}

/// Keeps the list of manual prices and the arena that owns it.
pub fn set_overrides(
    page: *UsagePage,
    arena: std.heap.ArenaAllocator,
    overrides: []const wire.XPriceOverrideRow,
) void {
    if (page.overrides_arena) |*old| old.deinit();
    page.overrides_arena = arena;
    page.overrides = overrides;
    page.overrides_state = .ready;
}

/// A set or a delete is done: list the prices again and read the summary with them.
pub fn override_done(page: *UsagePage, action: wire.XPriceOverrideAction, deleted: bool) void {
    switch (action) {
        .list => return,
        .set => {
            page.override_status.print("Saved the price of {s}", .{page.pending_model.get()});
            for (&page.form) |*field| field.len = 0;
        },
        .delete => if (deleted) {
            page.override_status.print("Deleted the price of {s}", .{page.pending_model.get()});
        } else {
            page.override_status.print("No price of {s} to delete", .{page.pending_model.get()});
        },
    }
    page.overrides_state = .requested;
    page.override_call = .list;
    page.fetch = .requested;
}

pub fn override_failed(page: *UsagePage, message: []const u8) void {
    page.overrides_state = .failed;
    page.override_status.set(if (message.len > 0) message else "Could not update manual prices");
}

/// True once when a price catalog refresh was asked for.
pub fn take_price_refresh(page: *UsagePage) bool {
    if (!page.refresh_prices) return false;
    page.refresh_prices = false;
    return true;
}

pub fn prices_refreshed(page: *UsagePage, result: wire.XUsagePriceRefreshResult) void {
    var rows: u32 = 0;
    var failure: []const u8 = "";
    for ([_]?wire.XPriceSourceRefresh{ result.primary, result.secondary }) |found| {
        const source = found orelse continue;
        rows += source.rows_written;
        if (source.failure) |text| failure = text;
    }
    if (result.skipped) {
        page.status.set("The prices are recent: nothing to update");
    } else if (!result.any_ok) {
        page.status.print("Cannot update the prices: {s}", .{failure});
    } else if (failure.len > 0) {
        page.status.print("Updated {d} rows; fallback failed: {s}", .{ rows, failure });
    } else {
        page.status.print("Updated {d} price rows", .{rows});
    }
    page.fetch = .requested;
}

pub fn price_refresh_failed(page: *UsagePage, message: []const u8) void {
    page.status.set(if (message.len > 0) message else "Could not update model prices");
}

/// Metrics-derived proportions for the standalone Usage screen (all sizes scale with `line`).
const Layout = struct {
    max_col: f32,
    inner_width: f32,
    header_min_h: f32,
    action_side: f32,
    scope_select_w: f32,
    provider_select_w: f32,
    hero_left_w: f32,
    dot_side: f32,
    share_bar_h: f32,
    share_bar_gap: f32,
    share_seg_min: f32,
    share_bar_min_w: f32,
    share_bar_max_w: f32,
    row_bar_w: f32,
    col_rank_w: f32,
    col_cost_w: f32,
    col_share_w: f32,
    col_tokens_w: f32,
    single_row_header: bool,
    stacked_controls_header: bool,
    wide_window_labels: bool,
    wide_hero: bool,
    totals_cols: usize,
    legend_per_row: usize,
    wide_table: bool,

    fn of(ctx: *const titan.Context, panel_width: f32) Layout {
        const m = &ctx.metrics;
        const em = m.line;
        const width = if (panel_width > 0) panel_width else m.size.width;
        const scaled_col = m.px(MODAL_MAX_W, m.modal_max.width);
        const side_margins = m.px(48, 2);
        const inner_width = @max(em * 9, @min(width, scaled_col) - side_margins);
        return .{
            .max_col = MODAL_MAX_W,
            .inner_width = inner_width,
            .header_min_h = em * 2.2,
            .action_side = IconButton.side_of(m, .default),
            .scope_select_w = m.control_width(.short),
            .provider_select_w = m.control_width(.medium),
            .hero_left_w = em * 13.8,
            .dot_side = m.px(8, 1),
            .share_bar_h = m.px(8, 1),
            .share_bar_gap = m.px(2, 0),
            .share_seg_min = m.px(4, 1),
            .share_bar_min_w = em * 2,
            .share_bar_max_w = @min(inner_width, em * 26),
            .row_bar_w = m.control_width(.medium),
            .col_rank_w = em * 1.4,
            .col_cost_w = em * 4.4,
            .col_share_w = em * 3.4,
            .col_tokens_w = em * 4.2,
            .single_row_header = width >= em * 40,
            .stacked_controls_header = width < em * 23,
            .wide_window_labels = width >= em * 53,
            .wide_hero = inner_width >= em * 30,
            .totals_cols = if (inner_width >= em * 28)
                5
            else if (inner_width >= em * 18)
                3
            else
                2,
            .legend_per_row = if (inner_width >= em * 26)
                5
            else if (inner_width >= em * 16)
                3
            else
                2,
            .wide_table = inner_width >= em * 26,
        };
    }
};

/// Draws the standalone Usage screen inside a host panel of width `panel_width`.
pub fn draw(page: *UsagePage, ctx: *titan.Context, panel_width: f32) Error!void {
    if (page.fetch == .idle) page.fetch = .requested;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const layout = Layout.of(ctx, panel_width);
    const root = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("usage_root")
        .flex_col().w_full().h_full().fill_override(tokens.canvas));
    defer root.end(ctx);

    try page.draw_header(ctx, layout);
    if (!page.shown) return;

    _ = try PageColumn.new()
        .tag("usage_scroll")
        .content_tag("usage_column")
        .max_width(layout.max_col)
        .begin(ctx, @src());
    defer PageColumn.end(ctx);

    try page.draw_body(ctx, layout);
    if (page.model_dialog.open) try page.draw_model_dialog(ctx, layout);
    if (page.overrides_open) try page.draw_overrides_modal(ctx);
}

fn draw_header(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const header = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("usage_header")
        .flex_col().w_full().min_h(layout.header_min_h).px(.lg).py(.sm).gap(.sm)
        .fill_override(tokens.canvas)
        .border(.hairline).border_sides(BOTTOM_BORDER).border_override(tokens.border_soft));
    defer header.end(ctx);
    if (layout.single_row_header) {
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        defer row.end(ctx);
        try page.draw_header_title(ctx);
        try page.draw_header_pickers(ctx, layout);
        try titan.spacer(ctx, @src(), .none);
        try page.draw_header_right(ctx, layout);
    } else if (layout.stacked_controls_header) {
        const top = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_header_title(ctx);
        try titan.spacer(ctx, @src(), .none);
        try page.draw_header_actions(ctx, layout);
        top.end(ctx);

        const pickers = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_header_pickers(ctx, layout);
        pickers.end(ctx);

        const win_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_window_control(ctx, false);
        win_row.end(ctx);

        const tab_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_tab_control(ctx);
        tab_row.end(ctx);
    } else {
        const top = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_header_title(ctx);
        try page.draw_header_pickers(ctx, layout);
        try titan.spacer(ctx, @src(), .none);
        try page.draw_header_actions(ctx, layout);
        top.end(ctx);

        const bottom = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_window_control(ctx, false);
        try titan.spacer(ctx, @src(), .none);
        try page.draw_tab_control(ctx);
        bottom.end(ctx);
    }
}

fn draw_header_title(page: *UsagePage, ctx: *titan.Context) Error!void {
    _ = page;
    _ = try titan.label(ctx, @src(), "Usage", .{
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
        .wrap = .none,
    });
}

fn draw_header_pickers(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    if (!layout.stacked_controls_header) {
        _ = try titan.label(ctx, @src(), "/", .{ .role = .small, .color = .muted, .wrap = .none });
    }
    var scope_sel: u32 = @backingInt(page.scope);
    if ((try titan.components.Select.new(&scope_sel, &SCOPE_MENU_LABELS)
        .tag("usage_scope")
        .accessible_label("Scope")
        .width(layout.scope_select_w)
        .show(ctx, @src())).changed and scope_sel < SCOPE_MENU_LABELS.len)
    {
        if (scope_sel == SCOPE_MENU_LABELS.len - 1) {
            page.open_overrides_modal(ctx);
        } else {
            page.scope = std.enums.values(wire.UsageScope)[scope_sel];
            page.normalize_group_by();
            page.request(ctx);
        }
    }
    _ = try titan.label(ctx, @src(), "/", .{ .role = .small, .color = .muted, .wrap = .none });
    var items: [PROVIDERS_MAX + 1][]const u8 = undefined;
    items[0] = "All providers";
    var prov_sel: u32 = 0;
    for (page.providers[0..page.providers_len], 1..) |*name, at| {
        items[at] = provider_presentation(name.get(), &ctx.options.theme).label;
        if (std.mem.eql(u8, name.get(), page.provider.get())) prov_sel = @intCast(at);
    }
    if ((try titan.components.Select.new(&prov_sel, items[0 .. page.providers_len + 1])
        .tag("usage_provider")
        .accessible_label("Provider")
        .width(layout.provider_select_w)
        .show(ctx, @src())).changed and prov_sel <= page.providers_len)
    {
        page.provider.set(if (prov_sel == 0) "" else page.providers[prov_sel - 1].get());
        page.request(ctx);
    }
}

fn draw_header_right(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    try page.draw_window_control(ctx, layout.wide_window_labels);
    try page.draw_tab_control(ctx);
    try page.draw_header_actions(ctx, layout);
}

fn draw_subtle_segmented(
    ctx: *titan.Context,
    comptime src: std.lang.SourceLocation,
    selected: *u32,
    labels: []const []const u8,
    tag: []const u8,
) Error!bool {
    const group = try elements.open(ctx).begin_and_close(ctx, div().at(src).tag(tag)
        .semantic(.segmented)
        .flex_row().items_center().gap(.xs));
    defer group.end(ctx);
    var changed = false;
    for (labels, 0..) |text_label, at| {
        const active = selected.* == at;
        var item_tag: Message = .{};
        item_tag.print("{s}.{d}", .{ tag, at });
        const fired = try titan.Button.draw(ctx, src, text_label, .{
            .key = .{ .number = at },
            .tag = item_tag.get(),
            .variant = .subtle,
            .size = .medium,
            .role = .small,
            .on = active,
        });
        if (fired and !active) {
            selected.* = @intCast(at);
            changed = true;
        }
    }
    return changed;
}

fn draw_window_control(page: *UsagePage, ctx: *titan.Context, wide_labels: bool) Error!void {
    var selected: u32 = 2; // default d30
    for (WINDOWS, 0..) |win, at| {
        if (win == page.window) selected = @intCast(at);
    }
    const labels = if (wide_labels) &WINDOW_LABELS_WIDE else &WINDOW_LABELS_COMPACT;
    if (try draw_subtle_segmented(ctx, @src(), &selected, labels, "usage_window")) {
        if (selected < WINDOWS.len) {
            page.window = WINDOWS[selected];
            page.normalize_group_by();
            page.request(ctx);
        }
    }
}

fn draw_tab_control(page: *UsagePage, ctx: *titan.Context) Error!void {
    var selected: u32 = @backingInt(page.tab);
    if (try draw_subtle_segmented(ctx, @src(), &selected, &TAB_LABELS, "usage_tab")) {
        page.tab = std.enums.values(UsageTab)[selected];
        page.request(ctx);
    }
}

fn draw_header_actions(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    if (layout.single_row_header and try titan.Button.draw(ctx, @src(), "Profiler", .{
        .tag = "usage_open_profiler",
        .variant = .subtle,
        .size = .medium,
        .role = .small,
    })) {
        page.surface_action = .open_profiler;
        ctx.refresh(@src());
    }
    if (try IconButton.button(ctx, @src(), .refresh, .{
        .shape = .action,
        .side = layout.action_side,
        .tag = "usage_refresh",
        .tooltip_text = "Refresh",
        .accessible_label = "Refresh usage",
    })) {
        page.request(ctx);
    }
    const was_popped = page.popped;
    try page_tabs.pop_button(ctx, &page.popped, "usage_pop_out");
    if (page.popped != was_popped) {
        page.surface_action = if (page.popped) .expand_to_tab else .pop_to_modal;
    }
    // The tab of a popped page has the close button.
    if (page.popped) return;
    if (try IconButton.button(ctx, @src(), .close, .{
        .shape = .action,
        .side = layout.action_side,
        .tag = "usage_close",
        .tooltip_text = "Close (Esc)",
        .accessible_label = "Close usage",
    })) {
        page.close(ctx);
    }
}

fn draw_body(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    if (page.scope == .session) {
        const sub = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm).pb(.sm));
        if (try titan.Toggle.draw(ctx, @src(), "Include subagents", &page.include_subagents, .{
            .tag = "usage_subagents",
        })) page.request(ctx);
        sub.end(ctx);
    }

    switch (page.fetch) {
        .no_session => {
            _ = try EmptyState.new("Open a session to see usage")
                .description("The host reads usage through a session.")
                .tag("usage_no_session")
                .show(ctx, @src());
            return;
        },
        .failed => {
            if (try EmptyState.failure("Cannot read the usage")
                .description(page.failure.get())
                .variant(.compact)
                .tag("usage_error")
                .action_tag("usage_retry")
                .show(ctx, @src())) page.request(ctx);
        },
        .idle, .requested, .loading, .ready => {},
    }
    if (page.summary_arena == null) {
        if (page.fetch != .failed) {
            try LoadingRow.show(ctx, @src(), "Reading usage…", .{ .tag = "usage_loading" });
        }
        return;
    }

    switch (page.tab) {
        .cost => try page.draw_metric_view(ctx, .cost, layout),
        .tokens => try page.draw_metric_view(ctx, .tokens, layout),
        .limits => try page.draw_limits(ctx),
    }
}

const Metric = enum { cost, tokens };

const ProviderRollup = struct {
    name: []const u8,
    cost: f64 = 0,
    tokens: u64 = 0,
    sessions: u64 = 0,

    fn metric_value(item: ProviderRollup, metric: Metric) f64 {
        return switch (metric) {
            .cost => item.cost,
            .tokens => @floatFromInt(item.tokens),
        };
    }

    fn less_desc(metric: Metric, a: ProviderRollup, b: ProviderRollup) bool {
        return a.metric_value(metric) > b.metric_value(metric);
    }
};

fn build_provider_rollups(
    summary: wire.XUsageSummaryResult,
    metric: Metric,
    out: *[chart.SERIES_MAX]ProviderRollup,
) []const ProviderRollup {
    var len: usize = 0;
    if (summary.daily.len > 0) {
        for (summary.daily) |point| {
            const name = if (point.provider.len > 0) point.provider else "Unknown";
            const slot = find_rollup(out[0..len], name) orelse blk: {
                if (len < chart.SERIES_MAX) {
                    out[len] = .{ .name = name };
                    len += 1;
                    break :blk len - 1;
                }
                out[chart.SERIES_MAX - 1].name = "Other";
                break :blk chart.SERIES_MAX - 1;
            };
            out[slot].cost += point.cost_usd;
            out[slot].tokens += point.total_tokens;
        }
    } else {
        for (summary.rows) |row| {
            const name = if (row.provider.len > 0) row.provider else "Unknown";
            const slot = find_rollup(out[0..len], name) orelse blk: {
                if (len < chart.SERIES_MAX) {
                    out[len] = .{ .name = name };
                    len += 1;
                    break :blk len - 1;
                }
                out[chart.SERIES_MAX - 1].name = "Other";
                break :blk chart.SERIES_MAX - 1;
            };
            out[slot].cost += row.cost.total;
            out[slot].tokens += row.totals.total_tokens;
        }
    }
    if (len == 1) {
        out[0].sessions = summary.totals.sessions_count;
    } else if (len > 1) {
        for (summary.rows) |row| {
            const name = if (row.provider.len > 0) row.provider else "Unknown";
            if (find_rollup(out[0..len], name)) |slot| {
                out[slot].sessions += row.sessions_count;
            }
        }
        if (summary.totals.sessions_count > 0) {
            for (out[0..len]) |*item| {
                item.sessions = @min(item.sessions, summary.totals.sessions_count);
            }
        }
    }
    std.mem.sort(ProviderRollup, out[0..len], metric, ProviderRollup.less_desc);
    return out[0..len];
}

fn find_rollup(items: []const ProviderRollup, name: []const u8) ?usize {
    for (items, 0..) |item, at| {
        if (std.mem.eql(u8, item.name, name)) return at;
    }
    return null;
}

const ProviderStyle = struct {
    label: []const u8,
    color: titan.command.Rgba,
};

fn provider_presentation(raw: []const u8, theme: *const titan.command.Theme) ProviderStyle {
    const tokens = titan.themes.tokens_of(theme);
    if (std.ascii.eqlIgnoreCase(raw, "claude") or
        std.ascii.eqlIgnoreCase(raw, "claude_code") or
        std.ascii.eqlIgnoreCase(raw, "claude-code") or
        std.ascii.eqlIgnoreCase(raw, "claude-subscription") or
        std.ascii.eqlIgnoreCase(raw, "anthropic"))
    {
        return .{ .label = "Claude Code", .color = tokens.accent };
    }
    if (std.ascii.eqlIgnoreCase(raw, "antigravity")) {
        return .{ .label = "Antigravity", .color = tokens.purple };
    }
    if (std.ascii.eqlIgnoreCase(raw, "aws-bedrock") or
        std.ascii.eqlIgnoreCase(raw, "bedrock"))
    {
        return .{ .label = "AWS Bedrock", .color = tokens.tool };
    }
    if (std.ascii.eqlIgnoreCase(raw, "pi")) {
        return .{ .label = "Pi", .color = tokens.tool };
    }
    if (std.ascii.eqlIgnoreCase(raw, "opencode")) {
        return .{ .label = "OpenCode", .color = tokens.ink_id };
    }
    if (std.ascii.eqlIgnoreCase(raw, "cursor")) {
        return .{ .label = "Cursor", .color = tokens.success };
    }
    if (std.ascii.eqlIgnoreCase(raw, "codex") or
        std.ascii.eqlIgnoreCase(raw, "openai") or
        std.ascii.eqlIgnoreCase(raw, "openai-chatgpt") or
        std.ascii.eqlIgnoreCase(raw, "openai_chatgpt"))
    {
        return .{ .label = "Codex", .color = tokens.ink_id };
    }
    if (std.ascii.eqlIgnoreCase(raw, "grok") or std.ascii.eqlIgnoreCase(raw, "xai")) {
        return .{ .label = "Grok Build", .color = tokens.warning };
    }
    if (std.ascii.eqlIgnoreCase(raw, "muse")) {
        return .{ .label = "Muse Code", .color = tokens.purple };
    }
    const fallback_palette = [_]titan.command.Rgba{
        tokens.accent,
        tokens.purple,
        tokens.tool,
        tokens.ink_id,
        tokens.success,
        tokens.warning,
    };
    var hash: usize = 0;
    for (raw) |c| hash = hash *% 31 +% c;
    return .{
        .label = if (raw.len > 0) raw else "Unknown",
        .color = fallback_palette[hash % fallback_palette.len],
    };
}

fn draw_metric_view(
    page: *UsagePage,
    ctx: *titan.Context,
    metric: Metric,
    layout: Layout,
) Error!void {
    var rollup_buf: [chart.SERIES_MAX]ProviderRollup = undefined;
    const rollups = build_provider_rollups(page.summary, metric, &rollup_buf);

    // 1. 2-column Hero: total + providers left, smooth curved Daily area chart right.
    try page.draw_hero(ctx, metric, rollups, layout);

    // 2. Flat horizontal Totals strip.
    try page.draw_totals_strip(ctx, metric, layout);

    // 3. Slim rounded Cost-by-type / Tokens-by-type pill bar + legend.
    try page.draw_type_share(ctx, metric, layout);

    // 4. Breakdown table with Model | Day toggle.
    try page.draw_breakdown(ctx, metric, rollups, layout);

    // 5. Optional unlisted models notice.
    if (page.summary.unlisted_models.len > 0) {
        try Gap.put_h(ctx, @src(), ctx.metrics.gap(.lg));
        try page.draw_unlisted_notice(ctx, layout);
    }
}

/// The mark that ties a name to its color in a chart or a share bar.
fn color_dot(
    ctx: *titan.Context,
    src: std.lang.SourceLocation,
    key: titan.id.Key,
    color: titan.command.Rgba,
    layout: Layout,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().with_id(try ctx.make_id(src, key))
        .w(.{ .fixed = layout.dot_side }).h(.{ .fixed = layout.dot_side })
        .rounded(.pill).fill_override(color));
}

/// Pure flat editorial metric readout on canvas (zero boxed card background or radius).
fn draw_flat_stat(
    ctx: *titan.Context,
    comptime src: std.lang.SourceLocation,
    label: []const u8,
    value: []const u8,
    opts: struct {
        key: titan.id.Key = .none,
        tag: []const u8 = "",
        detail: []const u8 = "",
        value_role: titan.metrics.TextRole = .h3,
        value_color: titan.command.ColorToken = .strong,
        detail_color: titan.command.ColorToken = .muted,
        grow: bool = true,
    },
) Error!void {
    const id = try ctx.make_id(src, opts.key);
    const box = try elements.open(ctx).begin_and_close(ctx, if (opts.grow)
        div().with_id(id).tag(opts.tag).semantic(.group)
            .flex_col().flex_1().min_w(0).gap(.xs)
    else
        div().with_id(id).tag(opts.tag).semantic(.group)
            .flex_col().w_full().gap(.xs));
    defer box.end(ctx);
    if (label.len > 0) {
        _ = try titan.label(ctx, @src(), label, .{
            .key = opts.key,
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    _ = try titan.label(ctx, @src(), value, .{
        .key = opts.key,
        .role = opts.value_role,
        .color = opts.value_color,
        .mods = .{ .bold = true },
        .wrap = .none,
    });
    if (opts.detail.len > 0) {
        _ = try titan.label(ctx, @src(), opts.detail, .{
            .key = opts.key,
            .role = .small,
            .color = opts.detail_color,
        });
    }
}

fn draw_hero(
    page: *UsagePage,
    ctx: *titan.Context,
    metric: Metric,
    rollups: []const ProviderRollup,
    layout: Layout,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const hero = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).tag("usage_hero").flex_row().w_full().gap(.lg).items_start()
    else
        div().at(@src()).tag("usage_hero").flex_col().w_full().gap(.lg));
    defer hero.end(ctx);

    // Left column (~276 px when wide): pure canvas hero headline + clickable provider filter rows.
    const left = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).tag("usage_hero_left").flex_col()
            .w(.{ .fixed = layout.hero_left_w }).gap(.md)
    else
        div().at(@src()).tag("usage_hero_left").flex_col().w_full().gap(.md));
    {
        const summary = page.summary;
        var val_buf: [format.TEXT_MAX]u8 = undefined;
        var sav_buf: [format.TEXT_MAX]u8 = undefined;
        var subtitle: Message = .{};
        const sess_word: []const u8 = if (summary.totals.sessions_count == 1)
            "session"
        else
            "sessions";
        switch (metric) {
            .cost => {
                if (summary.totals.sessions_count > 0 or summary.totals.model_calls == 0) {
                    subtitle.print("{d} {s} · API estimate", .{
                        summary.totals.sessions_count,
                        sess_word,
                    });
                } else {
                    subtitle.print("{d} calls · API estimate", .{summary.totals.model_calls});
                }
                const total = format.money(&val_buf, summary.cost.total);
                try draw_flat_stat(ctx, @src(), "", total, .{
                    .tag = "usage_kpi_cost",
                    .detail = subtitle.get(),
                    .value_role = .h1,
                    .grow = false,
                });
                if (summary.cost.cache_savings >= 0.005) {
                    const gross = summary.cost.total + summary.cost.cache_savings;
                    const saved_pct: f64 = if (gross > 0)
                        (summary.cost.cache_savings / gross) * 100.0
                    else
                        0;
                    var sav_line: Message = .{};
                    sav_line.print("{d:.0}% saved by cache ({s})", .{
                        saved_pct,
                        format.money(&sav_buf, summary.cost.cache_savings),
                    });
                    _ = try titan.label(ctx, @src(), sav_line.get(), .{
                        .role = .small,
                        .color = .success,
                        .wrap = .none,
                    });
                }
            },
            .tokens => {
                subtitle.print("{d} calls · {d} {s}", .{
                    summary.totals.model_calls,
                    summary.totals.sessions_count,
                    sess_word,
                });
                const total = format.tokens(&val_buf, summary.totals.total_tokens);
                try draw_flat_stat(ctx, @src(), "", total, .{
                    .tag = "usage_kpi_tokens",
                    .detail = subtitle.get(),
                    .value_role = .h1,
                    .grow = false,
                });
            },
        }

        if (rollups.len > 0) {
            const list = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .tag("usage_providers").flex_col().w_full().gap(.xs));
            defer list.end(ctx);

            var total_val: f64 = 0;
            for (rollups) |item| total_val += item.metric_value(metric);

            const active_filter = page.provider.get();
            for (rollups, 0..) |item, at| {
                const row_val = item.metric_value(metric);
                const frac = if (total_val > 0) row_val / total_val else 0;
                var amt_buf: [format.TEXT_MAX]u8 = undefined;
                var pct_buf: [format.TEXT_MAX]u8 = undefined;
                var other_buf: [format.TEXT_MAX]u8 = undefined;
                var share_line: Message = .{};
                switch (metric) {
                    .cost => share_line.print("{s} of cost · {s} tokens", .{
                        format.percent(&pct_buf, frac),
                        format.tokens(&other_buf, item.tokens),
                    }),
                    .tokens => share_line.print("{s} of tokens · {s}", .{
                        format.percent(&pct_buf, frac),
                        format.money(&other_buf, item.cost),
                    }),
                }
                const style = provider_presentation(item.name, &ctx.options.theme);
                const selected = active_filter.len > 0 and
                    std.mem.eql(u8, active_filter, item.name);
                const dimmed = active_filter.len > 0 and !selected;
                const key: titan.id.Key = .{ .number = at };
                const item_id = try ctx.make_id(@src(), key);
                const item_hit = try titan.element.interact(
                    ctx,
                    @src(),
                    item_id,
                    .{ .click = true },
                );
                const item_box = try elements.open(ctx).begin_and_close(ctx, blk: {
                    var el = div().with_id(item_id).hit(item_hit)
                        .flex_col().w_full().px(.xs).py(.xs).gap(.xs).rounded(.chip)
                        .hover(.{ .bg = .hover });
                    if (selected) el = el.fill_override(tokens.selection);
                    break :blk el;
                });
                const row_id = try ctx.make_id(@src(), key);
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).flex_row().w_full().items_center().gap(.sm),
                );
                try color_dot(ctx, @src(), key, style.color, layout);
                _ = try titan.label(ctx, @src(), style.label, .{
                    .key = key,
                    .role = .ui,
                    .color = if (dimmed) .muted else .strong,
                    .mods = .{ .bold = !dimmed },
                    .wrap = .none,
                });
                if (item.sessions > 0) {
                    var sess_msg: Message = .{};
                    sess_msg.print("{d} {s}", .{
                        item.sessions,
                        if (item.sessions == 1) "session" else "sessions",
                    });
                    _ = try titan.label(ctx, @src(), sess_msg.get(), .{
                        .key = key,
                        .role = .small,
                        .color = .faint_text,
                        .wrap = .none,
                    });
                }
                try titan.spacer(ctx, @src(), key);
                _ = try titan.label(ctx, @src(), amount_text(&amt_buf, metric, row_val), .{
                    .key = key,
                    .role = .ui,
                    .color = if (dimmed) .muted else .strong,
                    .mods = .{ .bold = !dimmed },
                    .wrap = .none,
                });
                row.end(ctx);

                // Left-aligned share + tokens subtitle directly under the provider name.
                const sub_id = try ctx.make_id(@src(), key);
                const sub_row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(sub_id).flex_row().w_full().items_center(),
                );
                _ = try titan.label(ctx, @src(), share_line.get(), .{
                    .key = key,
                    .role = .small,
                    .color = if (dimmed) .faint_text else .muted,
                    .wrap = .none,
                });
                sub_row.end(ctx);
                item_box.end(ctx);

                const is_other = std.mem.eql(u8, item.name, "Other");
                if (item_hit.fired() and item.name.len > 0 and !is_other) {
                    page.provider.set(if (selected) "" else item.name);
                    page.request(ctx);
                }
            }
        }
    }
    left.end(ctx);

    // Right column (flex grow): Daily/Hourly stacked bars or smooth curved multi-series area chart.
    const right = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).tag("usage_hero_right").flex_col().flex_1().min_w(0).gap(.sm)
    else
        div().at(@src()).tag("usage_hero_right").flex_col().w_full().gap(.sm));
    defer right.end(ctx);

    try page.draw_daily(ctx, metric, rollups, layout);
}

fn draw_totals_strip(
    page: *UsagePage,
    ctx: *titan.Context,
    metric: Metric,
    layout: Layout,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const totals = page.summary.totals;
    const cost = page.summary.cost;

    const section = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("usage_totals_strip").flex_col().w_full().pt(.md).gap(.sm)
        .border(.hairline)
        .border_sides(.{ .top = true, .bottom = false, .left = false, .right = false })
        .border_override(tokens.border_soft));
    defer section.end(ctx);

    try SectionHeader.new("Totals").show(ctx, @src());

    var in_tok: [format.TEXT_MAX]u8 = undefined;
    var cr_tok: [format.TEXT_MAX]u8 = undefined;
    var cw_tok: [format.TEXT_MAX]u8 = undefined;
    var out_tok: [format.TEXT_MAX]u8 = undefined;
    var sav_usd: [format.TEXT_MAX]u8 = undefined;
    var hit_buf: [format.TEXT_MAX]u8 = undefined;
    var rate_buf: [format.TEXT_MAX]u8 = undefined;

    const total_in = totals.input_tokens +| totals.cache_read_tokens +| totals.cache_write_tokens;
    const hit_detail: []const u8 = if (total_in > 0)
        format.percent(&hit_buf, @as(f64, @floatFromInt(totals.cache_read_tokens)) /
            @as(f64, @floatFromInt(total_in)))
    else
        "";
    const priced_tokens = totals.total_tokens -| totals.unpriced_tokens;
    var eff_detail: Message = .{};
    if (priced_tokens > 0 and cost.total > 0) {
        const eff = (cost.total / @as(f64, @floatFromInt(priced_tokens))) * 1_000_000.0;
        eff_detail.print("{s}/1M tok", .{format.money(&rate_buf, eff)});
    }
    var hit_line: Message = .{};
    if (hit_detail.len > 0) hit_line.print("{s} cache hit", .{hit_detail});

    const Cell = struct {
        label: []const u8,
        value: []const u8,
        detail: []const u8 = "",
        color: titan.command.ColorToken = .strong,
        tag: []const u8 = "",
    };

    const cells = [_]Cell{
        .{
            .label = "Input",
            .value = format.tokens(&in_tok, totals.input_tokens),
            .detail = eff_detail.get(),
            .tag = if (metric == .cost) "usage_kpi_tokens" else "",
        },
        .{
            .label = "Cache read",
            .value = format.tokens(&cr_tok, totals.cache_read_tokens),
            .detail = hit_line.get(),
        },
        .{
            .label = "Cache write",
            .value = format.tokens(&cw_tok, totals.cache_write_tokens),
        },
        .{
            .label = "Output",
            .value = format.tokens(&out_tok, totals.output_tokens),
        },
        .{
            .label = "Cache savings",
            .value = format.money(&sav_usd, cost.cache_savings),
            .color = if (cost.cache_savings >= 0.005) .success else .strong,
            .tag = "usage_kpi_savings",
        },
    };

    const cols = layout.totals_cols;
    var start: usize = 0;
    while (start < cells.len) : (start += cols) {
        const end = @min(start + cols, cells.len);
        const row_id = try ctx.make_id(@src(), .{ .number = start });
        const row = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(row_id).flex_row().w_full().gap(.lg),
        );
        for (cells[start..end], start..) |cell, at| {
            try draw_flat_stat(ctx, @src(), cell.label, cell.value, .{
                .key = .{ .number = at },
                .tag = cell.tag,
                .detail = cell.detail,
                .value_color = cell.color,
            });
        }
        row.end(ctx);
    }
}

const Part = struct {
    name: []const u8,
    value: f64,
    color: titan.command.Rgba,
};

fn cost_parts(cost: wire.XUsageCostTotals, theme: *const titan.command.Theme) [5]Part {
    const tokens = titan.themes.tokens_of(theme);
    return .{
        .{ .name = "Input", .value = cost.input, .color = tokens.accent },
        .{ .name = "Cache read", .value = cost.cache_read, .color = tokens.success },
        .{ .name = "Cache write", .value = cost.cache_write, .color = tokens.tool },
        .{ .name = "Output", .value = cost.output, .color = tokens.purple },
        .{
            .name = "Other",
            .value = if (cost.other >= 0.005) cost.other else 0,
            .color = tokens.ink_id,
        },
    };
}

fn token_parts(totals: wire.XUsageTokenTotals, theme: *const titan.command.Theme) [4]Part {
    const tokens = titan.themes.tokens_of(theme);
    return .{
        .{
            .name = "Input",
            .value = @floatFromInt(totals.input_tokens),
            .color = tokens.accent,
        },
        .{
            .name = "Cache read",
            .value = @floatFromInt(totals.cache_read_tokens),
            .color = tokens.success,
        },
        .{
            .name = "Cache write",
            .value = @floatFromInt(totals.cache_write_tokens),
            .color = tokens.tool,
        },
        .{
            .name = "Output",
            .value = @floatFromInt(totals.output_tokens),
            .color = tokens.purple,
        },
    };
}

fn draw_share_bar(
    ctx: *titan.Context,
    comptime src: std.lang.SourceLocation,
    title: []const u8,
    bar_tag: []const u8,
    parts: []const Part,
    metric: Metric,
    bar_width: f32,
    layout: Layout,
    key_seed: u64,
    tag_segments: bool,
) Error!void {
    const col = try elements.open(ctx).begin_and_close(ctx, div().at(src)
        .flex_col().w_full().gap(.sm));
    defer col.end(ctx);

    try SectionHeader.new(title).key(.{ .number = key_seed }).show(ctx, @src());

    var visible: [8]Part = undefined;
    var visible_len: usize = 0;
    var total: f64 = 0;
    for (parts) |part| {
        if (part.value > 0 and visible_len < visible.len) {
            visible[visible_len] = part;
            visible_len += 1;
            total += part.value;
        }
    }
    if (total <= 0 or visible_len == 0) {
        _ = try EmptyState.new("Nothing in this window")
            .key(.{ .number = key_seed })
            .variant(.compact)
            .show(ctx, @src());
        return;
    }
    const shown_parts = visible[0..visible_len];

    const bar_id = try ctx.make_id(@src(), .{ .number = key_seed });
    const clamped_w = @max(layout.share_bar_min_w, bar_width);
    const gap_px = layout.share_bar_gap;
    const min_seg = layout.share_seg_min;
    const min_total = min_seg * @as(f32, @floatFromInt(visible_len));
    const gaps_total = gap_px * @as(f32, @floatFromInt(visible_len - 1));
    const avail = @max(min_total, clamped_w - gaps_total);

    var seg_widths: [8]f32 = @splat(0);
    var sum_w: f32 = 0;
    for (shown_parts, 0..) |part, at| {
        const frac: f32 = @floatCast(part.value / total);
        seg_widths[at] = @max(min_seg, avail * frac);
        sum_w += seg_widths[at];
    }
    if (sum_w > avail and sum_w > 0) {
        const shrink = avail / sum_w;
        for (seg_widths[0..visible_len]) |*w| w.* *= shrink;
    }

    const bar = try elements.open(ctx).begin_and_close(ctx, div().with_id(bar_id).tag(bar_tag)
        .flex_row().w(.{ .fixed = clamped_w }).h(.{ .fixed = layout.share_bar_h }).items_center());
    for (shown_parts, 0..) |part, at| {
        if (at > 0) {
            var gap_tree = elements.open(ctx);
            defer gap_tree.close();
            const gap_id = try ctx.make_id(@src(), .{ .number = key_seed * 16 + at });
            try gap_tree.lower(ctx, div().with_id(gap_id).w(.{ .fixed = gap_px }));
        }
        const key: titan.id.Key = .{ .number = key_seed * 32 + at };
        const seg_id = try ctx.make_id(@src(), key);
        const seg_hit = try titan.element.interact(ctx, @src(), seg_id, .{ .tab = null });
        var seg_tag: Message = .{};
        if (tag_segments) seg_tag.print("usage_type_seg_{d}", .{at});
        const is_cap = visible_len == 1 or at == 0 or at == visible_len - 1;
        const seg_radius: titan.metrics.Radius = if (is_cap) .pill else .checkbox;
        {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().with_id(seg_id).hit(seg_hit).tag(seg_tag.get())
                .w(.{ .fixed = seg_widths[at] }).h(.{ .fixed = layout.share_bar_h })
                .rounded(seg_radius).fill_override(part.color));
        }
        if (seg_hit.hovered) {
            var amt_buf: [format.TEXT_MAX]u8 = undefined;
            var pct_buf: [format.TEXT_MAX]u8 = undefined;
            var tip: Message = .{};
            tip.print("{s} · {s} · {s}", .{
                part.name,
                amount_text(&amt_buf, metric, part.value),
                format.percent(&pct_buf, part.value / total),
            });
            try Tooltip.new(seg_id).text(tip.get()).side(.above).show(ctx);
        }
    }
    bar.end(ctx);

    const legend_box = try elements.open(ctx).begin_and_close(ctx, div()
        .with_id(try ctx.make_id(@src(), .{ .number = key_seed }))
        .tag(if (tag_segments) "usage_type_legend" else "").flex_col().w_full().gap(.xs));
    defer legend_box.end(ctx);
    const per_row = @min(shown_parts.len, @min(layout.legend_per_row, 3));
    var idx: usize = 0;
    while (idx < shown_parts.len) : (idx += per_row) {
        const end = @min(idx + per_row, shown_parts.len);
        const leg_id = try ctx.make_id(@src(), .{ .number = key_seed * 64 + idx });
        const leg = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(leg_id).flex_row().w_full().gap(.md).items_center(),
        );
        for (shown_parts[idx..end], idx..) |part, at| {
            var amt_buf: [format.TEXT_MAX]u8 = undefined;
            var pct_buf: [format.TEXT_MAX]u8 = undefined;
            const key: titan.id.Key = .{ .number = key_seed * 128 + at };
            const item_id = try ctx.make_id(@src(), key);
            const item = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(item_id).flex_row().items_center().gap(.xs),
            );
            try color_dot(ctx, @src(), key, part.color, layout);
            _ = try titan.label(ctx, @src(), part.name, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            _ = try titan.label(ctx, @src(), amount_text(&amt_buf, metric, part.value), .{
                .key = key,
                .role = .small,
                .color = .strong,
                .wrap = .none,
            });
            _ = try titan.label(ctx, @src(), format.percent(&pct_buf, part.value / total), .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            item.end(ctx);
        }
        leg.end(ctx);
    }
}

fn draw_type_share(
    page: *UsagePage,
    ctx: *titan.Context,
    metric: Metric,
    layout: Layout,
) Error!void {
    const theme = &ctx.options.theme;
    const half_w = if (layout.wide_hero)
        @max(layout.share_bar_min_w, (layout.inner_width - ctx.metrics.gap(.lg)) * 0.5)
    else
        layout.inner_width;

    const section = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).flex_row().w_full().gap(.lg)
    else
        div().at(@src()).flex_col().w_full());
    defer section.end(ctx);

    const left = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).flex_col().flex_1().min_w(0)
    else
        div().at(@src()).flex_col().w_full());
    switch (metric) {
        .cost => {
            const parts = cost_parts(page.summary.cost, theme);
            try draw_share_bar(
                ctx,
                @src(),
                "Cost by type",
                "usage_cost_type",
                &parts,
                .cost,
                half_w,
                layout,
                1,
                true,
            );
        },
        .tokens => {
            const parts = token_parts(page.summary.totals, theme);
            try draw_share_bar(
                ctx,
                @src(),
                "Tokens by type",
                "usage_token_type",
                &parts,
                .tokens,
                half_w,
                layout,
                2,
                true,
            );
        },
    }
    left.end(ctx);

    if (layout.wide_hero) {
        const right_spacer = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_col().flex_1().min_w(0));
        right_spacer.end(ctx);
    }
}

fn days_from_civil(y_in: i64, m: u64, d: u64) i64 {
    const y = y_in - @as(i64, if (m <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const mp: u64 = if (m > 2) m - 3 else m + 9;
    const doy: u64 = (153 * mp + 2) / 5 + d - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

fn civil_from_days(days: i64) struct { year: u32, month: u8, day: u8 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y_raw: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    const y: i64 = y_raw + @as(i64, if (m <= 2) 1 else 0);
    return .{
        .year = @intCast(std.math.clamp(y, 0, 9999)),
        .month = @intCast(m),
        .day = @intCast(d),
    };
}

fn parse_day_ymd(ymd: []const u8) ?i64 {
    if (ymd.len < 10 or ymd[4] != '-' or ymd[7] != '-') return null;
    const y = std.fmt.parseInt(i64, ymd[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u64, ymd[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u64, ymd[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > 31) return null;
    return days_from_civil(y, m, d);
}

fn parse_hour_iso(iso: []const u8) ?i64 {
    if (iso.len < 13 or iso[10] != 'T') return null;
    const day = parse_day_ymd(iso[0..10]) orelse return null;
    const hour = std.fmt.parseInt(i64, iso[11..13], 10) catch return null;
    if (hour < 0 or hour > 23) return null;
    return day * 24 + hour;
}

fn format_epoch_day(days: i64, buf: *[10]u8) []const u8 {
    const c = civil_from_days(days);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ c.year, c.month, c.day }) catch "";
}

fn format_epoch_hour(hours: i64, buf: *[16]u8) []const u8 {
    const day = @divFloor(hours, 24);
    const hr: u8 = @intCast(@mod(hours, 24));
    const c = civil_from_days(day);
    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:00",
        .{ c.year, c.month, c.day, hr },
    ) catch "";
}

const MONTHS_UPPER = [_][]const u8{
    "JAN", "FEB", "MAR", "APR", "MAY", "JUN",
    "JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
};
const MONTHS_TITLE = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

fn format_day_short(day_ymd: []const u8, buffer: *[8]u8) []const u8 {
    if (day_ymd.len >= 10 and day_ymd[4] == '-' and day_ymd[7] == '-') {
        const month = std.fmt.parseInt(u8, day_ymd[5..7], 10) catch 0;
        const day = std.fmt.parseInt(u8, day_ymd[8..10], 10) catch 0;
        if (month >= 1 and month <= 12 and day >= 1 and day <= 31) {
            return std.mem.print(buffer, "{s} {d}", .{ MONTHS_UPPER[month - 1], day }) catch
                day_ymd[5..10];
        }
    }
    const n = @min(day_ymd.len, buffer.len);
    @memcpy(buffer[0..n], day_ymd[0..n]);
    return buffer[0..n];
}

fn format_day_tooltip(day_ymd: []const u8, buffer: *[16]u8) []const u8 {
    if (day_ymd.len >= 10 and day_ymd[4] == '-' and day_ymd[7] == '-') {
        const month = std.fmt.parseInt(u8, day_ymd[5..7], 10) catch 0;
        const day = std.fmt.parseInt(u8, day_ymd[8..10], 10) catch 0;
        if (month >= 1 and month <= 12 and day >= 1 and day <= 31) {
            return std.mem.print(buffer, "{s} {d}", .{ MONTHS_TITLE[month - 1], day }) catch
                day_ymd[5..10];
        }
    }
    const n = @min(day_ymd.len, buffer.len);
    @memcpy(buffer[0..n], day_ymd[0..n]);
    return buffer[0..n];
}

fn format_hour_short(hour_iso: []const u8, buffer: *[8]u8) []const u8 {
    if (hour_iso.len >= 13 and hour_iso[10] == 'T') {
        const h = std.fmt.parseInt(u8, hour_iso[11..13], 10) catch 0;
        const suffix: []const u8 = if (h < 12) "AM" else "PM";
        const h12: u8 = if (h % 12 == 0) 12 else h % 12;
        return std.mem.print(buffer, "{d} {s}", .{ h12, suffix }) catch hour_iso[11..16];
    }
    const n = @min(hour_iso.len, buffer.len);
    @memcpy(buffer[0..n], hour_iso[0..n]);
    return buffer[0..n];
}

fn format_hour_tooltip(hour_iso: []const u8, buffer: *[16]u8) []const u8 {
    if (hour_iso.len >= 13 and hour_iso[10] == 'T') {
        const month = std.fmt.parseInt(u8, hour_iso[5..7], 10) catch 0;
        const day = std.fmt.parseInt(u8, hour_iso[8..10], 10) catch 0;
        const h = std.fmt.parseInt(u8, hour_iso[11..13], 10) catch 0;
        const suffix: []const u8 = if (h < 12) "AM" else "PM";
        const h12: u8 = if (h % 12 == 0) 12 else h % 12;
        if (month >= 1 and month <= 12 and day >= 1 and day <= 31) {
            return std.mem.print(
                buffer,
                "{s} {d}, {d} {s}",
                .{ MONTHS_TITLE[month - 1], day, h12, suffix },
            ) catch hour_iso;
        }
    }
    const n = @min(hour_iso.len, buffer.len);
    @memcpy(buffer[0..n], hour_iso[0..n]);
    return buffer[0..n];
}

/// Stacked daily/hourly bars (default) or smooth curved multi-series area chart.
fn draw_daily(
    page: *UsagePage,
    ctx: *titan.Context,
    metric: Metric,
    rollups: []const ProviderRollup,
    layout: Layout,
) Error!void {
    const is_hourly = page.window == .h24 or page.summary.resolution == .hour;
    const title: []const u8 = if (is_hourly)
        (if (metric == .cost) "Hourly cost" else "Hourly tokens")
    else
        (if (metric == .cost) "Daily cost" else "Daily tokens");

    const hdr = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_row().w_full().items_center().gap(.sm));
    _ = try titan.label(ctx, @src(), title, .{
        .key = .{ .number = @backingInt(metric) },
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
        .wrap = .none,
    });
    try titan.spacer(ctx, @src(), .{ .number = @backingInt(metric) });
    if (layout.wide_hero and rollups.len > 0) {
        for (rollups[0..@min(rollups.len, 3)], 0..) |item, at| {
            const style = provider_presentation(item.name, &ctx.options.theme);
            const lk: titan.id.Key = .{ .number = 900 + at };
            try color_dot(ctx, @src(), lk, style.color, layout);
            _ = try titan.label(ctx, @src(), style.label, .{
                .key = lk,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
    }
    var style_sel: u32 = @backingInt(page.chart_style);
    const style_labels = [_][]const u8{ "Bars", "Area" };
    if (try draw_subtle_segmented(ctx, @src(), &style_sel, &style_labels, "usage_chart_style")) {
        page.chart_style = std.enums.values(ChartStyle)[style_sel];
    }
    hdr.end(ctx);

    try draw_summary_chart(
        ctx,
        @src(),
        page.summary,
        page.window,
        page.fetched_at_ms,
        metric,
        rollups,
        page.chart_style,
        false,
        "usage_daily_chart",
        @backingInt(metric),
        ctx.metrics.line * 9.5,
    );
}

fn draw_summary_chart(
    ctx: *titan.Context,
    comptime _: std.lang.SourceLocation,
    summary: wire.XUsageSummaryResult,
    window: wire.UsageWindow,
    reference_ms: i64,
    metric: Metric,
    rollups: []const ProviderRollup,
    chart_style: ChartStyle,
    draw_title: bool,
    chart_tag: []const u8,
    key_num: u64,
    height_px: f32,
) Error!void {
    const is_hourly = window == .h24 or summary.resolution == .hour;
    if (draw_title) {
        const title: []const u8 = if (is_hourly)
            (if (metric == .cost) "Hourly cost" else "Hourly tokens")
        else
            (if (metric == .cost) "Daily cost" else "Daily tokens");

        _ = try titan.label(ctx, @src(), title, .{
            .key = .{ .number = key_num },
            .role = .ui,
            .color = .strong,
            .mods = .{ .bold = true },
            .wrap = .none,
        });
    }
    const has_points = if (is_hourly)
        (summary.hourly.len > 0 or summary.daily.len > 0)
    else
        summary.daily.len > 0;
    if (!has_points) {
        _ = try titan.label(ctx, @src(), "No usage in this window", .{
            .key = .{ .number = key_num },
            .tag = "usage_daily_empty",
            .role = .small,
            .color = .muted,
        });
        return;
    }

    var bucket_bufs: [DAYS_MAX][16]u8 = undefined;
    var buckets: [DAYS_MAX][]const u8 = undefined;
    var label_bufs: [DAYS_MAX][8]u8 = undefined;
    var labels: [DAYS_MAX][]const u8 = undefined;
    var tip_bufs: [DAYS_MAX][16]u8 = undefined;
    var tip_labels: [DAYS_MAX][]const u8 = undefined;
    var bucket_len: usize = 0;

    if (is_hourly) {
        var end_hour: i64 = if (reference_ms > 0) @divFloor(reference_ms, HOUR_MS) else 0;
        var has_end = reference_ms > 0;
        for (summary.hourly) |pt| {
            if (parse_hour_iso(pt.hour_iso)) |hr| {
                if (!has_end or hr > end_hour) {
                    end_hour = hr;
                    has_end = true;
                }
            }
        }
        if (!has_end) {
            for (summary.daily) |pt| {
                if (parse_day_ymd(pt.day_ymd)) |d| {
                    const hr = d * 24 + 23;
                    if (!has_end or hr > end_hour) {
                        end_hour = hr;
                        has_end = true;
                    }
                }
            }
        }
        bucket_len = HOURS_MAX;
        const start_hour = end_hour - @as(i64, @intCast(HOURS_MAX - 1));
        for (0..HOURS_MAX) |at| {
            const iso = format_epoch_hour(start_hour + @as(i64, @intCast(at)), &bucket_bufs[at]);
            buckets[at] = iso;
            labels[at] = format_hour_short(iso, &label_bufs[at]);
            tip_labels[at] = format_hour_tooltip(iso, &tip_bufs[at]);
        }
    } else {
        const span: usize = switch (window) {
            .d7 => 7,
            .d30 => 30,
            .d90 => 90,
            else => 30,
        };
        var end_day: i64 = if (reference_ms > 0) @divFloor(reference_ms, DAY_MS) else 0;
        var has_end = reference_ms > 0;
        for (summary.daily) |pt| {
            if (parse_day_ymd(pt.day_ymd)) |d| {
                if (!has_end or d > end_day) {
                    end_day = d;
                    has_end = true;
                }
            }
        }
        bucket_len = @min(span, DAYS_MAX);
        const start_day = end_day - @as(i64, @intCast(bucket_len - 1));
        for (0..bucket_len) |at| {
            const day_num = start_day + @as(i64, @intCast(at));
            const ymd = format_epoch_day(day_num, bucket_bufs[at][0..10]);
            buckets[at] = ymd;
            labels[at] = format_day_short(ymd, &label_bufs[at]);
            tip_labels[at] = format_day_tooltip(ymd, &tip_bufs[at]);
        }
    }

    var raw_names: [chart.SERIES_MAX][]const u8 = undefined;
    var names_len: usize = @min(rollups.len, chart.SERIES_MAX);
    for (0..names_len) |at| raw_names[at] = rollups[at].name;

    var values: [chart.SERIES_MAX][DAYS_MAX]f64 = @splat(@splat(0));
    if (is_hourly and summary.hourly.len > 0) {
        for (summary.hourly) |point| {
            const idx = find(buckets[0..bucket_len], point.hour_iso) orelse continue;
            const prov = if (point.provider.len > 0) point.provider else "Unknown";
            const line = find(raw_names[0..names_len], prov) orelse blk: {
                if (names_len < chart.SERIES_MAX) {
                    raw_names[names_len] = prov;
                    names_len += 1;
                    break :blk names_len - 1;
                }
                raw_names[chart.SERIES_MAX - 1] = "Other";
                break :blk chart.SERIES_MAX - 1;
            };
            const amount: f64 = switch (metric) {
                .cost => point.cost_usd,
                .tokens => @floatFromInt(point.total_tokens),
            };
            values[line][idx] += amount;
        }
    } else {
        for (summary.daily) |point| {
            const idx = if (is_hourly) blk: {
                const target_len = @min(point.day_ymd.len, 10);
                var matched: ?usize = null;
                for (buckets[0..bucket_len], 0..) |b, at| {
                    if (b.len >= target_len and
                        std.mem.eql(u8, b[0..target_len], point.day_ymd[0..target_len]))
                    {
                        matched = at;
                    }
                }
                break :blk matched orelse continue;
            } else (find(buckets[0..bucket_len], point.day_ymd) orelse continue);
            const prov = if (point.provider.len > 0) point.provider else "Unknown";
            const line = find(raw_names[0..names_len], prov) orelse blk: {
                if (names_len < chart.SERIES_MAX) {
                    raw_names[names_len] = prov;
                    names_len += 1;
                    break :blk names_len - 1;
                }
                raw_names[chart.SERIES_MAX - 1] = "Other";
                break :blk chart.SERIES_MAX - 1;
            };
            const amount: f64 = switch (metric) {
                .cost => point.cost_usd,
                .tokens => @floatFromInt(point.total_tokens),
            };
            values[line][idx] += amount;
        }
    }

    var series_peak: f64 = 0;
    if (chart_style == .bars) {
        for (0..bucket_len) |at| {
            var stack_sum: f64 = 0;
            for (0..names_len) |line| stack_sum += values[line][at];
            if (stack_sum > series_peak) series_peak = stack_sum;
        }
    } else {
        for (0..names_len) |line| {
            for (0..bucket_len) |at| {
                if (values[line][at] > series_peak) series_peak = values[line][at];
            }
        }
    }

    const theme = &ctx.options.theme;
    var series: [chart.SERIES_MAX]chart.Series = undefined;
    for (0..names_len) |at| {
        const style = provider_presentation(raw_names[at], theme);
        series[at] = .{
            .name = style.label,
            .y = values[at][0..bucket_len],
            .color_rgba = style.color,
        };
    }
    const y_axis = nice_y_axis(series_peak, metric);
    if (chart_style == .bars) {
        try draw_chart(ctx, @src(), .{ .bar = series[0..names_len] }, .{
            .key = .{ .number = key_num },
            .tag = chart_tag,
            .height = .{ .fixed = height_px },
            .x_scale = .{ .category = labels[0..bucket_len] },
            .y_scale = .{ .linear = .{ .start = 0, .end = y_axis.max } },
            .x_ticks = @intCast(@min(bucket_len, 4)),
            .y_ticks = y_axis.ticks,
            .y_tick_format = if (metric == .cost) .usd else .compact,
            .grid_lines = .horizontal,
            .stacked = true,
            .crosshair_mode = .vertical,
            .tooltip_mode = .column_card,
            .x_tooltip_labels = tip_labels[0..bucket_len],
            .legend = .hide,
        });
    } else {
        try draw_chart(ctx, @src(), .{ .area = series[0..names_len] }, .{
            .key = .{ .number = key_num },
            .tag = chart_tag,
            .height = .{ .fixed = height_px },
            .x_scale = .{ .point = labels[0..bucket_len] },
            .y_scale = .{ .linear = .{ .start = 0, .end = y_axis.max } },
            .x_ticks = @intCast(@min(bucket_len, 3)),
            .y_ticks = y_axis.ticks,
            .y_tick_format = if (metric == .cost) .usd else .compact,
            .grid_lines = .horizontal,
            .smooth = true,
            .stacked = false,
            .area_alpha = 0.14,
            .area_stroke = true,
            .stroke_width = 2.0,
            .crosshair_mode = .vertical,
            .tooltip_mode = .column_card,
            .x_tooltip_labels = tip_labels[0..bucket_len],
            .legend = .hide,
        });
    }
}

const NiceYAxis = struct { max: f64, ticks: u8 };

fn nice_y_axis(peak: f64, metric: Metric) NiceYAxis {
    const min_ceil: f64 = switch (metric) {
        .cost => 0.02,
        .tokens => 10,
    };
    const target = if (peak > 0) @max(min_ceil, peak * 1.1) else min_ceil;
    const raw_step = target / 3.0;
    const mag = std.math.pow(f64, 10.0, @floor(@log10(raw_step)));
    const norm = raw_step / mag;
    const factor: f64 = if (norm > 5.0)
        10.0
    else if (norm > 2.0)
        5.0
    else if (norm > 1.0)
        2.0
    else
        1.0;
    const step = factor * mag;
    const max = @ceil(target / step) * step;
    const steps: u8 = @intFromFloat(std.math.clamp(@round(max / step), 2, 4));
    return .{ .max = max, .ticks = steps + 1 };
}

fn find(list: []const []const u8, needle: []const u8) ?usize {
    for (list, 0..) |item, at| {
        if (std.mem.eql(u8, item, needle)) return at;
    }
    return null;
}

fn draw_chart(
    ctx: *titan.Context,
    src: std.lang.SourceLocation,
    data: chart.Data,
    options: chart.Options,
) Error!void {
    _ = chart.chart(ctx, src, data, options) catch |err| {
        if (as_context_error(err)) |cause| return cause;
        _ = try titan.label(ctx, @src(), "Cannot draw this chart", .{
            .key = options.key,
            .role = .small,
            .color = .muted,
        });
    };
}

fn as_context_error(err: chart.Error) ?Error {
    inline for (@typeInfo(Error).error_set.error_names.?) |name| {
        const cause = @field(Error, name);
        if (err == cause) return cause;
    }
    return null;
}

const RowOrder = struct {
    rows: []const wire.XUsageBreakdownRow,
    metric: Metric,

    fn more(order: RowOrder, a: u32, b: u32) bool {
        const left = order.rows[a];
        const right = order.rows[b];
        return switch (order.metric) {
            .cost => left.cost.total > right.cost.total,
            .tokens => left.totals.total_tokens > right.totals.total_tokens,
        };
    }
};

fn row_metric_value(row: wire.XUsageBreakdownRow, metric: Metric) f64 {
    return switch (metric) {
        .cost => row.cost.total,
        .tokens => @floatFromInt(row.totals.total_tokens),
    };
}

fn group_column_heading(group: wire.UsageGroupBy) []const u8 {
    return switch (group) {
        .model => "Model",
        .day => "Day",
        .hour => "Hour",
        .project => "Project",
        .session => "Session",
        .provider => "Provider",
    };
}

fn draw_breakdown(
    page: *UsagePage,
    ctx: *titan.Context,
    metric: Metric,
    rollups: []const ProviderRollup,
    layout: Layout,
) Error!void {
    _ = rollups;
    const section = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("usage_breakdown").flex_col().w_full().gap(.sm));
    defer section.end(ctx);

    // "Breakdown", with Model | Day (or Model | Hour for 24h) at the end of the row.
    const head = SectionHeader.new("Breakdown");
    try head.begin(ctx, @src());
    const groups = groups_for(page.window);
    const labels = group_labels_for(page.window);
    var selected: u32 = 0;
    for (groups, 0..) |group, at| {
        if (group == page.group_by) selected = @intCast(at);
    }
    if (try draw_subtle_segmented(ctx, @src(), &selected, labels, "usage_group")) {
        page.group_by = groups[selected];
        page.request(ctx);
    }
    try head.end(ctx);

    const rows = page.summary.rows;
    if (rows.len == 0) {
        _ = try EmptyState.new("No model calls in this window")
            .variant(.compact)
            .tag("usage_rows_empty")
            .show(ctx, @src());
        return;
    }

    var order: [ROWS_MAX]u32 = undefined;
    const count: u32 = @intCast(@min(rows.len, ROWS_MAX));
    for (order[0..count], 0..) |*slot, at| slot.* = @intCast(at);
    std.mem.sort(u32, order[0..count], RowOrder{ .rows = rows, .metric = metric }, RowOrder.more);

    const max_val = row_metric_value(rows[order[0]], metric);
    var total_val: f64 = 0;
    for (rows) |row| total_val += row_metric_value(row, metric);

    if (layout.wide_table) {
        const cols = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.md).pb(.xs)
            .border(.hairline).border_sides(BOTTOM_BORDER).border_color(.border_variant));
        {
            const rank_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .flex_row().w(.{ .fixed = layout.col_rank_w }));
            _ = try titan.label(ctx, @src(), "#", .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            rank_col.end(ctx);
        }
        {
            const name_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .flex_row().flex_1().min_w(0));
            _ = try titan.label(ctx, @src(), group_column_heading(page.group_by), .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            name_col.end(ctx);
        }
        try draw_table_cell(ctx, "Cost", layout.col_cost_w, .muted, .small, 100);
        try draw_table_cell(ctx, "Share", layout.col_share_w, .muted, .small, 101);
        try draw_table_cell(ctx, "Tokens", layout.col_tokens_w, .muted, .small, 102);
        cols.end(ctx);
    }

    for (order[0..count], 0..) |index, at| {
        const row = rows[index];
        const row_val = row_metric_value(row, metric);
        const rel_frac = if (max_val > 0) row_val / max_val else 0;
        const rel: f32 = @floatCast(std.math.clamp(rel_frac, 0, 1));
        const share_frac = if (total_val > 0) row_val / total_val else 0;
        var rank_buf: [12]u8 = undefined;
        var tok_buf: [format.TEXT_MAX]u8 = undefined;
        var cost_buf: [format.TEXT_MAX]u8 = undefined;
        var share_buf: [format.TEXT_MAX]u8 = undefined;
        const rank_text = std.mem.print(&rank_buf, "{d}", .{at + 1}) catch "";
        const tok_text = format.tokens(&tok_buf, row.totals.total_tokens);
        const cost_text = format.money(&cost_buf, row.cost.total);
        const share_text = if (total_val > 0) format.percent(&share_buf, share_frac) else "–";
        const prov_style = provider_presentation(row.provider, &ctx.options.theme);
        const title = if (row.label.len > 0) row.label else row.key;
        const can_inspect = page.group_by == .model and row.provider.len > 0;
        var row_tag: Message = .{};
        row_tag.print("usage_row_{d}", .{at});
        var bar_tag: Message = .{};
        bar_tag.print("usage_row_bar_{d}", .{at});
        const key: titan.id.Key = .{ .number = at };

        if (layout.wide_table) {
            const line_id = try ctx.make_id(@src(), key);
            const line_hit = if (can_inspect)
                try titan.element.interact(ctx, @src(), line_id, .{ .click = true })
            else
                titan.element.Interaction{ .id = line_id };
            const line = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(line_id).hit(line_hit).tag(row_tag.get()).flex_row().w_full()
                    .items_center().gap(.md).py(.sm)
                    .hover(.{ .bg = if (can_inspect) .hover else .none })
                    .border(.hairline).border_sides(BOTTOM_BORDER).border_color(.border_variant),
            );
            {
                const rank_id = try ctx.make_id(@src(), key);
                const rank_cell = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(rank_id).flex_row().w(.{ .fixed = layout.col_rank_w }),
                );
                _ = try titan.label(ctx, @src(), rank_text, .{
                    .key = key,
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
                rank_cell.end(ctx);
            }

            const stack_id = try ctx.make_id(@src(), key);
            const name_stack = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(stack_id).flex_col().flex_1().min_w(0).gap(.xs),
            );
            const title_row_id = try ctx.make_id(@src(), key);
            const title_row = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(title_row_id).flex_row().w_full().items_center().gap(.sm),
            );
            try color_dot(ctx, @src(), key, prov_style.color, layout);
            _ = try titan.label(ctx, @src(), title, .{
                .key = key,
                .role = .ui,
                .color = .text,
                .wrap = .none,
            });
            title_row.end(ctx);

            {
                const bar_h = ctx.metrics.px(2.5, 1);
                const fill_w = @max(ctx.metrics.px(8, 1), layout.row_bar_w * rel);
                var bar_tree = elements.open(ctx);
                defer bar_tree.close();
                try bar_tree.lower(ctx, div()
                    .with_id(try ctx.make_id(@src(), key))
                    .tag(bar_tag.get())
                    .w(.{ .fixed = fill_w }).h(.{ .fixed = bar_h })
                    .rounded(.pill)
                    .fill_override(prov_style.color));
            }
            name_stack.end(ctx);
            if (can_inspect and line_hit.fired()) {
                const cost_share = if (page.summary.cost.total > 0)
                    row.cost.total / page.summary.cost.total
                else
                    0;
                page.open_model_dialog(row, cost_share, ctx);
            }

            try draw_table_cell(
                ctx,
                cost_text,
                layout.col_cost_w,
                if (metric == .cost) .strong else .text,
                .small,
                at * 3 + 0,
            );
            try draw_table_cell(ctx, share_text, layout.col_share_w, .muted, .small, at * 3 + 1);
            try draw_table_cell(
                ctx,
                tok_text,
                layout.col_tokens_w,
                if (metric == .tokens) .strong else .muted,
                .small,
                at * 3 + 2,
            );
            line.end(ctx);
        } else {
            const line_id = try ctx.make_id(@src(), key);
            const line_hit = if (can_inspect)
                try titan.element.interact(ctx, @src(), line_id, .{ .click = true })
            else
                titan.element.Interaction{ .id = line_id };
            const line = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(line_id).hit(line_hit).tag(row_tag.get())
                    .flex_col().w_full().gap(.xs).py(.sm)
                    .hover(.{ .bg = if (can_inspect) .hover else .none })
                    .border(.hairline).border_sides(BOTTOM_BORDER).border_color(.border_variant),
            );
            const top_id = try ctx.make_id(@src(), key);
            const top = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(top_id).flex_row().w_full().items_center().gap(.sm),
            );
            _ = try titan.label(ctx, @src(), rank_text, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            try color_dot(ctx, @src(), key, prov_style.color, layout);
            _ = try titan.label(ctx, @src(), title, .{
                .key = key,
                .role = .ui,
                .color = .text,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), key);
            _ = try titan.label(ctx, @src(), if (metric == .cost) cost_text else tok_text, .{
                .key = key,
                .role = .small,
                .color = .strong,
                .wrap = .none,
            });
            top.end(ctx);

            try titan.progress_bar(ctx, @src(), rel, .{
                .key = key,
                .tag = bar_tag.get(),
                .accessible_label = share_text,
            });
            if (can_inspect and line_hit.fired()) {
                const cost_share = if (page.summary.cost.total > 0)
                    row.cost.total / page.summary.cost.total
                else
                    0;
                page.open_model_dialog(row, cost_share, ctx);
            }
            var sub: Message = .{};
            sub.print("{s} · {s} · {s} tokens", .{ cost_text, share_text, tok_text });
            _ = try titan.label(ctx, @src(), sub.get(), .{
                .key = key,
                .role = .small,
                .color = .muted,
            });
            line.end(ctx);
        }
    }

    if (rows.len > count) {
        var more: Message = .{};
        more.print("Showing the first {d} of {d} rows", .{ count, rows.len });
        _ = try titan.label(ctx, @src(), more.get(), .{ .role = .small, .color = .muted });
    }
}

fn draw_table_cell(
    ctx: *titan.Context,
    text: []const u8,
    width: f32,
    color: titan.command.ColorToken,
    role: titan.metrics.TextRole,
    key_num: u64,
) Error!void {
    const cell_id = try ctx.make_id(@src(), .{ .number = key_num });
    const cell = try elements.open(ctx).begin_and_close(
        ctx,
        div().with_id(cell_id).flex_row().w(.{ .fixed = width }).justify_end().items_center(),
    );
    _ = try titan.label(ctx, @src(), text, .{
        .key = .{ .number = key_num },
        .role = role,
        .color = color,
        .wrap = .none,
    });
    cell.end(ctx);
}

fn draw_unlisted_notice(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    var models: Message = .{};
    var writer: std.Io.Writer = .fixed(&models.bytes);
    const shown = @min(page.summary.unlisted_models.len, 4);
    for (page.summary.unlisted_models[0..shown], 0..) |name, at| {
        if (at > 0) writer.writeAll(", ") catch break;
        writer.writeAll(name) catch break;
    }
    if (page.summary.unlisted_models.len > shown) {
        const extra = page.summary.unlisted_models.len - shown;
        writer.print(" (+{d} more)", .{extra}) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
    models.len = @intCast(writer.end);

    var note: Message = .{};
    note.print("No list price for {s}. Set a manual price below to include them in totals.", .{
        models.get(),
    });
    const row = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_table)
        div().at(@src()).tag("usage_unlisted").flex_row().w_full().items_center().gap(.md).py(.sm)
    else
        div().at(@src()).tag("usage_unlisted").flex_col().w_full().items_start().gap(.sm).py(.sm));
    if (layout.wide_table) {
        const text_wrap = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_col().flex_1().min_w(0));
        _ = try titan.label(ctx, @src(), note.get(), .{
            .role = .small,
            .color = .muted,
        });
        text_wrap.end(ctx);
    } else {
        _ = try titan.label(ctx, @src(), note.get(), .{
            .role = .small,
            .color = .muted,
        });
    }
    if (try titan.Button.wide(ctx, @src(), "Price overrides", .{
        .tag = "usage_open_overrides",
        .variant = .secondary,
    })) {
        page.open_overrides_modal(ctx);
    }
    row.end(ctx);
}

fn draw_limits(page: *UsagePage, ctx: *titan.Context) Error!void {
    const limits = page.summary.limits;
    if (limits.len == 0) {
        _ = try EmptyState.new("No provider limits")
            .description("Providers that report their rate or spend limits show them here.")
            .tag("usage_limits_empty")
            .show(ctx, @src());
        return;
    }
    var key: u64 = 0;
    for (limits) |limit| {
        key += 1;
        const problem: ?[]const u8 = limit.@"error" orelse if (limit.failure) |raw| blk: {
            const parsed = std.meta.stringToEnum(ymir_client.provider_usage.Failure, raw);
            break :blk if (parsed) |failure|
                ymir_client.ProviderUsage.failure_text(limit.provider, failure)
            else
                raw;
        } else null;
        const provider = if (limit.provider.len > 0) limit.provider else "Unknown";
        try SectionHeader.new(provider).key(.{ .number = key }).show(ctx, @src());
        const note = problem orelse limit.state;
        if (note.len > 0) {
            _ = try titan.label(ctx, @src(), note, .{
                .key = .{ .number = key },
                .role = .small,
                .color = if (problem != null) .danger else .muted,
            });
        }
        for (limit.windows) |window| {
            key += 1;
            var reset: Message = .{};
            var left: [format.TEXT_MAX]u8 = undefined;
            if (window.resets_at_ms) |at_ms| {
                reset.print("Resets in {s}", .{format.duration(&left, at_ms - page.fetched_at_ms)});
            } else reset.set("No reset time");
            const title = if (window.label.len > 0) window.label else window.kind;
            _ = try SettingsRow.new(title)
                .key(.{ .number = key })
                .description(reset.get())
                .begin(ctx, @src());
            defer SettingsRow.end(ctx);
            var tag: Message = .{};
            tag.print("usage_limit_{d}", .{key});
            var percent: [format.TEXT_MAX]u8 = undefined;
            const used = window.used_fraction orelse 0;
            const used_text = if (window.used_fraction != null)
                format.percent(&percent, used)
            else
                "–";
            const tone: titan.badges.Tone = if (used >= 0.9)
                .danger
            else if (used >= 0.75)
                .warning
            else
                .accent;
            try titan.progress_bar(ctx, @src(), @floatCast(std.math.clamp(used, 0, 1)), .{
                .key = .{ .number = key },
                .tag = tag.get(),
                .width = .{ .fixed = ctx.metrics.control_width(.medium) },
                .tone = tone,
                .accessible_label = used_text,
            });
            var used_label: Message = .{};
            if (window.used_fraction != null) {
                used_label.print("{s} used", .{used_text});
            } else {
                used_label.set("Unknown");
            }
            _ = try titan.label(ctx, @src(), used_label.get(), .{
                .key = .{ .number = key },
                .role = .small,
                .color = .muted,
            });
        }
    }
}

fn amount_text(buffer: *[format.TEXT_MAX]u8, metric: Metric, value: f64) []const u8 {
    return switch (metric) {
        .cost => format.money(buffer, value),
        .tokens => format.tokens(buffer, @intFromFloat(@max(value, 0))),
    };
}

/// A rate of a price snapshot (`{"rates":{"input":3}}`), or null.
fn snapshot_rate(snapshot: wire.Value, name: []const u8) ?f64 {
    const root = switch (snapshot) {
        .object => |object| object,
        else => return null,
    };
    const rates = switch (root.get("rates") orelse return null) {
        .object => |object| object,
        else => return null,
    };
    return switch (rates.get(name) orelse return null) {
        .integer => |value| @floatFromInt(value),
        .float => |value| value,
        else => null,
    };
}

fn draw_model_dialog(page: *UsagePage, ctx: *titan.Context, layout: Layout) Error!void {
    const dlg = &page.model_dialog;
    var modal_open = dlg.open;
    const dialog_w = dialog_width(ctx);
    const modal = titan.Dialog.new()
        .tag("usage_model_dialog")
        .close_on_escape(true)
        .close_on_outside_press(true)
        .width(dialog_w);
    const result = try modal.begin(ctx, @src(), &modal_open);
    if (!modal_open) {
        dlg.deinit();
        ctx.refresh(@src());
        return;
    }
    _ = result.card orelse return;
    defer modal.end(ctx);

    const theme = &ctx.options.theme;
    const style = provider_presentation(dlg.provider.get(), theme);
    const totals = if (dlg.fetch == .ready and dlg.summary.totals.total_tokens > 0)
        dlg.summary.totals
    else
        dlg.totals;
    const cost = if (dlg.fetch == .ready and dlg.summary.totals.total_tokens > 0)
        dlg.summary.cost
    else
        dlg.cost;
    const cost_unknown = totals.unpriced_tokens >= totals.total_tokens and cost.total <= 0;

    if (try DialogHeader.show(ctx, @src(), dlg.label.get(), .{
        .title_tag = "usage_model_dialog_title",
        .close_tag = "usage_model_dialog_close",
        .close_label = "Close model details",
    })) {
        dlg.deinit();
        ctx.refresh(@src());
        return;
    }

    var sub: Message = .{};
    var share_buf: [format.TEXT_MAX]u8 = undefined;
    if (cost_unknown) {
        sub.set(style.label);
    } else {
        const pct = format.percent(&share_buf, dlg.cost_share);
        sub.print("{s} · {s} of cost", .{ style.label, pct });
    }
    const provider_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_row().w_full().items_center().gap(.sm));
    try color_dot(ctx, @src(), .none, style.color, layout);
    _ = try titan.label(ctx, @src(), sub.get(), .{ .role = .small, .color = .muted });
    provider_row.end(ctx);

    try Gap.put_h(ctx, @src(), ctx.metrics.gap(.lg));

    // 4 summary stats: Cost, Tokens, Per 1M tokens, Cache hit.
    var cost_buf: [format.TEXT_MAX]u8 = undefined;
    var tok_buf: [format.TEXT_MAX]u8 = undefined;
    var per_m_buf: [format.TEXT_MAX]u8 = undefined;
    var hit_buf: [format.TEXT_MAX]u8 = undefined;

    const priced_tokens = totals.total_tokens -| totals.unpriced_tokens;
    const per_m_text: []const u8 = if (priced_tokens > 0 and !cost_unknown) blk: {
        const rate_per_m = (cost.total / @as(f64, @floatFromInt(priced_tokens))) * 1_000_000.0;
        break :blk format.money(&per_m_buf, rate_per_m);
    } else "–";
    const total_in = totals.input_tokens +| totals.cache_read_tokens +| totals.cache_write_tokens;
    const hit_text: []const u8 = if (total_in > 0)
        format.percent(&hit_buf, @as(f64, @floatFromInt(totals.cache_read_tokens)) /
            @as(f64, @floatFromInt(total_in)))
    else
        "–";

    const Stat = struct { label: []const u8, value: []const u8 };
    const stats = [_]Stat{
        .{
            .label = "Cost",
            .value = if (cost_unknown) "Unpriced" else format.money(&cost_buf, cost.total),
        },
        .{ .label = "Tokens", .value = format.tokens(&tok_buf, totals.total_tokens) },
        .{ .label = "Per 1M tokens", .value = per_m_text },
        .{ .label = "Cache hit", .value = hit_text },
    };
    const stat_row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_row().w_full().gap(.lg));
    for (stats, 0..) |stat, at| {
        try draw_flat_stat(ctx, @src(), stat.label, stat.value, .{
            .key = .{ .number = at },
        });
    }
    stat_row.end(ctx);

    try Gap.put_h(ctx, @src(), ctx.metrics.gap(.lg));

    // Single-provider usage history chart for this model.
    const chart_metric: Metric = if (cost_unknown or page.tab == .tokens) .tokens else .cost;
    const single_rollup = [_]ProviderRollup{.{
        .name = dlg.provider.get(),
        .cost = cost.total,
        .tokens = totals.total_tokens,
    }};
    if (dlg.fetch == .ready) {
        try draw_summary_chart(
            ctx,
            @src(),
            dlg.summary,
            page.window,
            page.fetched_at_ms,
            chart_metric,
            &single_rollup,
            page.chart_style,
            true,
            "usage_model_chart",
            99,
            ctx.metrics.line * 8.5,
        );
    } else if (dlg.fetch == .loading or dlg.fetch == .requested) {
        try LoadingRow.show(ctx, @src(), "Loading model history…", .{});
    }

    // Side-by-side monochrome Cost by type + Tokens by type share bars.
    const inner_w = @max(240, dialog_w - ctx.metrics.px(48, 2));
    const half_w = @max(140, (inner_w - ctx.metrics.gap(.lg)) * 0.5);
    const bars = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_row().w_full().gap(.lg));
    if (!cost_unknown) {
        const c_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_col().flex_1().min_w(0));
        const cp = cost_parts(cost, theme);
        try draw_share_bar(
            ctx,
            @src(),
            "Cost by type",
            "usage_model_cost_bar",
            &cp,
            .cost,
            half_w,
            layout,
            10,
            false,
        );
        c_col.end(ctx);
    }
    const t_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_col().flex_1().min_w(0));
    const tp = token_parts(totals, theme);
    try draw_share_bar(
        ctx,
        @src(),
        "Tokens by type",
        "usage_model_tok_bar",
        &tp,
        .tokens,
        half_w,
        layout,
        11,
        false,
    );
    t_col.end(ctx);
    bars.end(ctx);

    if (totals.unpriced_tokens > 0) {
        try Gap.put_h(ctx, @src(), ctx.metrics.gap(.lg));
        const foot = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center());
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Button.wide(ctx, @src(), "Set price", .{
            .tag = "usage_model_set_price",
            .variant = .secondary,
        })) {
            page.form[@backingInt(Field.provider)].set(dlg.provider.get());
            page.form[@backingInt(Field.model)].set(dlg.label.get());
            dlg.deinit();
            page.open_overrides_modal(ctx);
        }
        foot.end(ctx);
    }
}
/// The width of the dialogs of this page: one size, less in a window that is too narrow.
fn dialog_width(ctx: *const titan.Context) f32 {
    const m = &ctx.metrics;
    return @min(m.px(DIALOG_MAX_W, m.size.width), m.size.width - m.gap(.xxxl));
}

fn draw_overrides_modal(page: *UsagePage, ctx: *titan.Context) Error!void {
    var modal_open = page.overrides_open;
    const dialog_w = dialog_width(ctx);
    const modal = titan.Dialog.new()
        .tag("usage_overrides_dialog")
        .close_on_escape(true)
        .close_on_outside_press(true)
        .width(dialog_w);
    const result = try modal.begin(ctx, @src(), &modal_open);
    if (!modal_open) {
        page.overrides_open = false;
        ctx.refresh(@src());
        return;
    }
    _ = result.card orelse return;
    defer modal.end(ctx);

    if (try DialogHeader.show(ctx, @src(), "Model prices", .{
        .close_tag = "usage_overrides_close",
        .close_label = "Close model prices",
    })) {
        page.overrides_open = false;
        ctx.refresh(@src());
        return;
    }

    if (page.overrides_state == .idle) {
        page.overrides_state = .requested;
        page.override_call = .list;
        ctx.refresh(@src());
    }
    _ = try titan.label(
        ctx,
        @src(),
        "Prices in US dollars per million tokens. A manual price replaces the list price " ++
            "of its model.",
        .{ .role = .small, .color = .muted },
    );
    if (page.override_status.len > 0) {
        _ = try titan.label(ctx, @src(), page.override_status.get(), .{
            .tag = "usage_override_status",
            .role = .small,
        });
    }
    switch (page.overrides_state) {
        .idle, .requested => try LoadingRow.show(ctx, @src(), "Reading the prices…", .{}),
        .failed => {},
        .ready => if (page.overrides.len == 0) {
            _ = try EmptyState.new("No manual prices")
                .variant(.compact)
                .tag("usage_overrides_empty")
                .show(ctx, @src());
        },
    }
    for (page.overrides, 0..) |row, at| {
        var title: Message = .{};
        title.print("{s} · {s}", .{ row.provider, row.model });
        var rates: Message = .{};
        var writer: std.Io.Writer = .fixed(&rates.bytes);
        const names = [_][]const u8{ "input", "output", "cache_read", "cache_write" };
        const shown = [_][]const u8{ "Input", "Output", "Cache read", "Cache write" };
        for (names, shown) |name, label| {
            const value = snapshot_rate(row.snapshot, name) orelse continue;
            var money: [format.TEXT_MAX]u8 = undefined;
            if (writer.end > 0) writer.writeAll(" · ") catch break;
            writer.print("{s} {s}", .{ label, format.money(&money, value) }) catch break;
        }
        rates.len = @intCast(writer.end);
        const key: titan.id.Key = .{ .number = at };
        _ = try SettingsRow.new(title.get()).key(key).description(rates.get()).begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var tag: Message = .{};
        tag.print("usage_override_delete_{d}", .{at});
        if (try titan.Button.wide(ctx, @src(), "Delete", .{
            .key = key,
            .tag = tag.get(),
            .variant = .secondary,
        })) {
            page.pending_provider.set(row.provider);
            page.pending_model.set(row.model);
            page.override_call = .delete;
            ctx.refresh(@src());
        }
    }
    for (
        &page.form,
        FIELD_TITLES,
        FIELD_PLACEHOLDERS,
        FIELD_TAGS,
        0..,
    ) |*field, title, hint, tag, at| {
        const key: titan.id.Key = .{ .number = at };
        _ = try SettingsRow.new(title).key(key).begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var buffer: titan.TextField.TextBuffer = .{ .bytes = &field.bytes, .len = field.len };
        _ = try titan.TextField.new(key)
            .value(&buffer)
            .tag(tag)
            .placeholder(hint)
            .show(ctx, @src());
        field.len = @intCast(buffer.len);
    }
    if (page.form_error.len > 0) {
        _ = try titan.label(ctx, @src(), page.form_error.get(), .{
            .tag = "usage_ov_error",
            .role = .small,
            .color = .danger,
        });
    }
    if (try titan.Button.wide(ctx, @src(), "Save override", .{ .tag = "usage_ov_save" })) {
        page.submit();
        ctx.refresh(@src());
    }
}

/// Checks the form; a good form asks for the set call.
fn submit(page: *UsagePage) void {
    page.form_error.len = 0;
    const provider = std.mem.trim(u8, page.form[@backingInt(Field.provider)].get(), " \t\r\n");
    const model = std.mem.trim(u8, page.form[@backingInt(Field.model)].get(), " \t\r\n");
    if (provider.len == 0 or model.len == 0) {
        return page.form_error.set("Enter a provider and a model");
    }
    const input = rate(page.form[@backingInt(Field.input)].get(), true) catch
        return page.bad_rate(FIELD_TITLES[@backingInt(Field.input)]);
    const output = rate(page.form[@backingInt(Field.output)].get(), true) catch
        return page.bad_rate(FIELD_TITLES[@backingInt(Field.output)]);
    const cache_read = rate(page.form[@backingInt(Field.cache_read)].get(), false) catch
        return page.bad_rate(FIELD_TITLES[@backingInt(Field.cache_read)]);
    const cache_write = rate(page.form[@backingInt(Field.cache_write)].get(), false) catch
        return page.bad_rate(FIELD_TITLES[@backingInt(Field.cache_write)]);
    page.pending_provider.set(provider);
    page.pending_model.set(model);
    page.pending_rates = .{
        .input = input.?,
        .output = output.?,
        .cache_read = cache_read,
        .cache_write = cache_write,
    };
    page.override_call = .set;
}

fn rate(raw: []const u8, required: bool) error{Invalid}!?f64 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return if (required) error.Invalid else null;
    const value = std.fmt.parseFloat(f64, text) catch return error.Invalid;
    if (!std.math.isFinite(value) or value < 0) return error.Invalid;
    return value;
}

fn bad_rate(page: *UsagePage, field: []const u8) void {
    page.form_error.print("{s}: enter a number of 0 or more", .{field});
}

test "usage page: a negative price is refused" {
    var page: UsagePage = .{};
    page.form[@backingInt(Field.provider)].set("openai");
    page.form[@backingInt(Field.model)].set("m-1");
    page.form[@backingInt(Field.input)].set("-1");
    page.form[@backingInt(Field.output)].set("2");
    page.submit();
    try std.testing.expectEqual(@as(?wire.XPriceOverrideAction, null), page.override_call);
    try std.testing.expect(page.form_error.len > 0);
}
