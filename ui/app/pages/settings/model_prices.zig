//! Settings > Models: model price catalog refresh, formatting, and custom override UI.
//! Only an explicit Settings action starts refresh or apply work.
//! reference: src/gui/app_model_prices.odin:14-105
const std = @import("std");
const titan = @import("titan");
const controls = @import("settings_controls.zig");
const SettingsRow = titan.components.SettingsRow;

const Context = titan.Context;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const Error = titan.context.Error || Allocator.Error;

pub const SOURCE_URL = "https://models.dev/api.json";
pub const PRICES_POLL_MS: u64 = 100;
pub const ROWS_MAX: u32 = 2048;
pub const OVERRIDES_MAX: u32 = 64;
pub const KEY_BYTES_MAX: u32 = 128;
pub const MSG_BYTES_MAX: u32 = 256;

// reference: src/i18n/i18n.odin (prices_*)
pub const TITLE = "Model prices";
pub const NOTE = "Update local estimates from " ++ SOURCE_URL ++
    ". Saved in your Ymir database; manual overrides stay intact.";
pub const UPDATE_LABEL = "Update prices";
pub const UPDATING_LABEL = "Updating prices…";
pub const CANCEL_LABEL = "Cancel";
pub const UNAVAILABLE_LABEL = "Price updates need a writable Ymir settings database.";
pub const CANCELLED_TEXT = "Price update cancelled. Previous prices kept.";
pub const DB_FAILED_TEXT = "Could not save model prices. Previous prices kept.";
pub const COVERAGE_NOTE = "Estimates use exact provider/model matches, not subscription " ++
    "billing. Uncovered prices stay unknown. Answer costs exclude summaries and " ++
    "keepwarm requests.";

pub const PriceSource = enum(u8) { fetched, manual };

/// One model's per-million-token rates in USD.
pub const ModelPrice = struct {
    provider_bytes: [KEY_BYTES_MAX]u8 = undefined,
    provider_len: u8 = 0,
    model_bytes: [KEY_BYTES_MAX]u8 = undefined,
    model_len: u8 = 0,
    input_per_m: f64 = 0,
    output_per_m: f64 = 0,
    cache_read_per_m: f64 = 0,
    cache_write_per_m: f64 = 0,
    source: PriceSource = .fetched,

    pub fn init(
        provider_name: []const u8,
        model_name: []const u8,
        input_per_m: f64,
        output_per_m: f64,
        cache_read_per_m: f64,
        cache_write_per_m: f64,
        source: PriceSource,
    ) ?ModelPrice {
        if (provider_name.len == 0 or model_name.len == 0) return null;
        if (provider_name.len > KEY_BYTES_MAX or model_name.len > KEY_BYTES_MAX) return null;
        var row: ModelPrice = .{
            .input_per_m = input_per_m,
            .output_per_m = output_per_m,
            .cache_read_per_m = cache_read_per_m,
            .cache_write_per_m = cache_write_per_m,
            .source = source,
        };
        @memcpy(row.provider_bytes[0..provider_name.len], provider_name);
        row.provider_len = @intCast(provider_name.len);
        @memcpy(row.model_bytes[0..model_name.len], model_name);
        row.model_len = @intCast(model_name.len);
        return row;
    }

    pub fn provider(row: *const ModelPrice) []const u8 {
        return row.provider_bytes[0..row.provider_len];
    }

    pub fn model(row: *const ModelPrice) []const u8 {
        return row.model_bytes[0..row.model_len];
    }

    pub fn matches(row: *const ModelPrice, prov: []const u8, mid: []const u8) bool {
        return std.mem.eql(u8, row.provider(), prov) and std.mem.eql(u8, row.model(), mid);
    }
};

pub const ApplyOutcome = enum(u8) { none, cancelled, db_failed };

pub const JobStatus = enum(u8) { idle, running, finished };

pub const PricesJob = struct {
    status: JobStatus = .idle,
    cancel: bool = false,
    count: u32 = 0,
    err_bytes: [MSG_BYTES_MAX]u8 = undefined,
    err_len: u16 = 0,

    pub fn err_text(job: *const PricesJob) []const u8 {
        return job.err_bytes[0..job.err_len];
    }

    pub fn set_err(job: *PricesJob, text: []const u8) void {
        const len: u16 = @intCast(@min(text.len, MSG_BYTES_MAX));
        @memcpy(job.err_bytes[0..len], text[0..len]);
        job.err_len = len;
    }
};

pub const TickEvent = enum(u8) { none, pending, saved, cancelled, failed };

