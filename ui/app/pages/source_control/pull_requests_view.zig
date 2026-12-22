const std = @import("std");
const titan = @import("titan");
const gh = @import("github.zig");
const PullRequests = @import("PullRequests.zig");
const Ctx = titan.Context;
const elements = titan.elements;
const div = elements.div;
const Error = titan.context.Error;
const Icon = titan.command.Icon;
const Action = enum { none, settings, retry };
const NO_TOKEN = "No GitHub token: public repositories only, 60 requests an hour";
const TOKEN_NOTE = "Listing pull requests uses GitHub's search, which needs a token. " ++
    "Add one in Settings → GitHub (or set GITHUB_TOKEN).";
const FILTER_BAR = 40;
const SECOND_BAR = 36;

pub fn tabs(state: *PullRequests, ctx: *Ctx) Error!void {
    if (state.tabs_len == 0) return;
    var tree = elements.open(ctx);
    const row = try tree.begin_free(ctx, div().at(@src()).w(.grow).overflow_x_hidden().gap(.xs)
        .px(.sm));
    defer row.end(ctx);
    for (state.tabs[0..state.tabs_len]) |number| {
        var buffer: [16]u8 = undefined;
        const text = std.mem.print(&buffer, "#{d}", .{@backingInt(number)}) catch unreachable;
        if (try titan.Button.draw(ctx, @src(), text, .{
            .variant = .subtle,
            .on = state.selected == number,
            .size = .compact,
            .key = .{ .number = @backingInt(number) },
        })) {
            state.open(number);
            ctx.refresh(@src());
        }
    }
    if (state.selected != null and try titan.IconButton.button(ctx, @src(), .close, .{
        .tooltip_text = "Close pull request",
        .accessible_label = "Close pull request",
    })) {
        state.close_selected();
        ctx.refresh(@src());
    }
}

pub fn draw(state: *PullRequests, ctx: *Ctx, width: f32) Error!Action {
    const root = try ctx.make_id(@src(), .none);
    var tree = elements.open(ctx);
    const view = try tree.begin_free(ctx, div().with_id(root).flex_col().tag("pull_requests_view")
        .w(.grow).h(.grow).overflow_hidden());
    defer view.end(ctx);
    if (!state.project) {
        return notice(ctx, .git_pull_request, "Open a project to see its pull requests", "", .none);
    }
    state.discover();
    const source = state.source orelse return loading(ctx);
    const request: gh.Request = if (state.selected) |id|
        .{ .detail = id }
    else
        .{ .list = state.filters };
    if (request == .list and source == .none) {
        return notice(ctx, .git_pull_request, "A GitHub token is needed", TOKEN_NOTE, .settings);
    }
    state.ask(request, ctx.now_ms, false);
    const entry = state.entry_for(request);
    const payload = if (entry) |ready| ready.answer.payload else null;
    if (entry) |ready| {
        const expires = ready.at +| PullRequests.TTL_MS;
        if (ctx.now_ms < expires) ctx.wake_at(expires, @src());
    }
    const height = if (ctx.box_of(root)) |rect| rect.height else ctx.metrics.size.height;
    for (ctx.frame_events()) |event| {
        if (event.data == .resize) {
            // The list uses the pane size from the last layout pass.
            ctx.refresh(@src());
            break;
        }
    }
    const body_height = if (request == .list)
        try filters(state, ctx, width, height)
    else
        try detail_bar(state, ctx, height, source, payload);
    if (request == .detail and body_height < 0) return .settings;
    const received = payload orelse return loading(ctx);
    return switch (received) {
        .failed => |text| failure(state, ctx, request, text),
        .rows => |rows| if (rows.len == 0)
            notice(ctx, .git_pull_request, "No pull requests match", "", .none)
        else
            rows_draw(state, ctx, rows, body_height),
        .detail => |detail| detail_draw(state, ctx, detail),
    };
}

fn loading(ctx: *Ctx) Error!Action {
    return notice(ctx, null, "Loading…", "", .none);
}

