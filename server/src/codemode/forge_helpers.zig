//! Standalone Lua codemode bridge for GitHub pull requests (`pr{}`) and issues (`issue{}`).
//!
//! Mounts callable `pr` and `issue` globals onto an `Eval` instance, routing every operation
//! through `subagent/forge_github.zig` with strict field validation, closed-enum checks, and
//! an optional `allow_write` admission hook.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const eval = @import("../lua/eval.zig");
const value = @import("../lua/value.zig");
const lib = @import("../lua/lib.zig");
const forge = @import("../subagent/forge_github.zig");
const forge_ref = @import("../subagent/forge_ref.zig");
const git_exec = @import("../subagent/git_exec.zig").git;

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const LuaFailure = value.Error;
const NIL = value.NIL;

const TABLE_FIELDS_MAX: u32 = 64;
const LIST_ITEMS_MAX: u32 = 64;
const PAGE_MAX: u32 = 1000;

/// Host seam for `pr{}` / `issue{}` bindings. Production resolves repo from git origin and
/// token from environment; tests inject an offline mock `HttpFetcher` with zero network I/O.
pub const ForgeHost = struct {
    allocator: Allocator,
    io: ?Io = null,
    cwd: []const u8 = "",
    fetcher: ?forge.HttpFetcher = null,
    repo_override: ?forge.RepoRef = null,
    token_override: ?[]const u8 = null,
    allow_write: ?*const fn (*anyopaque, forge.ForgeAction) bool = null,
    ctx: *anyopaque,
};

pub const PrVerb = enum {
    get,
    list,
    search,
    create,
    edit,
    close,
    reopen,
    merge,
    diff,
    files,
    checks,
    comments,
    comment,
    review_comments,
    reply,
    edit_comment,
    review,

    pub fn name(verb: PrVerb) []const u8 {
        return @tagName(verb);
    }

    pub fn example(verb: PrVerb) []const u8 {
        return switch (verb) {
            .get => "pr.get{number=42}",
            .list => "pr.list{state=\"open\", limit=20}",
            .search => "pr.search{query=\"scroll\", state=\"open\"}",
            .create => "pr.create{title=\"Fix bug\", head=\"feat\", base=\"main\"}",
            .edit => "pr.edit{number=42, title=\"New title\"}",
            .close => "pr.close{number=42}",
            .reopen => "pr.reopen{number=42}",
            .merge => "pr.merge{number=42, method=\"squash\"}",
            .diff => "pr.diff{number=42}",
            .files => "pr.files{number=42}",
            .checks => "pr.checks{number=42}",
            .comments => "pr.comments{number=42}",
            .comment => "pr.comment{number=42, body=\"Looks good\"}",
            .review_comments => "pr.review_comments{number=42}",
            .reply => "pr.reply{number=42, comment_id=501, body=\"Fixed\"}",
            .edit_comment => "pr.edit_comment{comment_id=501, body=\"Updated\"}",
            .review => "pr.review{number=42, event=\"comment\", body=\"Nice work\"}",
        };
    }

    pub fn allowed_fields(verb: PrVerb) []const []const u8 {
        return switch (verb) {
            .get => &.{ "number", "pr", "repo" },
            .list => &.{ "state", "limit", "page", "repo" },
            .search => &.{ "query", "state", "limit", "repo" },
            .create => &.{ "title", "head", "base", "body", "draft", "repo" },
            .edit => &.{
                "number", "pr", "title", "body", "base", "state", "maintainer_can_modify", "repo",
            },
            .close => &.{ "number", "pr", "repo" },
            .reopen => &.{ "number", "pr", "repo" },
            .merge => &.{
                "number", "pr", "method", "commit_title", "commit_message", "sha", "repo",
            },
            .diff => &.{ "number", "pr", "repo" },
            .files => &.{ "number", "pr", "limit", "repo" },
            .checks => &.{ "number", "pr", "ref", "limit", "repo" },
            .comments => &.{ "number", "pr", "limit", "repo" },
            .comment => &.{ "number", "pr", "body", "repo" },
            .review_comments => &.{ "number", "pr", "limit", "repo" },
            .reply => &.{ "number", "pr", "comment_id", "body", "repo" },
            .edit_comment => &.{ "comment_id", "body", "review", "repo" },
            .review => &.{ "number", "pr", "event", "body", "comments", "repo" },
        };
    }

    pub fn required_fields(verb: PrVerb) []const []const u8 {
        return switch (verb) {
            .create => &.{ "title", "head" },
            .comment => &.{"body"},
            .reply => &.{ "comment_id", "body" },
            .edit_comment => &.{ "comment_id", "body" },
            .review => &.{"event"},
            else => &.{},
        };
    }

    pub fn signature_line(verb: PrVerb) []const u8 {
        return switch (verb) {
            .get => "pr.get{number?:integer, pr?:integer, repo?:string} -> {ok, ..., text}",
            .list => "pr.list{state?:string, limit?:integer, page?:integer, repo?:string} -> " ++
                "{ok, items, text}",
            .search => "pr.search{query?:string, state?:string, limit?:integer, repo?:string} " ++
                "-> {ok, items, text}",
            .create => "pr.create{title:string, head:string, base?:string, body?:string, " ++
                "draft?:boolean, repo?:string} -> {ok, number, url, text}",
            .edit => "pr.edit{number?:integer, pr?:integer, title?:string, body?:string, " ++
                "base?:string, state?:string, maintainer_can_modify?:boolean, repo?:string} -> " ++
                "{ok, number, text}",
            .close => "pr.close{number?:integer, pr?:integer, repo?:string} -> {ok, number, text}",
            .reopen => "pr.reopen{number?:integer, pr?:integer, repo?:string} -> " ++
                "{ok, number, text}",
            .merge => "pr.merge{number?:integer, pr?:integer, method?:string, " ++
                "commit_title?:string, commit_message?:string, sha?:string, repo?:string} -> " ++
                "{ok, merged, sha, text}",
            .diff => "pr.diff{number?:integer, pr?:integer, repo?:string} -> {ok, diff, text}",
            .files => "pr.files{number?:integer, pr?:integer, limit?:integer, repo?:string} " ++
                "-> {ok, files, text}",
            .checks => "pr.checks{number?:integer, pr?:integer, ref?:string, limit?:integer, " ++
                "repo?:string} -> {ok, checks, text}",
            .comments => "pr.comments{number?:integer, pr?:integer, limit?:integer, " ++
                "repo?:string} -> {ok, comments, text}",
            .comment => "pr.comment{number?:integer, pr?:integer, body:string, repo?:string} " ++
                "-> {ok, text}",
            .review_comments => "pr.review_comments{number?:integer, pr?:integer, " ++
                "limit?:integer, repo?:string} -> {ok, comments, text}",
            .reply => "pr.reply{number?:integer, pr?:integer, comment_id:integer, " ++
                "body:string, repo?:string} -> {ok, text}",
            .edit_comment => "pr.edit_comment{comment_id:integer, body:string, " ++
                "review?:boolean, repo?:string} -> {ok, text}",
            .review => "pr.review{number?:integer, pr?:integer, event:string, body?:string, " ++
                "comments?:table[], repo?:string} -> {ok, text}",
        };
    }
};

pub const PR_RETURNS_JSON =
    "[{\"mode\":\"data\",\"when\":\"always\",\"shape\":\"table\"," ++
    "\"required\":[\"ok\",\"text\"]," ++
    "\"optional\":[\"number\",\"title\",\"state\",\"url\",\"head\",\"base\",\"draft\"," ++
    "\"body\",\"items\",\"files\",\"checks\",\"comments\",\"diff\",\"sha\",\"merged\"]}]";

pub const IssueVerb = enum {
    get,
    list,
    search,
    create,
    edit,
    close,
    reopen,
    comments,
    comment,
    edit_comment,

    pub fn name(verb: IssueVerb) []const u8 {
        return @tagName(verb);
    }

    pub fn example(verb: IssueVerb) []const u8 {
        return switch (verb) {
            .get => "issue.get{number=42}",
            .list => "issue.list{state=\"open\", limit=20}",
            .search => "issue.search{query=\"crash\", state=\"open\"}",
            .create => "issue.create{title=\"Bug report\", body=\"Details\"}",
            .edit => "issue.edit{number=42, title=\"Updated\"}",
            .close => "issue.close{number=42, state_reason=\"completed\"}",
            .reopen => "issue.reopen{number=42}",
            .comments => "issue.comments{number=42}",
            .comment => "issue.comment{number=42, body=\"Investigating\"}",
            .edit_comment => "issue.edit_comment{comment_id=301, body=\"Updated\"}",
        };
    }

    pub fn allowed_fields(verb: IssueVerb) []const []const u8 {
        return switch (verb) {
            .get => &.{ "number", "issue", "repo" },
            .list => &.{ "state", "labels", "limit", "page", "repo" },
            .search => &.{ "query", "state", "limit", "repo" },
            .create => &.{ "title", "body", "labels", "assignees", "repo" },
            .edit => &.{
                "number", "issue",     "title", "body", "state", "state_reason",
                "labels", "assignees", "repo",
            },
            .close => &.{ "number", "issue", "state_reason", "repo" },
            .reopen => &.{ "number", "issue", "repo" },
            .comments => &.{ "number", "issue", "limit", "repo" },
            .comment => &.{ "number", "issue", "body", "repo" },
            .edit_comment => &.{ "comment_id", "body", "repo" },
        };
    }

    pub fn required_fields(verb: IssueVerb) []const []const u8 {
        return switch (verb) {
            .create => &.{"title"},
            .comment => &.{"body"},
            .edit_comment => &.{ "comment_id", "body" },
            else => &.{},
        };
    }

    pub fn signature_line(verb: IssueVerb) []const u8 {
        return switch (verb) {
            .get => "issue.get{number?:integer, issue?:integer, repo?:string} -> {ok, ..., text}",
            .list => "issue.list{state?:string, labels?:string[], limit?:integer, " ++
                "page?:integer, repo?:string} -> {ok, items, text}",
            .search => "issue.search{query?:string, state?:string, limit?:integer, " ++
                "repo?:string} -> {ok, items, text}",
            .create => "issue.create{title:string, body?:string, labels?:string[], " ++
                "assignees?:string[], repo?:string} -> {ok, number, url, text}",
            .edit => "issue.edit{number?:integer, issue?:integer, title?:string, body?:string, " ++
                "state?:string, state_reason?:string, labels?:string[], assignees?:string[], " ++
                "repo?:string} -> {ok, number, text}",
            .close => "issue.close{number?:integer, issue?:integer, state_reason?:string, " ++
                "repo?:string} -> {ok, number, text}",
            .reopen => "issue.reopen{number?:integer, issue?:integer, repo?:string} -> " ++
                "{ok, number, text}",
            .comments => "issue.comments{number?:integer, issue?:integer, limit?:integer, " ++
                "repo?:string} -> {ok, comments, text}",
            .comment => "issue.comment{number?:integer, issue?:integer, body:string, " ++
                "repo?:string} -> {ok, text}",
            .edit_comment => "issue.edit_comment{comment_id:integer, body:string, " ++
                "repo?:string} -> {ok, text}",
        };
    }
};

pub const ISSUE_RETURNS_JSON =
    "[{\"mode\":\"data\",\"when\":\"always\",\"shape\":\"table\"," ++
    "\"required\":[\"ok\",\"text\"]," ++
    "\"optional\":[\"number\",\"title\",\"state\",\"url\",\"body\",\"labels\"," ++
    "\"assignees\",\"items\",\"comments\"]}]";

pub fn is_write_action(action: forge.ForgeAction) bool {
    return switch (action) {
        .get_issue,
        .list_issues,
        .search_issues,
        .list_issue_comments,
        .get_pr,
        .list_prs,
        .search_prs,
        .pr_diff,
        .pr_files,
        .pr_checks,
        .pr_comments,
        .pr_review_comments,
        => false,
        .create_issue,
        .edit_issue,
        .close_issue,
        .reopen_issue,
        .comment_issue,
        .edit_issue_comment,
        .create_pr,
        .edit_pr,
        .close_pr,
        .reopen_pr,
        .merge_pr,
        .comment_pr,
        .reply_pr_review_comment,
        .edit_pr_review_comment,
        .review_pr,
        => true,
    };
}

