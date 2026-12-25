//! The UI owns request identity, cached answers, and the draft in Settings.
const PullRequests = @This();
const std = @import("std");
const gh = @import("github.zig");
const issue_pr_search = @import("issue_pr_search.zig");
const CACHE_MAX = 32;
pub const TTL_MS = 3 * 60 * 1000;
pub const TABS_MAX = 8;
pub const WHO_FILTERS = std.enums.values(gh.Who).len;
const LIST_WINDOWS = std.enums.values(gh.StateFilter).len * WHO_FILTERS;
const Cache = struct { request: gh.Request, at: u64, answer: gh.Answer };
pub const SettingsStatus = union(enum) { idle, signed_in: []const u8, failed: []const u8 };
const Operation = union(enum) { discover, test_token, remove, request: gh.Request };

// Each app instance is bound to one project by the platform adapter.
project: bool = false,
source: ?gh.TokenSource = null,
filters: gh.Filters = .{},
list_windows: [LIST_WINDOWS]ListWindow = @splat(.{}),
selected: ?gh.Number = null,
tabs: [TABS_MAX]gh.Number = undefined,
tabs_len: u8 = 0,
section: Section = .summary,
opened_file: ?u32 = null,
cache: [CACHE_MAX]Cache = undefined,
cache_len: u8 = 0,
settings: ?gh.Answer = null,
draft: gh.Token = .{},
queued: ?gh.Work = null,
active: ?Operation = null,
url: [512:0]u8 = @splat(0),
url_len: u16 = 0,
search_bytes: [128]u8 = undefined,
search_len: u32 = 0,
search_open: bool = false,

pub const Section = enum { summary, timeline, files };

const ListWindow = struct {
    shown: u16 = 0,
    at_end: bool = false,
};

pub fn deinit(state: *PullRequests) void {
    state.clear_cache();
    if (state.settings) |*answer| answer.deinit();
    if (state.queued) |*work| if (work.* == .test_token) work.test_token.clear();
    state.draft.clear();
    state.* = undefined;
}

fn clear_cache(state: *PullRequests) void {
    for (state.cache[0..state.cache_len]) |*entry| entry.answer.deinit();
    state.cache_len = 0;
}

pub fn open(state: *PullRequests, number: ?gh.Number) void {
    state.selected = number;
    state.section = .summary;
    state.opened_file = null;
    if (number) |id| {
        if (std.mem.findScalar(gh.Number, state.tabs[0..state.tabs_len], id) != null) return;
        if (state.tabs_len == TABS_MAX) {
            @memmove(state.tabs[0 .. TABS_MAX - 1], state.tabs[1..]);
            state.tabs_len -= 1;
        }
        state.tabs[state.tabs_len] = id;
        state.tabs_len += 1;
    }
}
pub fn search_query(state: *const PullRequests) []const u8 {
    return state.search_bytes[0..state.search_len];
}

pub fn close(state: *PullRequests, number: gh.Number) void {
    const at = std.mem.findScalar(gh.Number, state.tabs[0..state.tabs_len], number) orelse
        unreachable;
    @memmove(state.tabs[at .. state.tabs_len - 1], state.tabs[at + 1 .. state.tabs_len]);
    state.tabs_len -= 1;
    if (state.selected == number) state.open(null);
}

pub fn entry_for(state: *const PullRequests, request: gh.Request) ?*const Cache {
    for (state.cache[0..state.cache_len]) |*entry| {
        if (std.meta.eql(entry.request, request)) return entry;
    }
    return null;
}

pub fn discover(state: *PullRequests) void {
    if (state.source != null or state.active != null or state.queued != null) return;
    state.queued = .discover;
}

pub fn ask(state: *PullRequests, request: gh.Request, now: u64, force: bool) void {
    if (state.active != null or state.queued != null or state.source == null) return;
    if (!force) if (state.entry_for(request)) |entry| {
        if (now -| entry.at < TTL_MS) return;
    };
    state.queued = .{ .request = request };
}

pub fn busy(state: *const PullRequests) bool {
    return state.active != null or state.queued != null;
}

pub fn test_or_remove(state: *PullRequests, remove: bool) void {
    if (state.busy()) return;
    if (state.settings) |*answer| answer.deinit();
    state.settings = null;
    state.queued = if (remove) .remove else .{ .test_token = state.draft };
    state.draft.clear();
}