/// UI-side state for Settings > Models price updates and manual price overrides.
pub const PricesUi = struct {
    store_writable: bool = true,
    job: PricesJob = .{},
    msg_bytes: [MSG_BYTES_MAX]u8 = undefined,
    msg_len: u16 = 0,
    old_msg_bytes: [MSG_BYTES_MAX]u8 = undefined,
    old_msg_len: u16 = 0,
    rows: std.ArrayList(ModelPrice) = .empty,

    pub fn deinit(ui_state: *PricesUi, gpa: Allocator) void {
        ui_state.rows.deinit(gpa);
        ui_state.* = undefined;
    }

    pub fn msg(ui_state: *const PricesUi) []const u8 {
        return ui_state.msg_bytes[0..ui_state.msg_len];
    }

    pub fn busy(ui_state: *const PricesUi) bool {
        return ui_state.job.status != .idle;
    }

    /// Starts one price refresh when the settings database is writable and no job runs.
    /// reference: src/gui/app_model_prices.odin:47 (prices_start)
    pub fn start(ui_state: *PricesUi) bool {
        if (ui_state.busy() or !ui_state.store_writable) return false;
        ui_state.job = .{ .status = .running };
        return true;
    }

    /// Requests cancellation of an in-flight refresh.
    pub fn request_cancel(ui_state: *PricesUi) void {
        if (ui_state.job.status == .running) ui_state.job.cancel = true;
    }

    /// Parses a models.dev-style payload and applies fetched rows while preserving overrides.
    /// reference: src/gui/app_model_prices.odin:25 (prices_job_run)
    pub fn job_run(
        ui_state: *PricesUi,
        gpa: Allocator,
        fetched_rows: []const ModelPrice,
        fetch_error: ?[]const u8,
        store_ok: bool,
    ) Allocator.Error!void {
        assert(ui_state.job.status == .running);
        defer ui_state.job.status = .finished;
        if (fetch_error) |err_msg| {
            ui_state.job.set_err(err_msg);
            return;
        }
        if (ui_state.job.cancel) {
            ui_state.job.set_err(CANCELLED_TEXT);
            return;
        }
        try ui_state.apply(gpa, fetched_rows, store_ok);
    }

    /// Replaces fetched prices while preserving manual overrides.
    /// reference: src/gui/app_model_prices.odin:36 (prices_apply)
    pub fn apply(
        ui_state: *PricesUi,
        gpa: Allocator,
        fetched_rows: []const ModelPrice,
        store_ok: bool,
    ) Allocator.Error!void {
        if (ui_state.job.cancel) {
            ui_state.job.set_err(CANCELLED_TEXT);
            return;
        }
        if (!store_ok) {
            ui_state.job.set_err(DB_FAILED_TEXT);
            return;
        }
        var kept: std.ArrayList(ModelPrice) = .empty;
        errdefer kept.deinit(gpa);
        for (ui_state.rows.items) |row| {
            if (row.source == .manual and kept.items.len < ROWS_MAX) {
                try kept.append(gpa, row);
            }
        }
        var added: u32 = 0;
        for (fetched_rows) |row| {
            if (ui_state.job.cancel) {
                ui_state.job.set_err(CANCELLED_TEXT);
                kept.deinit(gpa);
                return;
            }
            if (kept.items.len >= ROWS_MAX) break;
            if (find_row(kept.items, row.provider(), row.model()) != null) {
                added += 1;
                continue;
            }
            var copy = row;
            copy.source = .fetched;
            try kept.append(gpa, copy);
            added += 1;
        }
        ui_state.rows.deinit(gpa);
        ui_state.rows = kept;
        ui_state.job.count = added;
    }

    /// Sets or updates a manual override for `provider`/`model`.
    pub fn set_override(ui_state: *PricesUi, gpa: Allocator, row: ModelPrice) Allocator.Error!bool {
        var manual = row;
        manual.source = .manual;
        if (find_row(ui_state.rows.items, manual.provider(), manual.model())) |index| {
            ui_state.rows.items[index] = manual;
            return true;
        }
        if (ui_state.rows.items.len >= ROWS_MAX) return false;
        try ui_state.rows.append(gpa, manual);
        return true;
    }

    /// Looks up the active price row (manual overrides take precedence over fetched).
    pub fn lookup(ui_state: *const PricesUi, prov: []const u8, mid: []const u8) ?ModelPrice {
        const index = find_row(ui_state.rows.items, prov, mid) orelse return null;
        return ui_state.rows.items[index];
    }

    /// Polls refresh progress, updates status message, and wakes the UI while running.
    /// reference: src/gui/app_model_prices.odin:63 (prices_tick)
    pub fn tick(ui_state: *PricesUi, ctx: ?*Context, now_ms: u64) TickEvent {
        switch (ui_state.job.status) {
            .idle => return .none,
            .running => {
                if (ctx) |c| c.wake_at(now_ms +| PRICES_POLL_MS, @src());
                return .pending;
            },
            .finished => {},
        }
        @memcpy(ui_state.old_msg_bytes[0..ui_state.msg_len], ui_state.msg());
        ui_state.old_msg_len = ui_state.msg_len;
        const err = ui_state.job.err_text();
        var event: TickEvent = .saved;
        if (err.len > 0) {
            @memcpy(ui_state.msg_bytes[0..err.len], err);
            ui_state.msg_len = @intCast(err.len);
            event = if (std.mem.eql(u8, err, CANCELLED_TEXT)) .cancelled else .failed;
        } else {
            const printed = std.mem.print(
                &ui_state.msg_bytes,
                "Updated {d} provider/model prices.",
                .{ui_state.job.count},
            ) catch unreachable;
            ui_state.msg_len = @intCast(printed.len);
        }
        ui_state.job = .{};
        if (ctx) |c| c.refresh(@src());
        return event;
    }

    /// Renders Settings > Models price row, coverage note, and last outcome.
    /// reference: src/gui/app_model_prices.odin:90 (prices_settings)
    pub fn draw_settings(ui_state: *PricesUi, ctx: *Context) titan.context.Error!bool {
        var started = false;
        _ = try SettingsRow.new(TITLE)
            .tag("settings_prices_row")
            .description(NOTE)
            .begin(ctx, @src());
        if (ui_state.busy()) {
            _ = try titan.label(ctx, @src(), UPDATING_LABEL, .{
                .tag = "prices_updating",
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            if (try titan.Button.wide(ctx, @src(), CANCEL_LABEL, .{ .tag = "prices_cancel" })) {
                ui_state.request_cancel();
                ctx.refresh(@src());
            }
        } else if (ui_state.store_writable) {
            if (try titan.Button.wide(ctx, @src(), UPDATE_LABEL, .{ .tag = "prices_update" })) {
                started = ui_state.start();
                ctx.refresh(@src());
            }
        } else {
            _ = try titan.label(ctx, @src(), UNAVAILABLE_LABEL, .{
                .tag = "prices_unavailable",
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
        }
        SettingsRow.end(ctx);
        _ = try titan.label(ctx, @src(), COVERAGE_NOTE, .{
            .tag = "prices_coverage",
            .role = .small,
            .color = .muted,
        });
        if (ui_state.msg_len > 0) {
            _ = try titan.label(ctx, @src(), ui_state.msg(), .{
                .tag = "prices_msg",
                .role = .small,
                .color = .muted,
            });
        }
        return started;
    }
};

/// Formats a model's input/output per-MTok rates for display ("$3.00 / $15.00 per MTok").
pub fn format_rate(buffer: *[64]u8, price: ModelPrice) []const u8 {
    return std.mem.print(
        buffer,
        "${d:.2} / ${d:.2} per MTok",
        .{ price.input_per_m, price.output_per_m },
    ) catch unreachable;
}

fn find_row(rows: []const ModelPrice, prov: []const u8, mid: []const u8) ?usize {
    for (rows, 0..) |*row, i| {
        if (row.matches(prov, mid)) return i;
    }
    return null;
}

const testing = std.testing;

// reference: src/gui/app_model_prices.odin:25
test "model prices: start, job_run, apply keeps manual overrides, and tick reports saved count" {
    const gpa = testing.allocator;
    var ui_state: PricesUi = .{};
    defer ui_state.deinit(gpa);
    const manual = ModelPrice.init(
        "anthropic",
        "claude-sonnet-4-6",
        1.5,
        7.5,
        0.15,
        1.8,
        .manual,
    ).?;
    try testing.expect(try ui_state.set_override(gpa, manual));
    try testing.expect(ui_state.start());
    // Double start while busy is ignored.
    try testing.expect(!ui_state.start());
    const fetched = [_]ModelPrice{
        ModelPrice.init("anthropic", "claude-sonnet-4-6", 3.0, 15.0, 0.3, 3.75, .fetched).?,
        ModelPrice.init("openai", "gpt-5", 2.0, 8.0, 0.2, 0.0, .fetched).?,
    };
    try ui_state.job_run(gpa, &fetched, null, true);
    try testing.expectEqual(TickEvent.saved, ui_state.tick(null, 100));
    try testing.expectEqualStrings("Updated 2 provider/model prices.", ui_state.msg());
    // Manual override stayed intact.
    const kept = ui_state.lookup("anthropic", "claude-sonnet-4-6").?;
    try testing.expectEqual(PriceSource.manual, kept.source);
    try testing.expectEqual(@as(f64, 1.5), kept.input_per_m);
    const added = ui_state.lookup("openai", "gpt-5").?;
    try testing.expectEqual(PriceSource.fetched, added.source);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("$2.00 / $8.00 per MTok", format_rate(&buf, added));
}

// reference: src/gui/app_model_prices.odin:36
test "model prices: cancel and db failure preserve previous rows and set exact messages" {
    const gpa = testing.allocator;
    var ui_state: PricesUi = .{};
    defer ui_state.deinit(gpa);
    try testing.expect(ui_state.start());
    ui_state.request_cancel();
    try ui_state.job_run(gpa, &.{}, null, true);
    try testing.expectEqual(TickEvent.cancelled, ui_state.tick(null, 200));
    try testing.expectEqualStrings(CANCELLED_TEXT, ui_state.msg());

    try testing.expect(ui_state.start());
    try ui_state.job_run(gpa, &.{}, null, false);
    try testing.expectEqual(TickEvent.failed, ui_state.tick(null, 300));
    try testing.expectEqualStrings(DB_FAILED_TEXT, ui_state.msg());

    ui_state.store_writable = false;
    try testing.expect(!ui_state.start());
}
