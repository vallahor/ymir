//! Standalone Usage screen: tokens and cost of model calls by provider, day, type and group,
//! provider rate limits and manual model price overrides. The screen owns its filters and last
//! reply; the GUI loop (link.zig) takes the host calls the screen asks for.
const UsagePage = @This();
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const wire = ymir_client.wire;
const format = ymir_client.usage_format;
const Gap = ymui.components.Gap;
const IconButton = ymui.components.IconButton;
const PageColumn = ymui.components.PageColumn;
const SettingsRow = ymui.components.SettingsRow;
const Collapsible = ymui.components.Collapsible;
const EmptyState = ymui.components.EmptyState;
const Tooltip = ymui.components.Tooltip;
const elements = ymui.elements;
const div = elements.div;
const chart = ymui.chart;

pub const Error = ymui.context.Error;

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

const SCOPE_LABELS = [_][]const u8{ "Global", "Project", "Session" };
const WINDOWS = [_]wire.UsageWindow{ .h24, .d7, .d30, .d90 };
const WINDOW_LABELS_WIDE = [_][]const u8{ "Past 24h", "7 days", "30 days", "90 days" };
const WINDOW_LABELS_COMPACT = [_][]const u8{ "24h", "7d", "30d", "90d" };
const TAB_LABELS = [_][]const u8{ "Cost", "Tokens", "Limits" };

const GROUPS_GLOBAL = [_]wire.UsageGroupBy{ .model, .day, .project, .session };
const GROUP_LABELS_GLOBAL = [_][]const u8{ "Model", "Day", "Project", "Session" };
const GROUPS_PROJECT = [_]wire.UsageGroupBy{ .model, .day, .session };
const GROUP_LABELS_PROJECT = [_][]const u8{ "Model", "Day", "Session" };
const GROUPS_SESSION = [_]wire.UsageGroupBy{ .model, .day };
const GROUP_LABELS_SESSION = [_][]const u8{ "Model", "Day" };

const BOTTOM_BORDER: ymui.element.Sides = .{
    .left = false,
    .right = false,
    .top = false,
    .bottom = true,
};
const TOP_BORDER: ymui.element.Sides = .{
    .left = false,
    .right = false,
    .top = true,
    .bottom = false,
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

pub fn deinit(page: *UsagePage) void {
    if (page.summary_arena) |*arena| arena.deinit();
    if (page.overrides_arena) |*arena| arena.deinit();
    page.* = undefined;
}

/// True when the page waits for a host call.
pub fn wants_call(page: *const UsagePage) bool {
    return page.fetch == .requested or page.override_call != null or page.refresh_prices or
        page.popover_requested;
}

/// Opens the standalone Usage screen, optionally switching scope, and always requests a fresh
/// summary so current prices apply immediately on entry.
pub fn modal_max_size(m: *const ymui.Metrics) ymui.metrics.Size {
    return .{
        .width = m.px(MODAL_MAX_W, m.modal_max.width),
        .height = m.px(MODAL_MAX_H, m.modal_max.height),
    };
}

pub fn open(page: *UsagePage, scope: ?wire.UsageScope, ctx: *ymui.Context) void {
    page.shown = true;
    page.overrides_open = false;
    if (scope) |next| {
        page.scope = next;
        page.normalize_group_by();
    }
    page.request(ctx);
}

/// Switches to `scope`, opens the screen, and requests a fresh summary from the host.
pub fn open_scope(page: *UsagePage, scope: wire.UsageScope, ctx: *ymui.Context) void {
    page.open(scope, ctx);
}

/// Closes the standalone Usage screen back to the chat workspace.
pub fn close(page: *UsagePage, ctx: *ymui.Context) void {
    page.shown = false;
    ctx.focus = .none;
    ctx.refresh(@src());
}

fn normalize_group_by(page: *UsagePage) void {
    const allowed = groups_for(page.scope);
    for (allowed) |group| {
        if (group == page.group_by) return;
    }
    page.group_by = .model;
}

fn groups_for(scope: wire.UsageScope) []const wire.UsageGroupBy {
    return switch (scope) {
        .global => &GROUPS_GLOBAL,
        .project => &GROUPS_PROJECT,
        .session => &GROUPS_SESSION,
    };
}

fn group_labels_for(scope: wire.UsageScope) []const []const u8 {
    return switch (scope) {
        .global => &GROUP_LABELS_GLOBAL,
        .project => &GROUP_LABELS_PROJECT,
        .session => &GROUP_LABELS_SESSION,
    };
}

fn request(page: *UsagePage, ctx: *ymui.Context) void {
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
    section_gap: f32,
    hero_gap: f32,
    hero_left_w: f32,
    dot_side: f32,
    share_bar_h: f32,
    share_bar_gap: f32,
    share_seg_min: f32,
    share_bar_min_w: f32,
    share_bar_max_w: f32,
    row_bar_h: f32,
    row_bar_w: f32,
    row_bar_min_w: f32,
    col_rank_w: f32,
    col_cost_w: f32,
    col_share_w: f32,
    col_tokens_w: f32,
    limit_gap: f32,
    single_row_header: bool,
    stacked_controls_header: bool,
    wide_window_labels: bool,
    wide_hero: bool,
    totals_cols: usize,
    legend_per_row: usize,
    wide_table: bool,

    fn of(ctx: *const ymui.Context, panel_width: f32) Layout {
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
            .scope_select_w = em * 5.2,
            .provider_select_w = em * 7.0,
            .section_gap = em * 0.75,
            .hero_gap = em * 0.35,
            .hero_left_w = em * 13.8,
            .dot_side = m.px(8, 1),
            .share_bar_h = m.px(8, 1),
            .share_bar_gap = m.px(2, 0),
            .share_seg_min = m.px(4, 1),
            .share_bar_min_w = em * 2,
            .share_bar_max_w = @min(inner_width, em * 26),
            .row_bar_h = m.px(2, 1),
            .row_bar_w = m.px(192, 12),
            .row_bar_min_w = m.px(8, 1),
            .col_rank_w = em * 1.4,
            .col_cost_w = em * 4.4,
            .col_share_w = em * 3.4,
            .col_tokens_w = em * 4.2,
            .limit_gap = em * 0.4,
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
pub fn draw(page: *UsagePage, ctx: *ymui.Context, panel_width: f32) Error!void {
    if (page.fetch == .idle) page.fetch = .requested;
    const layout = Layout.of(ctx, panel_width);
    const root = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("usage_root")
        .flex_col().w_full().h_full());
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
    try page.draw_overrides_section(ctx, layout);
}

fn draw_header(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
    const header = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("usage_header")
        .flex_col().w_full().min_h(layout.header_min_h).px(.lg).py(.sm).gap(.sm)
        .border(.hairline).border_sides(BOTTOM_BORDER).border_color(.border_variant));
    defer header.end(ctx);

    if (layout.single_row_header) {
        const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        defer row.end(ctx);
        try page.draw_header_title(ctx);
        try page.draw_header_pickers(ctx, layout);
        try ymui.spacer(ctx, @src(), .none);
        try page.draw_header_right(ctx, layout);
    } else if (layout.stacked_controls_header) {
        const top = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_header_title(ctx);
        try ymui.spacer(ctx, @src(), .none);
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
        try ymui.spacer(ctx, @src(), .none);
        try page.draw_header_actions(ctx, layout);
        top.end(ctx);

        const bottom = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm));
        try page.draw_window_control(ctx, false);
        try ymui.spacer(ctx, @src(), .none);
        try page.draw_tab_control(ctx);
        bottom.end(ctx);
    }
}

