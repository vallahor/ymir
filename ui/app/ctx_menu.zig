//! Unified right-click context menu for sessions, projects, selections, images, tabs, files,
//! commits, fields, and side targets.
//! reference: src/gui/app_ctxmenu.odin.
const std = @import("std");
const ymui = @import("ymui");

const Context = ymui.Context;
const Error = ymui.context.Error;
const Rect = ymui.metrics.Rect;
const Point = ymui.metrics.Point;
const assert = std.debug.assert;

pub const CTX_ROW: f32 = 26;
pub const CTX_W: f32 = 240;
pub const MARGIN: f32 = 8;
pub const ROWS_MAX: usize = 16;
pub const TEXT_BYTES_MAX: usize = 256;
pub const CITE_MAX: usize = 4000;

pub const Action = enum(u8) {
    copy_session_id,
    toggle_pin_session,
    clone_session,
    continue_in,
    rename_session,
    mark_unread,
    reveal_finder,
    export_session,
    rebuild_reload,
    close_session,
    dismiss_workers,
    hide_session,
    trash_session,
    end_session,
    stop_turn,
    new_session_here,
    copy_project_path,
    toggle_pin_project,
    hide_project,
    show_hidden_sessions,
    worker_cleanup,
    copy_selection,
    copy_selection_markdown,
    cite_selection,
    toggle_image_inline,
    open_image_panel,
    tab_pin,
    tab_close,
    file_open,
    file_copy_path,
    file_copy_rel,
    file_reveal,
    file_add_prompt,
    commit_cherry_pick,
    commit_copy_hash,
    commit_copy_subject,
    field_cut,
    field_copy,
    field_paste,
    field_select_all,
    field_attach,
    field_mention,
    field_dictate,
    field_clear,
    target_copy_id,
    target_cite,
    target_ask,
    target_model,
    target_resume,

    /// Descriptive tooltip for a context menu action; empty when the label says it all.
    /// reference: src/gui/app_ctxmenu.odin:44 (ctxm_tip).
    pub fn tip(act: Action) []const u8 {
        return switch (act) {
            .copy_session_id => "Copy the session's id (Cmd+K opens it from the id or a " ++
                "ymir://session link)",
            .toggle_pin_session => "Keep this session at the top of the sidebar",
            .clone_session => "Copy this session into a new one that goes on from here",
            .continue_in => "Go on with this session in another project",
            .rename_session => "Give the session a name of its own",
            .mark_unread => "Show the session's unread dot again",
            .reveal_finder => "Show the session file in Finder",
            .export_session => "Save the transcript as a Markdown file: messages, tool calls " ++
                "folded, workers",
            .rebuild_reload => "Build ymir again and reload it (sessions stay open)",
            .close_session => "End this session's agent (its file stays in the list)",
            .dismiss_workers => "Remove this session's workers from the sidebar and close " ++
                "their tabs",
            .hide_session => "Never list this session (its project's menu shows hidden ones " ++
                "again)",
            .trash_session => "Move the session file to the Trash (Undo puts it back)",
            .end_session => "Stop this session's agent, even when it is busy (its file stays " ++
                "in the list)",
            .stop_turn => "Stop the turn this session runs (the session stays open)",
            .new_session_here => "Start a new session in this project",
            .copy_project_path => "Copy the project's folder path",
            .toggle_pin_project => "Keep this project at the top of the sidebar",
            .hide_project => "Remove this project from the sidebar (⌘O adds it back)",
            .show_hidden_sessions => "List this project's hidden sessions again",
            .worker_cleanup => "Workers of this project whose cleanup waits for you: keep or " ++
                "retry them all",
            .field_attach => "Pick images or files to send with the prompt",
            .field_mention => "Mention a file of the project (type @ and a name)",
            .field_dictate => "Speak the prompt (held ⌘⇧D: push to talk)",
            .field_clear => "Empty the prompt (⌘Z brings it back)",
            .target_copy_id => "Copy the exact identifier",
            .target_cite => "Insert a visible reference into Main's draft. Do not submit.",
            .target_ask => "Prepare an editable request in Main. Nothing is sent.",
            else => "",
        };
    }

    /// Stable UI element tag for a context menu action.
    pub fn tag(act: Action) []const u8 {
        return switch (act) {
            .stop_turn => "session_stop_turn",
            .close_session => "session_close",
            .end_session => "session_end",
            .rename_session => "session_rename",
            .mark_unread => "session_mark_unread",
            .copy_session_id => "session_copy_id",
            .dismiss_workers => "session_dismiss_workers",
            .reveal_finder => "session_reveal_finder",
            .toggle_pin_session => "session_pin",
            .hide_session => "session_hide",
            .trash_session => "session_trash",
            .new_session_here => "project_new_session",
            .copy_project_path => "project_copy_path",
            .toggle_pin_project => "project_pin",
            .hide_project => "project_hide",
            .show_hidden_sessions => "project_show_hidden",
            .worker_cleanup => "project_worker_cleanup",
            else => "ctxm_row",
        };
    }
};

