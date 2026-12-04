//! Worker activity, lifecycle status text, role metadata, stats formatting, context-window
//! lookup, and symmetric worker footer layout.
const std = @import("std");
const ymui = @import("ymui");
const elements = ymui.elements;
const div = elements.div;
const kit = ymui.components;
const client = @import("ymir_client");
const worker_tabs = @import("worker_tabs.zig");
const status_file = @import("status.zig");
const DrawError = @import("usage_view.zig").Error;

const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
const Rect = ymui.metrics.Rect;
const TextRole = ymui.metrics.TextRole;
const wire = client.wire;

/// Closed set of worker run kinds (Ymir managed worker, starter delegate, or provider subagent).
pub const WorkerKind = enum(u8) { ymir, delegate, subagent };

/// Closed set of accepted worker roles reported on the wire.
pub const WorkerRole = enum(u8) {
    unknown,
    worker,
    supervisor,
    oracle,

    pub fn parse(raw: []const u8) WorkerRole {
        if (raw.len == 0) return .unknown;
        const map = std.StaticStringMap(WorkerRole).initComptime(.{
            .{ "worker", .worker },
            .{ "supervisor", .supervisor },
            .{ "oracle", .oracle },
        });
        return map.get(raw) orelse .unknown;
    }

    pub fn tag(role: WorkerRole) []const u8 {
        return switch (role) {
            .unknown => "",
            .worker => "worker",
            .supervisor => "supervisor",
            .oracle => "oracle",
        };
    }
};

/// Closed set of worker specialties carried with role metadata.
pub const WorkerSpecialty = enum(u8) {
    unknown,
    scout,
    researcher,
    review,
    planner,

    pub fn parse(raw: []const u8) WorkerSpecialty {
        if (raw.len == 0) return .unknown;
        const map = std.StaticStringMap(WorkerSpecialty).initComptime(.{
            .{ "scout", .scout },
            .{ "researcher", .researcher },
            .{ "review", .review },
            .{ "reviewer", .review },
            .{ "planner", .planner },
        });
        return map.get(raw) orelse .unknown;
    }

    pub fn tag(specialty: WorkerSpecialty) []const u8 {
        return switch (specialty) {
            .unknown => "",
            .scout => "scout",
            .researcher => "researcher",
            .review => "review",
            .planner => "planner",
        };
    }
};

/// Closed set of observed live worker activities.
pub const Activity = enum(u8) {
    unknown,
    requesting,
    thinking,
    writing,
    tool,
    waiting,
    approval,
    retry,

    pub fn parse(raw: []const u8) Activity {
        if (raw.len == 0) return .unknown;
        const map = std.StaticStringMap(Activity).initComptime(.{
            .{ "requesting", .requesting },
            .{ "thinking", .thinking },
            .{ "writing", .writing },
            .{ "tool", .tool },
            .{ "running_tool", .tool },
            .{ "waiting", .waiting },
            .{ "approval", .approval },
            .{ "retry", .retry },
            .{ "retrying", .retry },
        });
        return map.get(raw) orelse .unknown;
    }
};

/// Closed set of worker attention/status reasons named after the worker state.
pub const Reason = enum(u8) {
    none,
    no_report,
    report_nudge,
    waiting_lock,
    waiting_message,
    waiting_reply,
    waiting_worker,
    waiting_children,
    waiting_timer,
    retrying_provider,
    stalled,
    needs_answer,
    reported_blocked,
    issues,
    provider,
    limit,

    pub fn parse(raw: []const u8) Reason {
        if (raw.len == 0) return .none;
        const map = std.StaticStringMap(Reason).initComptime(.{
            .{ "no_report", .no_report },
            .{ "report_nudge", .report_nudge },
            .{ "waiting_lock", .waiting_lock },
            .{ "waiting_message", .waiting_message },
            .{ "waiting_reply", .waiting_reply },
            .{ "waiting_worker", .waiting_worker },
            .{ "waiting_children", .waiting_children },
            .{ "waiting_timer", .waiting_timer },
            .{ "retrying_provider", .retrying_provider },
            .{ "stalled", .stalled },
            .{ "needs_answer", .needs_answer },
            .{ "reported_blocked", .reported_blocked },
            .{ "issues", .issues },
            .{ "provider", .provider },
            .{ "provider_failed", .provider },
            .{ "limit", .limit },
        });
        return map.get(raw) orelse .none;
    }
};

/// Closed set of worktree cleanup lifecycle phases.
pub const CleanupPhase = enum(u8) {
    none,
    pending,
    waiting,
    active,

    pub fn parse(raw: []const u8) CleanupPhase {
        if (raw.len == 0) return .none;
        const map = std.StaticStringMap(CleanupPhase).initComptime(.{
            .{ "cleanup_pending", .pending },
            .{ "cleaning", .pending },
            .{ "cleanup_waiting", .waiting },
            .{ "cleanup_active", .active },
            .{ "cleaning_up", .active },
        });
        return map.get(raw) orelse .none;
    }
};

/// Closed set of what holds a worker (the wire's `held_by`, server/src/workers/info.zig:40).
pub const HeldBy = enum(u8) {
    none,
    global,
    session,
    tree,
    limit,
    user,
    lock,

    pub fn parse(raw: []const u8) HeldBy {
        if (raw.len == 0) return .none;
        return std.meta.stringToEnum(HeldBy, raw) orelse .none;
    }
};

/// Closed set of cost accounting confidence states for worker stats.
pub const CostKind = enum(u8) { unknown, reported, estimated };

/// Read-only view of worker metrics and lifecycle facts for status, activity, detail, and cards.
pub const Snapshot = struct {
    kind: WorkerKind = .ymir,
    state: worker_tabs.State = .running,
    role: WorkerRole = .unknown,
    specialty: WorkerSpecialty = .unknown,
    agent: []const u8 = "",
    activity: Activity = .unknown,
    reason: Reason = .none,
    cleanup: CleanupPhase = .none,
    needs_you: bool = false,
    paused: bool = false,
    model: []const u8 = "",
    thinking: []const u8 = "",
    input: i64 = 0,
    output: i64 = 0,
    cost: f64 = 0,
    cost_kind: CostKind = .unknown,
    /// The cost's split; all zero when it is not known.
    input_usd: f64 = 0,
    output_usd: f64 = 0,
    cache_read_usd: f64 = 0,
    cache_write_usd: f64 = 0,
    ctx_tokens: i64 = 0,
    ctx_window: i64 = 0,

    pub fn is_cleaning(s: Snapshot) bool {
        return s.cleanup != .none;
    }

    pub fn cleanup_active(s: Snapshot) bool {
        return s.cleanup == .active;
    }

    pub fn cleanup_waiting(s: Snapshot) bool {
        return s.cleanup == .waiting;
    }

    pub fn is_queued(s: Snapshot) bool {
        return s.state == .queued;
    }

    pub fn is_sleeping(s: Snapshot) bool {
        return s.state == .sleeping;
    }

    pub fn is_failed(s: Snapshot) bool {
        return s.state == .failed or s.state == .died;
    }
};

pub const STATUS_BYTES_MAX = 128;
pub const STATS_BYTES_MAX = 256;
pub const METADATA_BYTES_MAX = 128;
pub const TOKEN_BYTES_MAX = 32;
pub const TIP_BYTES_MAX = 512;
pub const MODEL_LABEL_BYTES_MAX = 192;

/// Name the reason a worker needs attention, or "" for none.
pub fn worker_reason_text(reason: Reason) []const u8 {
    return switch (reason) {
        .none => "",
        .no_report => "No report",
        .report_nudge => "Asked to report",
        .waiting_lock => "Waiting for a lock",
        .waiting_message => "Waiting on a message",
        .waiting_reply => "Waiting on a reply",
        .waiting_worker => "Waiting on a worker",
        .waiting_children => "Waiting on children",
        .waiting_timer => "Waiting on a timer",
        .retrying_provider => "Retrying",
        .stalled => "Stalled",
        .needs_answer => "Needs an answer",
        .reported_blocked => "Reported blocked",
        .issues => "Issues",
        .provider => "Provider failed",
        .limit => "Limit reached",
    };
}

