//! The user's question card of ask_user{}. The codemode call runs on the agent's thread and
//! waits; the runner's loop owns the wire. `Card` is the one slot between them: the call posts
//! its questions, the runner opens a `request/dialog` select whose title is ASK_TITLE and the
//! questions as JSON, and the client's answer (a `DialogResult` whose value is
//! `{"answers":[{"picked":[0],"text":""},...]}`) goes back to the call, which turns it into text
//! for the model and writes each answer to ymir.db's `ask_log`.
//!
//! A question with a `key` whose answer the user asked ymir to remember (`remember` in its
//! answer) gets that answer for 90 days, in the same folder, without a card.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const agent_module = @import("agent.zig");
const catalog_module = @import("../codemode/catalog.zig");
const clock_module = @import("../clock.zig");
const sqlite = @import("../store/sqlite.zig");
const ymir_db = @import("../store/ymir_db.zig");
const backlog = @import("../subagent/backlog.zig");
const guard = @import("../sandbox/guard.zig");
const home_secrets = @import("../platform/secrets.zig");

/// The title prefix that tells a client the select is ask_user's card.
pub const ASK_TITLE = "ymir.ask_user ";
/// The options of a hidden path's grant card, as the user sees them.
pub const GRANT_SESSION = "Allow for this session";
pub const GRANT_PROJECT = "Allow for this project";
pub const GRANT_DENY = "Deny";
pub const GRANT_OPTIONS = [_][]const u8{ GRANT_SESSION, GRANT_PROJECT, GRANT_DENY };
/// What a grant card's call gets back (the answer as the tag's name): the layer the runner
/// saved the grant to, a denial, or a grant the runner could not save.
pub const GrantAnswer = enum { session, project, deny, not_saved };
const GRANT_CHOICES = [_]GrantAnswer{ .session, .project, .deny };
comptime {
    assert(GRANT_OPTIONS.len == GRANT_CHOICES.len);
}

/// The answer of a grant card's option; null: not an option.
pub fn grant_choice(option: []const u8) ?GrantAnswer {
    for (GRANT_OPTIONS, GRANT_CHOICES) |item, choice| {
        if (std.mem.eql(u8, item, option)) return choice;
    }
    return null;
}
/// The questions of one card.
pub const QUESTIONS_MAX = 20;
/// The options of one question that the answer text reads.
pub const OPTIONS_MAX = 500;
/// The bytes of one card's questions and of one answer.
pub const QUESTIONS_BYTES_MAX = 256 << 10;
pub const ANSWER_BYTES_MAX = 256 << 10;
/// The longest a call waits for the user: then the card closes.
pub const WAIT_MS_MAX: i64 = 24 * 3600 * 1000;
/// How often the waiting call looks at the slot.
pub const POLL_MS: i64 = 20;
/// How long a remembered answer holds.
pub const REMEMBER_MS: i64 = 90 * 24 * 3600 * 1000;
/// The `ask_log` key of a remembered answer: this prefix and the question's key.
pub const REMEMBER_PREFIX = "remember:";

pub const STOPPED = "The user stopped the run before answering.";
pub const DISMISSED = "The user dismissed the questions without answering. Do not ask again " ++
    "right away: go on with what you can, or say what you need.";
pub const TIMED_OUT = "The user did not answer within 24 h; the card closed. Go on with what " ++
    "you can, or say what you need.";
pub const BUSY = "ask_user: another question card is open; wait for its answer.";
pub const NO_CARD =
    "ask_user: this run has no user card; a subagent asks its parent: msg{call=true, text=...}";
pub const DELEGATED = "(left to you: choose, and say what you chose and why)";

pub const State = enum {
    idle,
    /// The call posted questions; the runner has not opened the card yet.
    posted,
    /// The card is on the wire.
    open,
    answered,
    dismissed,
    /// The call stopped waiting while the card was open: the runner closes it.
    withdrawn,
    /// The session closed while the call waited: the call stops.
    closed,
};

pub const Outcome = union(enum) {
    /// The answer value (`{"answers":[...]}`), in the call's arena.
    answered: []const u8,
    dismissed,
    stopped,
    /// Another card is open.
    busy,
    timed_out,
};

