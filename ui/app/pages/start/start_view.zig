//! The Home Hub / start view of a project without an active session. A user decision
//! (lesson 128, 2026-11-30) replaces the reference's unstarted composer: viewing Home or
//! focusing a project creates NO session and spawns NO runner until the user explicitly starts
//! a chat or worktree. A folder open also shows it with the project's sessions (lesson 134).

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const status_file = @import("../../layouts/status/status.zig");
const palette_file = @import("../../layouts/overlays/palette.zig");
const App = @import("../../app.zig").App;
const sidebar = @import("../../layouts/sidebar/sidebar.zig");
const timeline_layout = @import("../chat/timeline/timeline_layout.zig");
const composer_file = @import("../chat/composer/composer.zig");
const toasts_file = @import("../../layouts/shell/toasts.zig");

const wire = ymir_client.wire;
const elements = titan.elements;
const kit = titan.components;
const div = elements.div;
const Context = titan.Context;
const Error = titan.context.Error;
const Status = status_file.Status;

const MODEL_LABEL_BYTES_MAX = status_file.MODEL_BYTES_MAX + " ·  ▾".len +
    status_file.THINKING_LABEL_BYTES_MAX;
const ACCESS_LABEL_BYTES_MAX = 64;
/// Logical width breakpoint (in px) where Home switches from single-column to two-column.
pub const TWO_COL_MIN_WIDTH: f32 = 860;
/// Recent sessions shown per filtered vs unfiltered list.
const EMPTY_RECENT = 8;
const UNFILTERED_RECENT = 5;
/// Maximum width of the centered Home Hub content column (matches Workbench v2 820px).
pub const RECENT_WIDTH_MAX: f32 = 820;
const PROJECTS_COL_WIDTH: f32 = 240;
const MAIN_COL_MIN_WIDTH: f32 = 340;
const MAIN_COL_MAX_WIDTH: f32 = 820;
const TWO_COL_GUTTER: f32 = 96;
const TAG_BYTES_MAX = 32;
const AGE_BYTES_MAX = sidebar.TAG_BYTES_MAX;
const BASE_PICKER_SHOWN_MAX = 8;
const WORKTREES_SHOWN_MAX = 6;
pub const SEARCH_BYTES_MAX = palette_file.FILTER_BYTES_MAX;

pub const BRANCH_BYTES_MAX = 128;
pub const BASE_REF_BYTES_MAX = 128;
pub const PATH_BYTES_MAX = 512;
pub const ERROR_BYTES_MAX = 256;
/// The prompt becomes the first message of a chat, so it has the limit of the chat box.
pub const DRAFT_BYTES_MAX = composer_file.TEXT_BYTES_MAX;
pub const BRANCHES_MAX = 64;
pub const WORKTREES_MAX = 32;
pub const StartPhase = enum(u8) {
    idle,
    starting_session,
    creating_worktree,

    pub fn label(phase: StartPhase) []const u8 {
        return switch (phase) {
            .idle => "",
            .starting_session => "Starting session…",
            .creating_worktree => "Creating worktree…",
        };
    }
};

/// Day bucket for grouping recent sessions on Home Hub.
pub const DayGroup = enum(u8) {
    today,
    yesterday,
    earlier,

    pub fn heading(group: DayGroup) []const u8 {
        return switch (group) {
            .today => "Today",
            .yesterday => "Yesterday",
            .earlier => "Earlier",
        };
    }

    pub fn tag(group: DayGroup) []const u8 {
        return switch (group) {
            .today => "home_day_today",
            .yesterday => "home_day_yesterday",
            .earlier => "home_day_earlier",
        };
    }
};

/// Classifies `active_s` relative to `now_s` using local calendar days (`tz_offset_s`).
pub fn day_group(now_s: i64, active_s: i64, tz_offset_s: i64) DayGroup {
    if (now_s <= 0 or active_s <= 0) return .earlier;
    const now_day = @divFloor(now_s + tz_offset_s, std.time.s_per_day);
    const act_day = @divFloor(active_s + tz_offset_s, std.time.s_per_day);
    if (act_day >= now_day) return .today;
    if (act_day == now_day - 1) return .yesterday;
    return .earlier;
}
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

/// Lifecycle state of an asynchronous Home Hub worktree/branch metadata fetch.
pub const LoadState = enum(u8) {
    /// Not yet requested for the current project.
    idle,
    /// Queued by the view; waiting for `link.perform` to dispatch the RPC.
    requested,
    /// RPC is in flight on the host link; view must not re-request.
    loading,
    /// Metadata received (or server returned error/unsupported).
    loaded,
};

