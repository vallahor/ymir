//! Subagent cleanup modal: resolves subagents whose cleanup waits for a person
//! (src/gui/app_cleanup.odin). Supports single-subagent view (Keep files · Retry cleanup ·
//! Discard changes… with two-step discard preview showing worktrees, branches, and artefacts)
//! and project-level view (Keep all · Retry all), plus per-item selection and reclaimable
//! size display.

const CleanupDialog = @This();
const std = @import("std");
const titan = @import("titan");
const toasts_file = @import("../shell/toasts.zig");
const clip_utf8 = titan.markdown.clip_utf8;

const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const DialogHeader = titan.components.DialogHeader;
const assert = std.debug.assert;

pub const WCU_W: f32 = 520;
pub const RUNS_MAX: u32 = 64;
pub const PLAN_LINES_MAX: u32 = 64;
pub const ID_BYTES_MAX: u32 = 128;
pub const LABEL_BYTES_MAX: u32 = 192;
pub const WHY_BYTES_MAX: u32 = 256;
pub const LINE_BYTES_MAX: u32 = 320;
pub const AWAITING_YOU_PREFIX = "needs you: ";

/// Cleanup resolution action (src/gui/app_cleanup.odin:30).
pub const Action = enum(u8) {
    keep,
    retry,
    discard,
    plan,
};

/// How the cleanup modal was opened: one subagent, the sidebar need-you row, or the project menu.
pub const Mode = enum(u8) {
    subagent,
    need_you,
    project,
};

/// One worktree/branch entry returned in a discard preview (src/gui/app_cleanup.odin:71).
pub const DiscardTree = struct {
    path: []const u8,
    branch: []const u8 = "",
};

/// Snapshot of a subagent considered for cleanup (src/gui/app_cleanup.odin:107).
pub const SubagentInput = struct {
    id: []const u8,
    label: []const u8,
    result: []const u8 = "",
    project_dir: []const u8 = "",
    needs_you: bool = false,
    dirty: bool = false,
    unmerged: bool = false,
    reclaimable_bytes: u64 = 0,
};

/// Owned run entry inside the cleanup modal (src/gui/app_cleanup.odin:22).
pub const Run = struct {
    id_bytes: [ID_BYTES_MAX]u8 = undefined,
    id_len: u8 = 0,
    label_bytes: [LABEL_BYTES_MAX]u8 = undefined,
    label_len: u8 = 0,
    why_bytes: [WHY_BYTES_MAX]u8 = undefined,
    why_len: u16 = 0,
    dirty: bool = false,
    unmerged: bool = false,
    reclaimable_bytes: u64 = 0,
    selected: bool = true,

    pub fn id(r: *const Run) []const u8 {
        return r.id_bytes[0..r.id_len];
    }

    pub fn label(r: *const Run) []const u8 {
        return r.label_bytes[0..r.label_len];
    }

    pub fn why(r: *const Run) []const u8 {
        return r.why_bytes[0..r.why_len];
    }
};

pub const PlanLine = struct {
    bytes: [LINE_BYTES_MAX]u8 = undefined,
    len: u16 = 0,

    pub fn text(line: *const PlanLine) []const u8 {
        return line.bytes[0..line.len];
    }
};

pub const PlanState = enum(u8) {
    idle,
    reading,
    ready,
    failed,
};

pub const JobState = enum(u8) {
    idle,
    running,
    done,
};

/// Pending host request emitted by `start` / `act` for the link layer to dispatch.
pub const PendingRequest = struct {
    action: Action,
    generation: u32,
    ids: [RUNS_MAX][ID_BYTES_MAX]u8 = undefined,
    id_lens: [RUNS_MAX]u8 = undefined,
    count: u32 = 0,

    pub fn id_at(req: *const PendingRequest, index: u32) []const u8 {
        return req.ids[index][0..req.id_lens[index]];
    }
};