/// The slot between the waiting call and the runner. Must not move while either holds it.
pub const Card = struct {
    gpa: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    state: State = .idle,
    questions: std.ArrayList(u8) = .empty,
    /// The hidden path of a grant card (`ask_grant`): `questions` is its title. Empty:
    /// ask_user's questions.
    grant: std.ArrayList(u8) = .empty,
    answer: std.ArrayList(u8) = .empty,
    /// Wakes the runner's loop after a post; none: the loop's poll finds it.
    wake: agent_module.Wake = .none,

    pub fn init(gpa: Allocator, io: std.Io) Card {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(card: *Card) void {
        card.questions.deinit(card.gpa);
        card.grant.deinit(card.gpa);
        card.answer.deinit(card.gpa);
        card.* = undefined;
    }

    /// The call's side: posts `questions_json` and waits for the answer, a stop or
    /// `wait_ms_max`.
    pub fn ask(
        card: *Card,
        arena: Allocator,
        questions_json: []const u8,
        stop: *const std.atomic.Value(bool),
        wait_ms_max: i64,
    ) Allocator.Error!Outcome {
        return card.post_and_wait(arena, questions_json, "", stop, wait_ms_max);
    }

    /// The grant card of a hidden path: a select whose title is `title` and whose options are
    /// GRANT_OPTIONS; the answer is the option, as the runner's `resolve` gives it.
    pub fn ask_grant(
        card: *Card,
        arena: Allocator,
        path: []const u8,
        title: []const u8,
        stop: *const std.atomic.Value(bool),
        wait_ms_max: i64,
    ) Allocator.Error!Outcome {
        assert(path.len > 0);
        return card.post_and_wait(arena, title, path, stop, wait_ms_max);
    }

    fn post_and_wait(
        card: *Card,
        arena: Allocator,
        text: []const u8,
        grant: []const u8,
        stop: *const std.atomic.Value(bool),
        wait_ms_max: i64,
    ) Allocator.Error!Outcome {
        assert(text.len <= QUESTIONS_BYTES_MAX);
        assert(wait_ms_max >= 0);
        if (stop.load(.acquire)) return .stopped;
        {
            card.mutex.lockUncancelable(card.io);
            defer card.mutex.unlock(card.io);
            if (card.state != .idle) return .busy;
            card.questions.clearRetainingCapacity();
            try card.questions.appendSlice(card.gpa, text);
            card.grant.clearRetainingCapacity();
            try card.grant.appendSlice(card.gpa, grant);
            card.answer.clearRetainingCapacity();
            card.state = .posted;
        }
        card.wake.call();
        const rounds_max: u64 = @intCast(@divFloor(wait_ms_max, POLL_MS) + 1);
        var round: u64 = 0;
        while (round < rounds_max) : (round += 1) {
            if (try card.taken(arena, stop.load(.acquire))) |outcome| return outcome;
            card.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch |err| switch (err) {
                error.Canceled => return card.leave(.stopped),
            };
        }
        return card.leave(.timed_out);
    }

    /// The answer when one came; a stop leaves the slot. Null: the call waits on.
    fn taken(card: *Card, arena: Allocator, stopped: bool) Allocator.Error!?Outcome {
        if (stopped) return card.leave(.stopped);
        card.mutex.lockUncancelable(card.io);
        defer card.mutex.unlock(card.io);
        switch (card.state) {
            .answered => {
                const answer = try arena.dupe(u8, card.answer.items);
                card.state = .idle;
                return .{ .answered = answer };
            },
            .dismissed => {
                card.state = .idle;
                return .dismissed;
            },
            .closed => {
                card.state = .idle;
                return .stopped;
            },
            .posted, .open => return null,
            // Only this call leaves posted or open for these.
            .idle, .withdrawn => unreachable,
        }
    }

    /// The call stops waiting: a posted card never opens, an open one is closed by the runner.
    fn leave(card: *Card, outcome: Outcome) Outcome {
        assert(outcome == .stopped or outcome == .timed_out);
        card.mutex.lockUncancelable(card.io);
        defer card.mutex.unlock(card.io);
        card.state = switch (card.state) {
            .open => .withdrawn,
            .posted, .answered, .dismissed, .idle, .closed => .idle,
            .withdrawn => .withdrawn,
        };
        if (card.state == .withdrawn) card.wake.call();
        return outcome;
    }

    /// The runner's side: the questions of a posted card, in `arena`, and the card is open.
    /// Null: none is posted.
    pub fn take_posted(card: *Card, arena: Allocator) Allocator.Error!?[]const u8 {
        const posted = try card.take_posted_card(arena) orelse return null;
        return posted.text;
    }

    /// A posted card as the runner opens it.
    pub const Posted = struct {
        /// ask_user's questions, or a grant card's title.
        text: []const u8,
        /// The hidden path of a grant card; empty: ask_user's card.
        grant: []const u8,
    };

    /// The runner's side: the posted card, in `arena`, and the card is open. Null: none.
    pub fn take_posted_card(card: *Card, arena: Allocator) Allocator.Error!?Posted {
        card.mutex.lockUncancelable(card.io);
        defer card.mutex.unlock(card.io);
        if (card.state != .posted) return null;
        const posted: Posted = .{
            .text = try arena.dupe(u8, card.questions.items),
            .grant = try arena.dupe(u8, card.grant.items),
        };
        card.state = .open;
        return posted;
    }

    /// The client's answer to the open card; null: dismissed. A card whose call left is free
    /// again; any other state keeps the late answer out.
    pub fn resolve(card: *Card, answer: ?[]const u8) Allocator.Error!void {
        card.mutex.lockUncancelable(card.io);
        defer card.mutex.unlock(card.io);
        switch (card.state) {
            .open => {
                const given = answer orelse {
                    card.state = .dismissed;
                    return;
                };
                card.answer.clearRetainingCapacity();
                try card.answer.appendSlice(card.gpa, given);
                card.state = .answered;
            },
            .withdrawn => card.state = .idle,
            .idle, .posted, .answered, .dismissed, .closed => {},
        }
    }

    /// The runner's side when the session closes: a waiting call stops at its next poll, and
    /// a card that its call left is free.
    pub fn close(card: *Card) void {
        card.mutex.lockUncancelable(card.io);
        defer card.mutex.unlock(card.io);
        card.state = switch (card.state) {
            .posted, .open => .closed,
            .withdrawn => .idle,
            .idle, .answered, .dismissed, .closed => card.state,
        };
    }

    /// True once after the call left an open card: the runner closes it, and the slot is free.
    pub fn take_withdrawn(card: *Card) bool {
        card.mutex.lockUncancelable(card.io);
        defer card.mutex.unlock(card.io);
        if (card.state != .withdrawn) return false;
        card.state = .idle;
        return true;
    }
};

/// The most bytes of a command that a grant card's title shows.
const GRANT_COMMAND_BYTES_MAX = 4096;
/// The most hidden paths the user can deny in one session; later ones get a card each time.
const DENIED_MAX = 64;

const DENIED_BEFORE = "the user denied access to it earlier in this session";
const DENIED = "the user denied access to it";
const NOT_SAVED = "the grant could not be saved";
const SUBAGENT_NOTE = "a subagent cannot allow it: ask your orchestrator (msg); its own call on " ++
    "the path asks the user, and an Allow for this project reaches you";

/// The grant on deny of a hidden path that a sandbox-refused bash command's output names: the
/// user's select card (GRANT_OPTIONS), whose answer the runner writes to the session's or the
/// project's `secret_grants`, in force before it answers: the next shell does not hide the
/// path, and a revoke there hides it again. A Deny holds for the session (no second card). A
/// subagent gets no card: it asks its orchestrator.
/// Must not move while the harness holds its `hook`.
pub const GrantCard = struct {
    gpa: Allocator,
    io: std.Io,
    /// Null: a subagent; it gets SUBAGENT_NOTE and no card.
    card: ?*Card,
    wait_ms_max: i64 = WAIT_MS_MAX,
    mutex: std.Io.Mutex = .init,
    /// The paths the user denied in this session, in `gpa`, under `mutex`.
    denied: std.ArrayList([]const u8) = .empty,

    pub fn deinit(grant: *GrantCard) void {
        for (grant.denied.items) |path| grant.gpa.free(path);
        grant.denied.deinit(grant.gpa);
        grant.* = undefined;
    }

    pub fn hook(grant: *GrantCard) guard.SecretGrant {
        return .{ .context = grant, .line_fn = line_entry };
    }

    fn line_entry(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        command: []const u8,
        stop: *const std.atomic.Value(bool),
    ) Allocator.Error![]const u8 {
        const grant: *GrantCard = @ptrCast(@alignCast(context));
        return grant.line(arena, path, command, stop);
    }

    /// The seam of the in-process hard locks: a tool call on a hidden path.
    pub fn seam(grant: *GrantCard) home_secrets.Offer {
        return .{ .context = grant, .offer_fn = offer_entry };
    }

    fn offer_entry(
        context: *anyopaque,
        arena: Allocator,
        path: []const u8,
        tool: []const u8,
        what: []const u8,
    ) Allocator.Error!home_secrets.Offered {
        const grant: *GrantCard = @ptrCast(@alignCast(context));
        const note = try grant.offer(arena, path, tool, what, &never_stopped) orelse
            return .{ .granted = true };
        return .{ .granted = false, .note = note };
    }

    /// A tool call's card waits for the user, the session's end or WAIT_MS_MAX.
    const never_stopped: std.atomic.Value(bool) = .init(false);

    /// The line the refused command gets: the path is allowed now, or why not.
    pub fn line(
        grant: *GrantCard,
        arena: Allocator,
        path: []const u8,
        command: []const u8,
        stop: *const std.atomic.Value(bool),
    ) Allocator.Error![]const u8 {
        assert(path.len > 0);
        const note = try grant.offer(arena, path, "bash", command, stop) orelse return arena.print(
            "ymir: the user allowed {s}; the next bash command can read it: run the " ++
                "command again.\n",
            .{path},
        );
        return arena.print(
            "ymir: {s} is hidden by the sandbox (only its owner can read it); {s}.\n",
            .{ path, note },
        );
    }

    /// Null: the path is allowed now; else why not.
    fn offer(
        grant: *GrantCard,
        arena: Allocator,
        path: []const u8,
        tool: []const u8,
        what: []const u8,
        stop: *const std.atomic.Value(bool),
    ) Allocator.Error!?[]const u8 {
        if (grant.was_denied(path)) return DENIED_BEFORE;
        const card = grant.card orelse return SUBAGENT_NOTE;
        const shown = what[0..@min(what.len, GRANT_COMMAND_BYTES_MAX)];
        const title = try arena.print(
            "Allow access to a hidden path?\n\n{s}\n\n{s}: {s}\n\nThe sandbox hides it: " ++
                "only its owner can read it.",
            .{ path, tool, shown },
        );
        if (title.len > QUESTIONS_BYTES_MAX) return NOT_SAVED;
        const outcome = try card.ask_grant(arena, path, title, stop, grant.wait_ms_max);
        const answer: GrantAnswer = switch (outcome) {
            .answered => |value| std.meta.stringToEnum(GrantAnswer, value) orelse .deny,
            // Another card is open: no answer, and no denial to keep.
            .busy => return DENIED,
            .dismissed, .stopped, .timed_out => .deny,
        };
        switch (answer) {
            // The runner wrote the grant and put it in force (the shells' set and the
            // locks) before it answered.
            .session, .project => return null,
            .not_saved => return NOT_SAVED,
            .deny => {
                try grant.remember_denied(path);
                return DENIED;
            },
        }
    }

    fn was_denied(grant: *GrantCard, path: []const u8) bool {
        grant.mutex.lockUncancelable(grant.io);
        defer grant.mutex.unlock(grant.io);
        for (grant.denied.items) |known| {
            if (std.mem.eql(u8, known, path)) return true;
        }
        return false;
    }

    fn remember_denied(grant: *GrantCard, path: []const u8) Allocator.Error!void {
        grant.mutex.lockUncancelable(grant.io);
        defer grant.mutex.unlock(grant.io);
        if (grant.denied.items.len >= DENIED_MAX) return;
        try grant.denied.ensureUnusedCapacity(grant.gpa, 1);
        grant.denied.appendAssumeCapacity(try grant.gpa.dupe(u8, path));
    }
};

pub const Kind = enum { choice, confirm, number, rank, text };

/// What the answer text needs of one question.
pub const Question = struct {
    text: []const u8,
    key: []const u8 = "",
    kind: Kind = .choice,
    unit: []const u8 = "",
    labels: []const []const u8 = &.{},
    /// Per label: the model's pick. A single choice keeps only the first.
    recommended: []const bool = &.{},
};

/// One question as the card needs it. Each value is a question: a field that is absent or
/// of another type is empty, and with no options the user's own text answers it.
pub fn read_question(arena: Allocator, value: std.json.Value) Allocator.Error!Question {
    const text = std.mem.trim(u8, string_of(field_of(value, "question")), " \t\r\n");
    const kind_value = field_of(value, "kind");
    const has_kind = kind_value != null and kind_value.? == .string;
    const options: []const std.json.Value = if (field_of(value, "options")) |list|
        (if (list == .array) list.array.items else &.{})
    else
        &.{};
    var kind: Kind = if (has_kind)
        std.meta.stringToEnum(Kind, kind_value.?.string) orelse .choice
    else
        .choice;
    const multi = bool_of(field_of(value, "multi"));
    const count = @min(options.len, OPTIONS_MAX);
    var labels: std.ArrayList([]const u8) = try .initCapacity(arena, @max(count, 2));
    var recommended: std.ArrayList(bool) = try .initCapacity(arena, @max(count, 2));
    var picked_one = false;
    for (options[0..count]) |option| {
        // A plain string is the label alone.
        const label = switch (option) {
            .object => |fields| string_of(fields.get("label")),
            .string => |plain| plain,
            else => "",
        };
        const pick = option == .object and bool_of(option.object.get("recommended")) and (multi or
            !picked_one);
        picked_one = picked_one or pick;
        labels.appendAssumeCapacity(std.mem.trim(u8, label, " \t\r\n"));
        recommended.appendAssumeCapacity(pick);
    }
    if (kind == .confirm and labels.items.len == 0) {
        labels.appendAssumeCapacity("Yes");
        labels.appendAssumeCapacity("No");
        recommended.appendNTimesAssumeCapacity(false, 2);
    }
    if (kind == .rank and labels.items.len < 2) kind = .choice;
    return .{
        .text = text,
        .key = std.mem.trim(u8, string_of(field_of(value, "key")), " \t\r\n"),
        .kind = kind,
        .unit = std.mem.trim(u8, string_of(field_of(value, "unit")), " \t\r\n"),
        .labels = labels.items,
        .recommended = recommended.items,
    };
}

/// One question's answer: its text ("": skipped) and whether the user asked to remember it.
pub const Given = struct {
    answer: []const u8,
    remember: bool = false,
};

pub const Reply = struct {
    /// "The user answered:" and a "Q: ..." and "A: ..." line pair per answered question.
    text: []const u8,
    /// One per question, in order.
    given: []const Given,
};

/// The model's text of an answer value; null: the value does not answer each question.
pub fn reply_of(
    arena: Allocator,
    questions: []const Question,
    answer_json: []const u8,
) Allocator.Error!?Reply {
    const value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        answer_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const answers = value.object.get("answers") orelse return null;
    if (answers != .array or answers.array.items.len < questions.len) return null;
    var text: std.Io.Writer.Allocating = .init(arena);
    text.writer.writeAll("The user answered:\n") catch return error.OutOfMemory;
    const given = try arena.alloc(Given, questions.len);
    for (questions, answers.array.items[0..questions.len], given) |question, answer, *out| {
        out.* = .{ .answer = "" };
        if (answer != .object) return null;
        const fields = answer.object;
        if (bool_of(fields.get("skipped"))) continue;
        const delegated = bool_of(fields.get("delegated"));
        const said = if (delegated) DELEGATED else try answer_text(arena, question, fields);
        if (said.len == 0) return null;
        write_field(&text.writer, "Q: ", question.text) catch return error.OutOfMemory;
        write_field(&text.writer, "A: ", said) catch return error.OutOfMemory;
        out.* = .{ .answer = said, .remember = !delegated and bool_of(fields.get("remember")) };
    }
    return .{ .text = text.written(), .given = given };
}

/// One "Q: " or "A: " field and its line end; a later line of `text` is indented by two
/// spaces, so a reader of the result finds where the field ends.
fn write_field(w: *std.Io.Writer, prefix: []const u8, text: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(prefix);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try w.writeAll("\n  ");
        try w.writeAll(line);
        first = false;
    }
    try w.writeByte('\n');
}