/// Name worker lifecycle and cleanup state.
pub fn worker_state_text(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    const base = snapshot.state.caption();
    if (snapshot.cleanup_active()) {
        return std.mem.print(buffer, "{s} · Cleaning up", .{base}) catch base;
    }
    if (snapshot.cleanup_waiting()) {
        if (snapshot.needs_you) {
            return std.mem.print(
                buffer,
                "{s} · Cleanup pending · Awaiting cleanup",
                .{base},
            ) catch base;
        }
        return std.mem.print(buffer, "{s} · Cleanup pending", .{base}) catch base;
    }
    if (snapshot.paused) return "Paused (app quit)";
    if (snapshot.is_sleeping()) return "Waiting";
    if (snapshot.is_queued()) return "Queued";
    if (snapshot.needs_you) return "Awaiting cleanup";
    return base;
}

/// Show a worker state and its attention reason when not in active/waiting cleanup.
pub fn worker_status_text(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    var base_buf: [STATUS_BYTES_MAX]u8 = undefined;
    const base = worker_state_text(snapshot, &base_buf);
    const note = worker_reason_text(snapshot.reason);
    if (note.len > 0 and !snapshot.cleanup_active() and !snapshot.cleanup_waiting()) {
        if (snapshot.is_sleeping() and std.mem.startsWith(u8, note, "Waiting ")) {
            @memcpy(buffer[0..note.len], note);
            return buffer[0..note.len];
        }
        return std.mem.print(buffer, "{s} · {s}", .{ base, note }) catch base;
    }
    @memcpy(buffer[0..base.len], base);
    return buffer[0..base.len];
}

/// Report current activity with lifecycle overrides
/// (running phase, cleanup, pause, wait, terminal).
pub fn worker_activity_text(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    if (snapshot.needs_you or snapshot.is_failed() or snapshot.state == .cancelled) {
        return worker_status_text(snapshot, buffer);
    }
    if (snapshot.is_cleaning()) {
        return if (snapshot.cleanup_active()) "Cleaning up" else "Cleanup pending";
    }
    if (snapshot.paused) return "Paused (app quit)";
    if (snapshot.is_queued() or snapshot.is_sleeping()) return "Waiting";
    if (snapshot.state != .running) return worker_status_text(snapshot, buffer);
    return switch (snapshot.activity) {
        .requesting => "Requesting",
        .thinking => "Thinking",
        .writing => "Writing",
        .tool => "Running tool",
        .waiting => "Waiting",
        .approval => "Waiting for approval",
        .retry => "Retrying",
        .unknown => snapshot.state.caption(),
    };
}

/// The net that started a worker, as its row and its tab name it.
pub const NetFacts = struct {
    name: []const u8,
    /// The transition whose worker operation started the run.
    at: []const u8,
    state: wire.NetRunState,
    /// Why the net failed; "": no failure.
    reason: []const u8 = "",
};

/// What a worker does now: the facts of its "now" line and its detail line.
pub const NowFacts = struct {
    snapshot: Snapshot,
    /// The call of the running tool; "": none.
    tool_call: []const u8 = "",
    tool_elapsed_s: u64 = 0,
    /// What holds a queued or waiting worker; "": nothing named.
    held: []const u8 = "",
    /// Why a worker reported blocked; "": none.
    blocked_reason: []const u8 = "",
    step: u32 = 0,
    step_title: []const u8 = "",
    net: ?NetFacts = null,
};

pub const NOW_BYTES_MAX = 320;

/// The "now" line (activity or state, with what holds or blocks the worker) and the detail
/// line (the plan step and the net).
pub const Now = struct {
    line: []const u8 = "",
    detail: []const u8 = "",
    /// The line names a running tool or what holds/blocks the worker, not only its state.
    live: bool = false,
    /// True when the worker's driving net is in `failed` state.
    net_failed: bool = false,
    /// What the line says the worker does: the icon before the line.
    kind: ActivityKind = .none,
};

pub const NowBuffers = struct {
    line: [NOW_BYTES_MAX]u8 = undefined,
    call: [NOW_BYTES_MAX]u8 = undefined,
    status: [STATUS_BYTES_MAX]u8 = undefined,
    detail: [NOW_BYTES_MAX]u8 = undefined,
};

/// Say what a worker does now. A failure, a cleanup, a pause or a reason comes first; then the
/// running tool with its seconds; then what holds a queued or waiting worker; then the activity.
pub fn worker_now(facts: NowFacts, buffers: *NowBuffers) Now {
    var now: Now = .{
        .detail = now_detail(facts, &buffers.detail),
        .net_failed = if (facts.net) |n| n.state == .failed else false,
    };
    const snapshot = facts.snapshot;
    if (snapshot.needs_you or snapshot.is_cleaning() or snapshot.paused) {
        now.line = worker_status_text(snapshot, &buffers.status);
    } else if (snapshot.reason == .reported_blocked and facts.blocked_reason.len > 0) {
        now.live = true;
        now.line = std.mem.print(&buffers.line, "Blocked · {s}", .{
            facts.blocked_reason,
        }) catch "Reported blocked";
    } else if (snapshot.reason != .none) {
        now.line = worker_status_text(snapshot, &buffers.status);
    } else if (facts.tool_call.len > 0) {
        const call = call_text(facts.tool_call, &buffers.call);
        now.live = true;
        now.kind = call_kind(facts.tool_call);
        now.line = std.mem.print(&buffers.line, "{d}s · {s}", .{
            facts.tool_elapsed_s, call,
        }) catch call;
    } else if (facts.held.len > 0 and (snapshot.is_queued() or snapshot.is_sleeping())) {
        const base = if (snapshot.is_queued()) "Queued" else "Waiting";
        now.live = true;
        now.kind = .waiting;
        now.line = std.mem.print(&buffers.line, "{s} · {s}", .{ base, facts.held }) catch base;
    } else {
        now.kind = state_activity_kind(snapshot);
        now.line = worker_activity_text(snapshot, &buffers.status);
    }
    return now;
}

/// What a worker's live line says it does, for the icon before the line. One kind per icon
/// that a reader tells apart at a glance; a command or a tool that fits no other kind is
/// `shell` or `tool`.
pub const ActivityKind = enum(u8) {
    /// No icon: a state line (failed, done, paused, cleaning up, blocked).
    none,
    /// A build or a type check: `zig build`, `make`, `cargo build`, the `check` tool.
    build,
    /// A test run: `zig build test`, `cargo test`, `pytest`, the `tests` tool.
    test_run,
    /// A search or a read: `rg`, `grep`, `find`, `ls`, the `read` and `grep` tools.
    search,
    /// A file change: the `edit` and `write` tools.
    edit,
    /// Version control: `git`, `jj`, `gh`.
    git,
    /// The network or the web: `curl`, `wget`, the web tools.
    web,
    /// Another shell command.
    shell,
    /// Another tool.
    tool,
    /// Queued, sleeping, held, or waiting for an approval or a retry.
    waiting,
    /// Model work: requesting, thinking, writing.
    thinking,

    pub fn icon(kind: ActivityKind) Icon {
        return switch (kind) {
            .none => .none,
            .build => .hammer,
            .test_run => .flask_conical,
            .search => .search,
            .edit => .pencil,
            .git => .git_branch,
            .web => .globe,
            .shell => .terminal,
            .tool => .wrench,
            .waiting => .clock,
            .thinking => .brain,
        };
    }
};

