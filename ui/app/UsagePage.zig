//! Settings → Usage: the tokens and the cost of the model calls by day, by type and by group,
//! the provider limits and the manual model prices. The page keeps the filters and the last
//! reply; the GUI loop (link.zig) takes the calls the page asks for and calls the host.
const UsagePage = @This();
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const wire = ymir_client.wire;
const format = ymir_client.usage_format;
const Card = ymui.components.Card;
const Gap = ymui.components.Gap;
const Rule = ymui.components.Rule;
const SectionHeader = ymui.components.SectionHeader;
const SettingsRow = ymui.components.SettingsRow;
const Collapsible = ymui.components.Collapsible;
const EmptyState = ymui.components.EmptyState;
const elements = ymui.elements;
const div = elements.div;
const chart = ymui.chart;

pub const Error = ymui.context.Error;

/// The view of the summary under the KPI strip.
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
const WINDOW_LABELS = [_][]const u8{ "24h", "7d", "30d", "90d", "All" };
const TAB_LABELS = [_][]const u8{ "Cost", "Tokens", "Limits" };
const GROUPS = [_]wire.UsageGroupBy{ .model, .provider, .project, .session, .day };
const GROUP_LABELS = [_][]const u8{ "Model", "Provider", "Project", "Session", "Day" };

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

/// Switches to `scope` and requests a fresh summary from the host.
pub fn open_scope(page: *UsagePage, scope: wire.UsageScope, ctx: *ymui.Context) void {
    page.scope = scope;
    page.request(ctx);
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
    page.override_call = .list;
    page.overrides_state = .requested;
    page.fetch = .requested;
}

pub fn override_failed(page: *UsagePage, message: []const u8) void {
    if (page.overrides_state == .requested) page.overrides_state = .failed;
    page.override_status.set(if (message.len > 0) message else "The host refused the price");
}

/// Asks for a price update once; the summary is read again after it.
pub fn take_price_refresh(page: *UsagePage) bool {
    defer page.refresh_prices = false;
    return page.refresh_prices;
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
    } else {
        page.status.print("Updated the prices: {d} rows", .{rows});
    }
    page.fetch = .requested;
}

pub fn price_refresh_failed(page: *UsagePage, message: []const u8) void {
    page.status.print("Cannot update the prices: {s}", .{message});
}

pub fn draw(page: *UsagePage, ctx: *ymui.Context) Error!void {
    if (page.fetch == .idle) page.fetch = .requested;
    _ = try ymui.label(
        ctx,
        @src(),
        "Tokens and cost of the model calls. Costs are list prices, or the cost the " ++
            "provider reported.",
        .{ .role = .small, .color = .muted },
    );
    try page.draw_filters(ctx);
    try page.draw_body(ctx);
    try page.draw_overrides(ctx);
}

fn draw_filters(page: *UsagePage, ctx: *ymui.Context) Error!void {
    {
        _ = try SettingsRow.new("Scope").begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var selected: u32 = @backingInt(page.scope);
        if (try ymui.Segmented.new(&selected, &SCOPE_LABELS)
            .tag("usage_scope")
            .accessible_label("Scope")
            .show(ctx, @src()))
        {
            page.scope = std.enums.values(wire.UsageScope)[selected];
            page.request(ctx);
        }
    }
    if (page.scope == .session) {
        _ = try SettingsRow.new("Include subagents")
            .description("Count the subagents this session started")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (try ymui.Toggle.draw(ctx, @src(), "", &page.include_subagents, .{
            .tag = "usage_subagents",
        })) page.request(ctx);
    }
    {
        _ = try SettingsRow.new("Provider").begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var items: [PROVIDERS_MAX + 1][]const u8 = undefined;
        items[0] = "All providers";
        var selected: u32 = 0;
        for (page.providers[0..page.providers_len], 1..) |*name, at| {
            items[at] = name.get();
            if (std.mem.eql(u8, name.get(), page.provider.get())) selected = @intCast(at);
        }
        if ((try ymui.components.Select.new(&selected, items[0 .. page.providers_len + 1])
            .tag("usage_provider")
            .accessible_label("Provider")
            .show(ctx, @src())).changed and selected <= page.providers_len)
        {
            page.provider.set(if (selected == 0) "" else items[selected]);
            page.request(ctx);
        }
    }
    {
        _ = try SettingsRow.new("Window").begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var selected: u32 = @backingInt(page.window);
        if (try ymui.Segmented.new(&selected, &WINDOW_LABELS)
            .tag("usage_window")
            .accessible_label("Window")
            .show(ctx, @src()))
        {
            page.window = std.enums.values(wire.UsageWindow)[selected];
            page.request(ctx);
        }
    }
    {
        _ = try SettingsRow.new("Prices")
            .description(if (page.status.len > 0) page.status.get() else "List prices update daily")
            .tag("usage_status")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        if (try ymui.Button.wide(ctx, @src(), "Update prices", .{
            .tag = "usage_update_prices",
            .variant = .secondary,
            .loading = page.refresh_prices,
        })) {
            page.refresh_prices = true;
            ctx.refresh(@src());
        }
        if (try ymui.Button.wide(ctx, @src(), "Refresh", .{
            .tag = "usage_refresh",
            .loading = page.fetch == .requested or page.fetch == .loading,
        })) page.request(ctx);
    }
}