fn draw_header_title(page: *UsagePage, ctx: *ymui.Context) Error!void {
    _ = page;
    _ = try ymui.label(ctx, @src(), "Usage", .{
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
        .wrap = .none,
    });
}

fn draw_header_pickers(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
    if (!layout.stacked_controls_header) {
        _ = try ymui.label(ctx, @src(), "/", .{ .role = .small, .color = .muted, .wrap = .none });
    }
    var scope_sel: u32 = @backingInt(page.scope);
    if ((try ymui.components.Select.new(&scope_sel, &SCOPE_LABELS)
        .tag("usage_scope")
        .accessible_label("Scope")
        .width(layout.scope_select_w)
        .show(ctx, @src())).changed and scope_sel < SCOPE_LABELS.len)
    {
        page.scope = std.enums.values(wire.UsageScope)[scope_sel];
        page.normalize_group_by();
        page.request(ctx);
    }
    _ = try ymui.label(ctx, @src(), "/", .{ .role = .small, .color = .muted, .wrap = .none });
    var items: [PROVIDERS_MAX + 1][]const u8 = undefined;
    items[0] = "All providers";
    var prov_sel: u32 = 0;
    for (page.providers[0..page.providers_len], 1..) |*name, at| {
        items[at] = name.get();
        if (std.mem.eql(u8, name.get(), page.provider.get())) prov_sel = @intCast(at);
    }
    if ((try ymui.components.Select.new(&prov_sel, items[0 .. page.providers_len + 1])
        .tag("usage_provider")
        .accessible_label("Provider")
        .width(layout.provider_select_w)
        .show(ctx, @src())).changed and prov_sel <= page.providers_len)
    {
        page.provider.set(if (prov_sel == 0) "" else items[prov_sel]);
        page.request(ctx);
    }
}

fn draw_header_right(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
    try page.draw_window_control(ctx, layout.wide_window_labels);
    try page.draw_tab_control(ctx);
    try page.draw_header_actions(ctx, layout);
}

fn draw_window_control(page: *UsagePage, ctx: *ymui.Context, wide_labels: bool) Error!void {
    var selected: u32 = 2; // default d30
    for (WINDOWS, 0..) |win, at| {
        if (win == page.window) selected = @intCast(at);
    }
    const labels = if (wide_labels) &WINDOW_LABELS_WIDE else &WINDOW_LABELS_COMPACT;
    if (try ymui.Segmented.new(&selected, labels)
        .tag("usage_window")
        .accessible_label("Window")
        .show(ctx, @src()))
    {
        if (selected < WINDOWS.len) {
            page.window = WINDOWS[selected];
            page.request(ctx);
        }
    }
}

fn draw_tab_control(page: *UsagePage, ctx: *ymui.Context) Error!void {
    var selected: u32 = @backingInt(page.tab);
    if (try ymui.Segmented.new(&selected, &TAB_LABELS)
        .tag("usage_tab")
        .accessible_label("View")
        .show(ctx, @src()))
    {
        page.tab = std.enums.values(UsageTab)[selected];
        page.request(ctx);
    }
}

fn draw_header_actions(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
    if (try IconButton.button(ctx, @src(), .refresh, .{
        .shape = .action,
        .side = layout.action_side,
        .tag = "usage_refresh",
        .tooltip_text = "Refresh",
        .accessible_label = "Refresh usage",
    })) {
        page.request(ctx);
    }
    if (try IconButton.button(ctx, @src(), .close, .{
        .shape = .action,
        .side = layout.action_side,
        .tag = "usage_close",
        .tooltip_text = "Close",
        .accessible_label = "Close usage",
    })) {
        page.close(ctx);
    }
}