/// The kind of a line with no running tool, from the worker's state and phase.
pub fn state_activity_kind(snapshot: Snapshot) ActivityKind {
    if (snapshot.needs_you or snapshot.is_failed() or snapshot.state == .cancelled) return .none;
    if (snapshot.is_cleaning() or snapshot.paused) return .none;
    if (snapshot.is_queued() or snapshot.is_sleeping()) return .waiting;
    if (snapshot.state != .running) return .none;
    return switch (snapshot.activity) {
        .requesting, .thinking, .writing => .thinking,
        .tool => .tool,
        .waiting, .approval, .retry => .waiting,
        .unknown => .none,
    };
}

/// The tools whose kind their name gives, for a call that is only a tool's name.
const TOOL_KINDS = std.StaticStringMap(ActivityKind).initComptime(.{
    .{ "bash", .shell },
    .{ "read", .search },
    .{ "grep", .search },
    .{ "find", .search },
    .{ "ls", .search },
    .{ "glob", .search },
    .{ "scout", .search },
    .{ "lsp", .search },
    .{ "edit", .edit },
    .{ "write", .edit },
    .{ "apply_patch", .edit },
    .{ "check", .build },
    .{ "tests", .test_run },
    .{ "gate", .test_run },
    .{ "git", .git },
    .{ "web_fetch", .web },
    .{ "web_search", .web },
    .{ "fetch", .web },
    .{ "wait", .waiting },
});

/// The kind of a running call, as the host sends it: a tool's JSON arguments (often cut
/// short), a command line, or a tool's name. JSON arguments name their kind by their keys: a
/// command, an edit (`oldText`, `newText`, `content`), a url, a pattern or query, a path.
pub fn call_kind(call: []const u8) ActivityKind {
    const trimmed = std.mem.trim(u8, call, " \t");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        var buffer: [NOW_BYTES_MAX]u8 = undefined;
        if (json_string(trimmed, "command", &buffer)) |command| return command_kind(command);
        if (json_string(trimmed, "cmd", &buffer)) |command| return command_kind(command);
        if (json_string(trimmed, "oldText", &buffer) != null) return .edit;
        if (json_string(trimmed, "newText", &buffer) != null) return .edit;
        if (json_string(trimmed, "content", &buffer) != null) return .edit;
        if (json_string(trimmed, "url", &buffer) != null) return .web;
        if (json_string(trimmed, "pattern", &buffer) != null) return .search;
        if (json_string(trimmed, "query", &buffer) != null) return .search;
        if (json_string(trimmed, "path", &buffer) != null) return .search;
        return .tool;
    }
    if (std.mem.findAny(u8, trimmed, " \t") == null) {
        if (TOOL_KINDS.get(trimmed)) |kind| return kind;
    }
    return command_kind(trimmed);
}

/// The programs whose kind their name gives, with how their next word changes it.
const Program = enum { builder, task_runner, package_runner, tester, searcher, vcs, fetcher };

const PROGRAMS = std.StaticStringMap(Program).initComptime(.{
    .{ "zig", .builder },
    .{ "cargo", .builder },
    .{ "go", .builder },
    .{ "swift", .builder },
    .{ "dotnet", .builder },
    .{ "make", .task_runner },
    .{ "ninja", .task_runner },
    .{ "cmake", .task_runner },
    .{ "bazel", .task_runner },
    .{ "gradle", .task_runner },
    .{ "mvn", .task_runner },
    .{ "npm", .package_runner },
    .{ "pnpm", .package_runner },
    .{ "yarn", .package_runner },
    .{ "bun", .package_runner },
    .{ "pytest", .tester },
    .{ "jest", .tester },
    .{ "vitest", .tester },
    .{ "rg", .searcher },
    .{ "grep", .searcher },
    .{ "find", .searcher },
    .{ "fd", .searcher },
    .{ "ls", .searcher },
    .{ "cat", .searcher },
    .{ "head", .searcher },
    .{ "tail", .searcher },
    .{ "wc", .searcher },
    .{ "git", .vcs },
    .{ "jj", .vcs },
    .{ "gh", .vcs },
    .{ "curl", .fetcher },
    .{ "wget", .fetcher },
});

/// The words of a command line that `command_kind` reads.
const COMMAND_WORDS_MAX = 16;

/// The kind of a shell command line: its program (after `VAR=value` words, a leading
/// `cd DIR &&` and a wrapper such as `env` or `time`) and, for a build tool, its subcommand.
pub fn command_kind(command: []const u8) ActivityKind {
    var words: [COMMAND_WORDS_MAX][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, command, " \t");
    while (it.next()) |word| {
        if (count == words.len) break;
        words[count] = word;
        count += 1;
    }
    var first: usize = 0;
    while (first < count) {
        const word = words[first];
        if (std.mem.eql(u8, word, "cd")) {
            // Skip to the word after the next `&&` or `;`.
            var next = first + 1;
            while (next < count and !std.mem.eql(u8, words[next], "&&") and
                !std.mem.eql(u8, words[next], ";")) next += 1;
            first = next + 1;
        } else if (std.mem.findScalar(u8, word, '=') != null or std.mem.eql(u8, word, "env") or
            std.mem.eql(u8, word, "time") or std.mem.eql(u8, word, "sudo"))
        {
            first += 1;
        } else break;
    }
    if (first >= count) return .shell;
    const path = words[first];
    const name = path[if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0..];
    const rest = words[first + 1 .. count];
    const program = PROGRAMS.get(name) orelse return .shell;
    return switch (program) {
        .searcher => .search,
        .vcs => .git,
        .fetcher => .web,
        .tester => .test_run,
        .task_runner => if (has_word(rest, "test") or has_word(rest, "check"))
            .test_run
        else
            .build,
        .builder => builder_kind(rest),
        .package_runner => if (has_word(rest, "test")) .test_run else if (has_word(rest, "build"))
            .build
        else
            .shell,
    };
}

/// `zig build test`, `cargo test` and `go test` run tests; `build`, `check` and `install`
/// build; other subcommands (`zig fmt`, `cargo run`) are plain shell commands.
fn builder_kind(rest: []const []const u8) ActivityKind {
    if (rest.len == 0) return .shell;
    if (std.mem.eql(u8, rest[0], "test")) return .test_run;
    const builds = std.mem.eql(u8, rest[0], "build") or std.mem.eql(u8, rest[0], "check") or
        std.mem.eql(u8, rest[0], "install");
    if (!builds) return .shell;
    return if (has_word(rest[1..], "test")) .test_run else .build;
}

fn has_word(words: []const []const u8, word: []const u8) bool {
    for (words) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return false;
}

/// The argument keys whose text names a call, in the order a line prefers them.
const CALL_KEYS = [_][]const u8{
    "command", "cmd", "pattern", "query", "url", "path", "file_path", "code",
};

/// The text of a running call for its line. A call that is a tool's JSON arguments (often cut
/// at its first 120 bytes) shows the first line of its command, pattern, query, url, path or
/// code; with none of them, "Running tool" (the host sends the tool's name only for a tool
/// with no arguments). Any other call (a command line, a tool's name) shows as it is.
pub fn call_text(call: []const u8, buffer: *[NOW_BYTES_MAX]u8) []const u8 {
    const trimmed = std.mem.trim(u8, call, " \t");
    if (trimmed.len == 0 or trimmed[0] != '{') return trimmed;
    for (CALL_KEYS) |key| {
        const value = json_string(trimmed, key, buffer) orelse continue;
        if (value.len > 0) return value;
    }
    return "Running tool";
}

