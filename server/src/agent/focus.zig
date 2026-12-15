//! Focus: the drift signals of a subagent or a reviewer, read from its tool calls. Each batch
//! counts rounds without progress (an edit, a check, a test, a commit), reads outside the files
//! its task names, rereads of the same range and uses outside the project. A signal that
//! passes its limit gives one "[ymir focus]" line on the batch's last result, at most one line
//! per NOTE_GAP rounds; the first line also names the task's anchor. Each level a signal
//! crosses also gives a `Drift` for the host, and a `Drift` with no signal when the agent is
//! back on its task: its parent sees "running: drifting (signal)".
//!
//! The focus state of one agent. Its strings are owned by `gpa`.

const Focus = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const notes = @import("notes.zig");

gpa: Allocator,
role: Role,
/// The task's anchor; "" none.
anchor: []const u8 = "",
/// The task asks for /tmp, the web, a clone or upstream: outside uses are its work.
asks_external: bool = false,
/// The paths and file names the task names.
tokens: std.ArrayList([]const u8) = .empty,
/// Their folders, then the folders of the files the agent edited.
dirs: std.ArrayList([]const u8) = .empty,
/// The /tmp/<name> folders the agent made itself (its scratch, not an outside use).
own_tmp: std.ArrayList([]const u8) = .empty,
/// The path and the selectors (`read_range`) of each read since the last progress or fold:
/// the text the model still has.
reads: std.StringHashMapUnmanaged(void) = .empty,
/// The read keys of the last round when one of its scripts failed: a script sent again
/// repeats them, and they are not rereads.
retry_reads: std.ArrayList([]const u8) = .empty,
count: std.EnumArray(Signal, u32) = .initFill(0),
level: std.EnumArray(Signal, u2) = .initFill(0),
round: u32 = 0,
/// The round of the last note; 0: none.
noted_round: u32 = 0,
/// Wall ms of the last round.
last_ms: i64,
/// Active time since the last progress.
idle_ms: i64 = 0,
progress_seen: bool = false,
/// A note named the task: the next notes do not repeat it.
task_noted: bool = false,
/// The host was told a signal: it shows the run drifting until a `Drift` with no signal.
drifting: bool = false,

/// Bytes of the preserved verbatim task anchor at most (survives folds).
pub const ANCHOR_MAX: usize = 2048;
/// Bytes of the one-line task reminder appended to inline drift notices.
pub const DRIFT_ANCHOR_MAX: usize = 300;
pub const NOTE_GAP: u32 = 10;
/// The idle limit of a subagent before its first edit, check, test or commit call.
pub const FIRST_CHECK: u32 = 12;
/// Read ranges kept (rereads).
pub const READS_MAX: u32 = 4096;
/// Paths, folders and own /tmp folders kept, each.
pub const PATHS_MAX: u32 = 256;
/// A longer gap between two rounds is a wait, not work: idle time adds at most this.
pub const GAP_MS_MAX: i64 = 5 * 60_000;
/// A path token of the task has at least this many bytes.
const TOKEN_MIN: usize = 4;

/// Always on the task: the agent guide.
const ALWAYS = [_][]const u8{"AGENTS.md"};
/// Words of a task that make outside uses its work.
const EXTERNAL_ASKS = [_][]const u8{ "/tmp", "http", "clone", "web", "upstream" };
/// Parts of a shell command that build, test, commit or change files.
const PROGRESS_WORDS = [_][]const u8{
    ".sh",
    "zig build",
    "zig test",
    "odin check",
    "odin test",
    "odin build",
    "odin run",
    "cargo build",
    "cargo test",
    "go build",
    "go test",
    "npm test",
    "pytest",
    "git commit",
    "git merge",
    "git checkout",
    "git stash",
    "git rebase",
    "git pull",
    "zig fmt",
};
/// Parts of a shell command that fetch from outside.
const EXTERNAL_WORDS = [_][]const u8{ "curl ", "wget " };
/// Folders of the system's own temporary files: never outside.
const SCRATCH_PREFIXES = [_][]const u8{ "/tmp/ymir", "/var/folders/", "/private/var/folders/" };
/// Home folders: a path in one that is not in the project is outside.
const HOME_PREFIXES = [_][]const u8{ "/Users/", "/home/" };

/// `reviewer` and `read_only` (a subagent whose task kind does not ask for code) are watched for
/// rereads and outside uses only: read-only work has no edit to reset idle or off-brief.
pub const Role = enum { off, subagent, reviewer, read_only };
pub const Signal = enum { idle, off_brief, reread, external };

/// The calls a round reads; another name counts as nothing, unless it is a web call.
const CallKind = enum {
    edit,
    write,
    check,
    tests,
    headless,
    replace_all,
    edit_files,
    bash,
    read,
    grep,
    find,
    ls,
    fetch,
    codemode,
};

/// The first level of `signal` for `role`; 0: not watched.
fn limit(role: Role, signal: Signal) u32 {
    return switch (role) {
        .off => 0,
        .subagent => switch (signal) {
            .idle => 30,
            .off_brief => 24,
            .reread => 4,
            .external => 2,
        },
        .reviewer, .read_only => switch (signal) {
            .idle, .off_brief => 0,
            .reread => 4,
            .external => 2,
        },
    };
}

/// Idle also needs active time without progress, so many quick rounds do not cross.
fn idle_ms_min(level: u2) i64 {
    return switch (level) {
        0 => 0,
        1 => 4 * 60_000,
        2, 3 => 8 * 60_000,
    };
}