/// The user's own text, else the picked labels (", " between; a rank " > "), else a number.
fn answer_text(
    arena: Allocator,
    question: Question,
    fields: std.json.ObjectMap,
) Allocator.Error![]const u8 {
    const typed = std.mem.trim(u8, string_of(fields.get("text")), " \t\r\n");
    if (typed.len > 0) return typed;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    switch (question.kind) {
        .number => {
            const number: f64 = switch (fields.get("number") orelse return "") {
                .integer => |n| @floatFromInt(n),
                .float => |f| f,
                else => return "",
            };
            try number_text(w, number, question.unit);
        },
        .rank => {
            const order = fields.get("order") orelse return "";
            if (order != .array) return "";
            var count: u32 = 0;
            for (order.array.items) |item| {
                const index = index_of(item, question.labels.len) orelse continue;
                if (count > 0) w.writeAll(" > ") catch return error.OutOfMemory;
                w.writeAll(question.labels[index]) catch return error.OutOfMemory;
                count += 1;
            }
        },
        .choice, .confirm, .text => {
            const picked = fields.get("picked") orelse return "";
            if (picked != .array) return "";
            var count: u32 = 0;
            var recommended = false;
            for (picked.array.items) |item| {
                const index = index_of(item, question.labels.len) orelse continue;
                if (count > 0) w.writeAll(", ") catch return error.OutOfMemory;
                w.writeAll(question.labels[index]) catch return error.OutOfMemory;
                recommended = recommended or question.recommended[index];
                count += 1;
            }
            if (recommended and
                count == 1) w.writeAll(" (your recommendation)") catch return error.OutOfMemory;
        },
    }
    return out.written();
}

