//! A subagent run: its durable row, the closed sets it uses, and the one place where they turn
//! into text and back. The scheduler is the only writer of a run.
//!
//! Every closed set here is an enum. Text enters through `Run.decode` (the `data` column of
//! the `run` row, JSON with the tag names) or `parse` (a request field); an unknown name is an
//! error at that edge, never a stored string. Text leaves through `@tagName`.

const std = @import("std");
const assert = std.debug.assert;
const provider_types = @import("../providers/types.zig");
const policy_layers = @import("../policy/layers.zig");
const Mode = policy_layers.Mode;
const prompt = @import("../agent/prompt.zig");
const focus_module = @import("../agent/focus.zig");
const description = @import("../codemode/description.zig");
const Status = @import("status.zig");

pub const State = enum {
    /// Waits for a slot.
    queued,
    running,
    /// Its turn ended in a wait: no process; the scheduler wakes it when the wait ends.
    sleeping,
    /// The agent ended its turn: the answer is kept.
    done,
    /// The agent refused the prompt or could not start.
    failed,
    /// A request or a link ended it.
    cancelled,
    /// The agent went away before it ended its turn.
    died,

    pub fn terminal(state: State) bool {
        return switch (state) {
            .done, .failed, .cancelled, .died => true,
            .queued, .running, .sleeping => false,
        };
    }

    pub fn live(state: State) bool {
        return !state.terminal();
    }
};

/// Why the last turn of a run ended.
pub const EndCause = enum {
    none,
    done,
    /// The provider's login is missing or expired.
    login,
    /// The connection to the provider dropped or timed out.
    connection,
    /// The provider is overloaded or limits the rate.
    overload,
    context_limit,
    /// The agent could not start: its binary, its worktree.
    start,
    tool,
    /// The agent process went away.
    crash,
    cancelled,
    /// The host that ran it stopped.
    host_restart,
    provider,
    /// A usage limit of the provider's plan or account: not resumed before it resets.
    quota,
    other,
    /// A limit plugin stopped it (state `cancelled`, the plugin's reason in `error`).
    limit,
    /// The turn reached its step limit (`agent.STEPS_MAX`).
    step_limit,
    /// The turn ended without `done{}` after one host nudge.
    no_report,
};

pub const END_CAUSE_COUNT = @typeInfo(EndCause).@"enum".field_names.len;

