//! The UI owns request identity, cached answers, and the draft in Settings.
const PullRequests = @This();
const std = @import("std");
const gh = @import("github.zig");
const CACHE_MAX = 32;
pub const TTL_MS = 3 * 60 * 1000;
const TABS_MAX = 8;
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

pub fn close_selected(state: *PullRequests) void {
    const number = state.selected orelse return;
    const at = std.mem.findScalar(gh.Number, state.tabs[0..state.tabs_len], number) orelse
        unreachable;
    @memmove(state.tabs[at .. state.tabs_len - 1], state.tabs[at + 1 .. state.tabs_len]);
    state.tabs_len -= 1;
    state.open(null);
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