/// A whole number without decimals, else two; then the unit.
fn number_text(w: *std.Io.Writer, number: f64, unit: []const u8) Allocator.Error!void {
    const whole = @abs(number) < 1e15 and number == @trunc(number);
    if (whole) {
        const integer: i64 = @intFromFloat(number);
        w.print("{d}", .{integer}) catch return error.OutOfMemory;
    } else w.print("{d:.2}", .{number}) catch return error.OutOfMemory;
    if (unit.len > 0) w.print(" {s}", .{unit}) catch return error.OutOfMemory;
}

fn index_of(item: std.json.Value, len: usize) ?usize {
    if (item != .integer or item.integer < 0) return null;
    const index: u64 = @intCast(item.integer);
    if (index >= len) return null;
    return @intCast(index);
}

/// The field `name` of an object; null: absent, or `value` is not an object.
fn field_of(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn string_of(value: ?std.json.Value) []const u8 {
    const given = value orelse return "";
    return if (given == .string) given.string else "";
}

fn bool_of(value: ?std.json.Value) bool {
    const given = value orelse return false;
    return given == .bool and given.bool;
}

/// Where ask_user{} runs: the card (null: a run with no user, as a subagent), the answer log and
/// who asks.
pub const Place = struct {
    card: ?*Card,
    /// ymir.db: the answer log and the remembered answers; null: none.
    answers: ?sqlite.Db,
    cwd: []const u8,
    session: []const u8,
    clock: clock_module.Clock,
    wait_ms_max: i64 = WAIT_MS_MAX,
    /// The project's backlog: a question that names an answered item (`#N`) gets its answer
    /// and no card. Null: none.
    backlog: ?Backlog = null,

    pub const Backlog = struct { db: sqlite.Db, project: []const u8 };
};

/// ask_user{questions}: the remembered answers first; the other questions go on one card and
/// the call waits for the user's answer.
pub fn ask_user(
    arena: Allocator,
    place: Place,
    args_json: []const u8,
    stop: *const std.atomic.Value(bool),
) Allocator.Error!catalog_module.Result {
    const args = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = "ask_user: arguments are not JSON", .failed = true },
    };
    const list = questions_of(args) orelse return .{
        .text = "ask_user: no questions",
        .failed = true,
    };
    if (list.len > QUESTIONS_MAX)
        return .{ .text = "ask_user: at most 20 questions on one card", .failed = true };
    var questions: std.ArrayList(Question) = try .initCapacity(arena, list.len);
    for (list) |value| questions.appendAssumeCapacity(try read_question(arena, value));
    // The user answered these in the backlog already: no card asks them again.
    var known: std.Io.Writer.Allocating = .init(arena);
    var asked_values: std.ArrayList(std.json.Value) = try .initCapacity(arena, list.len);
    var asked: std.ArrayList(Question) = try .initCapacity(arena, list.len);
    for (questions.items, list) |question, value| {
        if (try backlog_answer(arena, place, question.text)) |item| {
            write_field(&known.writer, "Q: ", question.text) catch return error.OutOfMemory;
            write_field(
                &known.writer,
                "A: ",
                try answered_text(arena, item),
            ) catch return error.OutOfMemory;
            continue;
        }
        asked_values.appendAssumeCapacity(value);
        asked.appendAssumeCapacity(question);
    }
    if (asked.items.len == 0) return .{ .text = try std.mem.concat(
        arena,
        u8,
        &.{ "The user answered:\n", known.written() },
    ) };
    const card = place.card orelse return .{ .text = NO_CARD, .failed = true };
    if (stop.load(.acquire)) return .{ .text = STOPPED, .failed = true };

    const now = place.clock.wall_ms();
    var left_values: std.ArrayList(std.json.Value) = try .initCapacity(arena, list.len);
    var left: std.ArrayList(Question) = try .initCapacity(arena, list.len);
    for (asked.items, asked_values.items) |question, value| {
        if (try remembered(arena, place, question.key, now)) |answer| {
            write_field(&known.writer, "Q: ", question.text) catch return error.OutOfMemory;
            write_field(&known.writer, "A: ", try std.mem.concat(
                arena,
                u8,
                &.{ answer, " (remembered: the user asked ymir to keep this answer)" },
            )) catch return error.OutOfMemory;
            continue;
        }
        left_values.appendAssumeCapacity(value);
        left.appendAssumeCapacity(question);
    }
    if (left.items.len == 0) return .{ .text = try std.mem.concat(
        arena,
        u8,
        &.{ "The user answered:\n", known.written() },
    ) };

    const questions_json = std.json.Stringify.valueAlloc(
        arena,
        .{ .questions = left_values.items },
        .{},
    ) catch return error.OutOfMemory;
    if (questions_json.len > QUESTIONS_BYTES_MAX)
        return .{ .text = "ask_user: the questions are larger than 256 KiB", .failed = true };
    const answer = switch (try card.ask(arena, questions_json, stop, place.wait_ms_max)) {
        .answered => |given| given,
        .dismissed => return .{ .text = DISMISSED },
        .timed_out => return .{ .text = TIMED_OUT },
        .stopped => return .{ .text = STOPPED, .failed = true },
        .busy => return .{ .text = BUSY, .failed = true },
    };
    const reply = try reply_of(arena, left.items, answer) orelse return .{
        .text = "ask_user: the answer could not be read",
        .failed = true,
    };
    log_answers(arena, place, left.items, reply.given, now);
    return .{ .text = try std.mem.concat(arena, u8, &.{ reply.text, known.written() }) };
}

