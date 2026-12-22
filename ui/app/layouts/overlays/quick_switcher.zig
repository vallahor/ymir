//! Unified keyboard-driven Quick Switcher (`Cmd+P` / `Ctrl+P`). Unifies open & recent sessions
//! across projects, known projects & `+ Open folder…`, active Git worktrees, workspace files
//! (via `x-ymir/files/find` in `App.files`), and `palette.zig` commands behind fuzzy ranking and
//! category tabs/prefixes.

const std = @import("std");
const builtin = @import("builtin");
const shortcuts = @import("../../state/shortcuts.zig");
const titan = @import("titan");
const palette_file = @import("palette.zig");
const sidebar = @import("../sidebar/sidebar.zig");
const start_view = @import("../../pages/start/start_view.zig");
const App = @import("../../app.zig").App;

const Context = titan.Context;
const Error = titan.context.Error;
const ColorToken = titan.command.ColorToken;
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
pub const QUERY_BYTES_MAX = palette_file.FILTER_BYTES_MAX;
pub const ITEMS_MAX: usize = 256;
const MODAL_WIDTH: f32 = 600;
const MODAL_MIN_WIDTH: f32 = 280;
const MODAL_MARGIN: f32 = 24;
const HEADER_PAD: f32 = 22;
const RESULTS_SHOWN_MAX: usize = 12;
const SESSION_ALL_UNFILTERED_MAX: usize = 8;
const FILE_ALL_UNFILTERED_MAX: usize = 6;
const CMD_ALL_UNFILTERED_MAX: usize = 8;
const DETAIL_BYTES_MAX: usize = 160;
const BADGE_BYTES_MAX: usize = 48;
const TAG_BYTES_MAX: usize = 32;
pub const Category = enum(u8) {
    all,
    sessions,
    projects,
    files,
    commands,

    pub fn label(cat: Category) []const u8 {
        return switch (cat) {
            .all => "All",
            .sessions => "Sessions",
            .projects => "Projects",
            .files => "Files",
            .commands => "Commands",
        };
    }

    pub fn tag(cat: Category) []const u8 {
        return switch (cat) {
            .all => "qs_tab_all",
            .sessions => "qs_tab_sessions",
            .projects => "qs_tab_projects",
            .files => "qs_tab_files",
            .commands => "qs_tab_commands",
        };
    }

    pub fn next(cat: Category) Category {
        const vals = std.enums.values(Category);
        const idx = @backingInt(cat);
        return vals[(idx + 1) % vals.len];
    }

    pub fn prev(cat: Category) Category {
        const vals = std.enums.values(Category);
        const idx = @backingInt(cat);
        return vals[(idx + vals.len - 1) % vals.len];
    }
};

/// Result item kind shown in the unified list.
pub const ItemKind = enum(u8) {
    session,
    project,
    open_folder,
    worktree,
    file,
    command,

    pub fn badge(kind: ItemKind) []const u8 {
        return switch (kind) {
            .session => "Session",
            .project => "Project",
            .open_folder => "Folder",
            .worktree => "Worktree",
            .file => "File",
            .command => "Command",
        };
    }

    pub fn color(kind: ItemKind) ColorToken {
        return switch (kind) {
            .session => .accent,
            .project => .strong,
            .open_folder => .accent,
            .worktree => .warning,
            .file => .muted,
            .command => .faint,
        };
    }
};

pub const Target = union(enum) {
    session: u32,
    project: u8,
    open_folder,
    worktree: u32,
    file: u32,
    command: usize,
};

pub const Item = struct {
    kind: ItemKind,
    target: Target,
    label: []const u8,
    detail_bytes: [DETAIL_BYTES_MAX]u8 = undefined,
    detail_len: u16 = 0,
    status_bytes: [BADGE_BYTES_MAX]u8 = undefined,
    status_len: u8 = 0,
    status_color: ColorToken = .faint,
    score: i32 = 0,
    order: u32 = 0,

    pub fn detail(item: *const Item) []const u8 {
        return item.detail_bytes[0..item.detail_len];
    }

    pub fn status_text(item: *const Item) []const u8 {
        return item.status_bytes[0..item.status_len];
    }

    fn set_detail(item: *Item, text: []const u8) void {
        const len = @min(text.len, DETAIL_BYTES_MAX);
        @memcpy(item.detail_bytes[0..len], text[0..len]);
        item.detail_len = @intCast(len);
    }

    fn set_status(item: *Item, text: []const u8, color: ColorToken) void {
        const len = @min(text.len, BADGE_BYTES_MAX);
        @memcpy(item.status_bytes[0..len], text[0..len]);
        item.status_len = @intCast(len);
        item.status_color = color;
    }
};

