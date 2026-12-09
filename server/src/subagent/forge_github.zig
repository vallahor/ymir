//! Native GitHub Issue and PR forge client core: typed models, origin parsing, REST/GraphQL
//! decoding, safe request builders, and bounded HTTPS transport.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const API_BASE = "https://api.github.com";
pub const API_VERSION = "2022-11-28";
pub const USER_AGENT = "ymir-server";

pub const RESPONSE_BYTES_MAX: u32 = 4 << 20;
pub const REQUEST_BODY_BYTES_MAX: u32 = 256 * 1024;
pub const PER_PAGE_DEFAULT: u32 = 30;
pub const PER_PAGE_MAX: u32 = 100;
pub const ITEMS_MAX: u32 = 100;
pub const OWNER_BYTES_MAX: u32 = 100;
pub const REPO_BYTES_MAX: u32 = 100;
pub const SHA_BYTES_MIN: u32 = 7;
pub const SHA_BYTES_MAX: u32 = 64;
pub const TOKEN_BYTES_MIN: u32 = 20;
pub const TOKEN_BYTES_MAX: u32 = 255;
pub const ERROR_MESSAGE_BYTES_MAX: u32 = 240;
pub const TRANSFER_BUFFER_BYTES: u32 = 16 * 1024;
pub const HEADERS_SCAN_MAX: u32 = 256;

pub const ForgeKind = enum {
    issue,
    pr,
    auto,
};

pub const ItemState = enum {
    open,
    closed,
    merged,
    all,

    pub fn jsonParse(
        arena: Allocator,
        source: *std.json.Scanner,
        options: std.json.ParseOptions,
    ) std.json.ParseError(std.json.Scanner)!ItemState {
        const raw = try std.json.innerParse([]const u8, arena, source, options);
        return parse_item_state(raw) orelse error.UnexpectedToken;
    }

    pub fn query_value(state: ItemState) ?[]const u8 {
        return switch (state) {
            .open => "open",
            .closed => "closed",
            .all => "all",
            .merged => null,
        };
    }
};

pub fn parse_item_state(raw: []const u8) ?ItemState {
    const map = std.StaticStringMap(ItemState).initComptime(.{
        .{ "open", .open },
        .{ "closed", .closed },
        .{ "merged", .merged },
        .{ "all", .all },
        .{ "OPEN", .open },
        .{ "CLOSED", .closed },
        .{ "MERGED", .merged },
    });
    return map.get(raw);
}

pub const CheckState = enum {
    passing,
    failing,
    pending,
    none,
};

pub const CheckRunStatus = enum {
    queued,
    in_progress,
    completed,
    waiting,
    requested,
    pending,
    unknown,
};

pub const CheckRunConclusion = enum {
    success,
    failure,
    neutral,
    cancelled,
    skipped,
    timed_out,
    action_required,
    stale,
    startup_failure,
    none,
    unknown,
};

pub fn parse_check_status(raw: ?[]const u8) CheckRunStatus {
    const text = raw orelse return .unknown;
    const map = std.StaticStringMap(CheckRunStatus).initComptime(.{
        .{ "queued", .queued },
        .{ "in_progress", .in_progress },
        .{ "completed", .completed },
        .{ "waiting", .waiting },
        .{ "requested", .requested },
        .{ "pending", .pending },
        .{ "QUEUED", .queued },
        .{ "IN_PROGRESS", .in_progress },
        .{ "COMPLETED", .completed },
        .{ "WAITING", .waiting },
        .{ "REQUESTED", .requested },
        .{ "PENDING", .pending },
    });
    return map.get(text) orelse .unknown;
}

pub fn parse_check_conclusion(raw: ?[]const u8) CheckRunConclusion {
    const text = raw orelse return .none;
    if (text.len == 0) return .none;
    const conclusions = std.StaticStringMap(CheckRunConclusion).initComptime(.{
        .{ "success", .success },
        .{ "failure", .failure },
        .{ "neutral", .neutral },
        .{ "cancelled", .cancelled },
        .{ "skipped", .skipped },
        .{ "timed_out", .timed_out },
        .{ "action_required", .action_required },
        .{ "stale", .stale },
        .{ "startup_failure", .startup_failure },
        .{ "SUCCESS", .success },
        .{ "FAILURE", .failure },
        .{ "NEUTRAL", .neutral },
        .{ "CANCELLED", .cancelled },
        .{ "SKIPPED", .skipped },
        .{ "TIMED_OUT", .timed_out },
        .{ "ACTION_REQUIRED", .action_required },
        .{ "STALE", .stale },
        .{ "STARTUP_FAILURE", .startup_failure },
        .{ "ERROR", .failure },
    });
    return conclusions.get(text) orelse .unknown;
}

pub const ReviewDecision = enum {
    approved,
    changes_requested,
    comment,
    none,

    pub fn github_event(decision: ReviewDecision) ?[]const u8 {
        return switch (decision) {
            .approved => "APPROVE",
            .changes_requested => "REQUEST_CHANGES",
            .comment => "COMMENT",
            .none => null,
        };
    }
};

pub const ForgeAction = enum {
    get_issue,
    list_issues,
    comment_issue,
    close_issue,
    get_pr,
    list_prs,
    pr_diff,
    pr_checks,
    pr_comments,
    create_pr,
    review_pr,
};

pub const HttpMethod = enum {
    GET,
    POST,
    PATCH,

    pub fn std_method(method: HttpMethod) std.http.Method {
        return switch (method) {
            .GET => .GET,
            .POST => .POST,
            .PATCH => .PATCH,
        };
    }
};

pub const AcceptKind = enum {
    json,
    diff,

    pub fn header_value(kind: AcceptKind) []const u8 {
        return switch (kind) {
            .json => "application/vnd.github+json",
            .diff => "application/vnd.github.diff",
        };
    }
};

/// Bounded GitHub credential buffer. Formatting always redacts the secret.
pub const Token = struct {
    bytes: [TOKEN_BYTES_MAX]u8 = @splat(0),
    len: u8 = 0,

    pub const InitError = error{InvalidToken};

    pub fn init(raw: []const u8) InitError!Token {
        if (!token_ok(raw)) return error.InvalidToken;
        var token: Token = .{};
        @memcpy(token.bytes[0..raw.len], raw);
        token.len = @intCast(raw.len);
        return token;
    }

    pub fn value(token: *const Token) []const u8 {
        assert(token.len <= TOKEN_BYTES_MAX);
        return token.bytes[0..token.len];
    }

    pub fn clear(token: *Token) void {
        std.crypto.secureZero(u8, &token.bytes);
        token.len = 0;
    }

    pub fn format(_: Token, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.writeAll("[redacted]");
    }
};

pub fn token_ok(value: []const u8) bool {
    if (value.len < TOKEN_BYTES_MIN or value.len > TOKEN_BYTES_MAX) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

pub const RepoRef = struct {
    owner: []const u8,
    name: []const u8,
};

pub const RemoteError = error{NoRemote};

/// Parses a GitHub repository owner and name from an origin remote URL.
/// Supports `git@github.com:owner/repo(.git)`, `https://github.com/owner/repo(.git)`,
/// and `ssh://git@github.com/owner/repo(.git)`.
pub fn repo_from_origin(origin: []const u8) RemoteError!RepoRef {
    const url = std.mem.trim(u8, origin, " \t\r\n");
    if (url.len == 0) return error.NoRemote;
    for (url) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return error.NoRemote;
    }
    const path = extract_github_path(url) orelse return error.NoRemote;
    return parse_owner_name_path(path) orelse error.NoRemote;
}

