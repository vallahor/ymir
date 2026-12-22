//! Quit guard modal when subagents of this window's sessions are still running
//! (src/gui/app_quit.odin). Decides whether to quit immediately or ask (Stop and save ·
//! Keep running · Cancel), estimates prompt-cache rebuild cost, supports Remember, and
//! triggers subagent tree pausing within a bounded deadline.

const QuitDialog = @This();
const std = @import("std");
const titan = @import("titan");
const state_file = @import("../../state/state.zig");
const clip_utf8 = titan.markdown.clip_utf8;

const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const text = elements.text;
const QuitSubagents = state_file.QuitSubagents;
const assert = std.debug.assert;

pub const QUIT_W: f32 = 520;
pub const QUIT_LIST_MAX: u32 = 8;
pub const QUIT_STOP_MAX_MS: u64 = 5000;
/// Anthropic 5-minute prompt-cache lifetime in ms (src/spend/spend.odin:50).
pub const IDLE_MS: u64 = 5 * 60_000;
pub const LIVE_MAX: u32 = 64;
pub const COST_LINE_BYTES_MAX: u32 = 256;
pub const TOKEN_BYTES_MAX: u32 = 32;

/// Snapshot of one subagent run inspected at quit time (src/gui/app_quit.odin:39).
pub const SubagentSnap = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    display_title: []const u8 = "",
    task: []const u8 = "",
    model: []const u8 = "",
    ctx_tokens: u64 = 0,
    session_file: []const u8 = "",
    running: bool = false,
    paused: bool = false,
    is_ymir: bool = true,

    pub fn is_live(w: SubagentSnap) bool {
        return w.is_ymir and w.running and !w.paused;
    }
};

/// Estimated prompt-cache rebuild cost of stopping live subagents (src/gui/app_quit.odin:49).
pub const QuitCost = struct {
    tokens: u64 = 0,
    usd: f64 = 0,
    /// True when every subagent with tokens has a known built-in cache-write price.
    priced: bool = true,
    /// Shortest cache lifetime in minutes among providers (0 = unknown).
    ttl_min: u32 = 0,
};

/// Result of pressing a choice or requesting quit.
pub const Outcome = struct {
    /// True when the application should proceed to exit now.
    should_quit: bool = false,
    /// True when live subagents should be paused (Stop and save).
    pause_subagents: bool = false,
    /// Non-null when Remember was checked and the `quit_subagents` setting changed.
    remember_setting: ?QuitSubagents = null,
};

/// Progress state when pausing subagent trees before shutdown.
pub const PausePhase = enum(u8) {
    idle,
    pausing,
    done,
};

/// Who lets the program end.
pub const Go = enum(u8) {
    /// The quit guard: a quit with no live subagent, a remote or remembered choice, or the
    /// dialog's answer.
    guard,
    /// The host told its clients to close.
    host_closing,
};

open: bool = false,
remember: bool = false,
/// Set when the program may end; null while it runs.
go: ?Go = null,
phase: PausePhase = .idle,
pause_started_ms: u64 = 0,
pause_pending: u32 = 0,
pending_outcome: ?Outcome = null,

const BuiltinPrice = struct {
    prefix: []const u8,
    cache_write: f64,
};

/// Built-in cache-write USD per million tokens (src/spend/spend.odin:56).
const BUILTIN_PRICES = [_]BuiltinPrice{
    .{ .prefix = "claude-opus-5-6", .cache_write = 5.0 },
    .{ .prefix = "claude-opus-5-5", .cache_write = 5.0 },
    .{ .prefix = "claude-opus-4-1", .cache_write = 18.75 },
    .{ .prefix = "claude-opus-4-2025", .cache_write = 18.75 },
    .{ .prefix = "claude-opus", .cache_write = 6.25 },
    .{ .prefix = "claude-sonnet", .cache_write = 3.75 },
    .{ .prefix = "claude-haiku-4", .cache_write = 1.25 },
    .{ .prefix = "claude-haiku", .cache_write = 1.0 },
};

/// "provider/id:thinking" -> "id" (src/spend/spend.odin:62).
pub fn bare_model(model: []const u8) []const u8 {
    var s = model;
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| {
        s = s[slash + 1 ..];
    }
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |colon| {
        s = s[0..colon];
    }
    return s;
}

