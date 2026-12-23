//! Only live controls replace saved fields. A session roster always comes from the wire.
const std = @import("std");
const screens = @import("ymir_app");
const saved = @import("state.zig");
const draft_images = @import("draft_images.zig");
const Db = @import("state_db").Db;
const App = screens.App;
const State = saved.State;
const Allocator = std.mem.Allocator;

fn valid_id(bytes: []const u8) bool {
    return bytes.len != 0 and bytes.len <= screens.app.SESSION_ID_BYTES_MAX;
}

/// Call once on a new App. The App owns its copy; no parsed JSON escapes.
pub fn restore(app: *App, state: *const State, project_root: []const u8) Allocator.Error!void {
    try restore_with_images(app, state, project_root, null);
}

pub fn restore_with_images(
    app: *App,
    state: *const State,
    project_root: []const u8,
    db: ?Db,
) Allocator.Error!void {
    std.debug.assert(app.current() == null and app.views.items.len == 0);
    const entries = state.view_states;
    for (entries[entries.len -| App.SESSION_PANEL_KEEPS_MAX..]) |entry| {
        if (!valid_id(entry.id.bytes)) continue;
        const keep = app.panel_keep_entry(entry.id.bytes) orelse return error.OutOfMemory;
        if (entry.terminal) |id| keep.terminal = app.terminals.restore_tab(id);
        keep.right_item = entry.right_item;
        keep.surface = entry.surface;
        if (entry.file.len <= keep.file.bytes.len) {
            @memcpy(keep.file.bytes[0..entry.file.len], entry.file);
            keep.file.len = @intCast(entry.file.len);
            keep.file.shown = entry.file_shown;
        }
        if (entry.open_files.len <= keep.diff.open_mask.len) {
            keep.diff.seen = true;
            keep.diff.pick = entry.pick;
            keep.diff.turn = entry.turn;
            keep.diff.split = entry.diff_split;
            keep.diff.wrap = entry.diff_wrap;
            keep.diff.whitespace = entry.diff_whitespace;
            keep.diff.hide_tests = entry.diff_hide_tests;
            keep.diff.tree = entry.diff_tree;
            keep.diff.first = entry.first;
            keep.diff.picked_file = entry.picked;
            keep.diff.open_count = @intCast(entry.open_files.len);
            @memcpy(keep.diff.open_mask[0..entry.open_files.len], entry.open_files);
        }
        if (entry.diff_query.len <= keep.diff.query.len) {
            keep.diff.query_len = @intCast(entry.diff_query.len);
            keep.diff.finding = entry.diff_finding;
            @memcpy(keep.diff.query[0..entry.diff_query.len], entry.diff_query);
        }
        keep.choices.last_first = entry.top;
        keep.choices.away = entry.away;
        keep.choices.rows_seen = entry.rows_seen;
        keep.choices.cursor = if (entry.cursor) |row|
            if (row < @TypeOf(keep.choices.open).bit_length) row else null
        else
            null;
        keep.choices.cursor_pointed = entry.pointed;
        keep.choices.shift = @min(entry.shift, screens.timeline_view.LINE_BYTES_MAX);
        const c = &keep.choices;
        for (entry.cards) |card| try c.card_folds.put(app.gpa, @bitCast(card.key), card.opened);
        for (entry.notices) |notice| try c.notice_open.put(app.gpa, notice.row, notice.parts);
        for (entry.users_open) |row| try c.user_folds.set_open(app.gpa, row, true);
        for (entry.user_steps) |row| try c.user_folds.user_more_set(app.gpa, row.row, row.steps);
        for (entry.blocks_wrap) |block| try c.fence_wrap.put(app.gpa, .{
            .row = block.row,
            .start = block.start,
        }, block.wrap);
        for (entry.blocks_x) |block| try c.code_scrolls.put(app.gpa, .{
            .row = block.row,
            .start = block.start,
        }, .{ .scroll = .{ .offset = @max(0, block.offset) } });
        for (entry.outputs_back) |row| try c.output_scrolls.put(app.gpa, row.row, .{
            .back = row.back,
        });
        if (entry.query.len <= keep.choices.query.len) {
            keep.choices.len = @intCast(entry.query.len);
            keep.choices.shown = entry.finding;
            @memcpy(keep.choices.query[0..entry.query.len], entry.query);
        }
        inline for (@typeInfo(saved.Folds).@"struct".field_names) |field| {
            const bits = &@field(keep.choices, field);
            for (@field(entry.folds, field)) |index| {
                if (index < @TypeOf(bits.*).bit_length) bits.set(index);
            }
        }
    }
    app.contrast = state.settings.contrast;
    app.shadows = state.settings.shadows;
    app.reduce_motion = state.settings.reduce_motion;
    app.client_settings.mic_engine = switch (state.settings.mic_engine) {
        .sherpa => .sherpa,
        .apple_speech => .apple_speech,
    };
    app.client_settings.start_at = switch (state.settings.start_at) {
        .launch => .cwd,
        .git_root => .git_root,
    };
    app.client_settings.mic_model = std.meta.stringToEnum(
        screens.SettingsPages.Model,
        state.settings.mic_model.bytes,
    ) orelse .@"parakeet-v3";
    app.client_settings.mic_language = std.meta.stringToEnum(
        screens.SettingsPages.Language,
        state.settings.mic_language.bytes,
    ) orelse .auto;
    app.client_settings.mic_enabled = state.settings.mic_enabled;
    app.client_settings.mic_device = @fromBackingInt(state.settings.mic_device);
    app.client_settings.notify = switch (state.settings.notify) {
        .off => .off,
        .flash => .flash,
        .system => .system,
    };
    app.client_settings.ask = switch (state.settings.ask) {
        .off => .off,
        .on => .on,
        .prefer => .prefer,
    };
    app.client_settings.chat_width = switch (state.layout.chat_width) {
        .comfortable => .comfortable,
        .wide => .wide,
        .full => .full,
    };
    app.client_settings.rail_hidden = state.layout.rail_hidden;
    app.client_settings.settings_w = state.layout.settings_w;
    app.client_settings.settings_h = state.layout.settings_h;
    app.client_settings.ui_scale = state.settings.ui_scale;
    app.client_settings.images_folded = state.settings.images_folded;
    app.client_settings.images_full_resolution = state.settings.images_full_resolution;
    app.client_settings.wrap_lines = state.settings.wrap_lines;
    app.client_settings.tabs_wheel_reverse = state.settings.tabs_wheel_reverse;
    app.client_settings.subagent_bar_bottom = state.settings.subagent_bar_bottom;
    app.subagent_bar_bottom = state.settings.subagent_bar_bottom;
    app.client_settings.send = switch (state.settings.send) {
        .enter => .enter,
        .cmd_enter => .cmd_enter,
    };
    app.client_settings.word_edit_mode = switch (state.settings.word_edit_mode) {
        .granular => .granular,
        .default => .default,
    };
    for (state.settings.triggers, 0..) |trig, idx| {
        const cp: u21 = if (trig.symbol >= 0 and trig.symbol <= 0x10FFFF)
            @intCast(trig.symbol)
        else
            screens.state.TRIGGERS_DEFAULT[idx].symbol;
        app.client_settings.triggers[idx] = .{
            .symbol = cp,
            .action = switch (trig.action) {
                .off => .off,
                .files => .files,
                .commands => .commands,
                .skills => .skills,
                .bash => .bash,
            },
        };
    }
    app.client_settings.full_access_quiet = state.settings.full_access_quiet;
    app.client_settings.full_access_highlight_s = state.settings.full_access_highlight_s;
    app.client_settings.projects_last = state.settings.projects_last;
    app.client_settings.no_tree_sitter = state.settings.no_tree_sitter;
    app.client_settings.grammars_auto = state.settings.grammars_auto;
    app.client_settings.vsync_off = state.settings.vsync_off;
    app.client_settings.update_check = state.settings.update_check;
    app.client_settings.reopen_default = state.settings.reopen_default;
    try screens.state.set_font_name(
        app.gpa,
        &app.ui_state.settings.last_model,
        state.settings.last_model.bytes,
    );
    app.client_settings.set_update_url(state.settings.update_url);
    for (state.hidden_projects) |proj| {
        if (proj.bytes.len > 0) try screens.state.add_pin(app.gpa, &app.hidden_projects, proj.bytes);
    }
    for (state.hidden_status) |item| {
        if (item.bytes.len > 0) try screens.state.add_pin(app.gpa, &app.hidden_status, item.bytes);
    }
    for (state.pinned_sessions) |id| {
        try screens.state.add_pin(app.gpa, &app.ui_state.pinned_sessions, id.bytes);
    }
    for (state.projects) |proj| {
        if (proj.bytes.len == 0) continue;
        try screens.state.add_pin(app.gpa, &app.ui_state.projects, proj.bytes);
    }
    // The launch folder joins the sidebar's projects (src/gui/main.odin:359).
    try screens.state.seed_projects(app.gpa, &app.ui_state, project_root);
    for (state.auto_skills) |sk| {
        if (sk.bytes.len > 0) try screens.state.add_pin(app.gpa, &app.auto_skills, sk.bytes);
    }
    for (state.auto_skills_project.entries) |entry| {
        if (entry.key.bytes.len == 0) continue;
        var list: screens.state.StringList = .empty;
        errdefer screens.state.free_list(app.gpa, &list);
        for (entry.value) |sk| {
            if (sk.bytes.len > 0) try screens.state.add_pin(app.gpa, &list, sk.bytes);
        }
        const key = try app.gpa.dupe(u8, entry.key.bytes);
        errdefer app.gpa.free(key);
        try app.auto_skills_project.put(app.gpa, key, list);
    }
    app.status_format.restore(state.settings.status_format);
    app.fonts.set_family(.ui, state.settings.font_ui);
    app.fonts.set_family(.code, state.settings.font_code);
    app.ui_font = state.settings.ui_font;
    app.code_font = state.settings.code_font;
    app.subagents_max = state.settings.subagents_max;
    app.subagents_max_session = state.settings.subagents_max_session;
    app.subagents_extra = state.settings.subagents_extra;
    app.subagent_quota_confirm = state.settings.subagent_quota_confirm;
    app.subagents_cleanup_s = state.settings.subagents_cleanup_s;
    app.quit_subagents = switch (state.settings.quit_subagents) {
        .ask => .ask,
        .stop => .stop,
        .keep => .keep,
    };
    app.prewalk = state.settings.prewalk;
    app.status.full_access_quiet = state.settings.full_access_quiet;
    app.status.full_access_highlight_s = state.settings.full_access_highlight_s;
    for (state.session_names.entries) |entry| {
        if (valid_id(entry.key.bytes) and entry.value.len > 0) {
            app.set_session_name(entry.key.bytes, entry.value);
        }
    }
    {
        var skill_names: [screens.app.AUTO_SKILLS_MAX][]const u8 = undefined;
        var skill_count: usize = 0;
        for (state.auto_skills) |sk| {
            if (skill_count >= skill_names.len) break;
            skill_names[skill_count] = sk.bytes;
            skill_count += 1;
        }
        for (state.auto_skills_project.entries) |entry| {
            if (!std.mem.eql(u8, entry.key.bytes, project_root)) continue;
            for (entry.value) |sk| {
                if (skill_count >= skill_names.len) break;
                skill_names[skill_count] = sk.bytes;
                skill_count += 1;
            }
        }
        app.set_auto_skills(skill_names[0..skill_count]);
    }
    const Selection = @TypeOf(app.window_themes.selected.get(.interface));
    if (Selection.parse(state.settings.theme_ui.bytes)) |choice| {
        app.window_themes.select(.interface, choice);
    }
    if (Selection.parse(state.settings.theme_code.bytes)) |choice| {
        app.window_themes.select(.code, choice);
    }
    inline for (@typeInfo(@TypeOf(app.spacing)).@"struct".field_names) |name| {
        @field(app.spacing, name) = @field(state.settings.spacing, name);
    }
    app.panels.sidebar_w = state.layout.sidebar_w;
    app.panels.right_w = state.layout.right_w;
    app.panels.hidden.set(.left, state.layout.sidebar_hidden);
    app.panels.hidden.set(.right, state.layout.right_hidden);
    for (state.open_sessions) |id| {
        if (app.views.items.len == screens.app.VIEWS_MAX) break;
        if (!valid_id(id.bytes) or app.view_index(id.bytes) != null) continue;
        try app.views.append(app.gpa, .{ .session = .of(id.bytes), .visited = true });
    }
    for (state.tab_orders.entries) |entry| {
        if (entry.key.strip != .center_tabs) continue;
        const session = entry.key.session.bytes;
        if (!valid_id(session)) continue;
        const index = app.view_index(session) orelse index: {
            if (app.views.items.len == screens.app.VIEWS_MAX) continue;
            try app.views.append(app.gpa, .{ .session = .of(session) });
            break :index app.views.items.len - 1;
        };
        const order = &app.views.items[index].order;
        for (entry.value) |tab| {
            if (order.items.len == screens.subagent_tabs.SUBAGENTS_MAX) break;
            const id = switch (tab.id) {
                .subagent => |subagent| subagent.bytes,
                .panel => continue,
            };
            if (valid_id(id)) try order.append(app.gpa, .{ .id = .of(id), .pinned = tab.pinned });
        }
    }
    app.new_draft_key = try app.gpa.print("new:{s}", .{project_root});
    var scratch: std.heap.ArenaAllocator = .init(app.gpa);
    defer scratch.deinit();
    // Every draft of the file comes back, also over a limit: only the user discards one.
    var cut = false;
    for (state.drafts) |draft| {
        _ = scratch.reset(.retain_capacity);
        const key = draft.key.bytes;
        if (key.len == 0) continue;
        const restored = if (db) |database|
            draft_images.load(database, scratch.allocator(), app, key) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    std.log.warn("cannot load draft images: {t}", .{err});
                    break :blk null;
                },
            }
        else
            null;
        const value = restored orelse
            screens.markdown.clip_utf8(draft.text, screens.composer.TEXT_BYTES_MAX);
        const caret: u32 = if (restored != null) @intCast(value.len) else @intCast(@max(0, draft.caret));
        cut = cut or (restored == null and value.len < draft.text.len);
        app.composer.wall_ms = draft.at;
        try app.composer.put_draft(app.gpa, draft.key.bytes, value, caret);
    }
    if (cut) app.composer.set_notice(.failure, "A saved draft was longer than {d} KiB: its end " ++
        "was cut.", .{screens.composer.TEXT_BYTES_MAX / 1024});
    app.composer.arrive(app.gpa, app.new_draft_key);
    if (state.dock) |d| app.ui_state.docks = d.docks;
}

