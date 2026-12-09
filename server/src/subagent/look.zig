//! What a subagent's transcript and branch show of its progress: the counts of subagent activity
//! (calls, edits, reads, tests in a window, the last edit, the call still open) and the
//! `git diff --shortstat` lines. Pure reads of rows and text the caller loads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const transcript = @import("../agent/transcript.zig");

/// The most transcript rows one read takes.
pub const ROWS_MAX: u32 = 100_000;

pub const Lines = struct { files: i64 = 0, add: i64 = 0, del: i64 = 0 };

/// " 3 files changed, 10 insertions(+), 2 deletions(-)" as its counts.
pub fn shortstat(text: []const u8) Lines {
    var lines: Lines = .{};
    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \t\r\n"), ',');
    while (parts.next()) |part| {
        var words = std.mem.tokenizeAny(u8, part, " \t\r\n");
        const number = words.next() orelse continue;
        const kind = words.next() orelse continue;
        const n = std.fmt.parseInt(i64, number, 10) catch 0;
        if (std.mem.startsWith(u8, kind, "file")) {
            lines.files = n;
        } else if (std.mem.startsWith(u8, kind, "insertion")) {
            lines.add = n;
        } else if (std.mem.startsWith(u8, kind, "deletion")) lines.del = n;
    }
    return lines;
}

pub const Scan = struct {
    /// In the window: the model's calls and the calls its scripts made.
    tools: u32 = 0,
    nested: u32 = 0,
    /// In the window, from the calls as written.
    edits: u32 = 0,
    reads: u32 = 0,
    tests: u32 = 0,
    /// Unix ms of the last edit or write call; 0: none.
    last_edit: i64 = 0,
    /// The newest call that has no result yet; empty: none.
    open_name: []const u8 = "",
    open_at: i64 = 0,
};

const Kinds = struct { edits: u32 = 0, reads: u32 = 0, tests: u32 = 0 };

/// A call's edits, reads and tests; a script's are the calls its code writes.
fn call_kinds(name: []const u8, args: ?std.json.Value) Kinds {
    const Tool = enum { edit, write, read, bash, codemode };
    const tool = std.meta.stringToEnum(Tool, name) orelse return .{};
    switch (tool) {
        .edit, .write => return .{ .edits = 1 },
        .read => return .{ .reads = 1 },
        .bash => {
            const command = string_of(args, "command");
            const test_keys = [_][]const u8{ "test.sh", "headless_check" };
            for (test_keys) |key| {
                if (std.mem.find(u8, command, key) != null) return .{ .tests = 1 };
            }
            return .{};
        },
        .codemode => {
            const code = string_of(args, "code");
            return .{
                .edits = count(code, &.{
                    "tools.edit", "tools.write", "replace_all{", "edit_files{",
                }),
                .reads = count(code, &.{ "tools.read", "read_all(", "around{" }),
                .tests = count(code, &.{ "tests{", "headless{", "test.sh", "headless_check" }),
            };
        },
    }
}

fn count(text: []const u8, keys: []const []const u8) u32 {
    var n: usize = 0;
    for (keys) |key| n += std.mem.count(u8, text, key);
    return @intCast(@min(n, std.math.maxInt(u32)));
}

fn string_of(value: ?std.json.Value, key: []const u8) []const u8 {
    const object = value orelse return "";
    if (object != .object) return "";
    const field = object.object.get(key) orelse return "";
    return if (field == .string) field.string else "";
}

fn integer_of(value: ?std.json.Value) i64 {
    const v = value orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |x| if (@abs(x) < 9.0e18) @intFromFloat(x) else 0,
        else => 0,
    };
}

const EDIT_MARKERS = [_][]const u8{
    "\"name\":\"edit\"", "\"name\":\"write\"", "tools.edit", "tools.write", "replace_all{",
    "edit_files{",
};

fn edit_marker(row: []const u8) bool {
    for (EDIT_MARKERS) |key| if (std.mem.find(u8, row, key) != null) return true;
    return false;
}

/// A call as a line names it: the tool, or bash with the base name of its first word (of its
/// script for `sh script`).
pub fn call_name(
    arena: Allocator,
    name: []const u8,
    args: ?std.json.Value,
) Allocator.Error![]const u8 {
    if (!std.mem.eql(u8, name, "bash")) return name;
    var words = std.mem.tokenizeAny(u8, string_of(args, "command"), " \t\r\n");
    const first = words.next() orelse return name;
    const second = words.next();
    const program = if (std.mem.eql(u8, first, "sh") and second != null) second.? else first;
    return arena.print("bash {s}", .{std.fs.path.basename(program)});
}