pub const TargetKind = enum(u8) {
    none,
    session,
    project,
    selection,
    image,
    commit,
    file,
    tab,
    side_target,
};

pub const SideKind = enum(u8) { none, oracle, worker };

pub const MenuItem = struct {
    label: []const u8,
    shortcut: []const u8 = "",
    action: Action,
    enabled: bool = true,
    disabled_tip: []const u8 = "",
};

pub const SessionContext = struct {
    is_current: bool = false,
    is_open: bool = false,
    is_replaceable: bool = false,
    is_host_id: bool = false,
    pinned: bool = false,
    turn_running: bool = false,
    has_workers: bool = false,
    clone_allowed: bool = false,
    dev_blocked: []const u8 = "",
    is_listed_current: bool = false,
};

pub const ProjectContext = struct {
    is_current_dir: bool = false,
    pinned: bool = false,
    switch_blocked: []const u8 = "",
    hidden_count: u32 = 0,
    cleanup_waiting: u32 = 0,
};

pub const SelectionContext = struct {
    citable: bool = false,
    codepoint_count: usize = 0,
};

pub const CommitContext = struct {
    git_surface: bool = false,
    has_ref: bool = false,
    busy: bool = false,
};

pub const ImageContext = struct {
    is_composer: bool = false,
    shown_inline: bool = false,
};

pub const SideTargetContext = struct {
    kind: SideKind = .none,
    is_ymir_worker: bool = false,
    paused: bool = false,
    draft_reason: []const u8 = "",
    ask_reason: []const u8 = "",
};

