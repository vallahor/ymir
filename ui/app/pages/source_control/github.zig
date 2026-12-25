//! GitHub requests and wire types. Credentials never travel in the answer.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const AError = Allocator.Error;
pub const ROWS_MAX = 100;
pub const BYTES_MAX = 16 << 20;
pub const API = "https://api.github.com/";
pub const LIST_QUERY = "query($q:String!){search(query:$q,type:ISSUE,first:100){" ++
    "nodes{... on PullRequest{number title state url updatedAt isDraft author{login} " ++
    "comments{totalCount} commits(last:1){nodes{commit{statusCheckRollup{state}}}}}}}}";
pub const READ_ERROR = "GitHub's answer could not be read";
pub const NO_REMOTE = "This project has no GitHub remote (origin)";
pub const NO_ANSWER = "GitHub did not answer";
pub const TokenSource = enum { none, keychain, environment };
pub const Token = struct {
    bytes: [255]u8 = @splat(0),
    len: u8 = 0,

    pub fn value(token: *const Token) []const u8 {
        return token.bytes[0..token.len];
    }

    pub fn clear(token: *Token) void {
        std.crypto.secureZero(u8, &token.bytes);
        token.len = 0;
    }
};

pub fn token_ok(value: []const u8) bool {
    if (value.len < 20 or value.len > 255) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}

pub const Repo = struct { owner: []const u8, name: []const u8 };
pub const RemoteError = error{NoRemote};

pub fn repo_from_origin(origin: []const u8) RemoteError!Repo {
    const url = std.mem.trim(u8, origin, " \t\r\n");
    const prefix = "git@github.com:";
    const path = if (std.mem.startsWith(u8, url, prefix)) url[prefix.len..] else path: {
        _, const authority = std.mem.cut(u8, url, "://") orelse return error.NoRemote;
        const address, const tail = std.mem.cutScalar(u8, authority, '/') orelse
            return error.NoRemote;
        const unported = if (std.mem.findScalarLast(u8, address, '@')) |at|
            address[at + 1 ..]
        else
            address;
        const host = if (std.mem.cutScalar(u8, unported, ':')) |pair| pair[0] else unported;
        if (!std.ascii.eqlIgnoreCase(host, "github.com") and
            !std.ascii.eqlIgnoreCase(host, "www.github.com")) return error.NoRemote;
        break :path tail;
    };
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const repo = std.mem.cutSuffix(u8, trimmed, ".git") orelse trimmed;
    const owner, const name = std.mem.cutScalar(u8, repo, '/') orelse return error.NoRemote;
    if (!name_ok(owner, false) or !name_ok(name, true)) return error.NoRemote;
    return .{ .owner = owner, .name = name };
}

fn name_ok(name: []const u8, dots: bool) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') continue;
        if (dots and byte == '.') continue;
        return false;
    }
    return true;
}

pub const StateFilter = enum { open, closed, all };
pub const Who = enum { anyone, mine, review };
pub const Filters = struct { state: StateFilter = .open, who: Who = .anyone };
pub const Number = enum(u32) { _ };
pub const Request = union(enum) { list: Filters, detail: Number };
pub const Work = union(enum) { discover, test_token: Token, remove, request: Request };

pub fn search(arena: Allocator, repo: Repo, filters: Filters) AError![]const u8 {
    const state = switch (filters.state) {
        .open => " is:open",
        .closed => " is:closed",
        .all => "",
    };
    const who = switch (filters.who) {
        .anyone => "",
        .mine => " author:@me",
        .review => " review-requested:@me",
    };
    return arena.print("repo:{s}/{s} is:pr{s}{s} sort:updated-desc", .{
        repo.owner, repo.name, state, who,
    });
}

pub const Call = struct { path: []const u8, search_terms: ?[]const u8 = null };

pub fn fixture_name(arena: Allocator, call: Call) AError![]const u8 {
    const name = if (call.search_terms) |terms|
        try arena.print("graphql {s}", .{terms})
    else if (std.mem.cutScalar(u8, call.path, '?')) |parts|
        parts[0]
    else
        call.path;
    var result: std.ArrayList(u8) = try .initCapacity(arena, name.len + ".json".len);
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-') {
            result.appendAssumeCapacity(byte);
        } else if (result.items.len > 0 and result.items[result.items.len - 1] != '_') {
            result.appendAssumeCapacity('_');
        }
    }
    if (result.items.len > 0 and result.items[result.items.len - 1] == '_') _ = result.pop();
    result.appendSliceAssumeCapacity(".json");
    return result.items;
}

pub const Response = struct {
    status: u16 = 0,
    body: []const u8 = "",
    remaining: ?u32 = null,
    reset: u64 = 0,

    pub fn ok(response: Response) bool {
        return response.status >= 200 and response.status < 300;
    }
};

pub fn parse_response(raw: []const u8) Response {
    var response: Response = .{};
    var rest = raw;
    for (0..8) |_| {
        if (!std.mem.startsWith(u8, rest, "HTTP/")) break;
        const head, const body = std.mem.cut(u8, rest, "\r\n\r\n") orelse
            std.mem.cut(u8, rest, "\n\n") orelse .{ rest, "" };
        rest = body;
        var lines = std.mem.splitScalar(u8, head, '\n');
        var words = std.mem.tokenizeAny(u8, lines.next() orelse "", " \r");
        _ = words.next();
        response = .{ .status = integer(u16, words.next() orelse "") orelse 0, .body = body };
        while (lines.next()) |line| {
            const key, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-remaining")) {
                response.remaining = integer(u32, value);
            } else if (std.ascii.eqlIgnoreCase(key, "x-ratelimit-reset")) {
                response.reset = integer(u64, value) orelse 0;
            }
        }
        if (!response.ok()) break;
    }
    return response;
}