/// Mounts the callable `pr` and `issue` tables onto `globals`.
pub fn mount_forge_globals(
    ev: *Eval,
    host: *ForgeHost,
    globals: TableId,
) LuaFailure!void {
    const pr_tbl = try new_table(ev);
    const pr_mt = try new_table(ev);
    const pr_call = try lib.builtin(ev, "pr", lua_pr_call);
    ev.o.natives.items(.state)[ev.o.native_index(@backingInt(pr_call.u.func))] = host;
    try put(ev, pr_mt, "__call", pr_call);
    ev.o.tables.items(.mt)[@backingInt(pr_tbl)] = pr_mt;

    for (std.enums.values(PrVerb)) |verb| {
        const vname = try ev.arena.print("pr.{s}", .{verb.name()});
        const vf = try lib.builtin(ev, vname, lua_pr_verb);
        const vvals = try ev.arena.alloc(Value, 1);
        vvals[0] = value.int_value(@backingInt(verb));
        ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(vf.u.func))] = vvals;
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(vf.u.func))] = host;
        try put(ev, pr_tbl, verb.name(), vf);
    }
    try put(ev, globals, "pr", value.table_value(pr_tbl));

    const issue_tbl = try new_table(ev);
    const issue_mt = try new_table(ev);
    const issue_call = try lib.builtin(ev, "issue", lua_issue_call);
    ev.o.natives.items(.state)[ev.o.native_index(@backingInt(issue_call.u.func))] = host;
    try put(ev, issue_mt, "__call", issue_call);
    ev.o.tables.items(.mt)[@backingInt(issue_tbl)] = issue_mt;

    for (std.enums.values(IssueVerb)) |verb| {
        const vname = try ev.arena.print("issue.{s}", .{verb.name()});
        const vf = try lib.builtin(ev, vname, lua_issue_verb);
        const vvals = try ev.arena.alloc(Value, 1);
        vvals[0] = value.int_value(@backingInt(verb));
        ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(vf.u.func))] = vvals;
        ev.o.natives.items(.state)[ev.o.native_index(@backingInt(vf.u.func))] = host;
        try put(ev, issue_tbl, verb.name(), vf);
    }
    try put(ev, globals, "issue", value.table_value(issue_tbl));
}

fn host_of(ev: *Eval, f: FuncId) *ForgeHost {
    const raw = ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f))] orelse
        unreachable;
    return @ptrCast(@alignCast(raw));
}

fn lua_pr_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const host = host_of(ev, f);
    const given = lib.arg(args, 1);
    const tbl = try expect_optional_table(ev, "pr", given, "pr{number=42}");
    if (tbl == null) return dispatch_pr(ev, host, .list, null);
    const t = tbl.?;
    const has_number = get_field(ev, t, "number").kind != .nil;
    const has_pr = get_field(ev, t, "pr").kind != .nil;
    const has_query = get_field(ev, t, "query").kind != .nil;
    if ((has_number or has_pr) and has_query) {
        return fail(
            ev,
            "Error: pr: pass either number/pr or query, not both.\n" ++
                "Next step: call pr{number=42} or pr{query=\"keyword\"}.",
        );
    }
    if (has_number or has_pr) return dispatch_pr(ev, host, .get, t);
    if (has_query) return dispatch_pr(ev, host, .search, t);
    return dispatch_pr(ev, host, .list, t);
}

fn lua_pr_verb(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const host = host_of(ev, f);
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const verb: PrVerb = @fromBackingInt(@intCast(vals[0].u.i));
    const is_write = switch (verb) {
        .get, .list, .search, .diff, .files, .checks, .comments, .review_comments => false,
        .create, .edit, .close, .reopen, .merge, .comment, .reply, .edit_comment, .review => true,
    };
    if (is_write) try eval.check_tainted_args(ev, args);
    const cmd = try ev.arena.print("pr.{s}", .{verb.name()});
    const tbl = try expect_optional_table(ev, cmd, lib.arg(args, 0), verb.example());
    return dispatch_pr(ev, host, verb, tbl);
}
fn lua_issue_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const host = host_of(ev, f);
    const given = lib.arg(args, 1);
    const tbl = try expect_optional_table(ev, "issue", given, "issue{number=42}");
    if (tbl == null) return dispatch_issue(ev, host, .list, null);
    const t = tbl.?;
    const has_number = get_field(ev, t, "number").kind != .nil;
    const has_issue = get_field(ev, t, "issue").kind != .nil;
    const has_query = get_field(ev, t, "query").kind != .nil;
    if ((has_number or has_issue) and has_query) {
        return fail(
            ev,
            "Error: issue: pass either number/issue or query, not both.\n" ++
                "Next step: call issue{number=42} or issue{query=\"keyword\"}.",
        );
    }
    if (has_number or has_issue) return dispatch_issue(ev, host, .get, t);
    if (has_query) return dispatch_issue(ev, host, .search, t);
    return dispatch_issue(ev, host, .list, t);
}

fn lua_issue_verb(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const host = host_of(ev, f);
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const verb: IssueVerb = @fromBackingInt(@intCast(vals[0].u.i));
    const is_write = switch (verb) {
        .get, .list, .search, .comments => false,
        .create, .edit, .close, .reopen, .comment, .edit_comment => true,
    };
    if (is_write) try eval.check_tainted_args(ev, args);
    const cmd = try ev.arena.print("issue.{s}", .{verb.name()});
    const tbl = try expect_optional_table(ev, cmd, lib.arg(args, 0), verb.example());
    return dispatch_issue(ev, host, verb, tbl);
}
fn dispatch_pr(
    ev: *Eval,
    host: *ForgeHost,
    verb: PrVerb,
    maybe_tbl: ?TableId,
) LuaFailure![]const Value {
    const cmd = try ev.arena.print("pr.{s}", .{verb.name()});
    if (maybe_tbl) |tbl| {
        try validate_fields(ev, cmd, tbl, verb.allowed_fields(), verb.example());
    }

    switch (verb) {
        .get => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .get_pr = .{
                .number = num_spec.number,
            } });
            const detail = try decode_or_fail(
                forge.PrDetail,
                ev,
                cmd,
                forge.decode_pr(ev.arena, resp.body),
            );
            const out = try build_pr_result(ev, .get_pr, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .list => {
            const state = if (maybe_tbl) |t|
                try opt_item_state(ev, cmd, t, .open, true)
            else
                forge.ItemState.open;
            const limit = if (maybe_tbl) |t|
                try opt_limit(ev, cmd, t, forge.PER_PAGE_DEFAULT)
            else
                forge.PER_PAGE_DEFAULT;
            const page = if (maybe_tbl) |t| try opt_page(ev, cmd, t) else 1;
            const repo = try resolve_repo(ev, host, cmd, maybe_tbl, null);
            const resp = if (page > 1) blk: {
                const state_text = state.query_value() orelse return fail(
                    ev,
                    "Error: pr.list: invalid state.\n" ++
                        "Next step: use state=\"open\", \"closed\", or \"all\".",
                );
                const path = try ev.arena.print(
                    "/repos/{s}/{s}/pulls?state={s}&per_page={d}&page={d}",
                    .{ repo.owner, repo.name, state_text, limit, page },
                );
                break :blk try run_raw_get(ev, host, cmd, .list_prs, path);
            } else try run_action(ev, host, cmd, repo, .{ .list_prs = .{
                .state = state,
                .per_page = limit,
            } });
            const items = try decode_or_fail(
                []const forge.PrDetail,
                ev,
                cmd,
                forge.decode_pr_list(ev.arena, resp.body),
            );
            const out = try build_pr_list_result(ev, repo, items);
            return lib.ret1(ev, text_result(ev, out));
        },
        .search => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const raw_q = try req_string(ev, cmd, tbl, "query", verb.example());
            const state = try opt_search_state(ev, cmd, tbl);
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const full_q = try compose_search_query(ev.arena, raw_q, state);
            const repo = try resolve_repo(ev, host, cmd, tbl, null);
            const resp = try run_action(ev, host, cmd, repo, .{ .search_prs = .{
                .query = full_q,
                .per_page = limit,
            } });
            const res = try decode_or_fail(
                forge.SearchIssuesResult,
                ev,
                cmd,
                forge.decode_search_issues(ev.arena, resp.body),
            );
            const out = try build_search_result(ev, .search_prs, repo, res);
            return lib.ret1(ev, text_result(ev, out));
        },
        .create => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const title = try req_string(ev, cmd, tbl, "title", verb.example());
            const head = try req_string(ev, cmd, tbl, "head", verb.example());
            const base = try req_string(ev, cmd, tbl, "base", verb.example());
            const body = try opt_string(ev, cmd, tbl, "body") orelse "";
            const draft = try opt_bool(ev, cmd, tbl, "draft") orelse false;
            const repo = try resolve_repo(ev, host, cmd, tbl, null);
            const resp = try run_action(ev, host, cmd, repo, .{ .create_pr = .{
                .title = title,
                .head = head,
                .base = base,
                .body = body,
                .draft = draft,
            } });
            const detail = try decode_or_fail(
                forge.PrDetail,
                ev,
                cmd,
                forge.decode_pr(ev.arena, resp.body),
            );
            const out = try build_pr_result(ev, .create_pr, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .edit => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const title = try opt_string(ev, cmd, tbl, "title");
            const body = try opt_string(ev, cmd, tbl, "body");
            const base = try opt_string(ev, cmd, tbl, "base");
            const state = try opt_patch_state(ev, cmd, tbl);
            const mcm = try opt_bool(ev, cmd, tbl, "maintainer_can_modify");
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .edit_pr = .{
                .number = num_spec.number,
                .title = title,
                .body = body,
                .base = base,
                .state = state,
                .maintainer_can_modify = mcm,
            } });
            const detail = try decode_or_fail(
                forge.PrDetail,
                ev,
                cmd,
                forge.decode_pr(ev.arena, resp.body),
            );
            const out = try build_pr_result(ev, .edit_pr, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .close => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .close_pr = .{
                .number = num_spec.number,
            } });
            const detail = try decode_or_fail(
                forge.PrDetail,
                ev,
                cmd,
                forge.decode_pr(ev.arena, resp.body),
            );
            const out = try build_pr_result(ev, .close_pr, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .reopen => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .reopen_pr = .{
                .number = num_spec.number,
            } });
            const detail = try decode_or_fail(
                forge.PrDetail,
                ev,
                cmd,
                forge.decode_pr(ev.arena, resp.body),
            );
            const out = try build_pr_result(ev, .reopen_pr, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .merge => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const method = try opt_merge_method(ev, cmd, tbl);
            const commit_title = try opt_string(ev, cmd, tbl, "commit_title");
            const commit_message = try opt_string(ev, cmd, tbl, "commit_message");
            const sha = try opt_string(ev, cmd, tbl, "sha");
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .merge_pr = .{
                .number = num_spec.number,
                .merge_method = method,
                .commit_title = commit_title,
                .commit_message = commit_message,
                .sha = sha,
            } });
            const res = try decode_or_fail(
                forge.MergeResult,
                ev,
                cmd,
                forge.decode_merge_result(ev.arena, resp.body),
            );
            const out = try build_merge_result(ev, repo, num_spec.number, res);
            return lib.ret1(ev, text_result(ev, out));
        },
        .diff => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .pr_diff = .{
                .number = num_spec.number,
            } });
            const out = try new_result_base(ev, .pr_diff, repo);
            try put(ev, out, "number", value.int_value(num_spec.number));
            try put_text(ev, out, "diff", resp.body);
            try put_text(ev, out, "text", resp.body);
            return lib.ret1(ev, text_result(ev, out));
        },
        .files => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .pr_files = .{
                .number = num_spec.number,
                .per_page = limit,
            } });
            const files = try decode_or_fail(
                []const forge.PrFile,
                ev,
                cmd,
                forge.decode_pr_files(ev.arena, resp.body),
            );
            const out = try build_pr_files_result(ev, repo, num_spec.number, files);
            return lib.ret1(ev, text_result(ev, out));
        },
        .checks => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const maybe_ref = try opt_string(ev, cmd, tbl, "ref");
            const has_num = get_field(ev, tbl, "number").kind != .nil or
                get_field(ev, tbl, "pr").kind != .nil;
            if (maybe_ref == null and !has_num) {
                return fail(
                    ev,
                    "Error: pr.checks: pass number or ref.\n" ++
                        "Next step: call pr.checks{number=42} or pr.checks{ref=\"<head_sha>\"}.",
                );
            }
            var num_repo: ?forge.RepoRef = null;
            var number_opt: ?u32 = null;
            if (has_num) {
                const parsed = try parse_item_number_arg(
                    ev,
                    cmd,
                    tbl,
                    "pr",
                    .pr,
                    verb.example(),
                );
                num_repo = parsed.repo_override;
                number_opt = parsed.number;
            }
            const repo = try resolve_repo(ev, host, cmd, tbl, num_repo);
            const head_sha: []const u8 = if (maybe_ref) |r| r else blk: {
                const pr_resp = try run_action(ev, host, cmd, repo, .{ .get_pr = .{
                    .number = number_opt.?,
                } });
                const detail = try decode_or_fail(
                    forge.PrDetail,
                    ev,
                    cmd,
                    forge.decode_pr(ev.arena, pr_resp.body),
                );
                if (!forge.sha_ok(detail.head_sha)) {
                    return fail(
                        ev,
                        "Error: pr.checks: PR response has no valid head SHA.\n" ++
                            "Next step: pass ref=\"<head_sha>\" explicitly.",
                    );
                }
                break :blk detail.head_sha;
            };
            const resp = try run_action(ev, host, cmd, repo, .{ .pr_checks = .{
                .head_sha = head_sha,
                .per_page = limit,
            } });
            const runs = try decode_or_fail(
                []const forge.CheckRun,
                ev,
                cmd,
                forge.decode_check_runs(ev.arena, resp.body),
            );
            const out = try build_checks_result(ev, repo, number_opt, head_sha, runs);
            return lib.ret1(ev, text_result(ev, out));
        },
        .comments => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .pr_comments = .{
                .number = num_spec.number,
                .per_page = limit,
            } });
            const comments = try decode_or_fail(
                []const forge.Comment,
                ev,
                cmd,
                forge.decode_issue_comments(ev.arena, resp.body),
            );
            const out = try build_comments_result(
                ev,
                .pr_comments,
                repo,
                num_spec.number,
                comments,
            );
            return lib.ret1(ev, text_result(ev, out));
        },
        .comment => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const body = try req_string(ev, cmd, tbl, "body", verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .comment_pr = .{
                .number = num_spec.number,
                .body = body,
            } });
            const comment = try decode_or_fail(
                forge.Comment,
                ev,
                cmd,
                forge.decode_comment(ev.arena, resp.body),
            );
            const out = try build_comment_result(ev, .comment_pr, repo, comment);
            return lib.ret1(ev, text_result(ev, out));
        },
        .review_comments => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .pr_review_comments = .{
                .number = num_spec.number,
                .per_page = limit,
            } });
            const comments = try decode_or_fail(
                []const forge.ReviewComment,
                ev,
                cmd,
                forge.decode_review_comments(ev.arena, resp.body),
            );
            const out = try build_review_comments_result(ev, repo, num_spec.number, comments);
            return lib.ret1(ev, text_result(ev, out));
        },
        .reply => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const comment_id = try req_u64(ev, cmd, tbl, "comment_id", verb.example());
            const body = try req_string(ev, cmd, tbl, "body", verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .reply_pr_review_comment = .{
                .number = num_spec.number,
                .comment_id = comment_id,
                .body = body,
            } });
            const comment = try decode_or_fail(
                forge.ReviewComment,
                ev,
                cmd,
                forge.decode_review_comment(ev.arena, resp.body),
            );
            const out = try build_review_comment_result(
                ev,
                .reply_pr_review_comment,
                repo,
                comment,
            );
            return lib.ret1(ev, text_result(ev, out));
        },
        .edit_comment => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const comment_id = try req_u64(ev, cmd, tbl, "comment_id", verb.example());
            const body = try req_string(ev, cmd, tbl, "body", verb.example());
            const is_review = try opt_bool(ev, cmd, tbl, "review") orelse false;
            const repo = try resolve_repo(ev, host, cmd, tbl, null);
            if (is_review) {
                const resp = try run_action(ev, host, cmd, repo, .{ .edit_pr_review_comment = .{
                    .comment_id = comment_id,
                    .body = body,
                } });
                const comment = try decode_or_fail(
                    forge.ReviewComment,
                    ev,
                    cmd,
                    forge.decode_review_comment(ev.arena, resp.body),
                );
                const out = try build_review_comment_result(
                    ev,
                    .edit_pr_review_comment,
                    repo,
                    comment,
                );
                return lib.ret1(ev, text_result(ev, out));
            }
            const resp = try run_action(ev, host, cmd, repo, .{ .edit_issue_comment = .{
                .comment_id = comment_id,
                .body = body,
            } });
            const comment = try decode_or_fail(
                forge.Comment,
                ev,
                cmd,
                forge.decode_comment(ev.arena, resp.body),
            );
            const out = try build_comment_result(ev, .edit_issue_comment, repo, comment);
            return lib.ret1(ev, text_result(ev, out));
        },
        .review => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(ev, cmd, tbl, "pr", .pr, verb.example());
            const event_raw = try req_string(ev, cmd, tbl, "event", verb.example());
            const decision = forge.parse_review_decision(event_raw) orelse {
                const msg = try ev.arena.print(
                    "Error: {s}: invalid event \"{s}\" " ++
                        "(valid: approve, request_changes, comment).\nNext step: {s}",
                    .{ cmd, event_raw, verb.example() },
                );
                return fail(ev, msg);
            };
            if (decision == .none) {
                return fail(ev, try ev.arena.print(
                    "Error: {s}: invalid event \"{s}\" " ++
                        "(valid: approve, request_changes, comment).\nNext step: {s}",
                    .{ cmd, event_raw, verb.example() },
                ));
            }
            const body = try opt_string(ev, cmd, tbl, "body") orelse "";
            const inline_comments = try opt_inline_comments(ev, cmd, tbl);
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .review_pr = .{
                .number = num_spec.number,
                .decision = decision,
                .body = body,
                .comments = inline_comments,
            } });
            const out = try build_review_result(ev, repo, num_spec.number, decision, resp.body);
            return lib.ret1(ev, text_result(ev, out));
        },
    }
}