/// The backlog item with the user's verdict that `text` names (`#N`); null: none, or no backlog.
fn backlog_answer(arena: Allocator, place: Place, text: []const u8) Allocator.Error!?backlog.Item {
    const source = place.backlog orelse return null;
    return backlog.answered_in(source.db, arena, source.project, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("ask_user: the backlog did not read: {t}", .{err});
            return null;
        },
    };
}

/// "yes, do it (already answered (#3): approved)": the user's answer and verdict of a backlog item.
fn answered_text(arena: Allocator, item: backlog.Item) Allocator.Error![]const u8 {
    if (item.answer.len == 0) return arena.print(
        "{t} (already answered (#{d}))",
        .{ item.state, item.id },
    );
    return arena.print("{s} (already answered (#{d}): {t})", .{ item.answer, item.id, item.state });
}

fn questions_of(args: std.json.Value) ?[]const std.json.Value {
    if (args != .object) return null;
    const questions = args.object.get("questions") orelse return null;
    if (questions != .array or questions.array.items.len == 0) return null;
    return questions.array.items;
}

/// The answer the user asked to keep for `key` in this folder, if it is recent enough.
fn remembered(
    arena: Allocator,
    place: Place,
    key: []const u8,
    now: i64,
) Allocator.Error!?[]const u8 {
    if (key.len == 0) return null;
    const db = place.answers orelse return null;
    const stored_key = try std.mem.concat(arena, u8, &.{ REMEMBER_PREFIX, key });
    return ymir_db.ask_log_latest(
        db,
        arena,
        place.cwd,
        stored_key,
        now - REMEMBER_MS,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("ask_user: the remembered answers were not read: {t}", .{err});
            return null;
        },
    };
}

