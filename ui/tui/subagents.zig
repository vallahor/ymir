//! The subagents drawer (Ctrl+S): the runs of the open session, from `subagents/list` and
//! `subagent.updated`, and the read-only transcript of one run from `session/items`.
const std = @import("std");
const client_file = @import("ymir_client");
const event = @import("event.zig");
const wire = client_file.wire;
const Timeline = client_file.timeline.Timeline;
const assert = std.debug.assert;

const Drawer = @This();

/// The runs the drawer keeps; a run past it is counted in `left_out`.
pub const ENTRIES_MAX = 64;
const SESSION_BYTES_MAX = client_file.client.SESSION_ID_BYTES_MAX;
const NAME_BYTES_MAX = 64;
const ROLE_BYTES_MAX = 32;
const MODEL_BYTES_MAX = 64;
/// The items of one transcript page (`session/items` takes 1 to 200).
pub const TRANSCRIPT_ITEMS_MAX: u32 = 200;

/// The run state of a subagent on the wire (`SubagentInfo.state`).
pub const State = enum {
    queued,
    running,
    sleeping,
    done,
    failed,
    cancelled,
    died,

    /// Null: a state this client does not know.
    pub fn parse(raw: []const u8) ?State {
        return std.meta.stringToEnum(State, raw);
    }

    /// The run ended: its elapsed time stops at `ended_ms`.
    pub fn ended(state: State) bool {
        return switch (state) {
            .queued, .running, .sleeping => false,
            .done, .failed, .cancelled, .died => true,
        };
    }
};

/// One run, with the text the drawer shows cut to its buffers.
pub const Entry = struct {
    session_bytes: [SESSION_BYTES_MAX]u8 = undefined,
    session_len: u8 = 0,
    name_bytes: [NAME_BYTES_MAX]u8 = undefined,
    name_len: u8 = 0,
    role_bytes: [ROLE_BYTES_MAX]u8 = undefined,
    role_len: u8 = 0,
    model_bytes: [MODEL_BYTES_MAX]u8 = undefined,
    model_len: u8 = 0,
    /// Null: the host sent a state this client does not know.
    state: ?State = null,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    /// Null: the host sent no usage.
    cost: ?f64 = null,

    pub fn session(entry: *const Entry) []const u8 {
        return entry.session_bytes[0..entry.session_len];
    }

    pub fn name(entry: *const Entry) []const u8 {
        return entry.name_bytes[0..entry.name_len];
    }

    pub fn role(entry: *const Entry) []const u8 {
        return entry.role_bytes[0..entry.role_len];
    }

    pub fn model(entry: *const Entry) []const u8 {
        return entry.model_bytes[0..entry.model_len];
    }

    fn set(entry: *Entry, info: wire.SubagentInfo) void {
        assert(info.session.len <= SESSION_BYTES_MAX);
        entry.session_len = copy(&entry.session_bytes, info.session);
        const label = if (info.name.len > 0) info.name else if (info.task.len > 0)
            first_line(info.task)
        else
            info.session;
        entry.name_len = copy(&entry.name_bytes, label);
        entry.role_len = copy(&entry.role_bytes, if (info.role.len > 0) info.role else info.agent);
        entry.model_len = copy(&entry.model_bytes, info.model);
        entry.state = State.parse(info.state);
        entry.started_ms = info.started_ms;
        entry.ended_ms = info.ended_ms;
        entry.cost = if (info.usage) |usage| usage.cost else null;
    }
};

/// What the drawer shows.
pub const View = enum { list, transcript };

/// What a key asks of the app.
pub const Action = union(enum) {
    none,
    close,
    /// Read the transcript of the entry at this index.
    open_transcript: u8,
    /// Cancel the running subagent at this index.
    cancel: u8,
    /// Resume the paused/ended subagent at this index.
    resume_run: u8,
};

/// Overflow session id hashes tracked to avoid double-counting repeated updates.
const OVERFLOW_HASHES_MAX = 128;

entries: [ENTRIES_MAX]Entry = undefined,
count: u8 = 0,
/// Runs the host sent past `ENTRIES_MAX`.
left_out: u32 = 0,
overflow_hashes: [OVERFLOW_HASHES_MAX]u64 = undefined,
overflow_hash_count: u8 = 0,
open: bool = false,
view: View = .list,
choice: u8 = 0,
/// Top visible row index in list view (persistent scroll offset).
list_scroll: u32 = 0,
/// The entry of the transcript view.
shown: u8 = 0,
/// Rows above the bottom of the transcript.
scroll: u32 = 0,
transcript: Timeline,