/// Built-in cache-write USD/M price for a model (src/spend/spend.odin:77).
pub fn cache_write_price(model: []const u8) ?f64 {
    if (std.mem.indexOfScalar(u8, model, '/') != null and
        !std.mem.startsWith(u8, model, "anthropic/") and
        !std.mem.startsWith(u8, model, "claude-subscription/"))
    {
        return null;
    }
    var id = bare_model(model);
    if (std.mem.lastIndexOfScalar(u8, id, '/')) |slash| {
        id = id[slash + 1 ..];
    }
    for (BUILTIN_PRICES) |entry| {
        if (std.mem.startsWith(u8, id, entry.prefix)) return entry.cache_write;
    }
    return null;
}

/// Effective quit behavior; remote hosts force `.keep` (src/gui/app_quit.odin:34).
pub fn quit_choice(setting: QuitSubagents, remote: bool) QuitSubagents {
    if (remote) return .keep;
    return setting;
}

/// Collects live (running, not paused) ymir subagent runs into `out` (src/gui/app_quit.odin:39).
pub fn quit_live(
    subagents: []const SubagentSnap,
    out: *[LIVE_MAX]SubagentSnap,
) []const SubagentSnap {
    var count: usize = 0;
    for (subagents) |w| {
        if (!w.is_live()) continue;
        if (count >= LIVE_MAX) break;
        out[count] = w;
        count += 1;
    }
    return out[0..count];
}

/// Checks whether a session owns at least one live (running, not paused) subagent
/// (src/gui/app_quit.odin:153).
pub fn quit_session_live(subagents: []const SubagentSnap) bool {
    for (subagents) |w| {
        if (w.is_live()) return true;
    }
    return false;
}

/// Provider prompt-cache lifetime in minutes; 0 = unknown (src/gui/app_quit.odin:70).
pub fn quit_ttl_min(model: []const u8) u32 {
    const bare = bare_model(model);
    if (std.mem.startsWith(u8, model, "anthropic/") or std.mem.startsWith(u8, bare, "claude")) {
        return @intCast(IDLE_MS / 60_000);
    }
    if (std.mem.startsWith(u8, model, "openai/")) return 60;
    return 0;
}

/// Estimates total tokens, cache-write rebuild USD, and shortest TTL (src/gui/app_quit.odin:55).
pub fn quit_cost(subagents: []const SubagentSnap) QuitCost {
    var c: QuitCost = .{ .priced = true };
    for (subagents) |w| {
        c.tokens +|= w.ctx_tokens;
        if (w.ctx_tokens > 0) {
            if (cache_write_price(w.model)) |rate| {
                c.usd += @as(f64, @floatFromInt(w.ctx_tokens)) * rate / 1_000_000.0;
            } else {
                c.priced = false;
            }
        }
        const ttl = quit_ttl_min(w.model);
        if (ttl > 0 and (c.ttl_min == 0 or ttl < c.ttl_min)) c.ttl_min = ttl;
    }
    return c;
}

/// Compact token count matching reference rounding (src/gui/app_quit.odin:87).
pub fn quit_tokens(buffer: *[TOKEN_BYTES_MAX]u8, n: u64) []const u8 {
    if (n >= 1_000_000) {
        const tenths: u64 = @intFromFloat(@round(@as(f64, @floatFromInt(n)) / 100_000.0));
        return std.mem.print(buffer, "{d}.{d}M", .{ tenths / 10, tenths % 10 }) catch unreachable;
    }
    if (n >= 1000) {
        return std.mem.print(buffer, "{d}k", .{n / 1000}) catch unreachable;
    }
    return std.mem.print(buffer, "{d}", .{n}) catch unreachable;
}

pub const CostLines = struct {
    stop_bytes: [COST_LINE_BYTES_MAX]u8 = undefined,
    stop_len: u16 = 0,
    keep: []const u8 = "Keep: they keep their warm cache but go on spending now.",

    pub fn stop(lines: *const CostLines) []const u8 {
        return lines.stop_bytes[0..lines.stop_len];
    }
};