/// Automatic retries spent per end cause. In the row it is an object keyed by the cause name
/// (`{"none":0,"done":0,...}`): the app reads the row and decodes that form. A string of
/// counts (rows written before) still decodes. An unknown cause key (a row of a newer build) is
/// ignored.
pub const Retries = struct {
    counts: [END_CAUSE_COUNT]u8 = @splat(0),

    pub fn jsonStringify(retries: Retries, writer: anytype) !void {
        try writer.beginObject();
        for (std.enums.values(EndCause)) |cause| {
            try writer.objectField(@tagName(cause));
            try writer.write(retries.counts[@backingInt(cause)]);
        }
        try writer.endObject();
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Retries {
        var retries: Retries = .{};
        switch (try std.json.innerParse(std.json.Value, arena, source, options)) {
            .object => |object| {
                var entries = object.iterator();
                while (entries.next()) |entry| {
                    const cause = std.meta.stringToEnum(EndCause, entry.key_ptr.*) orelse continue;
                    const count = switch (entry.value_ptr.*) {
                        .integer => |n| std.math.cast(u8, n) orelse return error.Overflow,
                        else => return error.UnexpectedToken,
                    };
                    retries.counts[@backingInt(cause)] = count;
                }
            },
            .string => |counts| {
                if (counts.len > END_CAUSE_COUNT) return error.LengthMismatch;
                @memcpy(retries.counts[0..counts.len], counts);
            },
            else => return error.UnexpectedToken,
        }
        return retries;
    }
};

/// The end cause of a provider failure that reached the host (the provider client retried
/// it first). A usage limit is the provider's own refusal: it ends the call with `quota` and
/// its message, which the end notice and the run row carry to clients; the host does not
/// retry it. Quota percentages never stop a run: only this refusal does.
pub fn cause_of_failure(failure: provider_types.Failure) EndCause {
    return switch (failure.class) {
        .quota => .quota,
        .auth => .login,
        .transient, .permanent => {
            // A typed permanent 429 is not overload, regardless of the displayed text.
            if (failure.class == .permanent and failure.status == 429) return .provider;
            const fallback: EndCause = switch (failure.status) {
                429, 529 => .overload,
                502, 503, 504 => .connection,
                else => .provider,
            };
            // Neither class tells us which transient cause or which permanent cause it is.
            return cause_of_text(failure.message, fallback);
        },
    };
}

/// The keys of `cause_of_text`, in match order: the first class with a key in the text wins.
const CAUSE_KEYS = [_]struct { cause: EndCause, keys: []const []const u8 }{
    .{ .cause = .quota, .keys = &.{
        "[quota:",
        "usage limit",
        "usage_limit",
        "insufficient_quota",
        "quota",
        "credit balance",
    } },
    .{ .cause = .login, .keys = &.{
        "credential",
        "access token",
        "sign in",
        "log in",
        "login",
        "oauth",
        "unauthorized",
        "authentication",
        "401",
        "credentials",
        "api key",
    } },
    .{ .cause = .context_limit, .keys = &.{
        "prompt is too long",
        "context window",
        "context length",
        "context_length",
        "maximum context",
        "too many tokens",
        "exceeds the context",
    } },
    .{ .cause = .overload, .keys = &.{
        "overloaded",
        "rate limit",
        "rate_limit",
        "too many requests",
        "429",
        "529",
        "capacity",
    } },
    .{ .cause = .connection, .keys = &.{
        "connection",
        "network",
        "timed out",
        "timeout",
        "econnreset",
        "econnrefused",
        "socket",
        "fetch failed",
        "unreachable",
        "dns",
        "502",
        "503",
        "504",
        "stream ended",
        "unexpected eof",
    } },
    .{
        .cause = .tool,
        .keys = &.{ "tool_use", "tool use", "tool call", "tool result", "tool_result" },
    },
};

/// The cause of a failed turn from the provider's or the agent's error text, without case:
/// quota, login, context_limit, overload, connection, tool, in this order; `fallback` when
/// no key matches.
pub fn cause_of_text(text: []const u8, fallback: EndCause) EndCause {
    // A runner without provider_end carries only the formatted refusal.
    if (std.mem.eql(u8, text, "HTTP 429: " ++ provider_types.MODEL_CREDITS_REQUIRED)) {
        return .provider;
    }
    for (CAUSE_KEYS) |class| {
        for (class.keys) |key| {
            if (std.ascii.findIgnoreCase(text, key) != null) return class.cause;
        }
    }
    return fallback;
}

/// The words of a failed safety check in a runner's stderr, without case: a Zig panic, or the
/// assert of a C library that the runner links.
const PANIC_KEYS = [_][]const u8{ "panic: ", "reached unreachable code", "assertion failed" };

/// True when `text` has the words of a failed safety check in the runner.
pub fn is_panic(text: []const u8) bool {
    for (PANIC_KEYS) |key| {
        if (std.ascii.findIgnoreCase(text, key) != null) return true;
    }
    return false;
}

/// The cause of a runner that went away: the text match with fallback `crash`; a match of
/// `other`, `tool` or `context_limit` is a death too, not a refused request.
pub fn cause_of_death(why: []const u8) EndCause {
    if (std.mem.eql(u8, why, HOST_GONE)) return .host_restart;
    // The words of a panic can hold the key of a provider cause ("reached unreachable code"
    // has "unreachable"): a resume would start the same panic again.
    if (is_panic(why)) return .crash;
    return switch (cause_of_text(why, .crash)) {
        .other, .tool, .context_limit => .crash,
        else => |cause| cause,
    };
}

test "subagents run: a transfer failure's cause comes from its words, else provider" {
    const Case = struct { message: []const u8, cause: EndCause };
    const cases = [_]Case{
        .{ .message = "curl: (7) Failed to connect to 127.0.0.1:9 after 0 ms: Could not " ++
            "connect to server [transient: gave up after 4 retries]", .cause = .provider },
        .{ .message = "curl: (6) Could not resolve host: api.example", .cause = .provider },
        .{
            .message = "curl: (28) Connection timed out after 20001 milliseconds",
            .cause = .connection,
        },
        .{ .message = "curl: (56) Recv failure: Connection reset by peer", .cause = .connection },
        .{ .message = "curl: (52) Empty reply from server", .cause = .provider },
        .{ .message = "curl: (28) no answer in 90000 ms", .cause = .provider },
        .{
            .message = "curl: (56) OpenSSL SSL_read: OpenSSL/4.1.0: error:0A000126:SSL " ++
                "routines::unexpected eof while reading, errno 0",
            .cause = .connection,
        },
        .{
            .message = "curl: (28) Operation timed out after 900001 milliseconds with 0 bytes " ++
                "received",
            .cause = .connection,
        },
    };
    for (cases) |case| try std.testing.expectEqual(case.cause, cause_of_failure(.{
        .class = .transient,
        .message = case.message,
    }));
}

test "subagents run: end causes from a text follow the match order; a death keeps crash" {
    try std.testing.expectEqual(
        EndCause.quota,
        cause_of_text("You have hit your USAGE LIMIT", .provider),
    );
    try std.testing.expectEqual(
        EndCause.login,
        cause_of_text("OAuth token has expired", .provider),
    );
    try std.testing.expectEqual(
        EndCause.context_limit,
        cause_of_text("prompt is too long: 210000 tokens", .provider),
    );
    try std.testing.expectEqual(
        EndCause.overload,
        cause_of_text("HTTP 529: Overloaded", .provider),
    );
    try std.testing.expectEqual(
        EndCause.connection,
        cause_of_text("ECONNRESET while streaming", .provider),
    );
    try std.testing.expectEqual(
        EndCause.tool,
        cause_of_text("a tool_result block is missing", .provider),
    );
    try std.testing.expectEqual(
        EndCause.provider,
        cause_of_text("HTTP 400: bad request", .provider),
    );
    // First match wins: quota before overload ("429").
    try std.testing.expectEqual(
        EndCause.quota,
        cause_of_text("HTTP 429: quota exceeded", .provider),
    );
    // First match wins: login before connection ("401" and "timeout").
    try std.testing.expectEqual(EndCause.login, cause_of_text("401 after a timeout", .provider));
    try std.testing.expectEqual(EndCause.crash, cause_of_death(""));
    try std.testing.expectEqual(
        EndCause.connection,
        cause_of_death("killed by signal 9 · socket closed"),
    );
    try std.testing.expectEqual(EndCause.crash, cause_of_death("tool call panicked"));
    try std.testing.expectEqual(EndCause.crash, cause_of_death("context window full"));
    try std.testing.expectEqual(
        EndCause.crash,
        cause_of_death("killed by signal 6 · thread 7 panic: reached unreachable code"),
    );
    try std.testing.expectEqual(
        EndCause.crash,
        cause_of_death("killed by signal 6 · Assertion failed: (socket != 0), file net.c"),
    );
    try std.testing.expectEqual(EndCause.connection, cause_of_death("host unreachable"));
}

test "subagents run: a usage limit is the quota cause; other failures keep their class" {
    try std.testing.expectEqual(
        EndCause.quota,
        cause_of_failure(.{ .class = .quota, .message = "HTTP 429: usage limit reached" }),
    );
    // A short rate limit is a passing failure, not a quota.
    try std.testing.expectEqual(
        EndCause.overload,
        cause_of_failure(.{ .class = .transient, .message = "HTTP 429: slow down" }),
    );
    try std.testing.expectEqual(
        EndCause.overload,
        cause_of_failure(.{ .class = .transient, .message = "HTTP 529: Overloaded" }),
    );
    try std.testing.expectEqual(
        EndCause.login,
        cause_of_failure(.{ .class = .auth, .message = "HTTP 401" }),
    );
    try std.testing.expectEqual(
        EndCause.provider,
        cause_of_failure(.{ .class = .permanent, .message = "HTTP 400: bad" }),
    );
}

/// What a sleeping run waits for.
pub const WaitKind = enum {
    none,
    message,
    reply,
    subagent,
    children,
    timer,
    /// An inline wait interrupted by mail, saved across the handling turn.
    typed,
    /// The app quit with "stop and save": only a resume wakes it.
    paused,
    /// A limit plugin holds it: only a resume wakes it; `error` holds the plugin's reason.
    limit,

    const LEGACY = [_]struct { []const u8, WaitKind }{
        .{ "worker", .subagent },
    };

    pub const jsonParse = RowTagAliasParser(WaitKind, .none, &LEGACY).parse;
};

/// Why a run was paused (`wait_kind == .paused`). Old rows without this field decode as `manual`.
pub const PauseCause = enum {
    manual,
    host_restart,

    pub const jsonParse = RowTagParser(PauseCause, .manual).parse;
};

/// Token counts and the provider-reported USD of one model call, or a sum of calls.
pub const Usage = struct {
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    /// Provider-reported USD; calls with no reported cost add nothing.
    cost: f64 = 0,
    /// Estimated USD from tokens x model_price; null when unpriced.
    cost_estimate: ?f64 = null,
    /// Model calls in the sum.
    calls: u32 = 0,

    pub fn add(usage: *Usage, other: Usage) void {
        usage.input += other.input;
        usage.output += other.output;
        usage.cache_read += other.cache_read;
        usage.cache_write += other.cache_write;
        usage.cost += other.cost;
        if (other.cost_estimate) |est| {
            usage.cost_estimate = (usage.cost_estimate orelse 0) + est;
        }
        usage.calls += other.calls;
    }
};

/// What happens after a death.
pub const Restart = enum {
    /// Resumed, at most `Orchestrator.restart_max` times in a window.
    transient,
    /// Never resumed: its parent hears that it died.
    temporary,

    pub const jsonParse = RowTagParser(Restart, .transient).parse;
};

/// What an abnormal end of one member does to its group.
pub const Strategy = enum {
    /// The other live members are cancelled.
    one_for_all,
    /// The members started after it are cancelled.
    rest_for_one,

    pub const jsonParse = RowTagParser(Strategy, .one_for_all).parse;
};

/// The limit that keeps a queued run waiting.
pub const Held = enum {
    none,
    global,
    session,
    tree,
    orchestrator,

    const LEGACY = [_]struct { []const u8, Held }{
        .{ "supervisor", .orchestrator },
    };

    pub const jsonParse = RowTagAliasParser(Held, .none, &LEGACY).parse;
};

/// The cleanup of what a run made (its worktree and branch). It lives in the run's `data`
/// JSON as `cleanup`, `cleanup_why` and `cleanup_asks`; the app reads the same values.
/// `none` is the empty text there. Who must act is in `cleanup_why` (`CleanupWhy`), not
/// in the value.
pub const Cleanup = enum {
    /// Nothing to clean.
    none,
    /// Its branch is not in the base, or its tree holds files.
    waiting,
    /// Its parent or a person approved the removal.
    approved,
    /// Older rows: the run was asked to fix what blocks the removal. Read, never written.
    asked,
    /// Removed, or kept or discarded by a person.
    done,
    /// The subagent was deleted.
    deleted,

    const NAMES = std.StaticStringMap(Cleanup).initComptime(.{
        .{ "", .none },       .{ "waiting", .waiting }, .{ "approved", .approved },
        .{ "asked", .asked }, .{ "done", .done },       .{ "deleted", .deleted },
    });

    pub fn text(cleanup: Cleanup) []const u8 {
        return if (cleanup == .none) "" else @tagName(cleanup);
    }

    pub fn jsonStringify(cleanup: Cleanup, writer: anytype) !void {
        try writer.write(cleanup.text());
    }

    pub fn jsonParse(
        gpa: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Cleanup {
        const name = try std.json.innerParse([]const u8, gpa, source, options);
        return NAMES.get(name) orelse error.InvalidEnumTag;
    }
};

/// The fixed prefixes of `cleanup_why`, display text the app reads.
pub const CleanupWhy = struct {
    /// Only a person can unblock it: the status is blocked, reason needs_user.
    pub const NEEDS_YOU = "needs you: ";
    pub const APPROVED = "approved: cleaning up";
    pub const PENDING = "cleanup pending: ";
    /// An ended run's tree waits for its first check.
    pub const PHYSICAL = "physical cleanup pending; source acceptance is separate";
    pub const HELD = "physical cleanup held: ";
    pub const WAITS = "cleanup waits for approval: ";
    pub const KEPT = "kept by you";
    pub const DISCARDED = "discarded by you";
    /// A person's discard is under way: the next check removes the tree with force.
    pub const DISCARDING = "discard: removing its worktree and branch";
    /// Worktree and branch were already gone from disk and Git when cleanup checked.
    pub const ALREADY_GONE = "worktree and branch already absent";
};

/// A decision on a cleanup that waits: the parent approves; a person approves, keeps the
/// tree, has it checked again as approved, or discards it (forced removal).
pub const CleanupHow = enum { approve, keep, retry, discard };

/// The asks of a cleanup to the parent before a person decides.
pub const CLEANUP_ASKS: u32 = 2;
/// The host's automatic resumes per end cause and run.
pub const RUN_RETRY_MAX: u8 = 2;

/// The delay before the next automatic resume; null if the cause or count stops it.
pub fn retry_delay_ms(cause: EndCause, spent: u8) ?i64 {
    if (spent >= RUN_RETRY_MAX) return null;
    const delays: [RUN_RETRY_MAX]i64 = switch (cause) {
        .login, .overload => .{ 30_000, 120_000 },
        .connection => .{ 10_000, 60_000 },
        .start => .{ 5_000, 30_000 },
        .host_restart => .{ 0, 0 },
        .none,
        .done,
        .context_limit,
        .tool,
        .crash,
        .cancelled,
        .provider,
        .limit,
        .quota,
        .step_limit,
        .no_report,
        .other,
        => return null,
    };
    return delays[spent];
}

pub const HOST_GONE = "the host that ran it stopped";

test "subagents run: only five end causes resume, with two delays for each cause" {
    for (std.enums.values(EndCause)) |cause| {
        const expected: [2]?i64 = switch (cause) {
            .login, .overload => .{ 30_000, 120_000 },
            .connection => .{ 10_000, 60_000 },
            .start => .{ 5_000, 30_000 },
            .host_restart => .{ 0, 0 },
            .none,
            .done,
            .context_limit,
            .tool,
            .crash,
            .cancelled,
            .provider,
            .limit,
            .quota,
            .step_limit,
            .no_report,
            .other,
            => .{ null, null },
        };
        try testing.expectEqual(expected[0], retry_delay_ms(cause, 0));
        try testing.expectEqual(expected[1], retry_delay_ms(cause, 1));
        try testing.expectEqual(null, retry_delay_ms(cause, 2));
    }
}

/// What a running subagent does now.
pub const Activity = enum {
    unknown,
    requesting,
    thinking,
    writing,
    tool,
    retry,
    waiting,

    pub const jsonParse = RowTagParser(Activity, .unknown).parse;
};

/// The focus signal a running subagent's agent reported (`agent/focus.zig`); none: on its task.
/// The last check of a long running tool call (`Run.long_running`).
pub const LongCheck = enum { none, progress, waiting, no_progress };

/// What a long tool call says it waits for; none: it says nothing.
pub const LongWait = enum {
    none,
    slot,
    disk,
    lock,
    subagent,

    /// The reason as a command names it (`ymir-wait: <reason>`) and as the status shows it.
    pub fn reason(wait: LongWait) []const u8 {
        return switch (wait) {
            .none => "nothing",
            .slot => "build slot",
            .disk => "disk",
            .lock => "lock",
            .subagent => "subagent",
        };
    }

    const LEGACY = [_]struct { []const u8, LongWait }{
        .{ "worker", .subagent },
    };

    pub const jsonParse = RowTagAliasParser(LongWait, .none, &LEGACY).parse;
};

pub const Drift = enum {
    none,
    idle,
    off_brief,
    reread,
    external,

    pub const jsonParse = RowTagParser(Drift, .none).parse;
};

/// The canonical role of a run. Replaces the old two-axis `Agent` and `Role`.
pub const Role = enum {
    main,
    orchestrator,
    oracle,
    subagent,
    reviewer,
    specialist,
    consultant,
    workflow,

    /// One table lookup for canonical names; unknown text is an error.
    pub fn parse(text: []const u8) error{UnknownRole}!Role {
        return std.meta.stringToEnum(Role, text) orelse error.UnknownRole;
    }

    /// True for roles that are subagents spawned under a parent session.
    pub fn is_subagent(role: Role) bool {
        return switch (role) {
            .subagent, .reviewer, .specialist => true,
            .main, .orchestrator, .oracle, .consultant, .workflow => false,
        };
    }

    /// Policy word for `spawn <role> ...` rules.
    pub fn policy_spawn_word(role: Role) []const u8 {
        return switch (role) {
            .main => "subagent",
            .orchestrator,
            .subagent,
            .reviewer,
            .specialist,
            .consultant,
            .oracle,
            .workflow,
            => @tagName(role),
        };
    }

    /// The system prompt role view.
    pub fn prompt_role(role: Role) prompt.Role {
        return switch (role) {
            .main => .main,
            .orchestrator => .orchestrator,
            .oracle => .oracle,
            .subagent, .specialist, .consultant, .workflow => .subagent,
            .reviewer => .reviewer,
        };
    }

    /// The codemode description form view.
    pub fn form(role: Role) description.Form {
        return role.prompt_role().form();
    }

    /// The policy layer role view.
    pub fn policy_layer(role: Role) policy_layers.Role {
        return switch (role) {
            .main => .main,
            .orchestrator, .subagent, .specialist, .workflow => .subagent,
            .reviewer => .reviewer,
            .oracle, .consultant => .consultant,
        };
    }

    /// The focus tracker role view.
    pub fn focus(role: Role) focus_module.Role {
        return switch (role) {
            .reviewer => .reviewer,
            .orchestrator => .read_only,
            .subagent, .specialist => .subagent,
            .main, .oracle, .consultant, .workflow => .off,
        };
    }

    pub fn jsonStringify(role: Role, writer: anytype) !void {
        try writer.write(@tagName(role));
    }

    /// Edge decode for stored DB rows: maps retired role names and falls back to `.subagent`.
    fn parse_db_word(word: []const u8) Role {
        const LEGACY = std.StaticStringMap(Role).initComptime(.{
            .{ "supervisor", .orchestrator },
            .{ "worker", .subagent },
            .{ "unknown", .subagent },
        });
        return std.meta.stringToEnum(Role, word) orelse LEGACY.get(word) orelse .subagent;
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Role {
        const word = try std.json.innerParse([]const u8, arena, source, options);
        return parse_db_word(word);
    }
};

/// What a start asks for. It picks the default strategy; it grants nothing.
pub const TaskKind = enum {
    code,
    fix,
    review,
    investigate,
    design,
    docs,
    integrate,
    eval,
    summarize,

    /// The closed set of names, comma-separated, for refusal messages.
    pub const NAMES = names: {
        const fields = std.meta.fieldNames(TaskKind);
        var text: []const u8 = "";
        for (fields, 0..) |name, index| {
            text = text ++ (if (index > 0) ", " else "") ++ name;
        }
        break :names text;
    };

    /// One table lookup from a request or row field; unknown text is an error.
    pub fn parse(text: []const u8) error{UnknownTaskKind}!TaskKind {
        return std.meta.stringToEnum(TaskKind, text) orelse error.UnknownTaskKind;
    }
};

/// Execution mode for a workflow run.
pub const ExecMode = enum {
    subagents,
    inline_local,
    inline_background,

    pub const jsonParse = RowTagParser(ExecMode, .subagents).parse;
};

/// Closed supervision policy governing member failure handling in fan-out strategies.
pub const GroupPolicy = enum {
    none,
    one_for_all,
    rest_for_one,
};

/// Built-in native workflows implemented directly in Zig.
pub const NativeWorkflow = enum {
    plain,
    solo,
    lane,
    lane_merge,
    review,
    review_panel,
    finding,
    finding_fan,
    design,
    docs,
    integrate,

    pub fn parse(name: []const u8) ?NativeWorkflow {
        return std.meta.stringToEnum(NativeWorkflow, name);
    }

    /// Returns the closed supervision `GroupPolicy` for this workflow.
    pub fn group_policy(self: NativeWorkflow) GroupPolicy {
        return switch (self) {
            .review_panel => .one_for_all,
            .finding_fan => .rest_for_one,
            .plain,
            .solo,
            .lane,
            .lane_merge,
            .review,
            .finding,
            .design,
            .docs,
            .integrate,
            => .none,
        };
    }
};

/// Subagent roles that a subagent start call can express.
pub const SubagentRole = enum {
    subagent,
    reviewer,
    specialist,

    pub const NAMES = "subagent, reviewer, specialist";

    pub fn parse(text: []const u8) error{UnknownRole}!SubagentRole {
        return std.meta.stringToEnum(SubagentRole, text) orelse error.UnknownRole;
    }

    pub fn to_role(sub: SubagentRole) Role {
        return switch (sub) {
            .subagent => .subagent,
            .reviewer => .reviewer,
            .specialist => .specialist,
        };
    }
};

/// The specialty a start declares for its agent (`metadata.specialty`). `unknown`: none.
pub const Specialty = enum { unknown, general, implementation, review, exploration };

/// The status a run's `report{}` gave in its current attempt.
pub const Report = enum { none, pass, issues, blocked };

/// One commit item recorded in a summarize run's host facts (for advancing `changes_seen`
/// only when the summary is delivered via `done{status="pass"}`).
pub const SummarizeCommit = struct {
    sha: []const u8 = "",
    at: i64 = 0,
};

/// Host-recorded facts metadata for a `TaskKind.summarize` run: checked at `done{status="pass"}`
/// so every `done_since` evidence cites an item id from the facts and the reader's cursor moves
/// only on pass delivery.
pub const SummarizeFacts = struct {
    reader: []const u8 = "",
    cursor: []const u8 = "",
    advance: bool = true,
    item_ids: []const []const u8 = &.{},
    commits: []const SummarizeCommit = &.{},
};

/// One table lookup from a request or row field to an enum; unknown text is an error.
pub fn parse(comptime E: type, text: []const u8) error{UnknownName}!E {
    return std.meta.stringToEnum(E, text) orelse error.UnknownName;
}

/// The longest lessons query of a start.
pub const LESSONS_MAX = 512;
/// The longest one-line result kept on the row.
pub const RESULT_MAX = 300;
/// The longest workflow program stored on a run row (64 KiB).
pub const WORKFLOW_CODE_MAX = 64 * 1024;

/// The security mode of a run's agent. In the row it is the `mode` setting word, and ""
/// for `.default` (the session's mode, else auto), so rows written before the enum still
/// decode.
pub const Security = enum {
    default,
    read_only,
    ask,
    auto,
    full,

    /// The mode it forces on the agent's policy; null: none.
    pub fn mode(security: Security) ?Mode {
        return switch (security) {
            .default => null,
            .read_only => .read_only,
            .ask => .ask,
            .auto => .auto,
            .full => .full,
        };
    }

    pub fn jsonStringify(security: Security, writer: anytype) !void {
        try writer.write(if (security.mode()) |forced| forced.text() else "");
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Security {
        const word = try std.json.innerParse([]const u8, arena, source, options);
        if (word.len == 0) return .default;
        return switch (Mode.parse(word) orelse return error.InvalidEnumTag) {
            .read_only => .read_only,
            .ask => .ask,
            .auto => .auto,
            .full => .full,
        };
    }
};

/// The row writes a blank string if the parent did not supply a value.
pub const ThinkingSource = enum {
    unset,
    start_subagent,
    subagents,

    pub fn jsonStringify(value: ThinkingSource, writer: *std.json.Stringify) JsonWriteError!void {
        try writer.write(if (value == .unset) "" else @tagName(value));
    }

    const LEGACY = std.StaticStringMap(ThinkingSource).initComptime(.{
        .{ "worker_start", .start_subagent },
        .{ "workers", .subagents },
    });

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: *std.json.Scanner,
        options: std.json.ParseOptions,
    ) JsonReadError!ThinkingSource {
        const word = try std.json.innerParse([]const u8, arena, source, options);
        if (word.len == 0) return .unset;
        if (LEGACY.get(word)) |legacy| return legacy;
        const value = std.meta.stringToEnum(ThinkingSource, word) orelse
            return error.InvalidEnumTag;
        if (value == .unset) return error.InvalidEnumTag;
        return value;
    }
};

const JsonWriteError = std.json.Stringify.Error;
const JsonReadError = std.json.ParseError(std.json.Scanner);

// Older run rows use empty strings for defaults. Requests still require named tags.
fn RowTagParser(comptime T: type, comptime blank: T) type {
    return RowTagAliasParser(T, blank, &.{});
}

// Edge decode for run row enums that also accept retired pre-rename tag names on read.
fn RowTagAliasParser(
    comptime T: type,
    comptime blank: T,
    comptime aliases: []const struct { []const u8, T },
) type {
    const LEGACY = std.StaticStringMap(T).initComptime(aliases);
    return struct {
        fn parse(
            arena: std.mem.Allocator,
            source: *std.json.Scanner,
            options: std.json.ParseOptions,
        ) JsonReadError!T {
            const word = try std.json.innerParse([]const u8, arena, source, options);
            if (word.len == 0) return blank;
            return std.meta.stringToEnum(T, word) orelse LEGACY.get(word) orelse
                error.InvalidEnumTag;
        }
    };
}

fn read_setting(
    comptime T: type,
    arena: std.mem.Allocator,
    source: *std.json.Scanner,
    options: std.json.ParseOptions,
) JsonReadError!T {
    const word = try std.json.innerParse([]const u8, arena, source, options);
    if (word.len == 0) return .unset;
    const value = std.meta.stringToEnum(T, word) orelse return error.InvalidEnumTag;
    if (value == .unset) return error.InvalidEnumTag;
    return value;
}

const ThinkingLevel = @import("../agent/thinking.zig").Level;
pub const Thinking = enum(u8) {
    adaptive,
    off,
    low,
    medium,
    high,
    xhigh,
    unset,

    pub fn from(level: ?ThinkingLevel) Thinking {
        return if (level) |set| @fromBackingInt(@backingInt(set)) else .unset;
    }

    pub fn level_of(thinking: Thinking) ?ThinkingLevel {
        return if (thinking == .unset) null else @fromBackingInt(@backingInt(thinking));
    }

    pub fn jsonStringify(value: Thinking, writer: *std.json.Stringify) JsonWriteError!void {
        try writer.write(if (value == .unset) "" else @tagName(value));
    }

    pub fn jsonParse(
        arena: std.mem.Allocator,
        source: *std.json.Scanner,
        options: std.json.ParseOptions,
    ) JsonReadError!Thinking {
        return read_setting(Thinking, arena, source, options);
    }

    comptime {
        for (std.enums.values(ThinkingLevel)) |level| {
            assert(@backingInt(level) == @backingInt(std.meta.stringToEnum(
                Thinking,
                @tagName(level),
            ).?));
        }
    }
};

/// A run row. String fields are owned by the allocator given to `deinit`, `set` and `clone`.
pub const Run = struct {
    id: []const u8 = "",
    /// The run id of its parent, or `sup:<session>` when a session started it.
    parent: []const u8 = "",
    /// The registered name; empty: none. Names resolve while the run lives.
    name: []const u8 = "",
    cwd: []const u8 = "",
    task: []const u8 = "",
    /// The task in one line that its focus notes and folds restate, when the start names one;
    /// empty: the runner takes its task's first line or its plan step.
    anchor: []const u8 = "",
    lessons: []const u8 = "",
    scout_seed: []const u8 = "",
    /// What the start asked for; picks the default strategy and grants nothing.
    kind: TaskKind = .code,
    /// The canonical role of this run.
    role: Role = .subagent,
    /// The specialist profile name when `role == .specialist`; empty otherwise.
    specialist: []const u8 = "",
    specialty: Specialty = .unknown,
    model: []const u8 = "",
    thinking: Thinking = .unset,
    thinking_from: ThinkingSource = .unset,
    /// Selected catalog names, separated by newlines. These do not load text.
    skills: []const u8 = "",
    /// The subagent-chain policy layer (JSON policy text); empty: none. A child gets its
    /// parent's chain and its own: the chain only narrows.
    policy: []const u8 = "",
    /// The security mode of its agent.
    security: Security = .default,
    worktree: bool = false,
    worktree_base: []const u8 = "",
    /// What the worktree-include copy skipped or could not do; its first prompt says it. Empty: all
    /// copied.
    wt_notice: []const u8 = "",
    wt_path: []const u8 = "",
    wt_branch: []const u8 = "",
    wt_base: []const u8 = "",
    /// Retained source for the last recorded execution generation. Old rows have none.
    wt_ref: []const u8 = "",
    wt_tip: []const u8 = "",
    wt_repo: []const u8 = "",
    wt_saved_path: []const u8 = "",
    wt_identity: []const u8 = "",
    wt_admin_identity: []const u8 = "",
    wt_restoring: bool = false,
    state: State = .queued,
    /// The status the host saved at its last row write, from the row and the facts only the
    /// host has (`Status.read`); null: none saved yet.
    phase: ?Status.Phase = null,
    reason: Status.Reason = .new,
    /// When `phase` and `reason` became what they are (ms); 0: unknown.
    phase_ms: i64 = 0,
    activity: Activity = .unknown,
    /// Running, it waits for a claim another run holds.
    lock_wait: bool = false,
    /// Its turn ended without a report and the host asked once for it.
    nudged: bool = false,
    /// Its turn ended without `done{}` and the host sent one C11 nudge.
    no_done_nudged: bool = false,
    stalled: bool = false,
    /// The tool call in flight as the runner's last snapshot names it: its name, the short
    /// form of its call, and when it began (ms; 0: none).
    tool_name: []const u8 = "",
    tool_call: []const u8 = "",
    tool_since_ms: i64 = 0,
    /// The call passed `Actor.LONG_RUNNING_MS`: the host checks its progress without a model.
    long_running: bool = false,
    long_check: LongCheck = .none,
    long_wait: LongWait = .none,
    /// The last check that saw progress, or the start of the long running state (ms).
    long_progress_ms: i64 = 0,
    /// Running: the focus signal its agent reported. A new process starts with none.
    drift: Drift = .none,
    /// 1: the signal was noted to the agent; 2: its parent was told.
    drift_level: u8 = 0,
    retry_n: u32 = 0,
    retry_of: u32 = 0,
    created_ms: i64 = 0,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    previous_ended_ms: i64 = 0,
    heard_ms: i64 = 0,
    /// The time it ran, over all its attempts (ms), counted at each scheduler tick.
    active_ms: i64 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    /// Provider-reported USD: kept readable for old rows; synced with `cost_reported`.
    cost: f64 = 0,
    /// Provider-reported USD: data only; only a limit plugin acts on it.
    cost_reported: f64 = 0,
    /// Estimated USD from tokens x model_price; null when unpriced.
    cost_estimate: ?f64 = null,
    /// Model calls of all its attempts.
    calls: u32 = 0,
    /// The tokens of its last single model call (input, cache read and write, output): the
    /// size of its context. The fields above are sums over every call, not a context.
    context_tokens: i64 = 0,
    attempts: u32 = 0,
    restarts: u32 = 0,
    turns: u32 = 0,
    result: []const u8 = "",
    @"error": []const u8 = "",
    /// The text the next start sends instead of the task; empty: the task.
    resume_text: []const u8 = "",
    /// `resume_text` holds the orchestrator's text (a resume, a steer), not a scheduler notice.
    resume_task: bool = false,
    /// The head of the resume note of the end that the next start resumes from
    /// (`resume_note.head`); the runner adds the facts it reads. Empty: no note.
    note: []const u8 = "",
    /// The tool call that the last death cut and its output so far; empty: none.
    note_tool: []const u8 = "",
    note_tail: []const u8 = "",
    /// Its claims' priority; waiting adds one level per `bus.AGE_MS`.
    priority: i32 = 0,
    /// Its end was told and its claims released.
    released: bool = false,
    restart: Restart = .transient,
    wait_kind: WaitKind = .none,
    /// Why the run was paused (`wait_kind == .paused`).
    pause_cause: PauseCause = .manual,
    /// The sender, the call's mail id, the subagent id, or the typed wait targets.
    wait_arg: []const u8 = "",
    /// A timer's end or the wait's timeout; 0: none.
    wait_until: i64 = 0,
    /// True when `.children` sleep began automatically at turn end (wakes on any child or mail).
    wait_any_child: bool = false,
    /// A failed run that will resume at or after this time; 0: no pending resume.
    retry_at: i64 = 0,
    window_at: i64 = 0,
    window_n: u32 = 0,
    /// Subagents of one task under one parent; empty: none.
    group: []const u8 = "",
    strategy: Strategy = .one_for_all,
    cleanup: Cleanup = .none,
    cleanup_why: []const u8 = "",
    cleanup_asks: u32 = 0,
    held: Held = .none,
    held_max: u32 = 0,
    held_extra: u32 = 0,
    /// The run this one reviews (a reviewer's target id); empty: none.
    of: []const u8 = "",
    /// The of-run tip recorded when an eval run started; empty: none recorded.
    of_tip: []const u8 = "",
    /// Host-recorded summarize facts (`SummarizeFacts` as JSON); empty: none.
    summarize_facts: []const u8 = "",
    /// Named acceptance checks passed at start (`accept={...}` as JSON string array); empty: none.
    accept_checks: []const u8 = "",
    plan: i64 = 0,
    step: u32 = 0,
    cause: EndCause = .none,
    /// The process code of an unexpected exit.
    death_code: ?i64 = null,
    /// Automatic retries spent per cause.
    retries: Retries = .{},
    /// The report{} status of the current attempt.
    report: Report = .none,
    /// The end notice was sent to the parent (or held and then sent).
    told: bool = false,

    /// The git facts of the checkout at the current report (`git_facts.GitFacts` as JSON);
    /// empty: none.
    report_git: []const u8 = "",
    /// The current report line and red-green evidence (`red_green.Report` as JSON).
    report_red_green: []const u8 = "",
    /// Durable workflow program text (role == .workflow, cap WORKFLOW_CODE_MAX).
    workflow_code: []const u8 = "",
    /// Durable workflow source path (empty for inline code).
    workflow_path: []const u8 = "",
    /// Owning workflow run id when started by or under a workflow; empty otherwise.
    workflow_id: []const u8 = "",
    /// Stable workflow reference name, unique among live workflows of a project.
    workflow_name: []const u8 = "",
    /// Durable workflow arguments as JSON (empty: none).
    workflow_args: []const u8 = "",
    /// Built-in native Zig workflow (`null` for Lua workflows and non-workflow runs).
    native_workflow: ?NativeWorkflow = null,
    /// Execution mode for a workflow run (`role == .workflow`).
    exec_mode: ExecMode = .subagents,
    /// Active yielded inline stage journal sequence number (`null` when none).
    inline_stage_seq: ?u32 = null,
    /// Active yielded inline stage task kind (`null` when none).
    inline_stage_verb: ?TaskKind = null,
    /// Active yielded inline stage step key (empty when none).
    inline_stage_key: []const u8 = "",

    const INFO = @typeInfo(Run).@"struct";

    /// Its token and cost totals over every attempt.
    pub fn usage(run: *const Run) Usage {
        return .{
            .input = run.input,
            .output = run.output,
            .cache_read = run.cache_read,
            .cache_write = run.cache_write,
            .cost = if (run.cost_reported > 0) run.cost_reported else run.cost,
            .cost_estimate = run.cost_estimate,
            .calls = run.calls,
        };
    }

    /// Adds one model call (or a sum of calls) to its totals.
    pub fn add_usage(run: *Run, call: Usage) void {
        var total = run.usage();
        total.add(call);
        run.input = total.input;
        run.output = total.output;
        run.cache_read = total.cache_read;
        run.cache_write = total.cache_write;
        run.cost = total.cost;
        run.cost_reported = total.cost;
        run.cost_estimate = total.cost_estimate;
        run.calls = total.calls;
    }

    /// Its cleanup waits for a person.
    pub fn needs_you(run: *const Run) bool {
        return run.cleanup != .done and run.cleanup != .deleted and
            std.mem.startsWith(u8, run.cleanup_why, CleanupWhy.NEEDS_YOU);
    }

    /// Whether this run commands children as an orchestrator.
    pub fn is_orchestrator(run: *const Run) bool {
        return run.role == .orchestrator;
    }

    /// Frees every owned string.
    pub fn deinit(run: *Run, gpa: std.mem.Allocator) void {
        inline for (INFO.field_names, INFO.field_types) |name, Field| {
            if (Field == []const u8) gpa.free(@field(run, name));
        }
        run.* = undefined;
    }

    /// A copy whose strings are owned by `gpa`.
    pub fn clone(run: *const Run, gpa: std.mem.Allocator) error{OutOfMemory}!Run {
        var out = run.*;
        inline for (INFO.field_names, INFO.field_types) |name, Field| {
            if (Field == []const u8) @field(out, name) = "";
        }
        errdefer out.deinit(gpa);
        inline for (INFO.field_names, INFO.field_types) |name, Field| {
            if (Field == []const u8) {
                const source = @field(run, name);
                const copy = try gpa.dupe(u8, source);
                assert(copy.len == source.len);
                if (source.len > 0) assert(copy.ptr != source.ptr);
                @field(out, name) = copy;
            }
        }
        return out;
    }

    /// Replaces one owned string field.
    pub fn set(
        run: *Run,
        gpa: std.mem.Allocator,
        comptime field: []const u8,
        value: []const u8,
    ) error{OutOfMemory}!void {
        comptime assert(@TypeOf(@field(run, field)) == []const u8);
        const copy = try gpa.dupe(u8, value);
        if (value.len > 0) assert(copy.ptr != value.ptr);
        gpa.free(@field(run, field));
        @field(run, field) = copy;
    }

    /// The `data` column: JSON with the enum tag names. Owned by `gpa`.
    pub fn encode(run: *const Run, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return std.json.Stringify.valueAlloc(gpa, run.*, .{});
    }

    /// The `data` column, written to `writer`.
    pub fn encode_to(run: *const Run, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        return std.json.Stringify.value(run.*, .{}, writer);
    }

    /// The run of a `data` column. An unknown enum name or a bad shape is an error; fields
    /// this build does not know are skipped.
    pub fn decode(gpa: std.mem.Allocator, data: []const u8) error{ OutOfMemory, BadRow }!Run {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var parsed = std.json.parseFromSliceLeaky(
            Run,
            arena.allocator(),
            data,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadRow,
        };
        // Old rows stored `agent` alongside `role`.
        // Promote `agent` into `role` when `role` was absent or defaulted to `.subagent`.
        const LegacyRole = struct {
            agent: ?[]const u8 = null,
            role: ?[]const u8 = null,
        };
        const legacy = std.json.parseFromSliceLeaky(
            LegacyRole,
            arena.allocator(),
            data,
            .{ .ignore_unknown_fields = true },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadRow,
        };
        const role_unset = if (legacy.role) |raw_role|
            Role.parse_db_word(raw_role) == .subagent
        else
            true;
        if (legacy.agent) |agent_word| {
            const from_agent = Role.parse_db_word(agent_word);
            // The narrowest role wins: a legacy reviewer or consultant never widens to
            // subagent or orchestrator, even when metadata.role was stored alongside it.
            if (from_agent == .reviewer or from_agent == .consultant) {
                parsed.role = from_agent;
            } else if (role_unset and from_agent != .subagent) {
                parsed.role = from_agent;
            }
        } else if (role_unset and parsed.of.len > 0) {
            parsed.role = .reviewer;
        }
        if (parsed.cost_reported == 0 and parsed.cost > 0) parsed.cost_reported = parsed.cost;
        if (parsed.cost == 0 and parsed.cost_reported > 0) parsed.cost = parsed.cost_reported;
        return parsed.clone(gpa);
    }

    /// The first non-empty line of `text`, at most `RESULT_MAX` bytes cut at a character.
    pub fn first_line(text: []const u8) []const u8 {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var count: u32 = 0;
        while (lines.next()) |raw| : (count += 1) {
            if (count >= 10_000) break;
            const line = std.mem.trimStart(u8, std.mem.trim(u8, raw, " \t\r"), "#*> ");
            if (line.len == 0) continue;
            if (line.len <= RESULT_MAX) return line;
            var cut: usize = RESULT_MAX;
            while (cut > 0 and line[cut] & 0xC0 == 0x80) cut -= 1;
            assert(cut <= RESULT_MAX);
            if (cut > 0) assert(line[cut] & 0xC0 != 0x80);
            return line[0..cut];
        }
        return "";
    }
};

pub const ModelParts = struct {
    provider: []const u8,
    model: []const u8,
};

/// Splits `"provider/model"` on its first `'/'`. Without a slash, `provider` is empty.
pub fn split_model(spec: []const u8) ModelParts {
    const slash = std.mem.findScalar(u8, spec, '/') orelse return .{
        .provider = "",
        .model = spec,
    };
    if (slash == 0 or slash + 1 >= spec.len) return .{ .provider = "", .model = spec };
    return .{ .provider = spec[0..slash], .model = spec[slash + 1 ..] };
}

/// A run id: `yw_` and 16 hex digits.
pub fn new_id(buffer: *[19]u8, random: u64) []const u8 {
    const id = std.mem.print(buffer, "yw_{x:0>16}", .{random}) catch unreachable;
    assert(id.len == buffer.len);
    return id;
}

/// The seed of the run ids that request ids name.
const REQUEST_RUN_SEED: u64 = 0x6e65_7473_7275_6e31;

/// The run id that request `id` of `owner` starts (docs/subagents.md, decision 11): a repeat of the
/// request names the same run, so a lookup of the run row finds the first start.
pub fn request_run_id(buffer: *[19]u8, owner: []const u8, id: []const u8) []const u8 {
    var hasher: std.hash.Wyhash = .init(REQUEST_RUN_SEED);
    hasher.update(owner);
    hasher.update("\t");
    hasher.update(id);
    return new_id(buffer, hasher.final());
}

const testing = std.testing;

test "subagents run: the row round trips with enum names, an unknown name is refused" {
    const gpa = testing.allocator;
    var run: Run = .{};
    try run.set(gpa, "id", "yw_1");
    try run.set(gpa, "task", "do it");
    run.state = .sleeping;
    run.wait_kind = .reply;
    run.wait_any_child = true;
    run.cause = .overload;
    run.retries.counts[@backingInt(EndCause.overload)] = 1;
    defer run.deinit(gpa);
    const data = try run.encode(gpa);
    defer gpa.free(data);
    try testing.expect(std.mem.find(u8, data, "\"thinking\":\"\"") != null);
    try testing.expect(std.mem.find(u8, data, "\"thinking_from\":\"\"") != null);
    try testing.expect(std.mem.find(u8, data, "\"state\":\"sleeping\"") != null);
    try testing.expect(std.mem.find(u8, data, "\"wait_kind\":\"reply\"") != null);
    // The retries are an object keyed by the cause name, the form the app decodes.
    try testing.expect(std.mem.find(
        u8,
        data,
        "\"retries\":{\"none\":0,\"done\":0,\"login\":0,\"connection\":0,\"overload\":1,",
    ) != null);
    var back = try Run.decode(gpa, data);
    defer back.deinit(gpa);
    try testing.expectEqual(State.sleeping, back.state);
    try testing.expectEqual(WaitKind.reply, back.wait_kind);
    try testing.expect(back.wait_any_child);
    try testing.expectEqualStrings("do it", back.task);
    try testing.expectEqual(@as(u8, 1), back.retries.counts[@backingInt(EndCause.overload)]);
    // A row written with a string of counts still decodes.
    var old = try Run.decode(gpa, "{\"retries\":\"\\u0000\\u0000\\u0000\\u0000\\u0002\"}");
    defer old.deinit(gpa);
    try testing.expectEqual(@as(u8, 2), old.retries.counts[@backingInt(EndCause.overload)]);
    // An unknown cause key is ignored; the known ones still read.
    var newer = try Run.decode(gpa, "{\"retries\":{\"sleepy\":1,\"overload\":3}}");
    defer newer.deinit(gpa);
    try testing.expectEqual(@as(u8, 3), newer.retries.counts[@backingInt(EndCause.overload)]);
    // A count over u8 is refused.
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"retries\":{\"overload\":256}}"));
    try testing.expectEqual(Security.default, back.security);
    // The security mode is the `mode` word in the row; "" is the default.
    var consultant: Run = .{ .security = .read_only };
    const consultant_data = try consultant.encode(gpa);
    defer gpa.free(consultant_data);
    try testing.expect(std.mem.find(u8, consultant_data, "\"security\":\"read-only\"") != null);
    var consultant_back = try Run.decode(gpa, consultant_data);
    defer consultant_back.deinit(gpa);
    try testing.expectEqual(Security.read_only, consultant_back.security);
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"security\":\"root\"}"));
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"state\":\"asleep\"}"));
    try testing.expectError(error.UnknownName, parse(State, "asleep"));
    try testing.expectEqual(Strategy.rest_for_one, try parse(Strategy, "rest_for_one"));
}