fn dispatch_issue(
    ev: *Eval,
    host: *ForgeHost,
    verb: IssueVerb,
    maybe_tbl: ?TableId,
) LuaFailure![]const Value {
    const cmd = try ev.arena.print("issue.{s}", .{verb.name()});
    if (maybe_tbl) |tbl| {
        try validate_fields(ev, cmd, tbl, verb.allowed_fields(), verb.example());
    }

    switch (verb) {
        .get => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(
                ev,
                cmd,
                tbl,
                "issue",
                .issue,
                verb.example(),
            );
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .get_issue = .{
                .number = num_spec.number,
            } });
            const detail = try decode_or_fail(
                forge.IssueDetail,
                ev,
                cmd,
                forge.decode_issue(ev.arena, resp.body),
            );
            const out = try build_issue_result(ev, .get_issue, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .list => {
            const state = if (maybe_tbl) |t|
                try opt_item_state(ev, cmd, t, .open, true)
            else
                forge.ItemState.open;
            const labels = if (maybe_tbl) |t| try opt_labels_filter(ev, cmd, t) else null;
            const limit = if (maybe_tbl) |t|
                try opt_limit(ev, cmd, t, forge.PER_PAGE_DEFAULT)
            else
                forge.PER_PAGE_DEFAULT;
            const page = if (maybe_tbl) |t| try opt_page(ev, cmd, t) else 1;
            const repo = try resolve_repo(ev, host, cmd, maybe_tbl, null);
            const resp = if (labels != null or page > 1) blk: {
                const state_text = state.query_value() orelse return fail(
                    ev,
                    "Error: issue.list: invalid state.\n" ++
                        "Next step: use state=\"open\", \"closed\", or \"all\".",
                );
                const path = try build_issue_list_path(
                    ev.arena,
                    repo,
                    state_text,
                    limit,
                    page,
                    labels,
                );
                break :blk try run_raw_get(ev, host, cmd, .list_issues, path);
            } else try run_action(ev, host, cmd, repo, .{ .list_issues = .{
                .state = state,
                .per_page = limit,
            } });
            const items = try decode_or_fail(
                []const forge.IssueDetail,
                ev,
                cmd,
                forge.decode_issue_list(ev.arena, resp.body),
            );
            const out = try build_issue_list_result(ev, repo, items);
            return lib.ret1(ev, text_result(ev, out));
        },
        .search => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const raw_q = try req_string(ev, cmd, tbl, "query", verb.example());
            const state = try opt_search_state(ev, cmd, tbl);
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const full_q = try compose_search_query(ev.arena, raw_q, state);
            const repo = try resolve_repo(ev, host, cmd, tbl, null);
            const resp = try run_action(ev, host, cmd, repo, .{ .search_issues = .{
                .query = full_q,
                .per_page = limit,
            } });
            const res = try decode_or_fail(
                forge.SearchIssuesResult,
                ev,
                cmd,
                forge.decode_search_issues(ev.arena, resp.body),
            );
            const out = try build_search_result(ev, .search_issues, repo, res);
            return lib.ret1(ev, text_result(ev, out));
        },
        .create => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const title = try req_string(ev, cmd, tbl, "title", verb.example());
            const body = try opt_string(ev, cmd, tbl, "body");
            const labels = try opt_string_list(ev, cmd, tbl, "labels");
            const assignees = try opt_string_list(ev, cmd, tbl, "assignees");
            const repo = try resolve_repo(ev, host, cmd, tbl, null);
            const resp = try run_action(ev, host, cmd, repo, .{ .create_issue = .{
                .title = title,
                .body = body,
                .labels = labels,
                .assignees = assignees,
            } });
            const detail = try decode_or_fail(
                forge.IssueDetail,
                ev,
                cmd,
                forge.decode_issue(ev.arena, resp.body),
            );
            const out = try build_issue_result(ev, .create_issue, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .edit => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(
                ev,
                cmd,
                tbl,
                "issue",
                .issue,
                verb.example(),
            );
            const title = try opt_string(ev, cmd, tbl, "title");
            const body = try opt_string(ev, cmd, tbl, "body");
            const state = try opt_patch_state(ev, cmd, tbl);
            const state_reason = try opt_state_reason(ev, cmd, tbl);
            const labels = try opt_string_list(ev, cmd, tbl, "labels");
            const assignees = try opt_string_list(ev, cmd, tbl, "assignees");
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .edit_issue = .{
                .number = num_spec.number,
                .title = title,
                .body = body,
                .state = state,
                .state_reason = state_reason,
                .labels = labels,
                .assignees = assignees,
            } });
            const detail = try decode_or_fail(
                forge.IssueDetail,
                ev,
                cmd,
                forge.decode_issue(ev.arena, resp.body),
            );
            const out = try build_issue_result(ev, .edit_issue, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .close => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(
                ev,
                cmd,
                tbl,
                "issue",
                .issue,
                verb.example(),
            );
            const state_reason = try opt_state_reason(ev, cmd, tbl);
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .close_issue = .{
                .number = num_spec.number,
                .state_reason = state_reason,
            } });
            const detail = try decode_or_fail(
                forge.IssueDetail,
                ev,
                cmd,
                forge.decode_issue(ev.arena, resp.body),
            );
            const out = try build_issue_result(ev, .close_issue, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .reopen => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(
                ev,
                cmd,
                tbl,
                "issue",
                .issue,
                verb.example(),
            );
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .reopen_issue = .{
                .number = num_spec.number,
            } });
            const detail = try decode_or_fail(
                forge.IssueDetail,
                ev,
                cmd,
                forge.decode_issue(ev.arena, resp.body),
            );
            const out = try build_issue_result(ev, .reopen_issue, repo, detail);
            return lib.ret1(ev, text_result(ev, out));
        },
        .comments => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(
                ev,
                cmd,
                tbl,
                "issue",
                .issue,
                verb.example(),
            );
            const limit = try opt_limit(ev, cmd, tbl, forge.PER_PAGE_DEFAULT);
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .list_issue_comments = .{
                .number = num_spec.number,
                .per_page = limit,
            } });
            const comments = try decode_or_fail(
                []const forge.Comment,
                ev,
                cmd,
                forge.decode_issue_comments(ev.arena, resp.body),
            );
            const out = try build_comments_result(
                ev,
                .list_issue_comments,
                repo,
                num_spec.number,
                comments,
            );
            return lib.ret1(ev, text_result(ev, out));
        },
        .comment => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const num_spec = try parse_item_number_arg(
                ev,
                cmd,
                tbl,
                "issue",
                .issue,
                verb.example(),
            );
            const body = try req_string(ev, cmd, tbl, "body", verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, num_spec.repo_override);
            const resp = try run_action(ev, host, cmd, repo, .{ .comment_issue = .{
                .number = num_spec.number,
                .body = body,
            } });
            const comment = try decode_or_fail(
                forge.Comment,
                ev,
                cmd,
                forge.decode_comment(ev.arena, resp.body),
            );
            const out = try build_comment_result(ev, .comment_issue, repo, comment);
            return lib.ret1(ev, text_result(ev, out));
        },
        .edit_comment => {
            const tbl = try require_table(ev, cmd, maybe_tbl, verb.example());
            const comment_id = try req_u64(ev, cmd, tbl, "comment_id", verb.example());
            const body = try req_string(ev, cmd, tbl, "body", verb.example());
            const repo = try resolve_repo(ev, host, cmd, tbl, null);
            const resp = try run_action(ev, host, cmd, repo, .{ .edit_issue_comment = .{
                .comment_id = comment_id,
                .body = body,
            } });
            const comment = try decode_or_fail(
                forge.Comment,
                ev,
                cmd,
                forge.decode_comment(ev.arena, resp.body),
            );
            const out = try build_comment_result(ev, .edit_issue_comment, repo, comment);
            return lib.ret1(ev, text_result(ev, out));
        },
    }
}