/// A signal that crossed a level in a round.
pub const Cross = struct { signal: Signal, level: u2, count: u32, active_ms: i64 };

/// What the host is told: a signal that crossed `level` (1: noted to the agent; 2: its parent
/// is told), with the signal's text and the task; null signal: back on the task.
pub const Drift = struct { signal: ?Signal, level: u2 = 0, text: []const u8 = "" };

/// A plan step's anchor: its title and its criteria.
pub const StepAnchor =
    struct { plan: i64, step: u32, title: []const u8, accept: []const []const u8 = &.{} };

/// The anchor of a task: its plan step's title, criteria and brief, else the trimmed task text
/// (preserving all requirements across lines). At most ANCHOR_MAX bytes.
pub fn anchor_of(
    arena: Allocator,
    task: []const u8,
    anchor_step: ?StepAnchor,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (anchor_step) |anchor| {
        try out.print(
            arena,
            "Plan P{d} step {d}: {s}",
            .{ anchor.plan, anchor.step, anchor.title },
        );
        if (anchor.accept.len > 0) {
            try out.print(
                arena,
                " (accept: {s})",
                .{try std.mem.join(arena, "; ", anchor.accept)},
            );
        }
        const trimmed_task = try normalize_anchor_lines(arena, task);
        if (trimmed_task.len > 0 and !std.mem.eql(u8, trimmed_task, anchor.title)) {
            try out.appendSlice(arena, "\n");
            try out.appendSlice(arena, trimmed_task);
        }
    } else {
        const normalized = try normalize_anchor_lines(arena, task);
        try out.appendSlice(arena, normalized);
    }
    const anchor = clip_utf8(out.items, ANCHOR_MAX);
    assert(anchor.len <= ANCHOR_MAX);
    return anchor;
}

/// Joins non-empty trimmed lines of `text` with `\n` so multi-item goals survive folds intact.
pub fn normalize_anchor_lines(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, trimmed);
    }
    return out.items;
}

/// First line of `anchor`, clipped to `DRIFT_ANCHOR_MAX` for concise drift notifications.
fn drift_anchor(anchor: []const u8) []const u8 {
    const first = anchor[0 .. std.mem.findScalar(u8, anchor, '\n') orelse anchor.len];
    return clip_utf8(first, DRIFT_ANCHOR_MAX);
}
/// The longest head of `text` within `max` bytes that does not split a UTF-8 sequence.
fn clip_utf8(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    assert(n <= max);
    return text[0..n];
}

/// "12 s", "4 min", "1 h 5 min", "2 d".
pub fn age_text(arena: Allocator, seconds: i64) Allocator.Error![]const u8 {
    const s = @max(seconds, 0);
    if (s < 60) return arena.print("{d} s", .{s});
    if (s < 3600) return arena.print("{d} min", .{@divFloor(s, 60)});
    if (s < 86400)
        return arena.print("{d} h {d} min", .{ @divFloor(s, 3600), @divFloor(@mod(s, 3600), 60) });
    return arena.print("{d} d", .{@divFloor(s, 86400)});
}

fn signal_text(arena: Allocator, cross: Cross) Allocator.Error![]const u8 {
    return switch (cross.signal) {
        .idle => arena.print(
            "{d} tool rounds and {s} active without a detected edit, check, test or commit call",
            .{ cross.count, try age_text(arena, @divFloor(cross.active_ms, 1000)) },
        ),
        .off_brief => arena.print(
            "{d} reads outside the files your task names since your last edit, test or commit",
            .{cross.count},
        ),
        .reread => arena.print("{d} rereads of ranges you already read", .{cross.count}),
        .external => arena.print(
            "{d} uses outside this project (other repositories, /tmp clones, the web)",
            .{cross.count},
        ),
    };
}

/// Advice for idle and rereads; read-only work must not invent edits to reset the count.
fn next_action(role: Role, signal: Signal) []const u8 {
    switch (signal) {
        .idle, .reread => {},
        .off_brief, .external => return "",
    }
    return switch (role) {
        .reviewer => "Use the evidence already collected to produce a bounded finding or name " ++
            "the specific missing fact for one targeted lookup. Read-only work stays " ++
            "read-only.",
        .subagent, .read_only, .off => "Choose one small deliverable and its check now. Use the " ++
            "evidence already collected to implement/test it, or name the specific missing fact " ++
            "for one targeted lookup. For read-only work, produce a bounded finding or concrete " ++
            "blocker. Do not edit just to reset this heuristic.",
    };
}

fn is_token_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '/';
}

/// A file name ends in "." and letters.
fn has_extension(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    if (dot == path.len - 1) return false;
    for (path[dot + 1 ..]) |c| {
        if (!std.ascii.isAlphabetic(c)) return false;
    }
    return true;
}

fn dir_of(path: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return "";
    return path[0..slash];
}

fn contains_ignore_case(text: []const u8, word: []const u8) bool {
    if (word.len > text.len) return false;
    for (0..text.len - word.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(text[start..][0..word.len], word)) return true;
    }
    return false;
}

/// The /tmp/<name> folder of a path; "" when it is not in /tmp.
fn tmp_top(path: []const u8) []const u8 {
    const s = if (std.mem.startsWith(u8, path, "/private")) path["/private".len..] else path;
    if (!std.mem.startsWith(u8, s, "/tmp/")) return "";
    const rest = s["/tmp/".len..];
    const end = std.mem.findAny(u8, rest, "/ \"';)") orelse rest.len;
    if (end == 0) return "";
    return s[0 .. "/tmp/".len + end];
}