pub const CtxMenu = struct {
    open: bool = false,
    kind: TargetKind = .none,
    at: Point = .{ .x = 0, .y = 0 },
    diff_sel: bool = false,
    at_menu: bool = false,
    shut: bool = false,
    held: bool = false,
    img_scope: u64 = 0,
    side_kind: SideKind = .none,
    cursor: u8 = 0,
    kb: bool = false,
    card_id: ymui.Id = .none,
    path_bytes: [TEXT_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    cwd_bytes: [TEXT_BYTES_MAX]u8 = undefined,
    cwd_len: u16 = 0,

    pub fn path(menu: *const CtxMenu) []const u8 {
        return menu.path_bytes[0..menu.path_len];
    }

    pub fn cwd(menu: *const CtxMenu) []const u8 {
        return menu.cwd_bytes[0..menu.cwd_len];
    }

    /// Closes the active context menu and clears its target.
    /// reference: src/gui/app_ctxmenu.odin:76 (ctxm_close).
    pub fn close(menu: *CtxMenu) void {
        const was_shut = menu.shut;
        menu.* = .{ .shut = was_shut };
    }

    /// Disposes of context menu state.
    /// reference: src/gui/app_ctxmenu.odin:93 (ctxm_destroy).
    pub fn destroy(menu: *CtxMenu) void {
        menu.* = .{};
    }

    /// Opens a session or project context menu and records whether its writer lock is held.
    /// reference: src/gui/app_ctxmenu.odin:97 (ctxm_open).
    pub fn open_row(
        menu: *CtxMenu,
        row_path: []const u8,
        row_cwd: []const u8,
        at: Point,
        held: bool,
    ) void {
        menu.destroy();
        menu.open = true;
        menu.kind = if (row_path.len > 0) .session else .project;
        menu.at = at;
        menu.held = row_path.len > 0 and held;
        menu.path_len = copy_bounded(&menu.path_bytes, row_path);
        menu.cwd_len = copy_bounded(&menu.cwd_bytes, row_cwd);
    }

    /// Opens the selected commit's context menu.
    /// reference: src/gui/app_ctxmenu.odin:104 (ctxm_open_commit).
    pub fn open_commit(menu: *CtxMenu, hash: []const u8, at: Point) void {
        menu.destroy();
        menu.open = true;
        menu.kind = .commit;
        menu.at = at;
        menu.path_len = copy_bounded(&menu.path_bytes, hash);
    }

    /// Opens an image's context menu.
    /// reference: src/gui/app_ctxmenu.odin:110 (ctxm_open_img).
    pub fn open_image(menu: *CtxMenu, src: []const u8, scope: u64, at: Point) void {
        menu.destroy();
        menu.open = true;
        menu.kind = .image;
        menu.img_scope = scope;
        menu.at = at;
        menu.path_len = copy_bounded(&menu.path_bytes, src);
    }

    /// Opens a context menu on selected timeline or diff text.
    /// reference: src/gui/app_ctxmenu.odin:117 (ctxm_open_sel).
    pub fn open_selection(menu: *CtxMenu, diff: bool, at: Point) void {
        menu.destroy();
        menu.open = true;
        menu.kind = .selection;
        menu.diff_sel = diff;
        menu.at = at;
    }

    pub fn open_file(menu: *CtxMenu, abs_path: []const u8, at: Point) void {
        menu.destroy();
        menu.open = true;
        menu.kind = .file;
        menu.at = at;
        menu.path_len = copy_bounded(&menu.path_bytes, abs_path);
    }

    pub fn open_side_target(menu: *CtxMenu, kind: SideKind, id: []const u8, at: Point) void {
        menu.destroy();
        menu.open = true;
        menu.kind = .side_target;
        menu.side_kind = kind;
        menu.at = at;
        menu.path_len = copy_bounded(&menu.path_bytes, id);
    }

    /// Computes the menu popup rectangle clamped inside the viewport with an 8px margin.
    /// reference: src/gui/app_ctxmenu.odin:213 (draw_ctx_menu).
    pub fn popup_rect(
        menu: *const CtxMenu,
        row_count: usize,
        viewport_w: f32,
        viewport_h: f32,
        scale: f32,
    ) Rect {
        const w = CTX_W * scale;
        const gaps: f32 = @floatFromInt(row_count -| 1);
        const h = @as(f32, @floatFromInt(row_count)) * CTX_ROW * scale +
            gaps * 2 * scale + 8 * scale;
        const pad = MARGIN * scale;
        const max_x = @max(viewport_w - w - pad, pad);
        const max_y = @max(viewport_h - h - pad, pad);
        return .{
            .x = std.math.clamp(menu.at.x, pad, max_x),
            .y = std.math.clamp(menu.at.y, pad, max_y),
            .width = w,
            .height = h,
        };
    }

    /// Builds rows for a session target.
    /// reference: src/gui/app_ctxmenu.odin:192 (draw_ctx_menu).
    pub fn session_rows(
        menu: *const CtxMenu,
        s: SessionContext,
        out: *[ROWS_MAX]MenuItem,
    ) []const MenuItem {
        var n: usize = 0;
        if (s.is_current) {
            if (s.clone_allowed) append_item(out, &n, .{
                .label = "Clone session",
                .action = .clone_session,
            });
            append_item(out, &n, .{
                .label = "Rebuild & reload",
                .action = .rebuild_reload,
                .enabled = s.dev_blocked.len == 0,
                .disabled_tip = s.dev_blocked,
            });
        }
        append_item(out, &n, .{ .label = "Rename", .action = .rename_session });
        if (!s.is_current) append_item(out, &n, .{
            .label = "Mark as unread",
            .action = .mark_unread,
        });
        if (s.is_open and s.has_workers) append_item(out, &n, .{
            .label = "Dismiss workers",
            .action = .dismiss_workers,
        });
        if (s.turn_running) append_item(out, &n, .{
            .label = "Stop turn",
            .action = .stop_turn,
        });
        if (s.is_open and (!s.is_current or !s.is_replaceable)) append_item(out, &n, .{
            .label = "Close session",
            .action = .close_session,
        });
        if (s.is_open or menu.held) append_item(out, &n, .{
            .label = "End session",
            .action = .end_session,
        });
        if (s.is_host_id) append_item(out, &n, .{
            .label = "Export as Markdown",
            .action = .export_session,
        });
        append_item(out, &n, .{ .label = "Continue in…", .action = .continue_in });
        append_item(out, &n, .{ .label = "Copy ID", .action = .copy_session_id });
        append_item(out, &n, .{ .label = "Reveal in Finder", .action = .reveal_finder });
        append_item(out, &n, .{
            .label = if (s.pinned) "Unpin" else "Pin",
            .action = .toggle_pin_session,
        });
        append_item(out, &n, .{
            .label = "Hide session",
            .action = .hide_session,
            .enabled = !s.is_listed_current,
            .disabled_tip = if (s.is_listed_current) "The session on screen stays listed" else "",
        });
        append_item(out, &n, .{ .label = "Move to Trash", .action = .trash_session });
        return out[0..n];
    }

    /// Builds rows for a project header target.
    /// reference: src/gui/app_ctxmenu.odin:184 (draw_ctx_menu).
    pub fn project_rows(
        p: ProjectContext,
        out: *[ROWS_MAX]MenuItem,
        hidden_buf: *[64]u8,
        cleanup_buf: *[64]u8,
    ) []const MenuItem {
        var n: usize = 0;
        append_item(out, &n, .{
            .label = "New session",
            .action = .new_session_here,
            .enabled = p.switch_blocked.len == 0,
            .disabled_tip = p.switch_blocked,
        });
        append_item(out, &n, .{ .label = "Copy path", .action = .copy_project_path });
        append_item(out, &n, .{
            .label = if (p.pinned) "Unpin project" else "Pin project",
            .action = .toggle_pin_project,
        });
        append_item(out, &n, .{
            .label = "Hide project",
            .action = .hide_project,
            .enabled = !p.is_current_dir,
            .disabled_tip = if (p.is_current_dir) "The open project stays in the sidebar" else "",
        });
        if (p.hidden_count > 0) {
            const lbl = std.mem.print(hidden_buf, "Show {d} hidden", .{
                p.hidden_count,
            }) catch "Show hidden";
            append_item(out, &n, .{ .label = lbl, .action = .show_hidden_sessions });
        }
        if (p.cleanup_waiting > 0) {
            // wcu_menu_one, wcu_menu (src/i18n/i18n.odin:956-957): the buffer holds any u32.
            const lbl = if (p.cleanup_waiting == 1)
                "Clean up 1 worker…"
            else
                std.mem.print(cleanup_buf, "Clean up {d} workers…", .{
                    p.cleanup_waiting,
                }) catch unreachable;
            append_item(out, &n, .{ .label = lbl, .action = .worker_cleanup });
        }
        return out[0..n];
    }

    /// Builds rows for a timeline or diff selection target.
    /// reference: src/gui/app_ctxmenu.odin:171 (draw_ctx_menu).
    pub fn selection_rows(
        menu: *const CtxMenu,
        sel: SelectionContext,
        out: *[ROWS_MAX]MenuItem,
    ) []const MenuItem {
        var n: usize = 0;
        append_item(out, &n, .{ .label = "Copy", .action = .copy_selection });
        append_item(out, &n, .{ .label = "Copy as Markdown", .action = .copy_selection_markdown });
        if (!menu.diff_sel and sel.citable) {
            const fits = sel.codepoint_count <= CITE_MAX;
            append_item(out, &n, .{
                .label = "Cite",
                .action = .cite_selection,
                .enabled = fits,
                .disabled_tip = if (!fits) "Shorten selection" else "",
            });
        }
        return out[0..n];
    }

    /// Builds rows for a commit target.
    /// reference: src/gui/app_ctxmenu.odin:174 (draw_ctx_menu).
    pub fn commit_rows(c: CommitContext, out: *[ROWS_MAX]MenuItem) []const MenuItem {
        var n: usize = 0;
        if (c.git_surface and c.has_ref) {
            append_item(out, &n, .{
                .label = "Cherry-pick",
                .action = .commit_cherry_pick,
                .enabled = !c.busy,
            });
        }
        append_item(out, &n, .{ .label = "Copy hash", .action = .commit_copy_hash });
        append_item(out, &n, .{ .label = "Copy subject", .action = .commit_copy_subject });
        return out[0..n];
    }

    /// Builds rows for an image target.
    /// reference: src/gui/app_ctxmenu.odin:168 (draw_ctx_menu).
    pub fn image_rows(img: ImageContext, out: *[ROWS_MAX]MenuItem) []const MenuItem {
        var n: usize = 0;
        if (!img.is_composer) {
            append_item(out, &n, .{
                .label = if (img.shown_inline) "Hide from chat" else "Show in chat",
                .action = .toggle_image_inline,
            });
        }
        append_item(out, &n, .{ .label = "Open in panel", .action = .open_image_panel });
        return out[0..n];
    }

    /// Builds rows for a Files tree target.
    /// reference: src/gui/app_ctxmenu.odin:178 (draw_ctx_menu).
    pub fn file_rows(out: *[ROWS_MAX]MenuItem) []const MenuItem {
        var n: usize = 0;
        append_item(out, &n, .{ .label = "Open", .action = .file_open });
        append_item(out, &n, .{ .label = "Copy path", .action = .file_copy_path });
        append_item(out, &n, .{ .label = "Copy relative path", .action = .file_copy_rel });
        append_item(out, &n, .{ .label = "Show in Finder", .action = .file_reveal });
        append_item(out, &n, .{ .label = "Add to prompt", .action = .file_add_prompt });
        return out[0..n];
    }

    /// Builds rows for a side target (Oracle or Worker).
    /// reference: src/gui/app_ctxmenu.odin:145 (draw_ctx_menu).
    pub fn side_target_rows(st: SideTargetContext, out: *[ROWS_MAX]MenuItem) []const MenuItem {
        var n: usize = 0;
        append_item(out, &n, .{
            .label = if (st.kind == .oracle) "Copy session ID" else "Copy ID",
            .action = .target_copy_id,
        });
        append_item(out, &n, .{
            .label = "Cite in Main",
            .action = .target_cite,
            .enabled = st.draft_reason.len == 0,
            .disabled_tip = st.draft_reason,
        });
        append_item(out, &n, .{
            .label = "Ask to send message…",
            .action = .target_ask,
            .enabled = st.ask_reason.len == 0,
            .disabled_tip = st.ask_reason,
        });
        if (st.kind == .worker and st.is_ymir_worker) {
            append_item(out, &n, .{ .label = "Change model…", .action = .target_model });
        }
        if (st.kind == .worker and st.paused) {
            append_item(out, &n, .{ .label = "Resume", .action = .target_resume });
        }
        return out[0..n];
    }

    /// Handles keyboard navigation (Up/Down/Enter/Escape) and press-outside dismissal.
    /// reference: src/gui/app_ctxmenu.odin:216 (draw_ctx_menu).
    pub fn take_input(
        menu: *CtxMenu,
        ctx: *Context,
        items: []const MenuItem,
        dialog_open: bool,
    ) ?Action {
        if (!menu.open) return null;
        if (dialog_open or items.len == 0) {
            menu.close();
            return null;
        }
        const count: u8 = @intCast(items.len);
        if (menu.cursor >= count) menu.cursor = count - 1;

        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    if (key.action != .press) continue;
                    switch (key.code) {
                        .escape => {
                            ctx.handle(event, @src());
                            menu.close();
                            ctx.refresh(@src());
                            return null;
                        },
                        .up => {
                            ctx.handle(event, @src());
                            menu.kb = true;
                            menu.cursor = if (menu.cursor == 0) count - 1 else menu.cursor - 1;
                            ctx.refresh(@src());
                        },
                        .down => {
                            ctx.handle(event, @src());
                            menu.kb = true;
                            menu.cursor = if (menu.cursor + 1 >= count) 0 else menu.cursor + 1;
                            ctx.refresh(@src());
                        },
                        .enter => {
                            ctx.handle(event, @src());
                            const chosen = items[menu.cursor];
                            if (chosen.enabled) {
                                menu.close();
                                ctx.refresh(@src());
                                return chosen.action;
                            }
                        },
                        else => {},
                    }
                },
                .mouse => |mouse| {
                    if (mouse.action != .press) continue;
                    const same_open_click = mouse.button == .right and
                        mouse.position.x == menu.at.x and mouse.position.y == menu.at.y;
                    if (same_open_click) continue;
                    if (ctx.box_of(menu.card_id)) |box| {
                        if (box.contains(mouse.position)) continue;
                    }
                    menu.shut = mouse.button == .left and menu.at_menu;
                    menu.close();
                    ctx.drop_presses(@src());
                    ctx.refresh(@src());
                    return null;
                },
                .focus_lost => {
                    menu.close();
                    return null;
                },
                else => {},
            }
        }
        return null;
    }

    /// Draws the context menu popup clamped inside the viewport and dispatches clicks.
    /// reference: src/gui/app_ctxmenu.odin:123 (draw_ctx_menu).
    pub fn draw(
        menu: *CtxMenu,
        ctx: *Context,
        items: []const MenuItem,
    ) Error!?Action {
        if (!menu.open or items.len == 0) return null;
        const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20.0 else 1.0;
        const pop = menu.popup_rect(
            items.len,
            ctx.metrics.size.width,
            ctx.metrics.size.height,
            scale,
        );
        menu.card_id = try ymui.Overlay.new()
            .origin(.{ .x = pop.x, .y = pop.y })
            .trap(true)
            .card(.{
                .tag = "ctx_menu",
                .direction = .column,
                .width = .{ .fixed = pop.width },
                .padding = .menu_hover_inset,
                .gap = .menu_row_gap,
                .fill = .surface,
                .border = .thin,
                .radius = .round,
            })
            .begin(ctx, @src());
        defer ymui.Overlay.end(ctx);

        var picked: ?Action = null;
        for (items, 0..) |item, i| {
            const lit = menu.kb and menu.cursor == i;
            const key: ymui.id.Key = .{ .number = @intCast(i) };
            const opts: ymui.component.ListItemOptions = .{
                .height = CTX_ROW,
                .key = key,
                .tag = item.action.tag(),
                .selected = lit,
                .disabled = !item.enabled,
            };
            const row_src = @src();
            const clicked = if (item.shortcut.len > 0)
                try ymui.component.menu_item(ctx, row_src, item.label, item.shortcut, opts)
            else
                try ymui.list_item(ctx, row_src, item.label, opts);
            const row_id = ymui.id.make(menu.card_id, row_src, key);
            const tip_text = if (!item.enabled) item.disabled_tip else item.action.tip();
            if (tip_text.len > 0) {
                try ymui.Tooltip.new(row_id).text(tip_text).side(.beside).show(ctx);
            }
            if (clicked and item.enabled) picked = item.action;
        }
        if (picked) |act| {
            menu.close();
            ctx.refresh(@src());
            return act;
        }
        return null;
    }
};

