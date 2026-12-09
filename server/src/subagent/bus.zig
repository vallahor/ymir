//! The claims of a project: "I am going to touch these files". Pure (no I/O): db.zig loads
//! it from kv `bus`, runs one change, saves it and sends its notes as mail.
//!
//! A claim pattern is a path, a folder ("src/ui/" or "src/ui/**" covers what is in it) or a
//! glob ("src/**/*.zig"). A claim that overlaps one that another holder holds waits in a
//! queue, and the holder is told who waits. The queue is ordered by priority plus age (`AGE_MS`
//! of waiting is worth one priority level, so nobody starves); a want that overlaps a
//! higher-ranked one waits behind it. When a hold goes (released, or its owner's run ended),
//! the queue is granted again and each new holder gets an urgent note.
//!
//! The rules and the texts are those of the Odin server (src/subagent_host/bus.odin), whose kv
//! `bus` JSON this module reads and writes: a project keeps one claim store across both.
//!
//! Every text and list lives in `arena`.

const Bus = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

arena: Allocator,
holds: std.ArrayList(Hold) = .empty,
wants: std.ArrayList(Want) = .empty,
/// The notes of the changes so far, in order.
notes: std.ArrayList(Note) = .empty,

/// One priority level per minute of waiting.
pub const AGE_MS: i64 = 60_000;
/// The most holds and wants of a project together: the kv `bus` JSON stays bounded. A new
/// want past it is refused; a want already in the line and a hold of the claimer pass.
pub const CLAIMS_MAX: usize = 1024;
/// The longest claim pattern, in bytes (PATH_MAX of Linux).
pub const PATTERN_BYTES_MAX: usize = 4096;

pub const ClaimError = Allocator.Error || error{ TooManyClaims, PatternTooLong };

pub const Hold = struct {
    pattern: []const u8,
    who: []const u8,
    since: i64,
    /// Its lease is running out.
    warned: bool = false,
    /// Its holder was asked to release it to end a deadlock.
    asked: bool = false,
};

pub const Want = struct {
    pattern: []const u8,
    who: []const u8,
    prio: i64,
    since: i64,
};

/// A note from ymir to a holder: the caller sends it as mail.
pub const Note = struct {
    to: []const u8,
    text: []const u8,
    urgent: bool,
};

pub const ClaimResult = struct {
    granted: bool,
    /// Who holds (or waits ahead for) what blocks the claim; "" when granted.
    holder: []const u8 = "",
    /// The place in the line: 1 is next; 0 when granted.
    place: u32 = 0,
};

/// The kv `bus` JSON.
const Saved = struct {
    holds: []const Hold = &.{},
    wants: []const Want = &.{},
};

/// The bus of a kv `bus` text; "" is an empty bus.
pub fn decode(arena: Allocator, text: []const u8) (Allocator.Error || error{BadRow})!Bus {
    var bus: Bus = .{ .arena = arena };
    if (text.len == 0) return bus;
    const saved = std.json.parseFromSliceLeaky(Saved, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadRow,
    };
    try bus.holds.appendSlice(arena, saved.holds);
    try bus.wants.appendSlice(arena, saved.wants);
    return bus;
}

/// The kv `bus` text of the holds and wants.
pub fn encode(bus: *const Bus) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(bus.arena, Saved{
        .holds = bus.holds.items,
        .wants = bus.wants.items,
    }, .{});
}