fn draw_body(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
    if (page.scope == .session) {
        const sub = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_row().w_full().items_center().gap(.sm).pb(.sm));
        if (try ymui.Toggle.draw(ctx, @src(), "Include subagents", &page.include_subagents, .{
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
        .failed => _ = try ymui.label(ctx, @src(), page.failure.get(), .{
            .tag = "usage_error",
            .role = .small,
            .color = .danger,
        }),
        .idle, .requested, .loading, .ready => {},
    }
    if (page.summary_arena == null) {
        if (page.fetch != .failed) {
            _ = try ymui.label(ctx, @src(), "Reading usage…", .{
                .tag = "usage_loading",
                .role = .small,
                .color = .muted,
            });
        }
        return;
    }

    switch (page.tab) {
        .cost => try page.draw_metric_view(ctx, .cost, layout),
        .tokens => try page.draw_metric_view(ctx, .tokens, layout),
        .limits => try page.draw_limits(ctx, layout),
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

fn provider_color(rollups: []const ProviderRollup, name: []const u8) ymui.command.ColorToken {
    const key = if (name.len > 0) name else "Unknown";
    if (find_rollup(rollups, key)) |idx| return chart.palette[idx % chart.SERIES_MAX];
    return chart.palette[0];
}

fn draw_metric_view(
    page: *UsagePage,
    ctx: *ymui.Context,
    metric: Metric,
    layout: Layout,
) Error!void {
    var rollup_buf: [chart.SERIES_MAX]ProviderRollup = undefined;
    const rollups = build_provider_rollups(page.summary, metric, &rollup_buf);

    // 1. 2-column Hero: total + providers left, smooth curved Daily area chart right.
    try page.draw_hero(ctx, metric, rollups, layout);

    // 2. Flat horizontal Totals strip.
    try Gap.put_h(ctx, @src(), layout.section_gap);
    try page.draw_totals_strip(ctx, metric, layout);

    // 3. Slim rounded Cost-by-type / Tokens-by-type pill bar + legend.
    try Gap.put_h(ctx, @src(), layout.section_gap);
    try page.draw_type_share(ctx, metric, layout);

    // 4. Breakdown table with Model | Day toggle.
    try Gap.put_h(ctx, @src(), layout.section_gap);
    try page.draw_breakdown(ctx, metric, rollups, layout);

    // 5. Optional unlisted models notice.
    if (page.summary.unlisted_models.len > 0) {
        try Gap.put_h(ctx, @src(), layout.section_gap);
        try page.draw_unlisted_notice(ctx, layout);
    }
}

fn draw_hero(
    page: *UsagePage,
    ctx: *ymui.Context,
    metric: Metric,
    rollups: []const ProviderRollup,
    layout: Layout,
) Error!void {
    const hero = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).tag("usage_hero").flex_row().w_full().gap(.lg).items_start()
    else
        div().at(@src()).tag("usage_hero").flex_col().w_full().gap(.lg));
    defer hero.end(ctx);

    // Left column (~276 px when wide): total headline + provider breakdown rows.
    const left = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).tag("usage_hero_left").flex_col()
            .w(.{ .fixed = layout.hero_left_w }).gap(.xs)
    else
        div().at(@src()).tag("usage_hero_left").flex_col().w_full().gap(.xs));
    {
        const summary = page.summary;
        var val_buf: [format.TEXT_MAX]u8 = undefined;
        var subtitle: Message = .{};
        const sess_word: []const u8 = if (summary.totals.sessions_count == 1)
            "session"
        else
            "sessions";
        switch (metric) {
            .cost => {
                _ = try ymui.label(ctx, @src(), format.money(&val_buf, summary.cost.total), .{
                    .tag = "usage_kpi_cost",
                    .role = .h1,
                    .color = .strong,
                });
                if (summary.totals.sessions_count > 0 or summary.totals.model_calls == 0) {
                    subtitle.print("{d} {s} · API estimate", .{
                        summary.totals.sessions_count,
                        sess_word,
                    });
                } else {
                    subtitle.print("{d} calls · API estimate", .{summary.totals.model_calls});
                }
            },
            .tokens => {
                _ = try ymui.label(
                    ctx,
                    @src(),
                    format.tokens(&val_buf, summary.totals.total_tokens),
                    .{
                        .tag = "usage_kpi_tokens",
                        .role = .h1,
                        .color = .strong,
                    },
                );
                subtitle.print("{d} calls · {d} {s}", .{
                    summary.totals.model_calls,
                    summary.totals.sessions_count,
                    sess_word,
                });
            },
        }
        _ = try ymui.label(ctx, @src(), subtitle.get(), .{
            .role = .small,
            .color = .muted,
        });

        if (rollups.len > 0) {
            try Gap.put_h(ctx, @src(), layout.hero_gap);
            const list = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .tag("usage_providers").flex_col().w_full().gap(.sm));
            defer list.end(ctx);

            var total_val: f64 = 0;
            for (rollups) |item| total_val += item.metric_value(metric);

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
                const dot_color = chart.palette[at % chart.SERIES_MAX];
                const key: ymui.id.Key = .{ .number = at };
                const item_id = try ctx.make_id(@src(), key);
                const item_box = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(item_id).flex_col().w_full(),
                );
                const row_id = try ctx.make_id(@src(), key);
                const row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(row_id).flex_row().w_full().items_center().gap(.sm),
                );
                {
                    var tree = elements.open(ctx);
                    defer tree.close();
                    try tree.lower(ctx, div().with_id(try ctx.make_id(@src(), .{ .number = at }))
                        .w(.{ .fixed = layout.dot_side }).h(.{ .fixed = layout.dot_side })
                        .rounded(.pill).bg(dot_color));
                }
                _ = try ymui.label(ctx, @src(), item.name, .{
                    .key = key,
                    .role = .ui,
                    .color = .text,
                    .wrap = .none,
                });
                if (item.sessions > 0) {
                    var sess_msg: Message = .{};
                    sess_msg.print("{d} {s}", .{
                        item.sessions,
                        if (item.sessions == 1) "session" else "sessions",
                    });
                    _ = try ymui.label(ctx, @src(), sess_msg.get(), .{
                        .key = key,
                        .role = .small,
                        .color = .muted,
                        .wrap = .none,
                    });
                }
                try ymui.spacer(ctx, @src(), key);
                _ = try ymui.label(ctx, @src(), amount_text(&amt_buf, metric, row_val), .{
                    .key = key,
                    .role = .ui,
                    .color = .strong,
                    .wrap = .none,
                });
                row.end(ctx);

                const sub_id = try ctx.make_id(@src(), key);
                const sub_row = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(sub_id).flex_row().w_full().items_center(),
                );
                try ymui.spacer(ctx, @src(), key);
                _ = try ymui.label(ctx, @src(), share_line.get(), .{
                    .key = key,
                    .role = .small,
                    .color = .muted,
                    .wrap = .none,
                });
                sub_row.end(ctx);
                item_box.end(ctx);
            }
        }
    }
    left.end(ctx);

    // Right column (flex grow): Daily cost / Daily tokens smooth curved multi-series area chart.
    const right = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).tag("usage_hero_right").flex_col().flex_1().min_w(0).gap(.sm)
    else
        div().at(@src()).tag("usage_hero_right").flex_col().w_full().gap(.sm));
    defer right.end(ctx);

    try page.draw_daily(ctx, metric, rollups, layout);
}