/// State of the Home Hub: inline worktree prompt, existing worktrees, session search filter,
/// and optimistic start-phase feedback.
pub const WorktreePrompt = struct {
    open: bool = false,
    busy: bool = false,
    no_project: bool = false,
    start_phase: StartPhase = .idle,
    focus_next: bool = false,
    focus_draft: bool = false,
    /// The prompt box had the focus in the last frame.
    draft_focused: bool = false,
    base_picker_open: bool = false,
    list_state: LoadState = .idle,
    branches_state: LoadState = .idle,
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
    search_bytes: [SEARCH_BYTES_MAX]u8 = undefined,
    search_len: u32 = 0,
    draft_bytes: [DRAFT_BYTES_MAX]u8 = undefined,
    draft_len: u32 = 0,

    pub fn draft(prompt: *const WorktreePrompt) []const u8 {
        return std.mem.trim(u8, prompt.draft_bytes[0..prompt.draft_len], " \t\r\n");
    }

    pub fn clear_draft(prompt: *WorktreePrompt) void {
        prompt.draft_len = 0;
    }

    pub fn search_query(prompt: *const WorktreePrompt) []const u8 {
        return std.mem.trim(u8, prompt.search_bytes[0..prompt.search_len], " \t\r\n");
    }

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
        prompt.branches_state = .loaded;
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
        prompt.list_state = .loaded;
    }

    pub fn worktree_items(prompt: *const WorktreePrompt) []const WorktreeItem {
        return prompt.worktrees[0..prompt.worktree_count];
    }

    pub fn branch_items(prompt: *const WorktreePrompt) []const BranchChoice {
        return prompt.branches[0..prompt.branch_count];
    }

    pub fn wants_list_refresh(prompt: *const WorktreePrompt) bool {
        return prompt.list_state == .requested;
    }

    pub fn wants_branches_refresh(prompt: *const WorktreePrompt) bool {
        return prompt.branches_state == .requested;
    }

    pub fn request_list(prompt: *WorktreePrompt) void {
        prompt.list_state = .requested;
    }

    pub fn request_branches(prompt: *WorktreePrompt) void {
        prompt.branches_state = .requested;
    }

    pub fn mark_list_loaded(prompt: *WorktreePrompt) void {
        prompt.list_state = .loaded;
    }

    pub fn mark_branches_loaded(prompt: *WorktreePrompt) void {
        prompt.branches_state = .loaded;
    }

    pub fn take_list_refresh(prompt: *WorktreePrompt) bool {
        if (prompt.list_state != .requested) return false;
        prompt.list_state = .loading;
        return true;
    }

    pub fn take_branches_refresh(prompt: *WorktreePrompt) bool {
        if (prompt.branches_state != .requested) return false;
        prompt.branches_state = .loading;
        return true;
    }

    pub fn cancel_inflight_loads(prompt: *WorktreePrompt) void {
        if (prompt.list_state == .loading) prompt.list_state = .idle;
        if (prompt.branches_state == .loading) prompt.branches_state = .idle;
    }
    pub fn reset_project(prompt: *WorktreePrompt) void {
        prompt.list_state = .requested;
        prompt.branches_state = .idle;
        prompt.worktree_count = 0;
        prompt.branch_count = 0;
        prompt.current_branch_len = 0;
        prompt.busy = false;
        prompt.error_len = 0;
    }

    pub fn error_text(prompt: *const WorktreePrompt) []const u8 {
        return prompt.error_bytes[0..prompt.error_len];
    }

    pub fn set_error(prompt: *WorktreePrompt, message: []const u8) void {
        const len = @min(message.len, ERROR_BYTES_MAX);
        @memcpy(prompt.error_bytes[0..len], message[0..len]);
        prompt.error_len = @intCast(len);
        prompt.busy = false;
        prompt.start_phase = .idle;
    }

    /// Cancels an in-flight optimistic start phase and rolls back busy state.
    pub fn cancel_start(prompt: *WorktreePrompt) void {
        prompt.start_phase = .idle;
        prompt.busy = false;
    }

    pub fn close(prompt: *WorktreePrompt) void {
        prompt.open = false;
        prompt.busy = false;
        prompt.start_phase = .idle;
        prompt.focus_next = false;
        prompt.base_picker_open = false;
        prompt.branch_len = 0;
        prompt.error_len = 0;
    }

    /// Handles `Esc` to cancel an optimistic start phase or close the inline worktree form.
    pub fn handle_key(prompt: *WorktreePrompt, key: titan.event.Key) enum(u8) {
        none,
        cancel_start,
        closed_form,
    } {
        if (key.action != .press or key.code != .escape or !key.mods.is_none()) return .none;
        if (prompt.start_phase != .idle) {
            prompt.cancel_start();
            return .cancel_start;
        }
        if (prompt.open) {
            prompt.close();
            return .closed_form;
        }
        return .none;
    }
};

pub const Action = union(enum) {
    none,
    model,
    access,
    start_chat,
    start_worktree,
    cancel_start,
    setup_provider,
    /// Open the native folder picker (`pick_folder`).
    open_folder,
    /// Focus a known project in Home Hub without spawning a session or runner (lesson 128).
    focus_project: u8,
    /// Focus the scratch "No project" mode in Home Hub without spawning a runner (lesson 128).
    focus_no_project,
    /// Open the session at this index of the app's list.
    open: u32,
    /// Open the existing project worktree at this index of `app.start_worktree.worktrees`.
    open_worktree: u32,
};
pub fn is_two_column(width: f32, scale: f32) bool {
    return width >= TWO_COL_MIN_WIDTH * scale;
}