/// Each answer goes to the log; a kept one also under its remember key. Best effort: a lost
/// row loses only the record.
fn log_answers(
    arena: Allocator,
    place: Place,
    questions: []const Question,
    given: []const Given,
    now: i64,
) void {
    assert(questions.len == given.len);
    const db = place.answers orelse return;
    for (questions, given) |question, answer| {
        if (answer.answer.len == 0) continue;
        ymir_db.ask_log_put(db, .{
            .at = now,
            .cwd = place.cwd,
            .key = question.key,
            .question = question.text,
            .answer = answer.answer,
        }, place.session) catch |err| {
            std.log.warn("ask_user: the answer was not logged: {t}", .{err});
            continue;
        };
        if (!answer.remember or question.key.len == 0) continue;
        const stored_key = std.mem.concat(
            arena,
            u8,
            &.{ REMEMBER_PREFIX, question.key },
        ) catch continue;
        ymir_db.ask_log_put(db, .{
            .at = now,
            .cwd = place.cwd,
            .key = stored_key,
            .question = question.text,
            .answer = answer.answer,
        }, place.session) catch |err| {
            std.log.warn("ask_user: the kept answer was not logged: {t}", .{err});
        };
    }
}

const testing = std.testing;

fn questions_of_text(arena: Allocator, json: []const u8) ![]Question {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const list = questions_of(value).?;
    const out = try arena.alloc(Question, list.len);
    for (list, out) |item, *question| question.* = try read_question(arena, item);
    return out;
}

test "ask card: each value is a question; confirm, rank and radio defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Not an object: an empty choice with no options.
    const none = try read_question(arena, .null);
    try testing.expectEqualStrings("", none.text);
    try testing.expectEqual(Kind.choice, none.kind);
    try testing.expectEqual(@as(usize, 0), none.labels.len);
    const loose = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "[{\"question\":\"  \",\"kind\":\"text\"},{\"question\":\"Why?\"}," ++
            "{\"question\":\"Why?\",\"options\":[]},{\"question\":7,\"kind\":\"bogus\"}]",
        .{},
    );
    const empty = try read_question(arena, loose.array.items[0]);
    try testing.expectEqualStrings("", empty.text);
    try testing.expectEqual(Kind.text, empty.kind);
    // No options and no kind: a choice the user's own text answers.
    for (loose.array.items[1..3]) |item| {
        const free = try read_question(arena, item);
        try testing.expectEqualStrings("Why?", free.text);
        try testing.expectEqual(Kind.choice, free.kind);
        try testing.expectEqual(@as(usize, 0), free.labels.len);
    }
    // A question that is not a string is empty; an unknown kind is a choice.
    const odd = try read_question(arena, loose.array.items[3]);
    try testing.expectEqualStrings("", odd.text);
    try testing.expectEqual(Kind.choice, odd.kind);

    const questions = try questions_of_text(arena,
        \\{"questions":[
        \\{"question":"Ship it?","kind":"confirm"},
        \\{"question":"Order?","kind":"rank","options":[{"label":"Only"}]},
        \\{"question":"Which?","options":[{"label":"A","recommended":true},{"label":"B","recommended":true}]},
        \\{"question":"Which ones?","multi":true,"options":[{"label":"A","recommended":true},{"label":"B","recommended":true}]},
        \\{"question":" Plain? ","key":" k ","options":["X"," Y "]}]}
    );
    try testing.expectEqual(Kind.confirm, questions[0].kind);
    try testing.expectEqual(@as(usize, 2), questions[0].labels.len);
    try testing.expectEqualStrings("Yes", questions[0].labels[0]);
    try testing.expectEqualStrings("No", questions[0].labels[1]);
    // A rank needs two options: with fewer it is a choice.
    try testing.expectEqual(Kind.choice, questions[1].kind);
    // A radio keeps only its first recommendation; checkboxes keep each.
    try testing.expectEqualSlices(bool, &.{ true, false }, questions[2].recommended);
    try testing.expectEqualSlices(bool, &.{ true, true }, questions[3].recommended);
    // A plain string option is its label; text, key and labels are trimmed.
    try testing.expectEqualStrings("Plain?", questions[4].text);
    try testing.expectEqualStrings("k", questions[4].key);
    try testing.expectEqualStrings("Y", questions[4].labels[1]);
}

test "ask card: the answer text names the picks, the typed text, a number, an order and a delegation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const questions = try questions_of_text(arena,
        \\{"questions":[
        \\{"question":"Which database?","options":[{"label":"SQLite","recommended":true},{"label":"Postgres"}]},
        \\{"question":"Which ones?","multi":true,"options":[{"label":"A"},{"label":"B"},{"label":"C"}]},
        \\{"question":"Name?","kind":"text"},
        \\{"question":"How many?","kind":"number","unit":"subagents"},
        \\{"question":"Rate?","kind":"number"},
        \\{"question":"Order?","kind":"rank","options":[{"label":"X"},{"label":"Y"}]},
        \\{"question":"Skipped?","options":[{"label":"A"}]},
        \\{"question":"Up to you?","options":[{"label":"A"}]},
        \\{"question":"Two\nlines?","kind":"text"}]}
    );
    const reply = (try reply_of(arena, questions,
        \\{"answers":[
        \\{"picked":[0],"text":""},
        \\{"picked":[0,2,9,-1],"text":""},
        \\{"picked":[],"text":"  ymir  "},
        \\{"picked":[],"text":"","number":3},
        \\{"picked":[],"text":"","number":2.5},
        \\{"picked":[],"text":"","order":[1,0]},
        \\{"picked":[],"text":"","skipped":true},
        \\{"picked":[],"text":"","delegated":true,"remember":true},
        \\{"picked":[],"text":"first\nsecond","remember":true}]}
    )).?;
    try testing.expectEqualStrings(
        \\The user answered:
        \\Q: Which database?
        \\A: SQLite (your recommendation)
        \\Q: Which ones?
        \\A: A, C
        \\Q: Name?
        \\A: ymir
        \\Q: How many?
        \\A: 3 subagents
        \\Q: Rate?
        \\A: 2.50
        \\Q: Order?
        \\A: Y > X
        \\Q: Up to you?
        \\A: (left to you: choose, and say what you chose and why)
        \\Q: Two
        \\  lines?
        \\A: first
        \\  second
        \\
    , reply.text);
    // A skipped question has no answer; a delegation is never kept.
    try testing.expectEqualStrings("", reply.given[6].answer);
    try testing.expect(!reply.given[7].remember);
    try testing.expect(reply.given[8].remember);
    // Too few answers, an empty answer or no answers list: not an answer.
    try testing.expectEqual(@as(?Reply, null), try reply_of(arena, questions, "{\"answers\":[]}"));
    try testing.expectEqual(
        @as(?Reply, null),
        try reply_of(arena, questions[0..1], "{\"answers\":[{\"picked\":[],\"text\":\" \"}]}"),
    );
    try testing.expectEqual(
        @as(?Reply, null),
        try reply_of(arena, questions[0..1], "{\"cancelled\":true}"),
    );
    try testing.expectEqual(@as(?Reply, null), try reply_of(arena, questions[0..1], "not json"));
}