fn draw_totals_strip(
    page: *UsagePage,
    ctx: *ymui.Context,
    metric: Metric,
    layout: Layout,
) Error!void {
    const totals = page.summary.totals;
    const cost = page.summary.cost;

    const section = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("usage_totals_strip").flex_col().w_full().pt(.md).gap(.sm)
        .border(.hairline).border_sides(TOP_BORDER).border_color(.border_variant));
    defer section.end(ctx);

    _ = try ymui.label(ctx, @src(), "Totals", .{
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
    });

    var all_tok: [format.TEXT_MAX]u8 = undefined;
    var cached_tok: [format.TEXT_MAX]u8 = undefined;
    var uncached_tok: [format.TEXT_MAX]u8 = undefined;
    var out_tok: [format.TEXT_MAX]u8 = undefined;
    var sav_usd: [format.TEXT_MAX]u8 = undefined;

    const cached_input = totals.cache_read_tokens + totals.cache_write_tokens;

    const Cell = struct {
        label: []const u8,
        value: []const u8,
        tag: []const u8 = "",
        color: ymui.command.ColorToken = .strong,
    };

    const cells = [_]Cell{
        .{
            .label = "Processed tokens",
            .value = format.tokens(&all_tok, totals.total_tokens),
            .tag = if (metric == .cost) "usage_kpi_tokens" else "",
        },
        .{
            .label = "Cached input",
            .value = format.tokens(&cached_tok, cached_input),
        },
        .{
            .label = "Uncached input",
            .value = format.tokens(&uncached_tok, totals.input_tokens),
        },
        .{
            .label = "Output",
            .value = format.tokens(&out_tok, totals.output_tokens),
        },
        .{
            .label = "Cache savings",
            .value = format.money(&sav_usd, cost.cache_savings),
            .tag = "usage_kpi_savings",
            .color = if (cost.cache_savings > 0) .success else .strong,
        },
    };

    const cols = layout.totals_cols;
    var start: usize = 0;
    while (start < cells.len) : (start += cols) {
        const end = @min(start + cols, cells.len);
        const row_id = try ctx.make_id(@src(), .{ .number = start });
        const row = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(row_id).flex_row().w_full().gap(.md),
        );
        for (cells[start..end], start..) |cell, at| {
            const key: ymui.id.Key = .{ .number = at };
            const col_id = try ctx.make_id(@src(), key);
            const col = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(col_id).flex_col().flex_1().min_w(0).gap(.xs),
            );
            _ = try ymui.label(ctx, @src(), cell.label, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            _ = try ymui.label(ctx, @src(), cell.value, .{
                .key = key,
                .tag = cell.tag,
                .role = .h3,
                .color = cell.color,
                .wrap = .none,
            });
            col.end(ctx);
        }
        row.end(ctx);
    }
}

const Part = struct {
    name: []const u8,
    value: f64,
    color: ymui.command.ColorToken,
};