/// The rows of a transcript, oldest first: from the newest back, each row in the window counts;
/// older ones are read only until the newest call and the last edit are known.
pub fn scan(arena: Allocator, rows: []const []const u8, since: i64) Allocator.Error!Scan {
    var result: Scan = .{};
    var answered: std.StringHashMapUnmanaged(void) = .empty;
    var newest_seen = false;
    var behind = false;
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        const row = rows[index];
        if (row.len == 0) continue;
        const has_call = std.mem.find(u8, row, "\"type\":\"toolCall\"") != null;
        if (behind and newest_seen) {
            if (result.last_edit != 0) return result;
            if (!has_call or !edit_marker(row)) continue;
        }
        const message = std.json.parseFromSliceLeaky(std.json.Value, arena, row, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        if (message != .object) continue;
        const at = integer_of(message.object.get("timestamp"));
        if (at == 0) continue;
        const in_window = at >= since;
        if (!in_window) behind = true;
        const Role = enum { toolResult, assistant };
        const role_text = string_of(message, "role");
        const role = std.meta.stringToEnum(Role, role_text) orelse continue;
        switch (role) {
            .toolResult => {
                try answered.put(arena, string_of(message, "toolCallId"), {});
                if (in_window and std.mem.eql(u8, string_of(message, "toolName"), "codemode")) {
                    const details = message.object.get("details");
                    const calls = if (details != null and details.? == .object)
                        integer_of(details.?.object.get("calls"))
                    else
                        0;
                    result.nested +|= @intCast(std.math.clamp(calls, 0, std.math.maxInt(u32)));
                }
            },
            .assistant => {
                const content = message.object.get("content") orelse continue;
                if (content != .array) continue;
                for (content.array.items) |block| {
                    if (!std.mem.eql(u8, string_of(block, "type"), "toolCall")) continue;
                    const name = string_of(block, "name");
                    const args = if (block == .object) block.object.get("arguments") else null;
                    const kinds = call_kinds(name, args);
                    if (in_window) {
                        result.tools +|= 1;
                        result.edits +|= kinds.edits;
                        result.reads +|= kinds.reads;
                        result.tests +|= kinds.tests;
                    }
                    if (kinds.edits > 0 and result.last_edit == 0) result.last_edit = at;
                    if (!newest_seen and !answered.contains(string_of(block, "id"))) {
                        result.open_name = try call_name(arena, name, args);
                    }
                }
                if (!newest_seen and has_call) {
                    newest_seen = true;
                    result.open_at = at;
                }
            },
        }
    }
    return result;
}

pub const ReadError = Allocator.Error || sqlite.Error;

/// The `agent_message` rows of the session.db at `path`, oldest first, at most `ROWS_MAX`.
/// A missing file or table has no rows.
pub fn read_rows(arena: Allocator, path: []const u8) ReadError![]const []const u8 {
    if (path.len == 0) return &.{};
    const path_z = try arena.dupeSentinel(u8, path, 0);
    var db = sqlite.Db.open(path_z, .read_only) catch return &.{};
    defer db.close();
    try db.busy_timeout(2_000);
    var table = try db.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND " ++
        "name = 'agent_message'");
    defer table.finalize();
    if (!try table.step()) return &.{};
    var statement = try db.prepare("SELECT data FROM agent_message ORDER BY n LIMIT ?1");
    defer statement.finalize();
    try statement.bind_int(1, ROWS_MAX);
    var rows: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) {
        try rows.append(arena, try arena.dupe(u8, statement.column_text(0)));
    }
    return rows.items;
}

/// Rows read once, as the history log a resume note reads.
pub const RowsLog = struct {
    /// Oldest first.
    rows: []const []const u8,

    pub fn log(rows_log: *RowsLog) transcript.Log {
        return .{ .context = rows_log, .newest_fn = newest };
    }

    fn newest(context: ?*anyopaque, visit: transcript.Visit) error{LogFailed}!void {
        const rows_log: *RowsLog = @ptrCast(@alignCast(context.?));
        var index = rows_log.rows.len;
        while (index > 0) {
            index -= 1;
            if (!visit.row(@intCast(index + 1), rows_log.rows[index])) return;
        }
    }
};

const testing = std.testing;

test "subagent look: shortstat counts and the call names" {
    const lines = shortstat(" 3 files changed, 10 insertions(+), 2 deletions(-)\n");
    try testing.expectEqual(@as(i64, 3), lines.files);
    try testing.expectEqual(@as(i64, 10), lines.add);
    try testing.expectEqual(@as(i64, 2), lines.del);
    const one = shortstat(" 1 file changed, 1 insertion(+)");
    try testing.expectEqual(@as(i64, 1), one.files);
    try testing.expectEqual(@as(i64, 0), one.del);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Value = std.json.Value;
    const command_json = "{\"command\":\"sh ./x/run.sh a\"}";
    const command = try std.json.parseFromSliceLeaky(Value, arena, command_json, .{});
    try testing.expectEqualStrings("bash run.sh", try call_name(arena, "bash", command));
    try testing.expectEqualStrings("read", try call_name(arena, "read", null));
}