/// A call to ask_user{} on its own thread, as the agent's codemode call.
const Asker = struct {
    place: Place,
    args: []const u8,
    stop: std.atomic.Value(bool) = .init(false),
    arena: std.heap.ArenaAllocator,
    result: catalog_module.Result = .{ .text = "" },

    fn run(asker: *Asker) void {
        asker.result = ask_user(
            asker.arena.allocator(),
            asker.place,
            asker.args,
            &asker.stop,
        ) catch .{ .text = "out of memory", .failed = true };
    }
};

/// The runner's side: waits for a posted card and opens it. Null: none came in time.
fn take_posted_wait(card: *Card, arena: Allocator) !?[]const u8 {
    for (0..2000) |_| {
        if (try card.take_posted(arena)) |questions| return questions;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return null;
}

const DATABASE_ARGS =
    \\{"questions":[{"question":"Which database?","key":"db","options":[{"label":"SQLite","recommended":true},{"label":"Postgres"}]}]}
;

test "ask card: the call waits for the answer, logs it, and a kept answer answers the next call without a card" {
    var home = try ymir_db.TestHome.init();
    defer home.deinit();
    var db = try home.open_db();
    defer db.close();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_000_000 };
    var card: Card = .init(testing.allocator, testing.io);
    defer card.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const place: Place = .{
        .card = &card,
        .answers = db,
        .cwd = "/here",
        .session = "s_1",
        .clock = fake_clock.clock(),
    };

    var asker: Asker = .{
        .place = place,
        .args = DATABASE_ARGS,
        .arena = .init(testing.allocator),
    };
    defer asker.arena.deinit();
    const thread = try std.Thread.spawn(.{}, Asker.run, .{&asker});
    const questions = (try take_posted_wait(&card, arena)) orelse {
        asker.stop.store(true, .release);
        thread.join();
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings("{\"questions\":[{\"question\":\"Which database?\",\"key\":\"" ++
        "db\",\"options\":[{\"label\":\"SQLite\",\"recommended\":true},{\"label\":\"Postgres\"}]" ++
        "}]}", questions);
    try card.resolve("{\"answers\":[{\"picked\":[0],\"text\":\"\",\"remember\":true}]}");
    thread.join();
    try testing.expect(!asker.result.failed);
    try testing.expectEqualStrings(
        "The user answered:\nQ: Which database?\nA: SQLite (your recommendation)\n",
        asker.result.text,
    );
    // The answer and its kept copy are in the log.
    const logged = try ymir_db.ask_log_find(db, arena, "/here", "", 10);
    try testing.expectEqual(@as(usize, 2), logged.len);
    try testing.expectEqualStrings(
        "SQLite (your recommendation)",
        (try ymir_db.ask_log_latest(db, arena, "/here", "remember:db", 0)).?,
    );

    // The same key again: answered from the log, and no card opens.
    fake_clock.wall += 1000;
    var stop: std.atomic.Value(bool) = .init(false);
    const again = try ask_user(arena, place, DATABASE_ARGS, &stop);
    try testing.expect(!again.failed);
    try testing.expectEqualStrings("The user answered:\nQ: Which database?\nA: SQLite (your " ++
        "recommendation) (remembered: the user asked ymir to keep this answer)\n", again.text);
    try testing.expectEqual(State.idle, card.state);
    // Another folder, or after 90 days, the card asks again: here it times out at once.
    var other = place;
    other.cwd = "/there";
    other.wait_ms_max = 0;
    try testing.expectEqualStrings(
        TIMED_OUT,
        (try ask_user(arena, other, DATABASE_ARGS, &stop)).text,
    );
    fake_clock.wall += REMEMBER_MS;
    var late = place;
    late.wait_ms_max = 0;
    try testing.expectEqualStrings(
        TIMED_OUT,
        (try ask_user(arena, late, DATABASE_ARGS, &stop)).text,
    );
    try testing.expectEqual(State.idle, card.state);
}

test "ask card: a dismissal, a stop while open and a stop before the card" {
    var card: Card = .init(testing.allocator, testing.io);
    defer card.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1 };
    const place: Place = .{
        .card = &card,
        .answers = null,
        .cwd = "/here",
        .session = "s_1",
        .clock = fake_clock.clock(),
    };

    // A dismissal is no failure: the model goes on.
    {
        var asker: Asker = .{
            .place = place,
            .args = DATABASE_ARGS,
            .arena = .init(testing.allocator),
        };
        defer asker.arena.deinit();
        const thread = try std.Thread.spawn(.{}, Asker.run, .{&asker});
        const posted = try take_posted_wait(&card, arena);
        if (posted != null) try card.resolve(null) else asker.stop.store(true, .release);
        thread.join();
        try testing.expect(posted != null);
        try testing.expect(!asker.result.failed);
        try testing.expectEqualStrings(DISMISSED, asker.result.text);
    }
    // A stop while the card is open: the call ends, the runner closes the card once, and a
    // late answer changes nothing.
    {
        var asker: Asker = .{
            .place = place,
            .args = DATABASE_ARGS,
            .arena = .init(testing.allocator),
        };
        defer asker.arena.deinit();
        const thread = try std.Thread.spawn(.{}, Asker.run, .{&asker});
        const posted = try take_posted_wait(&card, arena);
        asker.stop.store(true, .release);
        thread.join();
        try testing.expect(posted != null);
        try testing.expect(asker.result.failed);
        try testing.expectEqualStrings(STOPPED, asker.result.text);
        try testing.expect(card.take_withdrawn());
        try testing.expect(!card.take_withdrawn());
        try card.resolve("{\"answers\":[{\"picked\":[0],\"text\":\"\"}]}");
        try testing.expectEqual(State.idle, card.state);
    }
    // A stop before the call posts: no card.
    var stop: std.atomic.Value(bool) = .init(true);
    const stopped = try ask_user(arena, place, DATABASE_ARGS, &stop);
    try testing.expect(stopped.failed);
    try testing.expectEqualStrings(STOPPED, stopped.text);
    try testing.expectEqual(@as(?[]const u8, null), try card.take_posted(arena));
}