// ---------------------------------------------------------------------------
// Execution, admission, repo/token resolution
// ---------------------------------------------------------------------------

fn check_write_policy(
    ev: *Eval,
    host: *ForgeHost,
    cmd: []const u8,
    action: forge.ForgeAction,
) LuaFailure!void {
    if (!is_write_action(action)) return;
    const allow_fn = host.allow_write orelse return;
    if (!allow_fn(host.ctx, action)) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: write action \"{s}\" is not permitted by policy.\n" ++
                "Next step: request write approval or use a read-only GitHub query.",
            .{ cmd, @tagName(action) },
        ));
    }
}

fn run_action(
    ev: *Eval,
    host: *ForgeHost,
    cmd: []const u8,
    repo: forge.RepoRef,
    action_req: forge.ActionRequest,
) LuaFailure!forge.HttpResponse {
    const action: forge.ForgeAction = std.meta.activeTag(action_req);
    try check_write_policy(ev, host, cmd, action);

    var token_buf: forge.Token = .{};
    defer token_buf.clear();
    const token_ptr = resolve_token(host, &token_buf);
    const authenticated = token_ptr != null;

    const resp = if (host.fetcher) |fetcher|
        forge.execute_action(ev.arena, fetcher, repo, action_req, token_ptr) catch |err|
            return map_execute_error(ev, cmd, err)
    else blk: {
        const io = host.io orelse return fail(ev, try ev.arena.print(
            "Error: {s}: no GitHub HTTP transport available.\n" ++
                "Next step: configure host I/O or inject a mock fetcher in tests.",
            .{cmd},
        ));
        var http_client: std.http.Client = .{ .allocator = ev.arena, .io = io };
        defer http_client.deinit();
        var std_fetcher: forge.StdHttpFetcher = .{ .client = &http_client };
        break :blk forge.execute_action(
            ev.arena,
            std_fetcher.fetcher(),
            repo,
            action_req,
            token_ptr,
        ) catch |err| return map_execute_error(ev, cmd, err);
    };

    if (!resp.ok()) {
        const msg = try forge.format_api_error(ev.arena, resp, authenticated);
        return fail(ev, msg);
    }
    return resp;
}

fn run_raw_get(
    ev: *Eval,
    host: *ForgeHost,
    cmd: []const u8,
    action: forge.ForgeAction,
    path: []const u8,
) LuaFailure!forge.HttpResponse {
    try check_write_policy(ev, host, cmd, action);
    const url = forge.build_api_url(ev.arena, path) catch |err|
        return map_execute_error(ev, cmd, err);

    var token_buf: forge.Token = .{};
    defer token_buf.clear();
    const token_ptr = resolve_token(host, &token_buf);
    const authenticated = token_ptr != null;

    const req: forge.HttpRequest = .{
        .method = .GET,
        .url = url,
        .accept = .json,
        .bytes_max = forge.RESPONSE_BYTES_MAX,
    };
    const resp = if (host.fetcher) |fetcher|
        try fetcher.send(ev.arena, req, token_ptr)
    else blk: {
        const io = host.io orelse return fail(ev, try ev.arena.print(
            "Error: {s}: no GitHub HTTP transport available.\n" ++
                "Next step: configure host I/O or inject a mock fetcher in tests.",
            .{cmd},
        ));
        var http_client: std.http.Client = .{ .allocator = ev.arena, .io = io };
        defer http_client.deinit();
        var std_fetcher: forge.StdHttpFetcher = .{ .client = &http_client };
        break :blk try std_fetcher.fetcher().send(ev.arena, req, token_ptr);
    };

    if (!resp.ok()) {
        const msg = try forge.format_api_error(ev.arena, resp, authenticated);
        return fail(ev, msg);
    }
    return resp;
}

fn map_execute_error(ev: *Eval, cmd: []const u8, err: forge.ExecuteError) LuaFailure {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.EmptyPatch => fail(ev, try ev.arena.print(
            "Error: {s}: edit requires at least one field to update.\n" ++
                "Next step: pass title, body, state, labels, assignees, or base.",
            .{cmd},
        )),
        error.EmptyField => fail(ev, try ev.arena.print(
            "Error: {s}: required text field must not be blank.\n" ++
                "Next step: pass a nonempty title or body.",
            .{cmd},
        )),
        error.InvalidStateReason => fail(ev, try ev.arena.print(
            "Error: {s}: state_reason conflicts with target state.\n" ++
                "Next step: use \"completed\" or \"not_planned\" when closing, " ++
                "\"reopened\" when reopening.",
            .{cmd},
        )),
        else => fail(ev, try ev.arena.print(
            "Error: {s}: invalid GitHub request ({s}).\n" ++
                "Next step: check the target number, repository, and field values.",
            .{ cmd, @errorName(err) },
        )),
    };
}

fn resolve_repo(
    ev: *Eval,
    host: *ForgeHost,
    cmd: []const u8,
    maybe_tbl: ?TableId,
    from_ref: ?forge.RepoRef,
) LuaFailure!forge.RepoRef {
    if (maybe_tbl) |tbl| {
        if (try opt_string(ev, cmd, tbl, "repo")) |raw| {
            return parse_repo_slug(ev, cmd, raw);
        }
    }
    if (from_ref) |r| {
        if (forge.validate_repo(r)) return r;
    }
    if (host.repo_override) |r| {
        if (forge.validate_repo(r)) return r;
    }
    if (host.io) |io| if (host.cwd.len > 0) {
        if (try git_exec(ev.arena, io, host.cwd, &.{ "remote", "get-url", "origin" })) |origin| {
            if (forge.repo_from_origin(origin)) |r| {
                return r;
            } else |_| {}
        }
    };
    return fail(ev, try ev.arena.print(
        "Error: {s}: cannot resolve GitHub repository.\n" ++
            "Next step: run inside a repo with a GitHub origin remote or pass " ++
            "repo=\"owner/name\".",
        .{cmd},
    ));
}

fn parse_repo_slug(ev: *Eval, cmd: []const u8, raw: []const u8) LuaFailure!forge.RepoRef {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const slash = std.mem.findScalar(u8, trimmed, '/') orelse return fail(ev, try ev.arena.print(
        "Error: {s}: invalid repo \"{s}\"; expected \"owner/name\".\n" ++
            "Next step: pass repo=\"acme/widget\".",
        .{ cmd, trimmed },
    ));
    const owner = trimmed[0..slash];
    const rest = trimmed[slash + 1 ..];
    if (std.mem.findScalar(u8, rest, '/') != null) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: invalid repo \"{s}\"; expected \"owner/name\".\n" ++
                "Next step: pass repo=\"acme/widget\".",
            .{ cmd, trimmed },
        ));
    }
    const repo: forge.RepoRef = .{ .owner = owner, .name = rest };
    if (!forge.validate_repo(repo)) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: invalid repo \"{s}\".\nNext step: pass repo=\"acme/widget\".",
            .{ cmd, trimmed },
        ));
    }
    return repo;
}

fn resolve_token(host: *const ForgeHost, out: *forge.Token) ?*const forge.Token {
    const raw: ?[]const u8 = blk: {
        if (host.token_override) |tok| {
            break :blk if (tok.len > 0) tok else null;
        }
        if (builtin.is_test) break :blk null;
        if (std.c.getenv("GITHUB_TOKEN")) |ptr| {
            const val = std.mem.span(ptr);
            if (val.len > 0) break :blk val;
        }
        if (std.c.getenv("GH_TOKEN")) |ptr| {
            const val = std.mem.span(ptr);
            if (val.len > 0) break :blk val;
        }
        break :blk null;
    };
    const token_text = raw orelse return null;
    out.* = forge.Token.init(token_text) catch return null;
    return out;
}

// ---------------------------------------------------------------------------
// Argument parsing & validation helpers
// ---------------------------------------------------------------------------

fn expect_optional_table(
    ev: *Eval,
    cmd: []const u8,
    given: Value,
    example: []const u8,
) LuaFailure!?TableId {
    if (given.kind == .nil) return null;
    if (given.kind != .table) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: expected a table of named arguments.\nNext step: {s}",
            .{ cmd, example },
        ));
    }
    return given.u.t;
}

fn require_table(
    ev: *Eval,
    cmd: []const u8,
    maybe_tbl: ?TableId,
    example: []const u8,
) LuaFailure!TableId {
    return maybe_tbl orelse fail(ev, try ev.arena.print(
        "Error: {s}: expected a table of named arguments.\nNext step: {s}",
        .{ cmd, example },
    ));
}

fn validate_fields(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    allowed: []const []const u8,
    example: []const u8,
) LuaFailure!void {
    var key = NIL;
    var count: u32 = 0;
    while (value.table_next(&ev.o, tbl, key)) |next| {
        if (next.k.kind == .nil) break;
        count += 1;
        if (count > TABLE_FIELDS_MAX) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: too many fields (limit {d}).\nNext step: {s}",
                .{ cmd, TABLE_FIELDS_MAX, example },
            ));
        }
        key = next.k;
        if (next.k.kind != .string) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: expected named fields, not positional arguments.\nNext step: {s}",
                .{ cmd, example },
            ));
        }
        const k = value.as_str(&ev.o, next.k);
        var found = false;
        for (allowed) |valid| {
            if (std.mem.eql(u8, valid, k)) {
                found = true;
                break;
            }
        }
        if (!found) {
            const valid_list = try std.mem.join(ev.arena, ", ", allowed);
            return fail(ev, try ev.arena.print(
                "Error: {s}: unknown field \"{s}\" (valid: {s}).\nNext step: {s}",
                .{ cmd, k, valid_list, example },
            ));
        }
    }
}

fn parse_item_number_arg(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    alias: ?[]const u8,
    kind: forge.ForgeKind,
    example: []const u8,
) LuaFailure!forge_ref.TargetSpec {
    const num_val = get_field(ev, tbl, "number");
    const alias_val = if (alias) |a| get_field(ev, tbl, a) else NIL;
    if (num_val.kind != .nil and alias_val.kind != .nil) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: pass number or {s}, not both.\nNext step: {s}",
            .{ cmd, alias.?, example },
        ));
    }
    const raw = if (num_val.kind != .nil) num_val else alias_val;
    if (raw.kind == .nil) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: missing required field \"number\".\nNext step: {s}",
            .{ cmd, example },
        ));
    }
    const outcome = if (raw.kind == .string)
        try forge_ref.parse_target_text(ev.arena, kind, value.as_str(&ev.o, raw))
    else if (eval.to_integer_strict(&ev.o, raw)) |n|
        try forge_ref.parse_target_number(ev.arena, kind, n)
    else
        return fail(ev, try ev.arena.print(
            "Error: {s}: number must be a positive integer or \"#N\" reference.\nNext step: {s}",
            .{ cmd, example },
        ));

    return switch (outcome) {
        .spec => |s| s,
        .failure => |why| fail(ev, why),
    };
}