/// Replace only the fields the App owns. Allocate in the save arena, leaving the
/// original State unchanged on failure. Unrelated maps and settings keep their owner.
pub fn capture(
    arena: Allocator,
    state: *State,
    app: *const App,
    project_root: []const u8,
    now_ms: i64,
) Allocator.Error!void {
    var next = state.*;
    next.view_states = try capture_views(arena, app);
    if (app.chat_rich_blocks_changed) next.settings.chat_rich_blocks = app.view.chat_rich_blocks;
    next.settings.shadows = app.shadows;
    next.settings.contrast = app.contrast;
    if (app.reduce_motion_changed) next.settings.reduce_motion = app.reduce_motion;
    next.settings.mic_engine = switch (app.client_settings.mic_engine) {
        .sherpa => .sherpa,
        .apple_speech => .apple_speech,
    };
    next.settings.start_at = switch (app.client_settings.start_at) {
        .cwd => .launch,
        .git_root => .git_root,
    };
    next.settings.mic_model.bytes = @tagName(app.client_settings.mic_model);
    next.settings.mic_language.bytes = switch (app.client_settings.mic_language) {
        .auto => "",
        else => |language| @tagName(language),
    };
    next.settings.mic_device = @backingInt(app.client_settings.mic_device);
    next.settings.mic_enabled = app.client_settings.mic_enabled;
    next.settings.notify = switch (app.client_settings.notify) {
        .off => .off,
        .flash => .flash,
        .system => .system,
    };
    next.settings.ask = switch (app.client_settings.ask) {
        .off => .off,
        .on => .on,
        .prefer => .prefer,
    };
    next.layout.chat_width = switch (app.client_settings.chat_width) {
        .comfortable => .comfortable,
        .wide => .wide,
        .full => .full,
    };
    next.layout.rail_hidden = app.client_settings.rail_hidden;
    next.layout.settings_w = app.client_settings.settings_w;
    next.layout.settings_h = app.client_settings.settings_h;
    next.settings.ui_scale = app.client_settings.ui_scale;
    next.settings.images_folded = app.client_settings.images_folded;
    next.settings.images_full_resolution = app.client_settings.images_full_resolution;
    next.settings.wrap_lines = app.client_settings.wrap_lines;
    next.settings.tabs_wheel_reverse = app.client_settings.tabs_wheel_reverse;
    next.settings.subagent_bar_bottom = app.client_settings.subagent_bar_bottom;
    next.settings.send = switch (app.client_settings.send) {
        .enter => .enter,
        .cmd_enter => .cmd_enter,
    };
    next.settings.word_edit_mode = switch (app.client_settings.word_edit_mode) {
        .granular => .granular,
        .default => .default,
    };
    for (app.client_settings.triggers, 0..) |trig, idx| {
        next.settings.triggers[idx] = .{
            .symbol = @intCast(trig.symbol),
            .action = switch (trig.action) {
                .off => .off,
                .files => .files,
                .commands => .commands,
                .skills => .skills,
                .bash => .bash,
            },
        };
    }
    next.settings.full_access_quiet = app.client_settings.full_access_quiet;
    next.settings.full_access_highlight_s = app.client_settings.full_access_highlight_s;
    next.settings.projects_last = app.client_settings.projects_last;
    next.settings.no_tree_sitter = app.client_settings.no_tree_sitter;
    next.settings.grammars_auto = app.client_settings.grammars_auto;
    next.settings.vsync_off = app.client_settings.vsync_off;
    next.settings.update_check = app.client_settings.update_check;
    next.settings.reopen_default = app.client_settings.reopen_default;
    next.settings.last_model = .{
        .bytes = try arena.dupe(u8, app.ui_state.settings.last_model),
    };
    next.settings.update_url = try arena.dupe(u8, app.client_settings.update_url());
    {
        var hp: std.ArrayList(saved.ProjectId) = .empty;
        for (app.hidden_projects.items) |p| {
            try hp.append(arena, .{ .bytes = try arena.dupe(u8, p) });
        }
        next.hidden_projects = hp.items;
    }
    {
        const pins = app.ui_state.pinned_sessions.items;
        const ids = try arena.alloc(saved.SessionId, pins.len);
        for (ids, pins) |*id, pin| id.* = .{ .bytes = try arena.dupe(u8, pin) };
        next.pinned_sessions = ids;
    }
    {
        var projects: std.ArrayList(saved.ProjectId) = .empty;
        for (app.ui_state.projects.items) |p| {
            try projects.append(arena, .{ .bytes = try arena.dupe(u8, p) });
        }
        next.projects = projects.items;
    }
    {
        var hs: std.ArrayList(@import("state_ids.zig").StatusId) = .empty;
        for (app.hidden_status.items) |s| {
            try hs.append(arena, .{ .bytes = try arena.dupe(u8, s) });
        }
        next.hidden_status = hs.items;
    }
    {
        var as: std.ArrayList(@import("state_ids.zig").SkillId) = .empty;
        for (app.auto_skills.items) |s| {
            try as.append(arena, .{ .bytes = try arena.dupe(u8, s) });
        }
        next.auto_skills = as.items;
    }
    {
        const Entry = @TypeOf(next.auto_skills_project).Entry;
        var entries: std.ArrayList(Entry) = .empty;
        var it = app.auto_skills_project.iterator();
        while (it.next()) |kv| {
            const vals = try arena.alloc(@import("state_ids.zig").SkillId, kv.value_ptr.items.len);
            for (kv.value_ptr.items, vals) |s, *dst| {
                dst.* = .{ .bytes = try arena.dupe(u8, s) };
            }
            try entries.append(arena, .{
                .key = .{ .bytes = try arena.dupe(u8, kv.key_ptr.*) },
                .value = vals,
            });
        }
        next.auto_skills_project.entries = entries.items;
    }
    next.settings.status_format = try arena.dupe(u8, app.status_format.value());
    next.settings.font_ui = try arena.dupe(u8, app.fonts.family(.ui));
    next.settings.font_code = try arena.dupe(u8, app.fonts.family(.code));
    next.settings.ui_font = app.ui_font;
    next.settings.code_font = app.code_font;
    next.settings.subagents_max = app.subagents_max;
    next.settings.subagents_max_session = app.subagents_max_session;
    next.settings.subagents_extra = app.subagents_extra;
    next.settings.subagent_quota_confirm = app.subagent_quota_confirm;
    next.settings.subagents_cleanup_s = app.subagents_cleanup_s;
    next.settings.quit_subagents = switch (app.quit_subagents) {
        .ask => .ask,
        .stop => .stop,
        .keep => .keep,
    };
    next.settings.prewalk = app.prewalk;
    var theme_id: [screens.state.THEME_ID_MAX]u8 = undefined;
    const interface = app.window_themes.selected.get(.interface);
    const code = app.window_themes.selected.get(.code);
    next.settings.theme_ui.bytes = try arena.dupe(u8, interface.text(&theme_id));
    next.settings.theme_code.bytes = try arena.dupe(u8, code.text(&theme_id));
    inline for (@typeInfo(@TypeOf(app.spacing)).@"struct".field_names) |name| {
        @field(next.settings.spacing, name) = @field(app.spacing, name);
    }
    next.layout.sidebar_w = app.panels.sidebar_w;
    next.layout.right_w = app.panels.right_w;
    next.layout.sidebar_hidden = app.panels.hidden.get(.left);
    next.layout.right_hidden = app.panels.hidden.get(.right);
    var sessions: std.ArrayList(saved.SessionId) = .empty;
    var orders: std.ArrayList(saved.TabOrders.Entry) = .empty;
    for (state.tab_orders.entries) |entry| {
        if (entry.key.strip == .center_tabs) {
            if (app.view_index(entry.key.session.bytes)) |i| {
                if (app.views.items[i].visited) continue;
            }
        }
        try orders.append(arena, entry);
    }
    const ViewOrder = struct {
        index: usize,
        viewed_ms: u64,

        fn more_recent(_: void, a: @This(), b: @This()) bool {
            if (a.viewed_ms != b.viewed_ms) return a.viewed_ms > b.viewed_ms;
            return a.index < b.index;
        }
    };
    var visited_order: std.ArrayList(ViewOrder) = .empty;
    for (app.views.items, 0..) |*view, i| {
        if (!view.visited) continue;
        try visited_order.append(arena, .{ .index = i, .viewed_ms = view.viewed_ms });
    }
    std.mem.sort(ViewOrder, visited_order.items, {}, ViewOrder.more_recent);
    const reopen_cap = @import("ymir_app").app.session_views.REOPEN_MAX;
    for (visited_order.items) |entry| {
        const i = entry.index;
        const view = &app.views.items[i];
        const session = try arena.dupe(u8, view.session.text());
        if (sessions.items.len < reopen_cap) {
            try sessions.append(arena, .{ .bytes = session });
        }
        const live = i == 0 and app.current() != null and !app.order_pending;
        const count = if (live) app.subagent_tab_count() else view.order.items.len;
        if (count == 0) continue;
        const tabs = try arena.alloc(saved.Tab, count);
        for (tabs, 0..) |*tab, j| {
            const id = if (live)
                app.subagent_tab_id(@intCast(j))
            else
                view.order.items[j].id.text();
            tab.* = .{
                .id = .{ .subagent = .{ .bytes = try arena.dupe(u8, id) } },
                .pinned = if (live)
                    app.subagent_tab_pinned(@intCast(j))
                else
                    view.order.items[j].pinned,
            };
        }
        try orders.append(arena, .{
            .key = .{ .strip = .center_tabs, .session = .{ .bytes = session } },
            .value = tabs,
        });
    }
    next.open_sessions = sessions.items;
    next.tab_orders.entries = orders.items;
    const composer = &app.composer;
    var drafts: std.ArrayList(saved.Draft) = .empty;
    for (composer.drafts.items) |draft| {
        const key = composer.draft_bytes.items[draft.key.start..][0..draft.key.len];
        const value = composer.draft_bytes.items[draft.text.start..][0..draft.text.len];
        const stored = try composer.images.draft_text(arena, .{ .text = value, .caret = draft.caret });
        const left_ms = if (draft.at_ms > 0) draft.at_ms else now_ms;
        try capture_draft(arena, &drafts, state, key, stored, value.len, left_ms);
    }
    const browsing = composer.history_cursor != null;
    const value = if (browsing) composer.draft.items else composer.text();
    const caret = if (browsing) composer.draft_caret else composer.caret_to orelse composer.caret;
    const key = app.current() orelse try arena.print("new:{s}", .{project_root});
    const stored = try composer.images.draft_text(arena, .{ .text = value, .caret = caret });
    try capture_draft(arena, &drafts, state, key, stored, value.len, now_ms);
    next.drafts = drafts.items;
    next.dock = if (screens.state.docks_kept(&app.ui_state.docks))
        .{ .docks = app.ui_state.docks }
    else
        null;
    state.* = next;
}