fn extract_github_path(url: []const u8) ?[]const u8 {
    const scp_prefix = "git@github.com:";
    if (url.len > scp_prefix.len and std.ascii.eqlIgnoreCase(url[0..scp_prefix.len], scp_prefix)) {
        return url[scp_prefix.len..];
    }
    const scheme, const rest = std.mem.cut(u8, url, "://") orelse return null;
    const scheme_ok = std.ascii.eqlIgnoreCase(scheme, "https") or
        std.ascii.eqlIgnoreCase(scheme, "ssh");
    if (!scheme_ok) return null;
    const authority, const tail = std.mem.cutScalar(u8, rest, '/') orelse return null;
    if (authority.len == 0) return null;
    const host_port = if (std.mem.findScalarLast(u8, authority, '@')) |at| blk: {
        if (at == 0) return null;
        break :blk authority[at + 1 ..];
    } else authority;
    const host = if (std.mem.cutScalar(u8, host_port, ':')) |parts| blk: {
        const port_text = parts[1];
        if (port_text.len == 0) return null;
        const port = std.fmt.parseInt(u16, port_text, 10) catch return null;
        if (port == 0) return null;
        break :blk parts[0];
    } else host_port;
    if (!is_github_host(host)) return null;
    return tail;
}

fn parse_owner_name_path(raw_path: []const u8) ?RepoRef {
    if (std.mem.findAny(u8, raw_path, "?#\\") != null) return null;
    const trimmed = std.mem.trimEnd(u8, raw_path, "/");
    const without_git = std.mem.cutSuffix(u8, trimmed, ".git") orelse trimmed;
    const owner, const rest = std.mem.cutScalar(u8, without_git, '/') orelse return null;
    if (std.mem.findScalar(u8, rest, '/') != null) return null;
    const repo: RepoRef = .{ .owner = owner, .name = rest };
    if (!validate_repo(repo)) return null;
    return repo;
}

pub fn is_github_host(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "github.com") or
        std.ascii.eqlIgnoreCase(host, "www.github.com");
}

pub fn validate_repo(repo: RepoRef) bool {
    return owner_ok(repo.owner) and repo_name_ok(repo.name);
}

