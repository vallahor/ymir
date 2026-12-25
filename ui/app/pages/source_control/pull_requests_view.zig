const std = @import("std");
const titan = @import("titan");
const gh = @import("github.zig");
const PullRequests = @import("PullRequests.zig");
const issue_pr_search = @import("issue_pr_search.zig");
const Ctx = titan.Context;
const elements = titan.elements;
const components = titan.components;
const div = elements.div;
const Error = titan.context.Error;
const Icon = titan.command.Icon;
const Action = enum { none, settings };
const NO_TOKEN = "No GitHub token: public repositories only, 60 requests an hour";
const TOKEN_NOTE = "Listing pull requests uses GitHub's search, which needs a token. " ++
    "Add one in Settings → GitHub (or set GITHUB_TOKEN).";
/// Below this width the author filter takes a second bar: logical pixels, and cells.
const NARROW_WIDTH = 520;
const NARROW_CELLS = 56;

pub fn tabs(state: *PullRequests, ctx: *Ctx) Error!void {
    if (state.tabs_len == 0) return;
    const COUNT_MAX = PullRequests.TABS_MAX + 1;
    var bytes: [COUNT_MAX][16]u8 = undefined;
    var names: [COUNT_MAX][]const u8 = undefined;
    var closable: [COUNT_MAX]bool = @splat(true);
    names[0] = "All";
    closable[0] = false;
    var selected: u32 = 0;
    const open = state.tabs[0..state.tabs_len];
    for (open, bytes[1..][0..open.len], names[1..][0..open.len], 1..) |number, *b, *name, at| {
        name.* = std.mem.print(b, "#{d}", .{@backingInt(number)}) catch unreachable;
        if (state.selected == number) selected = @intCast(at);
    }
    const result = try components.Tabs.new(&selected, names[0 .. open.len + 1])
        .tag("pr_tabs").accessible_label("Open pull requests").size(.default)
        .closable_items(closable[0 .. open.len + 1]).show(ctx, @src());
    if (result.closed) |at| {
        state.close(open[at - 1]);
    } else if (result.changed) {
        state.open(if (selected == 0) null else open[selected - 1]);
    } else return;
    ctx.refresh(@src());
}

pub fn draw(state: *PullRequests, ctx: *Ctx, width: f32) Error!Action {
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const root = try ctx.make_id(@src(), .none);
    var tree = elements.open(ctx);
    var root_div = div().with_id(root).flex_col().tag("pull_requests_view")
        .w(.grow).h(.grow).overflow_hidden();
    if (pixels) root_div = root_div.bg(.surface).fill_override(tokens.canvas);
    const view = try tree.begin_free(ctx, root_div);
    defer view.end(ctx);
    if (!state.project) {
        const title = "Open a project to see its pull requests";
        _ = try notice(ctx, components.EmptyState.new(title).icon(.git_pull_request));
        return .none;
    }
    state.discover();
    const source = state.source orelse return loading(ctx);
    const request: gh.Request = if (state.selected) |id|
        .{ .detail = id }
    else
        .{ .list = state.filters };
    if (request == .list and source == .none) {
        const picked = try notice(ctx, components.EmptyState.new("A GitHub token is needed")
            .icon(.git_pull_request).description(TOKEN_NOTE)
            .action("Open Settings").action_tag("pr_settings"));
        return if (picked == .action) .settings else .none;
    }
    state.ask(request, ctx.now_ms, false);
    const entry = state.entry_for(request);
    const payload = if (entry) |ready| ready.answer.payload else null;
    if (entry) |ready| {
        const expires = ready.at +| PullRequests.TTL_MS;
        if (ctx.now_ms < expires) ctx.wake_at(expires, @src());
    }
    if (request == .list) {
        try filters(state, ctx, width);
    } else if (try detail_bar(state, ctx, source, payload) == .settings) return .settings;
    const received = payload orelse return loading(ctx);
    return switch (received) {
        .failed => |text| failure(state, ctx, request, text),
        .rows => |rows| if (rows.len == 0) empty: {
            _ = try notice(ctx, components.EmptyState.new("No pull requests match")
                .icon(.git_pull_request).description("Change the filters to see others."));
            break :empty .none;
        } else rows_draw(state, ctx, rows),
        .detail => |detail| detail_draw(state, ctx, detail),
    };
}

fn loading(ctx: *Ctx) Error!Action {
    const text = "Loading pull requests…";
    try components.LoadingRow.show(ctx, @src(), text, .{ .tag = "pr_loading" });
    return .none;
}

fn notice(ctx: *Ctx, state: components.EmptyState) Error!components.EmptyState.Pick {
    var tree = elements.open(ctx);
    const box = try tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).h(.grow)
        .items_center().justify_center());
    defer box.end(ctx);
    return state.tag("pr_notice").pick(ctx, @src());
}

