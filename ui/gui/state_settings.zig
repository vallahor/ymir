//! Settings stored in the version 1 GUI state. Global settings use a separate file.
const std = @import("std");
const ids = @import("state_ids.zig");

pub const ChatWidth = enum {
    comfortable,
    wide,
    full,
};
pub const SecurityMode = enum {
    read_only,
    ask,
    auto,
    full,
};
pub const VcsMode = enum {
    auto,
    git,
    jj,
};
pub const SendKey = enum {
    enter,
    cmd_enter,
};
pub const WordEditMode = enum {
    granular,
    default,
};
pub const AskMode = enum {
    off,
    on,
    prefer,
};
pub const QuitSubagents = enum {
    ask,
    stop,
    keep,
};
pub const NotifyMode = enum {
    off,
    flash,
    system,
};
pub const StartAt = enum {
    launch,
    git_root,
};
pub const SearchTool = enum {
    fff,
    rg,
    odin,
};
pub const Scope = struct { at: i32 = 0, keep: i32 = 0 };
pub const Context = struct { main: Scope = .{}, workers: Scope = .{} };
pub const Trigger = struct { symbol: i32, action: enum { off, files, commands, skills, bash } };
const TRIGGERS = [5]Trigger{
    .{ .symbol = '@', .action = .files },
    .{ .symbol = '/', .action = .commands },
    .{ .symbol = '$', .action = .skills },
    .{ .symbol = '!', .action = .bash },
    .{ .symbol = '#', .action = .off },
};

pub const Budget = struct {
    enabled: bool = true,
    rounds: i32 = 3,
    review_percent: i32 = 75,
    initial_turns: i32 = 40,
    initial_tokens: i64 = 6_000_000,
    initial_cost: f64 = 15,
    initial_minutes: f64 = 30,
    growth_turns: f64 = 20,
    growth_tokens: f64 = 20,
    growth_cost: f64 = 20,
    growth_time: f64 = 20,
    multiplier_worker: f64 = 1,
    multiplier_reviewer: f64 = 0.75,
    multiplier_small: f64 = 0.5,
    multiplier_supervisor: f64 = 1.25,
};
pub const Spacing = struct {
    scale: i32 = 100,
    message: i32 = 8,
    footer: i32 = 14,
    reply: i32 = 4,
    run: i32 = 8,
    tool_row: i32 = 2,
    notice: i32 = 3,
    queue: i32 = 12,
    worker_row: i32 = 24,
};
pub const Settings = struct {
    codemode_preferred: bool = true,
    theme_ui: ids.ThemeId = .{},
    theme_code: ids.ThemeId = .{},
    full_access_quiet: bool = true,
    full_access_highlight_s: i32 = 10,
    ui_scale: i32 = 100,
    code_font: i32 = 13,
    send: SendKey = .enter,
    word_edit_mode: WordEditMode = .granular,
    notify: NotifyMode = .flash,
    ask: AskMode = .on,
    triggers: [5]Trigger = TRIGGERS,
    ui_font: i32 = 14,
    font_ui: []const u8 = "",
    font_code: []const u8 = "",
    status_seeded: bool = false,
    status_format: []const u8 = "",
    mic_enabled: bool = true,
    mic_device: u32 = 0,
    mic_model: ids.MicModelId = .{},
    mic_language: ids.LanguageId = .{},
    projects_last: bool = false,
    no_tree_sitter: bool = false,
    grammars_auto: bool = false,
    contrast: i32 = 100,
    diff_split: bool = false,
    diff_tree: bool = false,
    diff_no_wrap: bool = false,
    diff_show_ws: bool = false,
    diff_hide_tests: bool = false,
    images_folded: bool = false,
    wrap_lines: bool = false,
    tabs_wheel_reverse: bool = false,
    worker_bar_bottom: bool = false,
    /// No choice yet: use the system default.
    reduce_motion: ?bool = null,
    chat_rich_blocks: bool = true,
    shadows: bool = true,
    vsync_off: bool = false,
    spacing: Spacing = .{},
    workers_budget: Budget = .{},
    workers_max: i32 = 4,
    workers_max_session: i32 = 4,
    workers_extra: i32 = 4,
    quit_workers: QuitSubagents = .ask,
    worker_quota_confirm: i32 = 80,
    workers_cleanup_s: i32 = 10,
    vcs: VcsMode = .auto,
    side_active_only: bool = false,
    ctx: Context = .{},
    start_at: StartAt = .launch,
    search: SearchTool = .fff,
    stub_days: i32 = 30,
    prewalk: bool = false,
    last_model: ids.ModelId = .{},
    reopen_default: bool = false,
    update_check: bool = false,
    update_url: []const u8 = "",
    profiler_live: bool = false,
};

pub fn validate(settings: *Settings) error{InvalidState}!void {
    const budget = settings.workers_budget;
    if (budget.rounds < 0 or budget.rounds > 3) return error.InvalidState;
    if (budget.review_percent < 1 or budget.review_percent > 99) return error.InvalidState;
    if (budget.initial_turns < 1 or budget.initial_turns > 1_000_000) return error.InvalidState;
    if (budget.initial_tokens < 1 or budget.initial_tokens > 1_000_000_000_000)
        return error.InvalidState;
    for ([_]f64{ budget.initial_cost, budget.initial_minutes }) |n| {
        if (!(n > 0 and n <= 1_000_000)) return error.InvalidState;
    }
    for ([_]f64{
        budget.growth_turns,
        budget.growth_tokens,
        budget.growth_cost,
        budget.growth_time,
    }) |n| if (!(n >= 0 and n <= 100)) return error.InvalidState;
    for ([_]f64{
        budget.multiplier_worker,
        budget.multiplier_reviewer,
        budget.multiplier_small,
        budget.multiplier_supervisor,
    }) |n| if (!(n >= 0 and n <= 10)) return error.InvalidState;
    settings.full_access_highlight_s = std.math.clamp(settings.full_access_highlight_s, 1, 300);
    settings.ui_scale = std.math.clamp(settings.ui_scale, 90, 130);
    settings.code_font = std.math.clamp(settings.code_font, 10, 20);
    settings.ui_font = std.math.clamp(settings.ui_font, 11, 20);
    settings.contrast = std.math.clamp(settings.contrast, 50, 200);
    settings.workers_max = std.math.clamp(settings.workers_max, 1, 64);
    settings.workers_max_session = std.math.clamp(settings.workers_max_session, 1, 64);
    settings.workers_extra = std.math.clamp(settings.workers_extra, 0, 64);
    settings.worker_quota_confirm = std.math.clamp(settings.worker_quota_confirm, 0, 100);
    settings.workers_cleanup_s = std.math.clamp(settings.workers_cleanup_s, -1, 3600);
    settings.stub_days = std.math.clamp(settings.stub_days, 0, 3650);
    settings.spacing.scale = std.math.clamp(settings.spacing.scale, 25, 200);
    settings.spacing.worker_row = std.math.clamp(settings.spacing.worker_row, 18, 40);
    inline for (.{ "message", "footer", "reply", "run", "tool_row", "notice", "queue" }) |gap| {
        const field = &@field(settings.spacing, gap);
        field.* = std.math.clamp(field.*, 0, 40);
    }
    for ([_]*Scope{ &settings.ctx.main, &settings.ctx.workers }) |scope| {
        scope.at = std.math.clamp(scope.at, 0, 10_000_000);
        scope.keep = std.math.clamp(scope.keep, 0, 10_000_000);
    }
}