pub fn owner_ok(name: []const u8) bool {
    if (name.len == 0 or name.len > OWNER_BYTES_MAX) return false;
    if (name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

pub fn repo_name_ok(name: []const u8) bool {
    if (name.len == 0 or name.len > REPO_BYTES_MAX) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.') continue;
        return false;
    }
    return true;
}

pub fn sha_ok(sha: []const u8) bool {
    if (sha.len < SHA_BYTES_MIN or sha.len > SHA_BYTES_MAX) return false;
    for (sha) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

pub fn git_ref_ok(ref: []const u8) bool {
    if (ref.len == 0 or ref.len > 255) return false;
    if (std.mem.find(u8, ref, "..") != null) return false;
    if (ref[0] == '/' or ref[ref.len - 1] == '/') return false;
    for (ref) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return false;
        if (byte == '~' or byte == '^' or byte == ':' or byte == '?' or byte == '*' or
            byte == '[' or byte == '\\')
        {
            return false;
        }
    }
    return true;
}

pub const Comment = struct {
    author: []const u8 = "",
    body: []const u8 = "",
    url: []const u8 = "",
    created_at: []const u8 = "",
};

pub const IssueDetail = struct {
    number: u32,
    title: []const u8,
    state: ItemState,
    body: []const u8 = "",
    author: []const u8 = "",
    labels: []const []const u8 = &.{},
    comments: []const Comment = &.{},
    url: []const u8 = "",
    is_pull_request: bool = false,
};

pub const ReviewComment = struct {
    author: []const u8 = "",
    path: []const u8 = "",
    line: u32 = 0,
    body: []const u8 = "",
    is_resolved: bool = false,
};

pub const CheckRun = struct {
    name: []const u8,
    status: CheckRunStatus = .unknown,
    conclusion: CheckRunConclusion = .none,
    details_url: []const u8 = "",

    pub fn state(run: CheckRun) CheckState {
        return switch (run.status) {
            .queued, .in_progress, .waiting, .requested, .pending => .pending,
            .completed, .unknown => switch (run.conclusion) {
                .success, .neutral, .skipped => .passing,
                .failure, .cancelled, .timed_out, .action_required, .startup_failure => .failing,
                .stale, .none, .unknown => if (run.status == .completed) .none else .pending,
            },
        };
    }
};

pub fn rollup_check_state(runs: []const CheckRun) CheckState {
    if (runs.len == 0) return .none;
    var has_pending = false;
    var has_passing = false;
    for (runs) |run| {
        switch (run.state()) {
            .failing => return .failing,
            .pending => has_pending = true,
            .passing => has_passing = true,
            .none => {},
        }
    }
    if (has_pending) return .pending;
    if (has_passing) return .passing;
    return .none;
}

pub const PrDetail = struct {
    number: u32,
    title: []const u8,
    state: ItemState,
    is_draft: bool = false,
    body: []const u8 = "",
    author: []const u8 = "",
    head_ref: []const u8 = "",
    base_ref: []const u8 = "",
    head_sha: []const u8 = "",
    labels: []const []const u8 = &.{},
    review_comments: []const ReviewComment = &.{},
    checks: []const CheckRun = &.{},
    url: []const u8 = "",

    pub fn check_state(pr: PrDetail) CheckState {
        return rollup_check_state(pr.checks);
    }
};

pub const DecodeError = Allocator.Error || error{
    InvalidJson,
    InvalidPayload,
    TooManyItems,
};

const RawUser = struct {
    login: []const u8 = "",
};

const RawLabel = struct {
    name: []const u8 = "",
};

const RawIssue = struct {
    number: u32 = 0,
    title: []const u8 = "",
    state: ItemState = .open,
    body: ?[]const u8 = null,
    user: ?RawUser = null,
    labels: []const RawLabel = &.{},
    html_url: []const u8 = "",
    pull_request: ?std.json.Value = null,
};

const RawComment = struct {
    user: ?RawUser = null,
    body: ?[]const u8 = null,
    html_url: []const u8 = "",
    created_at: []const u8 = "",
};

const RawGitRef = struct {
    ref: []const u8 = "",
    sha: []const u8 = "",
};

const RawPr = struct {
    number: u32 = 0,
    title: []const u8 = "",
    state: ItemState = .open,
    draft: bool = false,
    merged: bool = false,
    merged_at: ?[]const u8 = null,
    body: ?[]const u8 = null,
    user: ?RawUser = null,
    head: ?RawGitRef = null,
    base: ?RawGitRef = null,
    labels: []const RawLabel = &.{},
    html_url: []const u8 = "",
};

const RawReviewComment = struct {
    user: ?RawUser = null,
    path: []const u8 = "",
    line: ?u32 = null,
    original_line: ?u32 = null,
    body: ?[]const u8 = null,
};

const RawCheckRun = struct {
    name: []const u8 = "",
    status: ?[]const u8 = null,
    conclusion: ?[]const u8 = null,
    details_url: ?[]const u8 = null,
    html_url: ?[]const u8 = null,
};

const RawCheckRunsResponse = struct {
    total_count: u32 = 0,
    check_runs: []const RawCheckRun = &.{},
};

fn parse_json(comptime T: type, arena: Allocator, body: []const u8) DecodeError!T {
    if (body.len == 0) return error.InvalidJson;
    return std.json.parseFromSliceLeaky(T, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJson,
    };
}

fn convert_labels(arena: Allocator, raw: []const RawLabel) DecodeError![]const []const u8 {
    if (raw.len == 0) return &.{};
    if (raw.len > ITEMS_MAX) return error.TooManyItems;
    var out = try arena.alloc([]const u8, raw.len);
    var count: usize = 0;
    for (raw) |item| {
        if (item.name.len == 0) continue;
        out[count] = item.name;
        count += 1;
    }
    return out[0..count];
}

fn convert_issue(arena: Allocator, raw: RawIssue) DecodeError!IssueDetail {
    if (raw.number == 0) return error.InvalidPayload;
    if (raw.title.len == 0) return error.InvalidPayload;
    const labels = try convert_labels(arena, raw.labels);
    return .{
        .number = raw.number,
        .title = raw.title,
        .state = raw.state,
        .body = raw.body orelse "",
        .author = if (raw.user) |user| user.login else "",
        .labels = labels,
        .comments = &.{},
        .url = raw.html_url,
        .is_pull_request = raw.pull_request != null,
    };
}

fn convert_pr(arena: Allocator, raw: RawPr) DecodeError!PrDetail {
    if (raw.number == 0) return error.InvalidPayload;
    if (raw.title.len == 0) return error.InvalidPayload;
    const labels = try convert_labels(arena, raw.labels);
    const merged = raw.merged or (raw.merged_at != null and raw.merged_at.?.len > 0);
    const state: ItemState = if (merged) .merged else raw.state;
    return .{
        .number = raw.number,
        .title = raw.title,
        .state = state,
        .is_draft = raw.draft,
        .body = raw.body orelse "",
        .author = if (raw.user) |user| user.login else "",
        .head_ref = if (raw.head) |head| head.ref else "",
        .base_ref = if (raw.base) |base| base.ref else "",
        .head_sha = if (raw.head) |head| head.sha else "",
        .labels = labels,
        .review_comments = &.{},
        .checks = &.{},
        .url = raw.html_url,
    };
}

pub fn decode_issue(arena: Allocator, body: []const u8) DecodeError!IssueDetail {
    const raw = try parse_json(RawIssue, arena, body);
    return convert_issue(arena, raw);
}

pub fn decode_issue_list(arena: Allocator, body: []const u8) DecodeError![]const IssueDetail {
    const raw_list = try parse_json([]const RawIssue, arena, body);
    if (raw_list.len > ITEMS_MAX) return error.TooManyItems;
    const out = try arena.alloc(IssueDetail, raw_list.len);
    for (raw_list, 0..) |raw, idx| {
        out[idx] = try convert_issue(arena, raw);
    }
    return out;
}

pub fn decode_issue_comments(arena: Allocator, body: []const u8) DecodeError![]const Comment {
    const raw_list = try parse_json([]const RawComment, arena, body);
    if (raw_list.len > ITEMS_MAX) return error.TooManyItems;
    const out = try arena.alloc(Comment, raw_list.len);
    for (raw_list, 0..) |raw, idx| {
        out[idx] = .{
            .author = if (raw.user) |user| user.login else "",
            .body = raw.body orelse "",
            .url = raw.html_url,
            .created_at = raw.created_at,
        };
    }
    return out;
}

pub fn decode_pr(arena: Allocator, body: []const u8) DecodeError!PrDetail {
    const raw = try parse_json(RawPr, arena, body);
    return convert_pr(arena, raw);
}

pub fn decode_pr_list(arena: Allocator, body: []const u8) DecodeError![]const PrDetail {
    const raw_list = try parse_json([]const RawPr, arena, body);
    if (raw_list.len > ITEMS_MAX) return error.TooManyItems;
    const out = try arena.alloc(PrDetail, raw_list.len);
    for (raw_list, 0..) |raw, idx| {
        out[idx] = try convert_pr(arena, raw);
    }
    return out;
}

pub fn decode_review_comments(
    arena: Allocator,
    body: []const u8,
) DecodeError![]const ReviewComment {
    const raw_list = try parse_json([]const RawReviewComment, arena, body);
    if (raw_list.len > ITEMS_MAX) return error.TooManyItems;
    const out = try arena.alloc(ReviewComment, raw_list.len);
    for (raw_list, 0..) |raw, idx| {
        out[idx] = .{
            .author = if (raw.user) |user| user.login else "",
            .path = raw.path,
            .line = raw.line orelse raw.original_line orelse 0,
            .body = raw.body orelse "",
            .is_resolved = false,
        };
    }
    return out;
}

pub fn decode_check_runs(arena: Allocator, body: []const u8) DecodeError![]const CheckRun {
    const raw = try parse_json(RawCheckRunsResponse, arena, body);
    if (raw.check_runs.len > ITEMS_MAX) return error.TooManyItems;
    const out = try arena.alloc(CheckRun, raw.check_runs.len);
    for (raw.check_runs, 0..) |item, idx| {
        if (item.name.len == 0) return error.InvalidPayload;
        const details = if (item.details_url) |u|
            (if (u.len > 0) u else (item.html_url orelse ""))
        else
            (item.html_url orelse "");
        out[idx] = .{
            .name = item.name,
            .status = parse_check_status(item.status),
            .conclusion = parse_check_conclusion(item.conclusion),
            .details_url = details,
        };
    }
    return out;
}

const GqlError = struct {
    message: []const u8 = "",
};

const GqlReviewComment = struct {
    author: ?RawUser = null,
    body: ?[]const u8 = null,
    path: []const u8 = "",
    line: ?u32 = null,
    originalLine: ?u32 = null,
};

const GqlReviewThread = struct {
    isResolved: bool = false,
    path: []const u8 = "",
    line: ?u32 = null,
    comments: struct {
        nodes: []const GqlReviewComment = &.{},
    } = .{},
};

const GqlCheckContext = struct {
    name: ?[]const u8 = null,
    context: ?[]const u8 = null,
    status: ?[]const u8 = null,
    conclusion: ?[]const u8 = null,
    state: ?[]const u8 = null,
    detailsUrl: ?[]const u8 = null,
    targetUrl: ?[]const u8 = null,
};

const GqlCommitNode = struct {
    commit: struct {
        statusCheckRollup: ?struct {
            contexts: struct {
                nodes: []const GqlCheckContext = &.{},
            } = .{},
        } = null,
    } = .{},
};

const GqlPr = struct {
    number: u32 = 0,
    title: []const u8 = "",
    state: ItemState = .open,
    isDraft: bool = false,
    body: ?[]const u8 = null,
    url: []const u8 = "",
    author: ?RawUser = null,
    headRefName: []const u8 = "",
    baseRefName: []const u8 = "",
    headRefOid: []const u8 = "",
    labels: struct {
        nodes: []const RawLabel = &.{},
    } = .{},
    reviewThreads: struct {
        nodes: []const GqlReviewThread = &.{},
    } = .{},
    commits: struct {
        nodes: []const GqlCommitNode = &.{},
    } = .{},
};

const GqlPrResponse = struct {
    data: ?struct {
        repository: ?struct {
            pullRequest: ?GqlPr = null,
        } = null,
    } = null,
    errors: []const GqlError = &.{},
};

/// Decodes a GitHub GraphQL pull request payload including review threads and check rollup.
pub fn decode_graphql_pr(arena: Allocator, body: []const u8) DecodeError!PrDetail {
    const root = try parse_json(GqlPrResponse, arena, body);
    if (root.errors.len > 0) return error.InvalidPayload;
    const data = root.data orelse return error.InvalidPayload;
    const repo = data.repository orelse return error.InvalidPayload;
    const raw = repo.pullRequest orelse return error.InvalidPayload;
    if (raw.number == 0 or raw.title.len == 0) return error.InvalidPayload;

    const labels = try convert_labels(arena, raw.labels.nodes);
    const comments = try decode_gql_review_threads(arena, raw.reviewThreads.nodes);
    const checks = try decode_gql_checks(arena, raw.commits.nodes);

    return .{
        .number = raw.number,
        .title = raw.title,
        .state = raw.state,
        .is_draft = raw.isDraft,
        .body = raw.body orelse "",
        .author = if (raw.author) |user| user.login else "",
        .head_ref = raw.headRefName,
        .base_ref = raw.baseRefName,
        .head_sha = raw.headRefOid,
        .labels = labels,
        .review_comments = comments,
        .checks = checks,
        .url = raw.url,
    };
}

fn decode_gql_review_threads(
    arena: Allocator,
    threads: []const GqlReviewThread,
) DecodeError![]const ReviewComment {
    if (threads.len > ITEMS_MAX) return error.TooManyItems;
    var list: std.ArrayList(ReviewComment) = .empty;
    for (threads) |thread| {
        for (thread.comments.nodes) |item| {
            if (list.items.len >= ITEMS_MAX) return error.TooManyItems;
            const path = if (item.path.len > 0) item.path else thread.path;
            const line = item.line orelse item.originalLine orelse thread.line orelse 0;
            try list.append(arena, .{
                .author = if (item.author) |user| user.login else "",
                .path = path,
                .line = line,
                .body = item.body orelse "",
                .is_resolved = thread.isResolved,
            });
        }
    }
    return list.items;
}

fn decode_gql_checks(
    arena: Allocator,
    commits: []const GqlCommitNode,
) DecodeError![]const CheckRun {
    if (commits.len == 0) return &.{};
    const rollup = commits[commits.len - 1].commit.statusCheckRollup orelse return &.{};
    const nodes = rollup.contexts.nodes;
    if (nodes.len > ITEMS_MAX) return error.TooManyItems;
    var list: std.ArrayList(CheckRun) = .empty;
    try list.ensureTotalCapacity(arena, nodes.len);
    for (nodes) |node| {
        const name = node.name orelse node.context orelse continue;
        if (name.len == 0) continue;
        const status = if (node.status != null)
            parse_check_status(node.status)
        else if (node.state != null)
            parse_status_context_state(node.state.?).status
        else
            .unknown;
        const conclusion = if (node.conclusion != null)
            parse_check_conclusion(node.conclusion)
        else if (node.state != null)
            parse_status_context_state(node.state.?).conclusion
        else
            .none;
        list.appendAssumeCapacity(.{
            .name = name,
            .status = status,
            .conclusion = conclusion,
            .details_url = node.detailsUrl orelse node.targetUrl orelse "",
        });
    }
    return list.items;
}

fn parse_status_context_state(raw: []const u8) struct {
    status: CheckRunStatus,
    conclusion: CheckRunConclusion,
} {
    const States = enum { success, failure, error_state, pending, expected };
    const map = std.StaticStringMap(States).initComptime(.{
        .{ "SUCCESS", .success },
        .{ "FAILURE", .failure },
        .{ "ERROR", .error_state },
        .{ "PENDING", .pending },
        .{ "EXPECTED", .expected },
    });
    const matched = map.get(raw) orelse return .{ .status = .unknown, .conclusion = .unknown };
    return switch (matched) {
        .success => .{ .status = .completed, .conclusion = .success },
        .failure, .error_state => .{ .status = .completed, .conclusion = .failure },
        .pending, .expected => .{ .status = .pending, .conclusion = .none },
    };
}

pub const ActionRequest = union(ForgeAction) {
    get_issue: struct {
        number: u32,
    },
    list_issues: struct {
        state: ItemState = .open,
        per_page: u32 = PER_PAGE_DEFAULT,
    },
    comment_issue: struct {
        number: u32,
        body: []const u8,
    },
    close_issue: struct {
        number: u32,
    },
    get_pr: struct {
        number: u32,
    },
    list_prs: struct {
        state: ItemState = .open,
        per_page: u32 = PER_PAGE_DEFAULT,
    },
    pr_diff: struct {
        number: u32,
    },
    pr_checks: struct {
        head_sha: []const u8,
        per_page: u32 = PER_PAGE_DEFAULT,
    },
    pr_comments: struct {
        number: u32,
        per_page: u32 = PER_PAGE_DEFAULT,
    },
    create_pr: struct {
        title: []const u8,
        head: []const u8,
        base: []const u8,
        body: []const u8 = "",
        draft: bool = false,
    },
    review_pr: struct {
        number: u32,
        decision: ReviewDecision,
        body: []const u8 = "",
    },
};

pub const BuiltRequest = struct {
    action: ForgeAction,
    method: HttpMethod,
    path: []const u8,
    accept: AcceptKind = .json,
    body: ?[]const u8 = null,
};

pub const BuildError = Allocator.Error || error{
    InvalidRepo,
    InvalidNumber,
    InvalidState,
    InvalidPerPage,
    InvalidSha,
    InvalidRef,
    InvalidReviewDecision,
    EmptyField,
    PayloadTooLarge,
};

/// Builds a validated GitHub REST endpoint path and JSON body for any `ForgeAction`.
pub fn build_request(
    arena: Allocator,
    repo: RepoRef,
    action_req: ActionRequest,
) BuildError!BuiltRequest {
    if (!validate_repo(repo)) return error.InvalidRepo;
    return switch (action_req) {
        .get_issue => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            const path = try arena.print("/repos/{s}/{s}/issues/{d}", .{
                repo.owner, repo.name, params.number,
            });
            break :blk .{ .action = .get_issue, .method = .GET, .path = path };
        },
        .list_issues => |params| blk: {
            const state_text = params.state.query_value() orelse return error.InvalidState;
            const limit = try checked_per_page(params.per_page);
            const path = try arena.print(
                "/repos/{s}/{s}/issues?state={s}&per_page={d}",
                .{ repo.owner, repo.name, state_text, limit },
            );
            break :blk .{ .action = .list_issues, .method = .GET, .path = path };
        },
        .comment_issue => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            if (std.mem.trim(u8, params.body, " \t\r\n").len == 0) return error.EmptyField;
            const path = try arena.print("/repos/{s}/{s}/issues/{d}/comments", .{
                repo.owner, repo.name, params.number,
            });
            const body = try encode_comment_body(arena, params.body);
            break :blk .{
                .action = .comment_issue,
                .method = .POST,
                .path = path,
                .body = body,
            };
        },
        .close_issue => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            const path = try arena.print("/repos/{s}/{s}/issues/{d}", .{
                repo.owner, repo.name, params.number,
            });
            const body = "{\"state\":\"closed\"}";
            break :blk .{
                .action = .close_issue,
                .method = .PATCH,
                .path = path,
                .body = body,
            };
        },
        .get_pr => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            const path = try arena.print("/repos/{s}/{s}/pulls/{d}", .{
                repo.owner, repo.name, params.number,
            });
            break :blk .{ .action = .get_pr, .method = .GET, .path = path };
        },
        .list_prs => |params| blk: {
            const state_text = params.state.query_value() orelse return error.InvalidState;
            const limit = try checked_per_page(params.per_page);
            const path = try arena.print(
                "/repos/{s}/{s}/pulls?state={s}&per_page={d}",
                .{ repo.owner, repo.name, state_text, limit },
            );
            break :blk .{ .action = .list_prs, .method = .GET, .path = path };
        },
        .pr_diff => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            const path = try arena.print("/repos/{s}/{s}/pulls/{d}", .{
                repo.owner, repo.name, params.number,
            });
            break :blk .{
                .action = .pr_diff,
                .method = .GET,
                .path = path,
                .accept = .diff,
            };
        },
        .pr_checks => |params| blk: {
            if (!sha_ok(params.head_sha)) return error.InvalidSha;
            const limit = try checked_per_page(params.per_page);
            const path = try arena.print(
                "/repos/{s}/{s}/commits/{s}/check-runs?per_page={d}",
                .{ repo.owner, repo.name, params.head_sha, limit },
            );
            break :blk .{ .action = .pr_checks, .method = .GET, .path = path };
        },
        .pr_comments => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            const limit = try checked_per_page(params.per_page);
            const path = try arena.print(
                "/repos/{s}/{s}/pulls/{d}/comments?per_page={d}",
                .{ repo.owner, repo.name, params.number, limit },
            );
            break :blk .{ .action = .pr_comments, .method = .GET, .path = path };
        },
        .create_pr => |params| blk: {
            if (std.mem.trim(u8, params.title, " \t\r\n").len == 0) return error.EmptyField;
            if (!git_ref_ok(params.head) or !git_ref_ok(params.base)) return error.InvalidRef;
            const path = try arena.print("/repos/{s}/{s}/pulls", .{ repo.owner, repo.name });
            const body = try encode_create_pr_body(
                arena,
                params.title,
                params.head,
                params.base,
                params.body,
                params.draft,
            );
            break :blk .{
                .action = .create_pr,
                .method = .POST,
                .path = path,
                .body = body,
            };
        },
        .review_pr => |params| blk: {
            if (params.number == 0) return error.InvalidNumber;
            const event = params.decision.github_event() orelse return error.InvalidReviewDecision;
            if (params.decision == .changes_requested or params.decision == .comment) {
                if (std.mem.trim(u8, params.body, " \t\r\n").len == 0) return error.EmptyField;
            }
            const path = try arena.print("/repos/{s}/{s}/pulls/{d}/reviews", .{
                repo.owner, repo.name, params.number,
            });
            const body = try encode_review_body(arena, event, params.body);
            break :blk .{
                .action = .review_pr,
                .method = .POST,
                .path = path,
                .body = body,
            };
        },
    };
}