/// Action emitted when the user confirms a Quick Switcher item.
pub const Action = union(enum) {
    none,
    open_session: u32,
    focus_project: u8,
    open_folder,
    open_worktree: u32,
    open_file: []const u8,
    palette_row: palette_file.Row,
};

pub const ParsedQuery = struct {
    category: Category,
    needle: []const u8,
    forced: bool,
};

/// Parses leading prefix characters (`>` commands, `@`/`#` sessions, `/`/`~` projects,
/// `:` files) and returns the effective category and stripped needle.
pub fn parse_query(raw: []const u8, active_tab: Category) ParsedQuery {
    const trimmed = std.mem.trimStart(u8, raw, " \t");
    if (trimmed.len == 0) {
        return .{ .category = active_tab, .needle = "", .forced = false };
    }
    const forced_cat: ?Category = switch (trimmed[0]) {
        '>' => .commands,
        '@', '#' => .sessions,
        '/', '~' => .projects,
        ':' => .files,
        else => null,
    };
    if (forced_cat) |cat| {
        const rest = std.mem.trim(u8, trimmed[1..], " \t\r\n");
        return .{ .category = cat, .needle = rest, .forced = true };
    }
    return .{
        .category = active_tab,
        .needle = std.mem.trimEnd(u8, trimmed, " \t\r\n"),
        .forced = false,
    };
}