fn draw_body(page: *UsagePage, ctx: *ymui.Context) Error!void {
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
    try page.draw_kpis(ctx);
    // Give the view tabs breathing room below the KPI section divider.
    try Gap.put_h(ctx, @src(), ctx.metrics.gap(.lg));
    {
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
    try Gap.put_h(ctx, @src(), ctx.metrics.gap(.sm));
    switch (page.tab) {
        .cost => try page.draw_cost(ctx),
        .tokens => try page.draw_tokens(ctx),
        .limits => try page.draw_limits(ctx),
    }
}

fn draw_kpis(page: *UsagePage, ctx: *ymui.Context) Error!void {
    const summary = page.summary;
    var value: [format.TEXT_MAX]u8 = undefined;
    var first: [format.TEXT_MAX]u8 = undefined;
    var second: [format.TEXT_MAX]u8 = undefined;
    var description: Message = .{};

    try Gap.put_h(ctx, @src(), ctx.metrics.gap(.md));

    const wide = ctx.metrics.size.width >= 600;
    const strip = if (wide)
        try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("usage_kpi_strip")
            .flex_row().w(.grow).gap(.sm))
    else
        try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("usage_kpi_strip")
            .flex_col().w(.grow).gap(.sm));
    {
        _ = try Card.new().variant(.group).tag("usage_kpi_cost_card").begin(ctx, @src());
        defer Card.end(ctx);
        _ = try ymui.label(ctx, @src(), "Total cost", .{ .role = .small, .color = .muted });
        _ = try ymui.label(ctx, @src(), format.money(&value, summary.cost.total), .{
            .tag = "usage_kpi_cost",
            .role = .h3,
            .color = .strong,
        });
        description.print("Reported {s} · Estimated {s}", .{
            format.money(&first, summary.cost.provider_reported_usd),
            format.money(&second, summary.cost.estimated_usd),
        });
        _ = try ymui.label(ctx, @src(), description.get(), .{ .role = .small, .color = .muted });
    }
    {
        _ = try Card.new().variant(.group).tag("usage_kpi_tokens_card").begin(ctx, @src());
        defer Card.end(ctx);
        _ = try ymui.label(ctx, @src(), "Total tokens", .{ .role = .small, .color = .muted });
        _ = try ymui.label(ctx, @src(), format.tokens(&value, summary.totals.total_tokens), .{
            .tag = "usage_kpi_tokens",
            .role = .h3,
            .color = .strong,
        });
        description.print("{d} model calls · {d} sessions", .{
            summary.totals.model_calls,
            summary.totals.sessions_count,
        });
        _ = try ymui.label(ctx, @src(), description.get(), .{ .role = .small, .color = .muted });
    }
    {
        _ = try Card.new().variant(.group).tag("usage_kpi_savings_card").begin(ctx, @src());
        defer Card.end(ctx);
        _ = try ymui.label(ctx, @src(), "Cache savings", .{ .role = .small, .color = .muted });
        description.print("{s} saved", .{format.money(&first, summary.cost.cache_savings)});
        _ = try ymui.label(ctx, @src(), description.get(), .{
            .tag = "usage_kpi_savings",
            .role = .h3,
            .color = .strong,
        });
        const uncached = summary.cost.total + summary.cost.cache_savings;
        const saved_share = if (uncached > 0) summary.cost.cache_savings / uncached else 0;
        var share_buf: [format.TEXT_MAX]u8 = undefined;
        const share_text = format.percent(&share_buf, saved_share);
        try ymui.progress_bar(ctx, @src(), @floatCast(std.math.clamp(saved_share, 0, 1)), .{
            .tag = "usage_cache_bar",
            .tone = .success,
            .accessible_label = share_text,
        });
        if (summary.cost.cache_savings > 0) {
            description.print("{s} saved vs uncached", .{share_text});
        } else {
            description.set("Cache reads cost less than new input");
        }
        _ = try ymui.label(ctx, @src(), description.get(), .{ .role = .small, .color = .muted });
    }
    strip.end(ctx);

    if (summary.unlisted_models.len > 0) {
        var names: Message = .{};
        var writer: std.Io.Writer = .fixed(&names.bytes);
        for (summary.unlisted_models, 0..) |model, at| {
            if (at > 0) writer.writeAll(", ") catch break;
            writer.writeAll(model) catch break;
        }
        names.len = @intCast(writer.end);
        description.print("{s}. Their cost counts as $0: set a price under Manual price " ++
            "overrides.", .{names.get()});
        _ = try SettingsRow.new("Models with no price")
            .description(description.get())
            .tag("usage_unlisted")
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        description.print("{d} unpriced", .{summary.unlisted_models.len});
        try ymui.Badge.draw(ctx, @src(), description.get(), .{ .tone = .warning });
    } else {
        try Gap.put_h(ctx, @src(), ctx.metrics.gap(.md));
        try Rule.put_h(ctx, @src(), Rule.hairline(ctx));
    }
}