test "subagents run: first line skips marks and blank lines, and cuts at a character" {
    try testing.expectEqualStrings("Result here", Run.first_line("\n\n## Result here\nmore"));
    var long: [400]u8 = undefined;
    for (0..200) |i| @memcpy(long[i * 2 ..][0..2], "\xc3\xa9");
    const cut = Run.first_line(&long);
    try testing.expect(cut.len <= RESULT_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "task kind: closed set parses at the edge and round-trips on Run" {
    const gpa = testing.allocator;
    try testing.expectEqualStrings(
        "code, fix, review, investigate, design, docs, integrate, eval, summarize",
        TaskKind.NAMES,
    );
    for (std.enums.values(TaskKind)) |kind| {
        try testing.expectEqual(kind, try TaskKind.parse(@tagName(kind)));
    }
    try testing.expectError(error.UnknownTaskKind, TaskKind.parse("bogus"));
    try testing.expectError(error.UnknownTaskKind, TaskKind.parse(""));

    var run: Run = .{ .kind = .fix };
    const data = try run.encode(gpa);
    defer gpa.free(data);
    try testing.expect(std.mem.find(u8, data, "\"kind\":\"fix\"") != null);
    var back = try Run.decode(gpa, data);
    defer back.deinit(gpa);
    try testing.expectEqual(TaskKind.fix, back.kind);

    var old = try Run.decode(gpa, "{}");
    defer old.deinit(gpa);
    try testing.expectEqual(TaskKind.code, old.kind);
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"kind\":\"bogus\"}"));
}