fn failure(state: *PullRequests, ctx: *Ctx, request: gh.Request, message: []const u8) Error!Action {
    var view = components.EmptyState.failure("GitHub could not be read").description(message)
        .action_tag("pr_retry");
    if (request == .detail) view = view.second_action("Open Settings", "pr_settings");
    switch (try notice(ctx, view)) {
        .none => return .none,
        .second => return .settings,
        .action => {},
    }
    state.ask(request, ctx.now_ms, true);
    ctx.refresh(@src());
    return .none;
}

/// A raised bar row; the caller ends it after its children.
fn toolbar(ctx: *Ctx, comptime src: std.lang.SourceLocation) Error!elements.Tree {
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var tree = elements.open(ctx);
    var bar = div().at(src).w(.grow).items_center().gap(.sm).px(.sm).py(.xs).bg(.raised);
    if (pixels) {
        bar = bar.fill_override(tokens.surface_2)
            .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
            .border_sides(.{ .left = false, .top = false, .right = false, .bottom = true })
            .overlay_border();
    }
    return tree.begin_free(ctx, bar);
}

fn refresh(state: *PullRequests, ctx: *Ctx, request: gh.Request) Error!void {
    if (try titan.IconButton.button(ctx, @src(), .refresh, .{
        .tag = "pr_refresh",
        .accessible_label = "Refresh",
        .tooltip_text = "Refresh",
        .loading = state.busy(),
    })) {
        state.ask(request, ctx.now_ms, true);
        ctx.refresh(@src());
    }
}

fn who_filters(state: *PullRequests, ctx: *Ctx) Error!void {
    const names: [3][]const u8 = .{ "Anyone", "Mine", "Review requested" };
    var selected: u32 = @backingInt(state.filters.who);
    if (try components.Segmented.new(&selected, &names).tag("pr_who").accessible_label("Author")
        .show(ctx, @src()))
    {
        state.filters.who = std.enums.values(gh.Who)[selected];
        ctx.refresh(@src());
    }
}

fn filters(state: *PullRequests, ctx: *Ctx, width: f32) Error!void {
    const narrow = width < ctx.metrics.px(NARROW_WIDTH, NARROW_CELLS);
    const names: [3][]const u8 = .{ "Open", "Closed", "All" };
    const first_bar = try toolbar(ctx, @src());
    var selected: u32 = @backingInt(state.filters.state);
    if (try components.Segmented.new(&selected, &names).tag("pr_state").accessible_label("State")
        .show(ctx, @src()))
    {
        state.filters.state = std.enums.values(gh.StateFilter)[selected];
        ctx.refresh(@src());
    }
    if (!narrow) try who_filters(state, ctx);
    try titan.spacer(ctx, @src(), .none);
    if (try titan.IconButton.button(ctx, @src(), .search, .{
        .tag = "pr_search_toggle",
        .on = state.search_open or state.search_len > 0,
        .accessible_label = "Filter pull requests",
        .tooltip_text = "Filter pull requests",
    })) {
        state.search_open = !state.search_open;
        if (!state.search_open) state.search_len = 0;
        ctx.refresh(@src());
    }
    try refresh(state, ctx, .{ .list = state.filters });
    first_bar.end(ctx);
    if (state.search_open or state.search_len > 0) {
        const search_bar = try toolbar(ctx, @src());
        defer search_bar.end(ctx);
        var buf: titan.TextField.TextBuffer = .{
            .bytes = &state.search_bytes,
            .len = state.search_len,
        };
        const res = try titan.TextField.new(.none).value(&buf)
            .tag("pr_search")
            .placeholder("Filter by #number, title, or author…")
            .placeholder_focused(true)
            .escape(.clear)
            .show(ctx, @src());
        state.search_len = buf.len;
        if (res.changed) ctx.refresh(@src());
    }
    if (!narrow) return;
    const second_bar = try toolbar(ctx, @src());
    defer second_bar.end(ctx);
    try who_filters(state, ctx);
}