/// `path` relative to `cwd` when it is in it.
fn relative(cwd: []const u8, path: []const u8) []const u8 {
    const s = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
    if (cwd.len > 0 and s.len > cwd.len and std.mem.startsWith(u8, s, cwd) and s[cwd.len] == '/')
        return s[cwd.len + 1 ..];
    return s;
}

const Read = struct { path: []const u8, key: []const u8 };

/// One round's facts; the strings live in the batch's arena.
const Round = struct {
    progress: bool = false,
    external: u32 = 0,
    reads: std.ArrayList(Read) = .empty,
};

/// The fields of a read that choose the text it returns.
const ReadSelector = enum {
    offset,
    limit,
    whole,
    full,
    lines,
    tail,
    match,
    match_regex,
    outline,
    symbol,
    symbols,
    region,
    json,
    jsonl,
    max_bytes,
};

const Args = struct {
    value: ?std.json.ObjectMap,

    fn parse(arena: Allocator, args_json: []const u8) Allocator.Error!Args {
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            args_json,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .value = null },
        };
        return .{ .value = if (value == .object) value.object else null };
    }

    fn string(args: Args, key: []const u8) []const u8 {
        const object = args.value orelse return "";
        const value = object.get(key) orelse return "";
        return if (value == .string) value.string else "";
    }

    /// The selectors that a read gives, each as `name=value` in the order of `ReadSelector`;
    /// "-": none (the whole file). Two reads of one file with one different selector value
    /// return different text, and so have different ranges.
    fn read_range(args: Args, arena: Allocator) Allocator.Error![]const u8 {
        const object = args.value orelse return "-";
        var out: std.ArrayList(u8) = .empty;
        for (std.enums.values(ReadSelector)) |selector| {
            const value = object.get(@tagName(selector)) orelse continue;
            if (out.items.len > 0) try out.append(arena, ' ');
            try out.print(arena, "{t}={s}", .{
                selector,
                try std.json.Stringify.valueAlloc(arena, value, .{}),
            });
        }
        return if (out.items.len > 0) out.items else "-";
    }
};

pub fn init(gpa: Allocator, role: Role, now_ms: i64) Focus {
    return .{ .gpa = gpa, .role = role, .last_ms = now_ms };
}

pub fn deinit(focus: *Focus) void {
    focus.gpa.free(focus.anchor);
    for ([_]*std.ArrayList([]const u8){ &focus.tokens, &focus.dirs, &focus.own_tmp }) |list| {
        for (list.items) |item| focus.gpa.free(item);
        list.deinit(focus.gpa);
    }
    var keys = focus.reads.keyIterator();
    while (keys.next()) |key| focus.gpa.free(key.*);
    focus.reads.deinit(focus.gpa);
    for (focus.retry_reads.items) |key| focus.gpa.free(key);
    focus.retry_reads.deinit(focus.gpa);
    focus.* = undefined;
}

/// A fold took the read text out of the context: the next read of a range brings it back
/// and is not a reread.
pub fn folded(focus: *Focus) void {
    focus.forget_reads();
}

fn forget_reads(focus: *Focus) void {
    var keys = focus.reads.keyIterator();
    while (keys.next()) |key| focus.gpa.free(key.*);
    focus.reads.clearRetainingCapacity();
    assert(focus.reads.count() == 0);
}

fn is_retry(focus: *const Focus, key: []const u8) bool {
    for (focus.retry_reads.items) |retry| {
        if (std.mem.eql(u8, retry, key)) return true;
    }
    return false;
}

pub fn set_anchor(focus: *Focus, anchor: []const u8) Allocator.Error!void {
    const copy = try focus.gpa.dupe(u8, clip_utf8(anchor, ANCHOR_MAX));
    focus.gpa.free(focus.anchor);
    focus.anchor = copy;
}

/// Reads a task text: the paths it names and whether it asks for outside sources.
pub fn brief(focus: *Focus, text: []const u8) Allocator.Error!void {
    var index: usize = 0;
    while (index < text.len) {
        while (index < text.len and !is_token_byte(text[index])) index += 1;
        var end = index;
        while (end < text.len and is_token_byte(text[end])) end += 1;
        var token = text[index..end];
        index = end;
        if (std.mem.startsWith(u8, token, "./")) token = token[2..];
        token = std.mem.trimEnd(u8, token, ".,:;");
        const has_slash = std.mem.findScalar(u8, token, '/') != null;
        if (token.len < TOKEN_MIN or !(has_slash or has_extension(token))) continue;
        try add_path(focus.gpa, &focus.tokens, token);
        if (has_slash) try add_path(
            focus.gpa,
            &focus.dirs,
            if (has_extension(token)) dir_of(token) else std.mem.trimEnd(u8, token, "/"),
        );
    }
    for (EXTERNAL_ASKS) |word| {
        if (contains_ignore_case(text, word)) focus.asks_external = true;
    }
}

/// A new task has its own paths and drift counters, but keeps this run's scratch folders.
pub fn rebrief(focus: *Focus, task: []const u8, now_ms: i64) Allocator.Error!void {
    var next: Focus = .init(focus.gpa, focus.role, now_ms);
    errdefer next.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(focus.gpa);
    defer arena_state.deinit();
    try next.set_anchor(try anchor_of(arena_state.allocator(), task, null));
    try next.brief(task);
    next.drifting = focus.drifting;
    focus.deinit();
    focus.* = next;
}