const NoticeAction = enum { none, retry, settings, retry_settings };
fn notice(
    ctx: *Ctx,
    icon: ?Icon,
    title: []const u8,
    body: []const u8,
    action: NoticeAction,
) Error!Action {
    var tree = elements.open(ctx);
    const mark = if (icon) |glyph|
        elements.text(glyph.glyph()).icon(glyph).text_color(.muted)
    else
        titan.components.Spinner.new("pr_loading").tag("pr_loading");
    var column = div().at(@src()).flex_col().w(.grow).h(.grow).items_center().justify_center()
        .p(.lg).gap(.sm).child(mark)
        .child(elements.text(title).tag("pr_notice").text_role(.bold));
    if (body.len > 0) column = column.child(elements.text(body).text_color(.muted));
    const box = try tree.begin_free(ctx, column);
    defer box.end(ctx);
    if (action == .retry or action == .retry_settings) {
        if (try titan.Button.draw(ctx, @src(), "Try again", .{
            .tag = "pr_retry",
            .variant = .primary,
        })) return .retry;
    }
    if (action == .settings or action == .retry_settings) {
        if (try titan.Button.draw(ctx, @src(), "Open Settings", .{ .tag = "pr_settings" })) {
            return .settings;
        }
    }
    return .none;
}

fn failure(state: *PullRequests, ctx: *Ctx, request: gh.Request, message: []const u8) Error!Action {
    const button: NoticeAction = if (request == .detail) .retry_settings else .retry;
    const action = try notice(ctx, .circle_alert, "GitHub could not be read", message, button);
    if (action == .retry) {
        state.ask(request, ctx.now_ms, true);
        ctx.refresh(@src());
        return .none;
    }
    return action;
}

fn px(ctx: *const Ctx, value: f32) f32 {
    return ctx.metrics.line * value / 18;
}

/// A raised bar row; the caller ends it after its children.
fn toolbar(ctx: *Ctx, comptime src: std.lang.SourceLocation, height: f32) Error!elements.Tree {
    var tree = elements.open(ctx);
    return tree.begin_free(ctx, div().at(src).w(.grow).h(.{ .fixed = height }).items_center()
        .gap(.xs).px(.sm).bg(.raised));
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
    inline for (std.enums.values(gh.Who), names) |who, label| {
        if (try titan.Button.draw(ctx, @src(), label, .{
            .key = .{ .number = @backingInt(who) },
            .tag = "pr_" ++ @tagName(who),
            .variant = .subtle,
            .on = who == state.filters.who,
            .size = .compact,
        })) {
            state.filters.who = who;
            ctx.refresh(@src());
        }
    }
}

fn filters(state: *PullRequests, ctx: *Ctx, width: f32, height: f32) Error!f32 {
    const bar = px(ctx, FILTER_BAR);
    const narrow = width < px(ctx, 470);
    const names: [3][]const u8 = .{ "Open", "Closed", "All" };
    const first_bar = try toolbar(ctx, @src(), bar);
    inline for (std.enums.values(gh.StateFilter), names) |filter, label| {
        if (try titan.Button.draw(ctx, @src(), label, .{
            .key = .{ .number = @backingInt(filter) },
            .tag = "pr_" ++ @tagName(filter),
            .variant = .subtle,
            .on = filter == state.filters.state,
            .size = .compact,
        })) {
            state.filters.state = filter;
            ctx.refresh(@src());
        }
    }
    if (!narrow) try who_filters(state, ctx);
    try titan.spacer(ctx, @src(), .none);
    try refresh(state, ctx, .{ .list = state.filters });
    first_bar.end(ctx);
    if (!narrow) return height - bar;
    const second = px(ctx, SECOND_BAR);
    const second_bar = try toolbar(ctx, @src(), second);
    try who_filters(state, ctx);
    second_bar.end(ctx);
    return height - bar - second;
}