/// Store only user choices. The active tab has not gone through the leave callback yet.
fn capture_views(arena: Allocator, app: *const App) Allocator.Error![]const saved.ViewState {
    const active = app.diff_view_id();
    const parked = app.session_panel_keeps.items;
    const out = try arena.alloc(saved.ViewState, App.SESSION_PANEL_KEEPS_MAX);
    var count: usize = 0;
    for (0..parked.len + @intFromBool(active != null)) |i| {
        const live = i == parked.len;
        const id = if (live) active.?.text() else parked[i].session.text();
        if (!live) {
            if (active) |shown| if (std.mem.eql(u8, shown.text(), id)) continue;
        }
        if (count == out.len) {
            @memmove(out[0 .. count - 1], out[1..count]);
            count -= 1;
        }
        var diff: screens.diff_view.PanelKeep = .{};
        if (live) {
            if (app.diff_put) |pending| {
                diff = pending.keep;
                diff.split = app.diff.split;
                diff.wrap = app.diff.wrap;
                diff.whitespace = app.diff.whitespace;
                diff.hide_tests = app.diff.hide_tests;
                diff.tree = app.diff.tree;
            } else app.diff.save_keep(&diff, 0, 0);
        } else diff = parked[i].diff;
        const path = if (live)
            app.files.open_path() orelse ""
        else
            parked[i].file.bytes[0..parked[i].file.len];
        var entry: saved.ViewState = .{
            .id = .{ .bytes = try arena.dupe(u8, id) },
            .file = try arena.dupe(u8, path),
            .file_shown = if (live) app.diff.file_shown else parked[i].file.shown,
            .right_item = if (live) app.right_item() else parked[i].right_item,
            .surface = if (live) app.diff.surface else parked[i].surface,
            .diff_query = try arena.dupe(u8, if (live)
                app.diff.find.query[0..app.diff.find.len]
            else
                diff.query[0..diff.query_len]),
            .diff_finding = if (live) app.diff.find.shown else diff.finding,
            .pick = diff.pick,
            .turn = diff.turn,
            .diff_split = diff.split,
            .diff_wrap = diff.wrap,
            .diff_whitespace = diff.whitespace,
            .diff_hide_tests = diff.hide_tests,
            .diff_tree = diff.tree,
            .first = diff.first,
            .picked = diff.picked_file,
            .open_files = try arena.dupe(bool, diff.open_mask[0..diff.open_count]),
        };
        const terminal = if (live) app.terminals.selected else parked[i].terminal;
        if (terminal) |selected| {
            for (app.terminals.slots) |slot| if (slot) |tab| {
                if (tab.id == selected) entry.terminal = @backingInt(selected);
            };
        }
        const view = if (app.active_subagent_tab() == null) &app.view else &app.subagent_view;
        entry.away = if (live) view.away else parked[i].choices.away;
        entry.top = if (live) view.last_first else parked[i].choices.last_first;
        entry.rows_seen = if (live) view.rows_seen else parked[i].choices.rows_seen;
        entry.finding = if (live) view.find.shown else parked[i].choices.shown;
        entry.query = try arena.dupe(u8, if (live)
            view.find.query[0..view.find.len]
        else
            parked[i].choices.query[0..parked[i].choices.len]);
        inline for (@typeInfo(saved.Folds).@"struct".field_names) |field| {
            const bits = if (live) &@field(view, field) else &@field(parked[i].choices, field);
            const rows = try arena.alloc(u16, bits.count());
            var iter = bits.iterator(.{});
            for (rows) |*row| row.* = @intCast(iter.next().?);
            @field(entry.folds, field) = rows;
        }
        entry.cursor = if (live) view.cursor else parked[i].choices.cursor;
        entry.pointed = if (live) view.cursor_pointed else parked[i].choices.cursor_pointed;
        entry.shift = if (live) view.shift else parked[i].choices.shift;
        {
            const map = if (live) &view.card_folds else &parked[i].choices.card_folds;
            const rows = try arena.alloc(@TypeOf(entry.cards[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = .{ .key = @bitCast(pair.key_ptr.*), .opened = pair.value_ptr.* };
            }
            entry.cards = rows;
        }
        {
            const map = if (live) &view.notice_open else &parked[i].choices.notice_open;
            const rows = try arena.alloc(@TypeOf(entry.notices[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = .{ .row = pair.key_ptr.*, .parts = pair.value_ptr.* };
            }
            entry.notices = rows;
        }
        {
            const map = if (live) &view.user_folds.steps else &parked[i].choices.user_folds.steps;
            const rows = try arena.alloc(@TypeOf(entry.user_steps[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = .{ .row = @intCast(pair.key_ptr.*), .steps = pair.value_ptr.* };
            }
            entry.user_steps = rows;
        }
        {
            const map = if (live) &view.user_folds.opened else &parked[i].choices.user_folds.opened;
            const rows = try arena.alloc(@TypeOf(entry.users_open[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = @intCast(pair.key_ptr.*);
            }
            entry.users_open = rows;
        }
        {
            const map = if (live) &view.fence_wrap else &parked[i].choices.fence_wrap;
            const rows = try arena.alloc(@TypeOf(entry.blocks_wrap[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = .{
                    .row = pair.key_ptr.row,
                    .start = pair.key_ptr.start,
                    .wrap = pair.value_ptr.*,
                };
            }
            entry.blocks_wrap = rows;
        }
        {
            const map = if (live) &view.code_scrolls else &parked[i].choices.code_scrolls;
            const rows = try arena.alloc(@TypeOf(entry.blocks_x[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = .{
                    .row = pair.key_ptr.row,
                    .start = pair.key_ptr.start,
                    .offset = pair.value_ptr.scroll.offset,
                };
            }
            entry.blocks_x = rows;
        }
        {
            const map = if (live) &view.output_scrolls else &parked[i].choices.output_scrolls;
            const rows = try arena.alloc(@TypeOf(entry.outputs_back[0]), map.count());
            var it = map.iterator();
            for (rows) |*row| {
                const pair = it.next().?;
                row.* = .{ .row = pair.key_ptr.*, .back = pair.value_ptr.back };
            }
            entry.outputs_back = rows;
        }
        out[count] = entry;
        count += 1;
    }
    return out[0..count];
}

fn capture_draft(
    arena: Allocator,
    drafts: *std.ArrayList(saved.Draft),
    state: *const State,
    key: []const u8,
    stored: @FieldType(screens.composer.Composer, "images").Draft,
    original_len: usize,
    now_ms: i64,
) Allocator.Error!void {
    const value = stored.text;
    if (original_len == value.len and std.mem.trim(u8, value, " \t\r\n").len == 0) return;
    const pos: i32 = @intCast(@min(stored.caret, value.len));
    for (state.drafts) |old| {
        if (!std.mem.eql(u8, old.key.bytes, key)) continue;
        if (old.caret == pos and std.mem.eql(u8, old.text, value)) return drafts.append(arena, old);
        break;
    }
    try drafts.append(arena, .{
        .key = .{ .bytes = try arena.dupe(u8, key) },
        .text = try arena.dupe(u8, value),
        .caret = pos,
        .at = now_ms,
    });
}

test "GUI state: pane widths and hidden choice reach the first frame after reopen" {
    const ymui = @import("ymui");
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var state: State = .{};
    {
        var app: App = .init(gpa);
        defer app.deinit();
        app.panels.sidebar_w = 325;
        app.panels.right_w = 483;
        app.panels.toggle(.right);
        try capture(arena, &state, &app, "/project", 1200);
    }
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var app: App = .init(gpa);
    defer app.deinit();
    try restore(&app, &reopened, "/project");
    try app.set_current("main");
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var frame: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 900 }, 1));
    defer frame.deinit();
    _ = try frame.settle(ctx, &app);
    try std.testing.expectEqual(325, ctx.box_of(ctx.find_tag("sidebar_card").?).?.width);
    try std.testing.expectEqual(null, ctx.find_tag("right_card"));
    app.panels.toggle(.right);
    _ = try frame.settle(ctx, &app);
    try std.testing.expectEqual(483, ctx.box_of(ctx.find_tag("right_card").?).?.width);
}

test "window themes: paint the selected palettes and save their independent choices" {
    const ymui = @import("ymui");
    const testing = std.testing;
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var state: State = .{};
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var frame: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1600, .height = 900 }, 1));
    defer frame.deinit();
    _ = try frame.settle(ctx, &app);
    const default = ymui.themes.theme(.targino);
    try testing.expectEqual(default.rgba(.background), ctx.options.theme.rgba(.background));
    try testing.expectEqual(default.code.get(.string), ctx.options.theme.code.get(.string));

    const Selection = @TypeOf(app.window_themes.selected.get(.interface));
    app.window_themes.select(.interface, .classic);
    _ = try frame.settle(ctx, &app);
    const canvas: ymui.command.Rgba = .{ .r = 6, .g = 7, .b = 6, .a = 255 };
    try testing.expectEqual(canvas, ctx.options.theme.rgba(.background));
    try testing.expectEqual(default.code.get(.string), ctx.options.theme.code.get(.string));
    app.window_themes.select(.code, .classic);
    _ = try frame.settle(ctx, &app);
    const string: ymui.command.Rgba = .{ .r = 152, .g = 200, .b = 121, .a = 255 };
    try testing.expectEqual(string, ctx.options.theme.code.get(.string));
    app.window_themes.select(.interface, Selection.parse("targino").?);
    try capture(arena, &state, &app, "/project", 0);
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var again: App = .init(gpa);
    defer again.deinit();
    try restore(&again, &reopened, "/project");
    _ = try frame.settle(ctx, &again);
    try testing.expectEqual(default.rgba(.background), ctx.options.theme.rgba(.background));
    try testing.expectEqual(string, ctx.options.theme.code.get(.string));
}

test "GUI state: save a rich block choice but not a startup override" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var state: State = .{};
    app.view.chat_rich_blocks = false;
    try capture(arena, &state, &app, "/project", 0);
    try std.testing.expect(state.settings.chat_rich_blocks);
    app.chat_rich_blocks_changed = true;
    try capture(arena, &state, &app, "/project", 0);
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    try std.testing.expect(!reopened.settings.chat_rich_blocks);
}

test "GUI state: Reduce motion stores an explicit choice, including off" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var state: State = .{};
    app.system_reduce_motion = true;
    try capture(arena, &state, &app, "/project", 0);
    const automatic = try saved.decode(arena, try saved.encode(arena, &state));
    try std.testing.expectEqual(null, automatic.settings.reduce_motion);
    for ([_]bool{ true, false }) |enabled| {
        app.reduce_motion = enabled;
        app.reduce_motion_changed = true;
        try capture(arena, &state, &app, "/project", 0);
        const reopened = try saved.decode(arena, try saved.encode(arena, &state));
        var next: App = .init(gpa);
        defer next.deinit();
        try restore(&next, &reopened, "/project");
        try std.testing.expectEqual(@as(?bool, enabled), next.reduce_motion);
    }
}

test "GUI status format: save the edit and restore it on open" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var state: State = .{};
    app.status_format.restore("fee {cost}");
    try capture(arena, &state, &app, "/project", 0);
    app.status_format.restore("");
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    try restore(&app, &reopened, "/project");
    try std.testing.expectEqualStrings("fee {cost}", app.status_format.value());
}

test "GUI spacing: save and restore all Appearance sizes" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    const spacing: @TypeOf(app.spacing) = .{
        .scale = 135,
        .message = 0,
        .footer = 40,
        .reply = 6,
        .run = 9,
        .tool_row = 3,
        .notice = 11,
        .queue = 20,
        .subagent_row = 18,
    };
    app.spacing = spacing;
    app.code_font = 16;
    var state: State = .{};
    try capture(arena, &state, &app, "/project", 0);
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var next: App = .init(gpa);
    defer next.deinit();
    try restore(&next, &reopened, "/project");
    try std.testing.expectEqual(spacing, next.spacing);
    try std.testing.expectEqual(16, next.code_font);
}

test "app GUI state: restore a saved Shadows choice" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var state: State = .{};
    try std.testing.expect(state.settings.shadows);
    app.shadows = false;
    try capture(arena, &state, &app, "/project", 0);
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var next: App = .init(gpa);
    defer next.deinit();
    try restore(&next, &reopened, "/project");
    try std.testing.expect(!next.shadows);
}

// reference: src/state/state_test.odin:69 (pinned sessions survive a save and a load) and
// src/gui/app_state.odin:321 (the pin goes to the saved state).
test "GUI state: pinned sessions survive a reopen" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var state: State = .{};
    {
        var app: App = .init(gpa);
        defer app.deinit();
        _ = try screens.state.toggle_pin(gpa, &app.ui_state.pinned_sessions, "/s/1.jsonl");
        _ = try screens.state.toggle_pin(gpa, &app.ui_state.pinned_sessions, "/s/ção 😀.jsonl");
        try capture(arena, &state, &app, "/project", 0);
    }
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var app: App = .init(gpa);
    defer app.deinit();
    try restore(&app, &reopened, "/project");
    const pins = app.ui_state.pinned_sessions.items;
    try std.testing.expectEqual(2, pins.len);
    try std.testing.expectEqualStrings("/s/1.jsonl", pins[0]);
    try std.testing.expectEqualStrings("/s/ção 😀.jsonl", pins[1]);
}