/// The first line of the string value of `key` in the JSON object text `json`, decoded into
/// `buffer`; null when the key has no string value. A value cut short (by the call's byte
/// limit, by its first line end or by `buffer`) ends in "…".
fn json_string(json: []const u8, key: []const u8, buffer: *[NOW_BYTES_MAX]u8) ?[]const u8 {
    var from: usize = 0;
    const start = while (std.mem.findPos(u8, json, from, key)) |at| {
        from = at + 1;
        // The key is a quoted name after `{` or `,`, followed by `:` and a string.
        if (at == 0 or json[at - 1] != '"') continue;
        const before = std.mem.trimEnd(u8, json[0 .. at - 1], " \t");
        if (before.len == 0) continue;
        const opener = before[before.len - 1];
        if (opener != '{' and opener != ',') continue;
        const close = at + key.len;
        if (close >= json.len or json[close] != '"') continue;
        const after = std.mem.trimStart(u8, json[close + 1 ..], " \t");
        if (after.len == 0 or after[0] != ':') continue;
        const value = std.mem.trimStart(u8, after[1..], " \t");
        if (value.len == 0 or value[0] != '"') continue;
        break json.len - value.len + 1;
    } else return null;
    const ELLIPSIS = "…";
    const room = buffer.len - ELLIPSIS.len;
    var len: usize = 0;
    var i = start;
    const whole = while (i < json.len) {
        const byte = json[i];
        if (byte == '"') break true;
        if (len == room) break false;
        if (byte != '\\') {
            buffer[len] = byte;
            len += 1;
            i += 1;
            continue;
        }
        if (i + 1 >= json.len) break false;
        const escaped = json[i + 1];
        i += 2;
        switch (escaped) {
            'n', 'r' => break false,
            't' => buffer[len] = ' ',
            'u' => {
                // A \u escape becomes "?": a line shows no control text, and a cut one stops.
                if (i + 4 > json.len) break false;
                i += 4;
                buffer[len] = '?';
            },
            else => buffer[len] = escaped,
        }
        len += 1;
    } else false;
    // Keep whole characters: a cut can split a multibyte one.
    while (len > 0 and buffer[len - 1] & 0xC0 == 0x80) len -= 1;
    if (len > 0 and buffer[len - 1] & 0x80 != 0 and !whole) len -= 1;
    const text = std.mem.trim(u8, buffer[0..len], " ");
    if (whole) return text;
    const end = @intFromPtr(text.ptr) - @intFromPtr(buffer) + text.len;
    @memcpy(buffer[end..][0..ELLIPSIS.len], ELLIPSIS);
    return buffer[@intFromPtr(text.ptr) - @intFromPtr(buffer) ..][0 .. text.len + ELLIPSIS.len];
}