fn integer(comptime T: type, value: []const u8) ?T {
    return std.fmt.parseInt(T, std.mem.trim(u8, value, " \r\t"), 10) catch null;
}

pub fn api_error(arena: Allocator, res: Response, authenticated: bool) AError![]const u8 {
    switch (res.status) {
        0 => return NO_ANSWER,
        401 => return "GitHub refused the token (401 Bad credentials)",
        403, 429 => if (res.remaining == 0) {
            return arena.print(
                "GitHub's rate limit is used up (resets at {d:0>2}:{d:0>2} UTC){s}",
                .{
                    (res.reset / 3600) % 24,
                    (res.reset / 60) % 60,
                    if (authenticated) "" else "; a token raises it",
                },
            );
        },
        404 => if (!authenticated) return "Not found (a private repo needs a token)",
        else => {},
    }
    const Message = struct { message: []const u8 = "" };
    const message: Message = decode(Message, arena, res.body) catch .{};
    if (message.message.len > 0) {
        return arena.print("GitHub: {d} {s}", .{ res.status, message.message });
    }
    return arena.print("GitHub: HTTP {d}", .{res.status});
}

pub const User = struct { login: []const u8 = "" };
pub const State = enum {
    open,
    closed,
    merged,

    pub fn jsonParse(
        arena: Allocator,
        source: *std.json.Scanner,
        options: std.json.ParseOptions,
    ) std.json.ParseError(std.json.Scanner)!State {
        const value = try std.json.innerParse([]const u8, arena, source, options);
        const states = std.StaticStringMap(State).initComptime(.{
            .{ "open", .open },     .{ "closed", .closed }, .{ "OPEN", .open },
            .{ "CLOSED", .closed }, .{ "MERGED", .merged },
        });
        return states.get(value) orelse error.UnexpectedToken;
    }
};
pub const Rollup = enum { SUCCESS, FAILURE, ERROR, EXPECTED, PENDING };
pub const Row = struct {
    number: u32,
    title: []const u8,
    state: State = .open,
    url: []const u8 = "",
    updatedAt: []const u8 = "",
    isDraft: bool = false,
    author: ?User = null,
    comments: struct { totalCount: u32 = 0 } = .{},
    commits: struct { nodes: []const Commit = &.{} } = .{},

    const Commit = struct {
        commit: struct { statusCheckRollup: ?struct { state: Rollup } = null } = .{},
    };
};

pub const List = std.MultiArrayList(Row);
pub const SearchAnswer = struct {
    data: ?struct { search: struct { nodes: []const ?Row = &.{} } = .{} } = null,
    errors: []const struct { message: []const u8 } = &.{},
};

pub const Pull = struct {
    number: u32,
    title: []const u8,
    body: ?[]const u8 = null,
    state: State = .open,
    draft: bool = false,
    merged_at: ?[]const u8 = null,
    user: ?User = null,
    html_url: []const u8 = "",
    base: Ref = .{},
    head: Ref = .{},
    labels: []const struct { name: []const u8 = "" } = &.{},
    requested_reviewers: []const User = &.{},
    const Ref = struct { ref: []const u8 = "", sha: []const u8 = "" };
};

pub const File = struct {
    filename: []const u8,
    additions: u32 = 0,
    deletions: u32 = 0,
    patch: ?[]const u8 = null,
    /// The changed lines that `patch` pairs, counted once when the answer arrives.
    modified: u32 = 0,
};
pub const ReviewState = enum { APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED, PENDING };
pub const Comment = struct {
    user: ?User = null,
    body: ?[]const u8 = null,
    created_at: []const u8 = "",
    submitted_at: ?[]const u8 = null,
    state: ?ReviewState = null,
    path: ?[]const u8 = null,

    pub fn time(comment: Comment) []const u8 {
        return comment.submitted_at orelse comment.created_at;
    }
};
pub const Check = struct { name: []const u8, state: CheckState };
pub const CheckState = enum(u8) { fail, pending, pass, skip };
pub const Conclusion = enum {
    success,
    failure,
    neutral,
    cancelled,
    skipped,
    timed_out,
    action_required,
    stale,
    startup_failure,
};
pub const Runs = struct {
    check_runs: []const struct {
        name: []const u8,
        status: RunStatus,
        conclusion: ?Conclusion = null,
    } = &.{},
    const RunStatus = enum { queued, in_progress, completed, waiting, requested, pending };
};
pub const Statuses = struct {
    statuses: []const struct { context: []const u8, state: StatusState } = &.{},
    const StatusState = enum { success, failure, @"error", pending, expected };
};
pub const Detail = struct {
    repo: Repo,
    pull: Pull,
    files: std.MultiArrayList(File) = .empty,
    timeline: std.MultiArrayList(Comment) = .empty,
    checks: std.MultiArrayList(Check) = .empty,
};
pub const Payload = union(enum) { failed: []const u8, rows: List, detail: Detail };
pub const Answer = struct {
    arena: std.heap.ArenaAllocator,
    source: TokenSource = .none,
    settings: ?union(enum) { signed_in: []const u8, failed: []const u8, removed } = null,
    payload: ?Payload = null,

    pub fn deinit(answer: *Answer) void {
        answer.arena.deinit();
        answer.* = undefined;
    }
};

pub const DecodeError = error{InvalidAnswer};
pub fn decode(comptime T: type, arena: Allocator, body: []const u8) DecodeError!T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch error.InvalidAnswer;
}