test "GUI state: MRU, pinned subagent order and drafts survive switches and reopen" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var state: State = .{};
    {
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_current("s_a");
        try app.subagents.update(.{ .session = "w_b", .state = "running" });
        try app.subagents.update(.{ .session = "w_a", .state = "done" });
        app.open_subagent(1);
        app.toggle_subagent_tab_pin(0);
        app.open_subagent(0);
        app.composer.set_text("draft a");
        app.composer.caret = 3;
        try app.set_current("s_b");
        app.composer.set_text("draft b");
        try capture(arena, &state, &app, "/project", 1500);
    }
    try std.testing.expectEqualStrings("s_b", state.open_sessions[0].bytes);
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var app: App = .init(gpa);
    defer app.deinit();
    try restore(&app, &reopened, "/project");
    try std.testing.expectEqual(null, app.current());
    try app.add_session("s_a");
    try app.set_current("s_a");
    try std.testing.expectEqualStrings("draft a", app.composer.text());
    try std.testing.expectEqual(3, app.composer.caret_to.?);
    try app.subagents.update(.{ .session = "w_b", .state = "running" });
    try app.subagents.update(.{ .session = "w_a", .state = "done" });
    app.restore_subagent_order();
    try std.testing.expectEqual(2, app.subagent_tab_count());
    try std.testing.expectEqualStrings("w_a", app.subagent_tab_id(0));
    try std.testing.expect(app.subagent_tab_pinned(0));
    try std.testing.expectEqualStrings("w_b", app.subagent_tab_id(1));
    try std.testing.expect(!app.subagent_tab_pinned(1));
    app.close_subagent_tab(0);
    try app.set_current("s_b");
    try std.testing.expectEqualStrings("draft b", app.composer.text());
    try std.testing.expectEqual(0, app.subagent_tab_count());
    try app.set_current("s_a");
    try app.subagents.update(.{ .session = "w_b", .state = "done" });
    app.restore_subagent_order();
    try std.testing.expectEqual(1, app.subagent_tab_count());
    try std.testing.expectEqualStrings("w_b", app.subagent_tab_id(0));
}