/// Formats the stop and keep cost guidance lines (src/gui/app_quit.odin:78).
pub fn quit_cost_lines(c: QuitCost) CostLines {
    var out: CostLines = .{};
    var tok_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    const tok = quit_tokens(&tok_buf, c.tokens);
    var amount_buf: [96]u8 = undefined;
    const amount = if (c.usd > 0) blk: {
        const cents: u64 = @intFromFloat(@round(c.usd * 100.0));
        const suffix: []const u8 = if (c.priced) "" else "+";
        break :blk std.mem.print(&amount_buf, "{s} tokens, ${d}.{d:0>2}{s}", .{
            tok, cents / 100, cents % 100, suffix,
        }) catch unreachable;
    } else std.mem.print(&amount_buf, "{s} tokens", .{tok}) catch unreachable;
    const line = if (c.ttl_min > 0)
        std.mem.print(
            &out.stop_bytes,
            "Stop: a resume writes their context to the cache again, about {s}. " ++
                "(the cache expires in about {d} min anyway)",
            .{ amount, c.ttl_min },
        ) catch unreachable
    else
        std.mem.print(
            &out.stop_bytes,
            "Stop: a resume writes their context to the cache again, about {s}.",
            .{amount},
        ) catch unreachable;
    out.stop_len = @intCast(line.len);
    return out;
}

/// Decides whether to quit immediately or open the quit dialog (src/gui/app_quit.odin:94).
/// A second quit while the dialog is open takes the default (`.stop`).
pub fn request(
    q: *QuitDialog,
    setting: *QuitSubagents,
    remote: bool,
    live_count: usize,
) Outcome {
    if (q.open) {
        return q.answer(.stop, setting);
    }
    if (live_count == 0) {
        q.go = .guard;
        return .{ .should_quit = true };
    }
    switch (quit_choice(setting.*, remote)) {
        .stop => {
            q.go = .guard;
            return .{ .should_quit = true, .pause_subagents = true };
        },
        .keep => {
            q.go = .guard;
            return .{ .should_quit = true };
        },
        .ask => {
            q.open = true;
            q.remember = false;
            q.go = null;
            q.phase = .idle;
            return .{};
        },
    }
}

/// Applies the dialog choice, persisting it if Remember is checked (src/gui/app_quit.odin:112).
pub fn answer(q: *QuitDialog, how: QuitSubagents, setting: *QuitSubagents) Outcome {
    var remembered: ?QuitSubagents = null;
    if (q.remember and how != .ask and setting.* != how) {
        setting.* = how;
        remembered = how;
    }
    q.open = false;
    q.remember = false;
    q.go = .guard;
    return .{
        .should_quit = true,
        .pause_subagents = how == .stop,
        .remember_setting = remembered,
    };
}

/// Starts pausing live subagent trees within `QUIT_STOP_MAX_MS` (src/gui/app_quit.odin:128).
pub fn begin_stop(q: *QuitDialog, live_sessions: u32, now_ms: u64) void {
    q.phase = if (live_sessions > 0) .pausing else .done;
    q.pause_started_ms = now_ms;
    q.pause_pending = live_sessions;
}

/// Marks one session pause request finished (src/gui/app_quit.odin:193).
pub fn pause_completed(q: *QuitDialog) void {
    q.pause_pending -|= 1;
    if (q.pause_pending == 0 and q.phase == .pausing) {
        q.phase = .done;
    }
}

/// Checks whether stop-and-save has finished or reached its deadline (src/gui/app_quit.odin:143).
pub fn stop_settled(q: *QuitDialog, now_ms: u64, deadline_ms: u64) bool {
    if (q.phase != .pausing) return true;
    if (q.pause_pending == 0 or now_ms -| q.pause_started_ms >= deadline_ms) {
        q.phase = .done;
        return true;
    }
    return false;
}

pub fn take_outcome(q: *QuitDialog) ?Outcome {
    const out = q.pending_outcome;
    q.pending_outcome = null;
    return out;
}