/// Builds a validated REST path for listing issue discussion comments.
pub fn build_issue_comments_path(
    arena: Allocator,
    repo: RepoRef,
    number: u32,
    per_page: u32,
) BuildError![]const u8 {
    if (!validate_repo(repo)) return error.InvalidRepo;
    if (number == 0) return error.InvalidNumber;
    const limit = try checked_per_page(per_page);
    return arena.print("/repos/{s}/{s}/issues/{d}/comments?per_page={d}", .{
        repo.owner, repo.name, number, limit,
    });
}

pub const ApiUrlError = Allocator.Error || error{InvalidPath};

/// Combines `API_BASE` with a validated REST path.
pub fn build_api_url(arena: Allocator, path: []const u8) ApiUrlError![]const u8 {
    if (!api_path_ok(path)) return error.InvalidPath;
    return arena.print("{s}{s}", .{ API_BASE, path });
}

pub fn api_path_ok(path: []const u8) bool {
    if (path.len < 2 or path[0] != '/') return false;
    if (std.mem.find(u8, path, "..") != null) return false;
    if (std.mem.findScalar(u8, path, '#') != null) return false;
    for (path) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return false;
    }
    return true;
}

fn checked_per_page(per_page: u32) BuildError!u32 {
    if (per_page == 0 or per_page > PER_PAGE_MAX) return error.InvalidPerPage;
    return per_page;
}