// reference: src/gui/app_settings.odin:41, :397, :436, :467, :529, :574, :602, :625, :651
test "GUI state: client settings, triggers, hidden lists, and auto skills round-trip" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var st: State = .{};
    {
        var app: App = .init(gpa);
        defer app.deinit();
        app.client_settings.notify = .off;
        app.client_settings.ask = .off;
        app.client_settings.chat_width = .wide;
        app.client_settings.rail_hidden = true;
        app.client_settings.settings_w = 1120;
        app.client_settings.settings_h = 810;
        app.client_settings.ui_scale = 115;
        app.contrast = 120;
        app.client_settings.images_folded = true;
        app.client_settings.images_full_resolution = true;
        app.client_settings.mic_engine = .apple_speech;
        app.client_settings.start_at = .git_root;
        app.client_settings.wrap_lines = true;
        app.client_settings.tabs_wheel_reverse = true;
        app.client_settings.subagent_bar_bottom = true;
        app.client_settings.send = .cmd_enter;
        app.client_settings.word_edit_mode = .default;
        app.client_settings.triggers[0].symbol = '#';
        app.client_settings.full_access_quiet = false;
        app.client_settings.full_access_highlight_s = 25;
        app.client_settings.projects_last = true;
        app.client_settings.no_tree_sitter = true;
        app.client_settings.grammars_auto = true;
        app.client_settings.vsync_off = true;
        app.client_settings.update_check = true;
        app.client_settings.reopen_default = true;
        app.client_settings.mic_device = @fromBackingInt(12345);
        app.client_settings.mic_model = .@"whisper-turbo";
        app.client_settings.mic_language = .pt;
        app.client_settings.mic_enabled = false;
        app.client_settings.set_update_url("https://example.com/releases.json");
        try screens.state.set_font_name(gpa, &app.ui_state.settings.last_model, "fake/picked");
        try screens.state.add_pin(gpa, &app.hidden_projects, "/tmp/old");
        try screens.state.add_pin(gpa, &app.hidden_status, "context");
        try screens.state.add_pin(gpa, &app.auto_skills, "zig-lang");
        try screens.SettingsPages.auto_skills_set_own(
            gpa,
            &app.auto_skills,
            &app.auto_skills_project,
            "/project",
            true,
        );
        try screens.SettingsPages.auto_skills_toggle(
            gpa,
            &app.auto_skills,
            &app.auto_skills_project,
            "/project",
            "nets",
            true,
        );
        try capture(arena, &st, &app, "/project", 1500);
    }
    const reopened = try saved.decode(arena, try saved.encode(arena, &st));
    var app: App = .init(gpa);
    defer app.deinit();
    try restore(&app, &reopened, "/project");

    try std.testing.expectEqual(screens.state.NotifyMode.off, app.client_settings.notify);
    try std.testing.expectEqual(screens.state.AskMode.off, app.client_settings.ask);
    try std.testing.expectEqual(screens.state.ChatWidth.wide, app.client_settings.chat_width);
    try std.testing.expect(app.client_settings.rail_hidden);
    try std.testing.expectEqual(@as(f32, 1120), app.client_settings.settings_w);
    try std.testing.expectEqual(@as(f32, 810), app.client_settings.settings_h);
    try std.testing.expectEqual(@as(i32, 115), app.client_settings.ui_scale);
    try std.testing.expectEqual(@as(i32, 120), app.contrast);
    try std.testing.expect(app.client_settings.images_folded);
    try std.testing.expect(app.client_settings.images_full_resolution);
    try std.testing.expectEqual(.apple_speech, app.client_settings.mic_engine);
    try std.testing.expectEqual(.git_root, app.client_settings.start_at);
    try std.testing.expect(app.client_settings.wrap_lines);
    try std.testing.expect(app.client_settings.tabs_wheel_reverse);
    try std.testing.expect(app.client_settings.subagent_bar_bottom);
    try std.testing.expectEqual(screens.state.SendKey.cmd_enter, app.client_settings.send);
    try std.testing.expectEqual(
        screens.state.WordEditMode.default,
        app.client_settings.word_edit_mode,
    );
    try std.testing.expectEqual(@as(u21, '#'), app.client_settings.triggers[0].symbol);
    try std.testing.expect(!app.client_settings.full_access_quiet);
    try std.testing.expectEqual(@as(i32, 25), app.client_settings.full_access_highlight_s);
    try std.testing.expect(app.client_settings.projects_last);
    try std.testing.expect(app.client_settings.no_tree_sitter);
    try std.testing.expect(app.client_settings.grammars_auto);
    try std.testing.expect(app.client_settings.vsync_off);
    try std.testing.expect(app.client_settings.update_check);
    try std.testing.expect(app.client_settings.reopen_default);
    try std.testing.expectEqualStrings("fake/picked", app.ui_state.settings.last_model);
    try std.testing.expectEqual(12345, @backingInt(app.client_settings.mic_device));
    try std.testing.expectEqual(.@"whisper-turbo", app.client_settings.mic_model);
    try std.testing.expectEqual(.pt, app.client_settings.mic_language);
    try std.testing.expect(!app.client_settings.mic_enabled);
    try std.testing.expectEqualStrings("https://example.com/releases.json", app.client_settings.update_url());
    try std.testing.expectEqual(@as(usize, 1), app.hidden_projects.items.len);
    try std.testing.expectEqualStrings("/tmp/old", app.hidden_projects.items[0]);
    try std.testing.expectEqual(@as(usize, 1), app.hidden_status.items.len);
    try std.testing.expectEqualStrings("context", app.hidden_status.items[0]);
    try std.testing.expectEqual(@as(usize, 1), app.auto_skills.items.len);
    const proj_skills = app.auto_skills_project.get("/project") orelse return error.MissingProjectSkills;
    try std.testing.expectEqual(@as(usize, 2), proj_skills.items.len);
}