/// `who` wants `pattern` with priority `prio`. Granted at once when `who` holds it, or
/// holds a pattern that covers a plain path. Otherwise the want waits (once per pattern)
/// and the queue is granted again; the result says whether it is `who`'s now.
/// A new want past CLAIMS_MAX, or a pattern past PATTERN_BYTES_MAX, is an error and
/// changes nothing.
pub fn claim(
    bus: *Bus,
    who: []const u8,
    pattern: []const u8,
    prio: i64,
    now_ms: i64,
) ClaimError!ClaimResult {
    if (pattern.len > PATTERN_BYTES_MAX) return error.PatternTooLong;
    for (bus.holds.items) |h| {
        if (eql(h.who, who) and (eql(h.pattern, pattern) or !wild(
            pattern,
        ) and covers(h.pattern, pattern))) return .{ .granted = true };
    }
    const queued = bus.want_of(who, pattern) != null;
    if (!queued) {
        if (bus.holds.items.len + bus.wants.items.len >= CLAIMS_MAX) return error.TooManyClaims;
        const previous_count = bus.wants.items.len;
        try bus.wants.append(bus.arena, .{
            .pattern = try bus.arena.dupe(u8, pattern),
            .who = try bus.arena.dupe(u8, who),
            .prio = prio,
            .since = now_ms,
        });
        assert(bus.wants.items.len == previous_count + 1);
        // The holder learns that someone waits.
        if (bus.held_by_other(who, pattern)) |holder| {
            try bus.note(holder, try bus.arena.print(
                "{s} waits for {s}, which you hold: release it (claim release) once you " ++
                    "are done with it.",
                .{ who, pattern },
            ), false);
        }
    }
    try bus.grant(now_ms, who);
    for (bus.holds.items) |h| {
        if (eql(h.who, who) and eql(h.pattern, pattern)) return .{ .granted = true };
    }
    const position = bus.want_of(who, pattern);
    assert(position != null);
    const mine = bus.wants.items[position.?];
    var result: ClaimResult = .{
        .granted = false,
        .holder = bus.held_by_other(who, pattern) orelse "",
        .place = 1,
    };
    // Its place: the overlapping wants ranked before it, + 1.
    for (bus.wants.items) |w| {
        if (eql(w.who, who) or !overlap(
            w.pattern,
            pattern,
        ) or rank(w, now_ms) <= rank(mine, now_ms)) continue;
        result.place += 1;
        // Blocked by a higher-ranked want, not by a hold.
        if (result.holder.len == 0) result.holder = w.who;
    }
    return result;
}

/// `who` lets `pattern` go ("": all it holds and wants, as when its run ended). A wild
/// pattern also lets go the holds it overlaps. The queue is granted again. Returns the
/// holds let go.
pub fn release(bus: *Bus, who: []const u8, pattern: []const u8, now_ms: i64) Allocator.Error!u32 {
    var n: u32 = 0;
    const holds_before = bus.holds.items.len;
    var i = holds_before;
    while (i > 0) {
        i -= 1;
        const h = bus.holds.items[i];
        if (!eql(h.who, who)) continue;
        if (pattern.len == 0 or eql(
            h.pattern,
            pattern,
        ) or overlap(pattern, h.pattern) and wild(pattern)) {
            _ = bus.holds.orderedRemove(i);
            n += 1;
        }
    }
    assert(bus.holds.items.len + n == holds_before);
    i = bus.wants.items.len;
    while (i > 0) {
        i -= 1;
        const w = bus.wants.items[i];
        if (eql(w.who, who) and (pattern.len == 0 or eql(
            w.pattern,
            pattern,
        ))) _ = bus.wants.orderedRemove(i);
    }
    try bus.grant(now_ms, "");
    return n;
}

/// Grants what can be granted, best rank first; a want waits behind a higher-ranked
/// overlapping one. Each new holder but `skip` (the one asking now: it gets the answer
/// itself) gets an urgent note.
fn grant(bus: *Bus, now_ms: i64, skip: []const u8) Allocator.Error!void {
    const count = bus.wants.items.len;
    if (count == 0) return;
    const order = try bus.arena.alloc(usize, count);
    for (order, 0..) |*o, i| o.* = i;
    const Rank = struct {
        wants: []const Want,
        now_ms: i64,
        fn before(r: @This(), a: usize, b: usize) bool {
            assert(a < r.wants.len);
            assert(b < r.wants.len);
            const ra = rank(r.wants[a], r.now_ms);
            const rb = rank(r.wants[b], r.now_ms);
            return ra > rb or ra == rb and r.wants[a].since < r.wants[b].since;
        }
    };
    std.sort.insertion(usize, order, Rank{
        .wants = bus.wants.items,
        .now_ms = now_ms,
    }, Rank.before);
    var blocked: std.ArrayList(usize) = .empty;
    const done = try bus.arena.alloc(bool, count);
    @memset(done, false);
    for (order) |i| {
        assert(i < count);
        const w = bus.wants.items[i];
        const ahead = for (blocked.items) |k| {
            if (!eql(bus.wants.items[k].who, w.who) and overlap(
                bus.wants.items[k].pattern,
                w.pattern,
            )) break true;
        } else false;
        if (ahead or bus.held_by_other(w.who, w.pattern) != null) {
            try blocked.append(bus.arena, i);
            continue;
        }
        try bus.holds.append(bus.arena, .{ .pattern = w.pattern, .who = w.who, .since = now_ms });
        done[i] = true;
        if (!eql(w.who, skip)) {
            try bus.note(w.who, try bus.arena.print(
                "Your turn: {s} is yours now. Release it (claim release) when you are done; it " ++
                    "goes by itself when your run ends.",
                .{w.pattern},
            ), true);
        }
    }
    assert(bus.wants.items.len == count);
    var i = count;
    while (i > 0) {
        i -= 1;
        if (done[i]) _ = bus.wants.orderedRemove(i);
    }
}