/// The Home Hub / start view filling the center canvas: responsive two-column layout at
/// `>= 860 px` (borderless Projects rail on the left, editorial project header + elevated start
/// card + grouped recent sessions on the right), single-column below.
pub fn draw(ctx: *Context, app: *App, width: f32) Error!Action {
    std.debug.assert(ctx.metrics.unit == .pixel);
    const scale = ctx.metrics.line / 20;
    const inner_width = @min(
        @max(width - 48 * scale, 280 * scale),
        MAIN_COL_MAX_WIDTH * scale,
    );
    var tree = elements.open(ctx);
    defer tree.close();
    var view = try tree.begin(ctx, div().at(@src()).tag("start_view").flex_col().size_full()
        .overflow_hidden().items_center().justify_center().p(.xxl).gap(.lg));
    defer view.end(ctx);
    return try draw_main_column(ctx, app, inner_width);
}

/// Left column (wide) or compact footer list (narrow): known projects, No project, and Open folder.
/// Borderless on canvas so it integrates cleanly without duplicating the sidebar frame.
fn draw_project_pill(
    ctx: *Context,
    src: std.lang.SourceLocation,
    key: titan.id.Key,
    tag: []const u8,
    icon: titan.command.Icon,
    label: []const u8,
    count_text: []const u8,
    locked: bool,
    lock_tag: []const u8,
    active: bool,
) Error!bool {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const id = try ctx.make_id(src, key);
    const hit = try titan.element.interact(ctx, src, id, .{ .tab = null });
    const border_col = if (active)
        tokens.accent
    else if (hit.hovered)
        tokens.border_focus
    else
        tokens.border_soft;
    const fill_col = if (active)
        tokens.accent_soft
    else if (hit.hovered)
        tokens.hover
    else
        tokens.surface_2;
    const ink: titan.command.ColorToken = if (active or hit.hovered) .strong else .muted;
    const icon_ink: titan.command.ColorToken = if (active) .accent_text else .muted;
    const pill_h = ctx.metrics.px(26, 1);
    var tree = elements.open(ctx);
    defer tree.close();
    var pill = div().with_id(id).hit(hit).tag(tag).semantic(.button)
        .accessible_label(label).flex_row().h(.{ .fixed = pill_h })
        .px(.md).gap(.sm).items_center().rounded(.pill)
        .bg(.surface).fill_override(fill_col)
        .border(.thin).border_color(.border).border_override(border_col)
        .child(elements.text(icon.glyph()).icon(icon).icon_size(.small).text_color(icon_ink))
        .child(elements.text(label).text_role(.small).text_color(ink).whitespace_nowrap());
    if (locked) {
        pill = pill.child(
            div().tag(lock_tag).items_center()
                .child(kit.Icon.new(.lock).icon_size(.small).text_color(.warning)),
        );
    }
    if (count_text.len > 0) {
        pill = pill.child(
            elements.text(count_text).text_role(.small).text_color(.faint_text).whitespace_nowrap(),
        );
    }
    try tree.lower(ctx, pill);
    return hit.fired();
}

/// Horizontal project pill bar centered under the Home Hub hero (`hub-proj-bar`).
fn draw_projects_bar(ctx: *Context, app: *const App, max_width: f32) Error!Action {
    var action: Action = .none;
    const active = active_project_index(app);
    const project_count = @max(@as(u8, 1), app.side.project_count);
    const no_proj = app.start_worktree.no_project;

    var tree = elements.open(ctx);
    defer tree.close();
    var bar = try tree.begin(ctx, div().at(@src()).tag("home_projects_col").flex_row()
        .w(.{ .fixed = max_width }).justify_center().items_center().gap(.toolbar_pad)
        .overflow_x_hidden());
    defer bar.end(ctx);

    var shown_projects: usize = 0;
    const max_shown: usize = 5;
    for (0..project_count) |i| {
        if (shown_projects >= max_shown) break;
        const p_idx: u8 = @intCast(i);
        const proj = &app.side.projects[p_idx];
        if (proj.loose) continue;
        shown_projects += 1;
        const raw_name = if (proj.name.len > 0)
            proj.name.get()
        else if (p_idx == 0 and app.project_name().len > 0)
            app.project_name()
        else
            "Project";
        const is_active = !no_proj and p_idx == active;
        const sess_count = project_session_count(app, p_idx);
        var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "home_project_{d}", .{p_idx}) catch "home_project";
        var lock_buf: [TAG_BYTES_MAX]u8 = undefined;
        const lock_tag = std.mem.print(&lock_buf, "home_project_lock_{d}", .{p_idx}) catch
            "home_project_lock";
        var meta_buf: [32]u8 = undefined;
        const meta: []const u8 = if (sess_count > 0)
            std.mem.print(&meta_buf, "{d}", .{sess_count}) catch ""
        else
            "";
        if (try draw_project_pill(
            ctx,
            @src(),
            .{ .number = p_idx },
            tag,
            .oct_folder,
            raw_name,
            meta,
            proj.strict_isolation,
            lock_tag,
            is_active,
        )) {
            action = .{ .focus_project = p_idx };
        }
    }

    {
        const loose_count = loose_session_count(app);
        var np_meta_buf: [32]u8 = undefined;
        const np_meta: []const u8 = if (loose_count > 0)
            std.mem.print(&np_meta_buf, "{d}", .{loose_count}) catch ""
        else
            "";
        if (try draw_project_pill(
            ctx,
            @src(),
            .none,
            "home_no_project",
            .archive,
            "No project",
            np_meta,
            false,
            "",
            no_proj,
        )) {
            action = .focus_no_project;
        }
    }

    if (try draw_project_pill(
        ctx,
        @src(),
        .none,
        "home_open_folder",
        .folder_plus,
        "Open folder…",
        "",
        false,
        "",
        false,
    )) {
        action = .open_folder;
    }
    return action;
}