/// Result produced by `tick` after a resolve job finishes (src/gui/app_cleanup.odin:184).
pub const TickResult = struct {
    finished: bool = false,
    failed: bool = false,
    toast_bytes: [WHY_BYTES_MAX + 32]u8 = undefined,
    toast_len: u16 = 0,
    ended_ids: [RUNS_MAX][ID_BYTES_MAX]u8 = undefined,
    ended_lens: [RUNS_MAX]u8 = undefined,
    ended_count: u32 = 0,

    pub fn toast_text(res: *const TickResult) []const u8 {
        return res.toast_bytes[0..res.toast_len];
    }

    pub fn ended_at(res: *const TickResult, index: u32) []const u8 {
        return res.ended_ids[index][0..res.ended_lens[index]];
    }
};

open: bool = false,
runs: [RUNS_MAX]Run = undefined,
run_count: u32 = 0,
confirm: bool = false,
confirm_index: u32 = 0,
project: bool = false,
mode: Mode = .subagent,

plan_state: PlanState = .idle,
plan_generation: u32 = 0,
plan_lines: [PLAN_LINES_MAX]PlanLine = undefined,
plan_line_count: u32 = 0,
plan_failed_bytes: [WHY_BYTES_MAX]u8 = undefined,
plan_failed_len: u16 = 0,

job_state: JobState = .idle,
job_action: Action = .keep,
job_generation: u32 = 0,
job_failed_bytes: [WHY_BYTES_MAX]u8 = undefined,
job_failed_len: u16 = 0,
job_ended_ids: [RUNS_MAX][ID_BYTES_MAX]u8 = undefined,
job_ended_lens: [RUNS_MAX]u8 = undefined,
job_ended_count: u32 = 0,

pending_request: ?PendingRequest = null,

pub fn items(k: *const CleanupDialog) []const Run {
    return k.runs[0..k.run_count];
}

pub fn busy(k: *const CleanupDialog) bool {
    return k.job_state == .running;
}

pub fn plan_failed(k: *const CleanupDialog) []const u8 {
    return k.plan_failed_bytes[0..k.plan_failed_len];
}

/// Clears the cleanup dialog's run list (src/gui/app_cleanup.odin:97).
pub fn clear_runs(k: *CleanupDialog) void {
    k.run_count = 0;
}

/// Adds a distinct run with its label and reason (src/gui/app_cleanup.odin:107).
pub fn add_run(k: *CleanupDialog, w: SubagentInput) void {
    if (w.id.len == 0 or w.id.len > ID_BYTES_MAX or k.run_count >= RUNS_MAX) return;
    for (k.runs[0..k.run_count]) |*existing| {
        if (std.mem.eql(u8, existing.id(), w.id)) return;
    }
    const label_clipped = clip_utf8(if (w.label.len > 0) w.label else w.id, LABEL_BYTES_MAX);
    const trimmed_why = if (std.mem.startsWith(u8, w.result, AWAITING_YOU_PREFIX))
        w.result[AWAITING_YOU_PREFIX.len..]
    else
        w.result;
    const why_clipped = clip_utf8(trimmed_why, WHY_BYTES_MAX);
    var run: Run = .{
        .id_len = @intCast(w.id.len),
        .label_len = @intCast(label_clipped.len),
        .why_len = @intCast(why_clipped.len),
        .dirty = w.dirty,
        .unmerged = w.unmerged,
        .reclaimable_bytes = w.reclaimable_bytes,
        .selected = true,
    };
    @memcpy(run.id_bytes[0..w.id.len], w.id);
    @memcpy(run.label_bytes[0..label_clipped.len], label_clipped);
    @memcpy(run.why_bytes[0..why_clipped.len], why_clipped);
    k.runs[k.run_count] = run;
    k.run_count += 1;
}

/// Collects distinct subagents needing cleanup in `project_dir` (src/gui/app_cleanup.odin:140).
pub fn waiting_in(
    subagents: []const SubagentInput,
    project_dir: []const u8,
    out: *[RUNS_MAX]SubagentInput,
) []const SubagentInput {
    var count: usize = 0;
    for (subagents) |w| {
        if (!w.needs_you) continue;
        if (project_dir.len > 0 and !std.mem.eql(u8, w.project_dir, project_dir)) continue;
        var dup = false;
        for (out[0..count]) |x| {
            if (std.mem.eql(u8, x.id, w.id)) {
                dup = true;
                break;
            }
        }
        if (!dup and count < RUNS_MAX) {
            out[count] = w;
            count += 1;
        }
    }
    return out[0..count];
}