fn now_detail(facts: NowFacts, buffer: *[NOW_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    if (facts.step > 0) {
        w.print("Step {d}", .{facts.step}) catch return w.buffered();
        if (facts.step_title.len > 0) {
            w.print(": {s}", .{facts.step_title}) catch return w.buffered();
        }
    } else if (facts.step_title.len > 0) {
        w.writeAll(facts.step_title) catch return w.buffered();
    }
    const net = facts.net orelse return w.buffered();
    if (w.buffered().len > 0) w.writeAll(" · ") catch return w.buffered();
    if (net.name.len > 0) {
        w.print("Net {s}", .{net.name}) catch return w.buffered();
    } else {
        w.writeAll("Net") catch return w.buffered();
    }
    if (net.at.len > 0) w.print(" at {s}", .{net.at}) catch return w.buffered();
    w.print(" · {t}", .{net.state}) catch return w.buffered();
    if (net.reason.len > 0) w.print(": {s}", .{net.reason}) catch return w.buffered();
    return w.buffered();
}

/// Show model work only for a running eligible Ymir worker. Terminal and unknown phases clear it.
pub fn worker_footer_activity(snapshot: Snapshot, buffer: *[STATUS_BYTES_MAX]u8) []const u8 {
    if (snapshot.kind != .ymir or snapshot.state != .running or snapshot.is_sleeping() or
        snapshot.is_queued() or snapshot.needs_you or snapshot.is_cleaning() or snapshot.paused)
    {
        return "";
    }
    return switch (snapshot.activity) {
        .thinking => "Thinking",
        .writing, .tool => "Working",
        .requesting, .waiting, .approval, .retry => worker_activity_text(snapshot, buffer),
        .unknown => "",
    };
}

/// Symmetric footer slots: keep activity centered even when usage and model have unequal widths.
pub const FooterSlots = struct {
    usage: Rect,
    activity: Rect,
    model: Rect,
};

pub fn worker_footer_slots(row: Rect, activity_width: f32, scale: f32) FooterSlots {
    var activity = row;
    activity.width = @min(@max(0, activity_width), row.width * 0.4);
    activity.x = row.x + (row.width - activity.width) / 2;
    const separation = @min(8 * scale, @max(0, (row.width - activity.width) / 4));
    var usage = row;
    usage.width = @max(0, activity.x - row.x - separation);
    var model = row;
    model.x = activity.x + activity.width + separation;
    model.width = @max(0, row.x + row.width - model.x);
    return .{ .usage = usage, .activity = activity, .model = model };
}

/// Logical px between the worker status row's ink and the edge below it, and between its ink
/// and the end of the timeline above it (src/gui/app_statusrow.odin:141).
pub const WSTATUS_GAP_PX = 10;

/// The worker status row's vertical band: the space above its line, the line, the space below.
pub const StatusBand = struct {
    above: f32 = 0,
    line: f32 = 0,
    below: f32 = 0,

    pub fn height(band: StatusBand) f32 {
        return band.above + band.line + band.below;
    }
};

/// One gap from the edge below to the row's ink, and one from its ink up to the timeline; a
/// renderer with no ink band uses the line box (src/gui/app_statusrow.odin:95-99, 128).
pub fn worker_status_band(ctx: *const Context, width: f32) StatusBand {
    const line = ctx.metrics.line;
    const gap = WSTATUS_GAP_PX * line / 20;
    const ink = ctx.cap_ink(.small, .{ .width = width, .height = line }) orelse
        ymui.context.InkBand{ .top = 0, .bottom = line };
    return .{
        .above = @max(0, gap - ink.top),
        .line = line,
        .below = @max(0, gap - (line - ink.bottom)),
    };
}

/// The worker view's status row, read-only, where a session's composer sits: the usage
/// ({ctx} {tokens} {cost}) on the left with its hover, the live activity centered, the model
/// and thinking level on the right, its ellipsis anchored right, with its hover
/// (src/gui/app_statusrow.odin:86-129).
pub fn draw_worker_status_row(
    ctx: *Context,
    snapshot: Snapshot,
    width: f32,
) DrawError!void {
    const line = ctx.metrics.line;
    var activity_buf: [STATUS_BYTES_MAX]u8 = undefined;
    const activity = worker_footer_activity(snapshot, &activity_buf);
    const activity_width = if (activity.len > 0) ctx.text_size(.small, activity).width else 0;
    const slots = worker_footer_slots(
        .{ .width = width, .height = line },
        activity_width,
        line / 20,
    );
    const status = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).tag("worker_status")
        .w(.{ .fixed = width }).h(.{ .fixed = line }).items_center());
    defer status.end(ctx);
    const usage_id = try ctx.make_id(@src(), .none);
    const usage = try elements.open(ctx).begin_and_close(ctx, div().with_id(usage_id)
        .tag("worker_status_usage").w(.{ .fixed = slots.usage.width }).h(.{ .fixed = line })
        .gap(.sm).items_center().overflow_x_hidden());
    try draw_worker_usage(ctx, snapshot);
    usage.end(ctx);
    if (slots.usage.width > 0) {
        var tip_buf: [TIP_BYTES_MAX]u8 = undefined;
        try ymui.Tooltip.new(usage_id)
            .text(worker_status_tip(snapshot, &tip_buf))
            .side(.above)
            .show(ctx);
    }
    try kit.Gap.put_w(ctx, @src(), slots.activity.x - slots.usage.width);
    const status_activity = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("worker_status_activity").w(.{ .fixed = slots.activity.width }).h(.{ .fixed = line }));
    const activity_slot: Rect = .{ .width = slots.activity.width, .height = line };
    try worker_center_label(ctx, activity_slot, activity, .small, .muted);
    status_activity.end(ctx);
    try kit.Gap.put_w(ctx, @src(), slots.model.x - slots.activity.x - slots.activity.width);
    var label_buf: [MODEL_LABEL_BYTES_MAX]u8 = undefined;
    const label = worker_model_label(snapshot, &label_buf);
    var fit_buf: [MODEL_LABEL_BYTES_MAX + 8]u8 = undefined;
    const fitted = worker_chrome_fit(ctx, label, .small, slots.model.width, &fit_buf);
    const model_id = try ctx.make_id(@src(), .none);
    const model = try elements.open(ctx).begin_and_close(ctx, div().with_id(model_id)
        .tag("worker_status_model").w(.{ .fixed = slots.model.width }).h(.{ .fixed = line })
        .justify_end().items_center().overflow_x_hidden());
    if (fitted.len > 0) {
        _ = try ymui.label(ctx, @src(), fitted, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    model.end(ctx);
    if (slots.model.width > 0 and label.len > 0) try ymui.Tooltip.new(model_id)
        .text(label)
        .side(.above)
        .show(ctx);
}

/// The usage fields of a worker: the context ring and "42% · 84k/200k" when both counts are
/// known, "↑12k" "↓1.1k", then the known cost (src/gui/app_statusrow.odin:178-198).
fn draw_worker_usage(ctx: *Context, snapshot: Snapshot) DrawError!void {
    const small: ymui.element.LabelOptions = .{ .role = .small, .color = .muted, .wrap = .none };
    if (snapshot.ctx_window > 0 and snapshot.ctx_tokens > 0) {
        const tokens: f64 = @floatFromInt(snapshot.ctx_tokens);
        const window: f64 = @floatFromInt(snapshot.ctx_window);
        const share = 100 * tokens / window;
        const percent: i128 = @intFromFloat(@round(share));
        var used_buf: [TOKEN_BYTES_MAX]u8 = undefined;
        var window_buf: [TOKEN_BYTES_MAX]u8 = undefined;
        var text_buf: [3 * TOKEN_BYTES_MAX]u8 = undefined;
        const text = std.mem.print(&text_buf, "{d}% · {s}/{s}", .{
            percent,
            fmt_tokens(snapshot.ctx_tokens, &used_buf),
            fmt_tokens(snapshot.ctx_window, &window_buf),
        }) catch unreachable;
        try status_file.draw_context_ring(ctx, share, text);
    }
    var count_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    var text_buf: [TOKEN_BYTES_MAX + 4]u8 = undefined;
    if (snapshot.input > 0) {
        const count = fmt_tokens(snapshot.input, &count_buf);
        const text = std.mem.print(&text_buf, "↑{s}", .{count}) catch unreachable;
        _ = try ymui.label(ctx, @src(), text, small);
    }
    if (snapshot.output > 0) {
        const count = fmt_tokens(snapshot.output, &count_buf);
        const text = std.mem.print(&text_buf, "↓{s}", .{count}) catch unreachable;
        _ = try ymui.label(ctx, @src(), text, small);
    }
    const cost = cost_amount(snapshot.cost_kind, snapshot.cost, &count_buf);
    if (cost.len > 0) _ = try ymui.label(ctx, @src(), cost, small);
}

/// Fit text inside a bounded width using the shared sidebar ellipsizer.
pub fn worker_chrome_fit(
    ctx: *const Context,
    text: []const u8,
    role: TextRole,
    width: f32,
    buffer: []u8,
) []const u8 {
    if (width <= 0) return "";
    return @import("sidebar.zig").fit_text(ctx, role, text, width, buffer);
}

/// Draw centered fitted worker text in `slot` and attach an above tooltip when truncated.
pub fn worker_center_label(
    ctx: *Context,
    slot: Rect,
    text: []const u8,
    role: TextRole,
    color: ColorToken,
) ymui.context.Error!void {
    if (slot.width <= 0 or text.len == 0) return;
    var buf: [256]u8 = undefined;
    const fitted = worker_chrome_fit(ctx, text, role, slot.width, &buf);
    const id = try ctx.make_id(@src(), .none);
    const box = try elements.open(ctx).begin_and_close(ctx, div().with_id(id)
        .w(.{ .fixed = slot.width }).h(if (slot.height > 0) .{ .fixed = slot.height } else .fit)
        .justify_center().items_center().overflow_x_hidden());
    _ = try ymui.label(ctx, @src(), fitted, .{
        .role = role,
        .color = color,
        .wrap = .none,
    });
    box.end(ctx);
    if (!std.mem.eql(u8, fitted, text)) {
        try ymui.Tooltip.new(id).text(text).side(.above).show(ctx);
    }
}

/// The icon of a worker's role, in its sidebar row and its tab (user decision 2026-12-04,
/// lesson 205): supervisor `workflow`, worker `diamond`, reviewer `eye`, oracle `glasses`.
/// The shape names the role; the status changes only its color.
pub fn worker_role_icon(role: WorkerRole, specialty: WorkerSpecialty) Icon {
    return switch (role) {
        .supervisor => .workflow,
        .oracle => .glasses,
        .worker, .unknown => if (specialty == .review) .eye else .diamond,
    };
}

/// Build the worker role / specialty / agent metadata label shown on hover cards and tabs.
pub fn worker_metadata_label(snapshot: Snapshot, buffer: *[METADATA_BYTES_MAX]u8) []const u8 {
    if (snapshot.role == .unknown) {
        return if (snapshot.agent.len > 0) snapshot.agent else "Worker";
    }
    var len: usize = 0;
    const parts = [_][]const u8{
        snapshot.role.tag(),
        snapshot.specialty.tag(),
        snapshot.agent,
    };
    for (parts) |part| {
        if (part.len == 0) continue;
        if (len > 0) {
            if (len + " · ".len > buffer.len) break;
            @memcpy(buffer[len..][0.." · ".len], " · ");
            len += " · ".len;
        }
        const take = @min(part.len, buffer.len - len);
        @memcpy(buffer[len..][0..take], part[0..take]);
        len += take;
    }
    return buffer[0..len];
}

/// Format a token count compactly: "50", "1k", "1.1k", "12k", "1.2M".
pub fn fmt_tokens(count: i64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    if (count < 0) return "0";
    if (count < 1000) return std.mem.print(buffer, "{d}", .{count}) catch "0";
    if (count < 10_000) {
        const tenths = @divTrunc(count, 100);
        if (@rem(tenths, 10) == 0) {
            return std.mem.print(buffer, "{d}k", .{@divTrunc(tenths, 10)}) catch "0";
        }
        return std.mem.print(
            buffer,
            "{d}.{d}k",
            .{ @divTrunc(tenths, 10), @rem(tenths, 10) },
        ) catch "0";
    }
    if (count < 1_000_000) {
        return std.mem.print(buffer, "{d}k", .{@divTrunc(count, 1000)}) catch "0";
    }
    const tenths = @divTrunc(count, 100_000);
    if (@rem(tenths, 10) == 0) {
        return std.mem.print(buffer, "{d}M", .{@divTrunc(tenths, 10)}) catch "0";
    }
    return std.mem.print(
        buffer,
        "{d}.{d}M",
        .{ @divTrunc(tenths, 10), @rem(tenths, 10) },
    ) catch "0";
}

/// Format a dollar cost with its accounting confidence.
pub fn cost_text(kind: CostKind, amount: f64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    const prefix = switch (kind) {
        .unknown => return "cost unknown",
        .reported => "reported ",
        .estimated => "estimated ",
    };
    if (amount > 0 and amount < 0.01) {
        return std.mem.print(buffer, "{s}<$0.01", .{prefix}) catch "cost unknown";
    }
    return std.mem.print(buffer, "{s}${d:.2}", .{ prefix, amount }) catch "cost unknown";
}

/// The status row's short cost: the known total alone, "$1.37"; "" when nothing is known
/// (src/spend/cost.odin:54).
pub fn cost_amount(kind: CostKind, amount: f64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    if (kind == .unknown) return "";
    return usd_text(amount, buffer);
}

fn usd_text(amount: f64, buffer: *[TOKEN_BYTES_MAX]u8) []const u8 {
    if (amount > 0 and amount < 0.005) return "<$0.01";
    return std.mem.print(buffer, "${d:.2}", .{amount}) catch "$?";
}

/// "input $0.01 · output $1.20 · cache read $1.50 · cache write $0.50", the cache parts only
/// when nonzero; "" when the split does not make the whole total (src/spend/cost.odin:62).
fn cost_split_text(snapshot: Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const split = snapshot.input_usd + snapshot.output_usd + snapshot.cache_read_usd +
        snapshot.cache_write_usd;
    const total = snapshot.cost;
    if (split <= 0 or @abs(split - total) > 1e-6 * @max(total, 1)) return;
    var a: [TOKEN_BYTES_MAX]u8 = undefined;
    var b: [TOKEN_BYTES_MAX]u8 = undefined;
    try w.print("\ninput {s} · output {s}", .{
        usd_text(snapshot.input_usd, &a),
        usd_text(snapshot.output_usd, &b),
    });
    if (snapshot.cache_read_usd > 0) {
        try w.print(" · cache read {s}", .{usd_text(snapshot.cache_read_usd, &a)});
    }
    if (snapshot.cache_write_usd > 0) {
        try w.print(" · cache write {s}", .{usd_text(snapshot.cache_write_usd, &a)});
    }
}

/// The worker status row's hover, in the row's order: context, tokens, then the cost's total
/// and its split when known (src/gui/app_statusrow.odin:132-139).
pub fn worker_status_tip(snapshot: Snapshot, buffer: *[TIP_BYTES_MAX]u8) []const u8 {
    var w: std.Io.Writer = .fixed(buffer);
    write_tip(snapshot, &w) catch {};
    return w.buffered();
}

fn write_tip(snapshot: Snapshot, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("Context: ");
    if (snapshot.ctx_tokens > 0) {
        try w.print("{d}", .{snapshot.ctx_tokens});
    } else try w.writeAll("Unknown");
    try w.writeAll(" / ");
    if (snapshot.ctx_window > 0) {
        try w.print("{d}", .{snapshot.ctx_window});
    } else try w.writeAll("Unknown");
    var cost_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    try w.print("\nTokens: {d}\nInput: {d} · Output: {d}\nAnswer cost: {s} " ++
        "(excludes summaries and keepwarm)", .{
        snapshot.input + snapshot.output,
        snapshot.input,
        snapshot.output,
        cost_text(snapshot.cost_kind, snapshot.cost, &cost_buf),
    });
    try cost_split_text(snapshot, w);
}

/// What a worker's model is called: its id without the provider; a Ymir run without one runs
/// its agent's default. "" = not known (src/agent/worker_stats.odin:268).
pub fn worker_model_text(snapshot: Snapshot) []const u8 {
    if (snapshot.model.len > 0) return short_model_name(snapshot.model);
    return if (snapshot.kind == .ymir) "default" else "";
}

/// Its thinking value when it is not adaptive, "" else (src/agent/worker_stats.odin:274).
pub fn worker_thinking_text(snapshot: Snapshot) []const u8 {
    return if (std.mem.eql(u8, snapshot.thinking, "adaptive")) "" else snapshot.thinking;
}

/// "model · thinking", or the part that is known (src/gui/app_statusrow.odin:107-108).
pub fn worker_model_label(snapshot: Snapshot, buffer: *[MODEL_LABEL_BYTES_MAX]u8) []const u8 {
    const model = worker_model_text(snapshot);
    const thinking = worker_thinking_text(snapshot);
    if (thinking.len == 0) return model;
    if (model.len == 0) return thinking;
    return std.mem.print(buffer, "{s} · {s}", .{ model, thinking }) catch model;
}

/// Strip the provider prefix from "provider/model-id" for compact display.
pub fn short_model_name(model: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, model, '/')) |slash| {
        if (slash + 1 < model.len) return model[slash + 1 ..];
    }
    return model;
}