test "ask card: a second card while one is open, a run with no card and bad questions" {
    var card: Card = .init(testing.allocator, testing.io);
    defer card.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1 };
    var place: Place = .{
        .card = &card,
        .answers = null,
        .cwd = "/here",
        .session = "s_1",
        .clock = fake_clock.clock(),
        .wait_ms_max = 0,
    };
    var stop: std.atomic.Value(bool) = .init(false);
    card.state = .open;
    const busy = try ask_user(arena, place, DATABASE_ARGS, &stop);
    try testing.expect(busy.failed);
    try testing.expectEqualStrings(BUSY, busy.text);
    card.state = .idle;

    const cases = [_]struct { args: []const u8, text: []const u8 }{
        .{ .args = "nope", .text = "ask_user: arguments are not JSON" },
        .{ .args = "{\"questions\":[]}", .text = "ask_user: no questions" },
    };
    for (cases) |case| {
        const result = try ask_user(arena, place, case.args, &stop);
        try testing.expect(result.failed);
        try testing.expectEqualStrings(case.text, result.text);
    }
    place.card = null;
    const subagent = try ask_user(arena, place, DATABASE_ARGS, &stop);
    try testing.expect(subagent.failed);
    try testing.expectEqualStrings(NO_CARD, subagent.text);
}

test "ask card: a question that names an answered backlog item gets its answer and no card" {
    const store = @import("../store/store.zig");
    var refusal: store.Refusal = .{};
    var planner_db = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner_db.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const approved = (try backlog.add(
        planner_db,
        "p1",
        .{ .kind = .question, .text = "Use SQLite?", .actor = .user },
        1,
    )).ok;
    _ = try backlog.answer(
        planner_db,
        "p1",
        approved,
        .{ .verdict = .approved, .text = "yes, do it" },
        2,
    );
    const rejected = (try backlog.add(
        planner_db,
        "p1",
        .{ .kind = .question, .text = "Drop Windows?", .actor = .user },
        3,
    )).ok;
    _ = try backlog.answer(planner_db, "p1", rejected, .{ .verdict = .rejected }, 4);
    const open = (try backlog.add(
        planner_db,
        "p1",
        .{ .kind = .question, .text = "Ship Friday?", .actor = .user },
        5,
    )).ok;
    var fake_clock: clock_module.FakeClock = .{ .wall = 10 };
    // No card at all: the answers come from the backlog, so the call needs none.
    const place: Place = .{
        .card = null,
        .answers = null,
        .cwd = "/here",
        .session = "s_1",
        .clock = fake_clock.clock(),
        .backlog = .{ .db = planner_db, .project = "p1" },
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const args = try arena.print("{{\"questions\":[{{\"question\":\"Use SQLite (#{d})?\",\"kind" ++
        "\":\"confirm\"}},{{\"question\":\"Drop it, #{d}?\",\"kind\":\"confirm\"}}]}}", .{
        approved,
        rejected,
    });
    const result = try ask_user(arena, place, args, &stop);
    try testing.expect(!result.failed);
    const expected = try arena.print("The user answered:\nQ: Use SQLite (#{d})?\nA: yes, do it " ++
        "(already answered (#{d}): approved)\nQ: Drop it, #{d}?\nA: rejected (already answered " ++
        "(#{d}))\n", .{ approved, approved, rejected, rejected });
    try testing.expectEqualStrings(expected, result.text);
    // An open item, or another project's id, has no answer: the card is needed (none here).
    const open_args = try arena.print(
        "{{\"questions\":[{{\"question\":\"Ship #{d}?\",\"kind\":\"confirm\"}}]}}",
        .{open},
    );
    try testing.expectEqualStrings(NO_CARD, (try ask_user(arena, place, open_args, &stop)).text);
    var other = place;
    other.backlog = .{ .db = planner_db, .project = "p2" };
    try testing.expectEqualStrings(NO_CARD, (try ask_user(arena, other, args, &stop)).text);
}
test "secret_grant_scopes: a subagent gets no card and the note to ask its orchestrator" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var grant: GrantCard = .{ .gpa = testing.allocator, .io = testing.io, .card = null };
    defer grant.deinit();
    const note = "a subagent cannot allow it: ask your orchestrator (msg); its own call on the path " ++
        "asks the user, and an Allow for this project reaches you";
    const seam = grant.seam();
    for (0..2) |_| {
        const offered = try seam.offer_fn(seam.context, arena, "/h/.w", "read", "/h/.w");
        try testing.expect(!offered.granted);
        try testing.expectEqualStrings(note, offered.note);
    }
    const stop: std.atomic.Value(bool) = .init(false);
    try testing.expectEqualStrings(
        "ymir: /h/.w is hidden by the sandbox (only its owner can read it); " ++ note ++ ".\n",
        try grant.line(arena, "/h/.w", "cat /h/.w", &stop),
    );
    // No denial is kept: the user may still allow the path through the orchestrator.
    try testing.expectEqual(0, grant.denied.items.len);
}