/// Main column: first-run banner, editorial project header, unified elevated start card
/// (deferred prompt + model/access pickers + Start chat / Start worktree), optional worktree
/// form, inline-filtered recent sessions, and existing worktrees.
fn draw_main_column(ctx: *Context, app: *App, inner_width: f32) Error!Action {
    const status: *const Status = &app.status;
    var action: Action = .none;
    var tree = elements.open(ctx);
    defer tree.close();
    var inner = try tree.begin(ctx, div().at(@src()).tag("home_main_col").flex_col()
        .w(.{ .fixed = inner_width }).gap(.xl).items_start());
    defer inner.end(ctx);

    if (app.session_count() == 0 and app.status.model().len == 0 and
        app.palette.providers.providers_none())
    {
        if (try timeline_layout.draw_first_run(ctx)) action = .setup_provider;
    }

    try draw_location_tray(ctx, app);
    const bar_act = try draw_projects_bar(ctx, app, inner_width);
    if (bar_act != .none) action = bar_act;
    const prompt = &app.start_worktree;
    if (!prompt.no_project and prompt.list_state == .idle) {
        prompt.list_state = .requested;
    }
    const start_busy = prompt.busy or prompt.start_phase != .idle;

    // Unified elevated Start Card: deferred prompt on top, model/access and start actions below.
    // Typing creates no session or runner until Enter or Start (lesson 128).
    {
        _ = try kit.Card.new().tag("home_start_card").accessible_label("New session")
            .padding(.lg).gap(.md).begin(ctx, @src());
        defer kit.Card.end(ctx);

        var draft_buf: titan.TextField.TextBuffer = .{
            .bytes = &prompt.draft_bytes,
            .len = prompt.draft_len,
        };
        const placeholder = if (prompt.no_project)
            "Ask anything (no project)… (Enter to start)"
        else
            "Ask anything… (Enter to start chat)";
        const draft_input = try titan.TextField.new(.none).value(&draft_buf)
            .tag("home_draft_composer")
            .label("Prompt to start a new session")
            .placeholder(placeholder)
            .placeholder_focused(true)
            .enter(.submit)
            .embedded(true)
            .fill(.none)
            .height(.{ .fixed = ctx.metrics.control_height(.large) })
            .disabled(start_busy)
            .show(ctx, @src());
        // The id changes when the page changes between its wide and narrow form, which occurs on
        // the first frames: the request stays until a frame starts with the focus in the draft.
        if (prompt.focus_draft) {
            prompt.focus_draft = ctx.focus != draft_input.id;
            ctx.focus = draft_input.id;
            if (prompt.focus_draft) ctx.refresh(@src());
        }
        // The keys go to the pane in `app.focus`: the draft is the prompt box of this page. Only
        // a new focus moves it, so that Tab and a press on another pane can leave the draft.
        const draft_focused = ctx.focus == draft_input.id;
        if (draft_focused and !prompt.draft_focused) app.focus = .composer;
        prompt.draft_focused = draft_focused;
        prompt.draft_len = draft_buf.len;
        if (draft_buf.cut) {
            app.toasts.push(.info, composer_file.TEXT_CUT, ctx.now_ms +| toasts_file.ERROR_MS);
        }
        if (draft_input.submitted and prompt.draft().len > 0 and !start_busy) {
            if (!prompt.no_project and prompt.open and prompt.branch().len > 0) {
                prompt.busy = true;
                prompt.start_phase = .creating_worktree;
                prompt.base_picker_open = false;
                prompt.error_len = 0;
                action = .start_worktree;
            } else {
                prompt.start_phase = .starting_session;
                action = .start_chat;
            }
            ctx.refresh(@src());
        }

        try tree.lower(ctx, kit.Rule.h(kit.Rule.hairline(ctx)).bg(.border_variant));

        var bar = try tree.begin(ctx, div().at(@src()).w(.grow).flex_row().items_center().gap(.sm));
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
        if (try titan.Button.wide(ctx, @src(), model, .{ .tag = "model", .role = .small })) {
            action = .model;
        }
        // The host's default mode until the project has its own, as the draft footer shows it.
        const mode = if (status.policy_enabled == .off)
            "Policy off"
        else if (status.current[status_file.MODE_SETTING] == null)
            "Auto"
        else
            status.access_label();
        var access_buffer: [ACCESS_LABEL_BYTES_MAX]u8 = undefined;
        const access = std.mem.print(&access_buffer, "{s} ▾", .{mode}) catch unreachable;
        if (try titan.Button.wide(ctx, @src(), access, .{ .tag = "access", .role = .small })) {
            action = .access;
        }

        try bar.lower(ctx, div().flex_1());

        if (!prompt.no_project) {
            if (try titan.Button.draw(ctx, @src(), "Start worktree", .{
                .tag = "start_worktree",
                .variant = .secondary,
                .size = .medium,
                .role = .small,
                .icon = .git_branch,
                .on = prompt.open,
                .disabled = start_busy,
            })) {
                prompt.open = !prompt.open;
                prompt.base_picker_open = false;
                prompt.error_len = 0;
                prompt.focus_next = prompt.open;
                if (prompt.open and prompt.branches_state == .idle) {
                    prompt.branches_state = .requested;
                }
                ctx.refresh(@src());
            }
        }
        const chat_label = if (prompt.start_phase == .starting_session)
            "Starting session…"
        else
            "Start chat";
        if (try titan.Button.draw(ctx, @src(), chat_label, .{
            .tag = "start_chat",
            .variant = .primary,
            .size = .medium,
            .disabled = start_busy,
        })) {
            prompt.start_phase = .starting_session;
            action = .start_chat;
        }
        bar.end(ctx);
    }

    if (prompt.start_phase != .idle) {
        if (try draw_start_phase_banner(ctx, prompt, inner_width)) {
            action = .cancel_start;
        }
    }

    if (!prompt.no_project and prompt.open) {
        if (try draw_worktree_form(ctx, prompt)) action = .start_worktree;
    }

    if (shows_quick_starts(app) and !start_busy) try draw_quick_starts(ctx, prompt);

    if (try draw_recent(ctx, app, inner_width)) |index| action = .{ .open = index };

    if (!prompt.no_project) {
        if (try draw_worktrees(ctx, prompt, inner_width)) |index| {
            action = .{ .open_worktree = index };
        }
    }
    return action;
}

