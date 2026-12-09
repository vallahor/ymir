//! The read_link tool: what a session link (`ymir://session/<id>?v=<hash>#<entry>`) names,
//! read on demand: the prompt and the answer after it, and whether the session or the prompt is
//! gone or changed since the link was made. The runner reads only a subagent's session: the
//! session.db of a run folder whose name starts with the link's id.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const catalog_module = @import("../codemode/catalog.zig");
const Query = @import("query.zig");
const peer = @import("../policy/peer.zig");
const is_print = @import("../lua/support/unicode_print.zig").is_print;

const Result = catalog_module.Result;

pub const DESCRIPTION = "Read what a ymir://session/<id>?v=<hash>#<entry> link names: that " ++
    "prompt and the answer after it (no #entry: the last prompt). Says when it is gone or " ++
    "changed.";
pub const SCHEMA = "{\"type\":\"object\",\"required\":[\"link\"],\"properties\":" ++
    "{\"link\":{\"type\":\"string\"}}}";

pub const LINK_PREFIX = "ymir://session/";
/// The bytes of the answer a read gives with the prompt.
pub const ANSWER_BYTES_MAX = 4000;
/// The shortest id prefix a link may give, in hex digits.
pub const ID_PREFIX_MIN = 8;
/// The most run folders and messages one read looks at.
pub const ENTRIES_MAX: u32 = 1 << 20;
const SESSION_FILE = "session.db";
const SPACE = " \t\n\r\x0b\x0c";

/// The parts of a link, lowercase; `v` is the hash of the prompt's text ("": none).
pub const Link = struct { id: []const u8, entry: []const u8, v: []const u8 };

/// A link (`ymir://session/...`, `ymir:...`), a bare id or an id prefix of at least
/// `ID_PREFIX_MIN` hex digits; null for any other text.
pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!?Link {
    var rest = std.mem.trim(u8, text, SPACE);
    for ([_][]const u8{ LINK_PREFIX, "ymir:" }) |prefix| {
        if (rest.len >= prefix.len and std.ascii.eqlIgnoreCase(rest[0..prefix.len], prefix)) {
            rest = rest[prefix.len..];
            break;
        }
    }
    var entry: []const u8 = "";
    if (std.mem.findScalar(u8, rest, '#')) |at| {
        entry = try std.ascii.allocLowerString(arena, rest[at + 1 ..]);
        rest = rest[0..at];
        if (entry.len == 0) return null;
        if (!all_hex(entry)) return null;
    }
    var v: []const u8 = "";
    if (std.mem.find(u8, rest, "?v=")) |at| {
        v = try std.ascii.allocLowerString(arena, rest[at + 3 ..]);
        rest = rest[0..at];
        if (!all_hex(v)) return null;
    }
    if (rest.len < ID_PREFIX_MIN) return null;
    var digits: usize = 0;
    for (rest) |byte| {
        if (std.ascii.isHex(byte)) {
            digits += 1;
        } else if (byte != '-') return null;
    }
    if (digits < ID_PREFIX_MIN) return null;
    return .{ .id = try std.ascii.allocLowerString(arena, rest), .entry = entry, .v = v };
}

fn all_hex(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

/// 8 hex digits of a prompt's text without its outer spaces: a link knows when it changed.
pub fn hash(buffer: *[8]u8, text: []const u8) []const u8 {
    const value = std.hash.Fnv1a_32.hash(std.mem.trim(u8, text, SPACE));
    return std.mem.print(buffer, "{x:0>8}", .{value}) catch unreachable;
}

/// Why a link gives nothing, or what to know about what it gives.
pub const State = enum { ok, no_session, no_entry, changed };

/// What a link names: the session's id, the prompt and the answer after it.
pub const Message = struct {
    id: []const u8 = "",
    text: []const u8 = "",
    answer: []const u8 = "",
    state: State = .ok,
};

/// The session.db of the first run folder in `runs` whose name starts with `id`; null: none.
pub fn find(
    arena: Allocator,
    io: std.Io,
    runs: []const u8,
    id: []const u8,
) Allocator.Error!?[]const u8 {
    if (id.len == 0) return null;
    if (runs.len == 0) return null;
    var folder = std.Io.Dir.cwd().openDir(io, runs, .{ .iterate = true }) catch return null;
    defer folder.close(io);
    var entries = folder.iterate();
    for (0..ENTRIES_MAX) |_| {
        const entry = (entries.next(io) catch return null) orelse return null;
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, id)) continue;
        const path = try std.fs.path.join(arena, &.{ runs, entry.name, SESSION_FILE });
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return path else |_| {}
    }
    return null;
}