fn req_string(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    field: []const u8,
    example: []const u8,
) LuaFailure![]const u8 {
    const v = get_field(ev, tbl, field);
    if (v.kind == .nil) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: missing required field \"{s}\".\nNext step: {s}",
            .{ cmd, field, example },
        ));
    }
    if (v.kind != .string) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: field \"{s}\" must be a string.\nNext step: {s}",
            .{ cmd, field, example },
        ));
    }
    return value.as_str(&ev.o, v);
}

fn opt_string(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    field: []const u8,
) LuaFailure!?[]const u8 {
    const v = get_field(ev, tbl, field);
    if (v.kind == .nil) return null;
    if (v.kind != .string) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: field \"{s}\" must be a string.\nNext step: pass a string value.",
            .{ cmd, field },
        ));
    }
    return value.as_str(&ev.o, v);
}

fn opt_bool(ev: *Eval, cmd: []const u8, tbl: TableId, field: []const u8) LuaFailure!?bool {
    const v = get_field(ev, tbl, field);
    if (v.kind == .nil) return null;
    if (v.kind != .bool) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: field \"{s}\" must be a boolean.\nNext step: pass true or false.",
            .{ cmd, field },
        ));
    }
    return v.u.b;
}

fn req_u64(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    field: []const u8,
    example: []const u8,
) LuaFailure!u64 {
    const v = get_field(ev, tbl, field);
    if (v.kind == .nil) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: missing required field \"{s}\".\nNext step: {s}",
            .{ cmd, field, example },
        ));
    }
    const n = eval.to_integer_strict(&ev.o, v) orelse return fail(ev, try ev.arena.print(
        "Error: {s}: field \"{s}\" must be a positive integer.\nNext step: {s}",
        .{ cmd, field, example },
    ));
    if (n <= 0) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: field \"{s}\" must be positive.\nNext step: {s}",
            .{ cmd, field, example },
        ));
    }
    return @intCast(n);
}

fn opt_limit(ev: *Eval, cmd: []const u8, tbl: TableId, default_val: u32) LuaFailure!u32 {
    const v = get_field(ev, tbl, "limit");
    if (v.kind == .nil) return default_val;
    const n = eval.to_integer_strict(&ev.o, v) orelse return fail(ev, try ev.arena.print(
        "Error: {s}: limit must be an integer between 1 and {d}.\n" ++
            "Next step: pass limit=20.",
        .{ cmd, forge.PER_PAGE_MAX },
    ));
    if (n < 1 or n > forge.PER_PAGE_MAX) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: limit must be between 1 and {d}.\nNext step: pass limit=20.",
            .{ cmd, forge.PER_PAGE_MAX },
        ));
    }
    return @intCast(n);
}

fn opt_page(ev: *Eval, cmd: []const u8, tbl: TableId) LuaFailure!u32 {
    const v = get_field(ev, tbl, "page");
    if (v.kind == .nil) return 1;
    const n = eval.to_integer_strict(&ev.o, v) orelse return fail(ev, try ev.arena.print(
        "Error: {s}: page must be an integer between 1 and {d}.\n" ++
            "Next step: pass page=1.",
        .{ cmd, PAGE_MAX },
    ));
    if (n < 1 or n > PAGE_MAX) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: page must be between 1 and {d}.\nNext step: pass page=1.",
            .{ cmd, PAGE_MAX },
        ));
    }
    return @intCast(n);
}

fn opt_item_state(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    default_state: forge.ItemState,
    allow_all: bool,
) LuaFailure!forge.ItemState {
    const raw = try opt_string(ev, cmd, tbl, "state") orelse return default_state;
    const state = forge.parse_item_state(raw) orelse return fail(ev, try ev.arena.print(
        "Error: {s}: invalid state \"{s}\" (valid: open, closed{s}).\n" ++
            "Next step: pass state=\"open\".",
        .{ cmd, raw, if (allow_all) ", all" else "" },
    ));
    if (state == .merged or (!allow_all and state == .all)) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: invalid state \"{s}\" (valid: open, closed{s}).\n" ++
                "Next step: pass state=\"open\".",
            .{ cmd, raw, if (allow_all) ", all" else "" },
        ));
    }
    return state;
}

fn opt_patch_state(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
) LuaFailure!?forge.ItemState {
    const raw = try opt_string(ev, cmd, tbl, "state") orelse return null;
    const state = forge.parse_item_state(raw) orelse return fail(ev, try ev.arena.print(
        "Error: {s}: invalid state \"{s}\" (valid: open, closed).\n" ++
            "Next step: pass state=\"open\" or state=\"closed\".",
        .{ cmd, raw },
    ));
    if (state.patch_value() == null) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: invalid state \"{s}\" (valid: open, closed).\n" ++
                "Next step: pass state=\"open\" or state=\"closed\".",
            .{ cmd, raw },
        ));
    }
    return state;
}

fn opt_search_state(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
) LuaFailure!?forge.ItemState {
    const raw = try opt_string(ev, cmd, tbl, "state") orelse return null;
    const state = forge.parse_item_state(raw) orelse return fail(ev, try ev.arena.print(
        "Error: {s}: invalid state \"{s}\" (valid: open, closed, all).\n" ++
            "Next step: pass state=\"open\", \"closed\", or \"all\".",
        .{ cmd, raw },
    ));
    if (state == .merged) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: invalid state \"{s}\" (valid: open, closed, all).\n" ++
                "Next step: pass state=\"open\", \"closed\", or \"all\".",
            .{ cmd, raw },
        ));
    }
    return state;
}

fn opt_state_reason(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
) LuaFailure!?forge.IssueStateReason {
    const raw = try opt_string(ev, cmd, tbl, "state_reason") orelse return null;
    return forge.parse_issue_state_reason(raw) orelse fail(ev, try ev.arena.print(
        "Error: {s}: invalid state_reason \"{s}\" (valid: completed, not_planned, reopened).\n" ++
            "Next step: pass state_reason=\"completed\" or \"not_planned\".",
        .{ cmd, raw },
    ));
}

fn opt_merge_method(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
) LuaFailure!forge.MergeMethod {
    const raw = try opt_string(ev, cmd, tbl, "method") orelse return .merge;
    return forge.parse_merge_method(raw) orelse fail(ev, try ev.arena.print(
        "Error: {s}: invalid method \"{s}\" (valid: merge, squash, rebase).\n" ++
            "Next step: pass method=\"squash\".",
        .{ cmd, raw },
    ));
}

fn opt_string_list(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
    field: []const u8,
) LuaFailure!?[]const []const u8 {
    const v = get_field(ev, tbl, field);
    if (v.kind == .nil) return null;
    if (v.kind != .table) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: field \"{s}\" must be a list of strings.\n" ++
                "Next step: pass {s}={{\"item\"}}.",
            .{ cmd, field, field },
        ));
    }
    var list: std.ArrayList([]const u8) = .empty;
    var index: i64 = 1;
    while (index <= LIST_ITEMS_MAX + 1) : (index += 1) {
        const item = at(ev, v.u.t, index);
        if (item.kind == .nil) break;
        if (list.items.len >= LIST_ITEMS_MAX) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: field \"{s}\" exceeds {d} items.\n" ++
                    "Next step: pass fewer items.",
                .{ cmd, field, LIST_ITEMS_MAX },
            ));
        }
        if (item.kind != .string) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: field \"{s}\" entries must be strings.\n" ++
                    "Next step: pass {s}={{\"item\"}}.",
                .{ cmd, field, field },
            ));
        }
        try list.append(ev.arena, value.as_str(&ev.o, item));
    }
    return list.items;
}

fn opt_labels_filter(ev: *Eval, cmd: []const u8, tbl: TableId) LuaFailure!?[]const u8 {
    const v = get_field(ev, tbl, "labels");
    if (v.kind == .nil) return null;
    if (v.kind == .string) {
        const s = std.mem.trim(u8, value.as_str(&ev.o, v), " \t\r\n");
        if (s.len == 0) return null;
        return s;
    }
    const items = try opt_string_list(ev, cmd, tbl, "labels") orelse return null;
    if (items.len == 0) return null;
    return try std.mem.join(ev.arena, ",", items);
}

fn opt_inline_comments(
    ev: *Eval,
    cmd: []const u8,
    tbl: TableId,
) LuaFailure![]const forge.InlineReviewComment {
    const v = get_field(ev, tbl, "comments");
    if (v.kind == .nil) return &.{};
    if (v.kind != .table) {
        return fail(ev, try ev.arena.print(
            "Error: {s}: comments must be an array of {{path, line, body, side?}} tables.\n" ++
                "Next step: pass comments={{{{path=\"a.zig\", line=10, body=\"nit\"}}}}.",
            .{cmd},
        ));
    }
    const comment_fields: []const []const u8 = &.{ "path", "line", "body", "side" };
    var list: std.ArrayList(forge.InlineReviewComment) = .empty;
    var index: i64 = 1;
    while (index <= LIST_ITEMS_MAX + 1) : (index += 1) {
        const item = at(ev, v.u.t, index);
        if (item.kind == .nil) break;
        if (list.items.len >= LIST_ITEMS_MAX) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: comments exceeds {d} items.\nNext step: pass fewer inline comments.",
                .{ cmd, LIST_ITEMS_MAX },
            ));
        }
        if (item.kind != .table) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: each review comment must be a table {{path, line, body, side?}}.\n" ++
                    "Next step: check comments[{d}].",
                .{ cmd, index },
            ));
        }
        try validate_fields(
            ev,
            cmd,
            item.u.t,
            comment_fields,
            "comments={{path=\"a.zig\", line=10, body=\"nit\"}}",
        );
        const path = try req_string(
            ev,
            cmd,
            item.u.t,
            "path",
            "comments={{path=\"a.zig\", line=10, body=\"nit\"}}",
        );
        const line_u64 = try req_u64(
            ev,
            cmd,
            item.u.t,
            "line",
            "comments={{path=\"a.zig\", line=10, body=\"nit\"}}",
        );
        if (line_u64 > std.math.maxInt(u32)) {
            return fail(ev, try ev.arena.print(
                "Error: {s}: review comment line number is out of range.\n" ++
                    "Next step: pass a valid positive line number.",
                .{cmd},
            ));
        }
        const body = try req_string(
            ev,
            cmd,
            item.u.t,
            "body",
            "comments={{path=\"a.zig\", line=10, body=\"nit\"}}",
        );
        const side: forge.DiffSide = if (try opt_string(ev, cmd, item.u.t, "side")) |s|
            forge.parse_diff_side(s) orelse return fail(ev, try ev.arena.print(
                "Error: {s}: invalid side \"{s}\" (valid: left, right).\n" ++
                    "Next step: pass side=\"RIGHT\" or side=\"LEFT\".",
                .{ cmd, s },
            ))
        else
            .right;
        try list.append(ev.arena, .{
            .path = path,
            .line = @intCast(line_u64),
            .body = body,
            .side = side,
        });
    }
    return list.items;
}

fn compose_search_query(
    arena: Allocator,
    raw_query: []const u8,
    state: ?forge.ItemState,
) Allocator.Error![]const u8 {
    const trimmed = std.mem.trim(u8, raw_query, " \t\r\n");
    const st = state orelse return trimmed;
    return switch (st) {
        .open => arena.print("is:open {s}", .{trimmed}),
        .closed => arena.print("is:closed {s}", .{trimmed}),
        .all, .merged => trimmed,
    };
}