const QuickStart = struct {
    tag: []const u8,
    title: []const u8,
    detail: []const u8,
    prompt: []const u8,
};

const QUICK_STARTS = [_]QuickStart{
    .{
        .tag = "home_quick_tour",
        .title = "Explain this project",
        .detail = "Structure, entry points and how to run it",
        .prompt = "Explain how this project is structured, its entry points and how to run it.",
    },
    .{
        .tag = "home_quick_review",
        .title = "Review my changes",
        .detail = "Bugs and missing tests in the working tree",
        .prompt = "Review the uncommitted changes. Report bugs and missing tests.",
    },
    .{
        .tag = "home_quick_tests",
        .title = "Fix failing tests",
        .detail = "Run the suite, find the cause, correct it",
        .prompt = "Run the tests, find the cause of each failure and correct it.",
    },
};

/// Quick-start cards sit under the composer whenever the worktree form is closed.
fn shows_quick_starts(app: *const App) bool {
    const prompt = &app.start_worktree;
    return !prompt.no_project and !prompt.open and prompt.draft_len == 0;
}

/// Three cards that put a first prompt in the draft. The user reads it, then starts.
fn draw_quick_starts(ctx: *Context, prompt: *WorktreePrompt) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var tree = elements.open(ctx);
    defer tree.close();
    var cards = try tree.begin(ctx, div().at(@src()).tag("home_quick").flex_row().w(.grow)
        .gap(.md));
    defer cards.end(ctx);
    for (QUICK_STARTS, 0..) |quick, index| {
        const id = try ctx.make_id(@src(), .{ .number = index });
        const hit = try titan.element.interact(ctx, @src(), id, .{});
        const card_fill = if (hit.hovered) tokens.hover else tokens.surface_2;
        const card_border = if (hit.hovered) tokens.border_focus else tokens.border;
        try cards.lower(ctx, div().with_id(id).hit(hit).tag(quick.tag).semantic(.button)
            .accessible_label(quick.title).flex_col().w(.grow).p(.lg).gap(.sm)
            .rounded(.card).border_1()
            .border_color(if (hit.hovered) .border_focus else .border)
            .border_override(card_border)
            .bg(if (hit.hovered) .hover else .surface)
            .fill_override(card_fill)
            .child(elements.text(quick.title).text_role(.ui).text_color(.strong))
            .child(elements.text(quick.detail).text_role(.small).text_color(.muted)));
        if (hit.fired()) {
            @memcpy(prompt.draft_bytes[0..quick.prompt.len], quick.prompt);
            prompt.draft_len = @intCast(quick.prompt.len);
            prompt.focus_draft = true;
            ctx.refresh(@src());
        }
    }
}