/// The prompt `entry` names in the session.db at `path` ("": the last prompt), checked
/// against `v`. The store keeps no message ids, so an entry is never found.
pub fn read(
    arena: Allocator,
    path: []const u8,
    entry: []const u8,
    v: []const u8,
) Allocator.Error!Message {
    var message: Message = .{};
    const folder = std.fs.path.dirname(path) orelse "";
    message.id = std.fs.path.basename(folder);
    const path_z = try arena.dupeSentinel(u8, path, 0);
    var db = sqlite.Db.open(path_z, .read_only) catch return .{ .state = .no_session };
    defer db.close();
    var statement = db.prepare("SELECT data FROM agent_message ORDER BY n") catch
        return .{ .state = .no_session };
    defer statement.finalize();
    // Each row is parsed in a scratch arena that the next row reuses.
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    var found = false;
    var after = false;
    for (0..ENTRIES_MAX) |_| {
        const more = statement.step() catch return .{ .state = .no_session };
        if (!more) break;
        _ = scratch_state.reset(.retain_capacity);
        const scratch = scratch_state.allocator();
        const value = std.json.parseFromSliceLeaky(
            std.json.Value,
            scratch,
            statement.column_text(0),
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const role = string_field(value, "role");
        if (std.mem.eql(u8, role, "user")) {
            if (found and entry.len > 0) {
                after = false;
                continue;
            }
            if (entry.len == 0) {
                message.text = try arena.dupe(u8, try text_of(scratch, value));
                message.answer = "";
                found = true;
                after = true;
            }
        } else if (std.mem.eql(u8, role, "assistant")) {
            if (after) {
                const text = try text_of(scratch, value);
                // The last text of the turn is its answer.
                if (std.mem.trim(u8, text, SPACE).len > 0) {
                    message.answer = try arena.dupe(u8, text);
                }
            }
        }
    }
    if (!found) return .{ .id = message.id, .state = .no_entry };
    if (message.answer.len > ANSWER_BYTES_MAX) {
        message.answer = try arena.print("{s}…", .{message.answer[0..ANSWER_BYTES_MAX]});
    }
    var buffer: [8]u8 = undefined;
    if (v.len > 0 and !std.mem.eql(u8, hash(&buffer, message.text), v)) message.state = .changed;
    return message;
}

/// A message's text: its content string, or its text parts joined.
fn text_of(arena: Allocator, message: std.json.Value) Allocator.Error![]const u8 {
    if (message != .object) return "";
    const content = message.object.get("content") orelse return "";
    switch (content) {
        .string => |text| return text,
        .array => |parts| {
            var out: std.ArrayList(u8) = .empty;
            for (parts.items) |part| {
                if (!std.mem.eql(u8, string_field(part, "type"), "text")) continue;
                try out.appendSlice(arena, string_field(part, "text"));
            }
            return out.items;
        },
        else => return "",
    }
}

fn string_field(value: std.json.Value, name: []const u8) []const u8 {
    if (value != .object) return "";
    const field = value.object.get(name) orelse return "";
    return if (field == .string) field.string else "";
}

/// The read_link call with session context for cross-session admission.
pub fn tool_in(
    arena: Allocator,
    place: ?Query.Place,
    runs: []const u8,
    args_json: []const u8,
) Allocator.Error!Result {
    return run_tool(arena, if (place) |p| p.io else null, place, runs, args_json);
}

/// The read_link call. A subagent's session.db keeps no folder, so a read never needs the
/// user's yes for a session of another project.
pub fn tool(
    arena: Allocator,
    io: ?std.Io,
    runs: []const u8,
    args_json: []const u8,
) Allocator.Error!Result {
    return run_tool(arena, io, null, runs, args_json);
}

fn run_tool(
    arena: Allocator,
    io: ?std.Io,
    place: ?Query.Place,
    runs: []const u8,
    args_json: []const u8,
) Allocator.Error!Result {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return failed("read_link: the arguments are not JSON"),
        };
    const text = string_field(value, "link");
    const link = try parse(arena, text) orelse {
        var quoted: std.Io.Writer.Allocating = .init(arena);
        quote_write(&quoted.writer, text) catch return error.OutOfMemory;
        return failed(try arena.print(
            "read_link: {s} is not a session link",
            .{quoted.written()},
        ));
    };
    const no_session = try arena.print("invalid link: no session {s}", .{link.id});
    const path = (if (io) |found_io| try find(arena, found_io, runs, link.id) else null) orelse
        return failed(no_session);
    var cross_head: []const u8 = "";
    if (place) |p| {
        const folder = std.fs.path.dirname(path) orelse "";
        const target_id = std.fs.path.basename(folder);
        const own = Query.conversation_id(p, target_id) catch false;
        const access = Query.check_peer_read(p, arena, target_id, own) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => Query.PeerAccess{ .locked = .session },
        };
        switch (access) {
            .own => {},
            .locked => |layer| return failed(try arena.print(
                "read_link: {s} is locked by its {s} settings (cross_read); " ++
                    "another session cannot read it",
                .{ target_id, layer.name() },
            )),
            .cross => |info| {
                cross_head = try peer.data_head(arena, info.session, info.root);
            },
        }
    }
    const message = try read(arena, path, link.entry, link.v);
    switch (message.state) {
        .no_session => return failed(no_session),
        .no_entry => return failed(try arena.print(
            "invalid link: session {s} has no message {s}",
            .{ link.id, link.entry },
        )),
        .ok, .changed => {},
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    if (cross_head.len != 0) {
        writer.print("{s}\n", .{cross_head}) catch return error.OutOfMemory;
    }
    writer.print("Session {s} ()", .{message.id}) catch return error.OutOfMemory;
    if (message.state == .changed) {
        writer.writeAll("\nNote: this message changed since the link was made.") catch
            return error.OutOfMemory;
    }
    const answer = if (message.answer.len > 0) message.answer else "(none)";
    writer.print("\n\nPrompt:\n{s}\n\nAnswer:\n{s}", .{ message.text, answer }) catch
        return error.OutOfMemory;
    return .{ .text = out.written() };
}