/// Unified Quick Switcher modal state.
pub const QuickSwitcher = struct {
    shown: bool = false,
    focus_input: bool = false,
    reveal: bool = false,
    category: Category = .all,
    cursor: u32 = 0,
    query_bytes: [QUERY_BYTES_MAX]u8 = undefined,
    query_len: u32 = 0,
    card_id: titan.Id = .none,
    /// True when the switcher needs `x-ymir/files/find` (`list_paths`) to populate workspace files.
    files_requested: bool = false,

    pub fn query(switcher: *const QuickSwitcher) []const u8 {
        return switcher.query_bytes[0..switcher.query_len];
    }

    pub fn set_query(switcher: *QuickSwitcher, text: []const u8) void {
        const len = @min(text.len, QUERY_BYTES_MAX);
        @memcpy(switcher.query_bytes[0..len], text[0..len]);
        switcher.query_len = @intCast(len);
        switcher.cursor = 0;
        switcher.reveal = true;
    }

    pub fn open(switcher: *QuickSwitcher, initial: Category) void {
        switcher.shown = true;
        switcher.focus_input = true;
        switcher.reveal = true;
        switcher.category = initial;
        switcher.cursor = 0;
        switcher.query_len = 0;
        switcher.card_id = .none;
        switcher.files_requested = true;
    }

    pub fn close(switcher: *QuickSwitcher) void {
        switcher.shown = false;
        switcher.focus_input = false;
        switcher.reveal = false;
        switcher.query_len = 0;
        switcher.cursor = 0;
        switcher.files_requested = false;
    }

    pub fn take_files_request(switcher: *QuickSwitcher) bool {
        if (!switcher.files_requested) return false;
        switcher.files_requested = false;
        return true;
    }

    fn effective_query(switcher: *const QuickSwitcher) ParsedQuery {
        return parse_query(switcher.query(), switcher.category);
    }

    /// Collects and fuzzy-ranks matching items across sessions, projects, worktrees, workspace
    /// files, and palette commands.
    pub fn collect(
        switcher: *const QuickSwitcher,
        app: *const App,
        out: *[ITEMS_MAX]Item,
        cmd_rows_buf: *[palette_file.ROWS_MAX]palette_file.Row,
        cmd_slice_out: *[]const palette_file.Row,
    ) []Item {
        const parsed = switcher.effective_query();
        const needle = parsed.needle;
        var count: usize = 0;
        var order: u32 = 0;
        cmd_slice_out.* = &.{};

        const want_sessions = parsed.category == .all or parsed.category == .sessions;
        const want_projects = parsed.category == .all or parsed.category == .projects;
        const want_files = parsed.category == .all or parsed.category == .files;
        const want_commands = parsed.category == .all or parsed.category == .commands;

        if (want_sessions) {
            const cap = if (parsed.category == .all and needle.len == 0)
                SESSION_ALL_UNFILTERED_MAX
            else
                ITEMS_MAX;
            var added: usize = 0;
            for (0..app.session_count()) |idx_usize| {
                if (count >= ITEMS_MAX or added >= cap) break;
                const idx: u32 = @intCast(idx_usize);
                const entry = app.sessions.items[idx];
                const title = app.session_title(idx);
                const label = if (title.len > 0) title else "New session";
                const proj = if (entry.project < app.side.project_count)
                    &app.side.projects[entry.project]
                else
                    &app.side.projects[0];
                const proj_name = if (proj.name.len > 0) proj.name.get() else app.project_name();
                const branch = proj.branch.get();

                const score = best_score_3(label, proj_name, branch, needle) orelse continue;
                var item: Item = .{
                    .kind = .session,
                    .target = .{ .session = idx },
                    .label = label,
                    .score = score + (if (app.is_current(idx)) @as(i32, 20) else 0),
                    .order = order,
                };
                var detail_buf: [DETAIL_BYTES_MAX]u8 = undefined;
                const detail_str = if (proj_name.len > 0 and branch.len > 0)
                    std.mem.print(&detail_buf, "{s} · {s}", .{ proj_name, branch }) catch proj_name
                else if (proj_name.len > 0)
                    proj_name
                else
                    branch;
                item.set_detail(detail_str);
                const row_st = session_row_status(app, idx);
                if (row_st != .idle) {
                    const st_lbl = sidebar.status_label(row_st);
                    const st_col = sidebar.status_icon(row_st).color;
                    item.set_status(st_lbl, st_col);
                } else if (app.is_current(idx)) {
                    item.set_status("Active", .accent);
                }
                out[count] = item;
                count += 1;
                added += 1;
                order += 1;
            }
        }
        if (want_projects) {
            const proj_count = @max(@as(u8, 1), app.side.project_count);
            for (0..proj_count) |i| {
                if (count >= ITEMS_MAX) break;
                const p_idx: u8 = @intCast(i);
                const proj = &app.side.projects[p_idx];
                const label = if (proj.name.len > 0)
                    proj.name.get()
                else if (p_idx == 0 and app.project_name().len > 0)
                    app.project_name()
                else
                    continue;
                const branch = proj.branch.get();
                const cwd = if (proj.cwd.len > 0) proj.cwd.get() else app.project_root();
                const score = best_score_3(label, branch, cwd, needle) orelse continue;
                var item: Item = .{
                    .kind = .project,
                    .target = .{ .project = p_idx },
                    .label = label,
                    .score = score,
                    .order = order,
                };
                var detail_buf: [DETAIL_BYTES_MAX]u8 = undefined;
                const detail_str = if (branch.len > 0 and cwd.len > 0)
                    std.mem.print(&detail_buf, "{s} · {s}", .{ branch, cwd }) catch cwd
                else if (cwd.len > 0)
                    cwd
                else
                    branch;
                item.set_detail(detail_str);
                if (cwd.len > 0 and std.mem.eql(u8, cwd, app.project_root())) {
                    item.set_status("Current", .accent);
                }
                out[count] = item;
                count += 1;
                order += 1;
            }

            // Active Git worktrees from `x-ymir/worktree/list`.
            for (app.start_worktree.worktree_items(), 0..) |*wt, idx| {
                if (count >= ITEMS_MAX) break;
                const label = if (wt.branch().len > 0)
                    wt.branch()
                else if (wt.detached)
                    "detached"
                else
                    std.fs.path.basename(wt.path());
                const score = best_score_2(label, wt.path(), needle) orelse continue;
                var item: Item = .{
                    .kind = .worktree,
                    .target = .{ .worktree = @intCast(idx) },
                    .label = label,
                    .score = score,
                    .order = order,
                };
                item.set_detail(wt.path());
                if (wt.dirty) {
                    item.set_status("dirty", .danger);
                } else if (wt.ahead > 0 or wt.behind > 0) {
                    var st_buf: [BADGE_BYTES_MAX]u8 = undefined;
                    const st = std.mem.print(
                        &st_buf,
                        "↑{d} ↓{d}",
                        .{ wt.ahead, wt.behind },
                    ) catch "";
                    item.set_status(st, .muted);
                }
                out[count] = item;
                count += 1;
                order += 1;
            }

            // "+ Open folder…" entry.
            if (count < ITEMS_MAX) {
                const open_label = "+ Open folder…";
                if (best_score_2(open_label, "open folder project directory", needle)) |score| {
                    var item: Item = .{
                        .kind = .open_folder,
                        .target = .open_folder,
                        .label = open_label,
                        .score = score - 5,
                        .order = order,
                    };
                    item.set_detail("Open a workspace directory");
                    out[count] = item;
                    count += 1;
                    order += 1;
                }
            }
        }

        const file_total = files_count(app);
        if (want_files and file_total > 0) {
            const cap = if (parsed.category == .all and needle.len == 0)
                FILE_ALL_UNFILTERED_MAX
            else
                ITEMS_MAX;
            var added: usize = 0;
            for (0..file_total) |i| {
                if (count >= ITEMS_MAX or added >= cap) break;
                const idx: u32 = @intCast(i);
                const full = file_path(app, idx);
                const base = std.fs.path.basenamePosix(full);
                const score = best_score_2(base, full, needle) orelse continue;
                var item: Item = .{
                    .kind = .file,
                    .target = .{ .file = idx },
                    .label = base,
                    .score = score,
                    .order = order,
                };
                if (std.fs.path.dirnamePosix(full)) |dir| {
                    item.set_detail(dir);
                }
                out[count] = item;
                count += 1;
                added += 1;
                order += 1;
            }
        }

        if (want_commands) {
            const cmd_rows = app.palette.command_action_rows(&app.status, needle, cmd_rows_buf);
            cmd_slice_out.* = cmd_rows;
            const cap = if (parsed.category == .all and needle.len == 0)
                CMD_ALL_UNFILTERED_MAX
            else
                cmd_rows.len;
            for (cmd_rows[0..@min(cmd_rows.len, cap)], 0..) |row, idx| {
                if (count >= ITEMS_MAX) break;
                var item: Item = .{
                    .kind = .command,
                    .target = .{ .command = idx },
                    .label = row.label,
                    .score = row.score,
                    .order = order,
                };
                if (row.detail.len > 0) item.set_detail(row.detail);
                if (row.shortcut.len > 0) item.set_status(row.shortcut, .faint);
                out[count] = item;
                count += 1;
                order += 1;
            }
        }

        if (needle.len > 0 and count > 1) {
            std.sort.pdq(Item, out[0..count], {}, item_greater);
        }
        return out[0..count];
    }

    /// Consumes navigation keys (`Esc`, `Up`, `Down`, `Tab`/`Shift+Tab`) and outside clicks.
    pub fn handle_keys(switcher: *QuickSwitcher, app: *const App, ctx: *Context) void {
        if (!switcher.shown) return;
        const card = if (switcher.card_id != .none)
            ctx.box_of(switcher.card_id)
        else if (ctx.find_tag("quick_switcher")) |id|
            ctx.box_of(id)
        else
            null;
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    if (key.action != .press) continue;
                    switch (key.code) {
                        .escape => {
                            ctx.handle(event, @src());
                            switcher.close();
                            ctx.focus = .none;
                            ctx.refresh(@src());
                            return;
                        },
                        .up, .down => {
                            ctx.handle(event, @src());
                            var items_buf: [ITEMS_MAX]Item = undefined;
                            var cmd_buf: [palette_file.ROWS_MAX]palette_file.Row = undefined;
                            var cmd_slice: []const palette_file.Row = &.{};
                            const items = switcher.collect(app, &items_buf, &cmd_buf, &cmd_slice);
                            if (items.len == 0) continue;
                            const n: u32 = @intCast(items.len);
                            switcher.cursor = if (key.code == .up)
                                if (switcher.cursor == 0) n - 1 else switcher.cursor - 1
                            else
                                (switcher.cursor + 1) % n;
                            switcher.reveal = true;
                            ctx.refresh(@src());
                        },
                        .tab => {
                            ctx.handle(event, @src());
                            switcher.category = if (key.mods.shift)
                                switcher.category.prev()
                            else
                                switcher.category.next();
                            switcher.cursor = 0;
                            switcher.reveal = true;
                            if (switcher.category == .files) switcher.files_requested = true;
                            ctx.refresh(@src());
                        },
                        else => {
                            if (shortcuts.find(key, .empty) == .quick_open) {
                                ctx.handle(event, @src());
                                switcher.close();
                                ctx.focus = .none;
                                ctx.refresh(@src());
                                return;
                            }
                        },
                    }
                },
                .mouse => |mouse| if (mouse.action == .press) {
                    if (card) |bounds| if (!bounds.contains(mouse.position)) {
                        ctx.handle(event, @src());
                        switcher.close();
                        ctx.focus = .none;
                        ctx.refresh(@src());
                        return;
                    };
                },
                else => {},
            }
        }
    }

    /// Draws the floating Quick Switcher modal and returns any confirmed action.
    pub fn draw(switcher: *QuickSwitcher, app: *const App, ctx: *Context) Error!Action {
        const scale = ctx.metrics.control_height(.medium) / 28;
        const row_height = ctx.metrics.control_height(.medium);
        const row_step = row_height + ctx.metrics.gap(.xs);
        const header_h = ctx.text_size(.ui, " ").height + HEADER_PAD * scale;
        const tabs_h = ctx.metrics.control_height(.compact) + 2 * ctx.metrics.gap(.xs);
        const footer_h = ctx.text_size(.small, " ").height + ctx.metrics.gap(.xs);
        const list_pad = ctx.metrics.gap(.menu_hover_inset);
        const rows_room = ctx.metrics.size.height - 2 * MODAL_MARGIN * scale - header_h - tabs_h -
            footer_h - 2 * list_pad;
        // The list keeps its height for every result count: the dialog is centered, so a list
        // that shrinks would move the search field.
        const rows_fit: usize = @intFromFloat(std.math.clamp(
            @floor(rows_room / row_step),
            1,
            @as(f32, RESULTS_SHOWN_MAX),
        ));
        const width = @max(
            MODAL_MIN_WIDTH * scale,
            @min(MODAL_WIDTH * scale, ctx.metrics.size.width - MODAL_MARGIN * scale),
        );
        const modal = titan.Dialog.new()
            .tag("quick_switcher")
            .close_on_outside_press(true)
            .width(width)
            .padding(.none);
        const modal_res = try modal.begin(ctx, @src(), &switcher.shown);
        const card_id = modal_res.card orelse {
            switcher.close();
            ctx.focus = .none;
            return .none;
        };
        switcher.card_id = card_id;
        defer modal.end(ctx);

        // Top search bar.
        var bar_tree = elements.open(ctx);
        const bar = try bar_tree.begin_free(ctx, div().at(@src()).tag("qs_search_bar").w(.grow)
            .h(.{ .fixed = header_h }).pl(.xl).pr(.md).items_center().gap(.md)
            .border_sides(.{ .left = false, .right = false, .top = false }));
        var text_buf: titan.TextField.TextBuffer = .{
            .bytes = &switcher.query_bytes,
            .len = switcher.query_len,
            .caret_to = if (switcher.focus_input) switcher.query_len else null,
        };
        const input = try titan.TextField.new(.none).value(&text_buf)
            .tag("qs_filter")
            .label("Quick switcher")
            .placeholder("Jump to session, project, worktree, file, or >command…")
            .placeholder_focused(true)
            .focus(if (switcher.focus_input) true else null)
            .embedded(true)
            .enter(.submit)
            .show(ctx, @src());
        const close_clicked = try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "qs_close",
            .accessible_label = "Close quick switcher",
            .tab_index = 1,
        });
        bar.end(ctx);
        switcher.focus_input = false;
        if (close_clicked) {
            switcher.close();
            ctx.focus = .none;
            ctx.refresh(@src());
            return .none;
        }
        switcher.query_len = text_buf.len;
        if (input.changed) {
            switcher.cursor = 0;
            switcher.reveal = true;
            const parsed_now = switcher.effective_query();
            if ((parsed_now.category == .files or parsed_now.category == .all) and
                files_count(app) == 0 and app.current() != null)
            {
                switcher.files_requested = true;
            }
        }

        // Category tab bar.
        const parsed = switcher.effective_query();
        var tabs_tree = elements.open(ctx);
        const tabs_row = try tabs_tree.begin_free(ctx, div().at(@src()).tag("qs_tabs").w(.grow)
            .px(.md).py(.xs).gap(.xs).items_center().border(.thin).border_color(.border_variant)
            .overlay_border().border_sides(.{ .left = false, .right = false, .top = false }));
        for (std.enums.values(Category)) |cat| {
            const active = parsed.category == cat;
            if (try titan.Button.draw(ctx, @src(), cat.label(), .{
                .key = .{ .number = @backingInt(cat) },
                .tag = cat.tag(),
                .variant = .subtle,
                .size = .compact,
                .on = active,
            })) {
                switcher.category = cat;
                switcher.cursor = 0;
                switcher.reveal = true;
                if (cat == .files) switcher.files_requested = true;
                ctx.refresh(@src());
            }
        }
        tabs_row.end(ctx);

        // Collect ranked items.
        var items_buf: [ITEMS_MAX]Item = undefined;
        var cmd_buf: [palette_file.ROWS_MAX]palette_file.Row = undefined;
        var cmd_slice: []const palette_file.Row = &.{};
        const items = switcher.collect(app, &items_buf, &cmd_buf, &cmd_slice);

        var picked_index: ?usize = null;
        var list_tree = elements.open(ctx);
        defer list_tree.close();
        var list_col = try list_tree.begin(ctx, div().at(@src()).tag("qs_results").flex_col()
            .w(.grow).p(.menu_hover_inset).gap(.xs));
        defer list_col.end(ctx);
        const rows_h = @as(f32, @floatFromInt(rows_fit)) * row_step - ctx.metrics.gap(.xs);
        var rows = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("qs_rows")
            .flex_col().w(.grow).h(.{ .fixed = rows_h }).gap(.xs));

        if (items.len == 0) {
            const empty = if (parsed.category == .files and app.current() == null)
                kit.EmptyState.new("Open a session to search workspace files")
            else if (parsed.category == .files and files_count(app) == 0)
                kit.EmptyState.new("Loading workspace files…")
            else
                kit.EmptyState.new("No matches")
                    .description("Type fewer letters, or > to search the commands.");
            _ = try empty.show(ctx, @src());
        } else {
            const shown_n = @min(items.len, rows_fit);
            const cur: usize = switcher.cursor;
            const win_start: usize = if (cur >= shown_n) cur + 1 - shown_n else 0;
            const win_end: usize = @min(items.len, win_start + shown_n);
            switcher.reveal = false;

            // One badge column and one trailing edge for every row (D3).
            const badge_pad = 2 * ctx.metrics.gap(.text_pad);
            var badge_w: f32 = 0;
            for (std.enums.values(ItemKind)) |kind| {
                badge_w = @max(badge_w, ctx.text_size(.small, kind.badge()).width + badge_pad);
            }
            const gap = ctx.metrics.gap(.sm);
            const text_room = width - 2 * list_pad - 2 * gap - badge_w - 4 * gap;

            for (win_start..win_end) |idx| {
                const item = &items[idx];
                const id = try ctx.make_id(@src(), .{ .number = idx });
                const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
                if (hit.hovered) switcher.cursor = @intCast(idx);
                if (hit.clicked) picked_index = idx;
                const selected = idx == switcher.cursor;
                var row_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
                const row_tag = std.mem.print(&row_tag_buf, "qs_row_{d}", .{idx}) catch "qs_row";
                const status = item.status_text();
                const room = @max(0, text_room - ctx.text_size(.small, status).width);
                var label_buf: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
                var detail_buf: [sidebar.TEXT_BYTES_MAX]u8 = undefined;
                const label = sidebar.fit_text(ctx, .ui, item.label, room, &label_buf);
                const detail_room = room - ctx.text_size(.ui, label).width;
                const detail = if (detail_room > badge_w)
                    sidebar.fit_text(ctx, .small, item.detail(), detail_room, &detail_buf)
                else
                    "";
                try rows.lower(ctx, div().with_id(id).hit(hit).tag(row_tag).semantic(.button)
                    .w(.grow).h(.{ .fixed = row_height }).px(.sm).gap(.sm).items_center()
                    .bg(if (selected) .selection else if (hit.hovered) .hover else .none)
                    .rounded(.card)
                    .child(div().w(.{ .fixed = badge_w }).justify_center().py(.xs)
                        .bg(.raised).rounded(.card)
                        .child(elements.text(item.kind.badge()).text_role(.small)
                        .text_color(item.kind.color()).whitespace_nowrap()))
                    .child(elements.text(label).text_role(.ui)
                        .text_color(if (selected) .strong else .text).whitespace_nowrap())
                    .child(if (detail.len > 0)
                        elements.text(detail).text_role(.small).text_color(.muted)
                            .whitespace_nowrap()
                    else
                        .none)
                    .child(div().flex_1())
                    .child(if (status.len > 0)
                    elements.text(status).text_role(.small)
                        .text_color(item.status_color).whitespace_nowrap()
                else
                    .none));
                if (hit.hovered and (label.len < item.label.len or
                    detail.len < item.detail().len))
                {
                    var tip_buf: [2 * DETAIL_BYTES_MAX + sidebar.TEXT_BYTES_MAX]u8 = undefined;
                    const tip = std.mem.print(&tip_buf, "{s}\n{s}", .{
                        item.label,
                        item.detail(),
                    }) catch item.label;
                    try titan.Tooltip.new(id).text(tip).show(ctx);
                }
            }
        }

        rows.end(ctx);

        // Footer hint row.
        const hint = "↑↓ navigate · ↵ open · Tab category · > commands · Esc close";
        try list_col.lower(ctx, div().w(.grow).px(.md).pt(.xs).flex_row().items_center()
            .child(elements.text(hint).text_role(.small).text_color(.faint).whitespace_nowrap()));

        const chosen_idx = picked_index orelse if (input.submitted and items.len > 0)
            @as(usize, switcher.cursor)
        else
            return .none;

        const chosen = items[chosen_idx];
        switcher.close();
        ctx.focus = .none;
        ctx.refresh(@src());
        return switch (chosen.target) {
            .session => |s_idx| .{ .open_session = s_idx },
            .project => |p_idx| .{ .focus_project = p_idx },
            .open_folder => .open_folder,
            .worktree => |wt_idx| .{ .open_worktree = wt_idx },
            .file => |f_idx| .{ .open_file = file_path(app, f_idx) },
            .command => |c_idx| .{ .palette_row = cmd_slice[c_idx] },
        };
    }
};