/// Opens the cleanup dialog for one subagent (src/gui/app_cleanup.odin:130).
pub fn open_subagent(k: *CleanupDialog, w: SubagentInput) void {
    if (k.busy()) return;
    k.clear_runs();
    k.add_run(w);
    k.open = k.run_count > 0;
    k.confirm = false;
    k.confirm_index = 0;
    k.project = false;
    k.mode = .subagent;
    k.reset_plan();
}

/// Opens the cleanup dialog from the sidebar "N need you" row with per-subagent and group actions.
pub fn open_need_you(
    k: *CleanupDialog,
    subagents: []const SubagentInput,
    project_dir: []const u8,
) void {
    if (k.busy()) return;
    k.clear_runs();
    var waiting_buf: [RUNS_MAX]SubagentInput = undefined;
    for (waiting_in(subagents, project_dir, &waiting_buf)) |w| {
        k.add_run(w);
    }
    k.open = k.run_count > 0;
    k.confirm = false;
    k.confirm_index = 0;
    k.project = false;
    k.mode = .need_you;
    k.reset_plan();
}

/// Opens the cleanup dialog for all waiting subagents in a project (src/gui/app_cleanup.odin:155).
pub fn open_project(
    k: *CleanupDialog,
    subagents: []const SubagentInput,
    project_dir: []const u8,
) void {
    if (k.busy()) return;
    k.clear_runs();
    var waiting_buf: [RUNS_MAX]SubagentInput = undefined;
    for (waiting_in(subagents, project_dir, &waiting_buf)) |w| {
        k.add_run(w);
    }
    k.open = k.run_count > 0;
    k.confirm = false;
    k.confirm_index = 0;
    k.project = true;
    k.mode = .project;
    k.reset_plan();
}

/// Closes the cleanup dialog and retires any in-flight plan preview (src/gui/app_cleanup.odin:164).
pub fn close(k: *CleanupDialog) void {
    k.open = false;
    k.confirm = false;
    k.confirm_index = 0;
    k.clear_runs();
    k.reset_plan();
}

fn reset_plan(k: *CleanupDialog) void {
    k.plan_generation +%= 1;
    k.plan_state = .idle;
    k.plan_line_count = 0;
    k.plan_failed_len = 0;
}

/// Starts a non-blocking cleanup or discard-plan request (src/gui/app_cleanup.odin:83).
pub fn start(k: *CleanupDialog, action: Action) void {
    var req: PendingRequest = .{
        .action = action,
        .generation = if (action == .plan) k.plan_generation +% 1 else k.job_generation +% 1,
    };
    if (action == .plan) {
        k.start_plan(k.confirm_index);
        return;
    }
    for (k.runs[0..k.run_count]) |*r| {
        if (!r.selected) continue;
        @memcpy(req.ids[req.count][0..r.id_len], r.id());
        req.id_lens[req.count] = r.id_len;
        req.count += 1;
    }
    if (req.count == 0) return;
    k.job_generation = req.generation;
    k.job_action = action;
    k.job_state = .running;
    k.job_failed_len = 0;
    k.job_ended_count = 0;
    k.pending_request = req;
}

/// Starts a discard preview request for one subagent row (src/gui/app_cleanup.odin:325).
pub fn start_plan(k: *CleanupDialog, index: u32) void {
    if (index >= k.run_count) return;
    var req: PendingRequest = .{
        .action = .plan,
        .generation = k.plan_generation +% 1,
    };
    k.plan_generation = req.generation;
    k.plan_state = .reading;
    k.plan_line_count = 0;
    k.plan_failed_len = 0;
    const target = &k.runs[index];
    @memcpy(req.ids[0][0..target.id_len], target.id());
    req.id_lens[0] = target.id_len;
    req.count = 1;
    k.pending_request = req;
}