fn draw_type_share(
    page: *UsagePage,
    ctx: *ymui.Context,
    metric: Metric,
    layout: Layout,
) Error!void {
    const cost = page.summary.cost;
    const totals = page.summary.totals;
    const parts = switch (metric) {
        .cost => [_]Part{
            .{ .name = "Input", .value = cost.input, .color = .accent },
            .{ .name = "Cache read", .value = cost.cache_read, .color = .success },
            .{ .name = "Cache write", .value = cost.cache_write, .color = .warning },
            .{ .name = "Output", .value = cost.output, .color = .danger },
            .{ .name = "Other", .value = cost.other, .color = .muted },
        },
        .tokens => [_]Part{
            .{ .name = "Input", .value = @floatFromInt(totals.input_tokens), .color = .accent },
            .{
                .name = "Cache read",
                .value = @floatFromInt(totals.cache_read_tokens),
                .color = .success,
            },
            .{
                .name = "Cache write",
                .value = @floatFromInt(totals.cache_write_tokens),
                .color = .warning,
            },
            .{ .name = "Output", .value = @floatFromInt(totals.output_tokens), .color = .danger },
            .{
                .name = "Reasoning",
                .value = @floatFromInt(totals.reasoning_tokens),
                .color = .muted,
            },
        },
    };

    const bar_tag = switch (metric) {
        .cost => "usage_cost_type",
        .tokens => "usage_token_type",
    };

    const section = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_col().w_full().pt(.md).gap(.sm)
        .border(.hairline).border_sides(TOP_BORDER).border_color(.border_variant));
    defer section.end(ctx);

    _ = try ymui.label(ctx, @src(), if (metric == .cost) "Cost by type" else "Tokens by type", .{
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
    });

    var visible: [parts.len]Part = undefined;
    var visible_len: usize = 0;
    var total: f64 = 0;
    for (parts) |part| {
        if (part.value > 0) {
            visible[visible_len] = part;
            visible_len += 1;
            total += part.value;
        }
    }
    if (total <= 0 or visible_len == 0) {
        _ = try ymui.label(ctx, @src(), "Nothing in this window", .{
            .key = .{ .number = @backingInt(metric) },
            .role = .small,
            .color = .muted,
        });
        return;
    }
    const shown_parts = visible[0..visible_len];

    // Slim 8 px tall segmented bar with capped width, ~2 px gaps, pill ends, and hover tips.
    const bar_id = try ctx.make_id(@src(), .{ .number = @backingInt(metric) });
    const bar_width = @max(layout.share_bar_min_w, layout.share_bar_max_w);
    const gap_px = layout.share_bar_gap;
    const min_seg = layout.share_seg_min;
    const min_total = min_seg * @as(f32, @floatFromInt(visible_len));
    const gaps_total = gap_px * @as(f32, @floatFromInt(visible_len - 1));
    const avail = @max(min_total, bar_width - gaps_total);

    var seg_widths: [parts.len]f32 = @splat(0);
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
        .flex_row().w(.{ .fixed = bar_width }).h(.{ .fixed = layout.share_bar_h }).items_center());
    for (shown_parts, 0..) |part, at| {
        if (at > 0) {
            var gap_tree = elements.open(ctx);
            defer gap_tree.close();
            const gap_id = try ctx.make_id(@src(), .{ .number = at });
            try gap_tree.lower(ctx, div().with_id(gap_id).w(.{ .fixed = gap_px }));
        }
        const key: ymui.id.Key = .{ .number = at };
        const seg_id = try ctx.make_id(@src(), key);
        const seg_hit = try ymui.element.interact(ctx, @src(), seg_id, .{ .tab = null });
        var seg_tag: Message = .{};
        seg_tag.print("usage_type_seg_{d}", .{at});
        {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, div().with_id(seg_id).hit(seg_hit).tag(seg_tag.get())
                .w(.{ .fixed = seg_widths[at] }).h(.{ .fixed = layout.share_bar_h })
                .rounded(.pill).bg(part.color));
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

    // Inline legend directly below the bar: non-zero segments only, compact 1-2 line wrap.
    const legend_box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("usage_type_legend").flex_col().w_full().gap(.xs));
    defer legend_box.end(ctx);
    const per_row = @min(shown_parts.len, layout.legend_per_row);
    var idx: usize = 0;
    while (idx < shown_parts.len) : (idx += per_row) {
        const end = @min(idx + per_row, shown_parts.len);
        const leg_id = try ctx.make_id(@src(), .{ .number = idx });
        const leg = try elements.open(ctx).begin_and_close(
            ctx,
            div().with_id(leg_id).flex_row().w_full().gap(.md).items_center(),
        );
        for (shown_parts[idx..end], idx..) |part, at| {
            var amt_buf: [format.TEXT_MAX]u8 = undefined;
            const key: ymui.id.Key = .{ .number = at };
            const item_id = try ctx.make_id(@src(), key);
            const item = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(item_id).flex_row().items_center().gap(.xs),
            );
            {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, div().with_id(try ctx.make_id(@src(), .{ .number = at }))
                    .w(.{ .fixed = layout.dot_side }).h(.{ .fixed = layout.dot_side })
                    .rounded(.pill).bg(part.color));
            }
            _ = try ymui.label(ctx, @src(), part.name, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            _ = try ymui.label(ctx, @src(), amount_text(&amt_buf, metric, part.value), .{
                .key = key,
                .role = .small,
                .color = .strong,
                .wrap = .none,
            });
            item.end(ctx);
        }
        leg.end(ctx);
    }
}