fn note(bus: *Bus, to: []const u8, text: []const u8, urgent: bool) Allocator.Error!void {
    try bus.notes.append(bus.arena, .{ .to = to, .text = text, .urgent = urgent });
}

fn want_of(bus: *const Bus, who: []const u8, pattern: []const u8) ?usize {
    for (bus.wants.items, 0..) |w, i| {
        if (eql(w.who, who) and eql(w.pattern, pattern)) return i;
    }
    return null;
}

fn held_by_other(bus: *const Bus, who: []const u8, pattern: []const u8) ?[]const u8 {
    for (bus.holds.items) |h| {
        if (!eql(h.who, who) and overlap(h.pattern, pattern)) return h.who;
    }
    return null;
}

/// The rank of a want now: higher first.
fn rank(w: Want, now_ms: i64) i64 {
    return w.prio * AGE_MS + (now_ms - w.since);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ---- patterns

/// A pattern is wild when it has `*`, `?` or `[`.
fn wild(p: []const u8) bool {
    return std.mem.findAny(u8, p, "*?[") != null;
}

/// The literal start of a pattern: the text before its first wildcard.
fn literal(p: []const u8) []const u8 {
    return p[0 .. std.mem.findAny(u8, p, "*?[") orelse p.len];
}

fn folder(p: []const u8) bool {
    return std.mem.endsWith(u8, p, "/");
}

/// `p` covers `path` (no wildcard): equal, a folder that holds it ("dir/" or "dir/**"), or a
/// glob that matches it.
pub fn covers(p: []const u8, path: []const u8) bool {
    if (eql(p, path)) return true;
    if (folder(p)) return std.mem.startsWith(u8, path, p);
    if (std.mem.endsWith(u8, p, "/**")) return std.mem.startsWith(u8, path, p[0 .. p.len - 2]);
    if (!wild(p)) return false;
    if (std.mem.find(u8, p, "**")) |_| {
        // `**`: the literal start of p and the part after the last `**` (against the last
        // element of path) must fit.
        const tail = std.mem.trimStart(u8, p[std.mem.findLast(u8, p, "**").? + 2 ..], "/");
        if (!std.mem.startsWith(u8, path, literal(p))) return false;
        if (tail.len == 0) return true;
        return match(tail, path[if (std.mem.findScalarLast(u8, path, '/')) |at| at + 1 else 0..]);
    }
    return match(p, path);
}

/// Two patterns may name the same file. Two globs or folders: when one's literal start is a
/// prefix of the other's (conservative).
pub fn overlap(a: []const u8, b: []const u8) bool {
    const plain_a = !wild(a) and !folder(a);
    const plain_b = !wild(b) and !folder(b);
    if (plain_a and plain_b) return eql(a, b);
    if (plain_b) return covers(a, b);
    if (plain_a) return covers(b, a);
    const la = literal(a);
    const lb = literal(b);
    return std.mem.startsWith(u8, la, lb) or std.mem.startsWith(u8, lb, la);
}

/// A shell pattern against a name: `*` is any text without `/`, `?` one byte that is not `/`,
/// `[...]` a class (`^` negates, `a-z` a range), `\` quotes the next byte. A bad class
/// matches nothing.
fn match(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star: ?usize = null;
    var star_s: usize = 0;
    while (si < s.len) {
        if (pi < p.len) {
            const c = p[pi];
            if (c == '*') {
                star = pi;
                star_s = si;
                pi += 1;
                continue;
            }
            if (c == '[') {
                const end = class_end(p, pi) orelse return false;
                if (s[si] != '/' and class_has(p[pi + 1 .. end], s[si])) {
                    pi = end + 1;
                    si += 1;
                    continue;
                }
            } else if (c == '?') {
                if (s[si] != '/') {
                    pi += 1;
                    si += 1;
                    continue;
                }
            } else if (c == '\\' and pi + 1 < p.len) {
                if (p[pi + 1] == s[si]) {
                    pi += 2;
                    si += 1;
                    continue;
                }
            } else if (c == s[si]) {
                pi += 1;
                si += 1;
                continue;
            }
        }
        // Back to the last star: it takes one more byte, never a `/`.
        const at = star orelse return false;
        assert(at < p.len);
        assert(star_s <= si);
        if (s[star_s] == '/') return false;
        star_s += 1;
        si = star_s;
        pi = at + 1;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

/// The index of the `]` that ends the class at `start`; null: no end.
fn class_end(p: []const u8, start: usize) ?usize {
    assert(start < p.len);
    assert(p[start] == '[');
    var i = start + 1;
    if (i < p.len and p[i] == '^') i += 1;
    // A `]` first is a member.
    if (i < p.len and p[i] == ']') i += 1;
    return if (std.mem.findScalarPos(u8, p, i, ']')) |end| end else null;
}

fn class_has(class: []const u8, c: u8) bool {
    const negated = class.len > 0 and class[0] == '^';
    const items = if (negated) class[1..] else class;
    var found = false;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        if (i + 2 < items.len and items[i + 1] == '-') {
            if (items[i] <= c and c <= items[i + 2]) found = true;
            i += 2;
        } else if (items[i] == c) found = true;
    }
    return found != negated;
}

const testing = std.testing;

test "subagents bus: overlap of paths, folders and globs" {
    try testing.expect(overlap("src/a.zig", "src/a.zig"));
    try testing.expect(!overlap("src/a.zig", "src/ab.zig"));
    try testing.expect(overlap("src/", "src/x/a.zig"));
    try testing.expect(overlap("src/x/a.zig", "src/**"));
    try testing.expect(!overlap("srcx/a", "src/"));
    try testing.expect(overlap("src/*.zig", "src/a.zig"));
    // `*` does not cross `/`.
    try testing.expect(!overlap("src/*.zig", "src/x/a.zig"));
    try testing.expect(overlap("src/**/*.zig", "src/x/y/a.zig"));
    try testing.expect(!overlap("src/**/*.zig", "src/x/a.md"));
    try testing.expect(overlap("src/a?.zig", "src/ab.zig"));
    try testing.expect(overlap("src/[ab].zig", "src/b.zig"));
    try testing.expect(!overlap("src/[^ab].zig", "src/b.zig"));
    // Two globs or folders: one literal start holds the other.
    try testing.expect(overlap("src/*.zig", "src/ui/"));
    try testing.expect(!overlap("src/*.zig", "docs/"));
}

test "subagents bus: a busy claim waits; release grants it with an urgent note; the JSON round trips" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bus: Bus = try .decode(arena, "");
    try testing.expect((try bus.claim("yw_a", "src/", 0, 1)).granted);
    // Its own pattern again, or a plain path its folder covers: granted at once.
    try testing.expect((try bus.claim("yw_a", "src/", 0, 2)).granted);
    try testing.expect((try bus.claim("yw_a", "src/a.zig", 0, 2)).granted);
    try testing.expectEqual(@as(usize, 1), bus.holds.items.len);
    const busy = try bus.claim("yw_b", "src/a.zig", 0, 3);
    try testing.expect(!busy.granted);
    try testing.expectEqualStrings("yw_a", busy.holder);
    try testing.expectEqual(@as(u32, 1), busy.place);
    // The holder learns who waits.
    try testing.expectEqual(@as(usize, 1), bus.notes.items.len);
    try testing.expectEqualStrings("yw_a", bus.notes.items[0].to);
    try testing.expectEqualStrings("yw_b waits for src/a.zig, which you hold: release it (claim " ++
        "release) once you are done with it.", bus.notes.items[0].text);
    try testing.expect(!bus.notes.items[0].urgent);
    // Asking again does not queue twice.
    _ = try bus.claim("yw_b", "src/a.zig", 0, 4);
    try testing.expectEqual(@as(usize, 1), bus.wants.items.len);
    // A third run behind yw_b: place 2.
    const third = try bus.claim("yw_c", "src/a.zig", 0, 5);
    try testing.expectEqual(@as(u32, 2), third.place);
    // The JSON keeps the holds and the wants.
    var again: Bus = try .decode(arena, try bus.encode());
    try testing.expectEqual(@as(usize, 1), again.holds.items.len);
    try testing.expectEqual(@as(usize, 2), again.wants.items.len);
    try testing.expectEqualStrings(
        "{\"holds\":[" ++
            "{\"pattern\":\"src/\",\"who\":\"yw_a\",\"since\":1,\"warned\":false,\"asked\":false" ++
            "}],\"wants\":[{\"pattern\":\"src/a.zig\",\"who\":\"yw_b\",\"prio\":0,\"since\":" ++
            "3},{\"pattern\":\"src/a.zig\",\"who\":\"yw_c\",\"prio\":0,\"since\":5}]}",
        try again.encode(),
    );
    // Its run ends: all of yw_a goes, and the oldest want gets the path with an urgent note.
    try testing.expectEqual(@as(u32, 1), try again.release("yw_a", "", 6));
    try testing.expectEqual(@as(usize, 1), again.holds.items.len);
    try testing.expectEqualStrings("yw_b", again.holds.items[0].who);
    try testing.expectEqual(@as(usize, 1), again.notes.items.len);
    try testing.expectEqualStrings("yw_b", again.notes.items[0].to);
    try testing.expectEqualStrings("Your turn: src/a.zig is yours now. Release it (claim " ++
        "release) when you are done; it goes by itself when your run ends.", again.notes
        .items[0].text);
    try testing.expect(again.notes.items[0].urgent);
    try testing.expectEqual(@as(u32, 0), try again.release("yw_a", "", 7));
}

test "subagents bus: the holds and wants together stop at CLAIMS_MAX; a long pattern is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bus: Bus = try .decode(arena, "");
    for (0..CLAIMS_MAX - 1) |index| {
        try testing.expect((try bus.claim(
            "yw_a",
            try arena.print("f{d}", .{index}),
            0,
            1,
        )).granted);
    }
    // One place left: yw_b's want takes it.
    try testing.expect(!(try bus.claim("yw_b", "f0", 0, 2)).granted);
    try testing.expectEqual(CLAIMS_MAX, bus.holds.items.len + bus.wants.items.len);
    // A new claim past the cap is refused and changes nothing.
    try testing.expectError(error.TooManyClaims, bus.claim("yw_c", "g", 0, 3));
    try testing.expectEqual(CLAIMS_MAX, bus.holds.items.len + bus.wants.items.len);
    // The same want again and the claimer's own hold still pass.
    try testing.expect(!(try bus.claim("yw_b", "f0", 0, 4)).granted);
    try testing.expect((try bus.claim("yw_a", "f1", 0, 5)).granted);
    // A pattern longer than PATTERN_BYTES_MAX is refused.
    const long = try arena.alloc(u8, PATTERN_BYTES_MAX + 1);
    @memset(long, 'a');
    try testing.expectError(error.PatternTooLong, bus.claim("yw_b", long, 0, 6));
}

test "subagents bus: a higher priority goes first; age catches up" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var bus: Bus = try .decode(arena_state.allocator(), "");
    _ = try bus.claim("yw_a", "a", 0, 0);
    _ = try bus.claim("yw_b", "a", 0, 0);
    // One level up, asked 30 s later: ranked before yw_b.
    const urgent = try bus.claim("yw_c", "a", 1, 30_000);
    try testing.expectEqual(@as(u32, 1), urgent.place);
    _ = try bus.release("yw_a", "a", 30_000);
    try testing.expectEqualStrings("yw_c", bus.holds.items[0].who);
    // A bad row is an error, not an empty bus.
    try testing.expectError(error.BadRow, Bus.decode(arena_state.allocator(), "{"));
}