/// Move work into the adapter's request slot without retaining the entered credential.
pub fn take(state: *PullRequests, out: *gh.Work) bool {
    std.debug.assert(state.active == null);
    const work = if (state.queued) |*job| job else return false;
    state.active = switch (work.*) {
        .discover => .discover,
        .test_token => .test_token,
        .remove => .remove,
        .request => |key| .{ .request = key },
    };
    out.* = work.*;
    if (work.* == .test_token) work.test_token.clear();
    state.queued = null;
    return true;
}

pub fn receive(state: *PullRequests, incoming: gh.Answer, now: u64) void {
    const operation = state.active orelse unreachable;
    state.active = null;
    if (state.source != null and state.source != incoming.source) state.clear_cache();
    state.source = incoming.source;
    switch (operation) {
        .discover => {
            var owned = incoming;
            owned.deinit();
        },
        .test_token, .remove => {
            if (incoming.settings != null and incoming.settings.? != .failed) {
                state.clear_cache();
                state.draft.clear();
            }
            if (state.settings) |*answer| answer.deinit();
            state.settings = incoming;
        },
        .request => |key| {
            for (state.cache[0..state.cache_len]) |*entry| {
                if (std.meta.eql(entry.request, key)) {
                    entry.answer.deinit();
                    entry.* = .{ .request = key, .answer = incoming, .at = now };
                    return;
                }
            }
            if (state.cache_len == CACHE_MAX) state.clear_cache();
            state.cache[state.cache_len] = .{ .request = key, .answer = incoming, .at = now };
            state.cache_len += 1;
        },
    }
}

pub fn settings_status(state: *const PullRequests) SettingsStatus {
    if (state.settings) |answer| if (answer.settings) |status| return switch (status) {
        .signed_in => |login| .{ .signed_in = login },
        .failed => |message| .{ .failed = message },
        .removed => .idle,
    };
    return .idle;
}

pub fn take_url(state: *PullRequests) ?[:0]const u8 {
    const len = state.url_len;
    if (len == 0) return null;
    state.url_len = 0;
    return state.url[0..len :0];
}

pub fn browse(state: *PullRequests, repo: gh.Repo, number: u32) void {
    // Open only the URL built from the validated origin, not a URL from a response body.
    const path = std.mem.printSentinel(&state.url, "https://github.com/{s}/{s}/pull/{d}", .{
        repo.owner, repo.name, number,
    }, 0) catch return;
    state.url_len = @intCast(path.len);
}

fn kind_from_url(url: []const u8) issue_pr_search.ForgeItemKind {
    if (std.mem.find(u8, url, "/issues/") != null) return .issue;
    return .pr;
}

pub fn row_to_search_item(row: gh.Row) issue_pr_search.ForgeSearchItem {
    const item_state: issue_pr_search.ForgeItemState = switch (row.state) {
        .open => if (row.isDraft) .draft else .open,
        .merged => .merged,
        .closed => .closed,
    };
    return .{
        .kind = kind_from_url(row.url),
        .number = row.number,
        .title = row.title,
        .body = "",
        .state = item_state,
        .author = if (row.author) |author| author.login else "",
        .updated_at = row.updatedAt,
    };
}

pub fn detail_to_search_item(detail: gh.Detail) issue_pr_search.ForgeSearchItem {
    const pull = detail.pull;
    const item_state: issue_pr_search.ForgeItemState = if (pull.merged_at != null)
        .merged
    else switch (pull.state) {
        .open => if (pull.draft) .draft else .open,
        .merged => .merged,
        .closed => .closed,
    };
    return .{
        .kind = kind_from_url(pull.html_url),
        .number = pull.number,
        .title = pull.title,
        .body = pull.body orelse "",
        .state = item_state,
        .author = if (pull.user) |user| user.login else "",
        .updated_at = "",
    };
}

/// Populates `catalog` from all cached list and detail answers in `state`.
/// Preserves existing non-empty fields when list rows and fetched details share an item.
pub fn collect_search_items(
    state: *const PullRequests,
    gpa: std.mem.Allocator,
    catalog: *issue_pr_search.ForgeCatalog,
) std.mem.Allocator.Error!void {
    for (state.cache[0..state.cache_len]) |*entry| {
        const payload = entry.answer.payload orelse continue;
        switch (payload) {
            .failed => {},
            .rows => |list| {
                for (0..list.len) |i| {
                    try catalog.upsert(gpa, row_to_search_item(list.get(i)));
                }
            },
            .detail => |detail| {
                try catalog.upsert(gpa, detail_to_search_item(detail));
            },
        }
    }
}