fn rows_draw(state: *PullRequests, ctx: *Ctx, rows: gh.List) Error!Action {
    ctx.tab_group_begin(4, false);
    defer ctx.tab_group_end();
    const pane = try ctx.make_id(@src(), .none);
    var tree = elements.open(ctx);
    const body = try tree.begin_free(ctx, div().with_id(pane).flex_col().w(.grow).h(.grow)
        .overflow_hidden());
    defer body.end(ctx);
    const pane_box = ctx.box_of(pane);
    const height = if (pane_box) |box| box.height else ctx.metrics.size.height;
    const last_height = try ctx.state(f32, pane, 0, -1);
    if (last_height.* != height) {
        last_height.* = height;
        ctx.refresh(@src());
    }
    for (ctx.frame_events()) |event| {
        // The pane has its new size only after this frame's layout.
        if (event.data == .resize) ctx.refresh(@src());
    }
    const gap = ctx.metrics.gap(.menu_row_gap);
    const row_height = ctx.metrics.control_height(.medium);
    const fit = @floor((height + gap) / (row_height + gap));
    const shown: u16 = @intFromFloat(std.math.clamp(fit, 1, gh.ROWS_MAX));
    const query = std.mem.trim(u8, state.search_query(), " \t");
    var visible_indices: [gh.ROWS_MAX]usize = undefined;
    var visible_len: usize = 0;
    for (0..rows.len) |at| {
        if (visible_len >= gh.ROWS_MAX) break;
        const row = rows.get(at);
        if (query.len == 0 or row_matches_query(row, query)) {
            visible_indices[visible_len] = at;
            visible_len += 1;
        }
    }
    if (visible_len == 0) {
        _ = try notice(ctx, components.EmptyState.new("No pull requests match")
            .icon(.git_pull_request)
            .description("Clear the search filter to see loaded pull requests."));
        return .none;
    }
    const visible = visible_indices[0..visible_len];
    const key = @as(usize, @backingInt(state.filters.state)) * PullRequests.WHO_FILTERS +
        @backingInt(state.filters.who);
    const list_src = @src();
    const row_src = @src();
    const list = titan.id.make(pane, list_src, .{ .number = key });
    var reveal: ?u32 = null;
    var activate: ?gh.Number = null;
    // A row out of view keeps its Tab stop, with the id that it has when it draws.
    for (visible, 0..) |row_idx, at| {
        const number = rows.items(.number)[row_idx];
        const id = titan.id.make(list, row_src, .{ .number = number });
        const hit = try ctx.tab_stop(id, .stop, 0);
        if (hit.ring) reveal = @intCast(at);
        if (hit.activated) activate = @fromBackingInt(number);
    }
    const previous = &state.list_windows[key];
    // A shorter pane keeps the end in view if the list was already there.
    const keep_end = reveal == null and previous.at_end and shown < previous.shown;
    const window = try titan.scroll.scroll_list_begin(ctx, list_src, @intCast(visible.len), .{
        .tag = "pr_rows",
        .rows = shown,
        .row_height = row_height,
        .gap = .menu_row_gap,
        .reveal = if (keep_end) @intCast(visible.len - 1) else reveal,
        .key = .{ .number = key },
    });
    // The first frame has no pane size yet: its window says nothing about the end.
    previous.* = .{ .shown = shown, .at_end = pane_box != null and window.end == visible.len };
    defer titan.scroll.scroll_list_end(ctx);
    for (window.first..window.end) |at| {
        const row = rows.get(visible[at]);
        if (try row_draw(ctx, row_src, row, reveal == @as(u32, @intCast(at)))) {
            activate = @fromBackingInt(row.number);
        }
    }
    if (activate) |number| {
        state.open(number);
        ctx.focus = .none;
        ctx.refresh(@src());
    }
    return .none;
}

fn contains_icase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn row_matches_query(row: gh.Row, query: []const u8) bool {
    var num_buf: [16]u8 = undefined;
    const num_str = std.mem.print(&num_buf, "#{d}", .{row.number}) catch "";
    if (contains_icase(num_str, query)) return true;
    if (contains_icase(row.title, query)) return true;
    if (row.author) |author| {
        if (contains_icase(author.login, query)) return true;
    }
    return false;
}

const StatusBadgeStyle = struct {
    label: []const u8,
    bg: titan.command.Rgba,
    border: titan.command.Rgba,
    fg: titan.command.Rgba,
    token: titan.command.ColorToken,
};

fn status_badge_style(
    tokens: titan.themes.SemanticTokens,
    state: gh.State,
    draft: bool,
) StatusBadgeStyle {
    if (draft) return .{
        .label = "Draft",
        .bg = tokens.badge_neutral_bg,
        .border = tokens.badge_neutral_border,
        .fg = tokens.badge_neutral_fg,
        .token = .muted,
    };
    return switch (state) {
        .open => .{
            .label = "Open",
            .bg = tokens.badge_success_bg,
            .border = tokens.badge_success_border,
            .fg = tokens.badge_success_fg,
            .token = .success,
        },
        .merged => .{
            .label = "Merged",
            .bg = tokens.badge_accent_bg,
            .border = tokens.badge_accent_border,
            .fg = tokens.badge_accent_fg,
            .token = .accent_text,
        },
        .closed => .{
            .label = "Closed",
            .bg = tokens.badge_danger_bg,
            .border = tokens.badge_danger_border,
            .fg = tokens.badge_danger_fg,
            .token = .danger,
        },
    };
}

fn badge_pill(style: StatusBadgeStyle) elements.Element {
    return div().px(.xs).py(.none).rounded(.inner).items_center().justify_center()
        .bg(.raised).fill_override(style.bg)
        .border(.thin).border_color(.border).border_override(style.border).overlay_border()
        .child(elements.text(style.label).text_role(.small).text_color(style.token)
        .ink(style.fg).whitespace_nowrap());
}