/// Draws the quit confirmation modal with live subagent list, cache cost, Remember checkbox,
/// and Cancel / Keep running / Stop and save buttons (src/gui/app_quit.odin:197).
pub fn draw(
    q: *QuitDialog,
    ctx: *Context,
    subagents: []const SubagentSnap,
    setting: *QuitSubagents,
) titan.context.Error!void {
    const metrics = &ctx.metrics;
    const pixel = metrics.unit == .pixel;
    const width_max = metrics.size.width - if (pixel) 48 * metrics.line / 20 else 4;
    const width = @max(1, @min(if (pixel) QUIT_W * metrics.line / 20 else QUIT_W / 10, width_max));
    const inner: titan.element.Sizing = .{
        .fixed = @max(1, width - 2 * metrics.gap(.compact_height)),
    };
    const modal = titan.Dialog.new()
        .tag("quit_dialog")
        .close_on_outside_press(false)
        .width(width)
        .padding(.compact_height);
    const result = try modal.begin(ctx, @src(), &q.open);
    const card = result.card orelse return;
    defer modal.end(ctx);

    var live_buf: [LIVE_MAX]SubagentSnap = undefined;
    const live = quit_live(subagents, &live_buf);
    var title_buf: [64]u8 = undefined;
    const title = if (live.len == 1)
        "1 subagent running"
    else
        std.mem.print(&title_buf, "{d} subagents running", .{live.len}) catch unreachable;
    var tree = elements.open(ctx);
    defer tree.close();
    {
        const title_text = text(title).text_role(.bold).text_color(.strong).tag("quit_title");
        const head = try tree.begin(ctx, div().w(inner).items_center().gap(.md)
            .child(div().flex_col().w(.grow).overflow_x_hidden().child(title_text)));
        defer head.end(ctx);
        if (try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "quit_close",
            .tooltip_text = "Close (Esc)",
            .accessible_label = "Close",
        })) return q.close(ctx);
    }
    {
        var body = try tree.begin(ctx, div().flex_col().w(inner).gap(.sm).pt(.toolbar_pad)
            .text_role(.small).child(text(
            "Stop and save pauses them: their sessions, worktrees and branches stay, " ++
                "and Resume on a subagent goes on later. Keep running lets them finish " ++
                "in the background.",
        ).text_color(.muted)));
        defer body.end(ctx);
        for (live, 0..) |wk, idx| {
            if (idx == QUIT_LIST_MAX) {
                const more = elements.fmt_text("+{d}", .{live.len - idx});
                try body.lower(ctx, more.key(idx).text_color(.muted));
                break;
            }
            const name = if (wk.name.len > 0) wk.name else wk.id;
            const what = if (wk.display_title.len > 0) wk.display_title else wk.task;
            const model = if (wk.model.len > 0) bare_model(wk.model) else "default";
            var row_buf: [256]u8 = undefined;
            const row_text = std.mem.print(&row_buf, "{s} · {s} — {s}", .{
                clip_utf8(name, 48),
                clip_utf8(model, 48),
                clip_utf8(what, 128),
            }) catch name;
            try body.lower(ctx, text(row_text).key(idx));
        }
        const cost_lines = quit_cost_lines(quit_cost(live));
        try body.lower(ctx, text(cost_lines.stop()).text_color(.muted).tag("quit_stop_cost"));
        try body.lower(ctx, text(cost_lines.keep).text_color(.muted).tag("quit_keep_cost"));
        if (q.phase == .pausing) {
            try body.lower(ctx, text("Stopping subagents…").text_color(.warning)
                .tag("quit_pausing"));
        }
    }
    var actions = try tree.begin(ctx, div().w(inner).items_center().gap(.sm).pt(.md));
    defer actions.end(ctx);
    _ = try titan.Checkbox.new(.none).label("Remember").checked(&q.remember)
        .tag("quit_remember").show(ctx, @src());
    try actions.lower(ctx, div().w(.grow).h(.grow));
    // Left to right, as Tab goes: Cancel (0), Keep running (1), Stop and save (2, default).
    if (try draw_button(ctx, "Cancel", "quit_cancel", false, 0)) {
        return q.close(ctx);
    }
    if (try draw_button(ctx, "Keep running", "quit_keep", false, 1)) {
        q.pending_outcome = q.answer(.keep, setting);
        ctx.refresh(@src());
        return;
    }
    if (try draw_button(ctx, "Stop and save", "quit_stop", true, 2)) {
        q.pending_outcome = q.answer(.stop, setting);
        ctx.refresh(@src());
        return;
    }
    // A button that Tab focused takes Enter itself; else Enter is Stop and save.
    if (ctx.focus != card) return;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input| {
        if (input.handled or input.data != .key) continue;
        const key = input.data.key;
        if (key.code != .enter or !key.mods.is_none()) continue;
        ctx.handle(input, @src());
        q.pending_outcome = q.answer(.stop, setting);
        ctx.refresh(@src());
        return;
    }
}

/// Draws a keyboard-focusable quit action button (src/gui/app_quit.odin:263).
fn draw_button(
    ctx: *Context,
    label: []const u8,
    tag: []const u8,
    primary: bool,
    tab_index: u16,
) titan.context.Error!bool {
    return titan.Button.draw(ctx, @src(), label, .{
        .key = .{ .text = tag },
        .tag = tag,
        .variant = if (primary) .primary else .secondary,
        .size = .large,
        .tab_index = tab_index,
    });
}

fn close(q: *QuitDialog, ctx: *Context) void {
    q.open = false;
    ctx.refresh(@src());
}