fn build_issue_list_path(
    arena: Allocator,
    repo: forge.RepoRef,
    state_text: []const u8,
    limit: u32,
    page: u32,
    labels: ?[]const u8,
) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print(
        "/repos/{s}/{s}/issues?state={s}&per_page={d}",
        .{ repo.owner, repo.name, state_text, limit },
    ) catch return error.OutOfMemory;
    if (page > 1) {
        w.print("&page={d}", .{page}) catch return error.OutOfMemory;
    }
    if (labels) |raw_labels| {
        w.writeAll("&labels=") catch return error.OutOfMemory;
        for (raw_labels) |byte| {
            const safe = std.ascii.isAlphanumeric(byte) or
                byte == '-' or byte == '_' or byte == '.' or byte == ',';
            if (safe) {
                w.writeByte(byte) catch return error.OutOfMemory;
            } else {
                w.print("%{X:0>2}", .{byte}) catch return error.OutOfMemory;
            }
        }
    }
    return out.written();
}

// ---------------------------------------------------------------------------
// Result table builders
// ---------------------------------------------------------------------------

fn new_result_base(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
) LuaFailure!TableId {
    const out = try new_table(ev);
    try put(ev, out, "ok", value.bool_value(true));
    try put_text(ev, out, "action", @tagName(action));
    const repo_slug = try ev.arena.print("{s}/{s}", .{ repo.owner, repo.name });
    try put_text(ev, out, "repo", repo_slug);
    return out;
}

fn build_issue_fields(ev: *Eval, t: TableId, detail: forge.IssueDetail) LuaFailure!void {
    try put(ev, t, "number", value.int_value(detail.number));
    try put_text(ev, t, "title", detail.title);
    try put_text(ev, t, "state", @tagName(detail.state));
    try put_text(ev, t, "body", detail.body);
    try put_text(ev, t, "author", detail.author);
    try put(ev, t, "labels", try string_array(ev, detail.labels));
    try put_text(ev, t, "url", detail.url);
    try put(ev, t, "is_pull_request", value.bool_value(detail.is_pull_request));
}

fn build_issue_result(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
    detail: forge.IssueDetail,
) LuaFailure!TableId {
    const out = try new_result_base(ev, action, repo);
    try build_issue_fields(ev, out, detail);
    const summary = try ev.arena.print(
        "Issue #{d} [{s}]: {s}",
        .{ detail.number, @tagName(detail.state), detail.title },
    );
    try put_text(ev, out, "text", summary);
    return out;
}