fn row_draw(ctx: *Ctx, src: std.lang.SourceLocation, row: gh.Row, ring: bool) Error!bool {
    var tag: [24]u8 = undefined;
    const tag_str = std.mem.print(&tag, "pr_row_{d}", .{row.number}) catch unreachable;
    const login = if (row.author) |author| author.login else "";
    if (ctx.metrics.unit != .pixel) {
        var metadata: [256]u8 = undefined;
        const item = try components.ListRow.begin(ctx, src, .{
            .key = .{ .number = row.number },
            .tag = tag_str,
            .lead = .{ .icon = .{ .icon = .git_pull_request, .color = state_color(row.state) } },
            .title = if (row.title.len > 0) row.title else "Untitled",
            .detail = std.mem.print(&metadata, "#{d} · {s} · {s}{s}", .{
                row.number, login, row.updatedAt,
                if (row.isDraft) " · Draft" else "",
            }) catch "",
            .selected = ring,
            .tab_stop = false,
        });
        try draw_row_trailing(ctx, row, false);
        return components.ListRow.end(ctx, item);
    }

    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const id = try ctx.make_id(src, .{ .number = row.number });
    const hit = try titan.element.interact(ctx, src, id, .{ .tab = null });
    const fill_rgba = if (ring)
        tokens.accent_soft
    else if (hit.hovered)
        tokens.hover
    else
        tokens.surface_2;
    const border_rgba = if (ring)
        tokens.accent
    else if (hit.hovered)
        tokens.border_focus
    else
        tokens.border_soft;
    const row_height = ctx.metrics.control_height(.medium);
    var num_buf: [16]u8 = undefined;
    const num_label = std.mem.print(&num_buf, "#{d}", .{row.number}) catch "";
    var meta_buf: [200]u8 = undefined;
    const meta_label = if (login.len > 0 and row.updatedAt.len > 0)
        std.mem.print(&meta_buf, "{s} · {s}", .{ login, row.updatedAt }) catch ""
    else if (login.len > 0)
        login
    else
        row.updatedAt;
    const title = if (row.title.len > 0) row.title else "Untitled";
    const badge = status_badge_style(tokens, row.state, row.isDraft);

    var tree = elements.open(ctx);
    defer tree.close();
    var card = try tree.begin(ctx, div().with_id(id).hit(hit).tag(tag_str)
        .semantic(.button).accessible_label(title).selected(ring)
        .flex_row().w(.grow).h(.{ .fixed = row_height }).px(.sm).gap(.sm).items_center()
        .rounded(.group).bg(.bubble).fill_override(fill_rgba)
        .border(.thin).border_color(if (ring) .accent else .border_variant)
        .border_override(border_rgba).overlay_border().overflow_x_hidden());
    defer card.end(ctx);

    try card.lower(ctx, components.Icon.new(.git_pull_request).icon_size(.small)
        .text_color(state_color(row.state)));
    try card.lower(ctx, elements.text(num_label).text_role(.mono).text_color(.muted)
        .ink(tokens.ink_id).whitespace_nowrap());
    try card.lower(ctx, div().flex_1().min_w(0).overflow_x_hidden()
        .flex_row().items_center().gap(.sm)
        .child(elements.text(title).text_role(.ui).text_color(.strong).ink(tokens.strong)
            .whitespace_nowrap())
        .child(if (meta_label.len > 0)
        elements.text(meta_label).text_role(.small).text_color(.muted).ink(tokens.muted)
            .whitespace_nowrap()
    else
        .none));
    try card.lower(ctx, badge_pill(badge));
    try draw_row_trailing(ctx, row, true);
    return hit.fired();
}

fn draw_row_trailing(ctx: *Ctx, row: gh.Row, pixels: bool) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    if (row.commits.nodes.len > 0) {
        if (row.commits.nodes[0].commit.statusCheckRollup) |rollup| {
            switch (rollup.state) {
                .SUCCESS => _ = try titan.label(ctx, @src(), Icon.circle_check.glyph(), .{
                    .icon = .circle_check,
                    .color = .success,
                    .ink_override = if (pixels) tokens.success else null,
                }),
                .FAILURE, .ERROR => _ = try titan.label(ctx, @src(), Icon.circle_x.glyph(), .{
                    .icon = .circle_x,
                    .color = .danger,
                    .ink_override = if (pixels) tokens.danger else null,
                }),
                .PENDING, .EXPECTED => try titan.Spinner.draw(ctx, @src(), .{
                    .size = .compact,
                    .accessible_label = "Checks pending",
                }),
            }
        }
    }
    if (row.comments.totalCount > 0) {
        var count: [12]u8 = undefined;
        const label = std.mem.print(&count, "{d}", .{row.comments.totalCount}) catch unreachable;
        _ = try titan.label(ctx, @src(), label, .{ .role = .small, .color = .muted });
    }
}