fn files_count(app: *const App) u32 {
    return switch (app.files.result) {
        .ready => |n| n,
        else => 0,
    };
}

fn file_path(app: *const App, index: u32) []const u8 {
    return app.files.bytes[app.files.ends[index]..app.files.ends[index + 1]];
}
fn best_score_2(a: []const u8, b: []const u8, needle: []const u8) ?i32 {
    if (needle.len == 0) return 0;
    var runs: [palette_file.FILTER_BYTES_MAX]palette_file.Span = undefined;
    const sa = if (palette_file.fuzzy_match(a, needle, &runs)) |hit|
        palette_file.match_score(a, hit) + 16
    else
        null;
    const sb = if (palette_file.fuzzy_match(b, needle, &runs)) |hit|
        palette_file.match_score(b, hit)
    else
        null;
    if (sa == null and sb == null) return null;
    const missing = std.math.minInt(i32);
    return @max(sa orelse missing, sb orelse missing);
}
fn best_score_3(a: []const u8, b: []const u8, c: []const u8, needle: []const u8) ?i32 {
    if (needle.len == 0) return 0;
    const s2 = best_score_2(a, b, needle);
    var runs: [palette_file.FILTER_BYTES_MAX]palette_file.Span = undefined;
    const sc = if (c.len > 0) blk: {
        break :blk if (palette_file.fuzzy_match(c, needle, &runs)) |hit|
            palette_file.match_score(c, hit)
        else
            null;
    } else null;
    if (s2 == null and sc == null) return null;
    const missing = std.math.minInt(i32);
    return @max(s2 orelse missing, sc orelse missing);
}