/// Editorial project header: hero headline ("What are we building in <project>?"), concise
/// subtitle, subtle branch pill, and muted folder path.
fn draw_location_tray(ctx: *Context, app: *const App) Error!void {
    const no_proj = app.start_worktree.no_project;
    const active = active_project_index(app);
    const proj = &app.side.projects[active];
    const proj_name = if (no_proj)
        "No project"
    else if (app.project_name().len > 0)
        app.project_name()
    else if (proj.name.len > 0)
        proj.name.get()
    else
        "Workspace";
    const branch_name: []const u8 = if (no_proj)
        ""
    else if (app.start_worktree.current_branch().len > 0)
        app.start_worktree.current_branch()
    else
        proj.branch.get();
    const folder: []const u8 = if (no_proj)
        "General chat without a project folder"
    else if (app.project_root().len > 0)
        app.project_root()
    else
        proj.cwd.get();

    var tree = elements.open(ctx);
    defer tree.close();
    var tray = try tree.begin(ctx, div().at(@src()).tag("home_location_tray").flex_col()
        .w(.grow).items_center().gap(.toolbar_pad));
    defer tray.end(ctx);

    var top = try tray.begin(ctx, div().at(@src()).flex_row().items_center()
        .justify_center().gap(.none));
    if (no_proj) {
        try top.lower(ctx, elements.text("What are we building?").text_role(.h2)
            .text_color(.strong).whitespace_nowrap());
    } else {
        try top.lower(ctx, elements.text("What are we building in ").text_role(.h2)
            .text_color(.strong).whitespace_nowrap());
        try top.lower(ctx, elements.text(proj_name).text_role(.h2)
            .text_color(.accent).whitespace_nowrap());
        try top.lower(ctx, elements.text("?").text_role(.h2)
            .text_color(.strong).whitespace_nowrap());
    }
    if (branch_name.len > 0) {
        try top.lower(ctx, kit.Gap.w(@floatFromInt(ctx.metrics.space(.md))));
        _ = try kit.Tag.draw(ctx, @src(), branch_name, .{
            .tag = "home_location_branch",
            .icon = .git_branch,
            .removable = false,
            .cut = true,
        });
    }
    top.end(ctx);

    try tray.lower(ctx, elements.text(
        "Enter sends, Shift+Enter adds a newline, @ mentions files, / runs commands.",
    ).tag("home_hero_subtitle").text_role(.small).text_color(.muted).whitespace_nowrap());

    if (folder.len > 0) try kit.CutLabel.show(ctx, @src(), folder, .{
        .tag = "home_location_path",
        .role = .small,
        .color = .faint_text,
    });
}
/// Optimistic start-phase feedback banner with Cancel action (`Esc` also rolls back).
fn draw_start_phase_banner(
    ctx: *Context,
    prompt: *const WorktreePrompt,
    width: f32,
) Error!bool {
    var cancelled = false;
    const scale = ctx.metrics.line / 20;
    const banner_w = @min(width, RECENT_WIDTH_MAX * scale);
    _ = try kit.Card.new().tag("home_start_phase").accessible_label(prompt.start_phase.label())
        .width(.{ .fixed = banner_w }).begin(ctx, @src());
    defer kit.Card.end(ctx);
    var tree = elements.open(ctx);
    defer tree.close();
    var bar = try tree.begin(ctx, div().at(@src()).flex_row().w(.grow).gap(.sm).items_center());
    defer bar.end(ctx);
    try bar.lower(ctx, elements.text(prompt.start_phase.label()).text_role(.small)
        .text_color(.accent_text).whitespace_nowrap());
    try bar.lower(ctx, div().flex_1());
    try bar.lower(ctx, elements.text("Esc").text_role(.small).text_color(.faint_text)
        .whitespace_nowrap());
    if (try titan.Button.draw(ctx, @src(), "Cancel", .{
        .tag = "home_start_cancel",
        .variant = .subtle,
        .size = .compact,
    })) {
        cancelled = true;
    }
    return cancelled;
}