fn state_color(state: gh.State) titan.command.ColorToken {
    return switch (state) {
        .open => .success,
        .closed => .danger,
        .merged => .accent_text,
    };
}

fn detail_bar(
    state: *PullRequests,
    ctx: *Ctx,
    source: gh.TokenSource,
    payload: ?gh.Payload,
) Error!Action {
    const first_bar = try toolbar(ctx, @src());
    if (payload) |answer| if (answer == .detail) {
        const detail = answer.detail;
        var name: [512]u8 = undefined;
        const label = std.mem.print(&name, "{s}/{s}", .{
            detail.repo.owner, detail.repo.name,
        }) catch detail.repo.name;
        try components.CutLabel.show(ctx, @src(), label, .{ .role = .small, .color = .muted });
        if (try titan.Button.draw(ctx, @src(), "Open on GitHub", .{
            .variant = .subtle,
            .size = .compact,
            .trailing_icon = .arrow_right,
        })) state.browse(detail.repo, detail.pull.number);
    };
    const has_detail = if (payload) |answer| answer == .detail else false;
    if (!has_detail) try titan.spacer(ctx, @src(), .none);
    try refresh(state, ctx, .{ .detail = state.selected.? });
    first_bar.end(ctx);
    if (source != .none) return .none;
    const second_bar = try toolbar(ctx, @src());
    defer second_bar.end(ctx);
    try components.CutLabel.show(ctx, @src(), NO_TOKEN, .{ .role = .small, .color = .muted });
    return if (try titan.Button.draw(ctx, @src(), "Open Settings", .{
        .variant = .subtle,
        .size = .compact,
        .tag = "pr_settings",
    })) .settings else .none;
}

fn detail_draw(state: *PullRequests, ctx: *Ctx, detail: gh.Detail) Error!Action {
    const pull = detail.pull;
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const PageColumn = components.PageColumn;
    _ = try PageColumn.new().tag("pr_detail").key(.{ .number = pull.number }).begin(ctx, @src());
    defer PageColumn.end(ctx);
    const effective_state: gh.State = if (pull.merged_at != null) .merged else pull.state;
    const badge = status_badge_style(tokens, effective_state, pull.draft);
    var num_buf: [16]u8 = undefined;
    const num_label = std.mem.print(&num_buf, "#{d}", .{pull.number}) catch "";
    var branches: [640]u8 = undefined;
    const refs = .{ pull.base.ref, pull.head.ref };
    const branch_label = std.mem.print(&branches, "{s} ← {s}", refs) catch "";
    if (pixels) {
        var hdr_tree = elements.open(ctx);
        defer hdr_tree.close();
        var card = try hdr_tree.begin(ctx, div().at(@src()).tag("pr_detail_card").flex_col()
            .w(.grow).p(.md).gap(.xs).rounded(.group)
            .bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border).overlay_border());
        defer card.end(ctx);
        try card.lower(ctx, div().flex_row().w(.grow).items_center().gap(.sm)
            .child(elements.text(num_label).text_role(.mono).text_color(.muted).ink(tokens.ink_id)
                .whitespace_nowrap())
            .child(elements.text(pull.title).text_role(.bold)
                .text_color(.strong).ink(tokens.strong))
            .child(div().flex_1())
            .child(badge_pill(badge)));
        if (branch_label.len > 0) {
            try card.lower(ctx, div().flex_row().items_center().gap(.xs)
                .child(div().px(.xs).rounded(.inner).bg(.surface).fill_override(tokens.canvas)
                .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
                .overlay_border()
                .child(elements.text(branch_label).text_role(.mono).text_color(.muted)
                .ink(tokens.muted).whitespace_nowrap())));
        }
    } else {
        _ = try titan.label(ctx, @src(), pull.title, .{ .role = .bold });
        _ = try titan.label(ctx, @src(), badge.label, .{ .color = state_color(pull.state) });
        if (branch_label.len > 0) {
            _ = try titan.label(ctx, @src(), branch_label, .{ .color = .muted });
        }
    }
    try detail_sections(state, ctx, detail);
    switch (state.section) {
        .summary => try summary(ctx, detail),
        .timeline => try timeline(ctx, detail),
        .files => try files(state, ctx, detail),
    }
    return .none;
}

fn detail_sections(state: *PullRequests, ctx: *Ctx, detail: gh.Detail) Error!void {
    var selected: u32 = @backingInt(state.section);
    const result = try components.Tabs.new(&selected, &.{ "Summary", "Timeline", "Files" })
        .tag("pr_sections").accessible_label("Pull request views")
        .content(&.{
            .{},
            .{ .count = @intCast(detail.timeline.len) },
            .{ .count = @intCast(detail.files.len) },
        }).show(ctx, @src());
    if (!result.changed) return;
    state.section = std.enums.values(PullRequests.Section)[selected];
    ctx.refresh(@src());
}