pub fn init(gpa: std.mem.Allocator) Drawer {
    return .{ .transcript = .init(gpa) };
}

pub fn deinit(drawer: *Drawer) void {
    drawer.transcript.deinit();
    drawer.* = undefined;
}

/// A new session: no runs, closed.
pub fn reset(drawer: *Drawer) void {
    drawer.count = 0;
    drawer.left_out = 0;
    drawer.overflow_hash_count = 0;
    drawer.list_scroll = 0;
    drawer.close();
}

pub fn show(drawer: *Drawer) void {
    drawer.open = true;
    drawer.view = .list;
    drawer.choice = @min(drawer.choice, drawer.count -| 1);
}

pub fn close(drawer: *Drawer) void {
    drawer.open = false;
    drawer.view = .list;
    drawer.list_scroll = 0;
    drawer.transcript.clear();
}

/// `subagents/list`: the list replaces the runs the drawer had.
pub fn replace(drawer: *Drawer, infos: []const wire.SubagentInfo) void {
    drawer.count = 0;
    drawer.left_out = 0;
    drawer.overflow_hash_count = 0;
    for (infos) |info| drawer.update(info);
    drawer.choice = @min(drawer.choice, drawer.count -| 1);
}

/// `subagent.updated` or a snapshot record: updates its run or adds it.
pub fn update(drawer: *Drawer, info: wire.SubagentInfo) void {
    if (info.session.len == 0 or info.session.len > SESSION_BYTES_MAX) return;
    for (drawer.entries[0..drawer.count]) |*entry| {
        if (std.mem.eql(u8, entry.session(), info.session)) {
            entry.set(info);
            return;
        }
    }
    if (drawer.count == ENTRIES_MAX) {
        const hash = std.hash.Wyhash.hash(0, info.session);
        for (drawer.overflow_hashes[0..drawer.overflow_hash_count]) |seen| {
            if (seen == hash) return;
        }
        if (drawer.overflow_hash_count < OVERFLOW_HASHES_MAX) {
            drawer.overflow_hashes[drawer.overflow_hash_count] = hash;
            drawer.overflow_hash_count += 1;
        }
        drawer.left_out += 1;
        return;
    }
    drawer.entries[drawer.count] = .{};
    drawer.entries[drawer.count].set(info);
    drawer.count += 1;
}

pub fn list(drawer: *const Drawer) []const Entry {
    return drawer.entries[0..drawer.count];
}

/// The transcript page came: the view shows it from its last row.
pub fn show_transcript(
    drawer: *Drawer,
    scratch: std.mem.Allocator,
    index: u8,
    page: wire.ItemsResult,
) client_file.timeline.Error!void {
    assert(index < drawer.count);
    drawer.transcript.clear();
    _ = try drawer.transcript.prepend(scratch, page);
    drawer.shown = index;
    drawer.scroll = 0;
    drawer.view = .transcript;
}

pub fn active_count(drawer: *const Drawer) u32 {
    var active: u32 = 0;
    for (drawer.entries[0..drawer.count]) |*entry| {
        const st = entry.state orelse continue;
        if (!st.ended()) active += 1;
    }
    return active;
}

pub fn shown_session(drawer: *const Drawer) []const u8 {
    if (!drawer.open or drawer.view != .transcript or drawer.shown >= drawer.count) return "";
    return drawer.entries[drawer.shown].session();
}