fn append_item(out: *[ROWS_MAX]MenuItem, n: *usize, item: MenuItem) void {
    assert(n.* < ROWS_MAX);
    out[n.*] = item;
    n.* += 1;
}

fn copy_bounded(dest: *[TEXT_BYTES_MAX]u8, src: []const u8) u16 {
    const n = @min(src.len, TEXT_BYTES_MAX);
    @memcpy(dest[0..n], src[0..n]);
    return @intCast(n);
}

const testing = std.testing;

// reference: src/gui/app_ctxmenu.odin:44
test "ctx menu: ctxm_tip matches reference tooltip text" {
    try testing.expectEqualStrings(
        "Keep this session at the top of the sidebar",
        Action.toggle_pin_session.tip(),
    );
    try testing.expectEqualStrings(
        "Stop this session's agent, even when it is busy (its file stays in the list)",
        Action.end_session.tip(),
    );
    try testing.expectEqualStrings(
        "Remove this project from the sidebar (⌘O adds it back)",
        Action.hide_project.tip(),
    );
    try testing.expectEqualStrings("", Action.copy_selection.tip());
}

// reference: src/gui/app_ctxmenu.odin:76
test "ctx menu: open, close and destroy manage session, commit and selection targets" {
    var menu: CtxMenu = .{};
    menu.open_row("s1", "/proj", .{ .x = 12, .y = 24 }, true);
    try testing.expect(menu.open);
    try testing.expectEqual(TargetKind.session, menu.kind);
    try testing.expect(menu.held);
    try testing.expectEqualStrings("s1", menu.path());
    try testing.expectEqualStrings("/proj", menu.cwd());

    menu.open_commit("a6589bba", .{ .x = 50, .y = 60 });
    try testing.expectEqual(TargetKind.commit, menu.kind);
    try testing.expectEqualStrings("a6589bba", menu.path());
    try testing.expect(!menu.held);

    menu.open_selection(false, .{ .x = 10, .y = 20 });
    try testing.expectEqual(TargetKind.selection, menu.kind);
    try testing.expect(!menu.diff_sel);

    menu.close();
    try testing.expect(!menu.open);
    try testing.expectEqual(TargetKind.none, menu.kind);
    try testing.expectEqual(@as(usize, 0), menu.path().len);

    menu.destroy();
    try testing.expect(!menu.shut);
}