// reference: src/state/state.odin:670 (the saved projects list is read back) and
// src/gui/main.odin:359 with src/state/state.odin:944-953 (seed_projects at start)
test "GUI state: saved projects come back in order and the launch folder joins" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var st: State = .{};
    {
        var app: App = .init(gpa);
        defer app.deinit();
        try screens.state.add_project(gpa, &app.ui_state, "/a");
        try screens.state.add_project(gpa, &app.ui_state, "/b");
        try capture(arena, &st, &app, "/b", 1500);
    }
    const reopened = try saved.decode(arena, try saved.encode(arena, &st));
    var app: App = .init(gpa);
    defer app.deinit();
    try restore(&app, &reopened, "/launch");
    const projects = app.ui_state.projects.items;
    try std.testing.expectEqual(@as(usize, 3), projects.len);
    try std.testing.expectEqualStrings("/launch", projects[0]);
    try std.testing.expectEqualStrings("/b", projects[1]);
    try std.testing.expectEqualStrings("/a", projects[2]);
}

// reference: src/gui/app_sessions.odin:508
test "GUI state: open sessions sort by viewed_ms capped at 8 and restore names/skills/access" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var state: State = .{};
    {
        var app: App = .init(gpa);
        defer app.deinit();
        var id_buf: [16]u8 = undefined;
        var i: u32 = 0;
        while (i < 10) : (i += 1) {
            const id = std.mem.print(&id_buf, "s_{d}", .{i}) catch unreachable;
            app.toasts.live_ms = @as(u64, i + 1) * 100;
            try app.set_current(id);
        }
        try capture(arena, &state, &app, "/project", 2000);
    }
    try std.testing.expectEqual(@as(usize, 8), state.open_sessions.len);
    try std.testing.expectEqualStrings("s_9", state.open_sessions[0].bytes);
    try std.testing.expectEqualStrings("s_2", state.open_sessions[7].bytes);

    state.settings.full_access_quiet = false;
    state.settings.full_access_highlight_s = 25;
    state.auto_skills = &.{.{ .bytes = "zig-lang" }};
    state.auto_skills_project = .{ .entries = &.{.{
        .key = .{ .bytes = "/project" },
        .value = &.{.{ .bytes = "ymir-ui" }},
    }} };
    state.session_names = .{ .entries = &.{.{
        .key = .{ .bytes = "s_9" },
        .value = "Pinned Name",
    }} };
    var restored: App = .init(gpa);
    defer restored.deinit();
    try restore(&restored, &state, "/project");
    try std.testing.expect(!restored.status.full_access_quiet);
    try std.testing.expectEqual(@as(i32, 25), restored.status.full_access_highlight_s);
    try std.testing.expectEqualStrings("Pinned Name", restored.session_name("s_9").?);
    try std.testing.expectEqual(@as(u8, 2), restored.auto_skills_len);
}