pub fn handle_key(drawer: *Drawer, key: event.Key, page_rows: u32) Action {
    assert(drawer.open);
    const page: u32 = @max(1, page_rows);
    const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
    switch (drawer.view) {
        .list => switch (key.code) {
            .escape => return .close,
            .up => drawer.choice -|= 1,
            .down => if (drawer.choice + 1 < drawer.count) {
                drawer.choice += 1;
            },
            .page_up => {
                const delta: u8 = @intCast(@min(page, std.math.maxInt(u8)));
                drawer.choice -|= delta;
            },
            .page_down => if (drawer.count > 0) {
                const delta: u8 = @intCast(@min(page, std.math.maxInt(u8)));
                drawer.choice = @min(drawer.choice +| delta, drawer.count - 1);
            },
            .home => drawer.choice = 0,
            .end => if (drawer.count > 0) {
                drawer.choice = drawer.count - 1;
            },
            .enter => if (drawer.choice < drawer.count) {
                return .{ .open_transcript = drawer.choice };
            },
            .codepoint => if (plain) switch (key.codepoint) {
                'q' => return .close,
                'k' => drawer.choice -|= 1,
                'j' => if (drawer.choice + 1 < drawer.count) {
                    drawer.choice += 1;
                },
                'c' => if (drawer.choice < drawer.count) {
                    return .{ .cancel = drawer.choice };
                },
                'r' => if (drawer.choice < drawer.count) {
                    return .{ .resume_run = drawer.choice };
                },
                else => {},
            },
            else => {},
        },
        .transcript => switch (key.code) {
            .escape => {
                drawer.view = .list;
                drawer.transcript.clear();
            },
            .page_up, .up => drawer.scroll +|= if (key.code == .up) 1 else page,
            .page_down, .down => drawer.scroll -|= if (key.code == .down) 1 else page,
            .home => drawer.scroll = std.math.maxInt(u32),
            .end => drawer.scroll = 0,
            .codepoint => if (plain) switch (key.codepoint) {
                'k' => drawer.scroll +|= 1,
                'j' => drawer.scroll -|= 1,
                else => {},
            },
            else => {},
        },
    }
    return .none;
}

pub fn scroll_wheel(drawer: *Drawer, delta: i32, page_rows: u32) void {
    if (!drawer.open or delta == 0) return;
    switch (drawer.view) {
        .list => {
            if (drawer.count == 0) return;
            var sel: u32 = drawer.choice;
            @import("popup.zig").scroll_list(
                &drawer.list_scroll,
                &sel,
                drawer.count,
                page_rows,
                delta,
            );
            drawer.choice = @intCast(@min(sel, drawer.count - 1));
        },
        .transcript => {
            const step: u32 = @intCast(@min(@abs(delta), 32));
            if (delta < 0) {
                drawer.scroll +|= step;
            } else {
                drawer.scroll -|= step;
            }
        },
    }
}

pub fn select_at(drawer: *Drawer, index: u32) Action {
    if (!drawer.open or drawer.view != .list) return .none;
    if (index >= drawer.count) return .none;
    drawer.choice = @intCast(index);
    return .{ .open_transcript = drawer.choice };
}

pub fn back_to_list(drawer: *Drawer) void {
    if (!drawer.open or drawer.view != .transcript) return;
    drawer.view = .list;
    drawer.transcript.clear();
}

fn copy(buffer: []u8, text: []const u8) u8 {
    assert(buffer.len <= std.math.maxInt(u8));
    var len = @min(text.len, buffer.len);
    // Cut on a UTF-8 boundary.
    while (len > 0 and len < text.len and text[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(buffer[0..len], text[0..len]);
    return @intCast(len);
}

fn first_line(text: []const u8) []const u8 {
    return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
}

test "tui subagents: states parse, updates replace, the limit counts left-out runs" {
    const testing = std.testing;
    try testing.expectEqual(State.done, State.parse("done").?);
    try testing.expectEqual(@as(?State, null), State.parse("finished"));
    try testing.expect(State.died.ended());
    try testing.expect(!State.sleeping.ended());

    var drawer: Drawer = .init(testing.allocator);
    defer drawer.deinit();
    drawer.update(.{ .session = "yw_a", .state = "running", .task = "build it\nthen test" });
    drawer.update(.{ .session = "yw_a", .state = "done", .usage = .{ .cost = 0.5 } });
    try testing.expectEqual(1, drawer.count);
    try testing.expectEqual(State.done, drawer.list()[0].state.?);
    try testing.expectEqualStrings("yw_a", drawer.list()[0].name());
    try testing.expectEqual(@as(?f64, 0.5), drawer.list()[0].cost);
    var buffer: [8]u8 = undefined;
    for (0..ENTRIES_MAX + 2) |index| {
        const id = try std.mem.print(&buffer, "r{d}", .{index});
        drawer.update(.{ .session = id, .state = "queued" });
    }
    try testing.expectEqual(ENTRIES_MAX, drawer.count);
    try testing.expectEqual(3, drawer.left_out);
    // Repeated updates for an already overflowed session must not double-count `left_out`.
    drawer.update(.{ .session = "r64", .state = "running" });
    drawer.update(.{ .session = "r64", .state = "done" });
    try testing.expectEqual(3, drawer.left_out);
}