test "subagents run: EndCause.no_report and no_done_nudged round-trip in JSON" {
    const gpa = testing.allocator;
    var run: Run = .{
        .state = .failed,
        .cause = .no_report,
        .no_done_nudged = true,
    };
    const data = try run.encode(gpa);
    defer gpa.free(data);
    try testing.expect(std.mem.find(u8, data, "\"cause\":\"no_report\"") != null);
    try testing.expect(std.mem.find(u8, data, "\"no_done_nudged\":true") != null);

    var back = try Run.decode(gpa, data);
    defer back.deinit(gpa);
    try testing.expectEqual(EndCause.no_report, back.cause);
    try testing.expect(back.no_done_nudged);

    // Backward compatibility: older rows without `no_done_nudged` default to false.
    var old = try Run.decode(gpa, "{}");
    defer old.deinit(gpa);
    try testing.expectEqual(EndCause.none, old.cause);
    try testing.expect(!old.no_done_nudged);
}

test "subagents run: Role views and legacy db row decode" {
    const gpa = testing.allocator;

    // Canonical parse.
    try testing.expectEqual(Role.orchestrator, try Role.parse("orchestrator"));
    try testing.expectEqual(Role.subagent, try Role.parse("subagent"));
    try testing.expectEqual(Role.reviewer, try Role.parse("reviewer"));
    try testing.expectEqual(Role.specialist, try Role.parse("specialist"));
    try testing.expectError(error.UnknownRole, Role.parse("bogus"));

    // View switches.
    try testing.expectEqual(prompt.Role.orchestrator, Role.orchestrator.prompt_role());
    try testing.expectEqual(description.Form.orchestrator, Role.orchestrator.form());
    try testing.expectEqual(policy_layers.Role.subagent, Role.orchestrator.policy_layer());
    try testing.expectEqual(policy_layers.Role.reviewer, Role.reviewer.policy_layer());
    try testing.expectEqual(policy_layers.Role.consultant, Role.consultant.policy_layer());
    try testing.expectEqual(focus_module.Role.reviewer, Role.reviewer.focus());
    try testing.expectEqual(focus_module.Role.subagent, Role.subagent.focus());
    try testing.expectEqual(focus_module.Role.off, Role.consultant.focus());
    try testing.expectEqual(focus_module.Role.read_only, Role.orchestrator.focus());
    try testing.expect(Role.subagent.is_subagent());
    try testing.expect(Role.reviewer.is_subagent());
    try testing.expect(Role.specialist.is_subagent());
    try testing.expect(!Role.orchestrator.is_subagent());

    // Legacy rows: agent=reviewer + role=unknown or role=subagent -> reviewer.
    var rev1 = try Run.decode(gpa, "{\"agent\":\"reviewer\",\"role\":\"unknown\"}");
    defer rev1.deinit(gpa);
    try testing.expectEqual(Role.reviewer, rev1.role);

    var rev2 = try Run.decode(gpa, "{\"agent\":\"reviewer\",\"role\":\"subagent\"}");
    defer rev2.deinit(gpa);
    try testing.expectEqual(Role.reviewer, rev2.role);

    // Legacy row: role=orchestrator -> orchestrator.
    var orch = try Run.decode(gpa, "{\"agent\":\"subagent\",\"role\":\"orchestrator\"}");
    defer orch.deinit(gpa);
    try testing.expectEqual(Role.orchestrator, orch.role);

    // Legacy row: agent=consultant -> consultant.
    var con = try Run.decode(gpa, "{\"agent\":\"consultant\",\"role\":\"unknown\"}");
    defer con.deinit(gpa);
    try testing.expectEqual(Role.consultant, con.role);

    // New row: specialist round-trip.
    var spec: Run = .{ .role = .specialist };
    try spec.set(gpa, "specialist", "sec-audit");
    defer spec.deinit(gpa);
    const encoded = try spec.encode(gpa);
    defer gpa.free(encoded);
    var back = try Run.decode(gpa, encoded);
    defer back.deinit(gpa);
    try testing.expectEqual(Role.specialist, back.role);
    try testing.expectEqualStrings("sec-audit", back.specialist);

    // Unknown or retired DB role strings default cleanly to `.subagent`.
    var unknown_role = try Run.decode(gpa, "{\"role\":\"bogus\"}");
    defer unknown_role.deinit(gpa);
    try testing.expectEqual(Role.subagent, unknown_role.role);

    var unknown_agent = try Run.decode(gpa, "{\"agent\":\"bogus\"}");
    defer unknown_agent.deinit(gpa);
    try testing.expectEqual(Role.subagent, unknown_agent.role);
}