const Metric = enum { cost, tokens };

fn draw_cost(page: *UsagePage, ctx: *ymui.Context) Error!void {
    const cost = page.summary.cost;
    try SectionHeader.new("Daily cost").show(ctx, @src());
    try page.draw_daily(ctx, .cost);
    try SectionHeader.new("Cost by type").show(ctx, @src());
    try draw_split(ctx, "usage_cost_type", .cost, &.{
        .{ .name = "Input", .value = cost.input },
        .{ .name = "Cache Read", .value = cost.cache_read },
        .{ .name = "Cache Write", .value = cost.cache_write },
        .{ .name = "Output", .value = cost.output },
        .{ .name = "Other (Tools & summaries)", .value = cost.other },
    });
    try page.draw_cache_savings(ctx);
    try page.draw_breakdown(ctx, .cost);
}

fn draw_tokens(page: *UsagePage, ctx: *ymui.Context) Error!void {
    const totals = page.summary.totals;
    try SectionHeader.new("Token distribution").show(ctx, @src());
    try draw_split(ctx, "usage_token_type", .tokens, &.{
        .{ .name = "Input", .value = @floatFromInt(totals.input_tokens) },
        .{ .name = "Cache Read", .value = @floatFromInt(totals.cache_read_tokens) },
        .{ .name = "Cache Write", .value = @floatFromInt(totals.cache_write_tokens) },
        .{ .name = "Output", .value = @floatFromInt(totals.output_tokens) },
        .{ .name = "Reasoning", .value = @floatFromInt(totals.reasoning_tokens) },
    });
    try SectionHeader.new("Daily tokens").show(ctx, @src());
    try page.draw_daily(ctx, .tokens);
    try page.draw_breakdown(ctx, .tokens);
}