/// Sends a cleanup action for one subagent row only (src/gui/app_cleanup.odin:212).
pub fn act_one(k: *CleanupDialog, action: Action, index: u32) void {
    if (k.busy() or index >= k.run_count) return;
    if (action == .plan) {
        k.start_plan(index);
        return;
    }
    var req: PendingRequest = .{
        .action = action,
        .generation = k.job_generation +% 1,
    };
    const target = &k.runs[index];
    @memcpy(req.ids[0][0..target.id_len], target.id());
    req.id_lens[0] = target.id_len;
    req.count = 1;
    k.job_generation = req.generation;
    k.job_action = action;
    k.job_state = .running;
    k.job_failed_len = 0;
    k.job_ended_count = 0;
    k.pending_request = req;
}

/// Sends the selected cleanup action for the listed runs (src/gui/app_cleanup.odin:212).
pub fn act(k: *CleanupDialog, action: Action) void {
    if (k.busy()) return;
    k.start(action);
}

pub fn take_request(k: *CleanupDialog) ?PendingRequest {
    const req = k.pending_request;
    k.pending_request = null;
    return req;
}

/// Formats and applies a discard preview result (src/gui/app_cleanup.odin:60).
pub fn apply_plan(
    k: *CleanupDialog,
    generation: u32,
    trees: []const DiscardTree,
    artefacts: []const []const u8,
    failed: []const u8,
) void {
    if (generation != k.plan_generation or k.plan_state != .reading) return;
    k.plan_line_count = 0;
    k.plan_failed_len = 0;
    if (failed.len > 0) {
        const clipped = clip_utf8(failed, WHY_BYTES_MAX);
        @memcpy(k.plan_failed_bytes[0..clipped.len], clipped);
        k.plan_failed_len = @intCast(clipped.len);
        k.plan_state = .failed;
        return;
    }
    for (trees) |t| {
        if (k.plan_line_count >= PLAN_LINES_MAX) break;
        var line: PlanLine = .{};
        const formatted = if (t.branch.len > 0)
            std.mem.print(&line.bytes, "worktree {s} and branch {s}", .{
                clip_utf8(t.path, 160),
                clip_utf8(t.branch, 100),
            }) catch continue
        else
            std.mem.print(&line.bytes, "worktree {s}", .{clip_utf8(t.path, 260)}) catch continue;
        line.len = @intCast(formatted.len);
        k.plan_lines[k.plan_line_count] = line;
        k.plan_line_count += 1;
    }
    for (artefacts) |a| {
        if (k.plan_line_count >= PLAN_LINES_MAX) break;
        var line: PlanLine = .{};
        const clipped = clip_utf8(a, LINE_BYTES_MAX);
        @memcpy(line.bytes[0..clipped.len], clipped);
        line.len = @intCast(clipped.len);
        k.plan_lines[k.plan_line_count] = line;
        k.plan_line_count += 1;
    }
    k.plan_state = .ready;
}

/// Applies the outcome of a resolve job (src/gui/app_cleanup.odin:76).
pub fn apply_result(
    k: *CleanupDialog,
    generation: u32,
    ended_ids: []const []const u8,
    failed: []const u8,
) void {
    if (generation != k.job_generation or k.job_state != .running) return;
    k.job_ended_count = 0;
    for (ended_ids) |id_str| {
        if (id_str.len == 0 or id_str.len > ID_BYTES_MAX or k.job_ended_count >= RUNS_MAX) continue;
        @memcpy(k.job_ended_ids[k.job_ended_count][0..id_str.len], id_str);
        k.job_ended_lens[k.job_ended_count] = @intCast(id_str.len);
        k.job_ended_count += 1;
    }
    const clipped = clip_utf8(failed, WHY_BYTES_MAX);
    @memcpy(k.job_failed_bytes[0..clipped.len], clipped);
    k.job_failed_len = @intCast(clipped.len);
    k.job_state = .done;
}