fn encode_comment_body(arena: Allocator, body: []const u8) BuildError![]const u8 {
    const Payload = struct { body: []const u8 };
    const encoded = try std.json.Stringify.valueAlloc(arena, Payload{ .body = body }, .{});
    if (encoded.len > REQUEST_BODY_BYTES_MAX) return error.PayloadTooLarge;
    return encoded;
}

fn encode_create_pr_body(
    arena: Allocator,
    title: []const u8,
    head: []const u8,
    base: []const u8,
    body: []const u8,
    draft: bool,
) BuildError![]const u8 {
    const Payload = struct {
        title: []const u8,
        head: []const u8,
        base: []const u8,
        body: []const u8,
        draft: bool,
    };
    const encoded = try std.json.Stringify.valueAlloc(arena, Payload{
        .title = title,
        .head = head,
        .base = base,
        .body = body,
        .draft = draft,
    }, .{});
    if (encoded.len > REQUEST_BODY_BYTES_MAX) return error.PayloadTooLarge;
    return encoded;
}

fn encode_review_body(
    arena: Allocator,
    event: []const u8,
    body: []const u8,
) BuildError![]const u8 {
    const Payload = struct { event: []const u8, body: []const u8 };
    const encoded = try std.json.Stringify.valueAlloc(arena, Payload{
        .event = event,
        .body = body,
    }, .{});
    if (encoded.len > REQUEST_BODY_BYTES_MAX) return error.PayloadTooLarge;
    return encoded;
}

pub const HttpRequest = struct {
    method: HttpMethod,
    url: []const u8,
    accept: AcceptKind = .json,
    body: ?[]const u8 = null,
    bytes_max: u32 = RESPONSE_BYTES_MAX,
};

pub const HttpResponse = struct {
    status: u16 = 0,
    body: []const u8 = "",
    rate_remaining: ?u32 = null,
    rate_reset_unix: u64 = 0,
    transport_error: ?[]const u8 = null,

    pub fn ok(response: HttpResponse) bool {
        return response.transport_error == null and
            response.status >= 200 and response.status < 300;
    }
};

/// Injectable HTTP transport interface so unit tests run offline and deterministically.
pub const HttpFetcher = struct {
    context: *anyopaque,
    send_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        request: HttpRequest,
        token: ?*const Token,
    ) Allocator.Error!HttpResponse,

    pub fn send(
        fetcher: HttpFetcher,
        arena: Allocator,
        request: HttpRequest,
        token: ?*const Token,
    ) Allocator.Error!HttpResponse {
        assert(request.bytes_max > 0);
        assert(request.bytes_max <= RESPONSE_BYTES_MAX);
        return fetcher.send_fn(fetcher.context, arena, request, token);
    }
};

pub const ExecuteError = BuildError || error{InvalidPath};

/// Executes a built GitHub REST action through `fetcher`.
pub fn execute_action(
    arena: Allocator,
    fetcher: HttpFetcher,
    repo: RepoRef,
    action_req: ActionRequest,
    token: ?*const Token,
) ExecuteError!HttpResponse {
    const built = try build_request(arena, repo, action_req);
    const url = try build_api_url(arena, built.path);
    return fetcher.send(arena, .{
        .method = built.method,
        .url = url,
        .accept = built.accept,
        .body = built.body,
        .bytes_max = RESPONSE_BYTES_MAX,
    }, token);
}

/// Live GitHub HTTPS fetcher backed by `std.http.Client`.
/// Refuses requests outside `https://api.github.com/` and never follows redirects with credentials.
pub const StdHttpFetcher = struct {
    client: *std.http.Client,
    user_agent: []const u8 = USER_AGENT,

    pub fn fetcher(self: *StdHttpFetcher) HttpFetcher {
        return .{ .context = self, .send_fn = send };
    }

    fn send(
        context: *anyopaque,
        arena: Allocator,
        request: HttpRequest,
        token: ?*const Token,
    ) Allocator.Error!HttpResponse {
        if (builtin.is_test) {
            return .{ .transport_error = "live GitHub HTTP is disabled in test builds" };
        }
        const self: *StdHttpFetcher = @ptrCast(@alignCast(context));
        if (!std.mem.startsWith(u8, request.url, API_BASE ++ "/")) {
            return .{ .transport_error = "request URL must target https://api.github.com/" };
        }
        const uri = std.Uri.parse(request.url) catch {
            return .{ .transport_error = "invalid GitHub API URL" };
        };

        var auth_buf: [7 + TOKEN_BYTES_MAX]u8 = @splat(0);
        defer std.crypto.secureZero(u8, &auth_buf);
        var header_buf: [4]std.http.Header = undefined;
        var header_count: usize = 0;

        header_buf[header_count] = .{ .name = "accept", .value = request.accept.header_value() };
        header_count += 1;
        header_buf[header_count] = .{ .name = "x-github-api-version", .value = API_VERSION };
        header_count += 1;

        if (request.body != null) {
            header_buf[header_count] = .{ .name = "content-type", .value = "application/json" };
            header_count += 1;
        }
        if (token) |secret| {
            const raw_token = secret.value();
            if (raw_token.len > 0) {
                if (!token_ok(raw_token)) {
                    return .{ .transport_error = "invalid GitHub token format" };
                }
                @memcpy(auth_buf[0..7], "Bearer ");
                @memcpy(auth_buf[7..][0..raw_token.len], raw_token);
                header_buf[header_count] = .{
                    .name = "authorization",
                    .value = auth_buf[0 .. 7 + raw_token.len],
                };
                header_count += 1;
            }
        }

        var sent = self.client.request(request.method.std_method(), uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .{ .override = self.user_agent },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = header_buf[0..header_count],
        }) catch |err| {
            return .{
                .transport_error = try arena.print("cannot reach GitHub: {s}", .{@errorName(err)}),
            };
        };
        defer sent.deinit();

        sent.accept_encoding = @splat(false);
        sent.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;

        if (request.body) |payload| {
            const mutable = try arena.dupe(u8, payload);
            sent.sendBodyComplete(mutable) catch |err| {
                return .{
                    .transport_error = try arena.print(
                        "failed to send GitHub request: {s}",
                        .{@errorName(err)},
                    ),
                };
            };
        } else {
            sent.sendBodiless() catch |err| {
                return .{
                    .transport_error = try arena.print(
                        "failed to send GitHub request: {s}",
                        .{@errorName(err)},
                    ),
                };
            };
        }

        var redirect_buf: [0]u8 = undefined;
        var response = sent.receiveHead(&redirect_buf) catch |err| {
            return .{
                .transport_error = try arena.print(
                    "GitHub did not answer: {s}",
                    .{@errorName(err)},
                ),
            };
        };

        var out: HttpResponse = .{
            .status = @backingInt(response.head.status),
        };
        var headers_iter = response.head.iterateHeaders();
        var header_steps: u32 = 0;
        while (headers_iter.next()) |header| {
            header_steps += 1;
            if (header_steps > HEADERS_SCAN_MAX) break;
            if (std.ascii.eqlIgnoreCase(header.name, "x-ratelimit-remaining")) {
                out.rate_remaining = parse_header_int(u32, header.value);
            } else if (std.ascii.eqlIgnoreCase(header.name, "x-ratelimit-reset")) {
                out.rate_reset_unix = parse_header_int(u64, header.value) orelse 0;
            }
        }

        var transfer_buf: [TRANSFER_BUFFER_BYTES]u8 = undefined;
        const reader = response.reader(&transfer_buf);
        out.body = reader.allocRemaining(arena, .limited(request.bytes_max)) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StreamTooLong => return .{
                    .status = out.status,
                    .rate_remaining = out.rate_remaining,
                    .rate_reset_unix = out.rate_reset_unix,
                    .transport_error = "GitHub response exceeded size limit",
                },
                error.ReadFailed => return .{
                    .status = out.status,
                    .rate_remaining = out.rate_remaining,
                    .rate_reset_unix = out.rate_reset_unix,
                    .transport_error = "failed reading GitHub response body",
                },
            };
        return out;
    }
};