fn draw_worktree_form(ctx: *Context, prompt: *WorktreePrompt) Error!bool {
    var submitted = false;
    var tree = elements.open(ctx);
    defer tree.close();
    _ = try kit.Card.new().tag("worktree_form").accessible_label("New worktree")
        .padding(.lg).gap(.md).begin(ctx, @src());
    defer kit.Card.end(ctx);
    var form = &tree;
    var row = try form.begin(ctx, div().at(@src()).w(.grow).gap(.md).items_center());
    var buffer: titan.TextField.TextBuffer = .{
        .bytes = &prompt.branch_bytes,
        .len = prompt.branch_len,
    };
    const input = try titan.TextField.new(.none).value(&buffer)
        .tag("worktree_branch")
        .label("Worktree branch name")
        .placeholder("Branch name (e.g. feat/my-change)")
        .placeholder_focused(true)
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
    const create_clicked = try titan.Button.draw(ctx, @src(), create_label, .{
        .tag = "worktree_create",
        .variant = .primary,
        .disabled = !valid,
    });
    if (try titan.Button.draw(ctx, @src(), "Cancel", .{
        .tag = "worktree_cancel",
        .disabled = prompt.busy,
    })) {
        prompt.close();
        ctx.refresh(@src());
    }
    row.end(ctx);

    // Base ref selector / input row (populated from x-ymir/worktree/branches, defaults to HEAD).
    var base_row = try form.begin(ctx, div().at(@src()).w(.grow).gap(.sm).items_center());
    _ = try titan.label(ctx, @src(), "Base", .{ .role = .small, .color = .muted });
    var base_buf: titan.TextField.TextBuffer = .{
        .bytes = &prompt.base_ref_bytes,
        .len = prompt.base_ref_len,
    };
    const base_placeholder = if (prompt.current_branch().len > 0)
        prompt.current_branch()
    else
        "HEAD";
    const base_input = try titan.TextField.new(.none).value(&base_buf)
        .tag("worktree_base_ref")
        .label("Base branch or ref")
        .placeholder(base_placeholder)
        .enter(.submit)
        .height(.{ .fixed = ctx.metrics.control_height(.medium) })
        .disabled(prompt.busy)
        .show(ctx, @src());
    prompt.base_ref_len = base_buf.len;
    if (base_input.changed and !prompt.busy) prompt.error_len = 0;
    if (prompt.branch_count > 0) {
        if (try titan.Button.draw(ctx, @src(), "Branches ▾", .{
            .tag = "worktree_base_pick",
            .variant = .subtle,
            .size = .medium,
            .role = .small,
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
            if (try titan.Button.draw(ctx, @src(), opt_lbl, .{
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
        prompt.start_phase = .creating_worktree;
        prompt.base_picker_open = false;
        prompt.error_len = 0;
        submitted = true;
        ctx.refresh(@src());
    }
    if (prompt.error_text().len > 0) {
        _ = try titan.label(ctx, @src(), prompt.error_text(), .{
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
        .w(.{ .fixed = list_width }).gap(.menu_row_gap));
    defer list.end(ctx);
    try kit.SectionHeader.new("Worktrees").compact(true).show(ctx, @src());
    const shown = @min(prompt.worktree_count, WORKTREES_SHOWN_MAX);
    for (prompt.worktrees[0..shown], 0..) |*wt, idx| {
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
        const row = try kit.ListRow.begin(ctx, @src(), .{
            .key = .{ .number = idx },
            .tag = tag,
            .lead = .{ .icon = .{
                .icon = .git_branch,
                .color = if (wt.dirty) .warning else .muted,
            } },
            .title = label_text,
            .detail = meta,
            .tab_stop = false,
        });
        if (try kit.ListRow.end(ctx, row)) opened = @intCast(idx);
    }
    return opened;
}

fn active_project_index(app: *const App) u8 {
    const root = app.project_root();
    if (root.len > 0) {
        const count = @max(@as(u8, 1), app.side.project_count);
        for (0..count) |i| {
            const idx: u8 = @intCast(i);
            if (std.mem.eql(u8, app.side.projects[idx].cwd.get(), root)) return idx;
        }
    }
    return 0;
}

fn project_session_count(app: *const App, project_idx: u8) u32 {
    var total: u32 = 0;
    for (app.sessions.items) |entry| {
        if (entry.project == project_idx) total += 1;
    }
    return total;
}

fn loose_session_count(app: *const App) u32 {
    var total: u32 = 0;
    for (app.sessions.items) |entry| {
        if (entry.project < app.side.project_count and app.side.projects[entry.project].loose) {
            total += 1;
        }
    }
    return total;
}

fn session_matches_hub_target(
    app: *const App,
    entry_project: u8,
    active_proj: u8,
    filter_by_project: bool,
) bool {
    if (app.start_worktree.no_project) {
        return entry_project < app.side.project_count and app.side.projects[entry_project].loose;
    }
    if (filter_by_project) return entry_project == active_proj;
    return true;
}

/// "Continue last", inline search filter, and recent sessions grouped by day (`Today`,
/// `Yesterday`, `Earlier`); a click opens one. Null: nothing was clicked.
fn draw_recent(ctx: *Context, app: *App, width: f32) Error!?u32 {
    std.debug.assert(app.current() == null);
    std.debug.assert(width > 0);
    const count = app.session_count();
    if (count == 0) return null;
    const active_proj = active_project_index(app);
    const no_proj = app.start_worktree.no_project;
    if (no_proj and loose_session_count(app) == 0) return null;
    const filter_by_project = !no_proj and app.side.project_count > 1 and
        project_session_count(app, active_proj) > 0;

    var opened: ?u32 = null;
    // The session written last (the one the user was in), not the newest created.
    var last: ?u32 = null;
    for (app.sessions.items, 0..) |entry, i| {
        if (!session_matches_hub_target(app, entry.project, active_proj, filter_by_project)) {
            continue;
        }
        const idx: u32 = @intCast(i);
        if (last == null or entry.active_s > app.sessions.items[last.?].active_s) last = idx;
    }

    const scale = ctx.metrics.line / 20;
    const list_width = @min(width, RECENT_WIDTH_MAX * scale);
    var tree = elements.open(ctx);
    defer tree.close();
    var list = try tree.begin(ctx, div().at(@src()).tag("start_recent").flex_col()
        .w(.{ .fixed = list_width }).gap(.menu_row_gap));
    defer list.end(ctx);

    // Search and "Continue last" share one row.
    {
        var toolbar = try list.begin(ctx, div().at(@src()).w(.grow).flex_row()
            .items_center().gap(.md));
        defer toolbar.end(ctx);

        var search_buf: titan.TextField.TextBuffer = .{
            .bytes = &app.start_worktree.search_bytes,
            .len = app.start_worktree.search_len,
        };
        _ = try kit.InputGroup.new(.none).value(&search_buf).search()
            .input(titan.TextField.new(.none)
                .tag("home_session_search")
                .label("Filter recent sessions")
                .placeholder("Filter recent sessions…"))
            .show(ctx, @src());
        app.start_worktree.search_len = search_buf.len;

        if (last) |last_idx| {
            if (try titan.Button.draw(ctx, @src(), "Continue last", .{
                .tag = "continue_last",
                .variant = .secondary,
                .size = .large,
                .role = .small,
                .icon = .history,
            })) {
                opened = last_idx;
            }
        }
    }

    const query = app.start_worktree.search_query();
    const limit: usize = if (query.len > 0) EMPTY_RECENT else UNFILTERED_RECENT;

    // Collect matching session indices into day groups.
    var matched_indices: [EMPTY_RECENT]u32 = undefined;
    var matched_groups: [EMPTY_RECENT]DayGroup = undefined;
    var matched_len: usize = 0;
    var runs: [palette_file.FILTER_BYTES_MAX]palette_file.Span = undefined;
    const has_clock = app.side.now_s > 0;

    for (0..count) |i| {
        if (matched_len >= limit) break;
        const index: u32 = @intCast(i);
        const entry = app.sessions.items[index];
        if (!session_matches_hub_target(app, entry.project, active_proj, filter_by_project)) {
            continue;
        }
        const title = app.session_title(index);
        const named = if (title.len > 0) title else "New session";
        if (query.len > 0) {
            if (palette_file.fuzzy_match(named, query, &runs) == null) continue;
        }
        matched_indices[matched_len] = index;
        matched_groups[matched_len] = if (has_clock)
            day_group(app.side.now_s, entry.active_s, app.tz_offset_s orelse 0)
        else
            .earlier;
        matched_len += 1;
    }
    if (matched_len == 0) {
        _ = try kit.EmptyState.new("No matching sessions").variant(.compact).show(ctx, @src());
        return opened;
    }

    if (!has_clock) {
        try kit.SectionHeader.new("Recent sessions").compact(true).show(ctx, @src());
        for (matched_indices[0..matched_len]) |index| {
            if (try draw_session_row(ctx, app, index)) opened = index;
        }
        return opened;
    }

    for (std.enums.values(DayGroup)) |group| {
        var any_in_group = false;
        for (matched_groups[0..matched_len]) |g| {
            if (g == group) {
                any_in_group = true;
                break;
            }
        }
        if (!any_in_group) continue;
        try kit.SectionHeader.new(group.heading()).tag(group.tag()).compact(true)
            .key(.{ .number = @backingInt(group) }).show(ctx, @src());
        for (matched_indices[0..matched_len], matched_groups[0..matched_len]) |index, g| {
            if (g != group) continue;
            if (try draw_session_row(ctx, app, index)) opened = index;
        }
    }
    return opened;
}

fn draw_session_row(ctx: *Context, app: *const App, index: u32) Error!bool {
    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "start_session_{d}", .{index}) catch unreachable;
    const active_s = app.sessions.items[index].active_s;
    var age_buffer: [AGE_BYTES_MAX]u8 = undefined;
    const age: []const u8 = if (app.side.now_s > 0 and active_s > 0)
        sidebar.age_short(app.side.now_s - active_s, &age_buffer)
    else
        "";
    const title = app.session_title(index);
    const row = try kit.ListRow.begin(ctx, @src(), .{
        .key = .{ .number = index },
        .tag = tag,
        .lead = .{ .icon = .{ .icon = .message_square } },
        .title = if (title.len > 0) title else "New session",
        .detail = age,
        .tab_stop = false,
    });
    return kit.ListRow.end(ctx, row);
}