fn build_issue_list_result(
    ev: *Eval,
    repo: forge.RepoRef,
    items: []const forge.IssueDetail,
) LuaFailure!TableId {
    const out = try new_result_base(ev, .list_issues, repo);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    w.print("{s}/{s}: {d} issue(s)", .{ repo.owner, repo.name, items.len }) catch
        return error.OutOfMemory;
    for (items, 1..) |item, i| {
        const row = try new_table(ev);
        try build_issue_fields(ev, row, item);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\n#{d} [{s}] {s}", .{ item.number, @tagName(item.state), item.title }) catch
            return error.OutOfMemory;
    }
    try put(ev, out, "count", value.int_value(@intCast(items.len)));
    try put(ev, out, "items", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

fn build_search_result(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
    res: forge.SearchIssuesResult,
) LuaFailure!TableId {
    const out = try new_result_base(ev, action, repo);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    const label = if (action == .search_prs) "PR" else "issue";
    w.print(
        "{s}/{s}: {d} matching {s}(s) (total {d})",
        .{ repo.owner, repo.name, res.items.len, label, res.total_count },
    ) catch return error.OutOfMemory;
    for (res.items, 1..) |item, i| {
        const row = try new_table(ev);
        try build_issue_fields(ev, row, item);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\n#{d} [{s}] {s}", .{ item.number, @tagName(item.state), item.title }) catch
            return error.OutOfMemory;
    }
    try put(ev, out, "total_count", value.int_value(res.total_count));
    try put(ev, out, "incomplete_results", value.bool_value(res.incomplete_results));
    try put(ev, out, "count", value.int_value(@intCast(res.items.len)));
    try put(ev, out, "items", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

fn build_pr_fields(ev: *Eval, t: TableId, detail: forge.PrDetail) LuaFailure!void {
    try put(ev, t, "number", value.int_value(detail.number));
    try put_text(ev, t, "title", detail.title);
    try put_text(ev, t, "state", @tagName(detail.state));
    try put(ev, t, "draft", value.bool_value(detail.is_draft));
    try put_text(ev, t, "body", detail.body);
    try put_text(ev, t, "author", detail.author);
    try put_text(ev, t, "head", detail.head_ref);
    try put_text(ev, t, "base", detail.base_ref);
    try put_text(ev, t, "head_sha", detail.head_sha);
    try put(ev, t, "labels", try string_array(ev, detail.labels));
    try put_text(ev, t, "url", detail.url);
}

fn build_pr_result(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
    detail: forge.PrDetail,
) LuaFailure!TableId {
    const out = try new_result_base(ev, action, repo);
    try build_pr_fields(ev, out, detail);
    const summary = try ev.arena.print(
        "PR #{d} [{s}]: {s} ({s} -> {s})",
        .{ detail.number, @tagName(detail.state), detail.title, detail.head_ref, detail.base_ref },
    );
    try put_text(ev, out, "text", summary);
    return out;
}

fn build_pr_list_result(
    ev: *Eval,
    repo: forge.RepoRef,
    items: []const forge.PrDetail,
) LuaFailure!TableId {
    const out = try new_result_base(ev, .list_prs, repo);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    w.print("{s}/{s}: {d} PR(s)", .{ repo.owner, repo.name, items.len }) catch
        return error.OutOfMemory;
    for (items, 1..) |item, i| {
        const row = try new_table(ev);
        try build_pr_fields(ev, row, item);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\nPR #{d} [{s}] {s}", .{ item.number, @tagName(item.state), item.title }) catch
            return error.OutOfMemory;
    }
    try put(ev, out, "count", value.int_value(@intCast(items.len)));
    try put(ev, out, "items", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

fn build_merge_result(
    ev: *Eval,
    repo: forge.RepoRef,
    number: u32,
    res: forge.MergeResult,
) LuaFailure!TableId {
    const out = try new_result_base(ev, .merge_pr, repo);
    try put(ev, out, "number", value.int_value(number));
    try put(ev, out, "merged", value.bool_value(res.merged));
    try put_text(ev, out, "sha", res.sha);
    try put_text(ev, out, "message", res.message);
    const summary = try ev.arena.print(
        "PR #{d} merged={s}: {s}",
        .{ number, if (res.merged) "true" else "false", res.message },
    );
    try put_text(ev, out, "text", summary);
    return out;
}

fn build_pr_files_result(
    ev: *Eval,
    repo: forge.RepoRef,
    number: u32,
    files: []const forge.PrFile,
) LuaFailure!TableId {
    const out = try new_result_base(ev, .pr_files, repo);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    w.print("PR #{d}: {d} file(s)", .{ number, files.len }) catch return error.OutOfMemory;
    for (files, 1..) |f, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "filename", f.filename);
        try put_text(ev, row, "status", @tagName(f.status));
        try put(ev, row, "additions", value.int_value(f.additions));
        try put(ev, row, "deletions", value.int_value(f.deletions));
        try put(ev, row, "changes", value.int_value(f.changes));
        try put_text(ev, row, "patch", f.patch);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\n{s} ({s} +{d}/-{d})", .{
            f.filename, @tagName(f.status), f.additions, f.deletions,
        }) catch return error.OutOfMemory;
    }
    try put(ev, out, "number", value.int_value(number));
    try put(ev, out, "count", value.int_value(@intCast(files.len)));
    try put(ev, out, "files", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

fn build_checks_result(
    ev: *Eval,
    repo: forge.RepoRef,
    number_opt: ?u32,
    head_sha: []const u8,
    runs: []const forge.CheckRun,
) LuaFailure!TableId {
    const out = try new_result_base(ev, .pr_checks, repo);
    const rollup = forge.rollup_check_state(runs);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    w.print("Checks [{s}]: {d} run(s)", .{ @tagName(rollup), runs.len }) catch
        return error.OutOfMemory;
    for (runs, 1..) |run, i| {
        const row = try new_table(ev);
        try put_text(ev, row, "name", run.name);
        try put_text(ev, row, "status", @tagName(run.status));
        try put_text(ev, row, "conclusion", @tagName(run.conclusion));
        try put_text(ev, row, "state", @tagName(run.state()));
        try put_text(ev, row, "details_url", run.details_url);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\n- {s}: {s}", .{ run.name, @tagName(run.state()) }) catch
            return error.OutOfMemory;
    }
    if (number_opt) |n| try put(ev, out, "number", value.int_value(n));
    try put_text(ev, out, "ref", head_sha);
    try put_text(ev, out, "state", @tagName(rollup));
    try put(ev, out, "count", value.int_value(@intCast(runs.len)));
    try put(ev, out, "checks", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

fn build_comment_fields(ev: *Eval, t: TableId, c: forge.Comment) LuaFailure!void {
    try put(ev, t, "id", value.int_value(@intCast(c.id)));
    try put_text(ev, t, "author", c.author);
    try put_text(ev, t, "body", c.body);
    try put_text(ev, t, "url", c.url);
    try put_text(ev, t, "created_at", c.created_at);
}

fn build_comment_result(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
    c: forge.Comment,
) LuaFailure!TableId {
    const out = try new_result_base(ev, action, repo);
    try build_comment_fields(ev, out, c);
    const summary = try ev.arena.print("Comment #{d} by {s}", .{ c.id, c.author });
    try put_text(ev, out, "text", summary);
    return out;
}

fn build_comments_result(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
    number: u32,
    comments: []const forge.Comment,
) LuaFailure!TableId {
    const out = try new_result_base(ev, action, repo);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    w.print("#{d}: {d} comment(s)", .{ number, comments.len }) catch return error.OutOfMemory;
    for (comments, 1..) |c, i| {
        const row = try new_table(ev);
        try build_comment_fields(ev, row, c);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\n#{d} @{s}: {s}", .{ c.id, c.author, c.body }) catch return error.OutOfMemory;
    }
    try put(ev, out, "number", value.int_value(number));
    try put(ev, out, "count", value.int_value(@intCast(comments.len)));
    try put(ev, out, "comments", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

fn build_review_comment_fields(ev: *Eval, t: TableId, c: forge.ReviewComment) LuaFailure!void {
    try put(ev, t, "id", value.int_value(@intCast(c.id)));
    if (c.in_reply_to_id) |parent_id| {
        try put(ev, t, "in_reply_to_id", value.int_value(@intCast(parent_id)));
    }
    try put_text(ev, t, "author", c.author);
    try put_text(ev, t, "path", c.path);
    try put(ev, t, "line", value.int_value(c.line));
    try put_text(ev, t, "body", c.body);
    try put(ev, t, "resolved", value.bool_value(c.is_resolved));
}

fn build_review_comment_result(
    ev: *Eval,
    action: forge.ForgeAction,
    repo: forge.RepoRef,
    c: forge.ReviewComment,
) LuaFailure!TableId {
    const out = try new_result_base(ev, action, repo);
    try build_review_comment_fields(ev, out, c);
    const summary = try ev.arena.print(
        "Review comment #{d} on {s}:{d}",
        .{ c.id, c.path, c.line },
    );
    try put_text(ev, out, "text", summary);
    return out;
}

fn build_review_comments_result(
    ev: *Eval,
    repo: forge.RepoRef,
    number: u32,
    comments: []const forge.ReviewComment,
) LuaFailure!TableId {
    const out = try new_result_base(ev, .pr_review_comments, repo);
    const arr = try new_list(ev);
    var text_buf: Io.Writer.Allocating = .init(ev.arena);
    const w = &text_buf.writer;
    w.print("PR #{d}: {d} review comment(s)", .{ number, comments.len }) catch
        return error.OutOfMemory;
    for (comments, 1..) |c, i| {
        const row = try new_table(ev);
        try build_review_comment_fields(ev, row, c);
        try set_at(ev, arr, @intCast(i), value.table_value(row));
        w.print("\n#{d} {s}:{d} @{s}: {s}", .{
            c.id, c.path, c.line, c.author, c.body,
        }) catch return error.OutOfMemory;
    }
    try put(ev, out, "number", value.int_value(number));
    try put(ev, out, "count", value.int_value(@intCast(comments.len)));
    try put(ev, out, "comments", value.table_value(arr));
    try put_text(ev, out, "text", text_buf.written());
    return out;
}

const RawReviewResponse = struct {
    id: u64 = 0,
    state: []const u8 = "",
    body: ?[]const u8 = null,
    html_url: []const u8 = "",
};

fn build_review_result(
    ev: *Eval,
    repo: forge.RepoRef,
    number: u32,
    decision: forge.ReviewDecision,
    resp_body: []const u8,
) LuaFailure!TableId {
    const raw = std.json.parseFromSliceLeaky(RawReviewResponse, ev.arena, resp_body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch RawReviewResponse{};
    const out = try new_result_base(ev, .review_pr, repo);
    try put(ev, out, "number", value.int_value(number));
    try put(ev, out, "id", value.int_value(@intCast(raw.id)));
    const state_text = if (raw.state.len > 0) raw.state else @tagName(decision);
    try put_text(ev, out, "state", state_text);
    try put_text(ev, out, "body", raw.body orelse "");
    try put_text(ev, out, "url", raw.html_url);
    const summary = try ev.arena.print("PR #{d} review submitted ({s})", .{ number, state_text });
    try put_text(ev, out, "text", summary);
    return out;
}

// ---------------------------------------------------------------------------
// Small Lua value helpers
// ---------------------------------------------------------------------------

fn decode_or_fail(
    comptime T: type,
    ev: *Eval,
    cmd: []const u8,
    result: forge.DecodeError!T,
) LuaFailure!T {
    return result catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(ev, try ev.arena.print(
            "Error: {s}: failed to decode GitHub JSON response ({s}).\n" ++
                "Next step: retry or inspect the item directly on GitHub.",
            .{ cmd, @errorName(err) },
        )),
    };
}

fn get_field(ev: *Eval, tbl: TableId, key: []const u8) Value {
    return value.raw_get_str(&ev.o, tbl, key);
}

fn put(ev: *Eval, tbl: TableId, key: []const u8, v: Value) LuaFailure!void {
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, v);
}

fn put_text(ev: *Eval, tbl: TableId, key: []const u8, text: []const u8) LuaFailure!void {
    const v = try value.str_copy(&ev.o, ev.arena, text);
    try value.raw_set_str(&ev.o, ev.arena, tbl, key, v);
}

fn at(ev: *Eval, tbl: TableId, index: i64) Value {
    return value.raw_get(&ev.o, tbl, value.int_value(index));
}

fn set_at(ev: *Eval, tbl: TableId, index: i64, v: Value) LuaFailure!void {
    try value.raw_set(&ev.o, ev.arena, tbl, value.int_value(index), v);
}

fn new_table(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .none);
}

fn new_list(ev: *Eval) LuaFailure!TableId {
    return value.new_table(&ev.o, ev.arena, 0, .array);
}

fn string_array(ev: *Eval, items: []const []const u8) LuaFailure!Value {
    const arr = try new_list(ev);
    for (items, 1..) |s, i| {
        const v = try value.str_copy(&ev.o, ev.arena, s);
        try set_at(ev, arr, @intCast(i), v);
    }
    return value.table_value(arr);
}

fn text_result(ev: *Eval, t: TableId) Value {
    ev.o.tables.items(.meta)[@backingInt(t)] = .text;
    ev.o.tables.items(.mt)[@backingInt(t)] = ev.string_mt;
    return value.table_value(t);
}

fn fail(ev: *Eval, msg: []const u8) LuaFailure {
    return eval.throw_at_caller(ev, msg);
}

// ---------------------------------------------------------------------------
// Offline Lua VM unit tests
// ---------------------------------------------------------------------------

const testing = std.testing;
const engine = @import("../lua/engine.zig");
const lua_host = @import("../lua/host.zig");

const MockRoute = struct {
    method: forge.HttpMethod,
    url_suffix: []const u8,
    response: forge.HttpResponse,
};

const MockFetcher = struct {
    routes: []const MockRoute,
    calls: u32 = 0,
    last_url: []const u8 = "",
    last_body: []const u8 = "",

    fn fetcher(self: *MockFetcher) forge.HttpFetcher {
        return .{ .context = self, .send_fn = send };
    }

    fn send(
        context: *anyopaque,
        arena: Allocator,
        request: forge.HttpRequest,
        _: ?*const forge.Token,
    ) Allocator.Error!forge.HttpResponse {
        const self: *MockFetcher = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.last_url = try arena.dupe(u8, request.url);
        self.last_body = if (request.body) |b| try arena.dupe(u8, b) else "";
        for (self.routes) |route| {
            if (route.method == request.method and
                std.mem.endsWith(u8, request.url, route.url_suffix))
            {
                return route.response;
            }
        }
        return .{ .status = 404, .body = "{\"message\":\"Not Found\"}" };
    }
};

const TestRun = struct {
    allocator: Allocator,
    forge_host: ForgeHost,
    result_buf: std.ArrayList(u8) = .empty,
    err_buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestRun) void {
        self.result_buf.deinit(self.allocator);
        self.err_buf.deinit(self.allocator);
    }

    fn luaHost(self: *TestRun) lua_host.Host {
        return .{
            .ctx = self,
            .vtable = &.{
                .out = out_fn,
                .stop = stop_fn,
            },
        };
    }

    fn out_fn(ctx: *anyopaque, kind: lua_host.Kind, text: []const u8) Io.Writer.Error!void {
        const self: *TestRun = @ptrCast(@alignCast(ctx));
        const buf = switch (kind) {
            .err => &self.err_buf,
            .text, .console, .result => &self.result_buf,
        };
        buf.appendSlice(self.allocator, text) catch return error.WriteFailed;
    }

    fn stop_fn(_: *anyopaque) bool {
        return false;
    }

    fn setup_fn(ev: *Eval) LuaFailure!void {
        const host: *ForgeHost = @ptrCast(@alignCast(ev.lib_ctx.?));
        try mount_forge_globals(ev, host, ev.globals);
    }

    fn exec(self: *TestRun, source: []const u8) !engine.End {
        self.result_buf.clearRetainingCapacity();
        self.err_buf.clearRetainingCapacity();
        return engine.run(self.allocator, self.luaHost(), source, .{
            .setup = setup_fn,
            .lib_ctx = &self.forge_host,
        });
    }
};

fn deny_all_writes(_: *anyopaque, _: forge.ForgeAction) bool {
    return false;
}

const PR_88_JSON =
    "{\"number\":88,\"title\":\"Fix scroll jitter\",\"state\":\"open\",\"draft\":false," ++
    "\"body\":\"Clamp scroll offset\",\"user\":{\"login\":\"alice\"}," ++
    "\"head\":{\"ref\":\"fix/scroll\",\"sha\":\"0123456789abcdef0123456789abcdef01234567\"}," ++
    "\"base\":{\"ref\":\"main\"},\"labels\":[{\"name\":\"bug\"}]," ++
    "\"html_url\":\"https://github.com/acme/widget/pull/88\"}";

const PR_88_CLOSED_JSON =
    "{\"number\":88,\"title\":\"Fix scroll jitter\",\"state\":\"closed\",\"draft\":false," ++
    "\"body\":\"Clamp scroll offset\",\"user\":{\"login\":\"alice\"}," ++
    "\"head\":{\"ref\":\"fix/scroll\",\"sha\":\"0123456789abcdef0123456789abcdef01234567\"}," ++
    "\"base\":{\"ref\":\"main\"},\"labels\":[]," ++
    "\"html_url\":\"https://github.com/acme/widget/pull/88\"}";

const ISSUE_42_JSON =
    "{\"number\":42,\"title\":\"Crash on empty input\",\"state\":\"open\"," ++
    "\"body\":\"Steps to reproduce\",\"user\":{\"login\":\"bob\"}," ++
    "\"labels\":[{\"name\":\"bug\"}]," ++
    "\"html_url\":\"https://github.com/acme/widget/issues/42\"}";

const ISSUE_42_CLOSED_JSON =
    "{\"number\":42,\"title\":\"Crash on empty input\",\"state\":\"closed\"," ++
    "\"body\":\"Steps to reproduce\",\"user\":{\"login\":\"bob\"}," ++
    "\"labels\":[],\"html_url\":\"https://github.com/acme/widget/issues/42\"}";

const COMMENT_JSON =
    "{\"id\":301,\"user\":{\"login\":\"alice\"},\"body\":\"Checked and verified\"," ++
    "\"html_url\":\"https://github.com/acme/widget/issues/42#issuecomment-301\"," ++
    "\"created_at\":\"2026-12-01T10:00:00Z\"}";

const REVIEW_COMMENT_JSON =
    "{\"id\":501,\"in_reply_to_id\":500,\"user\":{\"login\":\"bob\"}," ++
    "\"path\":\"src/main.zig\",\"line\":10,\"body\":\"Please guard null\"}";

test "forge helpers: pr callable and all sub-verbs execute end to end" {
    var mock: MockFetcher = .{
        .routes = &.{
            .{ .method = .GET, .url_suffix = "/repos/acme/widget/pulls/88", .response = .{
                .status = 200,
                .body = PR_88_JSON,
            } },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/pulls?state=open&per_page=30",
                .response = .{ .status = 200, .body = "[" ++ PR_88_JSON ++ "]" },
            },
            .{
                .method = .GET,
                .url_suffix = "/search/issues?q=repo:acme/widget+is:pr+scroll&per_page=30",
                .response = .{
                    .status = 200,
                    .body = "{\"total_count\":1,\"incomplete_results\":false,\"items\":[" ++
                        "{\"number\":88,\"title\":\"Fix scroll jitter\",\"state\":\"open\"," ++
                        "\"body\":\"\",\"user\":{\"login\":\"alice\"},\"labels\":[]," ++
                        "\"html_url\":\"https://github.com/acme/widget/pull/88\"," ++
                        "\"pull_request\":{}}]}",
                },
            },
            .{ .method = .POST, .url_suffix = "/repos/acme/widget/pulls", .response = .{
                .status = 201,
                .body = PR_88_JSON,
            } },
            .{ .method = .PATCH, .url_suffix = "/repos/acme/widget/pulls/88", .response = .{
                .status = 200,
                .body = PR_88_CLOSED_JSON,
            } },
            .{ .method = .PUT, .url_suffix = "/repos/acme/widget/pulls/88/merge", .response = .{
                .status = 200,
                .body = "{\"sha\":\"abcdef0123456789abcdef0123456789abcdef01\"," ++
                    "\"merged\":true,\"message\":\"Pull Request successfully merged\"}",
            } },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/pulls/88/files?per_page=30",
                .response = .{
                    .status = 200,
                    .body = "[{\"filename\":\"src/scroll.zig\",\"status\":\"modified\"," ++
                        "\"additions\":5,\"deletions\":2,\"changes\":7," ++
                        "\"patch\":\"@@ -1 +1 @@\"}]",
                },
            },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/commits/" ++
                    "0123456789abcdef0123456789abcdef01234567/check-runs?per_page=30",
                .response = .{
                    .status = 200,
                    .body = "{\"check_runs\":[{\"name\":\"ci-unit\",\"status\":\"completed\"," ++
                        "\"conclusion\":\"success\"," ++
                        "\"details_url\":\"https://github.com/acme/widget/runs/1\"}]}",
                },
            },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/issues/88/comments?per_page=30",
                .response = .{ .status = 200, .body = "[" ++ COMMENT_JSON ++ "]" },
            },
            .{
                .method = .POST,
                .url_suffix = "/repos/acme/widget/issues/88/comments",
                .response = .{ .status = 201, .body = COMMENT_JSON },
            },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/pulls/88/comments?per_page=30",
                .response = .{ .status = 200, .body = "[" ++ REVIEW_COMMENT_JSON ++ "]" },
            },
            .{
                .method = .POST,
                .url_suffix = "/repos/acme/widget/pulls/88/comments/501/replies",
                .response = .{ .status = 201, .body = REVIEW_COMMENT_JSON },
            },
            .{
                .method = .PATCH,
                .url_suffix = "/repos/acme/widget/pulls/comments/501",
                .response = .{ .status = 200, .body = REVIEW_COMMENT_JSON },
            },
            .{
                .method = .PATCH,
                .url_suffix = "/repos/acme/widget/issues/comments/301",
                .response = .{ .status = 200, .body = COMMENT_JSON },
            },
            .{
                .method = .POST,
                .url_suffix = "/repos/acme/widget/pulls/88/reviews",
                .response = .{
                    .status = 200,
                    .body = "{\"id\":901,\"state\":\"COMMENTED\",\"body\":\"nit\"," ++
                        "\"html_url\":\"https://github.com/acme/widget/pull/88#review-901\"}",
                },
            },
        },
    };
    var dummy: u8 = 0;
    var run: TestRun = .{
        .allocator = testing.allocator,
        .forge_host = .{
            .allocator = testing.allocator,
            .fetcher = mock.fetcher(),
            .repo_override = .{ .owner = "acme", .name = "widget" },
            .ctx = &dummy,
        },
    };
    defer run.deinit();

    const script =
        \\local p = pr{number=88}
        \\assert(p.ok and p.number == 88 and p.title == "Fix scroll jitter")
        \\local p2 = pr{pr=88}
        \\assert(p2.number == 88)
        \\local lst = pr.list{}
        \\assert(lst.ok and lst.count == 1 and lst.items[1].number == 88)
        \\local lst2 = pr{}
        \\assert(lst2.count == 1)
        \\local sr = pr.search{query="scroll"}
        \\assert(sr.ok and sr.total_count == 1 and sr.items[1].number == 88)
        \\local sr2 = pr{query="scroll"}
        \\assert(sr2.total_count == 1)
        \\local cr = pr.create{title="Fix scroll jitter", head="fix/scroll", base="main"}
        \\assert(cr.ok and cr.number == 88)
        \\local ed = pr.edit{number=88, title="Updated"}
        \\assert(ed.ok and ed.number == 88)
        \\local cl = pr.close{number=88}
        \\assert(cl.ok and cl.state == "closed")
        \\local ro = pr.reopen{number=88}
        \\assert(ro.ok)
        \\local mg = pr.merge{number=88, method="squash"}
        \\assert(mg.ok and mg.merged and mg.sha ~= "")
        \\local df = pr.diff{number=88}
        \\assert(df.ok and df.number == 88)
        \\local fl = pr.files{number=88}
        \\assert(fl.ok and fl.count == 1 and fl.files[1].filename == "src/scroll.zig")
        \\local ch = pr.checks{number=88}
        \\assert(ch.ok and ch.state == "passing" and ch.checks[1].name == "ci-unit")
        \\local cm = pr.comments{number=88}
        \\assert(cm.ok and cm.count == 1 and cm.comments[1].id == 301)
        \\local cp = pr.comment{number=88, body="LGTM"}
        \\assert(cp.ok and cp.id == 301)
        \\local rc = pr.review_comments{number=88}
        \\assert(rc.ok and rc.count == 1 and rc.comments[1].id == 501)
        \\local rp = pr.reply{number=88, comment_id=501, body="Fixed"}
        \\assert(rp.ok and rp.id == 501)
        \\local ec1 = pr.edit_comment{comment_id=501, body="Edited review", review=true}
        \\assert(ec1.ok and ec1.id == 501)
        \\local ec2 = pr.edit_comment{comment_id=301, body="Edited issue comment"}
        \\assert(ec2.ok and ec2.id == 301)
        \\local rv = pr.review{
        \\  number=88,
        \\  event="comment",
        \\  comments={{path="a.zig", line=10, body="nit"}}
        \\}
        \\assert(rv.ok and rv.id == 901 and rv.state == "COMMENTED")
        \\return "all-pr-ok"
    ;
    const end = try run.exec(script);
    try testing.expectEqualStrings("", run.err_buf.items);
    try testing.expectEqual(engine.End.done, end);
    try testing.expectEqualStrings("all-pr-ok", run.result_buf.items);
}

