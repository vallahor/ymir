//! The start view of a project without a session. A user decision (lesson 128, 2026-11-30)
//! replaces the reference's unstarted composer: a project shows the model picker, the access
//! chip, Start chat and Start worktree. No composer and no runner exist until a start.
//! A folder open shows it also over an open session, with the project's sessions to open
//! (lesson 134, 2026-11-30).

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const status_file = @import("status.zig");
const App = @import("app.zig").App;
const sidebar = @import("sidebar.zig");
const timeline_layout = @import("timeline_layout.zig");

const wire = ymir_client.wire;
const elements = ymui.elements;
const kit = ymui.components;
const div = elements.div;
const Context = ymui.Context;
const Error = ymui.context.Error;
const Status = status_file.Status;

const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len +
    status_file.THINKING_LABEL_BYTES_MAX;
const ACCESS_LABEL_BYTES_MAX = 64;
/// The recent sessions the view lists (reference EMPTY_RECENT, src/gui/app_layout.odin:996).
const EMPTY_RECENT = 5;
/// A recent session's row, in logical px (reference PALETTE_ROW, src/gui/app_palette.odin:24).
const PALETTE_ROW = 28;
/// The recent list's widest, in logical px (reference draw_empty_recent,
/// src/gui/app_layout.odin:1037: `w := min(tw, 420 * S)`).
const RECENT_WIDTH_MAX = 420;
/// The bytes of a title cut to the row, with its "…".
const TITLE_SHOWN_BYTES_MAX = 512;
const TAG_BYTES_MAX = 32;
const AGE_BYTES_MAX = sidebar.TAG_BYTES_MAX;
const BASE_PICKER_SHOWN_MAX = 8;
const WORKTREES_SHOWN_MAX = 6;

pub const BRANCH_BYTES_MAX = 128;
pub const BASE_REF_BYTES_MAX = 128;
pub const PATH_BYTES_MAX = 512;
pub const ERROR_BYTES_MAX = 256;
pub const BRANCHES_MAX = 64;
pub const WORKTREES_MAX = 32;

/// One selectable base ref fetched from `x-ymir/worktree/branches`.
pub const BranchChoice = struct {
    name_bytes: [BASE_REF_BYTES_MAX]u8 = undefined,
    name_len: u16 = 0,
    remote: bool = false,
    current: bool = false,

    pub fn name(choice: *const BranchChoice) []const u8 {
        return choice.name_bytes[0..choice.name_len];
    }
};