test "orch-role b1: legacy narrowest role wins" {
    const gpa = testing.allocator;
    var rev = try Run.decode(
        gpa,
        "{\"agent\":\"reviewer\",\"role\":\"orchestrator\",\"of\":\"yw_a\"}",
    );
    defer rev.deinit(gpa);
    try testing.expectEqual(Role.reviewer, rev.role);

    var con = try Run.decode(gpa, "{\"agent\":\"consultant\",\"role\":\"orchestrator\"}");
    defer con.deinit(gpa);
    try testing.expectEqual(Role.consultant, con.role);
}

test "subagents run: legacy worker and supervisor enum words decode and re-encode canonically" {
    const gpa = testing.allocator;
    const legacy_worker_start =
        \\{"id":"yw_old1","role":"worker","thinking":"high","thinking_from":"worker_start",
        \\"wait_kind":"worker","held":"supervisor","long_wait":"worker","reason":"waiting_worker"}
    ;
    var row1 = try Run.decode(gpa, legacy_worker_start);
    defer row1.deinit(gpa);
    try testing.expectEqual(Role.subagent, row1.role);
    try testing.expectEqual(Thinking.high, row1.thinking);
    try testing.expectEqual(ThinkingSource.start_subagent, row1.thinking_from);
    try testing.expectEqual(WaitKind.subagent, row1.wait_kind);
    try testing.expectEqual(Held.orchestrator, row1.held);
    try testing.expectEqual(LongWait.subagent, row1.long_wait);
    try testing.expectEqual(Status.Reason.waiting_subagent, row1.reason);

    const encoded1 = try row1.encode(gpa);
    defer gpa.free(encoded1);
    try testing.expect(std.mem.find(u8, encoded1, "\"role\":\"subagent\"") != null);
    try testing.expect(std.mem.find(u8, encoded1, "\"thinking_from\":\"start_subagent\"") != null);
    try testing.expect(std.mem.find(u8, encoded1, "\"wait_kind\":\"subagent\"") != null);
    try testing.expect(std.mem.find(u8, encoded1, "\"held\":\"orchestrator\"") != null);
    try testing.expect(std.mem.find(u8, encoded1, "\"long_wait\":\"subagent\"") != null);
    try testing.expect(std.mem.find(u8, encoded1, "\"reason\":\"waiting_subagent\"") != null);

    const legacy_workers =
        \\{"id":"yw_old2","role":"supervisor","thinking":"medium","thinking_from":"workers"}
    ;
    var row2 = try Run.decode(gpa, legacy_workers);
    defer row2.deinit(gpa);
    try testing.expectEqual(Role.orchestrator, row2.role);
    try testing.expectEqual(ThinkingSource.subagents, row2.thinking_from);

    // Unknown values on strict enums are still refused.
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"thinking_from\":\"bogus\"}"));
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"thinking_from\":\"unset\"}"));
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"wait_kind\":\"bogus\"}"));
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"held\":\"bogus\"}"));
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"long_wait\":\"bogus\"}"));
    try testing.expectError(error.BadRow, Run.decode(gpa, "{\"reason\":\"bogus\"}"));
}