/// Applies a completed resolve job: formats its toast, reports dismissed subagent IDs, and closes
/// the dialog (src/gui/app_cleanup.odin:184).
pub fn tick(k: *CleanupDialog) TickResult {
    if (k.job_state != .done) return .{};
    var res: TickResult = .{ .finished = true };
    if (k.job_failed_len > 0) {
        res.failed = true;
        const msg = std.mem.print(&res.toast_bytes, "Cleanup: {s}", .{
            k.job_failed_bytes[0..k.job_failed_len],
        }) catch "Cleanup failed";
        res.toast_len = @intCast(msg.len);
    } else {
        const msg: []const u8 = switch (k.job_action) {
            .keep => "Kept: its files stay",
            .retry => "Cleaned up",
            .discard => "Discarded",
            .plan => "Cleaned up",
        };
        @memcpy(res.toast_bytes[0..msg.len], msg);
        res.toast_len = @intCast(msg.len);
    }
    res.ended_count = k.job_ended_count;
    for (0..k.job_ended_count) |i| {
        res.ended_lens[i] = k.job_ended_lens[i];
        const n = k.job_ended_lens[i];
        @memcpy(res.ended_ids[i][0..n], k.job_ended_ids[i][0..n]);
    }
    k.job_state = .idle;
    k.job_failed_len = 0;
    k.job_ended_count = 0;
    k.close();
    return res;
}

/// Total reclaimable bytes across currently selected runs.
pub fn selected_reclaimable_bytes(k: *const CleanupDialog) u64 {
    var total: u64 = 0;
    for (k.runs[0..k.run_count]) |*r| {
        if (r.selected) total +|= r.reclaimable_bytes;
    }
    return total;
}