// no reference test: git grep -n -i "dock" a0301b53d -- src/gui in
// the reference repo shows no dock layout persistence.
test "GUI state: dock tree, floating windows and saved layouts survive capture and restore" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: App = .init(gpa);
    defer app.deinit();
    var tree: screens.dock.Tree = .default;
    try tree.open(.files, tree.find(.views).leaf);
    _ = try tree.float(.chat, .{ .x = 40, .y = 60, .width = 640, .height = 500 });
    app.ui_state.docks.last = tree;
    app.ui_state.docks.saved[0] = tree;
    var state: State = .{};
    try capture(arena.allocator(), &state, &app, "/project", 100);
    const bytes = try saved.encode(gpa, &state);
    defer gpa.free(bytes);
    const decoded = try saved.decode(arena.allocator(), bytes);
    var restored: App = .init(gpa);
    defer restored.deinit();
    try restore(&restored, &decoded, "/project");
    const got = restored.ui_state.docks.last orelse return error.MissingDock;
    try std.testing.expect(got.contains(.files));
    try std.testing.expect(got.float_of(got.find(.chat).leaf) != null);
    try std.testing.expect(restored.ui_state.docks.saved[0] != null);
}

test "GUI state: 200 drafts and the text in the box come back after a restart" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const usual: [2500]u8 = @splat('x');
    var state: State = .{};
    var buffer: [32]u8 = undefined;
    {
        var app: App = .init(gpa);
        defer app.deinit();
        try app.set_current("s_live");
        for (0..200) |index| {
            const key = try std.mem.print(&buffer, "s_{d}", .{index});
            app.composer.wall_ms = @intCast(1000 + index);
            try app.composer.put_draft(gpa, key, &usual, 7);
        }
        app.composer.set_text("live");
        try capture(arena, &state, &app, "/project", 9000);
    }
    const reopened = try saved.decode(arena, try saved.encode(arena, &state));
    var app: App = .init(gpa);
    defer app.deinit();
    try restore(&app, &reopened, "/project");
    try std.testing.expectEqual(201, app.composer.draft_count());
    try std.testing.expectEqualStrings("", app.composer.notice());
    // The age is the time when the box left the draft, not the time of the save.
    try std.testing.expectEqual(1000, app.composer.drafts.items[0].at_ms);
    for (0..200) |index| {
        app.composer.set_text("");
        app.composer.arrive(gpa, try std.mem.print(&buffer, "s_{d}", .{index}));
        try std.testing.expectEqualStrings(&usual, app.composer.text());
    }
    app.composer.set_text("");
    app.composer.arrive(gpa, "s_live");
    try std.testing.expectEqualStrings("live", app.composer.text());
}