/// Visual comparison of actual spend against estimated spend without prompt caching.
fn draw_cache_savings(page: *UsagePage, ctx: *ymui.Context) Error!void {
    const cost = page.summary.cost;
    const totals = page.summary.totals;
    if (cost.cache_savings <= 0 and totals.cache_read_tokens == 0) return;

    try SectionHeader.new("Cache efficiency").show(ctx, @src());
    _ = try Card.new().variant(.group).tag("usage_cache_visual").begin(ctx, @src());
    defer Card.end(ctx);

    const without_cache = cost.total + cost.cache_savings;
    const savings_share = if (without_cache > 0) cost.cache_savings / without_cache else 0;
    var actual_buf: [format.TEXT_MAX]u8 = undefined;
    var uncached_buf: [format.TEXT_MAX]u8 = undefined;
    var saved_buf: [format.TEXT_MAX]u8 = undefined;
    var pct_buf: [format.TEXT_MAX]u8 = undefined;
    var line: Message = .{};
    line.print("Actual {s} vs {s} without cache · {s} saved ({s})", .{
        format.money(&actual_buf, cost.total),
        format.money(&uncached_buf, without_cache),
        format.money(&saved_buf, cost.cache_savings),
        format.percent(&pct_buf, savings_share),
    });
    _ = try ymui.label(ctx, @src(), line.get(), .{ .role = .small, .color = .strong });
    try ymui.progress_bar(ctx, @src(), @floatCast(std.math.clamp(savings_share, 0, 1)), .{
        .tag = "usage_cache_savings_bar",
        .tone = .success,
        .accessible_label = format.percent(&pct_buf, savings_share),
    });

    const input_all = totals.input_tokens + totals.cache_read_tokens + totals.cache_write_tokens;
    if (input_all > 0) {
        const hit_share: f64 = @as(f64, @floatFromInt(totals.cache_read_tokens)) /
            @as(f64, @floatFromInt(input_all));
        var read_buf: [format.TEXT_MAX]u8 = undefined;
        var all_buf: [format.TEXT_MAX]u8 = undefined;
        var hit_buf: [format.TEXT_MAX]u8 = undefined;
        line.print("Cache read share: {s} ({s} of {s} input tokens)", .{
            format.percent(&hit_buf, hit_share),
            format.tokens(&read_buf, totals.cache_read_tokens),
            format.tokens(&all_buf, input_all),
        });
        _ = try ymui.label(ctx, @src(), line.get(), .{ .role = .small, .color = .muted });
    }
}

fn amount_text(buffer: *[format.TEXT_MAX]u8, metric: Metric, value: f64) []const u8 {
    return switch (metric) {
        .cost => format.money(buffer, value),
        .tokens => format.tokens(buffer, @intFromFloat(@max(value, 0))),
    };
}

const Part = struct { name: []const u8, value: f64 };

/// One bar split by type, then each type with a proportional bar, amount and share.
fn draw_split(
    ctx: *ymui.Context,
    tag: []const u8,
    metric: Metric,
    parts: []const Part,
) Error!void {
    std.debug.assert(parts.len <= chart.SERIES_MAX);
    var total: f64 = 0;
    for (parts) |part| total += part.value;
    if (total <= 0) {
        _ = try ymui.label(ctx, @src(), "Nothing in this window", .{
            .key = .{ .number = @backingInt(metric) },
            .role = .small,
            .color = .muted,
        });
        return;
    }
    var values: [chart.SERIES_MAX][1]f64 = undefined;
    var series: [chart.SERIES_MAX]chart.Series = undefined;
    for (parts, 0..) |part, at| {
        values[at] = .{part.value};
        series[at] = .{ .name = part.name, .y = &values[at] };
    }
    try draw_chart(ctx, @src(), .{ .bar = series[0..parts.len] }, .{
        .key = .{ .number = @backingInt(metric) },
        .tag = tag,
        .height = .{ .fixed = ctx.metrics.line * 5 },
        .x_scale = .{ .category = &.{""} },
        .stacked = true,
        .orientation = .horizontal,
        .legend = .show,
        .axes = false,
    });
    for (parts, 0..) |part, at| {
        var amount: [format.TEXT_MAX]u8 = undefined;
        var share: [format.TEXT_MAX]u8 = undefined;
        const frac = part.value / total;
        const share_text = format.percent(&share, frac);
        var description: Message = .{};
        description.print("{s} of total", .{share_text});
        const key: ymui.id.Key = .{ .number = at };
        _ = try SettingsRow.new(part.name)
            .key(key)
            .description(description.get())
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        try ymui.progress_bar(ctx, @src(), @floatCast(std.math.clamp(frac, 0, 1)), .{
            .key = key,
            .width = .{ .fixed = ctx.metrics.line * 5 },
            .tone = .accent,
            .accessible_label = share_text,
        });
        _ = try ymui.label(ctx, @src(), amount_text(&amount, metric, part.value), .{ .key = key });
    }
}