fn parse_header_int(comptime T: type, raw: []const u8) ?T {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return std.fmt.parseInt(T, trimmed, 10) catch null;
}

/// Formats an actionable, secret-free error message for a failed GitHub HTTP response.
pub fn format_api_error(
    arena: Allocator,
    response: HttpResponse,
    authenticated: bool,
) Allocator.Error![]const u8 {
    if (response.transport_error) |why| {
        const clean = try sanitize_inline(arena, why, ERROR_MESSAGE_BYTES_MAX);
        return arena.print(
            "Error: GitHub request failed: {s}.\n" ++
                "Next step: check network connectivity and retry.",
            .{clean},
        );
    }
    switch (response.status) {
        0 => return "Error: GitHub did not return an HTTP response.\n" ++
            "Next step: check network connectivity and retry.",
        401 => return "Error: GitHub rejected credentials (HTTP 401).\n" ++
            "Next step: verify your GitHub token in vault, keychain, or environment.",
        403, 429 => {
            if (response.rate_remaining == 0) {
                const hour = (response.rate_reset_unix / 3600) % 24;
                const minute = (response.rate_reset_unix / 60) % 60;
                const hint = if (authenticated)
                    "wait for the rate limit reset and retry."
                else
                    "configure a GitHub token to raise the rate limit or wait for reset.";
                return arena.print(
                    "Error: GitHub API rate limit exhausted (resets at {d:0>2}:{d:0>2} UTC).\n" ++
                        "Next step: {s}",
                    .{ hour, minute, hint },
                );
            }
        },
        404 => {
            if (!authenticated) {
                return "Error: GitHub item or repository not found (HTTP 404).\n" ++
                    "Next step: verify the number and repository, or set a GitHub token " ++
                    "for private repos.";
            }
            return "Error: GitHub item or repository not found (HTTP 404).\n" ++
                "Next step: verify the issue/PR number and repository owner/name.";
        },
        else => {},
    }

    const RawMessage = struct { message: []const u8 = "" };
    const decoded = std.json.parseFromSliceLeaky(RawMessage, arena, response.body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch RawMessage{};
    if (decoded.message.len > 0) {
        const clean = try sanitize_inline(arena, decoded.message, ERROR_MESSAGE_BYTES_MAX);
        return arena.print(
            "Error: GitHub API returned HTTP {d}: {s}.\n" ++
                "Next step: check the target parameters and permissions, then retry.",
            .{ response.status, clean },
        );
    }
    return arena.print(
        "Error: GitHub API returned HTTP {d}.\n" ++
            "Next step: check the target parameters and retry.",
        .{response.status},
    );
}

fn sanitize_inline(arena: Allocator, text: []const u8, max_bytes: u32) Allocator.Error![]const u8 {
    assert(max_bytes > 0);
    var out: Io.Writer.Allocating = .init(arena);
    const scan_limit = @min(text.len, @as(usize, max_bytes) * 4);
    var written: u32 = 0;
    var index: usize = 0;
    while (index < scan_limit and written < max_bytes) {
        const width = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
        const point = if (width > 0 and width <= text.len - index)
            std.unicode.utf8Decode(text[index..][0..width]) catch null
        else
            null;
        const keep = if (point) |cp| switch (cp) {
            0...0x1f, 0x7f...0x9f, 0x2028, 0x2029 => false,
            else => true,
        } else false;
        const chunk = if (keep) text[index..][0..width] else " ";
        if (chunk.len > max_bytes - written) break;
        out.writer.writeAll(chunk) catch return error.OutOfMemory;
        written += @intCast(chunk.len);
        index += if (point != null) width else 1;
    }
    return out.written();
}

test "forge github: repo_from_origin parses SSH, HTTPS, and ssh:// remotes and rejects invalid" {
    const testing = std.testing;

    const ssh = try repo_from_origin("git@github.com:acme/widget.git");
    try testing.expectEqualStrings("acme", ssh.owner);
    try testing.expectEqualStrings("ymir", ssh.name);

    const ssh_no_git = try repo_from_origin("  git@github.com:org_1/repo-2.zig\n");
    try testing.expectEqualStrings("org_1", ssh_no_git.owner);
    try testing.expectEqualStrings("repo-2.zig", ssh_no_git.name);

    const https = try repo_from_origin("https://github.com/acme/widget.git");
    try testing.expectEqualStrings("acme", https.owner);
    try testing.expectEqualStrings("widget", https.name);

    const https_slash = try repo_from_origin("https://www.github.com/acme/widget/");
    try testing.expectEqualStrings("acme", https_slash.owner);
    try testing.expectEqualStrings("widget", https_slash.name);

    const ssh_url = try repo_from_origin("ssh://git@github.com/acme/widget.git");
    try testing.expectEqualStrings("acme", ssh_url.owner);
    try testing.expectEqualStrings("widget", ssh_url.name);

    const ssh_port = try repo_from_origin("ssh://git@github.com:22/acme/widget");
    try testing.expectEqualStrings("acme", ssh_port.owner);
    try testing.expectEqualStrings("widget", ssh_port.name);

    const bad_cases = [_][]const u8{
        "",
        "   ",
        "https://gitlab.com/acme/widget.git",
        "https://github.com.evil.com/acme/widget.git",
        "http://github.com/acme/widget.git",
        "git@gitlab.com:acme/widget.git",
        "https://github.com/acme",
        "https://github.com/acme/widget/extra",
        "https://github.com/../ymir",
        "https://github.com/acme/..",
        "https://github.com/acme/widget?foo=1",
        "https://github.com/acme/widget#frag",
        "ssh://@github.com/acme/widget",
        "ssh://git@github.com:0/vallahor/ymir",
        "https://github.com/-bad/ymir",
    };
    for (bad_cases) |bad| {
        try testing.expectError(error.NoRemote, repo_from_origin(bad));
    }
}

test "forge github: token validation and redacted formatting" {
    const testing = std.testing;
    try testing.expect(token_ok("ghp_0123456789abcdef0123456789abcdef"));
    try testing.expect(!token_ok("short"));
    try testing.expect(!token_ok("ghp_contains space 1234567890"));
    try testing.expect(!token_ok("ghp_has\nnewline1234567890123"));

    var token = try Token.init("ghp_0123456789abcdef0123456789abcdef");
    try testing.expectEqualStrings("ghp_0123456789abcdef0123456789abcdef", token.value());

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const formatted = try memory.allocator().print("{f}", .{token});
    try testing.expectEqualStrings("[redacted]", formatted);

    token.clear();
    try testing.expectEqual(@as(usize, 0), token.value().len);
    try testing.expectError(error.InvalidToken, Token.init("bad"));
}

test "forge github: decode REST issue, comments, PR, review comments, and check runs" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const issue_json =
        \\{
        \\  "number": 123,
        \\  "title": "Fix nil deref in parser",
        \\  "state": "open",
        \\  "body": "Steps to reproduce:\n1. Run parser on empty input.",
        \\  "user": { "login": "alice" },
        \\  "labels": [ { "name": "bug" }, { "name": "parser" } ],
        \\  "html_url": "https://github.com/vallahor/ymir/issues/123"
        \\}
    ;
    const issue = try decode_issue(arena, issue_json);
    try testing.expectEqual(@as(u32, 123), issue.number);
    try testing.expectEqualStrings("Fix nil deref in parser", issue.title);
    try testing.expectEqual(ItemState.open, issue.state);
    try testing.expectEqualStrings("alice", issue.author);
    try testing.expectEqual(@as(usize, 2), issue.labels.len);
    try testing.expectEqualStrings("bug", issue.labels[0]);
    try testing.expect(!issue.is_pull_request);

    const comments_json =
        \\[
        \\  {
        \\    "user": { "login": "bob" },
        \\    "body": "Confirmed on macOS aarch64.",
        \\    "html_url": "https://github.com/vallahor/ymir/issues/123#issuecomment-1",
        \\    "created_at": "2026-12-09T10:00:00Z"
        \\  }
        \\]
    ;
    const comments = try decode_issue_comments(arena, comments_json);
    try testing.expectEqual(@as(usize, 1), comments.len);
    try testing.expectEqualStrings("bob", comments[0].author);
    try testing.expectEqualStrings("Confirmed on macOS aarch64.", comments[0].body);

    const pr_json =
        \\{
        \\  "number": 456,
        \\  "title": "Harden egress parser",
        \\  "state": "open",
        \\  "draft": true,
        \\  "merged": false,
        \\  "body": "Adds strict URL validation.",
        \\  "user": { "login": "carol" },
        \\  "head": { "ref": "feat/egress", "sha": "0123456789abcdef0123456789abcdef01234567" },
        \\  "base": { "ref": "main", "sha": "fedcba9876543210fedcba9876543210fedcba98" },
        \\  "labels": [ { "name": "security" } ],
        \\  "html_url": "https://github.com/vallahor/ymir/pull/456"
        \\}
    ;
    const pr = try decode_pr(arena, pr_json);
    try testing.expectEqual(@as(u32, 456), pr.number);
    try testing.expectEqual(ItemState.open, pr.state);
    try testing.expect(pr.is_draft);
    try testing.expectEqualStrings("feat/egress", pr.head_ref);
    try testing.expectEqualStrings("main", pr.base_ref);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", pr.head_sha);

    const review_json =
        \\[
        \\  {
        \\    "user": { "login": "dave" },
        \\    "path": "server/src/vault/egress.zig",
        \\    "line": 221,
        \\    "body": "Reject control chars before authority scan."
        \\  }
        \\]
    ;
    const reviews = try decode_review_comments(arena, review_json);
    try testing.expectEqual(@as(usize, 1), reviews.len);
    try testing.expectEqualStrings("dave", reviews[0].author);
    try testing.expectEqualStrings("server/src/vault/egress.zig", reviews[0].path);
    try testing.expectEqual(@as(u32, 221), reviews[0].line);

    const checks_json =
        \\{
        \\  "total_count": 3,
        \\  "check_runs": [
        \\    {
        \\      "name": "zig-build-linux",
        \\      "status": "completed",
        \\      "conclusion": "success",
        \\      "details_url": "https://github.com/vallahor/ymir/runs/1"
        \\    },
        \\    {
        \\      "name": "zig-test-macos",
        \\      "status": "completed",
        \\      "conclusion": "failure",
        \\      "details_url": "https://github.com/vallahor/ymir/runs/2"
        \\    },
        \\    {
        \\      "name": "diff-lint",
        \\      "status": "in_progress",
        \\      "conclusion": null,
        \\      "html_url": "https://github.com/vallahor/ymir/runs/3"
        \\    }
        \\  ]
        \\}
    ;
    const checks = try decode_check_runs(arena, checks_json);
    try testing.expectEqual(@as(usize, 3), checks.len);
    try testing.expectEqual(CheckState.passing, checks[0].state());
    try testing.expectEqual(CheckState.failing, checks[1].state());
    try testing.expectEqual(CheckState.pending, checks[2].state());
    try testing.expectEqualStrings(
        "https://github.com/vallahor/ymir/runs/3",
        checks[2].details_url,
    );
    try testing.expectEqual(CheckState.failing, rollup_check_state(checks));

    try testing.expectError(error.InvalidJson, decode_issue(arena, "{not json"));
    try testing.expectError(
        error.InvalidPayload,
        decode_issue(arena, "{\"number\":0,\"title\":\"x\"}"),
    );
}