fn item_greater(_: void, lhs: Item, rhs: Item) bool {
    if (lhs.score != rhs.score) return lhs.score > rhs.score;
    return lhs.order < rhs.order;
}

fn session_row_status(app: *const App, index: u32) sidebar.RowStatus {
    const entry = app.sessions.items[index];
    if (entry.failed) return .failed;
    if (entry.waiting_len > 0) return .waiting;
    return switch (entry.status) {
        .running => .running,
        .idle => if (entry.unread) .unread else .idle,
        else => .idle,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "quick switcher: parse_query supports prefix shortcuts and preserves tab fallback" {
    const testing = std.testing;
    const p1 = parse_query(">theme", .all);
    try testing.expectEqual(Category.commands, p1.category);
    try testing.expectEqualStrings("theme", p1.needle);
    try testing.expect(p1.forced);

    const p2 = parse_query("@parser", .all);
    try testing.expectEqual(Category.sessions, p2.category);
    try testing.expectEqualStrings("parser", p2.needle);

    const p3 = parse_query("/ymir", .all);
    try testing.expectEqual(Category.projects, p3.category);
    try testing.expectEqualStrings("ymir", p3.needle);

    const p4 = parse_query(":diff_view", .all);
    try testing.expectEqual(Category.files, p4.category);
    try testing.expectEqualStrings("diff_view", p4.needle);

    const p5 = parse_query("plain", .files);
    try testing.expectEqual(Category.files, p5.category);
    try testing.expectEqualStrings("plain", p5.needle);
    try testing.expect(!p5.forced);
}

test "quick switcher: fuzzy ranking unifies sessions, projects, worktrees, files, and commands" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var app = App.init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    app.set_project_root("/repo/ymir");
    _ = try sidebar.add_project_group(&app, "/repo/alpha");
    try app.set_sessions(&.{
        .{ .id = "s1", .title = "Fix quick switcher", .status = .running },
        .{ .id = "s2", .title = "Refactor parser", .status = .idle },
    });
    app.start_worktree.set_worktrees(&.{
        .{ .path = "/repo/ymir-wt-qs", .branch = "feat/quick-switcher", .dirty = true },
    });
    app.files.receive(&.{ "ui/app/quick_switcher.zig", "ui/app/diff_view.zig" });

    var qs: QuickSwitcher = .{};
    qs.open(.all);
    qs.set_query("quick");

    var items_buf: [ITEMS_MAX]Item = undefined;
    var cmd_buf: [palette_file.ROWS_MAX]palette_file.Row = undefined;
    var cmd_slice: []const palette_file.Row = &.{};
    const items = qs.collect(&app, &items_buf, &cmd_buf, &cmd_slice);

    var saw_session = false;
    var saw_worktree = false;
    var saw_file = false;
    for (items) |item| {
        switch (item.kind) {
            .session => {
                saw_session = true;
                try testing.expectEqualStrings("Running", item.status_text());
            },
            .worktree => {
                saw_worktree = true;
                try testing.expectEqualStrings("dirty", item.status_text());
            },
            .file => saw_file = true,
            else => {},
        }
    }
    try testing.expect(saw_session);
    try testing.expect(saw_worktree);
    try testing.expect(saw_file);

    // Prefix `>` restricts to commands only.
    qs.set_query(">settings");
    const cmd_items = qs.collect(&app, &items_buf, &cmd_buf, &cmd_slice);
    try testing.expect(cmd_items.len > 0);
    for (cmd_items) |item| try testing.expectEqual(ItemKind.command, item.kind);
}

test "quick switcher: headless keyboard navigation, Tab category cycle, Enter selection, and Esc" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const Testing = titan.testing.Testing;

    var app = App.init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    app.set_project_root("/repo/ymir");
    try app.set_sessions(&.{
        .{ .id = "s1", .title = "Alpha session", .status = .idle },
        .{ .id = "s2", .title = "Beta session", .status = .idle },
    });
    app.files.receive(&.{"src/main.zig"});

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // Cmd+P / Ctrl+P opens the Quick Switcher without breaking Cmd+K palette.
    const cmd_mod: titan.event.Modifiers = if (builtin.os.tag == .macos)
        .{ .super = true }
    else
        .{ .ctrl = true };
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'p', .mods = cmd_mod } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.quick_switcher.shown);
    try testing.expect(ctx.find_tag("quick_switcher") != null);

    // Tab switches category from All -> Sessions.
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Category.sessions, app.quick_switcher.category);

    // Down moves cursor to second session, Enter opens it and closes Quick Switcher.
    try t.press_key(.down, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(u32, 1), app.quick_switcher.cursor);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.quick_switcher.shown);
    try testing.expectEqual(@import("../../app.zig").Intent{ .open = 1 }, app.take_intent());

    // Re-open and verify Esc closes cleanly.
    try t.push(.{ .key = .{ .code = .codepoint, .codepoint = 'p', .mods = cmd_mod } });
    _ = try t.settle(ctx, &app);
    try testing.expect(app.quick_switcher.shown);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.quick_switcher.shown);
}