test "PullRequests: collect_search_items populates catalog from cached rows and details" {
    const testing = std.testing;
    const gpa = testing.allocator;

    var prs: PullRequests = .{ .project = true, .source = .keychain };
    defer prs.deinit();

    // Inject a cached list response containing both PRs and an issue.
    var list_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer list_arena.deinit();
    var rows: gh.List = .empty;
    try rows.append(list_arena.allocator(), .{
        .number = 42,
        .title = "Fix scroll bar thumb",
        .state = .open,
        .url = "https://github.com/acme/ship/pull/42",
        .updatedAt = "2026-12-09T10:00:00Z",
        .author = .{ .login = "alice" },
    });
    try rows.append(list_arena.allocator(), .{
        .number = 99,
        .title = "Track auth token expiry",
        .state = .open,
        .url = "https://github.com/acme/ship/issues/99",
        .updatedAt = "2026-12-09T12:00:00Z",
        .author = .{ .login = "bob" },
    });
    try rows.append(list_arena.allocator(), .{
        .number = 15,
        .title = "WIP draft refactor",
        .state = .open,
        .isDraft = true,
        .url = "https://github.com/acme/ship/pull/15",
        .updatedAt = "2026-12-09T13:00:00Z",
    });

    prs.ask(.{ .list = .{} }, 100, true);
    var work: gh.Work = undefined;
    try testing.expect(prs.take(&work));
    prs.receive(.{ .arena = list_arena, .source = .keychain, .payload = .{ .rows = rows } }, 100);

    // Inject a cached detail response for PR #42 with body text.
    const detail_arena = std.heap.ArenaAllocator.init(gpa);
    prs.ask(.{ .detail = @fromBackingInt(@as(u32, 42)) }, 200, true);
    try testing.expect(prs.take(&work));
    prs.receive(.{
        .arena = detail_arena,
        .source = .keychain,
        .payload = .{ .detail = .{
            .repo = .{ .owner = "acme", .name = "ship" },
            .pull = .{
                .number = 42,
                .title = "Fix scroll bar thumb",
                .body = "Updates vbar_id calculation when scrolling long documents.",
                .state = .open,
                .user = .{ .login = "alice" },
                .html_url = "https://github.com/acme/ship/pull/42",
            },
        } },
    }, 200);

    var catalog: issue_pr_search.ForgeCatalog = .{};
    defer catalog.deinit(gpa);
    try prs.collect_search_items(gpa, &catalog);

    try testing.expectEqual(@as(usize, 3), catalog.count());
    const pr42 = catalog.find_by_number(42).?;
    try testing.expectEqual(issue_pr_search.ForgeItemKind.pr, pr42.kind);
    try testing.expectEqual(issue_pr_search.ForgeItemState.open, pr42.state);
    try testing.expectEqualStrings("2026-12-09T10:00:00Z", pr42.updated_at);
    try testing.expect(std.mem.find(u8, pr42.body, "vbar_id") != null);

    const issue99 = catalog.find_by_number(99).?;
    try testing.expectEqual(issue_pr_search.ForgeItemKind.issue, issue99.kind);

    const draft15 = catalog.find_by_number(15).?;
    try testing.expectEqual(issue_pr_search.ForgeItemState.draft, draft15.state);

    // Body search finds PR #42 via detail body;
    // empty search orders newest open first (#99, #42, #15).

    var hits: [issue_pr_search.RESULTS_MAX]issue_pr_search.SearchHit = undefined;
    const body_hits = catalog.search("vbar_id", &hits);
    try testing.expectEqual(@as(usize, 1), body_hits.len);
    try testing.expectEqual(@as(u32, 42), catalog.get(body_hits[0].index).number);

    const recent = catalog.search("", &hits);
    try testing.expectEqual(@as(usize, 3), recent.len);
    try testing.expectEqual(@as(u32, 99), catalog.get(recent[0].index).number);
    try testing.expectEqual(@as(u32, 42), catalog.get(recent[1].index).number);
    try testing.expectEqual(@as(u32, 15), catalog.get(recent[2].index).number);
}