fn summary(ctx: *Ctx, detail: gh.Detail) Error!void {
    const description = detail.pull.body orelse "";
    const body = if (description.len == 0) "No description" else description;
    _ = try titan.label(ctx, @src(), body, .{ .color = .muted });
    for (detail.pull.labels, 0..) |label, at| {
        if (at == gh.ROWS_MAX) break;
        if (label.name.len == 0) continue;
        _ = try components.Tag.draw(ctx, @src(), label.name, .{
            .key = .{ .number = at },
            .removable = false,
        });
    }
    try components.SectionHeader.new("Checks").show(ctx, @src());
    if (detail.checks.len == 0) _ = try titan.label(ctx, @src(), "none", .{ .color = .muted });
    for (0..detail.checks.len) |at| {
        const check = detail.checks.get(at);
        if (check.name.len == 0) continue;
        if (check.state == .pending) {
            var row_tree = elements.open(ctx);
            defer row_tree.close();
            try row_tree.lower(ctx, div().at(@src()).key(at).items_center().gap(.xs)
                .child(components.Spinner.new("pr_check_pending").control(.compact)
                    .label("Check pending"))
                .child(elements.text(check.name)));
        } else {
            const tokens = titan.themes.tokens_of(&ctx.options.theme);
            const pixels = ctx.metrics.unit == .pixel;
            const CheckLook = struct { Icon, titan.command.ColorToken, titan.command.Rgba };
            const icon, const color, const rgba = switch (check.state) {
                .pass => CheckLook{ .circle_check, .success, tokens.success },
                .fail => CheckLook{ .circle_x, .danger, tokens.danger },
                .skip => CheckLook{ .circle, .faint, tokens.faint },
                .pending => unreachable,
            };
            _ = try titan.label(ctx, @src(), check.name, .{
                .icon = icon,
                .color = color,
                .ink_override = if (pixels) rgba else null,
                .key = .{ .number = at },
            });
        }
    }
    try components.SectionHeader.new("Reviewers").show(ctx, @src());
    for (detail.pull.requested_reviewers, 0..) |user, at| {
        if (at == gh.ROWS_MAX) break;
        if (user.login.len == 0) continue;
        _ = try titan.label(ctx, @src(), user.login, .{ .key = .{ .number = at } });
    }
}

fn timeline(ctx: *Ctx, detail: gh.Detail) Error!void {
    if (detail.timeline.len == 0) {
        _ = try components.EmptyState.new("No comments yet").variant(.compact).show(ctx, @src());
    }
    for (0..detail.timeline.len) |at| {
        const comment = detail.timeline.get(at);
        _ = try components.Card.new().key(.{ .number = at }).variant(.filled).begin(ctx, @src());
        defer components.Card.end(ctx);
        if (comment.user) |user| if (user.login.len > 0) {
            _ = try titan.label(ctx, @src(), user.login, .{ .role = .bold });
        };
        if (comment.body) |body| if (body.len > 0) {
            _ = try titan.label(ctx, @src(), body, .{});
        };
    }
}

fn files(state: *PullRequests, ctx: *Ctx, detail: gh.Detail) Error!void {
    var count: [32]u8 = undefined;
    const heading = std.mem.print(&count, "{d} files changed", .{detail.files.len}) catch
        unreachable;
    try components.SectionHeader.new(heading).compact(true).show(ctx, @src());
    for (0..detail.files.len) |at| {
        const file = detail.files.get(at);
        if (file.filename.len == 0) continue;
        const patch = file.patch orelse "";
        const index: u32 = @intCast(at);
        const row = try components.ListRow.begin(ctx, @src(), .{
            .key = .{ .number = at },
            .lead = .{ .file = titan.command.FileIcon.from_path(file.filename) },
            .title = file.filename,
            .tab_stop = patch.len > 0,
        });
        {
            var tree = elements.open(ctx);
            defer tree.close();
            const gap = ctx.metrics.gap(.sm);
            const modified = @min(file.modified, file.additions, file.deletions);
            try tree.lower(ctx, components.TriStat.new(
                file.additions - modified,
                modified,
                file.deletions - modified,
                gap,
            ));
        }
        if (try components.ListRow.end(ctx, row) and patch.len > 0) {
            state.opened_file = if (state.opened_file == index) null else index;
            ctx.refresh(@src());
        }
        if (patch.len > 0 and state.opened_file == index) {
            _ = try titan.label(ctx, @src(), patch, .{ .role = .mono, .key = .{ .number = at } });
        }
    }
}
/// Filter state for the flat Targino Issues workbench panel (`ymir-workbench-v2.html:3346-3372`).
/// Exposed cleanly for Wave 3 `app.zig` wiring when Issues is mounted as a dock tab or center view.
pub const IssuesFilter = enum(u8) { open, closed, all };