fn rows_draw(state: *PullRequests, ctx: *Ctx, rows: gh.List, height: f32) Error!Action {
    ctx.tab_group_begin(4, false);
    defer ctx.tab_group_end();
    const row_height = px(ctx, 52);
    const shown: u16 = @intFromFloat(@min(gh.ROWS_MAX, @max(1, @floor(height / row_height))));
    const numbers = rows.items(.number);
    var reveal: ?u32 = null;
    var activate: ?gh.Number = null;
    var ids: [gh.ROWS_MAX]titan.Id = undefined;
    for (numbers, ids[0..numbers.len], 0..) |number, *id, at| {
        id.* = try ctx.make_id(@src(), .{ .number = number });
        const hit = try ctx.tab_stop(id.*, .stop, 0);
        if (hit.ring) reveal = @intCast(at);
        if (hit.activated) activate = @fromBackingInt(number);
    }
    const key = @as(usize, @backingInt(state.filters.state)) * PullRequests.WHO_FILTERS +
        @backingInt(state.filters.who);
    const previous = &state.list_windows[key];
    // A shorter pane keeps the end in view if the list was already there.
    const keep_end = reveal == null and previous.at_end and shown < previous.shown;
    const window = try titan.scroll.scroll_list_begin(ctx, @src(), @intCast(rows.len), .{
        .tag = "pr_rows",
        .rows = shown,
        .row_height = row_height,
        .reveal = if (keep_end) @intCast(rows.len - 1) else reveal,
        .key = .{ .number = key },
    });
    previous.* = .{ .shown = shown, .at_end = window.end == rows.len };
    defer titan.scroll.scroll_list_end(ctx);
    for (window.first..window.end) |at| {
        const row = rows.get(at);
        const id = ids[at];
        if (try row_draw(ctx, id, row, row_height, reveal == @as(u32, @intCast(at)))) {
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

fn row_draw(ctx: *Ctx, id: titan.Id, row: gh.Row, height: f32, ring: bool) Error!bool {
    const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    const look = try titan.element.resolve_hover(ctx, @src(), id, .subtle, .{
        .hover = hit.hovered,
        .focus = ring,
    });
    var tag: [24]u8 = undefined;
    const name = std.mem.print(&tag, "pr_row_{d}", .{row.number}) catch unreachable;
    try titan.element.styled_open(ctx, id, look, .{
        .tag = name,
        .width = .grow,
        .height = .{ .fixed = height },
        .padding_x = .sm,
        .gap = .sm,
        .align_y = .center,
    });
    defer ctx.close();
    const icon: Icon = .git_pull_request;
    _ = try titan.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .color = state_color(row.state),
    });
    var metadata: [256]u8 = undefined;
    const login = if (row.author) |author| author.login else "";
    const text = std.mem.print(&metadata, "#{d} · {s} · {s}{s}", .{
        row.number, login, row.updatedAt,
        if (row.isDraft) " · Draft" else "",
    }) catch "";
    {
        var tree = elements.open(ctx);
        defer tree.close();
        var column = div().at(@src()).flex_col().w(.grow).overflow_x_hidden()
            .child(elements.text(row.title).text_role(.bold).whitespace_nowrap());
        if (text.len > 0) column = column.child(elements.text(text).text_role(.small)
            .text_color(.muted).whitespace_nowrap());
        try tree.lower(ctx, column);
    }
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
    return hit.clicked;
}

fn state_color(state: gh.State) titan.command.ColorToken {
    return switch (state) {
        .open => .success,
        .closed => .danger,
        .merged => .accent,
    };
}

fn detail_bar(
    state: *PullRequests,
    ctx: *Ctx,
    height: f32,
    source: gh.TokenSource,
    payload: ?gh.Payload,
) Error!f32 {
    const first_bar = try toolbar(ctx, @src(), px(ctx, FILTER_BAR));
    if (payload) |answer| if (answer == .detail) {
        const detail = answer.detail;
        var name: [512]u8 = undefined;
        if (std.mem.print(&name, "{s}/{s}", .{ detail.repo.owner, detail.repo.name })) |label| {
            _ = try titan.label(ctx, @src(), label, .{ .role = .small, .color = .muted });
        } else |_| {}
        if (try titan.Button.draw(ctx, @src(), "Open on GitHub", .{
            .variant = .subtle,
            .size = .compact,
            .trailing_icon = .arrow_right,
        })) state.browse(detail.repo, detail.pull.number);
    };
    try titan.spacer(ctx, @src(), .none);
    try refresh(state, ctx, .{ .detail = state.selected.? });
    first_bar.end(ctx);
    if (source == .none) {
        const second_bar = try toolbar(ctx, @src(), px(ctx, SECOND_BAR));
        defer second_bar.end(ctx);
        _ = try titan.label(ctx, @src(), NO_TOKEN, .{ .role = .small, .color = .muted });
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Button.draw(ctx, @src(), "Open Settings", .{
            .variant = .subtle,
            .size = .compact,
            .tag = "pr_settings",
        })) return -1;
    }
    return @max(0, height - px(ctx, FILTER_BAR + SECOND_BAR));
}

