//! Worker approvals (ask v2): a worker's ask goes up its chain as one row of project.db's
//! `approval` table. Only this file writes the table, and no model tool calls it, so a model's
//! text (a msg send or reply) is never an approval.
//!
//! - `origin`: the asking worker; its own code posts the row.
//! - `holder`: who may answer the row now: the origin's parent at first; a forward moves it up
//!   the chain, to the top session (`sup:<session>`) at last.
//! - `nonce`: the asker's secret. The asker accepts only an answer on its own row with it.
//! - `answered_by`: from the row (the holder, `user` for the top's card, `policy` for no
//!   answer), never from a body.
//!
//! A wake mail (`APPROVAL_PREFIX`) tells a sleeping holder to look. It carries no authority:
//! models never see it, and `msg` refuses its prefix. Every timeout and every holder that
//! ended is a deny; with `unattended: deny` (the default) a top session with no live process
//! is a deny at once.

const std = @import("std");
const assert = std.debug.assert;
const action = @import("action.zig");
const rules = @import("rules.zig");
const layers = @import("layers.zig");
const audit = @import("audit.zig");
const check_module = @import("check.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const sqlite = @import("../store/sqlite.zig");
const db_module = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const Clock = @import("../clock.zig").Clock;

pub const Db = sqlite.Db;
pub const Error = store.OpenError || db_module.Error;
pub const Answer = audit.Answer;

/// The holder name prefix of a top session.
pub const SESSION_PREFIX = "sup:";
pub const APPROVAL_PREFIX = db_module.APPROVAL_PREFIX;
/// `answered_by` when the top session's user answered on the card.
pub const BY_USER = "user";
/// `answered_by` when nobody answered: a timeout, a holder that ended, no user.
pub const BY_POLICY = "policy";

/// The most actions of one request; the rest are not asked (and so not granted).
pub const ACTIONS_MAX: u32 = 64;
/// The longest chain: a forward past it is a deny.
pub const CHAIN_MAX: u32 = db_module.HOPS_MAX;
/// The longest body; a longer request is not posted (the ask is a deny).
pub const BODY_BYTES_MAX: u32 = 64 * 1024;
/// The most rows one take reads.
pub const TAKE_MAX: u32 = 64;
/// The longest sleep between two looks at the row while the asker waits.
pub const LOOK_MS: u64 = 200;
/// The nonce: 16 random bytes as hex.
pub const NONCE_HEX_BYTES = 32;
/// The longest holder or origin id.
pub const ID_BYTES_MAX = 256;

/// Who took the row: nobody yet, the holder's code, or the holder's model (an escalation to
/// `parent_model`). Stored in `taken` as 0, 1, 2.
pub const Taken = enum(u2) { open = 0, code = 1, model = 2 };

/// Who wrote an answer.
pub const By = enum { holder, user, policy };

pub const Unattended = layers.Unattended;

/// The asked call, as the asker's code writes it.
pub const Body = struct {
    call: []const u8 = "",
    tool: []const u8 = "",
    /// What the call does: its command, its path or its arguments.
    what: []const u8 = "",
    /// The exact asked actions, `<kind> <target>`: an allow grants these only.
    actions: []const []const u8 = &.{},
    /// The asker first, then each holder that forwarded the row.
    chain: []const []const u8 = &.{},
    /// The asker's wall clock deadline in ms.
    deadline: i64 = 0,
    /// A holder's `escalate` entry sent the row on (null: none), with the entry's `why`.
    escalate: ?layers.EscalateTo = null,
    why: []const u8 = "",

    pub fn encode(body: Body, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return std.json.Stringify.valueAlloc(arena, body, .{});
    }

    /// Null: the text is not a request body (too long, not JSON, too many items).
    pub fn decode(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?Body {
        if (text.len > BODY_BYTES_MAX) return null;
        const body = std.json.parseFromSliceLeaky(
            Body,
            arena,
            text,
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        if (body.actions.len > ACTIONS_MAX or body.chain.len > CHAIN_MAX) return null;
        return body;
    }
};

pub const Row = struct {
    id: i64,
    at: i64,
    origin: []const u8,
    holder: []const u8,
    nonce: []const u8,
    body: []const u8,
    taken: Taken,
    /// `none`: open.
    answer: Answer,
    answered_by: []const u8,
    note: []const u8,
    answered_at: i64,
};

/// An answer as the asker reads it; the texts live in the caller's arena.
pub const Reply = struct {
    answer: Answer,
    by: []const u8,
    note: []const u8 = "",

    pub fn allowed(given: Reply) bool {
        return switch (given.answer) {
            .allow_once, .allow_session, .allow_project => true,
            .none, .deny, .timeout, .unattended => false,
        };
    }
};

fn ensure(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.approval, &refusal);
}

/// Whether the table exists. Only `post` makes it: a reader never changes a project.db that
/// has no ask yet, and no table is no row.
fn exists(db: Db) Error!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'approval'",
    );
    defer statement.finalize();
    return try statement.step();
}

/// A new nonce in `buffer`.
pub fn nonce_new(io: std.Io, buffer: *[NONCE_HEX_BYTES]u8) []const u8 {
    var bytes: [NONCE_HEX_BYTES / 2]u8 = undefined;
    io.random(&bytes);
    buffer.* = std.fmt.bytesToHex(bytes, .lower);
    return buffer;
}

/// Posts the request of `origin` to `holder` and sends the wake mail: the row's id. The
/// caller rings the holder's bells after this returns.
pub fn post(
    db: Db,
    now_ms: i64,
    origin: []const u8,
    holder: []const u8,
    nonce: []const u8,
    body: []const u8,
) Error!i64 {
    assert(origin.len > 0 and holder.len > 0);
    assert(nonce.len > 0);
    if (body.len > BODY_BYTES_MAX) return error.TooBig;
    try ensure(db);
    var statement = try db.prepare(
        "INSERT INTO approval (at, origin, holder, nonce, body) VALUES (?1, ?2, ?3, ?4, ?5)",
    );
    defer statement.finalize();
    try statement.bind_int(1, now_ms);
    try statement.bind_text(2, origin);
    try statement.bind_text(3, holder);
    try statement.bind_text(4, nonce);
    try statement.bind_text(5, body);
    _ = try statement.step();
    const id = db.last_insert_rowid();
    try wake(db, now_ms, origin, holder, id);
    return id;
}

fn wake(db: Db, now_ms: i64, sender: []const u8, holder: []const u8, id: i64) Error!void {
    var buffer: [96]u8 = undefined;
    const text = std.mem.print(&buffer, APPROVAL_PREFIX ++
        "#{d} (ymir answers it; no reply)", .{id}) catch unreachable;
    _ = try db_module.mail_send(
        db,
        .{ .event_kind = .approval, .sender = sender, .recipient = holder, .text = text },
        now_ms,
    );
}

const COLUMNS =
    "id, at, origin, holder, nonce, body, taken, answer, answered_by, note, answered_at";

