const std = @import("std");
const titan = @import("titan");
const App = @import("../../app.zig").App;
const Source = @import("GitHubSource.zig");
const gh = @import("github.zig");
const testing = std.testing;
const gpa = testing.allocator;

const ROWS =
    \\{"data":{"search":{"nodes":[{"number":12,"title":"Add login"},
    \\{"number":11,"title":"Fix router"},{"number":10,"title":"Check build"},
    \\{"number":9,"title":"Update notes","state":"MERGED"},
    \\{"number":8,"title":"Bump deps"}]}}}
;

fn response(name: []const u8) ?[]const u8 {
    const Fixture = enum { list, mine, closed, detail, files, related, user };
    const index = std.StaticStringMap(Fixture).initComptime(.{
        .{ "graphql_repo_acme_ship_is_pr_is_open_sort_updated-desc.json", .list },
        .{ "graphql_repo_acme_ship_is_pr_is_open_author_me_sort_updated-desc.json", .mine },
        .{ "graphql_repo_acme_ship_is_pr_is_closed_author_me_sort_updated-desc.json", .closed },
        .{ "repos_acme_ship_pulls_8.json", .detail },
        .{ "repos_acme_ship_pulls_8_files.json", .files },
        .{ "repos_acme_ship_issues_8_comments.json", .related },
        .{ "repos_acme_ship_pulls_8_comments.json", .related },
        .{ "repos_acme_ship_pulls_8_reviews.json", .related },
        .{ "user.json", .user },
    });
    return switch (index.get(name) orelse return null) {
        .list => ROWS,
        .mine => "{\"data\":{\"search\":{\"nodes\":[]}}}",
        .closed => "{\"errors\":[{\"message\":\"Fixture search failed\"}]}",
        .detail =>
        \\{"number":8,"title":"Bump deps","base":{"ref":"main"},
        \\"head":{"ref":"deps","sha":"abc"}}
        ,
        .files => "[{\"filename\":\"a.txt\",\"additions\":2}]",
        .related => "[]",
        .user => "{\"login\":\"fixture-user\"}",
    };
}

const Screen = struct {
    app: App,
    ctx: *titan.Context,
    renderer: titan.testing.Testing,
    source: Source,

    fn init(s: *Screen, project: bool) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        try s.app.set_current("main");
        s.ctx = try titan.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.renderer = .init(gpa, .pixels(.{ .width = 1400, .height = 330 }, 1));
        errdefer s.renderer.deinit();
        s.source = .{
            .mode = .{ .fixtures = .{ .memory = response } },
            .origin = .{ .value = "https://github.com/acme/ship.git" },
        };
        s.app.pulls.project = project;
        try s.draw();
    }

    fn deinit(s: *Screen) void {
        s.source.deinit();
        s.renderer.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn draw(s: *Screen) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
    }

    fn resize(s: *Screen, height: f32) !void {
        s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = height }, 1);
        try s.renderer.push(.{ .resize = .{ .width = 1400, .height = height } });
        try s.draw();
    }

    fn answer(s: *Screen) !bool {
        var work: gh.Work = undefined;
        if (!s.app.pulls.take(&work)) return false;
        const result = s.source.execute(gpa, testing.io, &work);
        s.app.pulls.receive(result, s.ctx.now_ms);
        try s.draw();
        return true;
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.renderer.click_tag(s.ctx, tag);
        try s.draw();
    }

    /// Sets the surface as the + launcher's "Pull requests" item does.
    fn open_pulls(s: *Screen) !void {
        s.app.diff.surface = .pulls;
        s.app.diff.pull_tab = null;
        s.ctx.refresh(@src());
        try s.draw();
    }

    fn press(s: *Screen, key: titan.event.KeyCode, mods: titan.event.Modifiers) !void {
        try s.renderer.press_key(key, mods);
        try s.draw();
    }

    fn shows(s: *Screen, text: []const u8) bool {
        return std.mem.find(u8, s.renderer.recorded(), text) != null;
    }

    fn authenticate(s: *Screen) !void {
        try s.sign_in();
        try testing.expect(try s.answer());
    }

    fn sign_in(s: *Screen) !void {
        const credential = "fixture_only_never_secret";
        try s.click("pr_settings");
        try s.click("github_token");
        try s.renderer.write_text(credential);
        try s.draw();
        try testing.expect(!s.shows(credential));
        try s.click("github_test");
        try testing.expect(try s.answer());
        try testing.expect(s.shows("Signed in as fixture-user"));
        try s.press(.escape, .{});
    }
};

// User decision docs/gui-parity.md F10: the reference launcher's Git and Pull requests, G and L.
test "Pull requests: the + launcher lists Git and Pull requests; G and L open them" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    try s.click("center_plus");
    try testing.expect(s.ctx.find_tag("view_files") != null);
    try testing.expect(s.ctx.find_tag("view_git") != null);
    try testing.expect(s.ctx.find_tag("view_pulls") != null);
    try s.renderer.type_char('L');
    try s.draw();
    try testing.expect(s.ctx.find_tag("view_files") == null);
    try testing.expectEqual(.pulls, s.app.diff.surface);
    try s.click("center_plus");
    try s.renderer.type_char('G');
    try s.draw();
    try testing.expectEqual(.git, s.app.diff.surface);
}