test "forge github: decode GraphQL PR fixture with review threads and status rollup" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const gql_json =
        \\{
        \\  "data": {
        \\    "repository": {
        \\      "pullRequest": {
        \\        "number": 789,
        \\        "title": "Add forge client",
        \\        "state": "MERGED",
        \\        "isDraft": false,
        \\        "body": "Implements native forge decoding.",
        \\        "url": "https://github.com/vallahor/ymir/pull/789",
        \\        "author": { "login": "erin" },
        \\        "headRefName": "feat/forge",
        \\        "baseRefName": "main",
        \\        "headRefOid": "abcdef0123456789abcdef0123456789abcdef01",
        \\        "labels": { "nodes": [ { "name": "forge" } ] },
        \\        "reviewThreads": {
        \\          "nodes": [
        \\            {
        \\              "isResolved": false,
        \\              "path": "server/src/subagent/forge_github.zig",
        \\              "line": 42,
        \\              "comments": {
        \\                "nodes": [
        \\                  { "author": { "login": "frank" }, "body": "Bound header loop." }
        \\                ]
        \\              }
        \\            },
        \\            {
        \\              "isResolved": true,
        \\              "path": "server/src/subagent/forge_ref.zig",
        \\              "line": 10,
        \\              "comments": {
        \\                "nodes": [
        \\                  { "author": { "login": "frank" }, "body": "Fixed." }
        \\                ]
        \\              }
        \\            }
        \\          ]
        \\        },
        \\        "commits": {
        \\          "nodes": [
        \\            {
        \\              "commit": {
        \\                "statusCheckRollup": {
        \\                  "contexts": {
        \\                    "nodes": [
        \\                      {
        \\                        "name": "test-server",
        \\                        "status": "COMPLETED",
        \\                        "conclusion": "FAILURE",
        \\                        "detailsUrl": "https://github.com/vallahor/ymir/runs/99"
        \\                      }
        \\                    ]
        \\                  }
        \\                }
        \\              }
        \\            }
        \\          ]
        \\        }
        \\      }
        \\    }
        \\  }
        \\}
    ;
    const pr = try decode_graphql_pr(arena, gql_json);
    try testing.expectEqual(@as(u32, 789), pr.number);
    try testing.expectEqual(ItemState.merged, pr.state);
    try testing.expectEqualStrings("feat/forge", pr.head_ref);
    try testing.expectEqual(@as(usize, 2), pr.review_comments.len);
    try testing.expect(!pr.review_comments[0].is_resolved);
    try testing.expect(pr.review_comments[1].is_resolved);
    try testing.expectEqual(@as(usize, 1), pr.checks.len);
    try testing.expectEqual(CheckState.failing, pr.check_state());

    const err_json = "{\"errors\":[{\"message\":\"Could not resolve PullRequest\"}]}";
    try testing.expectError(error.InvalidPayload, decode_graphql_pr(arena, err_json));
}