pub const IssuesViewState = struct {
    filter: IssuesFilter = .open,
    selected_number: ?u32 = null,
    search_bytes: [128]u8 = undefined,
    search_len: u32 = 0,

    pub fn query(self: *const IssuesViewState) []const u8 {
        return self.search_bytes[0..self.search_len];
    }
};

/// Draws the flat Targino workbench Issues panel over typed `issue_pr_search.ForgeSearchItem` rows.
pub fn draw_issues(
    state: *IssuesViewState,
    ctx: *Ctx,
    items: []const issue_pr_search.ForgeSearchItem,
) Error!?u32 {
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var tree = elements.open(ctx);
    var root_div = div().at(@src()).flex_col().tag("issues_view")
        .w(.grow).h(.grow).overflow_hidden();
    if (pixels) root_div = root_div.bg(.surface).fill_override(tokens.canvas);
    const root = try tree.begin_free(ctx, root_div);
    defer root.end(ctx);

    {
        const hdr = try toolbar(ctx, @src());
        defer hdr.end(ctx);
        const names: [3][]const u8 = .{ "Open", "Closed", "All" };
        var sel_filter: u32 = @backingInt(state.filter);
        if (try components.Segmented.new(&sel_filter, &names).tag("issues_state")
            .accessible_label("Issue state").show(ctx, @src()))
        {
            state.filter = std.enums.values(IssuesFilter)[sel_filter];
            ctx.refresh(@src());
        }
        var buf: titan.TextField.TextBuffer = .{
            .bytes = &state.search_bytes,
            .len = state.search_len,
        };
        const res = try titan.TextField.new(.none).value(&buf)
            .tag("issues_search")
            .placeholder("Filter issues…")
            .placeholder_focused(true)
            .escape(.clear)
            .show(ctx, @src());
        state.search_len = buf.len;
        if (res.changed) ctx.refresh(@src());
    }

    const q = std.mem.trim(u8, state.query(), " \t");
    var visible_indices: [gh.ROWS_MAX]usize = undefined;
    var visible_len: usize = 0;
    var selected_item: ?issue_pr_search.ForgeSearchItem = null;
    for (items, 0..) |item, at| {
        if (item.kind != .issue) continue;
        const state_ok = switch (state.filter) {
            .open => item.state == .open or item.state == .draft,
            .closed => item.state == .closed or item.state == .merged,
            .all => true,
        };
        if (!state_ok) continue;
        if (q.len > 0) {
            var num_buf: [16]u8 = undefined;
            const num_str = std.mem.print(&num_buf, "#{d}", .{item.number}) catch "";
            const hit_q = contains_icase(num_str, q) or
                contains_icase(item.title, q) or
                contains_icase(item.author, q);
            if (!hit_q) continue;
        }
        if (state.selected_number == item.number) selected_item = item;
        if (visible_len < visible_indices.len) {
            visible_indices[visible_len] = at;
            visible_len += 1;
        }
    }

    var activated: ?u32 = null;
    {
        const pane_id = try ctx.make_id(@src(), .none);
        var pane_tree = elements.open(ctx);
        const pane_box = try pane_tree.begin_free(ctx, div().with_id(pane_id).flex_col()
            .w(.grow).flex_1().p(.sm).overflow_hidden());
        defer pane_box.end(ctx);

        if (visible_len == 0) {
            _ = try notice(ctx, components.EmptyState.new("No issues match")
                .icon(.circle_dot).description("Change the filters to see others."));
        } else {
            const box = ctx.box_of(pane_id);
            const height = if (box) |b| b.height else ctx.metrics.size.height;
            const gap = ctx.metrics.gap(.menu_row_gap);
            const row_height = ctx.metrics.control_height(.medium);
            const fit = @floor((height + gap) / (row_height + gap));
            const shown: u16 = @intFromFloat(std.math.clamp(fit, 1, gh.ROWS_MAX));
            const visible = visible_indices[0..visible_len];
            const list_src = @src();
            const row_src = @src();
            const count: u32 = @intCast(visible.len);
            const window = try titan.scroll.scroll_list_begin(ctx, list_src, count, .{
                .tag = "issues_list",
                .rows = shown,
                .row_height = row_height,
                .gap = .menu_row_gap,
                .key = .{ .number = @backingInt(state.filter) },
            });
            defer titan.scroll.scroll_list_end(ctx);
            for (window.first..window.end) |at| {
                const item = items[visible[at]];
                const is_sel = state.selected_number == item.number;
                if (try issue_row_draw(ctx, row_src, item, is_sel)) {
                    state.selected_number = item.number;
                    selected_item = item;
                    activated = item.number;
                    ctx.refresh(@src());
                }
            }
        }
    }

    if (selected_item) |sel_item| {
        var det_tree = elements.open(ctx);
        defer det_tree.close();
        var num_buf: [16]u8 = undefined;
        const num_str = std.mem.print(&num_buf, "#{d}", .{sel_item.number}) catch "";
        var det_div = div().at(@src()).tag("issue_detail_card")
            .flex_col().w(.grow).p(.md).gap(.xs).rounded(.group)
            .bg(.bubble).border(.thin).border_color(.border).overlay_border();
        if (pixels) {
            det_div = det_div.fill_override(tokens.surface_2).border_override(tokens.border);
        }
        var det_box = try det_tree.begin(ctx, det_div);
        defer det_box.end(ctx);
        var num_el = elements.text(num_str).text_role(.mono).text_color(.muted);
        var title_el = elements.text(sel_item.title).text_role(.bold).text_color(.strong);
        if (pixels) {
            num_el = num_el.ink(tokens.ink_id);
            title_el = title_el.ink(tokens.strong);
        }
        try det_box.lower(ctx, div().flex_row().w(.grow).items_center().gap(.sm)
            .child(num_el)
            .child(title_el));
        if (sel_item.body.len > 0) {
            var body_el = elements.text(sel_item.body).text_role(.small).text_color(.muted);
            if (pixels) body_el = body_el.ink(tokens.muted);
            try det_box.lower(ctx, body_el);
        }
    }
    return activated;
}