test "forge helpers: issue callable and all sub-verbs execute end to end" {
    var mock: MockFetcher = .{
        .routes = &.{
            .{ .method = .GET, .url_suffix = "/repos/octocat/demo/issues/42", .response = .{
                .status = 200,
                .body = ISSUE_42_JSON,
            } },
            .{
                .method = .GET,
                .url_suffix = "/repos/octocat/demo/issues?state=open&per_page=30",
                .response = .{ .status = 200, .body = "[" ++ ISSUE_42_JSON ++ "]" },
            },
            .{
                .method = .GET,
                .url_suffix = "/search/issues?q=repo:octocat/demo+is:issue+crash&per_page=30",
                .response = .{
                    .status = 200,
                    .body = "{\"total_count\":1,\"incomplete_results\":false,\"items\":[" ++
                        ISSUE_42_JSON ++ "]}",
                },
            },
            .{ .method = .POST, .url_suffix = "/repos/octocat/demo/issues", .response = .{
                .status = 201,
                .body = ISSUE_42_JSON,
            } },
            .{ .method = .PATCH, .url_suffix = "/repos/octocat/demo/issues/42", .response = .{
                .status = 200,
                .body = ISSUE_42_CLOSED_JSON,
            } },
            .{
                .method = .GET,
                .url_suffix = "/repos/octocat/demo/issues/42/comments?per_page=30",
                .response = .{ .status = 200, .body = "[" ++ COMMENT_JSON ++ "]" },
            },
            .{
                .method = .POST,
                .url_suffix = "/repos/octocat/demo/issues/42/comments",
                .response = .{ .status = 201, .body = COMMENT_JSON },
            },
            .{
                .method = .PATCH,
                .url_suffix = "/repos/octocat/demo/issues/comments/301",
                .response = .{ .status = 200, .body = COMMENT_JSON },
            },
        },
    };
    var dummy: u8 = 0;
    var run: TestRun = .{
        .allocator = testing.allocator,
        .forge_host = .{
            .allocator = testing.allocator,
            .fetcher = mock.fetcher(),
            .repo_override = .{ .owner = "acme", .name = "widget" },
            .ctx = &dummy,
        },
    };
    defer run.deinit();

    const script =
        \\local i = issue{number=42, repo="octocat/demo"}
        \\assert(i.ok and i.number == 42 and i.title == "Crash on empty input")
        \\local lst = issue.list{repo="octocat/demo"}
        \\assert(lst.ok and lst.count == 1 and lst.items[1].number == 42)
        \\local sr = issue.search{query="crash", repo="octocat/demo"}
        \\assert(sr.ok and sr.total_count == 1 and sr.items[1].number == 42)
        \\local cr = issue.create{
        \\  title="Crash on empty input",
        \\  body="Details",
        \\  labels={"bug"},
        \\  assignees={"bob"},
        \\  repo="octocat/demo"
        \\}
        \\assert(cr.ok and cr.number == 42)
        \\local ed = issue.edit{number=42, title="Updated", repo="octocat/demo"}
        \\assert(ed.ok and ed.number == 42)
        \\local cl = issue.close{number=42, state_reason="completed", repo="octocat/demo"}
        \\assert(cl.ok and cl.state == "closed")
        \\local ro = issue.reopen{number=42, repo="octocat/demo"}
        \\assert(ro.ok)
        \\local cm = issue.comments{number=42, repo="octocat/demo"}
        \\assert(cm.ok and cm.count == 1 and cm.comments[1].id == 301)
        \\local cp = issue.comment{number=42, body="Investigating", repo="octocat/demo"}
        \\assert(cp.ok and cp.id == 301)
        \\local ec = issue.edit_comment{comment_id=301, body="Fixed", repo="octocat/demo"}
        \\assert(ec.ok and ec.id == 301)
        \\return "all-issue-ok"
    ;
    const end = try run.exec(script);
    try testing.expectEqualStrings("", run.err_buf.items);
    try testing.expectEqual(engine.End.done, end);
    try testing.expectEqualStrings("all-issue-ok", run.result_buf.items);
}

test "forge helpers: allow_write denial, unknown field, and bad enum fail cleanly" {
    var mock: MockFetcher = .{
        .routes = &.{
            .{ .method = .GET, .url_suffix = "/repos/acme/widget/issues/42", .response = .{
                .status = 200,
                .body = ISSUE_42_JSON,
            } },
        },
    };
    var dummy: u8 = 0;
    var run: TestRun = .{
        .allocator = testing.allocator,
        .forge_host = .{
            .allocator = testing.allocator,
            .fetcher = mock.fetcher(),
            .repo_override = .{ .owner = "acme", .name = "widget" },
            .allow_write = deny_all_writes,
            .ctx = &dummy,
        },
    };
    defer run.deinit();

    // 1. Read still succeeds under deny_all_writes.
    const r1 = try run.exec("local i = issue{number=42}; assert(i.ok); return i.title");
    try testing.expectEqual(engine.End.done, r1);
    try testing.expectEqualStrings("Crash on empty input", run.result_buf.items);
    try testing.expectEqual(@as(u32, 1), mock.calls);

    // 2. Write action is denied BEFORE any HTTP call.
    const r2 = try run.exec("issue.comment{number=42, body='hi'}");
    try testing.expectEqual(engine.End.failed, r2);
    try testing.expect(std.mem.find(u8, run.err_buf.items, "not permitted by policy") != null);
    try testing.expect(std.mem.find(u8, run.err_buf.items, "Next step:") != null);
    try testing.expectEqual(@as(u32, 1), mock.calls);

    // 3. Unknown field is rejected with actionable error.
    const r3 = try run.exec("pr.list{bogus=true}");
    try testing.expectEqual(engine.End.failed, r3);
    try testing.expect(std.mem.find(u8, run.err_buf.items, "unknown field \"bogus\"") != null);
    try testing.expect(std.mem.find(u8, run.err_buf.items, "Next step:") != null);
    try testing.expectEqual(@as(u32, 1), mock.calls);

    // 4. Invalid enum is rejected cleanly.
    const r4 = try run.exec("pr.merge{number=88, method='yolo'}");
    try testing.expectEqual(engine.End.failed, r4);
    try testing.expect(std.mem.find(u8, run.err_buf.items, "invalid method \"yolo\"") != null);
    try testing.expectEqual(@as(u32, 1), mock.calls);
}

test "forge helpers: pr and issue aliases work across all item-targeted verbs" {
    var mock: MockFetcher = .{
        .routes = &.{
            .{ .method = .GET, .url_suffix = "/repos/acme/widget/pulls/88", .response = .{
                .status = 200,
                .body = PR_88_JSON,
            } },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/pulls/88/files?per_page=30",
                .response = .{ .status = 200, .body = "[]" },
            },
            .{
                .method = .GET,
                .url_suffix = "/repos/acme/widget/commits/" ++
                    "0123456789abcdef0123456789abcdef01234567/check-runs?per_page=30",
                .response = .{ .status = 200, .body = "{\"total_count\":0,\"check_runs\":[]}" },
            },
            .{
                .method = .POST,
                .url_suffix = "/repos/acme/widget/issues/88/comments",
                .response = .{ .status = 201, .body = COMMENT_JSON },
            },
            .{
                .method = .POST,
                .url_suffix = "/repos/acme/widget/issues/42/comments",
                .response = .{ .status = 201, .body = COMMENT_JSON },
            },
            .{ .method = .PATCH, .url_suffix = "/repos/acme/widget/issues/42", .response = .{
                .status = 200,
                .body = ISSUE_42_JSON,
            } },
        },
    };
    var dummy: u8 = 0;
    var run: TestRun = .{
        .allocator = testing.allocator,
        .forge_host = .{
            .allocator = testing.allocator,
            .fetcher = mock.fetcher(),
            .repo_override = .{ .owner = "acme", .name = "widget" },
            .ctx = &dummy,
        },
    };
    defer run.deinit();

    const script =
        \\local f = pr.files{pr=88}
        \\assert(f.ok)
        \\local ck = pr.checks{pr=88}
        \\assert(ck.ok)
        \\local pc = pr.comment{pr=88, body="looks good"}
        \\assert(pc.ok)
        \\local ic = issue.comment{issue=42, body="on it"}
        \\assert(ic.ok)
        \\local cl = issue.close{issue=42}
        \\assert(cl.ok)
        \\return "aliases-ok"
    ;
    const end = try run.exec(script);
    try testing.expectEqual(engine.End.done, end);
    try testing.expectEqualStrings("aliases-ok", run.result_buf.items);
}