/// One existing non-main worktree fetched from `x-ymir/worktree/list`.
pub const WorktreeItem = struct {
    path_bytes: [PATH_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    branch_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    branch_len: u16 = 0,
    dirty: bool = false,
    ahead: u32 = 0,
    behind: u32 = 0,
    detached: bool = false,

    pub fn path(item: *const WorktreeItem) []const u8 {
        return item.path_bytes[0..item.path_len];
    }

    pub fn branch(item: *const WorktreeItem) []const u8 {
        return item.branch_bytes[0..item.branch_len];
    }
};

/// State of the inline "Start worktree" branch prompt and existing worktrees on the start view.
pub const WorktreePrompt = struct {
    open: bool = false,
    busy: bool = false,
    focus_next: bool = false,
    base_picker_open: bool = false,
    list_requested: bool = false,
    branches_requested: bool = false,
    list_loaded: bool = false,
    branches_loaded: bool = false,
    branch_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    branch_len: u32 = 0,
    base_ref_bytes: [BASE_REF_BYTES_MAX]u8 = undefined,
    base_ref_len: u32 = 0,
    current_branch_bytes: [BASE_REF_BYTES_MAX]u8 = undefined,
    current_branch_len: u16 = 0,
    branches: [BRANCHES_MAX]BranchChoice = undefined,
    branch_count: u32 = 0,
    worktrees: [WORKTREES_MAX]WorktreeItem = undefined,
    worktree_count: u32 = 0,
    error_bytes: [ERROR_BYTES_MAX]u8 = undefined,
    error_len: u16 = 0,

    pub fn branch(prompt: *const WorktreePrompt) []const u8 {
        return std.mem.trim(u8, prompt.branch_bytes[0..prompt.branch_len], " \t\r\n");
    }

    pub fn base_ref(prompt: *const WorktreePrompt) []const u8 {
        return std.mem.trim(u8, prompt.base_ref_bytes[0..prompt.base_ref_len], " \t\r\n");
    }

    pub fn effective_base_ref(prompt: *const WorktreePrompt) ?[]const u8 {
        const ref = prompt.base_ref();
        return if (ref.len > 0) ref else null;
    }

    pub fn current_branch(prompt: *const WorktreePrompt) []const u8 {
        return prompt.current_branch_bytes[0..prompt.current_branch_len];
    }

    pub fn set_base_ref(prompt: *WorktreePrompt, ref: []const u8) void {
        const len = @min(ref.len, BASE_REF_BYTES_MAX);
        @memcpy(prompt.base_ref_bytes[0..len], ref[0..len]);
        prompt.base_ref_len = @intCast(len);
    }

    pub fn set_branches(
        prompt: *WorktreePrompt,
        current: []const u8,
        entries: []const wire.XWorktreeBranchEntry,
    ) void {
        const cur_len = @min(current.len, BASE_REF_BYTES_MAX);
        @memcpy(prompt.current_branch_bytes[0..cur_len], current[0..cur_len]);
        prompt.current_branch_len = @intCast(cur_len);

        var count: u32 = 0;
        for (entries) |entry| {
            if (count >= BRANCHES_MAX) break;
            if (entry.name.len == 0) continue;
            var choice: BranchChoice = .{
                .remote = entry.remote,
                .current = entry.current,
            };
            const n = @min(entry.name.len, BASE_REF_BYTES_MAX);
            @memcpy(choice.name_bytes[0..n], entry.name[0..n]);
            choice.name_len = @intCast(n);
            prompt.branches[count] = choice;
            count += 1;
        }
        prompt.branch_count = count;
        prompt.branches_loaded = true;
        prompt.branches_requested = false;
        if (prompt.base_ref_len == 0 and cur_len > 0) {
            prompt.set_base_ref(current[0..cur_len]);
        }
    }

    pub fn set_worktrees(
        prompt: *WorktreePrompt,
        entries: []const wire.XWorktreeEntry,
    ) void {
        var count: u32 = 0;
        for (entries) |entry| {
            if (entry.is_main) continue;
            if (count >= WORKTREES_MAX) break;
            if (entry.path.len == 0) continue;
            const ahead: u32 = if (entry.ahead > 0)
                @intCast(@min(entry.ahead, std.math.maxInt(u32)))
            else
                0;
            const behind: u32 = if (entry.behind > 0)
                @intCast(@min(entry.behind, std.math.maxInt(u32)))
            else
                0;
            var item: WorktreeItem = .{
                .dirty = entry.dirty,
                .ahead = ahead,
                .behind = behind,
                .detached = entry.detached,
            };
            const plen = @min(entry.path.len, PATH_BYTES_MAX);
            @memcpy(item.path_bytes[0..plen], entry.path[0..plen]);
            item.path_len = @intCast(plen);
            const blen = @min(entry.branch.len, BRANCH_BYTES_MAX);
            @memcpy(item.branch_bytes[0..blen], entry.branch[0..blen]);
            item.branch_len = @intCast(blen);
            prompt.worktrees[count] = item;
            count += 1;
        }
        prompt.worktree_count = count;
        prompt.list_loaded = true;
        prompt.list_requested = false;
    }

    pub fn worktree_items(prompt: *const WorktreePrompt) []const WorktreeItem {
        return prompt.worktrees[0..prompt.worktree_count];
    }

    pub fn branch_items(prompt: *const WorktreePrompt) []const BranchChoice {
        return prompt.branches[0..prompt.branch_count];
    }

    pub fn take_list_refresh(prompt: *WorktreePrompt) bool {
        if (!prompt.list_requested) return false;
        prompt.list_requested = false;
        return true;
    }

    pub fn take_branches_refresh(prompt: *WorktreePrompt) bool {
        if (!prompt.branches_requested) return false;
        prompt.branches_requested = false;
        return true;
    }

    pub fn reset_project(prompt: *WorktreePrompt) void {
        prompt.list_loaded = false;
        prompt.branches_loaded = false;
        prompt.list_requested = true;
        prompt.branches_requested = false;
        prompt.worktree_count = 0;
        prompt.branch_count = 0;
        prompt.current_branch_len = 0;
        prompt.base_ref_len = 0;
        prompt.base_picker_open = false;
    }

    pub fn error_text(prompt: *const WorktreePrompt) []const u8 {
        return prompt.error_bytes[0..prompt.error_len];
    }

    pub fn set_error(prompt: *WorktreePrompt, message: []const u8) void {
        const len = @min(message.len, ERROR_BYTES_MAX);
        @memcpy(prompt.error_bytes[0..len], message[0..len]);
        prompt.error_len = @intCast(len);
        prompt.busy = false;
    }

    pub fn close(prompt: *WorktreePrompt) void {
        prompt.open = false;
        prompt.busy = false;
        prompt.focus_next = false;
        prompt.base_picker_open = false;
        prompt.branch_len = 0;
        prompt.error_len = 0;
    }
};

pub const Action = union(enum) {
    none,
    model,
    access,
    start_chat,
    start_worktree,
    setup_provider,
    /// Open the session at this index of the app's list.
    open: u32,
    /// Open the existing project worktree at this index of `app.start_worktree.worktrees`.
    open_worktree: u32,
};

/// The start view filling the center tab body: first-run setup (when needed), recent sessions,
/// model and access chips, Start chat / Start worktree, and inline worktree branch prompt.
pub fn draw(ctx: *Context, app: *App, width: f32) Error!Action {
    std.debug.assert(ctx.metrics.unit == .pixel);
    const status: *const Status = &app.status;
    var action: Action = .none;
    var tree = elements.open(ctx);
    defer tree.close();
    var view = try tree.begin(ctx, div().at(@src()).tag("start_view").flex_col().size_full()
        .items_center().justify_center().p(.xl).gap(.md));
    defer view.end(ctx);

    const scale = ctx.metrics.line / 20;
    const inner_width = @min(@max(width - 48 * scale, 280 * scale), 460 * scale);
    var inner = try view.begin(ctx, div().at(@src()).tag("start_view_inner").flex_col()
        .w(.{ .fixed = inner_width }).gap(.md).items_center());
    defer inner.end(ctx);

    if (app.session_count() == 0 and app.status.model().len == 0 and
        app.palette.providers.providers_none())
    {
        if (try timeline_layout.draw_first_run(ctx)) action = .setup_provider;
    }
    if (try draw_recent(ctx, app, inner_width)) |index| action = .{ .open = index };

    var chips = try inner.begin(ctx, kit.ButtonBar.new().at(@src()));
    var thinking: [status_file.THINKING_LABEL_BYTES_MAX]u8 = undefined;
    const level = status.thinking_label(&thinking);
    const name = status.model_chip_name();
    var model_buffer: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
    const model = if (name.len == 0)
        "Select model ▾"
    else if (level) |value|
        std.mem.print(&model_buffer, "{s} · {s} ▾", .{ name, value }) catch unreachable
    else
        std.mem.print(&model_buffer, "{s} ▾", .{name}) catch unreachable;
    if (try ymui.Button.wide(ctx, @src(), model, .{ .tag = "model", .role = .small })) {
        action = .model;
    }
    // The host's default mode until the project has its own, as the draft footer shows it.
    const mode = if (status.current[status_file.MODE_SETTING] == null)
        "Auto · sandbox"
    else
        status.access_label();
    var access_buffer: [ACCESS_LABEL_BYTES_MAX]u8 = undefined;
    const access = std.mem.print(&access_buffer, "{s} ▾", .{mode}) catch unreachable;
    if (try ymui.Button.wide(ctx, @src(), access, .{ .tag = "access", .role = .small })) {
        action = .access;
    }
    chips.end(ctx);

    const prompt = &app.start_worktree;
    if (!prompt.list_loaded and !prompt.list_requested) {
        prompt.list_requested = true;
    }
    var starts = try inner.begin(ctx, kit.ButtonBar.new().at(@src()));
    if (try ymui.Button.draw(ctx, @src(), "Start chat", .{
        .tag = "start_chat",
        .variant = .primary,
        .disabled = prompt.busy,
    })) action = .start_chat;
    if (try ymui.Button.draw(ctx, @src(), "Start worktree", .{
        .tag = "start_worktree",
        .disabled = prompt.busy,
    })) {
        prompt.open = !prompt.open;
        prompt.base_picker_open = false;
        prompt.error_len = 0;
        prompt.focus_next = prompt.open;
        if (prompt.open and !prompt.branches_loaded) {
            prompt.branches_requested = true;
        }
        ctx.refresh(@src());
    }
    starts.end(ctx);

    if (prompt.open) {
        if (try draw_worktree_form(ctx, prompt)) action = .start_worktree;
    }
    if (try draw_worktrees(ctx, prompt, inner_width)) |index| {
        action = .{ .open_worktree = index };
    }
    return action;
}

fn draw_worktree_form(ctx: *Context, prompt: *WorktreePrompt) Error!bool {
    var submitted = false;
    var tree = elements.open(ctx);
    defer tree.close();
    var form = try tree.begin(ctx, div().at(@src()).tag("worktree_form").flex_col().w(.grow)
        .gap(.sm));
    defer form.end(ctx);
    var row = try form.begin(ctx, div().at(@src()).w(.grow).gap(.sm).items_center());
    var buffer: ymui.TextField.TextBuffer = .{
        .bytes = &prompt.branch_bytes,
        .len = prompt.branch_len,
    };
    const input = try ymui.TextField.new(.none).value(&buffer)
        .tag("worktree_branch")
        .label("Worktree branch name")
        .placeholder("Branch name (e.g. feat/my-change)")
        .enter(.submit)
        .height(.{ .fixed = ctx.metrics.control_height(.medium) })
        .disabled(prompt.busy)
        .show(ctx, @src());
    if (prompt.focus_next) {
        ctx.focus = input.id;
        prompt.focus_next = false;
    }
    prompt.branch_len = buffer.len;
    if (input.changed and !prompt.busy) prompt.error_len = 0;
    const valid = prompt.branch().len > 0 and !prompt.busy;
    const create_label = if (prompt.busy) "Creating…" else "Create";
    const create_clicked = try ymui.Button.draw(ctx, @src(), create_label, .{
        .tag = "worktree_create",
        .variant = .primary,
        .disabled = !valid,
    });
    if (try ymui.Button.draw(ctx, @src(), "Cancel", .{
        .tag = "worktree_cancel",
        .disabled = prompt.busy,
    })) {
        prompt.close();
        ctx.refresh(@src());
    }
    row.end(ctx);

    // Base ref selector / input row (populated from x-ymir/worktree/branches, defaults to HEAD).
    var base_row = try form.begin(ctx, div().at(@src()).w(.grow).gap(.sm).items_center());
    _ = try ymui.label(ctx, @src(), "Base", .{ .role = .small, .color = .muted });
    var base_buf: ymui.TextField.TextBuffer = .{
        .bytes = &prompt.base_ref_bytes,
        .len = prompt.base_ref_len,
    };
    const base_placeholder = if (prompt.current_branch().len > 0)
        prompt.current_branch()
    else
        "HEAD";
    const base_input = try ymui.TextField.new(.none).value(&base_buf)
        .tag("worktree_base_ref")
        .label("Base branch or ref")
        .placeholder(base_placeholder)
        .enter(.submit)
        .height(.{ .fixed = ctx.metrics.control_height(.compact) })
        .disabled(prompt.busy)
        .show(ctx, @src());
    prompt.base_ref_len = base_buf.len;
    if (base_input.changed and !prompt.busy) prompt.error_len = 0;
    if (prompt.branch_count > 0) {
        if (try ymui.Button.draw(ctx, @src(), "Branches ▾", .{
            .tag = "worktree_base_pick",
            .variant = .subtle,
            .size = .compact,
            .on = prompt.base_picker_open,
            .disabled = prompt.busy,
        })) {
            prompt.base_picker_open = !prompt.base_picker_open;
            ctx.refresh(@src());
        }
    }
    base_row.end(ctx);

    if (prompt.base_picker_open and prompt.branch_count > 0) {
        var picker = try form.begin(ctx, div().at(@src()).tag("worktree_base_list")
            .flex_col().w(.grow).gap(.xs));
        const shown_max = @min(prompt.branch_count, BASE_PICKER_SHOWN_MAX);
        for (prompt.branches[0..shown_max], 0..) |*choice, idx| {
            var opt_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
            const opt_tag = std.mem.print(
                &opt_tag_buf,
                "worktree_base_opt_{d}",
                .{idx},
            ) catch "worktree_base_opt";
            var opt_lbl_buf: [BASE_REF_BYTES_MAX + 16]u8 = undefined;
            const opt_lbl = if (choice.current)
                std.mem.print(&opt_lbl_buf, "{s} (current)", .{choice.name()}) catch choice.name()
            else
                choice.name();
            const selected = std.mem.eql(u8, prompt.base_ref(), choice.name());
            if (try ymui.Button.draw(ctx, @src(), opt_lbl, .{
                .key = .{ .number = idx },
                .tag = opt_tag,
                .variant = .subtle,
                .size = .compact,
                .on = selected,
                .disabled = prompt.busy,
            })) {
                prompt.set_base_ref(choice.name());
                prompt.base_picker_open = false;
                prompt.error_len = 0;
                ctx.refresh(@src());
            }
        }
        picker.end(ctx);
    }

    if (valid and (create_clicked or input.submitted or base_input.submitted)) {
        prompt.busy = true;
        prompt.base_picker_open = false;
        prompt.error_len = 0;
        submitted = true;
        ctx.refresh(@src());
    }
    if (prompt.error_text().len > 0) {
        _ = try ymui.label(ctx, @src(), prompt.error_text(), .{
            .tag = "worktree_error",
            .role = .small,
            .color = .danger,
        });
    }
    return submitted;
}

/// Existing project worktrees (excluding main) rendered as quick-open rows/chips.
fn draw_worktrees(ctx: *Context, prompt: *const WorktreePrompt, width: f32) Error!?u32 {
    if (prompt.worktree_count == 0) return null;
    var opened: ?u32 = null;
    const scale = ctx.metrics.line / 20;
    const list_width = @min(width, RECENT_WIDTH_MAX * scale);
    var tree = elements.open(ctx);
    defer tree.close();
    var list = try tree.begin(ctx, div().at(@src()).tag("start_worktrees").flex_col()
        .w(.{ .fixed = list_width }).gap(.xs));
    defer list.end(ctx);
    try list.lower(ctx, div().w(.grow).pl(.sm)
        .child(elements.text("Worktrees").text_role(.small).text_color(.faint)));
    const shown = @min(prompt.worktree_count, WORKTREES_SHOWN_MAX);
    for (prompt.worktrees[0..shown], 0..) |*wt, idx| {
        const id = try ctx.make_id(@src(), .{ .number = idx });
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
        if (hit.clicked) opened = @intCast(idx);
        var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const tag = std.mem.print(
            &tag_buf,
            "start_worktree_open_{d}",
            .{idx},
        ) catch "start_worktree_open";
        const label_text = if (wt.branch().len > 0)
            wt.branch()
        else if (wt.detached)
            "detached"
        else
            std.fs.path.basename(wt.path());
        var meta_buf: [64]u8 = undefined;
        const meta: []const u8 = if (wt.dirty and (wt.ahead > 0 or wt.behind > 0))
            std.mem.print(
                &meta_buf,
                "dirty · ↑{d} ↓{d}",
                .{ wt.ahead, wt.behind },
            ) catch "dirty"
        else if (wt.dirty)
            "dirty"
        else if (wt.ahead > 0 or wt.behind > 0)
            std.mem.print(&meta_buf, "↑{d} ↓{d}", .{ wt.ahead, wt.behind }) catch ""
        else
            std.fs.path.basename(wt.path());
        try list.lower(ctx, div().with_id(id).hit(hit).tag(tag).semantic(.button).w(.grow)
            .h(.{ .fixed = PALETTE_ROW * scale }).gap(.sm).px(.sm)
            .bg(if (hit.hovered) .hover else .none).rounded(.card).items_center()
            .child(kit.SideRow.label(label_text, .ui, .text))
            .child(if (meta.len > 0)
            kit.SideRow.meta(meta, if (wt.dirty) .danger else .faint)
        else
            .none));
    }
    return opened;
}
/// "Continue last" and the project's recent sessions (title, age); a click opens one. Null:
/// nothing was clicked. Nothing shows when the project has no session.
/// reference: src/gui/app_layout.odin:1014 (draw_empty_recent)
fn draw_recent(ctx: *Context, app: *const App, width: f32) Error!?u32 {
    std.debug.assert(app.current() == null);
    std.debug.assert(width > 0);
    const count = app.session_count();
    if (count == 0) return null;
    var opened: ?u32 = null;
    // The session written last (the one the user was in), not the newest created.
    var last: u32 = 0;
    for (app.sessions.items, 0..) |entry, i| {
        if (entry.active_s > app.sessions.items[last].active_s) last = @intCast(i);
    }
    var tree = elements.open(ctx);
    defer tree.close();
    var continue_row = try tree.begin(ctx, div().at(@src()).w(.grow).justify_center());
    if (try ymui.Button.draw(ctx, @src(), "Continue last", .{ .tag = "continue_last" })) {
        opened = last;
    }
    continue_row.end(ctx);
    const scale = ctx.metrics.line / 20;
    const list_width = @min(width, RECENT_WIDTH_MAX * scale);
    const inset = ctx.metrics.gap(.sm);
    var list = try tree.begin(ctx, div().at(@src()).tag("start_recent").flex_col()
        .w(.{ .fixed = list_width }).gap(.xs));
    defer list.end(ctx);
    try list.lower(ctx, div().w(.grow).pl(.sm)
        .child(elements.text("Recent sessions").text_role(.small).text_color(.faint)));
    for (0..@min(count, EMPTY_RECENT)) |i| {
        const index: u32 = @intCast(i);
        const id = try ctx.make_id(@src(), .{ .number = index });
        const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
        if (hit.clicked) opened = index;
        var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const tag = std.mem.print(&tag_buffer, "start_session_{d}", .{index}) catch unreachable;
        const active_s = app.sessions.items[index].active_s;
        var age_buffer: [AGE_BYTES_MAX]u8 = undefined;
        const age: []const u8 = if (app.side.now_s > 0 and active_s > 0)
            sidebar.age_short(app.side.now_s - active_s, &age_buffer)
        else
            "";
        // The title takes the row but its insets and the age with its gap, cut with "…".
        var room = list_width - 2 * inset;
        if (age.len > 0) room -= ctx.text_size(.small, age).width + ctx.metrics.gap(.sm);
        const title = app.session_title(index);
        var title_buffer: [TITLE_SHOWN_BYTES_MAX]u8 = undefined;
        const named = if (title.len > 0) title else "New session";
        const shown = sidebar.fit_text(ctx, .ui, named, @max(0, room), &title_buffer);
        try list.lower(ctx, div().with_id(id).hit(hit).tag(tag).semantic(.button).w(.grow)
            .h(.{ .fixed = PALETTE_ROW * scale }).gap(.sm).px(.sm)
            .bg(if (hit.hovered) .hover else .none).rounded(.card).items_center()
            .child(kit.SideRow.label(shown, .ui, .text))
            .child(if (age.len > 0) kit.SideRow.meta(age, .faint) else .none));
    }
    return opened;
}