fn failed(text: []const u8) Result {
    return .{ .text = text, .failed = true };
}

/// `text` quoted by `quote_write`, for a format argument (`{s}`).
pub fn quote_alloc(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    quote_write(&out.writer, text) catch return error.OutOfMemory;
    return out.written();
}

/// `text` in double quotes: a printable character (a letter, number, punctuation or symbol)
/// as itself, `"` and `\` escaped, a control by its letter (\n), another character by its code
/// (\x01, \u0301, \U000e0001), a byte that is not UTF-8 as \x##.
pub fn quote_write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte < 0x80) {
            index += 1;
            switch (byte) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                0x07 => try w.writeAll("\\a"),
                0x08 => try w.writeAll("\\b"),
                0x1b => try w.writeAll("\\e"),
                0x0c => try w.writeAll("\\f"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x0b => try w.writeAll("\\v"),
                0x20...0x21, 0x23...0x5b, 0x5d...0x7e => try w.writeByte(byte),
                else => try w.print("\\x{x:0>2}", .{byte}),
            }
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(byte) catch 0;
        const rune: ?u21 = if (width > 0 and index + width <= text.len)
            std.unicode.utf8Decode(text[index..][0..width]) catch null
        else
            null;
        if (rune) |given| {
            if (is_print(given)) {
                try w.writeAll(text[index..][0..width]);
            } else if (given <= 0xffff) {
                try w.print("\\u{x:0>4}", .{given});
            } else try w.print("\\U{x:0>8}", .{given});
            index += width;
        } else {
            try w.print("\\x{x:0>2}", .{byte});
            index += 1;
        }
    }
    try w.writeByte('"');
}

const testing = std.testing;