test "forge github: build_request covers all ForgeActions and rejects unsafe inputs" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const repo: RepoRef = .{ .owner = "vallahor", .name = "ymir" };

    const get_issue = try build_request(arena, repo, .{ .get_issue = .{ .number = 12 } });
    try testing.expectEqual(HttpMethod.GET, get_issue.method);
    try testing.expectEqualStrings("/repos/vallahor/ymir/issues/12", get_issue.path);

    const list_issues = try build_request(arena, repo, .{
        .list_issues = .{ .state = .open, .per_page = 25 },
    });
    try testing.expectEqualStrings(
        "/repos/vallahor/ymir/issues?state=open&per_page=25",
        list_issues.path,
    );

    const comment_issue = try build_request(arena, repo, .{
        .comment_issue = .{ .number = 12, .body = "Investigating now." },
    });
    try testing.expectEqual(HttpMethod.POST, comment_issue.method);
    try testing.expectEqualStrings("/repos/vallahor/ymir/issues/12/comments", comment_issue.path);
    try testing.expect(std.mem.find(u8, comment_issue.body.?, "Investigating now.") != null);

    const close_issue = try build_request(arena, repo, .{ .close_issue = .{ .number = 12 } });
    try testing.expectEqual(HttpMethod.PATCH, close_issue.method);
    try testing.expectEqualStrings("{\"state\":\"closed\"}", close_issue.body.?);

    const get_pr = try build_request(arena, repo, .{ .get_pr = .{ .number = 34 } });
    try testing.expectEqualStrings("/repos/vallahor/ymir/pulls/34", get_pr.path);

    const list_prs = try build_request(arena, repo, .{
        .list_prs = .{ .state = .all, .per_page = 10 },
    });
    try testing.expectEqualStrings(
        "/repos/vallahor/ymir/pulls?state=all&per_page=10",
        list_prs.path,
    );

    const pr_diff = try build_request(arena, repo, .{ .pr_diff = .{ .number = 34 } });
    try testing.expectEqual(AcceptKind.diff, pr_diff.accept);

    const pr_checks = try build_request(arena, repo, .{
        .pr_checks = .{ .head_sha = "abcdef1234", .per_page = 50 },
    });
    try testing.expectEqualStrings(
        "/repos/vallahor/ymir/commits/abcdef1234/check-runs?per_page=50",
        pr_checks.path,
    );

    const pr_comments = try build_request(arena, repo, .{
        .pr_comments = .{ .number = 34, .per_page = 20 },
    });
    try testing.expectEqualStrings(
        "/repos/vallahor/ymir/pulls/34/comments?per_page=20",
        pr_comments.path,
    );

    const create_pr = try build_request(arena, repo, .{
        .create_pr = .{
            .title = "Fix bug",
            .head = "fix/bug",
            .base = "main",
            .body = "Details",
            .draft = true,
        },
    });
    try testing.expectEqual(HttpMethod.POST, create_pr.method);
    try testing.expectEqualStrings("/repos/vallahor/ymir/pulls", create_pr.path);
    try testing.expect(std.mem.find(u8, create_pr.body.?, "\"draft\":true") != null);

    const review_pr = try build_request(arena, repo, .{
        .review_pr = .{
            .number = 34,
            .decision = .changes_requested,
            .body = "Please add a negative test.",
        },
    });
    try testing.expectEqual(HttpMethod.POST, review_pr.method);
    try testing.expectEqualStrings("/repos/vallahor/ymir/pulls/34/reviews", review_pr.path);
    try testing.expect(std.mem.find(u8, review_pr.body.?, "REQUEST_CHANGES") != null);

    try testing.expectError(
        error.InvalidNumber,
        build_request(arena, repo, .{ .get_issue = .{ .number = 0 } }),
    );
    try testing.expectError(
        error.InvalidRepo,
        build_request(arena, .{ .owner = "../bad", .name = "ymir" }, .{
            .get_issue = .{ .number = 1 },
        }),
    );
    try testing.expectError(
        error.InvalidSha,
        build_request(arena, repo, .{ .pr_checks = .{ .head_sha = "../etc/passwd" } }),
    );
    try testing.expectError(
        error.InvalidState,
        build_request(arena, repo, .{ .list_issues = .{ .state = .merged } }),
    );
    try testing.expectError(
        error.InvalidPerPage,
        build_request(arena, repo, .{ .list_prs = .{ .per_page = 0 } }),
    );
    try testing.expectError(
        error.InvalidPerPage,
        build_request(arena, repo, .{ .list_prs = .{ .per_page = 101 } }),
    );
    try testing.expectError(
        error.InvalidReviewDecision,
        build_request(arena, repo, .{
            .review_pr = .{ .number = 1, .decision = .none, .body = "x" },
        }),
    );
    try testing.expectError(
        error.EmptyField,
        build_request(arena, repo, .{ .comment_issue = .{ .number = 1, .body = "   " } }),
    );
    try testing.expectError(
        error.InvalidRef,
        build_request(arena, repo, .{
            .create_pr = .{ .title = "x", .head = "a..b", .base = "main" },
        }),
    );
}

test "forge github: format_api_error produces actionable secret-free errors" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    const auth_err = try format_api_error(arena, .{ .status = 401 }, true);
    try testing.expect(std.mem.find(u8, auth_err, "Error:") != null);
    try testing.expect(std.mem.find(u8, auth_err, "Next step:") != null);

    const rate_err = try format_api_error(arena, .{
        .status = 403,
        .rate_remaining = 0,
        .rate_reset_unix = 3660,
    }, false);
    try testing.expect(std.mem.find(u8, rate_err, "01:01 UTC") != null);
    try testing.expect(std.mem.find(u8, rate_err, "token") != null);

    const not_found = try format_api_error(arena, .{ .status = 404 }, false);
    try testing.expect(std.mem.find(u8, not_found, "private repos") != null);

    const unproc = try format_api_error(arena, .{
        .status = 422,
        .body = "{\"message\":\"Validation Failed\\nBad field\"}",
    }, true);
    try testing.expect(std.mem.find(u8, unproc, "HTTP 422") != null);
    try testing.expect(std.mem.find(u8, unproc, "Validation Failed") != null);
}

test "forge github: StdHttpFetcher refuses live HTTP in test builds and lists decode cleanly" {
    const testing = std.testing;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var live: StdHttpFetcher = .{ .client = &client };
    const blocked = try live.fetcher().send(arena, .{
        .method = .GET,
        .url = API_BASE ++ "/repos/vallahor/ymir/issues/1",
    }, null);
    try testing.expect(!blocked.ok());
    try testing.expect(blocked.transport_error != null);

    const issues_list = try decode_issue_list(
        arena,
        "[{\"number\":1,\"title\":\"One\",\"state\":\"open\",\"pull_request\":{}}]",
    );
    try testing.expectEqual(@as(usize, 1), issues_list.len);
    try testing.expect(issues_list[0].is_pull_request);

    const prs_list = try decode_pr_list(
        arena,
        "[{\"number\":2,\"title\":\"Two\",\"state\":\"closed\"," ++
            "\"merged_at\":\"2026-12-09T00:00:00Z\"}]",
    );
    try testing.expectEqual(@as(usize, 1), prs_list.len);
    try testing.expectEqual(ItemState.merged, prs_list[0].state);

    const oversized = try arena.alloc(u8, REQUEST_BODY_BYTES_MAX + 32);
    @memset(oversized, 'x');
    try testing.expectError(
        error.PayloadTooLarge,
        build_request(
            arena,
            .{ .owner = "vallahor", .name = "ymir" },
            .{ .comment_issue = .{ .number = 1, .body = oversized } },
        ),
    );
}