/// The note of a batch: "" when no signal crossed a level, the last note is less than
/// NOTE_GAP rounds ago or the role is off. `always`: path prefixes the project keeps on
/// every task; `cwd` the run's folder. Each crossed level, and the end of a drift, goes to
/// `drifts` (in `arena`) for the host.
pub fn note(
    focus: *Focus,
    arena: Allocator,
    cwd: []const u8,
    calls: []const notes.Call,
    always: []const []const u8,
    now_ms: i64,
    drifts: *std.ArrayList(Drift),
) Allocator.Error![]const u8 {
    if (focus.role == .off) return "";
    const crossed = try focus.step(arena, cwd, calls, always, now_ms);
    // The host's text always names the task; the agent's note names it once.
    const task = if (focus.anchor.len > 0)
        try arena.print("; task: {s}", .{drift_anchor(focus.anchor)})
    else
        "";
    for (crossed) |cross| try drifts.append(arena, .{
        .signal = cross.signal,
        .level = cross.level,
        .text = try arena.print("{s}{s}.", .{ try signal_text(arena, cross), task }),
    });
    if (crossed.len > 0) {
        focus.drifting = true;
    } else if (focus.drifting and !focus.any_level()) {
        try drifts.append(arena, .{ .signal = null });
        focus.drifting = false;
    }
    if (crossed.len == 0) return "";
    const due = focus.noted_round == 0 or focus.round - focus.noted_round >= NOTE_GAP;
    if (!due) return "";
    const cross = crossed[0];
    focus.noted_round = focus.round;
    const echo = if (focus.task_noted) "" else task;
    if (echo.len > 0) focus.task_noted = true;
    const next = next_action(focus.role, cross.signal);
    const advice = if (next.len > 0) try arena.print(". {s}", .{next}) else "";
    return arena.print("[ymir focus] {s}{s}{s}", .{ try signal_text(arena, cross), echo, advice });
}
/// A signal is past its first level.
fn any_level(focus: *const Focus) bool {
    for (std.enums.values(Signal)) |signal| {
        if (focus.level.get(signal) > 0) return true;
    }
    return false;
}

/// One round of calls: the signals that crossed a level, in `arena`.
fn step(
    focus: *Focus,
    arena: Allocator,
    cwd: []const u8,
    calls: []const notes.Call,
    always: []const []const u8,
    now_ms: i64,
) Allocator.Error![]const Cross {
    var round: Round = .{};
    var script_failed = false;
    for (calls) |call| {
        if (call.incomplete() and std.meta.stringToEnum(CallKind, call.name) == .codemode)
            script_failed = true;
        try focus.round_call(arena, &round, cwd, call.name, call.args_json);
        for (call.nested) |nested| try focus.round_call(
            arena,
            &round,
            cwd,
            nested.name,
            nested.args_json,
        );
    }
    focus.round += 1;
    const gap = std.math.clamp(now_ms - focus.last_ms, 0, GAP_MS_MAX);
    focus.last_ms = now_ms;
    for (round.reads.items) |read| {
        if (!focus.on_brief(read.path, always)) focus.count.getPtr(.off_brief).* += 1;
        if (read.key.len == 0) continue;
        if (focus.reads.contains(read.key)) {
            if (!focus.is_retry(read.key)) focus.count.getPtr(.reread).* += 1;
        } else if (focus.reads.count() < READS_MAX) {
            const key = try focus.gpa.dupe(u8, read.key);
            focus.reads.put(focus.gpa, key, {}) catch |err| {
                focus.gpa.free(key);
                return err;
            };
        }
    }
    for (focus.retry_reads.items) |key| focus.gpa.free(key);
    focus.retry_reads.clearRetainingCapacity();
    if (script_failed and !round.progress) {
        for (round.reads.items) |read| {
            if (read.key.len == 0 or focus.retry_reads.items.len >= READS_MAX) continue;
            const key = try focus.gpa.dupe(u8, read.key);
            focus.retry_reads.append(focus.gpa, key) catch |err| {
                focus.gpa.free(key);
                return err;
            };
        }
    }
    if (!focus.asks_external) focus.count.getPtr(.external).* += round.external;
    if (round.progress) {
        // The model works on new text now: only rereads between two progress rounds drift.
        focus.forget_reads();
        focus.progress_seen = true;
        focus.count.set(.idle, 0);
        focus.count.set(.off_brief, 0);
        focus.count.set(.reread, 0);
        focus.level.set(.idle, 0);
        focus.level.set(.off_brief, 0);
        focus.level.set(.reread, 0);
        focus.idle_ms = 0;
    } else {
        focus.count.getPtr(.idle).* += 1;
        focus.idle_ms += gap;
    }
    var out: std.ArrayList(Cross) = .empty;
    for (std.enums.values(Signal)) |signal| {
        var first = limit(focus.role, signal);
        if (signal == .idle and focus.role == .subagent and !focus.progress_seen) {
            first = FIRST_CHECK;
        }
        if (first == 0) continue;
        const second = if (signal == .idle) first + NOTE_GAP else 2 * first;
        const n = focus.count.get(signal);
        var level: u2 = if (n >= second) 2 else if (n >= first) 1 else 0;
        if (signal == .idle) {
            const by_time: u2 = if (focus.idle_ms >= idle_ms_min(2))
                2
            else if (focus.idle_ms >= idle_ms_min(1)) 1 else 0;
            level = @min(level, by_time);
        }
        if (level > focus.level.get(signal)) {
            focus.level.set(signal, level);
            try out.append(arena, .{
                .signal = signal,
                .level = level,
                .count = n,
                .active_ms = if (signal == .idle) focus.idle_ms else 0,
            });
        }
    }
    return out.items;
}