// reference: src/gui/app_ctxmenu.odin:123
test "ctx menu: popup clamps to viewport and disabled reasons match reference" {
    var menu: CtxMenu = .{};
    menu.open_selection(false, .{ .x = 950, .y = 780 });
    var buf: [ROWS_MAX]MenuItem = undefined;
    const rows = menu.selection_rows(.{ .citable = true, .codepoint_count = CITE_MAX + 1 }, &buf);
    try testing.expectEqual(3, rows.len);
    try testing.expectEqualStrings("Copy", rows[0].label);
    try testing.expectEqualStrings("Copy as Markdown", rows[1].label);
    try testing.expect(!rows[2].enabled);
    try testing.expectEqualStrings("Shorten selection", rows[2].disabled_tip);

    const pop = menu.popup_rect(rows.len, 1000, 800, 1.0);
    try testing.expect(pop.x + pop.width <= 1000 - MARGIN + 0.01);
    try testing.expect(pop.y + pop.height <= 800 - MARGIN + 0.01);
    try testing.expect(pop.x >= MARGIN);
    try testing.expect(pop.y >= MARGIN);
}

// reference: src/gui/app_ctxmenu.odin:123
test "ctx menu: keyboard Up/Down/Enter picks enabled action and Escape dismisses" {
    const gpa = testing.allocator;
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var menu: CtxMenu = .{};
    menu.open_commit("abc123", .{ .x = 40, .y = 40 });
    var buf: [ROWS_MAX]MenuItem = undefined;
    const rows = CtxMenu.commit_rows(
        .{ .git_surface = true, .has_ref = true, .busy = false },
        &buf,
    );
    try testing.expectEqual(@as(usize, 3), rows.len);

    const Harness = struct {
        menu: *CtxMenu,
        rows: []const MenuItem,
        picked: ?Action = null,
        pub fn run(h: *@This(), c: *Context) Error!void {
            if (h.menu.take_input(c, h.rows, false)) |act| h.picked = act;
        }
    };
    var h1: Harness = .{ .menu = &menu, .rows = rows };
    try t.press_key(.down, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &h1);
    try testing.expectEqual(Action.commit_copy_hash, h1.picked.?);
    try testing.expect(!menu.open);

    menu.open_commit("abc123", .{ .x = 40, .y = 40 });
    var h2: Harness = .{ .menu = &menu, .rows = rows };
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &h2);
    const dismissed = h2.picked;
    try testing.expectEqual(@as(?Action, null), dismissed);
    try testing.expect(!menu.open);
}