/// Build the sidebar hover card stats line: "model · cost · ctx 38% · 12k in / 1.1k out".
pub fn worker_stats_line(snapshot: Snapshot, buffer: *[STATS_BYTES_MAX]u8) []const u8 {
    var len: usize = 0;
    const append_part = struct {
        fn push(out: *[STATS_BYTES_MAX]u8, cur: *usize, part: []const u8) void {
            if (part.len == 0) return;
            if (cur.* > 0) {
                if (cur.* + " · ".len > out.len) return;
                @memcpy(out[cur.*..][0.." · ".len], " · ");
                cur.* += " · ".len;
            }
            const take = @min(part.len, out.len - cur.*);
            @memcpy(out[cur.*..][0..take], part[0..take]);
            cur.* += take;
        }
    }.push;

    const model_text = if (snapshot.model.len > 0)
        short_model_name(snapshot.model)
    else if (snapshot.kind == .ymir)
        "default"
    else
        "";
    append_part(buffer, &len, model_text);

    if (snapshot.thinking.len > 0 and !std.mem.eql(u8, snapshot.thinking, "adaptive")) {
        append_part(buffer, &len, snapshot.thinking);
    }

    // The cost part is always there: "cost unknown" when nothing is known
    // (src/agent/worker_stats.odin:284).
    var cost_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    const kind: CostKind = if (snapshot.cost_kind != .unknown)
        snapshot.cost_kind
    else if (snapshot.cost > 0)
        .reported
    else
        .unknown;
    append_part(buffer, &len, cost_text(kind, snapshot.cost, &cost_buf));

    if (snapshot.ctx_window > 0 and snapshot.ctx_tokens > 0) {
        var ctx_buf: [TOKEN_BYTES_MAX]u8 = undefined;
        const pct: f64 = @as(f64, @floatFromInt(snapshot.ctx_tokens)) /
            @as(f64, @floatFromInt(snapshot.ctx_window)) * 100.0;
        const ctx_text = std.mem.print(&ctx_buf, "ctx {d:.0}%", .{pct}) catch "";
        append_part(buffer, &len, ctx_text);
    }

    var in_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    var out_buf: [TOKEN_BYTES_MAX]u8 = undefined;
    var tok_buf: [2 * TOKEN_BYTES_MAX + 16]u8 = undefined;
    if (snapshot.input > 0 and snapshot.output > 0) {
        const tok = std.mem.print(&tok_buf, "{s} in / {s} out", .{
            fmt_tokens(snapshot.input, &in_buf),
            fmt_tokens(snapshot.output, &out_buf),
        }) catch "";
        append_part(buffer, &len, tok);
    } else if (snapshot.input > 0) {
        const in_s = fmt_tokens(snapshot.input, &in_buf);
        const tok = std.mem.print(&tok_buf, "{s} in", .{in_s}) catch "";
        append_part(buffer, &len, tok);
    } else if (snapshot.output > 0) {
        const out_s = fmt_tokens(snapshot.output, &out_buf);
        const tok = std.mem.print(&tok_buf, "{s} out", .{out_s}) catch "";
        append_part(buffer, &len, tok);
    }
    return buffer[0..len];
}

/// Compare visible worker metrics to decide whether cards/status rows changed.
pub fn worker_stats_same(a: Snapshot, b: Snapshot) bool {
    return std.mem.eql(u8, a.model, b.model) and
        std.mem.eql(u8, a.thinking, b.thinking) and
        a.input == b.input and
        a.output == b.output and
        a.cost == b.cost and
        a.ctx_tokens == b.ctx_tokens and
        a.ctx_window == b.ctx_window;
}