fn round_call(
    focus: *Focus,
    arena: Allocator,
    round: *Round,
    cwd: []const u8,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!void {
    const kind = std.meta.stringToEnum(CallKind, name) orelse {
        if (std.mem.find(u8, name, "web") != null) round.external += 1;
        return;
    };
    switch (kind) {
        .codemode => {},
        .check, .tests, .headless, .replace_all, .edit_files => round.progress = true,
        .fetch => round.external += 1,
        .edit, .write => try focus.round_edit(
            round,
            cwd,
            (try Args.parse(arena, args_json)).string("path"),
        ),
        .bash => try focus.round_command(
            round,
            (try Args.parse(arena, args_json)).string("command"),
        ),
        .read => {
            const args = try Args.parse(arena, args_json);
            const range = try args.read_range(arena);
            try focus.round_read(arena, round, cwd, args.string("path"), range);
        },
        .grep, .find, .ls => try focus.round_read(
            arena,
            round,
            cwd,
            (try Args.parse(arena, args_json)).string("path"),
            "",
        ),
    }
}

fn round_read(
    focus: *Focus,
    arena: Allocator,
    round: *Round,
    cwd: []const u8,
    path: []const u8,
    range: []const u8,
) Allocator.Error!void {
    if (path.len == 0) return;
    if (focus.external(cwd, path)) {
        round.external += 1;
        return;
    }
    const rel = relative(cwd, path);
    const key = if (range.len > 0) try arena.print("{s} {s}", .{ rel, range }) else "";
    try round.reads.append(arena, .{ .path = rel, .key = key });
}

/// An edit is progress (its round forgets all reads); its folder joins the task.
fn round_edit(
    focus: *Focus,
    round: *Round,
    cwd: []const u8,
    path: []const u8,
) Allocator.Error!void {
    round.progress = true;
    if (path.len == 0) return;
    try add_path(focus.gpa, &focus.dirs, dir_of(relative(cwd, path)));
}

/// A build, test or commit is progress; a fetch or a clone is an outside use; a /tmp folder
/// the command makes (a redirect or `-out:` into it, mkdir, a worktree) is the agent's own.
fn round_command(focus: *Focus, round: *Round, command: []const u8) Allocator.Error!void {
    for (PROGRESS_WORDS) |word| {
        if (std.mem.find(u8, command, word) != null) round.progress = true;
    }
    var outside = false;
    for (EXTERNAL_WORDS) |word| {
        if (std.mem.find(u8, command, word) != null) outside = true;
    }
    if (std.mem.find(
        u8,
        command,
        "git clone",
    ) != null and std.mem.find(u8, command, "--local") == null) outside = true;
    if (outside) round.external += 1;
    const makes = std.mem.find(
        u8,
        command,
        "mkdir",
    ) != null or std.mem.find(u8, command, "worktree add") != null;
    var at: usize = 0;
    while (std.mem.findPos(u8, command, at, "/tmp/")) |index| {
        at = index + "/tmp/".len;
        var before = index;
        while (before > 0 and command[before - 1] == ' ') before -= 1;
        const marked = before > 0 and (command[before - 1] == '>' or command[before - 1] == ':');
        if (!makes and !marked) continue;
        const start = if (index >= "/private".len and std.mem.eql(
            u8,
            command[index - "/private".len .. index],
            "/private",
        )) index - "/private".len else index;
        const top = tmp_top(command[start..]);
        if (top.len > 0) try add_path(focus.gpa, &focus.own_tmp, top);
    }
}

fn on_brief(focus: *const Focus, path: []const u8, always: []const []const u8) bool {
    for (ALWAYS) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    for (always) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    for (focus.tokens.items) |token| {
        if (std.mem.find(u8, path, token) != null) return true;
    }
    const dir = dir_of(path);
    for (focus.dirs.items) |known| {
        if (std.mem.eql(u8, dir, known)) return true;
        if (dir.len > known.len and std.mem.startsWith(
            u8,
            dir,
            known,
        ) and dir[known.len] == '/') return true;
    }
    return false;
}

/// Outside the project: another repository in a home folder, a /tmp folder the agent did
/// not make. A worktree's repository is not outside.
fn external(focus: *const Focus, cwd: []const u8, path: []const u8) bool {
    for (SCRATCH_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return false;
    }
    const top = tmp_top(path);
    if (top.len > 0) {
        for (focus.own_tmp.items) |own| {
            if (std.mem.eql(u8, own, top)) return false;
        }
        return true;
    }
    const in_home = for (HOME_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) break true;
    } else false;
    if (!in_home) return false;
    const root = if (std.mem.find(
        u8,
        cwd,
        "/.ymir/",
    )) |index| (if (index > 0) cwd[0..index] else cwd) else cwd;
    return root.len == 0 or !std.mem.startsWith(u8, path, root);
}

/// Adds a copy of `path` once; past PATHS_MAX nothing is added.
fn add_path(
    gpa: Allocator,
    list: *std.ArrayList([]const u8),
    path: []const u8,
) Allocator.Error!void {
    if (path.len == 0 or list.items.len >= PATHS_MAX) return;
    for (list.items) |item| {
        if (std.mem.eql(u8, item, path)) return;
    }
    try list.ensureUnusedCapacity(gpa, 1);
    assert(list.items.len < list.capacity);
    list.appendAssumeCapacity(try gpa.dupe(u8, path));
    assert(list.items.len <= PATHS_MAX);
}

// ---- tests --------------------------------------------------------------------------------

const testing = std.testing;

const CWD = "/Users/dev/project";
const MIN: i64 = 60_000;