test "GUI state: a file with 50 drafts loads unchanged; a cut of a long one is told" {
    const gpa = std.testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var drafts: [50]saved.Draft = undefined;
    for (&drafts, 0..) |*draft, index| draft.* = .{
        .key = .{ .bytes = try arena.print("s_{d}", .{index}) },
        .text = try arena.print("draft {d}", .{index}),
        .caret = 3,
        .at = @intCast(index + 1),
    };
    const state: State = .{ .drafts = &drafts };
    const file = try saved.encode(arena, &state);
    const reopened = try saved.decode(arena, file);
    {
        var app: App = .init(gpa);
        defer app.deinit();
        try restore(&app, &reopened, "/project");
        try std.testing.expectEqual(50, app.composer.draft_count());
        for (app.composer.drafts.items, drafts) |draft, before| {
            try std.testing.expectEqualStrings(before.key.bytes, app.composer.draft_key(draft));
            try std.testing.expectEqualStrings(before.text, app.composer.draft_text(draft));
            try std.testing.expectEqual(3, draft.caret);
            try std.testing.expectEqual(before.at, draft.at_ms);
        }
        try std.testing.expectEqualStrings("", app.composer.notice());
    }
    const long: [screens.composer.TEXT_BYTES_MAX + 1]u8 = @splat('x');
    drafts[0].text = &long;
    var app: App = .init(gpa);
    defer app.deinit();
    const longer = try saved.decode(arena, try saved.encode(arena, &state));
    try restore(&app, &longer, "/project");
    try std.testing.expect(std.mem.find(u8, app.composer.notice(), "64 KiB") != null);
}