fn day_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Smooth curved multi-series `.area` chart per day by provider, matching hero provider colors.
fn draw_daily(
    page: *UsagePage,
    ctx: *ymui.Context,
    metric: Metric,
    rollups: []const ProviderRollup,
    layout: Layout,
) Error!void {
    const daily = page.summary.daily;
    const head = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_hero)
        div().at(@src()).flex_row().w_full().items_center().gap(.sm)
    else
        div().at(@src()).flex_col().w_full().gap(.xs));
    _ = try ymui.label(ctx, @src(), if (metric == .cost) "Daily cost" else "Daily tokens", .{
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
        .wrap = .none,
    });
    if (daily.len == 0) {
        head.end(ctx);
        _ = try ymui.label(ctx, @src(), "No usage in this window", .{
            .key = .{ .number = @backingInt(metric) },
            .tag = "usage_daily_empty",
            .role = .small,
            .color = .muted,
        });
        return;
    }

    var seen: [DAYS_SCAN_MAX][]const u8 = undefined;
    var seen_len: usize = 0;
    for (daily) |point| {
        if (find(seen[0..seen_len], point.day_ymd) != null) continue;
        if (seen_len == DAYS_SCAN_MAX) break;
        seen[seen_len] = point.day_ymd;
        seen_len += 1;
    }
    std.mem.sort([]const u8, seen[0..seen_len], {}, day_less);
    const days = seen[seen_len -| DAYS_MAX..seen_len];
    var label_bufs: [DAYS_MAX][8]u8 = undefined;
    var labels: [DAYS_MAX][]const u8 = undefined;
    for (days, 0..) |day, at| labels[at] = format_day_short(day, &label_bufs[at]);

    // Seed series order from the sorted provider rollups so colors match the hero list 1-to-1.
    var names: [chart.SERIES_MAX][]const u8 = undefined;
    var names_len: usize = @min(rollups.len, chart.SERIES_MAX);
    for (0..names_len) |at| names[at] = rollups[at].name;

    var values: [chart.SERIES_MAX][DAYS_MAX]f64 = @splat(@splat(0));
    var day_totals: [DAYS_MAX]f64 = @splat(0);
    for (daily) |point| {
        const day = find(days, point.day_ymd) orelse continue;
        const prov = if (point.provider.len > 0) point.provider else "Unknown";
        const line = find(names[0..names_len], prov) orelse blk: {
            if (names_len < chart.SERIES_MAX) {
                names[names_len] = prov;
                names_len += 1;
                break :blk names_len - 1;
            }
            names[chart.SERIES_MAX - 1] = "Other";
            break :blk chart.SERIES_MAX - 1;
        };
        const amount: f64 = switch (metric) {
            .cost => point.cost_usd,
            .tokens => @floatFromInt(point.total_tokens),
        };
        values[line][day] += amount;
        day_totals[day] += amount;
    }

    var peak: f64 = 0;
    var sum: f64 = 0;
    var active_days: usize = 0;
    for (0..days.len) |at| {
        const v = day_totals[at];
        if (v > peak) peak = v;
        if (v > 0) active_days += 1;
        sum += v;
    }
    var series_peak: f64 = 0;
    for (0..names_len) |line| {
        for (0..days.len) |day| {
            if (values[line][day] > series_peak) series_peak = values[line][day];
        }
    }
    if (active_days > 0) {
        if (layout.wide_hero) try ymui.spacer(ctx, @src(), .none);
        var peak_buf: [format.TEXT_MAX]u8 = undefined;
        var avg_buf: [format.TEXT_MAX]u8 = undefined;
        var stats: Message = .{};
        stats.print("Peak {s} · Avg {s}/day", .{
            amount_text(&peak_buf, metric, peak),
            amount_text(&avg_buf, metric, sum / @as(f64, @floatFromInt(active_days))),
        });
        _ = try ymui.label(ctx, @src(), stats.get(), .{
            .key = .{ .number = @backingInt(metric) },
            .tag = "usage_daily_stats",
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    head.end(ctx);

    var series: [chart.SERIES_MAX]chart.Series = undefined;
    for (0..names_len) |at| {
        series[at] = .{
            .name = names[at],
            .y = values[at][0..days.len],
        };
    }
    const y_axis = nice_y_axis(series_peak, metric);
    try draw_chart(ctx, @src(), .{ .area = series[0..names_len] }, .{
        .key = .{ .number = @backingInt(metric) },
        .tag = "usage_daily_chart",
        .height = .{ .fixed = ctx.metrics.line * 9.5 },
        .x_scale = .{ .point = labels[0..days.len] },
        .y_scale = .{ .linear = .{ .start = 0, .end = y_axis.max } },
        .x_ticks = @intCast(@min(days.len, 3)),
        .y_ticks = y_axis.ticks,
        .y_tick_format = if (metric == .cost) .usd else .compact,
        .grid_lines = .horizontal,
        .smooth = true,
        .stacked = false,
        .area_alpha = 0.16,
        .area_stroke = true,
        .legend = .hide,
    });
}

const MONTHS = [_][]const u8{
    "JAN", "FEB", "MAR", "APR", "MAY", "JUN",
    "JUL", "AUG", "SEP", "OCT", "NOV", "DEC",
};

fn format_day_short(day_ymd: []const u8, buffer: *[8]u8) []const u8 {
    if (day_ymd.len >= 10 and day_ymd[4] == '-' and day_ymd[7] == '-') {
        const month = std.fmt.parseInt(u8, day_ymd[5..7], 10) catch 0;
        const day = std.fmt.parseInt(u8, day_ymd[8..10], 10) catch 0;
        if (month >= 1 and month <= 12 and day >= 1 and day <= 31) {
            return std.mem.print(buffer, "{s} {d}", .{ MONTHS[month - 1], day }) catch
                day_ymd[5..10];
        }
    }
    const n = @min(day_ymd.len, buffer.len);
    @memcpy(buffer[0..n], day_ymd[0..n]);
    return buffer[0..n];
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
    ctx: *ymui.Context,
    src: std.builtin.SourceLocation,
    data: chart.Data,
    options: chart.Options,
) Error!void {
    _ = chart.chart(ctx, src, data, options) catch |err| {
        if (as_context_error(err)) |cause| return cause;
        _ = try ymui.label(ctx, @src(), "Cannot draw this chart", .{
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
        .project => "Project",
        .session => "Session",
        .provider => "Provider",
    };
}

fn draw_breakdown(
    page: *UsagePage,
    ctx: *ymui.Context,
    metric: Metric,
    rollups: []const ProviderRollup,
    layout: Layout,
) Error!void {
    const section = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("usage_breakdown").flex_col().w_full().pt(.md).gap(.sm)
        .border(.hairline).border_sides(TOP_BORDER).border_color(.border_variant));
    defer section.end(ctx);

    // Header: "Breakdown" left, Model | Day (| Project | Session) segmented toggle right.
    const head = try elements.open(ctx).begin_and_close(ctx, if (layout.wide_table)
        div().at(@src()).flex_row().w_full().items_center().gap(.sm)
    else
        div().at(@src()).flex_col().w_full().gap(.xs));
    _ = try ymui.label(ctx, @src(), "Breakdown", .{
        .role = .ui,
        .color = .strong,
        .mods = .{ .bold = true },
        .wrap = .none,
    });
    if (layout.wide_table) try ymui.spacer(ctx, @src(), .none);
    const groups = groups_for(page.scope);
    const labels = group_labels_for(page.scope);
    var selected: u32 = 0;
    for (groups, 0..) |group, at| {
        if (group == page.group_by) selected = @intCast(at);
    }
    if (try ymui.Segmented.new(&selected, labels)
        .tag("usage_group")
        .accessible_label("Group by")
        .show(ctx, @src()))
    {
        if (selected < groups.len) {
            page.group_by = groups[selected];
            page.request(ctx);
        }
    }
    head.end(ctx);

    const rows = page.summary.rows;
    if (rows.len == 0) {
        _ = try ymui.label(ctx, @src(), "No model calls in this window", .{
            .tag = "usage_rows_empty",
            .role = .small,
            .color = .muted,
        });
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
            _ = try ymui.label(ctx, @src(), "#", .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            rank_col.end(ctx);
        }
        {
            const name_col = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .flex_row().flex_1().min_w(0));
            _ = try ymui.label(ctx, @src(), group_column_heading(page.group_by), .{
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
        const dot_color = provider_color(rollups, row.provider);
        const title = if (row.label.len > 0) row.label else row.key;
        var row_tag: Message = .{};
        row_tag.print("usage_row_{d}", .{at});
        var bar_tag: Message = .{};
        bar_tag.print("usage_row_bar_{d}", .{at});
        const key: ymui.id.Key = .{ .number = at };
        const fill_w = if (rel > 0) @max(layout.row_bar_min_w, layout.row_bar_w * rel) else 0;

        if (layout.wide_table) {
            const line_id = try ctx.make_id(@src(), key);
            const line = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(line_id).tag(row_tag.get()).flex_row().w_full()
                    .items_center().gap(.md).py(.sm)
                    .border(.hairline).border_sides(BOTTOM_BORDER).border_color(.border_variant),
            );
            {
                const rank_id = try ctx.make_id(@src(), key);
                const rank_cell = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().with_id(rank_id).flex_row().w(.{ .fixed = layout.col_rank_w }),
                );
                _ = try ymui.label(ctx, @src(), rank_text, .{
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
            {
                var tree = elements.open(ctx);
                defer tree.close();
                const dot_id = try ctx.make_id(@src(), key);
                try tree.lower(ctx, div().with_id(dot_id)
                    .w(.{ .fixed = layout.dot_side }).h(.{ .fixed = layout.dot_side })
                    .rounded(.pill).bg(dot_color));
            }
            _ = try ymui.label(ctx, @src(), title, .{
                .key = key,
                .role = .ui,
                .color = .text,
                .wrap = .none,
            });
            title_row.end(ctx);

            if (fill_w > 0) {
                var tree = elements.open(ctx);
                defer tree.close();
                const bar_id = try ctx.make_id(@src(), key);
                try tree.lower(ctx, div().with_id(bar_id).tag(bar_tag.get())
                    .w(.{ .fixed = fill_w }).h(.{ .fixed = layout.row_bar_h })
                    .rounded(.pill).bg(dot_color));
            }
            name_stack.end(ctx);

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
            const line = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(line_id).tag(row_tag.get()).flex_col().w_full().gap(.xs).py(.sm)
                    .border(.hairline).border_sides(BOTTOM_BORDER).border_color(.border_variant),
            );
            const top_id = try ctx.make_id(@src(), key);
            const top = try elements.open(ctx).begin_and_close(
                ctx,
                div().with_id(top_id).flex_row().w_full().items_center().gap(.sm),
            );
            _ = try ymui.label(ctx, @src(), rank_text, .{
                .key = key,
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, div().with_id(try ctx.make_id(@src(), .{ .number = at }))
                    .w(.{ .fixed = layout.dot_side }).h(.{ .fixed = layout.dot_side })
                    .rounded(.pill).bg(dot_color));
            }
            _ = try ymui.label(ctx, @src(), title, .{
                .key = key,
                .role = .ui,
                .color = .text,
                .wrap = .none,
            });
            try ymui.spacer(ctx, @src(), key);
            _ = try ymui.label(ctx, @src(), if (metric == .cost) cost_text else tok_text, .{
                .key = key,
                .role = .small,
                .color = .strong,
                .wrap = .none,
            });
            top.end(ctx);

            if (fill_w > 0) {
                var tree = elements.open(ctx);
                defer tree.close();
                const bar_id = try ctx.make_id(@src(), key);
                try tree.lower(ctx, div().with_id(bar_id).tag(bar_tag.get())
                    .w(.{ .fixed = @min(fill_w, layout.inner_width) })
                    .h(.{ .fixed = layout.row_bar_h })
                    .rounded(.pill).bg(dot_color));
            }
            var sub: Message = .{};
            sub.print("{s} · {s} · {s} tokens", .{ cost_text, share_text, tok_text });
            _ = try ymui.label(ctx, @src(), sub.get(), .{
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
        _ = try ymui.label(ctx, @src(), more.get(), .{ .role = .small, .color = .muted });
    }
}

fn draw_table_cell(
    ctx: *ymui.Context,
    text: []const u8,
    width: f32,
    color: ymui.command.ColorToken,
    role: ymui.metrics.TextRole,
    key_num: u64,
) Error!void {
    const cell_id = try ctx.make_id(@src(), .{ .number = key_num });
    const cell = try elements.open(ctx).begin_and_close(
        ctx,
        div().with_id(cell_id).flex_row().w(.{ .fixed = width }).justify_end().items_center(),
    );
    _ = try ymui.label(ctx, @src(), text, .{
        .key = .{ .number = key_num },
        .role = role,
        .color = color,
        .wrap = .none,
    });
    cell.end(ctx);
}

fn draw_unlisted_notice(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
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
        _ = try ymui.label(ctx, @src(), note.get(), .{
            .role = .small,
            .color = .muted,
        });
        text_wrap.end(ctx);
    } else {
        _ = try ymui.label(ctx, @src(), note.get(), .{
            .role = .small,
            .color = .muted,
        });
    }
    if (try ymui.Button.wide(ctx, @src(), "Price overrides", .{
        .tag = "usage_open_overrides",
        .variant = .secondary,
    })) {
        page.overrides_open = true;
        ctx.refresh(@src());
    }
    row.end(ctx);
}

fn draw_limits(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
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
        const problem = limit.@"error" orelse limit.failure;
        _ = try SettingsRow.new(if (limit.provider.len > 0) limit.provider else "Unknown")
            .key(.{ .number = key })
            .description(problem orelse limit.state)
            .begin(ctx, @src());
        SettingsRow.end(ctx);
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
            const tone: ymui.badges.Tone = if (used >= 0.9)
                .danger
            else if (used >= 0.75)
                .warning
            else
                .accent;
            try ymui.progress_bar(ctx, @src(), @floatCast(std.math.clamp(used, 0, 1)), .{
                .key = .{ .number = key },
                .tag = tag.get(),
                .width = .{ .fixed = ctx.metrics.line * 8 },
                .tone = tone,
                .accessible_label = used_text,
            });
            var used_label: Message = .{};
            if (window.used_fraction != null) {
                used_label.print("{s} used", .{used_text});
            } else {
                used_label.set("Unknown");
            }
            _ = try ymui.label(ctx, @src(), used_label.get(), .{
                .key = .{ .number = key },
                .role = .small,
                .color = .muted,
            });
        }
        {
            var gap_tree = elements.open(ctx);
            defer gap_tree.close();
            const gap_id = try ctx.make_id(@src(), .{ .number = key });
            try gap_tree.lower(ctx, div().with_id(gap_id).h(.{ .fixed = layout.limit_gap }));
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

fn draw_overrides_section(page: *UsagePage, ctx: *ymui.Context, layout: Layout) Error!void {
    try Gap.put_h(ctx, @src(), layout.section_gap);
    const wrap = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .flex_col().w_full().pt(.md)
        .border(.hairline).border_sides(TOP_BORDER).border_color(.border_variant));
    defer wrap.end(ctx);
    try page.draw_overrides(ctx);
}

fn draw_overrides(page: *UsagePage, ctx: *ymui.Context) Error!void {
    if (!(try Collapsible.new("Price overrides", &page.overrides_open)
        .size(.default)
        .tag("usage_overrides")
        .begin(ctx, @src())).open) return;
    defer Collapsible.end(ctx);
    if (page.overrides_state == .idle) {
        page.overrides_state = .requested;
        page.override_call = .list;
        ctx.refresh(@src());
    }
    _ = try ymui.label(
        ctx,
        @src(),
        "Prices in US dollars per million tokens. A manual price replaces the list price " ++
            "of its model.",
        .{ .role = .small, .color = .muted },
    );
    if (page.override_status.len > 0) {
        _ = try ymui.label(ctx, @src(), page.override_status.get(), .{
            .tag = "usage_override_status",
            .role = .small,
        });
    }
    switch (page.overrides_state) {
        .idle, .requested => _ = try ymui.label(ctx, @src(), "Reading the prices…", .{
            .role = .small,
            .color = .muted,
        }),
        .failed => {},
        .ready => if (page.overrides.len == 0) {
            _ = try ymui.label(ctx, @src(), "No manual prices", .{
                .tag = "usage_overrides_empty",
                .role = .small,
                .color = .muted,
            });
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
        const key: ymui.id.Key = .{ .number = at };
        _ = try SettingsRow.new(title.get()).key(key).description(rates.get()).begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var tag: Message = .{};
        tag.print("usage_override_delete_{d}", .{at});
        if (try ymui.Button.wide(ctx, @src(), "Delete", .{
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
        const key: ymui.id.Key = .{ .number = at };
        _ = try SettingsRow.new(title).key(key).begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var buffer: ymui.TextField.TextBuffer = .{ .bytes = &field.bytes, .len = field.len };
        _ = try ymui.TextField.new(key)
            .value(&buffer)
            .tag(tag)
            .placeholder(hint)
            .show(ctx, @src());
        field.len = @intCast(buffer.len);
    }
    if (page.form_error.len > 0) {
        _ = try ymui.label(ctx, @src(), page.form_error.get(), .{
            .tag = "usage_ov_error",
            .role = .small,
            .color = .danger,
        });
    }
    if (try ymui.Button.wide(ctx, @src(), "Save override", .{ .tag = "usage_ov_save" })) {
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