// reference: testdata/headless/sidebar_menus.txt:1
test "ctx menu: session and project rows carry expected labels and tags" {
    var menu: CtxMenu = .{};
    menu.open_row("s_1", "/work/projB", .{ .x = 20, .y = 30 }, false);
    var sbuf: [ROWS_MAX]MenuItem = undefined;
    const srows = menu.session_rows(.{
        .is_current = false,
        .is_open = true,
        .has_workers = true,
    }, &sbuf);
    var saw_rename = false;
    var saw_unread = false;
    var saw_copy = false;
    var saw_reveal = false;
    var saw_hide = false;
    var saw_dismiss = false;
    for (srows) |row| {
        if (row.action == .rename_session) {
            try testing.expectEqualStrings("Rename", row.label);
            try testing.expectEqualStrings("session_rename", row.action.tag());
            saw_rename = true;
        } else if (row.action == .mark_unread) {
            try testing.expectEqualStrings("Mark as unread", row.label);
            try testing.expectEqualStrings("session_mark_unread", row.action.tag());
            saw_unread = true;
        } else if (row.action == .copy_session_id) {
            try testing.expectEqualStrings("Copy ID", row.label);
            try testing.expectEqualStrings("session_copy_id", row.action.tag());
            saw_copy = true;
        } else if (row.action == .reveal_finder) {
            try testing.expectEqualStrings("Reveal in Finder", row.label);
            saw_reveal = true;
        } else if (row.action == .hide_session) {
            try testing.expectEqualStrings("Hide session", row.label);
            saw_hide = true;
        } else if (row.action == .dismiss_workers) {
            try testing.expectEqualStrings("Dismiss workers", row.label);
            try testing.expectEqualStrings("session_dismiss_workers", row.action.tag());
            saw_dismiss = true;
        }
    }
    try testing.expect(saw_rename and saw_unread and saw_copy);
    try testing.expect(saw_reveal and saw_hide and saw_dismiss);

    var pbuf: [ROWS_MAX]MenuItem = undefined;
    var hbuf: [64]u8 = undefined;
    var cbuf: [64]u8 = undefined;
    const prows = CtxMenu.project_rows(
        .{ .pinned = false, .is_current_dir = false },
        &pbuf,
        &hbuf,
        &cbuf,
    );
    try testing.expectEqualStrings("New session", prows[0].label);
    try testing.expectEqualStrings("Copy path", prows[1].label);
    try testing.expectEqualStrings("Pin project", prows[2].label);
    try testing.expectEqualStrings("Hide project", prows[3].label);
    const prows_pinned = CtxMenu.project_rows(
        .{ .pinned = true, .is_current_dir = false },
        &pbuf,
        &hbuf,
        &cbuf,
    );
    try testing.expectEqualStrings("Unpin project", prows_pinned[2].label);
}

// no reference test: git grep -n wcu_menu a0301b53d -- 'src/*_test.odin' finds none; the row is
// src/gui/app_ctxmenu.odin:191 and its texts src/i18n/i18n.odin:956-957
test "ctx menu: the project row of waiting workers says Clean up N workers…" {
    var pbuf: [ROWS_MAX]MenuItem = undefined;
    var hbuf: [64]u8 = undefined;
    var cbuf: [64]u8 = undefined;
    const none = CtxMenu.project_rows(.{}, &pbuf, &hbuf, &cbuf);
    for (none) |row| try testing.expect(row.action != .worker_cleanup);
    const one = CtxMenu.project_rows(.{ .cleanup_waiting = 1 }, &pbuf, &hbuf, &cbuf);
    try testing.expectEqual(Action.worker_cleanup, one[one.len - 1].action);
    try testing.expectEqualStrings("Clean up 1 worker…", one[one.len - 1].label);
    const three = CtxMenu.project_rows(.{ .cleanup_waiting = 3 }, &pbuf, &hbuf, &cbuf);
    try testing.expectEqual(Action.worker_cleanup, three[three.len - 1].action);
    try testing.expectEqualStrings("Clean up 3 workers…", three[three.len - 1].label);
}