fn issue_row_draw(
    ctx: *Ctx,
    src: std.lang.SourceLocation,
    item: issue_pr_search.ForgeSearchItem,
    is_sel: bool,
) Error!bool {
    var tag_buf: [28]u8 = undefined;
    const row_tag = std.mem.print(&tag_buf, "issue_row_{d}", .{item.number}) catch "issue_row";
    const gh_state: gh.State = switch (item.state) {
        .open, .draft => .open,
        .merged => .merged,
        .closed => .closed,
    };
    if (ctx.metrics.unit != .pixel) {
        var meta_buf: [128]u8 = undefined;
        const detail = if (item.author.len > 0)
            std.mem.print(&meta_buf, "#{d} · {s}", .{ item.number, item.author }) catch ""
        else
            std.mem.print(&meta_buf, "#{d}", .{item.number}) catch "";
        const row_item = try components.ListRow.begin(ctx, src, .{
            .key = .{ .number = item.number },
            .tag = row_tag,
            .lead = .{ .icon = .{ .icon = .circle_dot, .color = state_color(gh_state) } },
            .title = if (item.title.len > 0) item.title else "Untitled",
            .detail = detail,
            .selected = is_sel,
        });
        return components.ListRow.end(ctx, row_item);
    }

    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const row_id = try ctx.make_id(src, .{ .number = item.number });
    const hit = try titan.element.interact(ctx, src, row_id, .{});
    const fill_rgba = if (is_sel)
        tokens.accent_soft
    else if (hit.hovered)
        tokens.hover
    else
        tokens.surface_2;
    const border_rgba = if (is_sel)
        tokens.accent
    else if (hit.hovered)
        tokens.border_focus
    else
        tokens.border_soft;
    const row_height = ctx.metrics.control_height(.medium);
    const badge = status_badge_style(tokens, gh_state, item.state == .draft);
    var num_buf: [16]u8 = undefined;
    const num_str = std.mem.print(&num_buf, "#{d}", .{item.number}) catch "";
    var row_tree = elements.open(ctx);
    defer row_tree.close();
    var card = try row_tree.begin(ctx, div().with_id(row_id).hit(hit).tag(row_tag)
        .semantic(.button).accessible_label(item.title).selected(is_sel)
        .flex_row().w(.grow).h(.{ .fixed = row_height }).px(.sm).gap(.sm).items_center()
        .rounded(.group).bg(.bubble).fill_override(fill_rgba)
        .border(.thin).border_color(if (is_sel) .accent else .border_variant)
        .border_override(border_rgba).overlay_border().overflow_x_hidden());
    defer card.end(ctx);
    try card.lower(ctx, components.Icon.new(.circle_dot).icon_size(.small)
        .text_color(state_color(gh_state)));
    try card.lower(ctx, elements.text(num_str).text_role(.mono).text_color(.muted)
        .ink(tokens.ink_id).whitespace_nowrap());
    try card.lower(ctx, div().flex_1().min_w(0).overflow_x_hidden()
        .child(elements.text(item.title).text_role(.ui).text_color(.strong)
        .ink(tokens.strong).whitespace_nowrap()));
    if (item.author.len > 0) {
        try card.lower(ctx, elements.text(item.author).text_role(.small)
            .text_color(.muted).ink(tokens.muted).whitespace_nowrap());
    }
    try card.lower(ctx, badge_pill(badge));
    return hit.fired();
}
