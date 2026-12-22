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
    \\{"number":9,"title":"Update notes"},{"number":8,"title":"Bump deps"}]}}}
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

    /// The + launcher no longer offers the view (docs/gui-parity.md:23); the tests of the
    /// kept surface code set the surface as the removed menu item did.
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
        try testing.expect(try s.answer());
    }
};

// no reference test: the reference launcher has Git and Pull requests; user decision
// docs/gui-parity.md:23 removes them (row docs/gui-parity.md:62, F10).
test "Pull requests: the + launcher lists neither Git nor Pull requests; G and L pick nothing" {
    var s: Screen = undefined;
    try s.init(false);
    defer s.deinit();
    try s.click("center_plus");
    try testing.expect(s.ctx.find_tag("view_files") != null);
    try testing.expect(s.ctx.find_tag("view_git") == null);
    try testing.expect(s.ctx.find_tag("view_pulls") == null);
    try testing.expect(!s.shows("\"Pull requests\""));
    try testing.expect(!s.shows("\"Git\""));
    for ([_]u21{ 'G', 'L' }) |key| {
        try s.renderer.type_char(key);
        try s.draw();
        try testing.expectEqual(.diff, s.app.diff.surface);
        try testing.expect(s.ctx.find_tag("view_files") != null);
    }
    try s.press(.end, .{});
    try s.press(.enter, .{});
    try testing.expect(s.app.diff.surface != .pulls);
    try testing.expect(s.app.diff.surface != .git);
}

// no reference test: git grep -n -i -e 'pull request\|pulls' a0301b53d -- 'src/gui/*_test.odin'
// (none); the view stays for a later return, reached here through `Screen.open_pulls`.
test "Pull requests: fake replies, loading, filters, empty, error, retry and refresh" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    try s.open_pulls();
    try testing.expect(s.shows("Loading…"));
    try testing.expect(s.ctx.find_tag("pr_loading") != null);
    try testing.expect(s.shows("icon=loader_circle"));
    s.renderer.clock_ms += 250;
    try s.draw();
    try testing.expect(s.ctx.wake_at_ms != null);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("A GitHub token is needed"));
    try s.authenticate();
    try testing.expect(s.shows("Add login"));
    try s.click("pr_mine");
    try testing.expectEqual(.mine, s.app.pulls.filters.who);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("No pull requests match"));
    try s.click("pr_closed");
    try testing.expectEqual(.closed, s.app.pulls.filters.state);
    try testing.expect(try s.answer());
    try testing.expect(s.shows("GitHub could not be read"));
    try testing.expect(s.shows("GitHub: Fixture search failed"));
    try s.click("pr_retry");
    try testing.expect(try s.answer());
    try s.click("pr_open");
    try s.click("pr_anyone");
    try testing.expect(s.shows("Add login"));
    try s.click("pr_refresh");
    try testing.expect(try s.answer());
}

// no reference test: git grep -n -i -e 'pull request\|pulls' a0301b53d -- 'src/gui/*_test.odin'
// (none); the view stays for a later return, reached here through `Screen.open_pulls`.
test "Pull requests: Tab reveals a clipped row; Enter and Space open the numbered detail" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    try s.open_pulls();
    try testing.expect(try s.answer());
    try s.authenticate();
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
// (none); the view stays for a later return, reached here through `Screen.open_pulls`.
test "Pull requests: shrinking keeps the list end; reverse Tabs reveal the first row" {
    var s: Screen = undefined;
    try s.init(true);
    defer s.deinit();
    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    try s.renderer.push(.{ .resize = .{ .width = 1400, .height = 900 } });
    try s.draw();
    try s.open_pulls();
    try testing.expect(try s.answer());
    try s.authenticate();
    try testing.expect(s.shows("Add login"));
    try testing.expect(s.shows("Bump deps"));

    s.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 290 }, 1);
    try s.renderer.push(.{ .resize = .{ .width = 1400, .height = 290 } });
    try s.draw();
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