// no reference test: git grep -n -i -e 'pull request\|pulls' a0301b53d -- 'src/gui/*_test.odin'
// (none).
test "Pull requests: fake replies, loading, filters, empty, error, retry and refresh" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    try s.open_pulls();
    try testing.expect(s.shows("Loading pull requests…"));
    try testing.expect(s.ctx.find_tag("pr_loading") != null);
    try testing.expect(s.shows("icon=loader_circle"));
    s.renderer.clock_ms += 250;
    try s.draw();
    try testing.expect(s.ctx.wake_at_ms != null);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("A GitHub token is needed"));
    try s.authenticate();
    try testing.expect(s.shows("Add login"));
    // The accent fill is 2.95:1 on a selected row; the merged icon takes the accent text color.
    const icon = comptime titan.command.Icon.git_pull_request.glyph();
    try testing.expect(s.shows("color=accent_text \"" ++ icon ++ "\" icon=git_pull_request"));
    try s.click("pr_who.1");
    try testing.expectEqual(.mine, s.app.pulls.filters.who);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("No pull requests match"));
    try s.click("pr_state.1");
    try testing.expectEqual(.closed, s.app.pulls.filters.state);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("GitHub could not be read"));
    try testing.expect(s.shows("GitHub: Fixture search failed"));
    try s.click("pr_retry");
    try testing.expect(try s.answer());
    try s.click("pr_state.0");
    try s.click("pr_who.0");
    try testing.expect(s.shows("Add login"));
    try s.click("pr_refresh");
    try testing.expect(try s.answer());
}

// no reference test: git grep -n -i -e 'pull request\|pulls' a0301b53d -- 'src/gui/*_test.odin'
// (none).
test "Pull requests: Tab reveals a clipped row; Enter and Space open the numbered detail" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    try s.open_pulls();
    try testing.expect(try s.answer());
    try s.sign_in();
    try s.resize(170);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("Add login"));
    try testing.expect(!s.shows("Bump deps"));
    try s.press(.tab, .{ .shift = true });
    try testing.expect(s.shows("Bump deps"));
    try s.press(.enter, .{});
    try testing.expectEqual(@as(gh.Number, @fromBackingInt(@intCast(8))), s.app.pulls.selected.?);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("main ← deps"));
    try s.click("panel_tab");
    // The panel tab is a Tab stop and keeps the focus; Escape leaves it, and Shift+Tab then
    // wraps to the last row.
    try s.press(.escape, .{});
    try s.press(.tab, .{ .shift = true });
    try s.renderer.type_char(' ');
    try s.draw();
    try testing.expectEqual(@as(gh.Number, @fromBackingInt(@intCast(8))), s.app.pulls.selected.?);
}

// no reference test: git grep -n -i -e 'pull request\|pulls' a0301b53d -- 'src/gui/*_test.odin'
// (none).
test "Pull requests: shrinking keeps the list end; reverse Tabs reveal the first row" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    try s.resize(900);
    try s.open_pulls();
    try testing.expect(try s.answer());
    try s.authenticate();
    try testing.expect(s.shows("Add login"));
    try testing.expect(s.shows("Bump deps"));

    try s.resize(170);
    try testing.expect(s.shows("Bump deps"));
    try testing.expect(!s.shows("Add login"));
    for (0..5) |_| try s.press(.tab, .{ .shift = true });
    try testing.expect(s.shows("Add login"));
    try s.press(.enter, .{});
    try testing.expectEqual(@as(gh.Number, @fromBackingInt(@intCast(12))), s.app.pulls.selected.?);
}

test "Pull requests: public detail without credentials uses the numbered REST path" {
    var source: Source = .{
        .mode = .{ .fixtures = .{ .memory = response } },
        .origin = .{ .value = "git@github.com:acme/ship.git" },
    };
    defer source.deinit();
    var work: gh.Work = .{ .request = .{ .detail = @fromBackingInt(@intCast(8)) } };
    var answer = source.execute(gpa, testing.io, &work);
    defer answer.deinit();
    try testing.expectEqual(.none, answer.source);
    try testing.expectEqual(.detail, std.meta.activeTag(answer.payload.?));
    try testing.expectEqualStrings("Bump deps", answer.payload.?.detail.pull.title);
    try testing.expectEqual(1, answer.payload.?.detail.files.len);
    try testing.expectEqual(0, answer.payload.?.detail.checks.len);
}