/// Entry in a model catalog consulted by `model_window`.
pub const ModelEntry = struct {
    provider: []const u8,
    id: []const u8,
    ctx_window: i64,
};

/// Built-in fallback windows for known models when no live catalog lists them.
const BUILTIN_WINDOWS = [_]ModelEntry{
    .{ .provider = "anthropic", .id = "claude-opus-5-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .ctx_window = 200_000 },
    .{ .provider = "anthropic", .id = "claude-fable-5-1", .ctx_window = 200_000 },
    .{ .provider = "openai-codex", .id = "gpt-6-luna", .ctx_window = 272_000 },
    .{ .provider = "openai-codex", .id = "gpt-6.1-sol", .ctx_window = 272_000 },
    .{ .provider = "openai-codex", .id = "gpt-6.1-terra", .ctx_window = 272_000 },
    .{ .provider = "openai-codex", .id = "gpt-6-astra", .ctx_window = 272_000 },
    .{ .provider = "openai-chatgpt", .id = "gpt-6.2-astra", .ctx_window = 272_000 },
};

/// Find a model's positive context window by exact provider and model ID inside one catalog.
pub fn find_model_window(models: []const ModelEntry, provider: []const u8, id: []const u8) i64 {
    for (models) |m| {
        const same_prov = std.mem.eql(u8, m.provider, provider);
        if (m.ctx_window > 0 and same_prov and std.mem.eql(u8, m.id, id)) {
            return m.ctx_window;
        }
    }
    return 0;
}

/// Look up the context window of `"provider/id"` across caller catalogs, then built-in fallbacks.
pub fn model_window(catalogs: []const []const ModelEntry, model: []const u8) i64 {
    const slash = std.mem.indexOfScalar(u8, model, '/') orelse return 0;
    const provider = model[0..slash];
    const id = model[slash + 1 ..];
    if (provider.len == 0 or id.len == 0) return 0;
    for (catalogs) |catalog| {
        const n = find_model_window(catalog, provider, id);
        if (n > 0) return n;
    }
    if (std.mem.eql(u8, provider, "claude")) return 200_000;
    return find_model_window(&BUILTIN_WINDOWS, provider, id);
}

const testing = std.testing;

// reference: src/gui/app_worker_activity.odin:26
test "worker_footer_activity: reports live model work only for running eligible Ymir workers" {
    var buf: [STATUS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Thinking", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Working", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .writing,
    }, &buf));
    try testing.expectEqualStrings("Working", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .tool,
    }, &buf));
    try testing.expectEqualStrings("Requesting", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .requesting,
    }, &buf));
    try testing.expectEqualStrings("Waiting for approval", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .approval,
    }, &buf));
    try testing.expectEqualStrings("Retrying", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .retry,
    }, &buf));
    // Terminal, sleeping, queued, cleanup, needs_you, non-Ymir and unknown phases clear it.
    try testing.expectEqualStrings("", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .activity = .unknown,
    }, &buf));
    try testing.expectEqualStrings("", worker_footer_activity(.{
        .kind = .subagent,
        .state = .running,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("", worker_footer_activity(.{
        .kind = .ymir,
        .state = .done,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .needs_you = true,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("", worker_footer_activity(.{
        .kind = .ymir,
        .state = .running,
        .cleanup = .active,
        .activity = .thinking,
    }, &buf));
}

// reference: src/gui/app_worker_activity.odin:38
test "worker_activity_text: lifecycle overrides outrank observed activity phase" {
    var buf: [STATUS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Cleaning up", worker_activity_text(.{
        .state = .running,
        .cleanup = .active,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Cleanup pending", worker_activity_text(.{
        .state = .running,
        .cleanup = .waiting,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Paused (app quit)", worker_activity_text(.{
        .state = .running,
        .paused = true,
        .activity = .writing,
    }, &buf));
    try testing.expectEqualStrings("Waiting", worker_activity_text(.{
        .state = .queued,
        .activity = .thinking,
    }, &buf));
    try testing.expectEqualStrings("Running tool", worker_activity_text(.{
        .state = .running,
        .activity = .tool,
    }, &buf));
    try testing.expectEqualStrings("Running", worker_activity_text(.{
        .state = .running,
        .activity = .unknown,
    }, &buf));
    try testing.expectEqualStrings("Failed · Provider failed", worker_activity_text(.{
        .state = .failed,
        .reason = .provider,
        .activity = .tool,
    }, &buf));
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04.
test "worker role icon: each role has its own shape" {
    try testing.expectEqual(Icon.workflow, worker_role_icon(.supervisor, .unknown));
    try testing.expectEqual(Icon.diamond, worker_role_icon(.worker, .unknown));
    try testing.expectEqual(Icon.diamond, worker_role_icon(.unknown, .unknown));
    try testing.expectEqual(Icon.diamond, worker_role_icon(.worker, .scout));
    try testing.expectEqual(Icon.eye, worker_role_icon(.worker, .review));
    try testing.expectEqual(Icon.glasses, worker_role_icon(.oracle, .unknown));
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04.
test "worker activity kind: a running call names its kind and its icon" {
    try testing.expectEqual(ActivityKind.build, call_kind("zig build"));
    try testing.expectEqual(Icon.hammer, call_kind("zig build -Dgui").icon());
    try testing.expectEqual(ActivityKind.build, call_kind("make -j4"));
    try testing.expectEqual(ActivityKind.build, call_kind("cargo build --release"));
    try testing.expectEqual(ActivityKind.test_run, call_kind("zig build test -Dfilter=sidebar:"));
    try testing.expectEqual(ActivityKind.test_run, call_kind("cargo test"));
    try testing.expectEqual(ActivityKind.search, call_kind("rg -n worker_now ui"));
    try testing.expectEqual(ActivityKind.search, call_kind("grep -rn TODO ."));
    try testing.expectEqual(ActivityKind.git, call_kind("git log --oneline -3"));
    try testing.expectEqual(ActivityKind.web, call_kind("curl -s https://example.com"));
    try testing.expectEqual(ActivityKind.build, call_kind("cd server && zig build check"));
    try testing.expectEqual(ActivityKind.shell, call_kind("frobnicate --all"));
    // A tool's name alone, and JSON arguments (cut at the host's byte limit).
    try testing.expectEqual(ActivityKind.build, call_kind("check"));
    try testing.expectEqual(ActivityKind.search, call_kind("read"));
    try testing.expectEqual(ActivityKind.test_run, call_kind("{\"command\":\"zig build test -Dgu"));
    try testing.expectEqual(ActivityKind.build, call_kind("{\"command\":\"zig build -Dgui -Dfil"));
    try testing.expectEqual(ActivityKind.edit, call_kind("{\"path\":\"a.zig\",\"oldText\":\"x\""));
    const search_call = "{\"pattern\":\"main\",\"path\":\"src\"}";
    try testing.expectEqual(ActivityKind.search, call_kind(search_call));
    try testing.expectEqual(ActivityKind.tool, call_kind("{\"ids\":[1,2]}"));
    try testing.expectEqual(Icon.terminal, ActivityKind.shell.icon());
    try testing.expectEqual(Icon.wrench, ActivityKind.tool.icon());
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04.
test "worker now: a tool's JSON arguments show as their command, never as JSON" {
    var buffers: NowBuffers = .{};
    const running: Snapshot = .{ .state = .running, .activity = .tool };
    const bash = worker_now(.{
        .snapshot = running,
        .tool_call = "{\"command\":\"zig build test -Dfilter=sidebar: 2>&1\",\"timeout\":900}",
        .tool_elapsed_s = 73,
    }, &buffers);
    try testing.expectEqualStrings("73s · zig build test -Dfilter=sidebar: 2>&1", bash.line);
    try testing.expectEqual(ActivityKind.test_run, bash.kind);
    // The host cuts the call at 120 bytes: a cut value ends in "…".
    const cut = worker_now(.{
        .snapshot = running,
        .tool_call = "{\"command\":\"zig buil",
        .tool_elapsed_s = 73,
    }, &buffers);
    try testing.expectEqualStrings("73s · zig buil…", cut.line);
    // Escapes decode; a second line does not show.
    const escaped = worker_now(.{
        .snapshot = running,
        .tool_call = "{\"command\":\"echo \\\"hi\\\"\\nls\"}",
        .tool_elapsed_s = 1,
    }, &buffers);
    try testing.expectEqualStrings("1s · echo \"hi\"…", escaped.line);
    const read = worker_now(.{
        .snapshot = running,
        .tool_call = "{\"path\":\"ui/app/sidebar.zig\",\"offset\":10}",
        .tool_elapsed_s = 2,
    }, &buffers);
    try testing.expectEqualStrings("2s · ui/app/sidebar.zig", read.line);
    // No known key: the tool's arguments do not show.
    const unknown = worker_now(.{
        .snapshot = running,
        .tool_call = "{\"ids\":[1,2]}",
        .tool_elapsed_s = 3,
    }, &buffers);
    try testing.expectEqualStrings("3s · Running tool", unknown.line);
    // A plain command line and a tool's name show as they are.
    const plain = worker_now(.{
        .snapshot = running,
        .tool_call = "zig build",
        .tool_elapsed_s = 4,
    }, &buffers);
    try testing.expectEqualStrings("4s · zig build", plain.line);
    try testing.expectEqual(ActivityKind.build, plain.kind);
    // A line with no tool takes its kind from the phase.
    const thinking = worker_now(.{
        .snapshot = .{ .state = .running, .activity = .thinking },
    }, &buffers);
    try testing.expectEqual(ActivityKind.thinking, thinking.kind);
    const waiting = worker_now(.{ .snapshot = .{ .state = .queued } }, &buffers);
    try testing.expectEqual(ActivityKind.waiting, waiting.kind);
}

// reference: src/gui/app_worker_activity.odin:62
test "worker_footer_slots: centers activity symmetrically and clamps to 40%" {
    const row: Rect = .{ .x = 10, .y = 0, .width = 400, .height = 24 };
    const slots = worker_footer_slots(row, 80, 1);
    try testing.expectEqual(@as(f32, 80), slots.activity.width);
    try testing.expectEqual(@as(f32, 170), slots.activity.x);
    try testing.expectEqual(@as(f32, 152), slots.usage.width);
    try testing.expectEqual(@as(f32, 152), slots.model.width);

    const wide = worker_footer_slots(row, 300, 1);
    try testing.expectEqual(@as(f32, 160), wide.activity.width);
    try testing.expectEqual(wide.usage.width, wide.model.width);
}

// reference: src/gui/app_workers.odin:301
test "worker_reason_text and worker_status_text: format every reason and cleanup combination" {
    var buf: [STATUS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("No report", worker_reason_text(.no_report));
    try testing.expectEqualStrings("Asked to report", worker_reason_text(.report_nudge));
    try testing.expectEqualStrings("Waiting for a lock", worker_reason_text(.waiting_lock));
    try testing.expectEqualStrings("Retrying", worker_reason_text(.retrying_provider));
    try testing.expectEqualStrings("Stalled", worker_reason_text(.stalled));
    try testing.expectEqualStrings("Needs an answer", worker_reason_text(.needs_answer));
    try testing.expectEqualStrings("Reported blocked", worker_reason_text(.reported_blocked));
    try testing.expectEqualStrings("Provider failed", worker_reason_text(.provider));
    try testing.expectEqualStrings("Limit reached", worker_reason_text(.limit));

    try testing.expectEqualStrings("Done · No report", worker_status_text(.{
        .state = .done,
        .reason = .no_report,
    }, &buf));
    try testing.expectEqualStrings("Done · Cleaning up", worker_status_text(.{
        .state = .done,
        .reason = .no_report,
        .cleanup = .active,
    }, &buf));
    try testing.expectEqualStrings(
        "Done · Cleanup pending · Awaiting cleanup",
        worker_status_text(.{
            .state = .done,
            .cleanup = .waiting,
            .needs_you = true,
        }, &buf),
    );
    try testing.expectEqualStrings("Paused (app quit) · Stalled", worker_status_text(.{
        .state = .running,
        .paused = true,
        .reason = .stalled,
    }, &buf));
}

// reference: src/gui/app_workers.odin:269
test "worker_stats_same and model_window: detect metric changes and resolve context windows" {
    const a: Snapshot = .{
        .model = "anthropic/claude-opus-5-5",
        .thinking = "high",
        .input = 12_000,
        .output = 1_100,
        .cost = 0.42,
        .ctx_tokens = 76_000,
        .ctx_window = 200_000,
    };
    var b = a;
    try testing.expect(worker_stats_same(a, b));
    b.output = 1_200;
    try testing.expect(!worker_stats_same(a, b));

    const custom = [_]ModelEntry{
        .{ .provider = "acme", .id = "fast-1", .ctx_window = 128_000 },
    };
    const catalogs = [_][]const ModelEntry{&custom};
    try testing.expectEqual(@as(i64, 128_000), model_window(&catalogs, "acme/fast-1"));
    try testing.expectEqual(
        @as(i64, 200_000),
        model_window(&catalogs, "anthropic/claude-opus-5-5"),
    );
    try testing.expectEqual(@as(i64, 200_000), model_window(&catalogs, "claude/anything"));
    try testing.expectEqual(@as(i64, 0), model_window(&catalogs, "no-slash"));
}

// reference: src/agent/worker_stats_test.odin:275
test "worker_stats_line: formats model, cost, context percentage and tokens" {
    var buf: [STATS_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(
        "claude-opus-4-1 · reported $0.42 · ctx 38% · 12k in / 1.1k out",
        worker_stats_line(.{
            .model = "anthropic/claude-opus-4-1",
            .cost = 0.42,
            .cost_kind = .reported,
            .ctx_tokens = 38_000,
            .ctx_window = 100_000,
            .input = 12_000,
            .output = 1_100,
        }, &buf),
    );
    try testing.expectEqualStrings(
        "default · cost unknown · 12k in / 1.1k out",
        worker_stats_line(.{
            .kind = .ymir,
            .input = 12_000,
            .output = 1_100,
        }, &buf),
    );
    try testing.expectEqualStrings(
        "estimated $0.30 · ctx 25% · 1k in / 50 out",
        worker_stats_line(.{
            .kind = .subagent,
            .cost = 0.30,
            .cost_kind = .estimated,
            .ctx_tokens = 25_000,
            .ctx_window = 100_000,
            .input = 1_000,
            .output = 50,
        }, &buf),
    );
    // reference: src/agent/worker_stats_test.odin:301-303 (another kind, no usage).
    try testing.expectEqualStrings("cost unknown", worker_stats_line(.{ .kind = .subagent }, &buf));
}

// reference: src/gui/app_statusrow_cost_test.odin:40
test "worker status tip: context, tokens, then the cost's total and its split" {
    var buf: [TIP_BYTES_MAX]u8 = undefined;
    var snapshot: Snapshot = .{
        .input = 1000,
        .output = 50,
        .ctx_tokens = 500,
        .ctx_window = 2000,
        .cost = 0.3,
        .cost_kind = .estimated,
        .input_usd = 0.1,
        .output_usd = 0.2,
    };
    try testing.expectEqualStrings("Context: 500 / 2000\nTokens: 1050\n" ++
        "Input: 1000 · Output: 50\n" ++
        "Answer cost: estimated $0.30 (excludes summaries and keepwarm)\n" ++
        "input $0.10 · output $0.20", worker_status_tip(snapshot, &buf));
    // No split saved (older answers): the total only.
    snapshot.output_usd = 0;
    try testing.expect(std.mem.find(u8, worker_status_tip(snapshot, &buf), "input $") == null);
}