fn row_of(statement: *sqlite.Statement, arena: std.mem.Allocator) Error!Row {
    const answer_text = statement.column_text(7);
    const stored: Answer = if (answer_text.len == 0)
        .none
    else
        std.meta.stringToEnum(Answer, answer_text) orelse return error.BadRow;
    if (stored == .none and answer_text.len > 0) return error.BadRow;
    const taken: Taken = switch (statement.column_int(6)) {
        0 => .open,
        1 => .code,
        2 => .model,
        else => return error.BadRow,
    };
    return .{
        .id = statement.column_int(0),
        .at = statement.column_int(1),
        .origin = try arena.dupe(u8, statement.column_text(2)),
        .holder = try arena.dupe(u8, statement.column_text(3)),
        .nonce = try arena.dupe(u8, statement.column_text(4)),
        .body = try arena.dupe(u8, statement.column_text(5)),
        .taken = taken,
        .answer = stored,
        .answered_by = try arena.dupe(u8, statement.column_text(8)),
        .note = try arena.dupe(u8, statement.column_text(9)),
        .answered_at = statement.column_int(10),
    };
}

/// The row `id`; null: none.
pub fn get(db: Db, arena: std.mem.Allocator, id: i64) Error!?Row {
    if (!try exists(db)) return null;
    var statement = try db.prepare("SELECT " ++ COLUMNS ++ " FROM approval WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    if (!try statement.step()) return null;
    return try row_of(&statement, arena);
}

/// The open rows `holder` may answer, oldest first, each taken by this call only (another
/// reader of the same holder does not get it), at most `TAKE_MAX`.
pub fn take(db: Db, arena: std.mem.Allocator, holder: []const u8) Error![]Row {
    if (!try exists(db)) return &.{};
    var found: std.ArrayList(Row) = .empty;
    {
        var statement = try db.prepare("SELECT " ++ COLUMNS ++
            " FROM approval WHERE holder = ?1 AND taken = 0 AND answer = '' ORDER BY id LIMIT ?2");
        defer statement.finalize();
        try statement.bind_text(1, holder);
        try statement.bind_int(2, TAKE_MAX);
        while (try statement.step()) try found.append(arena, try row_of(&statement, arena));
    }
    var taken: std.ArrayList(Row) = .empty;
    var statement = try db.prepare(
        "UPDATE approval SET taken = 1 WHERE id = ?1 AND holder = ?2 AND taken = 0 AND answer = ''",
    );
    defer statement.finalize();
    for (found.items) |row| {
        statement.reset();
        try statement.bind_int(1, row.id);
        try statement.bind_text(2, holder);
        _ = try statement.step();
        if (db.changes() != 1) continue;
        var mine = row;
        mine.taken = .code;
        try taken.append(arena, mine);
    }
    try quiet(db, holder);
    return taken.items;
}

/// The head of the mail that hands a row to the holder's model (`parent_model`).
pub const ITEM_PREFIX = "[ymir approval item] ";

/// The answers of the holder's model (the `approval` tool).
pub const ModelAnswer = enum { allow, deny };

/// Hands row `id` to the model of `holder`: the row waits for the `approval` tool, and the
/// item mail tells the model what the row asks.
fn hand_to_model(
    db: Db,
    arena: std.mem.Allocator,
    now_ms: i64,
    row: Row,
    body: Body,
    holder: []const u8,
) Error!void {
    var statement = try db.prepare(
        "UPDATE approval SET taken = 2, body = ?1 WHERE id = ?2 AND holder = ?3 AND answer = ''",
    );
    defer statement.finalize();
    try statement.bind_text(1, try body.encode(arena));
    try statement.bind_int(2, row.id);
    try statement.bind_text(3, holder);
    _ = try statement.step();
    if (db.changes() != 1) return;
    const text = try arena.print(ITEM_PREFIX ++ "#{d}: worker {s} asks to run {s}: {s}\n{s}\n" ++
        "Why: {s}\nChain: {s}\nYour policy allows it; answer with approval{{id={d}, answer=\"all" ++
        "ow\" or \"deny\", note=\"...\"}}.", .{
        row.id,
        row.origin,
        body.tool,
        try std.mem.join(arena, ", ", body.actions),
        body.what,
        if (body.why.len > 0) body.why else "no reason given",
        try std.mem.join(arena, " -> ", body.chain),
        row.id,
    });
    _ = try db_module.mail_send(
        db,
        .{
            .event_kind = .notice,
            .sender = db_module.SENDER_YMIR,
            .recipient = holder,
            .text = text,
        },
        now_ms,
    );
}

/// The answer of `holder`'s model to a row handed to it. False: `holder` does not hold the
/// row, it was not handed to the model, or it has its answer.
pub fn answer_held(
    db: Db,
    now_ms: i64,
    id: i64,
    holder: []const u8,
    given: ModelAnswer,
    note: []const u8,
) Error!bool {
    if (!try exists(db)) return false;
    var statement = try db.prepare(
        \\UPDATE approval SET answer = ?1, answered_by = holder, note = ?2, answered_at = ?3
        \\ WHERE id = ?4 AND holder = ?5 AND taken = 2 AND answer = ''
    );
    defer statement.finalize();
    try statement.bind_text(1, @tagName(switch (given) {
        .allow => Answer.allow_once,
        .deny => Answer.deny,
    }));
    try statement.bind_text(2, note);
    try statement.bind_int(3, now_ms);
    try statement.bind_int(4, id);
    try statement.bind_text(5, holder);
    _ = try statement.step();
    return db.changes() == 1;
}

/// The top session above `id`: its parents up to the one named `sup:<session>`. Null: no
/// top within `CHAIN_MAX` hops.
fn top_of(db: Db, buffer: *[ID_BYTES_MAX]u8, id: []const u8) Error!?[]const u8 {
    var current: []const u8 = id;
    for (0..CHAIN_MAX) |_| {
        if (std.mem.startsWith(u8, current, SESSION_PREFIX)) return current;
        current = (try parent_of(db, buffer, current)) orelse return null;
    }
    return null;
}

/// The escalation of the asked actions by the holder's `escalate` entries: `user` wins.
fn escalation_of(policy: *const layers.Policy, actions: []const []const u8) ?layers.Escalation {
    var found: ?layers.Escalation = null;
    for (actions[0..@min(actions.len, ACTIONS_MAX)]) |text| {
        const target = rules.parse_target(text) orelse continue;
        const entry = policy.escalation(.{
            .kind = target.kind,
            .target = target.pattern,
        }) orelse continue;
        switch (entry.to) {
            .user => return entry,
            .parent_model => if (found == null) {
                found = entry;
            },
        }
    }
    return found;
}

/// The holder's wake mails are read once it looks: they only wake it.
fn quiet(db: Db, holder: []const u8) Error!void {
    var statement = try db.prepare("UPDATE mail SET read = 1, " ++ db_module.DELIVERED_NOW ++
        " WHERE recipient = ?1 AND read = 0 AND " ++ db_module.WAKE_SQL ++ " = 1");
    defer statement.finalize();
    try statement.bind_text(1, holder);
    _ = try statement.step();
}

/// `holder` gives back a row it took and did not answer: its next take gets it again. False:
/// `holder` does not hold the row, or it has its answer.
pub fn release(db: Db, id: i64, holder: []const u8) Error!bool {
    if (!try exists(db)) return false;
    var statement = try db.prepare(
        "UPDATE approval SET taken = 0 WHERE id = ?1 AND holder = ?2 AND answer = ''",
    );
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_text(2, holder);
    _ = try statement.step();
    return db.changes() == 1;
}

/// `holder`'s answer to row `id`. `by`: `holder` (its code or its model), `user` (its user's
/// card) or `policy` (nobody answered). False: `holder` does not hold the row, or the row has
/// its answer already.
pub fn answer(
    db: Db,
    now_ms: i64,
    id: i64,
    holder: []const u8,
    given: Answer,
    note: []const u8,
    by: By,
) Error!bool {
    assert(given != .none);
    if (!try exists(db)) return false;
    var statement = try db.prepare(
        \\UPDATE approval SET answer = ?1, answered_by = CASE WHEN ?2 = '' THEN holder ELSE ?2 END,
        \\ note = ?3, answered_at = ?4 WHERE id = ?5 AND holder = ?6 AND answer = ''
    );
    defer statement.finalize();
    try statement.bind_text(1, @tagName(given));
    try statement.bind_text(2, switch (by) {
        .holder => "",
        .user => BY_USER,
        .policy => BY_POLICY,
    });
    try statement.bind_text(3, note);
    try statement.bind_int(4, now_ms);
    try statement.bind_int(5, id);
    try statement.bind_text(6, holder);
    _ = try statement.step();
    return db.changes() == 1;
}

/// `holder` passes row `id` on to `next` with `body` (the request with `holder` added to its
/// chain) and wakes `next`. False: `holder` does not hold the row or it has its answer.
pub fn pass(
    db: Db,
    now_ms: i64,
    id: i64,
    holder: []const u8,
    next: []const u8,
    body: []const u8,
) Error!bool {
    assert(next.len > 0);
    if (body.len > BODY_BYTES_MAX) return error.TooBig;
    if (!try exists(db)) return false;
    var statement = try db.prepare("UPDATE approval SET holder = ?1, taken = 0, body = ?2 WHERE " ++
        "id = ?3 AND holder = ?4 AND answer = ''");
    defer statement.finalize();
    try statement.bind_text(1, next);
    try statement.bind_text(2, body);
    try statement.bind_int(3, id);
    try statement.bind_text(4, holder);
    _ = try statement.step();
    if (db.changes() != 1) return false;
    try wake(db, now_ms, holder, next, id);
    return true;
}

/// The asker closes its own open row with a deny of no holder (a timeout, nobody to answer,
/// a stop), so a late answer finds it closed. False: not the asker's row with this nonce, or
/// it has its answer.
pub fn close(
    db: Db,
    now_ms: i64,
    id: i64,
    origin: []const u8,
    nonce: []const u8,
    given: Answer,
    note: []const u8,
) Error!bool {
    assert(given == .deny or given == .timeout or given == .unattended);
    assert(nonce.len > 0);
    if (!try exists(db)) return false;
    var statement = try db.prepare(
        \\UPDATE approval SET answer = ?1, answered_by = ?2, note = ?3, answered_at = ?4
        \\ WHERE id = ?5 AND origin = ?6 AND nonce = ?7 AND answer = ''
    );
    defer statement.finalize();
    try statement.bind_text(1, @tagName(given));
    try statement.bind_text(2, BY_POLICY);
    try statement.bind_text(3, note);
    try statement.bind_int(4, now_ms);
    try statement.bind_int(5, id);
    try statement.bind_text(6, origin);
    try statement.bind_text(7, nonce);
    _ = try statement.step();
    return db.changes() == 1;
}

/// The parent of run `id` in `buffer`; null: no run or no parent.
pub fn parent_of(db: Db, buffer: *[ID_BYTES_MAX]u8, id: []const u8) Error!?[]const u8 {
    var statement = try db.prepare("SELECT parent FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    const parent = statement.column_text(0);
    if (parent.len == 0 or parent.len > buffer.len) return null;
    @memcpy(buffer[0..parent.len], parent);
    return buffer[0..parent.len];
}

/// A top session listens: its process has a bell row.
fn listening(db: Db, holder: []const u8) Error!bool {
    var ports: [1]u16 = undefined;
    return (try db_module.bell_ports(db, holder, &ports)).len > 0;
}

/// Run `id` is gone or ended.
pub fn ended(db: Db, id: []const u8) Error!bool {
    var statement = try db.prepare("SELECT state FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return true;
    const state = std.meta.stringToEnum(
        run_module.State,
        statement.column_text(0),
    ) orelse return error.BadRow;
    return state.terminal();
}

/// Nobody can answer `holder` now: a worker that ended, or (with `unattended: deny`) a top
/// session with no live process. The note of the deny; null: the holder may still answer.
fn unanswerable(
    db: Db,
    arena: std.mem.Allocator,
    holder: []const u8,
    unattended: Unattended,
) Error!?[]const u8 {
    if (std.mem.startsWith(u8, holder, SESSION_PREFIX)) {
        if (unattended == .deny and !try listening(db, holder)) return "no user to ask";
        return null;
    }
    if (try ended(db, holder)) return try arena.print("{s} ended", .{holder});
    return null;
}

/// The answer to `origin`'s row `id` once it is there; null: none yet. A row that is not
/// `origin`'s, or a nonce that differs, is no answer. Nobody left to answer: `unattended`.
pub fn reply(
    db: Db,
    arena: std.mem.Allocator,
    id: i64,
    origin: []const u8,
    nonce: []const u8,
    unattended: Unattended,
) Error!?Reply {
    if (nonce.len == 0) return null;
    const row = (try get(db, arena, id)) orelse return null;
    if (!std.mem.eql(u8, row.origin, origin)) return null;
    if (!std.mem.eql(u8, row.nonce, nonce)) return null;
    if (row.answer != .none)
        return .{ .answer = row.answer, .by = row.answered_by, .note = row.note };
    const note = (try unanswerable(db, arena, row.holder, unattended)) orelse return null;
    return .{ .answer = .unattended, .by = BY_POLICY, .note = note };
}

/// The start of an ask: the row posted for the asker's parent, or the answer at once when
/// nobody can answer (no parent, a parent that ended, no user).
pub const Begin = union(enum) {
    posted: i64,
    answered: Reply,
};

pub fn begin(
    db: Db,
    arena: std.mem.Allocator,
    now_ms: i64,
    origin: []const u8,
    nonce: []const u8,
    body: Body,
    unattended: Unattended,
) Error!Begin {
    var buffer: [ID_BYTES_MAX]u8 = undefined;
    const parent = (try parent_of(db, &buffer, origin)) orelse
        return .{ .answered = .{
            .answer = .unattended,
            .by = BY_POLICY,
            .note = "no parent to ask",
        } };
    if (try unanswerable(db, arena, parent, unattended)) |note| {
        return .{ .answered = .{ .answer = .unattended, .by = BY_POLICY, .note = note } };
    }
    var chained = body;
    if (chained.chain.len == 0) chained.chain = try arena.dupe([]const u8, &.{origin});
    const text = try chained.encode(arena);
    if (text.len > BODY_BYTES_MAX) return .{ .answered = .{
        .answer = .deny,
        .by = BY_POLICY,
        .note = "the request is too long",
    } };
    return .{ .posted = try post(db, now_ms, origin, parent, nonce, text) };
}

pub const Settle = struct {
    unattended: Unattended = .deny,
    timeout_ms: u64,
};

/// Waits for the answer to the asker's row `id`, up to `options.timeout_ms`: a timeout, a
/// holder that ended and a stop are each a deny, and close the row.
pub fn settle(
    db: Db,
    arena: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    id: i64,
    origin: []const u8,
    nonce: []const u8,
    options: Settle,
    stop: ?*const std.atomic.Value(bool),
) Error!Reply {
    const start_ns = clock.monotonic_ns();
    const timeout_ns = options.timeout_ms * std.time.ns_per_ms;
    // A look per LOOK_MS at least: the bound of the loop, with room for early wakes.
    const looks_max = options.timeout_ms / LOOK_MS * 4 + 8;
    var looks: u64 = 0;
    while (looks < looks_max) : (looks += 1) {
        if (try reply(db, arena, id, origin, nonce, options.unattended)) |got| {
            if (got.answer == .unattended)
                _ = try close(db, clock.wall_ms(), id, origin, nonce, .unattended, got.note);
            return got;
        }
        if (stop) |flag| if (flag.load(.acquire)) {
            _ = try close(db, clock.wall_ms(), id, origin, nonce, .deny, "the run was stopped");
            return .{ .answer = .deny, .by = BY_POLICY, .note = "the run was stopped" };
        };
        const spent = clock.monotonic_ns() -| start_ns;
        if (spent >= timeout_ns) break;
        const left_ms = (timeout_ns - spent) / std.time.ns_per_ms + 1;
        io.sleep(.fromMilliseconds(@intCast(@min(left_ms, LOOK_MS))), .awake) catch break;
    }
    // The answer may have come during the last sleep.
    if (try reply(
        db,
        arena,
        id,
        origin,
        nonce,
        options.unattended,
    )) |got| if (got.answer != .unattended) return got;
    _ = try close(db, clock.wall_ms(), id, origin, nonce, .timeout, "nobody answered in time");
    return .{ .answer = .timeout, .by = BY_POLICY, .note = "nobody answered in time" };
}

/// A holder's decision on a request, by its own policy and grants.
pub const Verdict = union(enum) {
    allow,
    /// The rule's why, else the rule.
    deny: []const u8,
    /// The rule that asks; null: no action parses, or there are none.
    ask: ?layers.Verdict,
};

/// The strictest decision of the holder's policy on the asked actions. An ask that a grant
/// covers is an allow; a grant never turns a deny. No actions, or one that does not parse: an
/// ask with no rule.
pub fn decide(
    arena: std.mem.Allocator,
    policy: *const layers.Policy,
    grants: check_module.Grants,
    actions: []const []const u8,
) error{OutOfMemory}!Verdict {
    if (actions.len == 0) return .{ .ask = null };
    var strongest: action.Decision = .allow;
    var deciding: ?layers.Verdict = null;
    for (actions[0..@min(actions.len, ACTIONS_MAX)]) |text| {
        const target = rules.parse_target(text) orelse return .{ .ask = null };
        const item: action.Action = .{ .kind = target.kind, .target = target.pattern };
        var verdict = policy.decide(item);
        if (verdict.decision == .ask and grants.granted(item)) verdict.decision = .allow;
        if (deciding == null or verdict.decision.stronger(strongest)) {
            strongest = verdict.decision;
            deciding = verdict;
        }
    }
    const verdict = deciding.?;
    return switch (strongest) {
        .allow => .allow,
        .ask => .{ .ask = verdict },
        .deny => .{ .deny = if (verdict.why.len > 0) verdict.why else try arena.print(
            "the {s} policy rule \"{s}\"",
            .{ action.layer_name(verdict.layer), verdict.rule },
        ) },
    };
}

/// The holder that answers: its id, its parent (empty: a top session, which asks its user),
/// its policy and grants.
pub const Holder = struct {
    id: []const u8,
    parent: []const u8 = "",
    policy: *const layers.Policy,
    grants: check_module.Grants = .{},
};

/// A row that only the top session's user can answer, with the rule of the top's policy that
/// asks (null: none).
pub const ForUser = struct {
    row: Row,
    body: Body,
    rule: ?layers.Verdict,
};

/// Answers by code the rows `holder` holds: allow gives `allow_once`, deny gives the rule's
/// why, an ask goes on to the parent (the chain grows). At the top an ask is for the user: the
/// rows come back for the card; a top with no user gets it only when the holder's own policy
/// has `unattended: wait`. Each row is taken first, so it is answered once. An allow that
/// an `escalate` entry matches goes to the top session's user (`user`) or to the holder's
/// own model (`parent_model`) instead; a deny stays a deny.
pub fn serve(db: Db, arena: std.mem.Allocator, now_ms: i64, holder: Holder) Error![]ForUser {
    var for_user: std.ArrayList(ForUser) = .empty;
    for (try take(db, arena, holder.id)) |row| {
        const body = (try Body.decode(arena, row.body)) orelse {
            _ = try answer(
                db,
                now_ms,
                row.id,
                holder.id,
                .deny,
                "the request did not parse",
                .holder,
            );
            continue;
        };
        const verdict = try decide(arena, holder.policy, holder.grants, body.actions);
        // A row sent to the user: the top's own deny still holds, else the card.
        if (body.escalate == .user and holder.parent.len == 0) {
            switch (verdict) {
                .deny => |why| _ = try answer(db, now_ms, row.id, holder.id, .deny, why, .holder),
                .allow, .ask => try for_user.append(
                    arena,
                    .{ .row = row, .body = body, .rule = null },
                ),
            }
            continue;
        }
        switch (verdict) {
            .allow => {
                const entry = escalation_of(holder.policy, body.actions) orelse {
                    _ = try answer(db, now_ms, row.id, holder.id, .allow_once, "", .holder);
                    continue;
                };
                var next = body;
                next.escalate = entry.to;
                next.why = entry.rule.why;
                switch (entry.to) {
                    .parent_model => try hand_to_model(db, arena, now_ms, row, next, holder.id),
                    .user => {
                        if (holder.parent.len == 0) {
                            try for_user.append(arena, .{ .row = row, .body = next, .rule = null });
                            continue;
                        }
                        var top_buffer: [ID_BYTES_MAX]u8 = undefined;
                        const top = (try top_of(db, &top_buffer, holder.parent)) orelse {
                            _ = try answer(
                                db,
                                now_ms,
                                row.id,
                                holder.id,
                                .deny,
                                "no top session to ask",
                                .holder,
                            );
                            continue;
                        };
                        if (body.chain.len >= CHAIN_MAX) {
                            _ = try answer(
                                db,
                                now_ms,
                                row.id,
                                holder.id,
                                .deny,
                                "the approval chain is too long",
                                .holder,
                            );
                            continue;
                        }
                        next.chain = try std.mem.concat(
                            arena,
                            []const u8,
                            &.{ body.chain, &.{holder.id} },
                        );
                        _ = try pass(db, now_ms, row.id, holder.id, top, try next.encode(arena));
                    },
                }
            },
            .deny => |why| _ = try answer(db, now_ms, row.id, holder.id, .deny, why, .holder),
            .ask => |rule| {
                if (holder.parent.len == 0) {
                    try for_user.append(arena, .{ .row = row, .body = body, .rule = rule });
                    continue;
                }
                if (body.chain.len >= CHAIN_MAX) {
                    _ = try answer(
                        db,
                        now_ms,
                        row.id,
                        holder.id,
                        .deny,
                        "the approval chain is too long",
                        .holder,
                    );
                    continue;
                }
                // The holder's own `unattended` decides whether a top with no user gets it.
                if (holder.policy.unattended == .deny and
                    std.mem.startsWith(u8, holder.parent, SESSION_PREFIX) and
                    !try listening(db, holder.parent))
                {
                    _ = try answer(
                        db,
                        now_ms,
                        row.id,
                        holder.id,
                        .unattended,
                        "no user to ask",
                        .policy,
                    );
                    continue;
                }
                var next = body;
                next.chain = try std.mem.concat(arena, []const u8, &.{ body.chain, &.{holder.id} });
                _ = try pass(db, now_ms, row.id, holder.id, holder.parent, try next.encode(arena));
            },
        }
    }
    return for_user.items;
}

/// The seam a holder's runner serves its rows through: the holder's own policy and grants
/// answer them (`serve`). `parent` is empty for a top session.
pub const Server = struct {
    context: ?*anyopaque,
    serve_fn: *const fn (context: ?*anyopaque, db: Db, arena: std.mem
        .Allocator, now_ms: i64, holder: []const u8, parent: []const u8) Error![]ForUser,
    card_fn: *const fn (
        context: ?*anyopaque,
        arena: std.mem.Allocator,
        body: Body,
    ) error{OutOfMemory}!CardFacts,

    /// What the top's card of `body` shows now: the rule of its own policy, and its timeout.
    pub fn card_facts(
        server: Server,
        arena: std.mem.Allocator,
        body: Body,
    ) error{OutOfMemory}!CardFacts {
        return server.card_fn(server.context, arena, body);
    }

    pub fn serve_rows(
        server: Server,
        db: Db,
        arena: std.mem.Allocator,
        now_ms: i64,
        holder: []const u8,
        parent: []const u8,
    ) Error![]ForUser {
        return server.serve_fn(server.context, db, arena, now_ms, holder, parent);
    }
};

/// The top session's view of a queued row when its card opens.
pub const CardFacts = struct {
    /// The rule of the top's policy that asks; null: none (or an escalate entry sent it).
    rule: ?layers.Verdict,
    /// The top's ask timeout in ms: the longest time a card stays open.
    timeout_ms: u32,
};

/// The title of the input that follows a deny on the card.
pub const NOTE_TITLE = "Why not? (optional: the model sees this note)";

/// What an option of the top card does.
pub const CardChoice = enum { once, session, project, deny, deny_from, one_by_one };

pub const CardOption = struct { label: []const u8, choice: CardChoice };

/// The four answers, as the card names them.
const CARD_ANSWERS = [_]CardOption{
    .{ .label = "Allow once", .choice = .once },
    .{ .label = "Allow for this session", .choice = .session },
    .{ .label = "Always in this project", .choice = .project },
    .{ .label = "Deny", .choice = .deny },
};

/// The most options of a card: the answers, "One by one" and "Deny all from worker".
pub const CARD_OPTIONS_MAX = CARD_ANSWERS.len + 2;

/// The options of a card of `count` asks: each answer (for a group: " (all N)"), "One by one"
/// for a group, and "Deny all from worker W" when `deny_from` (W) has more asks queued.
pub fn card_options(
    arena: std.mem.Allocator,
    count: usize,
    deny_from: []const u8,
) error{OutOfMemory}![]CardOption {
    assert(count > 0);
    var options: std.ArrayList(CardOption) = try .initCapacity(arena, CARD_OPTIONS_MAX);
    for (CARD_ANSWERS) |item| {
        options.appendAssumeCapacity(.{
            .label = if (count > 1)
                try arena.print("{s} (all {d})", .{ item.label, count })
            else
                item.label,
            .choice = item.choice,
        });
    }
    if (count > 1) options.appendAssumeCapacity(.{ .label = "One by one", .choice = .one_by_one });
    if (deny_from.len > 0) options.appendAssumeCapacity(.{
        .label = try arena.print("Deny all from worker {s}", .{deny_from}),
        .choice = .deny_from,
    });
    return options.items;
}

/// The choice of the option labelled `value`; null: not an option.
pub fn card_choice(options: []const CardOption, value: []const u8) ?CardChoice {
    for (options) |option| {
        if (std.mem.eql(u8, option.label, value)) return option.choice;
    }
    return null;
}

/// The group key of a request: its actions, sorted, one per line. Asks of one key share a card.
pub fn actions_key(
    arena: std.mem.Allocator,
    actions: []const []const u8,
) error{OutOfMemory}![]const u8 {
    const sorted = try arena.dupe([]const u8, actions);
    std.mem.sort([]const u8, sorted, {}, text_less);
    return std.mem.join(arena, "\n", sorted);
}

fn text_less(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

/// A row's line on a group card: the worker, what the call does and its chain.
pub fn group_line(
    arena: std.mem.Allocator,
    origin: []const u8,
    body: Body,
) error{OutOfMemory}![]const u8 {
    return arena.print("\n- worker {s}: {s} (Chain: {s})", .{
        origin,
        body.what,
        try std.mem.join(arena, CHAIN_SEPARATOR, body.chain),
    });
}

/// Between two runs of a chain on a card.
const CHAIN_SEPARATOR = " \u{2192} ";

/// The top card's text: the worker, the exact actions an allow grants, what the call does,
/// the top's own rule (not the asker's words) and the chain.
pub fn card_text(
    arena: std.mem.Allocator,
    origin: []const u8,
    body: Body,
    rule: ?layers.Verdict,
) error{OutOfMemory}![]const u8 {
    const why = if (rule) |verdict|
        try arena.print(
            "The {s} policy asks: {s}",
            .{ action.layer_name(verdict.layer), verdict.rule },
        )
    else if (body.escalate == .user)
        try arena.print(
            "An escalate entry sends it to you: {s}",
            .{if (body.why.len > 0) body.why else "no reason given"},
        )
    else
        "No rule of this session's policy covers it.";
    return arena.print("Allow for worker {s} ({s}): {s}?\n\n{s}\n\n{s}\nChain: {s}", .{
        origin,
        body.tool,
        try std.mem.join(arena, ", ", body.actions),
        body.what,
        why,
        try std.mem.join(arena, CHAIN_SEPARATOR, body.chain),
    });
}

// ---- tests ------------------------------------------------------------------------------

const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;
const SystemClock = @import("../clock.zig").SystemClock;

const Tree = struct {
    t: db_module.TestDb,
    arena_state: std.heap.ArenaAllocator,

    /// The top session `sup:s1` (listening when `listening`), `mid` (its worker) and
    /// `builder` (mid's worker).
    fn init(top_listens: bool) !Tree {
        var t = try db_module.TestDb.init();
        errdefer t.deinit();
        try db_module.run_put(
            t.db,
            testing.allocator,
            &.{ .id = "mid", .parent = "sup:s1", .state = .running },
            "s1",
            null,
        );
        try db_module.run_put(
            t.db,
            testing.allocator,
            &.{ .id = "builder", .parent = "mid", .state = .running },
            "s1",
            null,
        );
        if (top_listens) try db_module.bell_put(t.db, 40001, "sup:s1", 1);
        return .{ .t = t, .arena_state = .init(testing.allocator) };
    }

    fn deinit(tree: *Tree) void {
        tree.arena_state.deinit();
        tree.t.deinit();
    }

    fn arena(tree: *Tree) std.mem.Allocator {
        return tree.arena_state.allocator();
    }

    fn ask(tree: *Tree, nonce: []const u8, actions: []const []const u8) !i64 {
        const body: Body = .{
            .call = "c1",
            .tool = "bash",
            .what = "make all",
            .actions = actions,
        };
        return switch (try begin(tree.t.db, tree.arena(), 10, "builder", nonce, body, .deny)) {
            .posted => |id| id,
            .answered => error.TestUnexpectedResult,
        };
    }
};

const PARENT_POLICY =
    \\{"rules":[{"allow":"exec make *"},{"deny":"exec npm pack *","why":"no tarballs"},{"ask":"exec npm publish *"}]}
;

// reference: src/agent_core/policy_ask_test.odin:100
test "approval: post, take once, the wake mail names the row and is no model mail" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const id = try tree.ask("n1", &.{"exec make all"});
    const row = (try get(tree.t.db, tree.arena(), id)).?;
    try testing.expectEqualStrings("builder", row.origin);
    try testing.expectEqualStrings("mid", row.holder);
    try testing.expectEqual(Taken.open, row.taken);
    try testing.expectEqual(Answer.none, row.answer);
    const body = (try Body.decode(tree.arena(), row.body)).?;
    try testing.expectEqualStrings("builder", body.chain[0]);
    // The wake waits unread, but no model mail read gets it.
    try testing.expectEqual(1, try db_module.mail_unread(tree.t.db, "mid"));
    try testing.expectEqual(0, (try db_module.mail_take(tree.t.db, tree.arena(), "mid", 8)).len);
    const sent = try db_module.mail_sent(tree.t.db, tree.arena(), "builder", 2);
    try testing.expectEqual(1, sent.len);
    try testing.expectEqual(db_module.MailKind.approval, sent[0].kind());
    // one taker only; the take reads the wake
    try testing.expectEqual(1, (try take(tree.t.db, tree.arena(), "mid")).len);
    try testing.expectEqual(0, try db_module.mail_unread(tree.t.db, "mid"));
    try testing.expectEqual(0, (try take(tree.t.db, tree.arena(), "mid")).len);
    try testing.expectEqual(0, (try take(tree.t.db, tree.arena(), "builder")).len);
    // A row given back is taken again, once.
    try testing.expect(try release(tree.t.db, id, "mid"));
    try testing.expect(!try release(tree.t.db, id, "builder"));
    try testing.expectEqual(1, (try take(tree.t.db, tree.arena(), "mid")).len);
}

test "approval: a reader of a project.db with no ask makes no table" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    try testing.expectEqual(0, (try take(db, tree.arena(), "mid")).len);
    try testing.expectEqual(null, try get(db, tree.arena(), 1));
    try testing.expect(!try release(db, 1, "mid"));
    try testing.expect(!try answer_held(db, 20, 1, "mid", .allow, ""));
    try testing.expect(!try exists(db));
    _ = try tree.ask("n1", &.{"exec make all"});
    try testing.expect(try exists(db));
}

test "approval: only the holder answers, once; the asker accepts only its nonce" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    const id = try tree.ask("n1", &.{"exec npm publish"});
    // the asker cannot answer its own row, nor can a stranger
    try testing.expect(!try answer(db, 20, id, "builder", .allow_once, "", .holder));
    try testing.expect(!try answer(db, 20, id, "sib", .allow_once, "", .holder));
    try testing.expectEqual(null, try reply(db, tree.arena(), id, "builder", "n1", .deny));
    // forwarded: the former holder's answer is refused
    try testing.expect(try pass(db, 20, id, "mid", "sup:s1", "{\"chain\":[\"builder\",\"mid\"]}"));
    try testing.expect(!try answer(db, 21, id, "mid", .allow_once, "", .holder));
    try testing.expect(try answer(db, 22, id, "sup:s1", .allow_once, "", .user));
    try testing.expect(!try answer(db, 23, id, "sup:s1", .deny, "", .user));
    // another nonce or another origin is no answer
    try testing.expectEqual(
        null,
        try reply(db, tree.arena(), id, "builder", "not-the-nonce", .deny),
    );
    try testing.expectEqual(null, try reply(db, tree.arena(), id, "builder", "", .deny));
    try testing.expectEqual(null, try reply(db, tree.arena(), id, "mid", "n1", .deny));
    const got = (try reply(db, tree.arena(), id, "builder", "n1", .deny)).?;
    try testing.expectEqual(Answer.allow_once, got.answer);
    try testing.expectEqualStrings(BY_USER, got.by);
    try testing.expect(got.allowed());
}

// reference: src/agent_core/policy_ask_test.odin:100
test "approval: the parent's code answers by its policy; an ask goes up the chain" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    var parent_policy = try layers.Policy.load(
        testing.allocator,
        &.{PARENT_POLICY},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer parent_policy.deinit();
    var top_policy = try layers.Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec npm publish *\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer top_policy.deinit();
    const allow = try tree.ask("n1", &.{"exec make all"});
    const deny = try tree.ask("n2", &.{"exec npm pack x"});
    const up = try tree.ask("n3", &.{"exec npm publish"});
    const bad = try post(db, 10, "builder", "mid", "n4", "not json");
    // A sibling's wake mail that names the forwarded row with an allowed action answers
    // nothing: the holder reads the row, not the mail.
    _ = try db_module.mail_send(db, .{
        .event_kind = .message,
        .sender = "sib",
        .recipient = "mid",
        .text = try tree.arena().print(
            "{s}#{d} {{\"origin\":\"builder\",\"actions\":[\"exec make all\"]}}",
            .{ APPROVAL_PREFIX, up },
        ),
    }, 20);
    const mid: Holder = .{ .id = "mid", .parent = "sup:s1", .policy = &parent_policy };
    try testing.expectEqual(0, (try serve(db, tree.arena(), 30, mid)).len);
    const allowed = (try reply(db, tree.arena(), allow, "builder", "n1", .deny)).?;
    try testing.expectEqual(Answer.allow_once, allowed.answer);
    try testing.expectEqualStrings("mid", allowed.by);
    const denied = (try reply(db, tree.arena(), deny, "builder", "n2", .deny)).?;
    try testing.expectEqual(Answer.deny, denied.answer);
    try testing.expectEqualStrings("mid", denied.by);
    try testing.expectEqualStrings("no tarballs", denied.note);
    try testing.expectEqual(
        Answer.deny,
        (try reply(db, tree.arena(), bad, "builder", "n4", .deny)).?.answer,
    );
    // forwarded, not answered
    try testing.expectEqual(null, try reply(db, tree.arena(), up, "builder", "n3", .deny));
    const row = (try get(db, tree.arena(), up)).?;
    try testing.expectEqualStrings("sup:s1", row.holder);
    // the top's user answers it: the card names the worker, the exact action, the top's rule and
    // the chain
    const top: Holder = .{ .id = "sup:s1", .policy = &top_policy };
    const cards = try serve(db, tree.arena(), 40, top);
    try testing.expectEqual(1, cards.len);
    const text = try card_text(tree.arena(), cards[0].row.origin, cards[0].body, cards[0].rule);
    try testing.expect(std.mem.find(u8, text, "worker builder (bash): exec npm publish?") != null);
    try testing.expect(std.mem.find(
        u8,
        text,
        "The global policy asks: ask exec npm publish *",
    ) != null);
    try testing.expect(std.mem.find(u8, text, "Chain: builder \u{2192} mid") != null);
    try testing.expect(try answer(db, 41, up, "sup:s1", .allow_once, "", .user));
    try testing.expectEqualStrings(
        BY_USER,
        (try reply(db, tree.arena(), up, "builder", "n3", .deny)).?.by,
    );
}

const ESCALATE_POLICY =
    \\{"rules":[{"allow":"exec make *"},{"deny":"exec npm *"}],
    \\ "escalate":[{"match":"exec make release*","to":"parent_model","why":"releases need a look"},
    \\  {"match":"exec make deploy*","to":"user","why":"prod"},{"match":"exec npm *","to":"user"}]}
;

test "approval: escalate parses; a user entry wins; a bad entry is skipped" {
    var policy = try layers.Policy.load(
        testing.allocator,
        &.{ESCALATE_POLICY},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer policy.deinit();
    try testing.expectEqual(3, policy.escalations.len);
    try testing.expectEqual(layers.EscalateTo.user, escalation_of(
        &policy,
        &.{ "exec make release", "exec make deploy" },
    ).?.to);
    const model = escalation_of(&policy, &.{"exec make release"}).?;
    try testing.expectEqual(layers.EscalateTo.parent_model, model.to);
    try testing.expectEqualStrings("releases need a look", model.rule.why);
    try testing.expectEqual(null, escalation_of(&policy, &.{"exec make all"}));
    var bad = try layers.Policy.load(
        testing.allocator,
        &.{"{\"rules\":[],\"escalate\":[{\"match\":\"exec x\",\"to\":\"nobody\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer bad.deinit();
    try testing.expectEqual(0, bad.escalations.len);
    try testing.expectEqual(0, bad.errors.len);
}

test "approval: an escalated allow goes to the user or to the holder's model; a deny stays a deny" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    var mid_policy = try layers.Policy.load(
        testing.allocator,
        &.{ESCALATE_POLICY},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer mid_policy.deinit();
    var top_policy = try layers.Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"exec make *\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer top_policy.deinit();
    const plain = try tree.ask("n1", &.{"exec make all"});
    const model = try tree.ask("n2", &.{"exec make release"});
    const user = try tree.ask("n3", &.{"exec make deploy"});
    const denied = try tree.ask("n4", &.{"exec npm publish"});
    const mid: Holder = .{ .id = "mid", .parent = "sup:s1", .policy = &mid_policy };
    try testing.expectEqual(0, (try serve(db, tree.arena(), 30, mid)).len);
    try testing.expectEqual(
        Answer.allow_once,
        (try reply(db, tree.arena(), plain, "builder", "n1", .deny)).?.answer,
    );
    try testing.expectEqual(
        Answer.deny,
        (try reply(db, tree.arena(), denied, "builder", "n4", .deny)).?.answer,
    );
    // parent_model: the row waits for mid's model; its item mail is a model mail
    try testing.expectEqual(null, try reply(db, tree.arena(), model, "builder", "n2", .deny));
    try testing.expectEqual(Taken.model, (try get(db, tree.arena(), model)).?.taken);
    const items = try db_module.mail_take(db, tree.arena(), "mid", 8);
    try testing.expectEqual(1, items.len);
    try testing.expect(std.mem.startsWith(u8, items[0].text, ITEM_PREFIX ++
        "#2: worker builder asks"));
    try testing.expect(std.mem.find(u8, items[0].text, "Why: releases need a look") != null);
    try testing.expectEqual(0, (try take(db, tree.arena(), "mid")).len);
    try testing.expect(!try answer_held(db, 31, model, "builder", .allow, ""));
    try testing.expect(try answer_held(db, 31, model, "mid", .allow, "looks fine"));
    try testing.expect(!try answer_held(db, 32, model, "mid", .deny, ""));
    const by_model = (try reply(db, tree.arena(), model, "builder", "n2", .deny)).?;
    try testing.expectEqual(Answer.allow_once, by_model.answer);
    try testing.expectEqualStrings("mid", by_model.by);
    // user: the row skips to the top, whose policy allows it, and still becomes a card
    const moved = (try get(db, tree.arena(), user)).?;
    try testing.expectEqualStrings("sup:s1", moved.holder);
    const top: Holder = .{ .id = "sup:s1", .policy = &top_policy };
    const cards = try serve(db, tree.arena(), 40, top);
    try testing.expectEqual(1, cards.len);
    try testing.expectEqual(user, cards[0].row.id);
    const text = try card_text(tree.arena(), cards[0].row.origin, cards[0].body, cards[0].rule);
    try testing.expect(std.mem.find(u8, text, "An escalate entry sends it to you: prod") != null);
    try testing.expect(std.mem.find(u8, text, "Chain: builder \u{2192} mid") != null);
}

test "approval: a grant turns the holder's ask into an allow, never a deny" {
    var policy = try layers.Policy.load(
        testing.allocator,
        &.{PARENT_POLICY},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer policy.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const list: check_module.GrantList = .{ .items = &.{ "exec npm publish", "exec npm pack x" } };
    const arena = arena_state.allocator();
    try testing.expectEqual(
        .allow,
        std.meta.activeTag(try decide(arena, &policy, list.grants(), &.{"exec npm publish"})),
    );
    try testing.expectEqual(
        .deny,
        std.meta.activeTag(try decide(arena, &policy, list.grants(), &.{"exec npm pack x"})),
    );
    // the strictest action decides; no actions or one that does not parse: an ask
    try testing.expectEqual(.deny, std.meta.activeTag(try decide(
        arena,
        &policy,
        .{},
        &.{ "exec make all", "exec npm pack x" },
    )));
    try testing.expectEqual(.ask, std.meta.activeTag(try decide(arena, &policy, .{}, &.{})));
    try testing.expectEqual(
        .ask,
        std.meta.activeTag(try decide(arena, &policy, .{}, &.{"nonsense"})),
    );
}

test "approval: unattended is a deny by default; wait posts the row" {
    var tree: Tree = try .init(false);
    defer tree.deinit();
    const db = tree.t.db;
    try db_module.run_put(
        db,
        testing.allocator,
        &.{ .id = "top_worker", .parent = "sup:s1", .state = .running },
        "s1",
        null,
    );
    try db_module.run_put(
        db,
        testing.allocator,
        &.{ .id = "orphan", .state = .running },
        "s1",
        null,
    );
    const body: Body = .{ .actions = &.{"exec make all"} };
    const none = try begin(db, tree.arena(), 10, "top_worker", "n1", body, .deny);
    try testing.expectEqual(Answer.unattended, none.answered.answer);
    try testing.expectEqualStrings(BY_POLICY, none.answered.by);
    try testing.expectEqualStrings("no user to ask", none.answered.note);
    try testing.expectEqualStrings(
        "no parent to ask",
        (try begin(db, tree.arena(), 10, "orphan", "n1", body, .deny)).answered.note,
    );
    const id = (try begin(db, tree.arena(), 10, "top_worker", "n2", body, .wait)).posted;
    try testing.expectEqual(null, try reply(db, tree.arena(), id, "top_worker", "n2", .wait));
    // the top's process went away while the row waits: unattended at its next look
    try testing.expectEqual(
        Answer.unattended,
        (try reply(db, tree.arena(), id, "top_worker", "n2", .deny)).?.answer,
    );
}

// reference: src/agent_core/policy_ask.odin:438 (approval_forward: the holder's own
// `unattended`). no reference test: git grep -n 'approval_forward' a0301b53d --
// 'src/**/*_test.odin' (no hit).
test "approval: a holder forwards to a top with no user only when its own policy waits" {
    var tree: Tree = try .init(false);
    defer tree.deinit();
    const db = tree.t.db;
    const body: Body = .{ .call = "c1", .tool = "bash", .actions = &.{"exec npm publish"} };
    // The worker waits for a top with no user; the holder's policy does not: a deny at once.
    var holder_policy = try layers.Policy.load(
        testing.allocator,
        &.{PARENT_POLICY},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer holder_policy.deinit();
    try testing.expectEqual(Unattended.deny, holder_policy.unattended);
    const id = (try begin(db, tree.arena(), 10, "builder", "n1", body, .wait)).posted;
    const holder: Holder = .{ .id = "mid", .parent = "sup:s1", .policy = &holder_policy };
    try testing.expectEqual(0, (try serve(db, tree.arena(), 20, holder)).len);
    const row = (try get(db, tree.arena(), id)).?;
    try testing.expectEqualStrings("mid", row.holder);
    try testing.expectEqual(Answer.unattended, row.answer);
    try testing.expectEqualStrings(BY_POLICY, row.answered_by);
    const got = (try reply(db, tree.arena(), id, "builder", "n1", .wait)).?;
    try testing.expectEqual(Answer.unattended, got.answer);
    try testing.expectEqualStrings(BY_POLICY, got.by);
    // The holder's policy waits: the row goes on to the top, which may get a user later.
    var waiting_policy = try layers.Policy.load(
        testing.allocator,
        &.{"{\"unattended\":\"wait\",\"rules\":[{\"ask\":\"exec npm publish *\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    defer waiting_policy.deinit();
    const next = (try begin(db, tree.arena(), 30, "builder", "n2", body, .wait)).posted;
    const waiting: Holder = .{ .id = "mid", .parent = "sup:s1", .policy = &waiting_policy };
    try testing.expectEqual(0, (try serve(db, tree.arena(), 40, waiting)).len);
    const passed = (try get(db, tree.arena(), next)).?;
    try testing.expectEqualStrings("sup:s1", passed.holder);
    try testing.expectEqual(Answer.none, passed.answer);
    try testing.expectEqual(null, try reply(db, tree.arena(), next, "builder", "n2", .wait));
}

test "approval: a holder that ended is a deny at once" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    const id = try tree.ask("n1", &.{"exec make all"});
    try db_module.run_put(
        db,
        testing.allocator,
        &.{ .id = "mid", .parent = "sup:s1", .state = .done },
        "s1",
        null,
    );
    var clock: SystemClock = .init(testing.io);
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const got = try settle(
        db,
        tree.arena(),
        testing.io,
        clock.clock(),
        id,
        "builder",
        "n1",
        .{ .timeout_ms = 60_000 },
        null,
    );
    // At once, not after the wait.
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds < std.time.ns_per_s);
    try testing.expectEqual(Answer.unattended, got.answer);
    try testing.expectEqualStrings("mid ended", got.note);
    // a parent that ended before the ask: no row
    try testing.expectEqual(
        Answer.unattended,
        (try begin(db, tree.arena(), 10, "builder", "n2", .{}, .deny)).answered.answer,
    );
}

test "approval: every timeout is a deny and closes the row" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    const id = try tree.ask("n1", &.{"exec make all"});
    var clock: SystemClock = .init(testing.io);
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const got = try settle(
        db,
        tree.arena(),
        testing.io,
        clock.clock(),
        id,
        "builder",
        "n1",
        .{ .timeout_ms = 30 },
        null,
    );
    // The whole wait.
    try testing.expect(start.untilNow(testing.io, .awake).nanoseconds >= 30 * std.time.ns_per_ms);
    try testing.expectEqual(Answer.timeout, got.answer);
    try testing.expect(!got.allowed());
    // a late answer finds the row closed
    try testing.expect(!try answer(db, 99, id, "mid", .allow_once, "", .holder));
    try testing.expectEqual(
        Answer.timeout,
        (try reply(db, tree.arena(), id, "builder", "n1", .deny)).?.answer,
    );
    // a stop is a deny too
    const stopped_id = try tree.ask("n2", &.{"exec make all"});
    var stop: std.atomic.Value(bool) = .init(true);
    try testing.expectEqual(Answer.deny, (try settle(
        db,
        tree.arena(),
        testing.io,
        clock.clock(),
        stopped_id,
        "builder",
        "n2",
        .{ .timeout_ms = 60_000 },
        &stop,
    )).answer);
}

test "approval: settle returns the holder's answer" {
    var tree: Tree = try .init(true);
    defer tree.deinit();
    const db = tree.t.db;
    const id = try tree.ask("n1", &.{"exec make all"});
    try testing.expect(try answer(db, 20, id, "mid", .deny, "not now", .holder));
    var clock: FakeClock = .{};
    const got = try settle(
        db,
        tree.arena(),
        testing.io,
        clock.clock(),
        id,
        "builder",
        "n1",
        .{ .timeout_ms = 1000 },
        null,
    );
    try testing.expectEqual(Answer.deny, got.answer);
    try testing.expectEqualStrings("not now", got.note);
    try testing.expectEqualStrings("mid", got.by);
}