/// Draws the cleanup modal and discard confirmation view (src/gui/app_cleanup.odin:220).
pub fn draw(k: *CleanupDialog, ctx: *Context) titan.context.Error!void {
    const is_busy = k.busy();
    const metrics = &ctx.metrics;
    const pixel = metrics.unit == .pixel;
    const width_max = metrics.size.width - if (pixel) 48 * metrics.line / 20 else 4;
    const width = @max(1, @min(if (pixel) WCU_W * metrics.line / 20 else WCU_W / 10, width_max));
    const inner: titan.element.Sizing = .{
        .fixed = @max(1, width - 2 * metrics.gap(.compact_height)),
    };

    // In confirm step, Escape returns to the first step before the dialog swallows it.
    if (k.open and k.confirm and !is_busy) {
        for (ctx.frame_events()) |*ev| {
            if (ev.handled or ev.data != .key) continue;
            if (ev.data.key.code == .escape and ev.data.key.mods.is_none()) {
                ctx.handle(ev, @src());
                k.confirm = false;
                ctx.refresh(@src());
                break;
            }
        }
    }

    var modal_open = k.open;
    const modal = titan.Dialog.new()
        .tag("cleanup_dialog")
        .close_on_escape(!is_busy and !k.confirm)
        .close_on_outside_press(!is_busy)
        .width(width)
        .padding(.compact_height);
    const result = try modal.begin(ctx, @src(), &modal_open);
    if (!modal_open and k.open) {
        k.close();
        return;
    }
    const card = result.card orelse return;
    defer modal.end(ctx);

    const one = k.mode == .subagent and k.run_count == 1;
    const title: []const u8 = if (k.confirm)
        "Discard its changes?"
    else if (k.mode == .project)
        "Clean up subagents"
    else
        "Cleanup waits for you";
    if (try DialogHeader.show(ctx, @src(), title, .{
        .width = inner,
        .title_tag = "wcu_title",
        .close_tag = "wcu_close",
    })) {
        if (!is_busy) {
            if (k.confirm) {
                k.confirm = false;
            } else {
                k.close();
            }
            ctx.refresh(@src());
        }
        return;
    }
    {
        const column = try elements.open(ctx).begin_and_close(ctx, DialogHeader.body(inner)
            .at(@src()));
        defer column.end(ctx);
        var row_acted = false;
        if (k.confirm and k.confirm_index < k.run_count) {
            _ = try titan.label(ctx, @src(), k.runs[k.confirm_index].label(), .{
                .role = .medium,
                .color = .strong,
            });
            switch (k.plan_state) {
                .idle, .reading => {
                    _ = try titan.label(ctx, @src(), "Reading what it would remove…", .{
                        .role = .small,
                        .color = .muted,
                        .tag = "wcu_reading",
                    });
                },
                .failed => {
                    _ = try titan.label(ctx, @src(), k.plan_failed(), .{
                        .role = .small,
                        .color = .danger,
                        .tag = "wcu_plan_error",
                    });
                },
                .ready => if (k.plan_line_count == 0) {
                    _ = try titan.label(
                        ctx,
                        @src(),
                        "Nothing of it is left on disk: it is only marked done.",
                        .{ .role = .small, .tag = "wcu_nothing" },
                    );
                } else {
                    _ = try titan.label(
                        ctx,
                        @src(),
                        "These go for good, uncommitted changes too:",
                        .{ .role = .small, .color = .muted },
                    );
                    for (k.plan_lines[0..k.plan_line_count], 0..) |*line, i| {
                        var buf: [LINE_BYTES_MAX + 4]u8 = undefined;
                        const bullet = std.mem.print(
                            &buf,
                            "- {s}",
                            .{line.text()},
                        ) catch line.text();
                        _ = try titan.label(ctx, @src(), bullet, .{
                            .key = .{ .number = @intCast(i) },
                            .role = .small,
                        });
                    }
                },
            }
        } else {
            if (one) {
                _ = try titan.label(
                    ctx,
                    @src(),
                    "Its work ended, but ymir cannot remove what it left:",
                    .{ .role = .small, .color = .muted },
                );
            }
            for (k.runs[0..k.run_count], 0..) |*r, i| {
                const idx: u32 = @intCast(i);
                if (!one and k.run_count > 1) {
                    _ = try titan.Checkbox.new(.{ .number = idx }).label(r.label())
                        .checked(&r.selected).tag("wcu_run_select").show(ctx, @src());
                } else {
                    _ = try titan.label(ctx, @src(), r.label(), .{
                        .key = .{ .number = idx },
                        .role = .medium,
                        .color = .strong,
                    });
                }
                if (r.why_len > 0) {
                    _ = try titan.label(ctx, @src(), r.why(), .{
                        .key = .{ .number = idx },
                        .role = .small,
                    });
                }
                if (r.dirty or r.unmerged or r.reclaimable_bytes > 0) {
                    var meta_buf: [128]u8 = undefined;
                    var size_buf: [32]u8 = undefined;
                    const size_str = if (r.reclaimable_bytes > 0)
                        toasts_file.size_text(&size_buf, r.reclaimable_bytes)
                    else
                        "";
                    const warn_str: []const u8 = if (r.dirty and r.unmerged)
                        "dirty · unmerged"
                    else if (r.dirty)
                        "dirty"
                    else if (r.unmerged)
                        "unmerged"
                    else
                        "";
                    const meta = if (warn_str.len > 0 and size_str.len > 0)
                        std.mem.print(
                            &meta_buf,
                            "{s} · {s}",
                            .{ warn_str, size_str },
                        ) catch warn_str
                    else if (warn_str.len > 0)
                        warn_str
                    else
                        size_str;
                    _ = try titan.label(ctx, @src(), meta, .{
                        .key = .{ .number = idx },
                        .role = .small,
                        .color = if (r.dirty or r.unmerged) .warning else .muted,
                    });
                }
                if (!one and !is_busy) {
                    const actions = try elements.open(ctx).begin_and_close(
                        ctx,
                        div().at(@src()).key(idx).w(inner).gap(.xs).pb(.xs),
                    );
                    defer actions.end(ctx);
                    if (try draw_row_button(ctx, "Keep files", "wcu_keep", idx)) {
                        if (!row_acted) {
                            k.act_one(.keep, idx);
                            row_acted = true;
                            ctx.refresh(@src());
                        }
                    }
                    if (try draw_row_button(ctx, "Retry cleanup", "wcu_retry", idx)) {
                        if (!row_acted) {
                            k.act_one(.retry, idx);
                            row_acted = true;
                            ctx.refresh(@src());
                        }
                    }
                    if (try draw_row_button(ctx, "Discard changes…", "wcu_discard", idx)) {
                        if (!row_acted) {
                            k.confirm = true;
                            k.confirm_index = idx;
                            k.start_plan(idx);
                            row_acted = true;
                            ctx.refresh(@src());
                        }
                    }
                }
            }
            const reclaim = k.selected_reclaimable_bytes();
            if (reclaim > 0) {
                var size_buf: [32]u8 = undefined;
                var total_buf: [64]u8 = undefined;
                const total_str = std.mem.print(&total_buf, "Reclaimable: {s}", .{
                    toasts_file.size_text(&size_buf, reclaim),
                }) catch "";
                _ = try titan.label(ctx, @src(), total_str, .{
                    .role = .small,
                    .color = .muted,
                    .tag = "wcu_reclaimable",
                });
            }
        }
        if (is_busy) {
            _ = try titan.label(ctx, @src(), "Working…", .{
                .role = .small,
                .color = .muted,
                .tag = "wcu_working",
            });
        }
        if (row_acted) return;
    }

    if (is_busy) return;

    // Enter triggers the default (primary) action when no button holds Tab focus.
    var enter = false;
    if (ctx.focus == card) {
        for (ctx.frame_events()) |*ev| {
            if (ev.handled or ev.data != .key) continue;
            if (ev.data.key.code == .enter and ev.data.key.mods.is_none()) {
                ctx.handle(ev, @src());
                enter = true;
                break;
            }
        }
    }

    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(inner)
        .justify_end().gap(.sm).pt(.md));
    defer row.end(ctx);

    if (k.confirm) {
        const ready = k.plan_state == .ready;
        if (ready and try draw_button(ctx, "Discard", "wcu_discard_btn", .danger)) {
            k.act_one(.discard, k.confirm_index);
            ctx.refresh(@src());
            return;
        }
        if (try draw_button(ctx, "Cancel", "wcu_cancel", .primary) or enter) {
            k.confirm = false;
            ctx.refresh(@src());
        }
        return;
    }
    if (one) {
        if (try draw_button(ctx, "Discard changes…", "wcu_discard", .secondary)) {
            k.confirm = true;
            k.confirm_index = 0;
            k.start_plan(0);
            ctx.refresh(@src());
            return;
        }
        if (try draw_button(ctx, "Retry cleanup", "wcu_retry", .secondary)) {
            k.act(.retry);
            ctx.refresh(@src());
            return;
        }
        if (try draw_button(ctx, "Keep files", "wcu_keep", .primary) or enter) {
            k.act(.keep);
            ctx.refresh(@src());
        }
        return;
    }
    if (try draw_button(ctx, "Keep all", "wcu_keep_all", .primary) or enter) {
        k.act(.keep);
        ctx.refresh(@src());
        return;
    }
    if (try draw_button(ctx, "Retry all", "wcu_retry_all", .secondary)) {
        k.act(.retry);
        ctx.refresh(@src());
    }
}

/// Draws a cleanup dialog action button (src/gui/app_cleanup.odin:301).
fn draw_button(
    ctx: *Context,
    label: []const u8,
    tag: []const u8,
    variant: titan.Button.Variant,
) titan.context.Error!bool {
    return titan.Button.draw(ctx, @src(), label, .{
        .key = .{ .text = tag },
        .tag = tag,
        .variant = variant,
        .size = .large,
    });
}

/// Draws one per-subagent action button inside a need-you/project cleanup row.
fn draw_row_button(
    ctx: *Context,
    label: []const u8,
    prefix: []const u8,
    index: u32,
) titan.context.Error!bool {
    var tag_buf: [32]u8 = undefined;
    const tag = std.mem.print(&tag_buf, "{s}_{d}", .{ prefix, index }) catch prefix;
    return titan.Button.draw(ctx, @src(), label, .{
        .key = .{ .text = tag },
        .tag = tag,
        .variant = .secondary,
        .size = .default,
    });
}