fn test_call(name: []const u8, args_json: []const u8) notes.Call {
    return .{ .name = name, .args_json = args_json, .text = "", .is_error = false };
}

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    focus: Focus,
    now_ms: i64 = 1_000_000,
    /// The host's signals of all rounds, in order.
    drifts: std.ArrayList(Drift) = .empty,

    fn init(role: Role, task: []const u8) !Fixture {
        var fixture: Fixture = .{ .arena_state = .init(testing.allocator), .focus = .init(
            testing.allocator,
            role,
            1_000_000,
        ) };
        errdefer fixture.deinit();
        try fixture.focus.brief(task);
        try fixture.focus.set_anchor(try anchor_of(fixture.arena_state.allocator(), task, null));
        return fixture;
    }

    fn deinit(fixture: *Fixture) void {
        fixture.focus.deinit();
        fixture.arena_state.deinit();
    }

    /// One round of `calls`, `gap_ms` after the last.
    fn round(fixture: *Fixture, calls: []const notes.Call, gap_ms: i64) ![]const u8 {
        fixture.now_ms += gap_ms;
        return fixture.focus.note(
            fixture.arena_state.allocator(),
            CWD,
            calls,
            &.{},
            fixture.now_ms,
            &fixture.drifts,
        );
    }
};

test "focus: each crossed level gives the host a signal with the task; back on task clears it" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const read_b: notes.Call = test_call(
        "read",
        "{\"path\":\"lib/b.zig\",\"offset\":1,\"limit\":9}",
    );
    for (0..4) |_| _ = try t.round(&.{read_b}, 0);
    try testing.expectEqual(0, t.drifts.items.len);
    _ = try t.round(&.{read_b}, 0);
    try testing.expectEqual(1, t.drifts.items.len);
    const first = t.drifts.items[0];
    try testing.expectEqual(Signal.reread, first.signal.?);
    try testing.expectEqual(1, first.level);
    // The host's text names the task each time, also after the note named it.
    try testing.expectEqualStrings(
        "4 rereads of ranges you already read; task: Fix src/a.zig..",
        first.text,
    );
    for (0..4) |_| _ = try t.round(&.{read_b}, 0);
    try testing.expectEqual(2, t.drifts.items.len);
    try testing.expectEqual(2, t.drifts.items[1].level);
    try testing.expectEqualStrings(
        "8 rereads of ranges you already read; task: Fix src/a.zig..",
        t.drifts.items[1].text,
    );
    // A new task resets the levels: the next round tells the host the drift ended, once.
    try t.focus.rebrief("Fix src/c.zig.", t.now_ms);
    _ = try t.round(&.{test_call("read", "{\"path\":\"src/c.zig\"}")}, 0);
    try testing.expectEqual(3, t.drifts.items.len);
    try testing.expectEqual(null, t.drifts.items[2].signal);
    _ = try t.round(&.{test_call("read", "{\"path\":\"src/c.zig\"}")}, 0);
    try testing.expectEqual(3, t.drifts.items.len);
}

test "focus: reads outside the task's files give one note with the task at the limit; its files do not count" {
    var t = try Fixture.init(.subagent, "Fix the parser in src/parse/lexer.zig.\nMore text.");
    defer t.deinit();
    // The task's file, its folder, the agent guide: on the task.
    for ([_][]const u8{
        "{\"path\":\"src/parse/lexer.zig\"}",
        "{\"path\":\"src/parse/token.zig\"}",
        "{\"path\":\"AGENTS.md\"}",
    }) |args| {
        try testing.expectEqualStrings("", try t.round(&.{test_call("read", args)}, 0));
    }
    for (0..23) |_| try testing.expectEqualStrings(
        "",
        try t.round(&.{test_call("grep", "{\"path\":\"src/other\"}")}, 0),
    );
    try testing.expectEqualStrings(
        "[ymir focus] 24 reads outside the files your task names since your last edit, test or " ++
            "commit; task: Fix the parser in src/parse/lexer.zig.",
        try t.round(&.{test_call("grep", "{\"path\":\"src/other\"}")}, 0),
    );
}

test "focus: an edit, a check, a build or a commit resets the reads outside the task" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const resets = [_]notes.Call{
        test_call("edit", "{\"path\":\"src/a.zig\"}"),
        test_call("check", "{}"),
        test_call("bash", "{\"command\":\"zig build test\"}"),
        test_call("bash", "{\"command\":\"git commit -m x\"}"),
        .{
            .name = "codemode",
            .args_json = "{}",
            .text = "",
            .is_error = false,
            .nested = &.{.{ .name = "tests", .args_json = "{}" }},
        },
    };
    for (resets) |reset| {
        for (0..23) |_| _ = try t.round(&.{test_call("ls", "{\"path\":\"lib\"}")}, 0);
        try testing.expectEqualStrings("", try t.round(&.{reset}, 0));
        try testing.expectEqual(0, t.focus.count.get(.off_brief));
    }
}

test "focus: a second note waits NOTE_GAP rounds and does not name the task again" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const read_b: notes.Call = test_call(
        "read",
        "{\"path\":\"lib/b.zig\",\"offset\":1,\"limit\":9}",
    );
    _ = try t.round(&.{read_b}, 0);
    for (0..3) |_| _ = try t.round(&.{read_b}, 0);
    try testing.expect(std.mem.startsWith(u8, try t.round(&.{read_b}, 0), "[ymir focus] 4 " ++
        "rereads of ranges you already read; task: Fix src/a.zig.. Choose one small " ++
        "deliverable"));
    // Off the task passes 24 reads 19 rounds later: the gap has passed, the task is not repeated.
    var line: []const u8 = "";
    var rounds: u32 = 0;
    while (line.len == 0 and rounds < 40) : (rounds += 1)
        line = try t.round(&.{test_call("grep", "{\"path\":\"lib\"}")}, 0);
    try testing.expectEqualStrings(
        "[ymir focus] 24 reads outside the files your task names since your last edit, test or " ++
            "commit",
        line,
    );
    try testing.expectEqual(19, rounds);
    // The second level of rereads crosses within the gap: no line.
    for (0..4) |_| try testing.expectEqualStrings("", try t.round(&.{read_b}, 0));
    try testing.expectEqual(2, t.focus.level.get(.reread));
}