test "read_link: a link, a bare id and an id prefix parse; other text does not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const U = "019a2b3c-4d5e-7f80-9123-456789abcdef";
    const full = (try parse(arena, "ymir:" ++ U ++ "#a1b2c3d4")).?;
    try testing.expectEqualStrings(U, full.id);
    try testing.expectEqualStrings("a1b2c3d4", full.entry);
    // An uppercase entry matches the lowercase ids.
    const upper = (try parse(arena, "ymir:" ++ U ++ "#A1B2C3D4")).?;
    try testing.expectEqualStrings("a1b2c3d4", upper.entry);
    const spaced = (try parse(arena, "  YMIR:019A2B3C-4D5E \n")).?;
    try testing.expectEqualStrings("019a2b3c-4d5e", spaced.id);
    try testing.expectEqualStrings("", spaced.entry);
    const bare = (try parse(arena, "019a2b3c")).?;
    try testing.expectEqualStrings("019a2b3c", bare.id);
    const hashed = (try parse(arena, "ymir://session/" ++ U ++ "?v=0A1B2C3D#E1")).?;
    try testing.expectEqualStrings(U, hashed.id);
    try testing.expectEqualStrings("0a1b2c3d", hashed.v);
    try testing.expectEqualStrings("e1", hashed.entry);
    const bad = [_][]const u8{
        "",                    "ymir:",              "019a2b3",        "019a-2b3-",
        "hello world",         "ymir:019a2b3cz",     "ymir:019a2b3c#", "ymir:019a2b3c#xyz",
        "yw_86415355a1b0a7ad", "s_0123456789abcdef",
    };
    for (bad) |text| {
        if (try parse(arena, text)) |link| {
            std.debug.print("{s} should not parse: {s}\n", .{ text, link.id });
            return error.TestUnexpectedResult;
        }
    }
}

/// A runs folder with one run whose session.db has these messages.
fn runs_fixture(
    tmp: *testing.TmpDir,
    arena: Allocator,
    run: []const u8,
    rows: []const []const u8,
) ![]const u8 {
    const io = testing.io;
    const folder = try std.fs.path.join(arena, &.{ "runs", run });
    try tmp.dir.createDirPath(io, folder);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const runs = try std.fs.path.join(arena, &.{ root, "runs" });
    const path = try std.fs.path.join(arena, &.{ runs, run, SESSION_FILE });
    var db = try sqlite.Db.open(try arena.dupeSentinel(u8, path, 0), .read_write_create);
    defer db.close();
    try db.exec("CREATE TABLE agent_message(n INTEGER PRIMARY KEY, at INTEGER, data TEXT)");
    for (rows, 1..) |row, n| {
        var insert = try db.prepare("INSERT INTO agent_message VALUES (?, ?, ?)");
        defer insert.finalize();
        try insert.bind_int(1, @intCast(n));
        try insert.bind_int(2, @intCast(n));
        try insert.bind_text(3, row);
        _ = try insert.step();
    }
    return runs;
}

fn call(arena: Allocator, runs: []const u8, link_text: []const u8) !Result {
    const args = try std.json.Stringify.valueAlloc(arena, .{ .link = link_text }, .{});
    return tool(arena, testing.io, runs, args);
}

test "read_link: the tool texts; a link that does not parse; no session" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("Read what a ymir://session/<id>?v=<hash>#<entry> link " ++
        "names: that prompt and the answer after it (no #entry: the last prompt). Says when " ++
        "it is gone or changed.", DESCRIPTION);
    try testing.expectEqualStrings("{\"type\":\"object\",\"required\":[\"link\"]," ++
        "\"properties\":{\"link\":{\"type\":\"string\"}}}", SCHEMA);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const runs = try runs_fixture(&tmp, arena, "yw_019a2b3c4d5e6f70", &.{});
    const not_json = try tool(arena, testing.io, runs, "{link");
    try testing.expect(not_json.failed);
    try testing.expectEqualStrings("read_link: the arguments are not JSON", not_json.text);
    const subagent = try call(arena, runs, "ymir://session/yw_019a2b3c4d5e6f70");
    try testing.expect(subagent.failed);
    try testing.expectEqualStrings(
        "read_link: \"ymir://session/yw_019a2b3c4d5e6f70\" is not a session link",
        subagent.text,
    );
    const quoted = try call(arena, runs, "a \"b\"\\\x01\n");
    try testing.expectEqualStrings(
        "read_link: \"a \\\"b\\\"\\\\\\x01\\n\" is not a session link",
        quoted.text,
    );
    // Unicode that does not print is escaped by its code.
    const unicode = try call(arena, runs, "\x1b\u{200b}\u{a0}é\u{e000}\u{1f600}\u{e0001}");
    try testing.expectEqualStrings(
        "read_link: \"\\e\\u200b\\u00a0é\\ue000\u{1f600}\\U000e0001\" is not a session link",
        unicode.text,
    );
    // A combining mark does not print; U+0345 is a lowercase letter too.
    const marks = try call(arena, runs, "e\u{301}\u{345}\u{85}\x7f");
    try testing.expectEqualStrings(
        "read_link: \"e\\u0301\u{345}\\u0085\\x7f\" is not a session link",
        marks.text,
    );
    // A byte that is not UTF-8 by its value: a bad lead, a surrogate, a cut sequence.
    var bytes: std.Io.Writer.Allocating = .init(arena);
    try quote_write(&bytes.writer, "a\xffb\xed\xa0\x80\xe2\x82");
    try testing.expectEqualStrings("\"a\\xffb\\xed\\xa0\\x80\\xe2\\x82\"", bytes.written());
    // A run folder's name starts with yw_: a hex id is never its prefix.
    const missing = try call(arena, runs, "ymir:019a2b3c");
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("invalid link: no session 019a2b3c", missing.text);
    const no_link = try tool(arena, testing.io, runs, "{}");
    try testing.expectEqualStrings("read_link: \"\" is not a session link", no_link.text);
}

