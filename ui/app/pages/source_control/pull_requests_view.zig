const std = @import("std");
const titan = @import("titan");
const gh = @import("github.zig");
const PullRequests = @import("PullRequests.zig");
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
    const root = try ctx.make_id(@src(), .none);
    var tree = elements.open(ctx);
    const view = try tree.begin_free(ctx, div().with_id(root).flex_col().tag("pull_requests_view")
        .w(.grow).h(.grow).overflow_hidden());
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
    var tree = elements.open(ctx);
    return tree.begin_free(ctx, div().at(src).w(.grow).items_center().gap(.sm).px(.sm).py(.xs)
        .bg(.raised));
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
    try refresh(state, ctx, .{ .list = state.filters });
    first_bar.end(ctx);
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
    const numbers = rows.items(.number);
    const key = @as(usize, @backingInt(state.filters.state)) * PullRequests.WHO_FILTERS +
        @backingInt(state.filters.who);
    const list_src = @src();
    const row_src = @src();
    const list = titan.id.make(pane, list_src, .{ .number = key });
    var reveal: ?u32 = null;
    var activate: ?gh.Number = null;
    // A row out of view keeps its Tab stop, with the id that it has when it draws.
    for (numbers, 0..) |number, at| {
        const id = titan.id.make(list, row_src, .{ .number = number });
        const hit = try ctx.tab_stop(id, .stop, 0);
        if (hit.ring) reveal = @intCast(at);
        if (hit.activated) activate = @fromBackingInt(number);
    }
    const previous = &state.list_windows[key];
    // A shorter pane keeps the end in view if the list was already there.
    const keep_end = reveal == null and previous.at_end and shown < previous.shown;
    const window = try titan.scroll.scroll_list_begin(ctx, list_src, @intCast(rows.len), .{
        .tag = "pr_rows",
        .rows = shown,
        .row_height = row_height,
        .gap = .menu_row_gap,
        .reveal = if (keep_end) @intCast(rows.len - 1) else reveal,
        .key = .{ .number = key },
    });
    // The first frame has no pane size yet: its window says nothing about the end.
    previous.* = .{ .shown = shown, .at_end = pane_box != null and window.end == rows.len };
    defer titan.scroll.scroll_list_end(ctx);
    for (window.first..window.end) |at| {
        const row = rows.get(at);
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

fn row_draw(ctx: *Ctx, src: std.lang.SourceLocation, row: gh.Row, ring: bool) Error!bool {
    var tag: [24]u8 = undefined;
    var metadata: [256]u8 = undefined;
    const login = if (row.author) |author| author.login else "";
    const item = try components.ListRow.begin(ctx, src, .{
        .key = .{ .number = row.number },
        .tag = std.mem.print(&tag, "pr_row_{d}", .{row.number}) catch unreachable,
        .lead = .{ .icon = .{ .icon = .git_pull_request, .color = state_color(row.state) } },
        .title = if (row.title.len > 0) row.title else "Untitled",
        .detail = std.mem.print(&metadata, "#{d} · {s} · {s}{s}", .{
            row.number, login, row.updatedAt,
            if (row.isDraft) " · Draft" else "",
        }) catch "",
        .selected = ring,
        .tab_stop = false,
    });
    if (row.commits.nodes.len > 0) {
        if (row.commits.nodes[0].commit.statusCheckRollup) |rollup| {
            switch (rollup.state) {
                .SUCCESS => _ = try titan.label(ctx, @src(), Icon.circle_check.glyph(), .{
                    .icon = .circle_check,
                    .color = .muted,
                }),
                .FAILURE, .ERROR => _ = try titan.label(ctx, @src(), Icon.circle_x.glyph(), .{
                    .icon = .circle_x,
                    .color = .muted,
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
    return components.ListRow.end(ctx, item);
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
    const PageColumn = components.PageColumn;
    _ = try PageColumn.new().tag("pr_detail").key(.{ .number = pull.number }).begin(ctx, @src());
    defer PageColumn.end(ctx);
    _ = try titan.label(ctx, @src(), pull.title, .{ .role = .bold });
    const status: []const u8 = if (pull.merged_at != null)
        "Merged"
    else if (pull.draft)
        "Draft"
    else switch (pull.state) {
        .open => "Open",
        .closed => "Closed",
        .merged => "Merged",
    };
    _ = try titan.label(ctx, @src(), status, .{ .color = state_color(pull.state) });
    var branches: [640]u8 = undefined;
    const refs = .{ pull.base.ref, pull.head.ref };
    const label = std.mem.print(&branches, "{s} ← {s}", refs) catch "";
    if (label.len > 0) _ = try titan.label(ctx, @src(), label, .{ .color = .muted });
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
            const icon: Icon = switch (check.state) {
                .pass => .circle_check,
                .fail => .circle_x,
                .skip => .circle,
                .pending => unreachable,
            };
            _ = try titan.label(ctx, @src(), check.name, .{
                .icon = icon,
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