test "focus: an edit of a file starts its reads again" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const read_a: notes.Call = test_call(
        "read",
        "{\"path\":\"" ++ CWD ++ "/src/a.zig\",\"offset\":1}",
    );
    _ = try t.round(&.{read_a}, 0);
    _ = try t.round(&.{test_call("write", "{\"path\":\"src/a.zig\"}")}, 0);
    _ = try t.round(&.{read_a}, 0);
    try testing.expectEqual(0, t.focus.count.get(.reread));
    _ = try t.round(&.{read_a}, 0);
    try testing.expectEqual(1, t.focus.count.get(.reread));
}

test "focus: reads of other ranges of one file are not rereads; the same range again is" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const arena = t.arena_state.allocator();
    const selectors = [_][]const u8{
        "\"lines\":[1,50]",
        "\"lines\":[51,100]",
        "\"lines\":[101,150]",
        "\"lines\":[151,200]",
        "\"lines\":[201,250]",
        "\"lines\":[[1,10],[40,50]]",
        "\"outline\":true",
        "\"tail\":40",
        "\"tail\":80",
        "\"match\":\"fn init\"",
        "\"match\":\"fn deinit\"",
        "\"symbol\":\"init\"",
        "\"symbols\":[\"init\",\"deinit\"]",
    };
    for (selectors) |selector| {
        const args = try arena.print("{{\"path\":\"src/a.zig\",{s}}}", .{selector});
        _ = try t.round(&.{test_call("read", args)}, 0);
    }
    try testing.expectEqual(0, t.focus.count.get(.reread));
    try testing.expectEqual(0, t.drifts.items.len);
    // The same range again is a reread, and the limit of them is a drift.
    const again: notes.Call = test_call("read", "{\"path\":\"src/a.zig\",\"lines\":[1,50]}");
    for (0..limit(.subagent, .reread)) |_| _ = try t.round(&.{again}, 0);
    try testing.expectEqual(limit(.subagent, .reread), t.focus.count.get(.reread));
    try testing.expectEqual(1, t.drifts.items.len);
    try testing.expectEqual(Signal.reread, t.drifts.items[0].signal.?);
    try testing.expectEqual(1, t.drifts.items[0].level);
}

test "focus: a fold forgets the reads: the first read after it is not a reread" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const read_a: notes.Call = test_call("read", "{\"path\":\"src/a.zig\",\"offset\":1}");
    _ = try t.round(&.{read_a}, 0);
    t.focus.folded();
    _ = try t.round(&.{read_a}, 0);
    try testing.expectEqual(0, t.focus.count.get(.reread));
    _ = try t.round(&.{read_a}, 0);
    try testing.expectEqual(1, t.focus.count.get(.reread));
}

test "focus: progress forgets the reads and resets the rereads and their level" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const read_b: notes.Call = test_call(
        "read",
        "{\"path\":\"lib/b.zig\",\"offset\":1,\"limit\":9}",
    );
    for (0..5) |_| _ = try t.round(&.{read_b}, 0);
    try testing.expectEqual(1, t.focus.level.get(.reread));
    _ = try t.round(&.{test_call("check", "{}")}, 0);
    try testing.expectEqual(0, t.focus.count.get(.reread));
    try testing.expectEqual(0, t.focus.level.get(.reread));
    _ = try t.round(&.{read_b}, 0);
    try testing.expectEqual(0, t.focus.count.get(.reread));
    _ = try t.round(&.{read_b}, 0);
    try testing.expectEqual(1, t.focus.count.get(.reread));
}

test "focus: a command that changes files is progress: its reads start again" {
    const commands = [_][]const u8{
        "{\"command\":\"git merge --ff-only int/x\"}",
        "{\"command\":\"git checkout main\"}",
        "{\"command\":\"git stash pop\"}",
        "{\"command\":\"git rebase main\"}",
        "{\"command\":\"git pull\"}",
        "{\"command\":\"zig fmt src/a.zig\"}",
    };
    for (commands) |command| {
        var t = try Fixture.init(.subagent, "Fix src/a.zig.");
        defer t.deinit();
        const read_a: notes.Call = test_call("read", "{\"path\":\"src/a.zig\",\"offset\":1}");
        _ = try t.round(&.{read_a}, 0);
        _ = try t.round(&.{test_call("bash", command)}, 0);
        try testing.expectEqual(0, t.focus.count.get(.idle));
        _ = try t.round(&.{read_a}, 0);
        try testing.expectEqual(0, t.focus.count.get(.reread));
    }
}

test "focus: a script sent again after a failed script repeats its reads; they are not rereads" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const nested_read: []const notes.Nested =
        &.{.{ .name = "read", .args_json = "{\"path\":\"src/a.zig\",\"offset\":1}" }};
    const failed: notes.Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "",
        .is_error = true,
        .nested = nested_read,
    };
    const passed: notes.Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "",
        .is_error = false,
        .nested = nested_read,
    };
    _ = try t.round(&.{failed}, 0);
    _ = try t.round(&.{passed}, 0);
    try testing.expectEqual(0, t.focus.count.get(.reread));
    // After a script that worked, the same read is a reread.
    _ = try t.round(&.{passed}, 0);
    try testing.expectEqual(1, t.focus.count.get(.reread));
}