fn detail_draw(state: *PullRequests, ctx: *Ctx, detail: gh.Detail) Error!Action {
    const pull = detail.pull;
    const PageColumn = titan.components.PageColumn;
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
    var tree = elements.open(ctx);
    const row = try tree.begin_free(ctx, div().at(@src()).w(.grow).gap(.xs));
    defer row.end(ctx);
    var timeline_bytes: [32]u8 = undefined;
    var files_bytes: [32]u8 = undefined;
    const names: [3][]const u8 = .{
        "Summary",
        std.mem.print(&timeline_bytes, "Timeline {d}", .{detail.timeline.len}) catch unreachable,
        std.mem.print(&files_bytes, "Files {d}", .{detail.files.len}) catch unreachable,
    };
    for (std.enums.values(PullRequests.Section), names) |section, name| {
        if (try titan.Button.draw(ctx, @src(), name, .{
            .variant = .subtle,
            .on = section == state.section,
            .size = .compact,
            .key = .{ .number = @backingInt(section) },
        })) {
            state.section = section;
            ctx.refresh(@src());
        }
    }
}

fn summary(ctx: *Ctx, detail: gh.Detail) Error!void {
    const description = detail.pull.body orelse "";
    const body = if (description.len == 0) "No description" else description;
    _ = try titan.label(ctx, @src(), body, .{ .color = .muted });
    for (detail.pull.labels, 0..) |label, at| {
        if (at == gh.ROWS_MAX) break;
        if (label.name.len == 0) continue;
        _ = try titan.label(ctx, @src(), label.name, .{ .key = .{ .number = at } });
    }
    _ = try titan.label(ctx, @src(), "Checks", .{ .role = .bold });
    if (detail.checks.len == 0) _ = try titan.label(ctx, @src(), "none", .{ .color = .muted });
    for (0..detail.checks.len) |at| {
        const check = detail.checks.get(at);
        if (check.name.len == 0) continue;
        if (check.state == .pending) {
            var row_tree = elements.open(ctx);
            defer row_tree.close();
            try row_tree.lower(ctx, div().at(@src()).key(at).items_center().gap(.xs)
                .child(titan.components.Spinner.new("pr_check_pending").control(.compact)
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
    _ = try titan.label(ctx, @src(), "Reviewers", .{ .role = .bold });
    for (detail.pull.requested_reviewers, 0..) |user, at| {
        if (at == gh.ROWS_MAX) break;
        if (user.login.len == 0) continue;
        _ = try titan.label(ctx, @src(), user.login, .{ .key = .{ .number = at } });
    }
}

fn timeline(ctx: *Ctx, detail: gh.Detail) Error!void {
    if (detail.timeline.len == 0) _ = try titan.label(ctx, @src(), "No comments yet", .{});
    for (0..detail.timeline.len) |at| {
        const comment = detail.timeline.get(at);
        var tree = elements.open(ctx);
        defer tree.close();
        var card = div().key(at).flex_col().w(.grow).p(.sm).bg(.raised);
        if (comment.user) |user| if (user.login.len > 0) {
            card = card.child(elements.text(user.login).text_role(.bold));
        };
        if (comment.body) |body| {
            if (body.len > 0) card = card.child(elements.text(body));
        }
        try tree.lower(ctx, card);
    }
}

fn files(state: *PullRequests, ctx: *Ctx, detail: gh.Detail) Error!void {
    var count: [32]u8 = undefined;
    const heading = std.mem.print(&count, "{d} files changed", .{detail.files.len}) catch
        unreachable;
    _ = try titan.label(ctx, @src(), heading, .{ .role = .bold });
    for (0..detail.files.len) |at| {
        const file = detail.files.get(at);
        const patch = file.patch orelse "";
        var bytes: [512]u8 = undefined;
        const label = std.mem.print(&bytes, "{s}  +{d}  −{d}", .{
            file.filename, file.additions, file.deletions,
        }) catch file.filename;
        if (label.len == 0) continue;
        const index: u32 = @intCast(at);
        if (patch.len == 0) {
            _ = try titan.label(ctx, @src(), label, .{ .key = .{ .number = at } });
        } else {
            if (try titan.Button.draw(ctx, @src(), label, .{
                .variant = .subtle,
                .key = .{ .number = at },
                .full_width = true,
            })) {
                state.opened_file = if (state.opened_file == index) null else index;
                ctx.refresh(@src());
            }
            if (state.opened_file == index) _ = try titan.label(ctx, @src(), patch, .{
                .role = .mono,
                .key = .{ .number = at },
            });
        }
    }
}