test "Pull requests: stale cache stays visible while a single refresh is pending" {
    const PullRequests = @import("PullRequests.zig");
    var state: PullRequests = .{ .project = true, .source = .keychain };
    defer state.deinit();
    const request: gh.Request = .{ .list = .{} };
    var work: gh.Work = undefined;
    state.ask(request, 42, false);
    try testing.expect(state.take(&work));
    state.receive(.{
        .arena = .init(gpa),
        .source = .keychain,
        .payload = .{ .rows = .empty },
    }, 42);
    const stale = 42 + PullRequests.TTL_MS;
    state.ask(request, stale - 1, false);
    try testing.expect(!state.busy());
    state.ask(request, stale, false);
    try testing.expect(state.take(&work));
    state.ask(request, stale, true);
    try testing.expectEqual(@as(?gh.Work, null), state.queued);
    try testing.expect(state.entry_for(request) != null);
    state.receive(.{
        .arena = .init(gpa),
        .source = .keychain,
        .payload = .{ .rows = .empty },
    }, stale);
    state.test_or_remove(true);
    try testing.expect(state.take(&work));
    state.receive(.{ .arena = .init(gpa), .settings = .removed }, stale);
    try testing.expect(state.entry_for(request) == null);
    try testing.expectEqual(.none, state.source.?);
}

test "Pull requests: HTTP fixture decodes the anonymous rate limit" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const raw = "HTTP/1.1 200 Connection established\r\n\r\n" ++
        "HTTP/2 403\r\nX-RateLimit-Remaining: 0\r\nx-ratelimit-reset: 3660\r\n\r\n{}";
    const parsed = gh.parse_response(raw);
    try testing.expectEqual(403, parsed.status);
    try testing.expectEqualStrings(
        "GitHub's rate limit is used up (resets at 01:01 UTC); a token raises it",
        try gh.api_error(arena.allocator(), parsed, false),
    );
}
test "Pull requests: flat Targino Issues workbench panel filters and renders detail" {
    const view = @import("pull_requests_view.zig");
    const search = @import("issue_pr_search.zig");
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 420 }, 1));
    defer t.deinit();

    var state: view.IssuesViewState = .{ .selected_number = 42 };
    const items = [_]search.ForgeSearchItem{
        .{
            .kind = .issue,
            .number = 42,
            .title = "Port right dock workbench v2",
            .body = "Calm Targino tokens and underlined tabs.",
            .state = .open,
            .author = "alice",
        },
        .{
            .kind = .issue,
            .number = 7,
            .title = "Closed legacy bug",
            .state = .closed,
            .author = "bob",
        },
    };
    const IssuesScreen = struct {
        st: *view.IssuesViewState,
        rows: []const search.ForgeSearchItem,
        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            _ = try view.draw_issues(self.st, c, self.rows);
        }
    };
    var screen: IssuesScreen = .{ .st = &state, .rows = &items };
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("issues_view") != null);
    try testing.expect(ctx.find_tag("issue_row_42") != null);
    try testing.expectEqual(null, ctx.find_tag("issue_row_7"));
    try testing.expect(ctx.find_tag("issue_detail_card") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"#42\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Port right dock workbench v2\"") != null);
}

test "Pull requests: draw_issues scrolls overflow items and renders cleanly in cell mode" {
    const view = @import("pull_requests_view.zig");
    const search = @import("issue_pr_search.zig");

    var items: [25]search.ForgeSearchItem = undefined;
    var titles: [25][32]u8 = undefined;
    for (&items, &titles, 0..) |*item, *title_buf, i| {
        const title = std.mem.print(title_buf, "Issue item {d}", .{i + 1}) catch unreachable;
        item.* = .{
            .kind = .issue,
            .number = @intCast(i + 1),
            .title = title,
            .body = "Detailed description",
            .state = .open,
            .author = "dev",
        };
    }

    const IssuesScreen = struct {
        st: *view.IssuesViewState,
        rows: []const search.ForgeSearchItem,
        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            _ = try view.draw_issues(self.st, c, self.rows);
        }
    };

    // Pixel mode: short viewport virtualizes and scrolls to item #25 via wheel.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 480, .height = 220 }, 1));
        defer t.deinit();
        var state: view.IssuesViewState = .{};
        var screen: IssuesScreen = .{ .st = &state, .rows = &items };
        _ = try t.settle(ctx, &screen);
        try testing.expect(ctx.find_tag("issue_row_1") != null);
        try testing.expectEqual(@as(?titan.Id, null), ctx.find_tag("issue_row_25"));

        const list_id = ctx.find_tag("issues_list") orelse return error.TagNotFound;
        const list_box = ctx.box_of(list_id) orelse return error.TagNotFound;
        try t.push(.{ .wheel = .{ .position = list_box.center(), .delta = .{ .x = 0, .y = 60 } } });
        _ = try t.settle(ctx, &screen);
        try testing.expect(ctx.find_tag("issue_row_25") != null);
    }

    // Cell mode (TUI): renders rows and selected detail without pixel overrides.
    {
        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .cells(80, 20));
        defer t.deinit();
        var state: view.IssuesViewState = .{ .selected_number = 1 };
        var screen: IssuesScreen = .{ .st = &state, .rows = items[0..4] };
        _ = try t.settle(ctx, &screen);
        try testing.expect(ctx.find_tag("issue_row_1") != null);
        try testing.expect(ctx.find_tag("issue_detail_card") != null);
        try testing.expect(std.mem.find(u8, t.recorded(), "\"Issue item 1\"") != null);
    }
}