test "focus: a script sent again after a read miss outside the error flag repeats no reread" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const nested_read: []const notes.Nested =
        &.{.{ .name = "read", .args_json = "{\"path\":\"src/a.zig\",\"offset\":1}" }};
    const missed: notes.Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "",
        .is_error = false,
        .unflagged = .read_miss,
        .nested = nested_read,
    };
    var passed = missed;
    passed.unflagged = .none;
    _ = try t.round(&.{missed}, 0);
    _ = try t.round(&.{passed}, 0);
    try testing.expectEqual(0, t.focus.count.get(.reread));
}

test "focus: uses outside the project count; the agent's own /tmp folder and a task that asks for them do not" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    // Its own scratch folder, the worktree's repository, the system's temporary files.
    _ = try t.round(&.{test_call("bash", "{\"command\":\"mkdir -p /tmp/mine && ls\"}")}, 0);
    _ = try t.round(&.{test_call("read", "{\"path\":\"/tmp/mine/out.txt\"}")}, 0);
    _ = try t.round(&.{test_call("read", "{\"path\":\"/var/folders/x/y.txt\"}")}, 0);
    try testing.expectEqual(0, t.focus.count.get(.external));
    try testing.expectEqualStrings(
        "",
        try t.round(&.{test_call("read", "{\"path\":\"/Users/dev/other/x.zig\"}")}, 0),
    );
    try testing.expectEqualStrings(
        "[ymir focus] 2 uses outside this project (other repositories, /tmp clones, the web); " ++
            "task: Fix src/a.zig.",
        try t.round(&.{test_call("bash", "{\"command\":\"curl https://example.com\"}")}, 0),
    );
    var asks = try Fixture.init(.subagent, "Compare with the upstream repository.");
    defer asks.deinit();
    _ = try asks.round(
        &.{ test_call("web_fetch", "{}"), test_call("read", "{\"path\":\"/tmp/clone/x\"}") },
        0,
    );
    try testing.expectEqual(0, asks.focus.count.get(.external));
}

test "focus: idle needs rounds and active time; subagent before first check has lower limit" {
    var t = try Fixture.init(.subagent, "Fix src/a.zig.");
    defer t.deinit();
    const look: notes.Call = test_call("grep", "{\"path\":\"src/a.zig\"}");
    // Many quick rounds are not idle.
    for (0..FIRST_CHECK) |_| try testing.expectEqualStrings("", try t.round(&.{look}, 1000));
    // A long gap is a wait: it adds GAP_MS_MAX, and the active time passes its limit.
    try testing.expect(std.mem.startsWith(u8, try t.round(&.{look}, 60 * MIN), "[ymir focus] 13 " ++
        "tool rounds and 5 min active without a detected edit, check, test or commit call; " ++
        "task: Fix src/a.zig.. Choose one"));
    try testing.expectEqual(GAP_MS_MAX + FIRST_CHECK * 1000, t.focus.idle_ms);
    // After progress, a subagent has the role's limit.
    _ = try t.round(&.{test_call("check", "{}")}, 0);
    for (0..FIRST_CHECK + 1) |_| _ = try t.round(&.{look}, MIN);
    try testing.expectEqual(0, t.focus.level.get(.idle));
}

test "focus: a reviewer gets the read-only advice; an agent with focus off gets no note" {
    var reviewer = try Fixture.init(.reviewer, "Review src/a.zig.");
    defer reviewer.deinit();
    const read_b: notes.Call = test_call(
        "read",
        "{\"path\":\"src/a.zig\",\"offset\":1,\"limit\":9}",
    );
    for (0..4) |_| _ = try reviewer.round(&.{read_b}, 0);
    try testing.expect(
        std.mem.endsWith(u8, try reviewer.round(&.{read_b}, 0), "Read-only work stays read-only."),
    );
    var off = try Fixture.init(.off, "Fix src/a.zig.");
    defer off.deinit();
    for (0..8) |_| try testing.expectEqualStrings("", try off.round(&.{read_b}, 0));
}

test "focus: the anchor preserves plan step criteria and multi-line goals, cut at ANCHOR_MAX" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "Plan P3 step 2: Parse (accept: tests pass; no leaks)",
        try anchor_of(arena, "", .{
            .plan = 3,
            .step = 2,
            .title = "Parse",
            .accept = &.{ "tests pass", "no leaks" },
        }),
    );
    try testing.expectEqualStrings(
        "Plan P3 step 2: Parse\nAlso handle UTF-8 boundaries.",
        try anchor_of(arena, "Also handle UTF-8 boundaries.", .{
            .plan = 3,
            .step = 2,
            .title = "Parse",
        }),
    );
    try testing.expectEqualStrings(
        "First line.\nSecond.",
        try anchor_of(arena, "\n  \n  First line.  \nSecond.", null),
    );
    var long: [ANCHOR_MAX + 200]u8 = undefined;
    for (0..(ANCHOR_MAX + 200) / 2) |index| long[2 * index ..][0..2].* = "\xc3\xa9".*;
    const anchor = try anchor_of(arena, &long, null);
    try testing.expectEqual(ANCHOR_MAX, anchor.len);
    try testing.expect(std.unicode.utf8ValidateSlice(anchor));
}