test "read_link: the last prompt and its answer; a changed prompt; an entry is not found" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const long: [ANSWER_BYTES_MAX + 10]u8 = @splat('x');
    const runs = try runs_fixture(&tmp, arena, "019a2b3c-4d5e", &.{
        "{\"role\":\"user\",\"content\":\"How big is the cache?\"}",
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"It is 64 MB.\"}]}",
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\" Thanks \"}]}",
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Welcome.\"}," ++
            "{\"type\":\"toolCall\",\"name\":\"read\",\"arguments\":{}}]}",
        "{\"role\":\"toolResult\",\"toolName\":\"read\",\"content\":\"file\"}",
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"  \"}]}",
    });
    var buffer: [8]u8 = undefined;
    const v = hash(&buffer, "Thanks");
    try testing.expectEqualStrings(v, hash(&buffer, " Thanks "));
    const kept = try call(arena, runs, try arena.print("ymir://session/019a2b3c?v={s}", .{v}));
    try testing.expect(!kept.failed);
    try testing.expectEqualStrings(
        "Session 019a2b3c-4d5e ()\n\nPrompt:\n Thanks \n\nAnswer:\nWelcome.",
        kept.text,
    );
    const changed = try call(arena, runs, "ymir://session/019a2b3c?v=00000000");
    try testing.expectEqualStrings("Session 019a2b3c-4d5e ()\nNote: this message changed " ++
        "since the link was made.\n\nPrompt:\n Thanks \n\nAnswer:\nWelcome.", changed.text);
    const entry = try call(arena, runs, "ymir://session/019a2b3c-4d5e?v=" ++ "1234abcd#E1");
    try testing.expect(entry.failed);
    try testing.expectEqualStrings(
        "invalid link: session 019a2b3c-4d5e has no message e1",
        entry.text,
    );
    var tmp_long = testing.tmpDir(.{});
    defer tmp_long.cleanup();
    const long_runs = try runs_fixture(&tmp_long, arena, "0123456789", &.{
        "{\"role\":\"user\",\"content\":\"q\"}",
        "{\"role\":\"assistant\",\"content\":\"" ++ long ++ "\"}",
        "{\"role\":\"user\",\"content\":\"unanswered\"}",
    });
    const unanswered = try call(arena, long_runs, "01234567");
    try testing.expectEqualStrings(
        "Session 0123456789 ()\n\nPrompt:\nunanswered\n\nAnswer:\n(none)",
        unanswered.text,
    );
    var tmp_cut = testing.tmpDir(.{});
    defer tmp_cut.cleanup();
    const cut_runs = try runs_fixture(&tmp_cut, arena, "0123456789", &.{
        "{\"role\":\"user\",\"content\":\"q\"}",
        "{\"role\":\"assistant\",\"content\":\"" ++ long ++ "\"}",
    });
    const cut = try call(arena, cut_runs, "01234567");
    const answer_at = std.mem.find(u8, cut.text, "Answer:\n").? + "Answer:\n".len;
    try testing.expectEqualStrings(long[0..ANSWER_BYTES_MAX] ++ "…", cut.text[answer_at..]);
}