fn day_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Stacked bars per day by provider, summary stats, and a cumulative trend chart when 2+ days.
fn draw_daily(page: *UsagePage, ctx: *ymui.Context, metric: Metric) Error!void {
    const daily = page.summary.daily;
    if (daily.len == 0) {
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
    var labels: [DAYS_MAX][]const u8 = undefined;
    for (days, 0..) |day, at| labels[at] = if (day.len >= 10) day[5..10] else day;

    var names: [chart.SERIES_MAX][]const u8 = undefined;
    var names_len: usize = 0;
    var values: [chart.SERIES_MAX][DAYS_MAX]f64 = @splat(@splat(0));
    var day_totals: [DAYS_MAX]f64 = @splat(0);
    for (daily) |point| {
        const day = find(days, point.day_ymd) orelse continue;
        const line = find(names[0..names_len], point.provider) orelse blk: {
            if (names_len < chart.SERIES_MAX) {
                names[names_len] = point.provider;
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
    var cumulative: [DAYS_MAX]f64 = undefined;
    for (0..days.len) |at| {
        const v = day_totals[at];
        if (v > peak) peak = v;
        if (v > 0) active_days += 1;
        sum += v;
        cumulative[at] = sum;
    }
    if (active_days > 0) {
        var peak_buf: [format.TEXT_MAX]u8 = undefined;
        var avg_buf: [format.TEXT_MAX]u8 = undefined;
        var stats: Message = .{};
        stats.print("Peak {s} · Avg {s}/day · {d} active {s}", .{
            amount_text(&peak_buf, metric, peak),
            amount_text(&avg_buf, metric, sum / @as(f64, @floatFromInt(active_days))),
            active_days,
            if (active_days == 1) "day" else "days",
        });
        _ = try ymui.label(ctx, @src(), stats.get(), .{
            .key = .{ .number = @backingInt(metric) },
            .tag = "usage_daily_stats",
            .role = .small,
            .color = .muted,
        });
    }

    var series: [chart.SERIES_MAX]chart.Series = undefined;
    for (0..names_len) |at| {
        series[at] = .{
            .name = if (names[at].len > 0) names[at] else "Unknown",
            .y = values[at][0..days.len],
        };
    }
    try draw_chart(ctx, @src(), .{ .bar = series[0..names_len] }, .{
        .key = .{ .number = @backingInt(metric) },
        .tag = "usage_daily_chart",
        .height = .{ .fixed = ctx.metrics.line * 10 },
        .x_scale = .{ .category = labels[0..days.len] },
        .stacked = true,
        .legend = .show,
    });

    if (days.len >= 2 and peak > 0) {
        try SectionHeader.new(
            if (metric == .cost) "Cumulative cost trend" else "Cumulative token trend",
        ).key(.{ .number = @backingInt(metric) }).show(ctx, @src());
        const trend_series = [_]chart.Series{.{
            .name = if (metric == .cost) "Cumulative cost" else "Cumulative tokens",
            .y = cumulative[0..days.len],
        }};
        try draw_chart(ctx, @src(), .{ .area = &trend_series }, .{
            .key = .{ .number = @backingInt(metric) },
            .tag = "usage_trend_chart",
            .height = .{ .fixed = ctx.metrics.line * 7 },
            .x_scale = .{ .category = labels[0..days.len] },
            .legend = .hide,
        });
    }
}

fn find(items: []const []const u8, wanted: []const u8) ?usize {
    for (items, 0..) |item, at| {
        if (std.mem.eql(u8, item, wanted)) return at;
    }
    return null;
}

/// Draws a chart; data the chart cannot draw shows a note in its place.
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

fn draw_breakdown(page: *UsagePage, ctx: *ymui.Context, metric: Metric) Error!void {
    try SectionHeader.new("Breakdown").show(ctx, @src());
    {
        _ = try SettingsRow.new("Group by").begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var selected: u32 = 0;
        for (GROUPS, 0..) |group, at| {
            if (group == page.group_by) selected = @intCast(at);
        }
        if ((try ymui.components.Select.new(&selected, &GROUP_LABELS)
            .tag("usage_group")
            .accessible_label("Group by")
            .show(ctx, @src())).changed and selected < GROUPS.len)
        {
            page.group_by = GROUPS[selected];
            page.request(ctx);
        }
    }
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
    for (order[0..count]) |index| total_val += row_metric_value(rows[index], metric);

    for (order[0..count], 0..) |index, at| {
        const row = rows[index];
        const row_val = row_metric_value(row, metric);
        const rel = if (max_val > 0) row_val / max_val else 0;
        const share = if (total_val > 0) row_val / total_val else 0;
        var tokens: [format.TEXT_MAX]u8 = undefined;
        var cost: [format.TEXT_MAX]u8 = undefined;
        var calls: [format.TEXT_MAX]u8 = undefined;
        var share_buf: [format.TEXT_MAX]u8 = undefined;
        const share_text = format.percent(&share_buf, share);
        var description: Message = .{};
        description.print("{s} · {s} tokens · {s} · {s} · {d} calls · {d} sessions", .{
            if (row.provider.len > 0) row.provider else "Unknown",
            format.tokens(&tokens, row.totals.total_tokens),
            format.money(&cost, row.cost.total),
            share_text,
            row.totals.model_calls,
            row.sessions_count,
        });
        var tag: Message = .{};
        tag.print("usage_row_{d}", .{at});
        var bar_tag: Message = .{};
        bar_tag.print("usage_row_bar_{d}", .{at});
        const key: ymui.id.Key = .{ .number = at };
        _ = try SettingsRow.new(if (row.label.len > 0) row.label else row.key)
            .key(key)
            .description(description.get())
            .tag(tag.get())
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        try ymui.progress_bar(ctx, @src(), @floatCast(std.math.clamp(rel, 0, 1)), .{
            .key = key,
            .tag = bar_tag.get(),
            .width = .{ .fixed = ctx.metrics.line * 6 },
            .tone = .accent,
            .accessible_label = share_text,
        });
        const value = switch (metric) {
            .cost => format.money(&calls, row.cost.total),
            .tokens => format.tokens(&calls, row.totals.total_tokens),
        };
        _ = try ymui.label(ctx, @src(), value, .{ .key = key });
    }
    if (rows.len > count) {
        var more: Message = .{};
        more.print("Showing the first {d} of {d} rows", .{ count, rows.len });
        _ = try ymui.label(ctx, @src(), more.get(), .{ .role = .small, .color = .muted });
    }
}

fn draw_limits(page: *UsagePage, ctx: *ymui.Context) Error!void {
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
            const used_text = format.percent(&percent, used);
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
            used_label.print("{s} used", .{used_text});
            _ = try ymui.label(ctx, @src(), used_label.get(), .{
                .key = .{ .number = key },
                .role = .small,
                .color = .muted,
            });
        }
    }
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

fn draw_overrides(page: *UsagePage, ctx: *ymui.Context) Error!void {
    if (!(try Collapsible.new("Manual price overrides", &page.overrides_open)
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
    const provider = std.mem.trim(u8, page.form[@backingInt(Field.provider)].get(), " \t");
    const model = std.mem.trim(u8, page.form[@backingInt(Field.model)].get(), " \t");
    if (provider.len == 0 or model.len == 0) {
        page.form_error.set("Enter a provider and a model");
        return;
    }
    const input = page.rate(.input) catch return orelse {
        page.form_error.set("Enter the input price");
        return;
    };
    const output = page.rate(.output) catch return orelse {
        page.form_error.set("Enter the output price");
        return;
    };
    const cache_read = page.rate(.cache_read) catch return;
    const cache_write = page.rate(.cache_write) catch return;
    page.pending_provider.set(provider);
    page.pending_model.set(model);
    page.pending_rates = .{
        .input = input,
        .output = output,
        .cache_read = cache_read,
        .cache_write = cache_write,
    };
    page.override_call = .set;
}

/// The price of a field: null when empty, an error (with the form error set) when bad.
fn rate(page: *UsagePage, field: Field) error{BadRate}!?f64 {
    const text = std.mem.trim(u8, page.form[@backingInt(field)].get(), " \t$");
    if (text.len == 0) return null;
    const value = std.fmt.parseFloat(f64, text) catch |err| switch (err) {
        error.InvalidCharacter => return page.bad_rate(field),
    };
    if (!std.math.isFinite(value) or value < 0) return page.bad_rate(field);
    return value;
}

fn bad_rate(page: *UsagePage, field: Field) error{BadRate} {
    page.form_error.print("{s}: enter a number of 0 or more", .{FIELD_TITLES[@backingInt(field)]});
    return error.BadRate;
}

test "usage page: a negative price is refused" {
    var page: UsagePage = .{};
    defer page.deinit();
    page.form[@backingInt(Field.provider)].set("prov-a");
    page.form[@backingInt(Field.model)].set("m-1");
    page.form[@backingInt(Field.input)].set("-1");
    page.form[@backingInt(Field.output)].set("2");
    page.submit();
    try std.testing.expect(page.take_override_call() == null);
    try std.testing.expectEqualStrings(
        "Input $/M: enter a number of 0 or more",
        page.form_error.get(),
    );
}
