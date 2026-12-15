//! Interactive popup overlays for the terminal client (resume picker, slash commands, help).

const std = @import("std");
const client_file = @import("ymir_client");
const event = @import("event.zig");
const wire = client_file.wire;
const time = client_file.time;
const Allocator = std.mem.Allocator;

/// Interactive picker for `/resume` and `-r` / `--resume`.
pub const ResumePicker = struct {
    pub const ENTRIES_MAX: u32 = 2048;
    pub const FILTER_BYTES_MAX: u32 = 128;
    pub const RENAME_BYTES_MAX: u32 = 256;
    pub const FETCH_MARGIN: u32 = 5;

    pub const Mode = enum {
        browse,
        rename,
        confirm_trash,
    };

    pub const RenameRequest = struct {
        id: []const u8,
        title: []const u8,
    };

    pub const Action = union(enum) {
        none,
        close,
        exit,
        new_session,
        open: []const u8,
        rename: RenameRequest,
        trash: []const u8,
        fetch_more,
    };

    pub const Entry = struct {
        id: []const u8,
        title: []const u8,
        last_active: []const u8,
        status: wire.SessionStatus,
        held_outside: bool,
        size_bytes: ?u64,
        events: ?i64,

        pub fn display_title(entry: *const Entry) []const u8 {
            return if (entry.title.len > 0) entry.title else entry.id;
        }
    };

    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    next_cursor: ?[]const u8 = null,
    open: bool = false,
    mode: Mode = .browse,
    selected: u32 = 0,
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u16 = 0,
    rename_bytes: [RENAME_BYTES_MAX]u8 = undefined,
    rename_len: u16 = 0,
    rename_cursor: u16 = 0,

    pub fn init(gpa: Allocator) ResumePicker {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(picker: *ResumePicker) void {
        picker.entries.deinit(picker.arena.child_allocator);
        picker.arena.deinit();
        picker.* = undefined;
    }

    pub fn reset_open(picker: *ResumePicker) void {
        picker.entries.clearRetainingCapacity();
        _ = picker.arena.reset(.retain_capacity);
        picker.next_cursor = null;
        picker.open = true;
        picker.mode = .browse;
        picker.selected = 0;
        picker.filter_len = 0;
        picker.rename_len = 0;
        picker.rename_cursor = 0;
    }

    pub fn close(picker: *ResumePicker) void {
        picker.open = false;
        picker.mode = .browse;
        picker.filter_len = 0;
        picker.rename_len = 0;
        picker.rename_cursor = 0;
    }
    pub fn filter(picker: *const ResumePicker) []const u8 {
        return picker.filter_bytes[0..picker.filter_len];
    }

    pub fn rename_text(picker: *const ResumePicker) []const u8 {
        return picker.rename_bytes[0..picker.rename_len];
    }

    /// Appends top-level, non-zero-turn sessions from a `project/sessions` page.
    /// Returns the number of newly added visible entries.
    pub fn append_page(
        picker: *ResumePicker,
        page: wire.ProjectSessionsResult,
    ) Allocator.Error!u32 {
        const a = picker.arena.allocator();
        const gpa = picker.arena.child_allocator;
        var added: u32 = 0;
        for (page.sessions) |summary| {
            if (picker.entries.items.len >= ENTRIES_MAX) break;
            if (!is_resumable(summary)) continue;
            if (picker.contains_id(summary.id)) continue;
            try picker.entries.append(gpa, .{
                .id = try a.dupe(u8, summary.id),
                .title = try a.dupe(u8, summary.title),
                .last_active = try a.dupe(u8, summary.last_active),
                .status = summary.status,
                .held_outside = summary.held_outside,
                .size_bytes = summary.size_bytes,
                .events = summary.events,
            });
            added += 1;
        }
        picker.next_cursor = if (picker.entries.items.len >= ENTRIES_MAX)
            null
        else if (page.next) |cursor|
            try a.dupe(u8, cursor)
        else
            null;
        picker.clamp_selection();
        return added;
    }

    fn contains_id(picker: *const ResumePicker, id: []const u8) bool {
        for (picker.entries.items) |entry| {
            if (std.mem.eql(u8, entry.id, id)) return true;
        }
        return false;
    }

    /// Top-level sessions with at least 1 event (or unknown event count on an older host).
    pub fn is_resumable(summary: wire.SessionSummary) bool {
        if (summary.parent != null) return false;
        if (summary.events) |count| if (count <= 0) return false;
        return true;
    }

    pub fn visible_count(picker: *const ResumePicker) u32 {
        const needle = picker.filter();
        if (needle.len == 0) return @intCast(picker.entries.items.len);
        var count: u32 = 0;
        for (picker.entries.items) |*entry| {
            if (matches_filter(entry, needle)) count += 1;
        }
        return count;
    }

    pub fn visible_entry(picker: *const ResumePicker, target: u32) ?*const Entry {
        const needle = picker.filter();
        if (needle.len == 0) {
            if (target >= picker.entries.items.len) return null;
            return &picker.entries.items[target];
        }
        var seen: u32 = 0;
        for (picker.entries.items) |*entry| {
            if (!matches_filter(entry, needle)) continue;
            if (seen == target) return entry;
            seen += 1;
        }
        return null;
    }

    pub fn selected_entry(picker: *const ResumePicker) ?*const Entry {
        return picker.visible_entry(picker.selected);
    }

    pub fn clamp_selection(picker: *ResumePicker) void {
        const count = picker.visible_count();
        if (count == 0) {
            picker.selected = 0;
        } else if (picker.selected >= count) {
            picker.selected = count - 1;
        }
    }

    pub fn update_title(
        picker: *ResumePicker,
        id: []const u8,
        new_title: []const u8,
    ) Allocator.Error!void {
        const duped = try picker.arena.allocator().dupe(u8, new_title);
        for (picker.entries.items) |*entry| {
            if (std.mem.eql(u8, entry.id, id)) {
                entry.title = duped;
                return;
            }
        }
    }

    pub fn remove_entry(picker: *ResumePicker, id: []const u8) void {
        for (picker.entries.items, 0..) |entry, idx| {
            if (std.mem.eql(u8, entry.id, id)) {
                _ = picker.entries.orderedRemove(idx);
                picker.clamp_selection();
                return;
            }
        }
    }

    pub fn handle_key(
        picker: *ResumePicker,
        key: event.Key,
        typed: []const u8,
        has_session: bool,
        page_rows: u32,
    ) Action {
        return switch (picker.mode) {
            .browse => picker.handle_browse(key, typed, has_session, page_rows),
            .rename => picker.handle_rename(key, typed),
            .confirm_trash => picker.handle_confirm_trash(key),
        };
    }

    fn handle_browse(
        picker: *ResumePicker,
        key: event.Key,
        typed: []const u8,
        has_session: bool,
        page_rows: u32,
    ) Action {
        const ctrl_only = key.mods.ctrl and !key.mods.alt and !key.mods.super;
        const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        switch (key.code) {
            .escape => {
                picker.close();
                return if (has_session) .close else .exit;
            },
            .up => {
                picker.selected -|= 1;
                return .none;
            },
            .down => return picker.move_down(1),
            .page_up => {
                picker.selected -|= @max(1, page_rows);
                return .none;
            },
            .page_down => return picker.move_down(@max(1, page_rows)),
            .enter => {
                const entry = picker.selected_entry() orelse return .none;
                return .{ .open = entry.id };
            },
            .delete => {
                if (picker.selected_entry() != null) picker.mode = .confirm_trash;
                return .none;
            },
            .backspace => {
                picker.filter_len = pop_utf8(&picker.filter_bytes, picker.filter_len);
                picker.selected = 0;
                picker.clamp_selection();
                return .none;
            },
            .codepoint => {
                if (ctrl_only) {
                    switch (key.codepoint) {
                        'p' => {
                            picker.selected -|= 1;
                            return .none;
                        },
                        'n' => return picker.move_down(1),
                        'r' => {
                            if (picker.selected_entry()) |entry| {
                                picker.start_rename(entry.title);
                            }
                            return .none;
                        },
                        'd' => {
                            if (picker.selected_entry() != null) picker.mode = .confirm_trash;
                            return .none;
                        },
                        else => return .none,
                    }
                }
                if (plain and typed.len > 0) {
                    if (!has_session and picker.filter_len == 0 and
                        key.codepoint == 'n' and !key.mods.shift)
                    {
                        return .new_session;
                    }
                    picker.filter_len = append_bytes(
                        &picker.filter_bytes,
                        picker.filter_len,
                        typed,
                    );
                    picker.selected = 0;
                    picker.clamp_selection();
                }
                return .none;
            },
            else => return .none,
        }
    }

    fn move_down(picker: *ResumePicker, delta: u32) Action {
        const count = picker.visible_count();
        if (count == 0) return .none;
        picker.selected = @min(picker.selected +| delta, count - 1);
        if (picker.next_cursor != null and picker.selected + FETCH_MARGIN >= count) {
            return .fetch_more;
        }
        return .none;
    }

    fn start_rename(picker: *ResumePicker, current: []const u8) void {
        const len: u16 = @intCast(@min(current.len, picker.rename_bytes.len));
        @memcpy(picker.rename_bytes[0..len], current[0..len]);
        picker.rename_len = len;
        // Prefilled rename input places the cursor at the end, not byte 0.
        picker.rename_cursor = len;
        picker.mode = .rename;
    }

    fn handle_rename(picker: *ResumePicker, key: event.Key, typed: []const u8) Action {
        const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        switch (key.code) {
            .escape => {
                picker.mode = .browse;
                return .none;
            },
            .enter => {
                picker.mode = .browse;
                const entry = picker.selected_entry() orelse return .none;
                const title = std.mem.trim(u8, picker.rename_text(), " \t\r\n");
                return .{ .rename = .{ .id = entry.id, .title = title } };
            },
            .left => {
                picker.rename_cursor = prev_utf8(&picker.rename_bytes, picker.rename_cursor);
                return .none;
            },
            .right => {
                picker.rename_cursor = next_utf8(
                    &picker.rename_bytes,
                    picker.rename_len,
                    picker.rename_cursor,
                );
                return .none;
            },
            .home => {
                picker.rename_cursor = 0;
                return .none;
            },
            .end => {
                picker.rename_cursor = picker.rename_len;
                return .none;
            },
            .backspace => {
                if (picker.rename_cursor > 0) {
                    const prev = prev_utf8(&picker.rename_bytes, picker.rename_cursor);
                    const removed = picker.rename_cursor - prev;
                    const tail = picker.rename_len - picker.rename_cursor;
                    @memmove(
                        picker.rename_bytes[prev..][0..tail],
                        picker.rename_bytes[picker.rename_cursor..][0..tail],
                    );
                    picker.rename_len -= removed;
                    picker.rename_cursor = prev;
                }
                return .none;
            },
            .delete => {
                if (picker.rename_cursor < picker.rename_len) {
                    const next = next_utf8(
                        &picker.rename_bytes,
                        picker.rename_len,
                        picker.rename_cursor,
                    );
                    const removed = next - picker.rename_cursor;
                    const tail = picker.rename_len - next;
                    @memmove(
                        picker.rename_bytes[picker.rename_cursor..][0..tail],
                        picker.rename_bytes[next..][0..tail],
                    );
                    picker.rename_len -= removed;
                }
                return .none;
            },
            .codepoint => {
                const fits = typed.len <= picker.rename_bytes.len - picker.rename_len;
                if (plain and typed.len > 0 and fits) {
                    const size: u16 = @intCast(typed.len);
                    const tail = picker.rename_len - picker.rename_cursor;
                    @memmove(
                        picker.rename_bytes[picker.rename_cursor + size ..][0..tail],
                        picker.rename_bytes[picker.rename_cursor..][0..tail],
                    );
                    @memcpy(picker.rename_bytes[picker.rename_cursor..][0..size], typed);
                    picker.rename_len += size;
                    picker.rename_cursor += size;
                }
                return .none;
            },
            else => return .none,
        }
    }
    fn handle_confirm_trash(picker: *ResumePicker, key: event.Key) Action {
        const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        switch (key.code) {
            .escape => {
                picker.mode = .browse;
                return .none;
            },
            .codepoint => {
                if (!plain) return .none;
                switch (key.codepoint) {
                    'y', 'Y' => {
                        picker.mode = .browse;
                        const entry = picker.selected_entry() orelse return .none;
                        return .{ .trash = entry.id };
                    },
                    'n', 'N' => {
                        picker.mode = .browse;
                        return .none;
                    },
                    else => return .none,
                }
            },
            else => return .none,
        }
    }
};

fn append_bytes(buffer: []u8, len: u16, bytes: []const u8) u16 {
    if (bytes.len > buffer.len - len) return len;
    @memcpy(buffer[len..][0..bytes.len], bytes);
    return len + @as(u16, @intCast(bytes.len));
}

fn pop_utf8(buffer: []const u8, len: u16) u16 {
    return prev_utf8(buffer, len);
}

fn prev_utf8(buffer: []const u8, cursor: u16) u16 {
    if (cursor == 0) return 0;
    var at = cursor - 1;
    for (0..3) |_| {
        if (at == 0 or buffer[at] & 0xc0 != 0x80) break;
        at -= 1;
    }
    return at;
}

fn next_utf8(buffer: []const u8, len: u16, cursor: u16) u16 {
    if (cursor >= len) return len;
    var at = cursor + 1;
    for (0..3) |_| {
        if (at >= len or buffer[at] & 0xc0 != 0x80) break;
        at += 1;
    }
    return at;
}

/// Case-insensitive substring match over title and id.
pub fn matches_filter(entry: *const ResumePicker.Entry, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return contains_ascii_ci(entry.title, needle) or contains_ascii_ci(entry.id, needle);
}

fn contains_ascii_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Relative age formatted from an RFC 3339 timestamp: `now`, `4m`, `2h`, `3d`, or `YYYY-MM-DD`
/// when older than 30 days.
pub fn format_age(last_active: []const u8, now_s: i64, buffer: *[16]u8) []const u8 {
    const epoch = time.epoch_seconds(last_active) orelse return "-";
    const diff = now_s - epoch;
    if (diff < 60) return "now";
    if (diff < 3600) {
        return std.mem.print(buffer, "{d}m", .{@divTrunc(diff, 60)}) catch "-";
    }
    if (diff < 86400) {
        return std.mem.print(buffer, "{d}h", .{@divTrunc(diff, 3600)}) catch "-";
    }
    if (diff <= 30 * 86400) {
        return std.mem.print(buffer, "{d}d", .{@divTrunc(diff, 86400)}) catch "-";
    }
    if (last_active.len >= 10) return last_active[0..10];
    return "-";
}

/// Compact human size from `size_bytes`, falling back to `events` count if size is absent.
pub fn format_size(size_bytes: ?u64, events: ?i64, buffer: *[16]u8) []const u8 {
    if (size_bytes) |bytes| {
        if (bytes < 1024) {
            return std.mem.print(buffer, "{d} B", .{bytes}) catch "-";
        }
        if (bytes < 1024 * 1024) {
            const kb = @max(@as(u64, 1), (bytes + 512) / 1024);
            return std.mem.print(buffer, "{d} KB", .{kb}) catch "-";
        }
        if (bytes < 1024 * 1024 * 1024) {
            const tenths = (bytes * 10 + 512 * 1024) / (1024 * 1024);
            return std.mem.print(buffer, "{d}.{d} MB", .{ tenths / 10, tenths % 10 }) catch "-";
        }
        const tenths: u128 = (@as(u128, bytes) * 10 + 512 * 1024 * 1024) / (1024 * 1024 * 1024);
        return std.mem.print(buffer, "{d}.{d} GB", .{ tenths / 10, tenths % 10 }) catch "-";
    }
    if (events) |count| {
        return std.mem.print(buffer, "{d} ev", .{@max(@as(i64, 0), count)}) catch "-";
    }
    return "-";
}

const testing = std.testing;

test "tui session: format_age covers now, minutes, hours, days, and ISO date" {
    var buf: [16]u8 = undefined;
    const base = time.epoch_seconds("2026-06-15T12:00:00.000Z").?;
    try testing.expectEqualStrings("now", format_age("2026-06-15T11:59:30.000Z", base, &buf));
    try testing.expectEqualStrings("now", format_age("2026-06-15T12:05:00.000Z", base, &buf));
    try testing.expectEqualStrings("4m", format_age("2026-06-15T11:56:00.000Z", base, &buf));
    try testing.expectEqualStrings("2h", format_age("2026-06-15T10:00:00.000Z", base, &buf));
    try testing.expectEqualStrings("3d", format_age("2026-06-12T12:00:00.000Z", base, &buf));
    try testing.expectEqualStrings(
        "2026-05-01",
        format_age("2026-05-01T08:30:00.000Z", base, &buf),
    );
    try testing.expectEqualStrings("-", format_age("", base, &buf));
}

test "tui session: format_size formats bytes, KB, MB, GB, and event fallback" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("512 B", format_size(512, 3, &buf));
    try testing.expectEqualStrings("12 KB", format_size(12 * 1024, 3, &buf));
    try testing.expectEqualStrings("48 KB", format_size(49152, 3, &buf));
    try testing.expectEqualStrings("1.5 MB", format_size(1572864, 3, &buf));
    try testing.expectEqualStrings("2.0 GB", format_size(2 * 1024 * 1024 * 1024, 3, &buf));
    try testing.expectEqualStrings("12 ev", format_size(null, 12, &buf));
    try testing.expectEqualStrings("-", format_size(null, null, &buf));
}

test "tui session: resume picker hides 0-turn and child sessions, filters, renames, and trashes" {
    var picker = ResumePicker.init(testing.allocator);
    defer picker.deinit();
    picker.reset_open();

    const added = try picker.append_page(.{
        .sessions = &.{
            .{ .id = "s_zero", .title = "Empty", .status = .idle, .events = 0 },
            .{
                .id = "s_child",
                .title = "Child",
                .parent = .{ .session = "s_1", .item = "" },
                .status = .idle,
                .events = 5,
            },
            .{
                .id = "s_1",
                .title = "Fix auth",
                .status = .running,
                .size_bytes = 49152,
                .events = 12,
            },
            .{
                .id = "s_2",
                .title = "Refactor DB",
                .status = .idle,
                .held_outside = true,
                .size_bytes = 1572864,
                .events = 8,
            },
            .{ .id = "s_legacy", .title = "Older host", .status = .idle, .events = null },
        },
        .next = "1000:s_legacy",
    });
    try testing.expectEqual(@as(u32, 3), added);
    try testing.expectEqual(@as(u32, 3), picker.visible_count());
    try testing.expectEqualStrings("s_1", picker.selected_entry().?.id);

    // Filter by case-insensitive title substring.
    _ = picker.handle_key(.{ .code = .codepoint, .codepoint = 'd' }, "d", true, 10);
    _ = picker.handle_key(.{ .code = .codepoint, .codepoint = 'b' }, "b", true, 10);
    try testing.expectEqual(@as(u32, 1), picker.visible_count());
    try testing.expectEqualStrings("s_2", picker.selected_entry().?.id);

    // Backspace clears filter.
    _ = picker.handle_key(.{ .code = .backspace }, "", true, 10);
    _ = picker.handle_key(.{ .code = .backspace }, "", true, 10);
    try testing.expectEqual(@as(u32, 3), picker.visible_count());

    // Ctrl+R enters rename mode and Enter emits rename action.
    const ctrl_r: event.Key = .{ .code = .codepoint, .codepoint = 'r', .mods = .{ .ctrl = true } };
    _ = picker.handle_key(ctrl_r, "", true, 10);
    try testing.expectEqual(ResumePicker.Mode.rename, picker.mode);
    _ = picker.handle_key(.{ .code = .codepoint, .codepoint = '!' }, "!", true, 10);
    const rename_action = picker.handle_key(.{ .code = .enter }, "", true, 10);
    try testing.expectEqualStrings("s_1", rename_action.rename.id);
    try testing.expectEqualStrings("Fix auth!", rename_action.rename.title);
    try picker.update_title("s_1", "Fix auth!");
    try testing.expectEqualStrings("Fix auth!", picker.selected_entry().?.title);

    // Ctrl+D enters confirm_trash and 'y' emits trash action.
    const ctrl_d: event.Key = .{ .code = .codepoint, .codepoint = 'd', .mods = .{ .ctrl = true } };
    _ = picker.handle_key(ctrl_d, "", true, 10);
    try testing.expectEqual(ResumePicker.Mode.confirm_trash, picker.mode);
    const key_y: event.Key = .{ .code = .codepoint, .codepoint = 'y' };
    const trash_action = picker.handle_key(key_y, "y", true, 10);
    try testing.expectEqualStrings("s_1", trash_action.trash);
    picker.remove_entry("s_1");
    try testing.expectEqual(@as(u32, 2), picker.visible_count());
    try testing.expectEqualStrings("s_2", picker.selected_entry().?.id);

    // Esc without an open session returns .exit; with a session returns .close.
    const exit_action = picker.handle_key(.{ .code = .escape }, "", false, 10);
    try testing.expectEqual(ResumePicker.Action.exit, exit_action);
}

/// The built-in slash commands, in the order the popup lists them.
pub const Command = enum {
    help,
    resume_session,
    new,
    fork,
    clone,
    settings,
    compact,
    name,
    session,
    mode,
    thinking,
    theme,
    @"export",
    copy,
    undo,
    login,
    logout,
    hotkeys,
    quit,
    /// What a command takes after its name.
    pub const Argument = enum { none, required, optional };

    pub const Info = struct {
        name: []const u8,
        description: []const u8,
        /// The wire method the command needs; the popup leaves the command out without it.
        method: ?wire.Method = null,
        argument: Argument = .none,
    };

    const INFOS: std.EnumArray(Command, Info) = .init(.{
        .help = .{ .name = "/help", .description = "Show key bindings and commands" },
        .resume_session = .{
            .name = "/resume",
            .description = "Browse and resume a previous session",
            .method = .@"project/sessions",
        },
        .new = .{
            .name = "/new",
            .description = "Start a new session",
            .method = .@"session/create",
        },
        .fork = .{
            .name = "/fork",
            .description = "Fork session from an earlier user message",
            .method = .@"session/fork",
        },
        .clone = .{
            .name = "/clone",
            .description = "Clone the full session",
            .method = .@"session/fork",
        },
        .settings = .{
            .name = "/settings",
            .description = "Change model, effort, and access mode",
            .method = .@"model/list",
        },
        .compact = .{
            .name = "/compact",
            .description = "Compact conversation context [instructions]",
            .method = .@"context/compact",
            .argument = .optional,
        },
        .name = .{
            .name = "/name",
            .description = "Rename the session: /name <title>",
            .method = .@"session/update",
            .argument = .required,
        },
        .session = .{
            .name = "/session",
            .description = "Show the session id and totals",
            .method = .@"session/stats",
        },
        .mode = .{
            .name = "/mode",
            .description = "Set the access mode: /mode <mode>",
            .method = .@"settings/write",
            .argument = .optional,
        },
        .thinking = .{
            .name = "/thinking",
            .description = "Set thinking effort: /thinking <level>",
            .method = .@"settings/write",
            .argument = .optional,
        },
        .theme = .{
            .name = "/theme",
            .description = "Switch TUI theme: /theme [targino|terminal]",
            .argument = .optional,
        },
        .@"export" = .{
            .name = "/export",
            .description = "Write the session to a file",
            .method = .@"session/export",
        },
        .copy = .{ .name = "/copy", .description = "Copy the last reply to the clipboard" },
        .undo = .{
            .name = "/undo",
            .description = "Undo the file changes of the last turn",
            .method = .@"files/undo",
        },
        .login = .{
            .name = "/login",
            .description = "Sign in to the provider of the model",
            .method = .@"x-ymir/providers/signin",
        },
        .logout = .{
            .name = "/logout",
            .description = "Sign out of the provider of the model",
            .method = .@"x-ymir/providers/signin",
        },
        .hotkeys = .{ .name = "/hotkeys", .description = "Show the key bindings" },
        .quit = .{ .name = "/quit", .description = "Exit ymir" },
    });

    const BY_NAME: std.StaticStringMap(Command) = .initComptime(pairs: {
        const values = std.enums.values(Command);
        var list: [values.len + 1]struct { []const u8, Command } = undefined;
        for (values, list[0..values.len]) |command, *pair| {
            pair.* = .{ INFOS.get(command).name, command };
        }
        list[values.len] = .{ "/effort", .thinking };
        break :pairs list;
    });

    pub fn info(command: Command) Info {
        return INFOS.get(command);
    }

    /// The command of a typed name such as `/name`; null for any other text.
    pub fn parse(name: []const u8) ?Command {
        return BY_NAME.get(name);
    }
};

/// Inline fuzzy-filtered slash command popup hydrated from `commands/list` plus working built-ins.
pub const CommandPopup = struct {
    pub const ENTRIES_MAX: u32 = 512;
    pub const VISIBLE_ROWS_MAX: u16 = 8;
    pub const QUERY_BYTES_MAX: u32 = 128;

    pub const Source = enum(u8) {
        builtin,
        server,
        skill,
        /// A value after a command name, such as `/mode ask`.
        argument,
        /// A path of `x-ymir/files/find`, after `@`.
        file,
        /// A definition of `x-ymir/symbols/find`, after `@path:`.
        symbol,
    };

    /// What the popup lists: the commands, the values of `/mode`, `/thinking`, or `/theme`,
    /// or the paths and definitions that the host finds for an `@` mention.
    pub const Listing = enum(u8) {
        commands,
        mode_values,
        thinking_values,
        theme_values,
        files,
        symbols,
    };

    /// A find call the mention in the editor needs.
    pub const Find = struct {
        listing: Listing,
        /// Before the `:` of `@path:sym`; empty for a files find.
        path: []const u8,
        query: []const u8,
    };

    const MODE_VALUES = client_file.status.SETTINGS[client_file.status.MODE_SETTING].values;
    const MODE_ENTRIES: [MODE_VALUES.len]Entry = entries: {
        var list: [MODE_VALUES.len]Entry = undefined;
        for (MODE_VALUES, &list) |value, *entry| entry.* = .{
            .name = "/mode " ++ value,
            .description = "",
            .source = .argument,
            .command = .mode,
        };
        break :entries list;
    };
    const THINKING_VALUES = client_file.status.SETTINGS[client_file.status.THINKING_SETTING].values;
    const THINKING_ENTRIES: [THINKING_VALUES.len]Entry = entries: {
        var list: [THINKING_VALUES.len]Entry = undefined;
        for (THINKING_VALUES, &list) |value, *entry| entry.* = .{
            .name = "/thinking " ++ value,
            .description = "",
            .source = .argument,
            .command = .thinking,
        };
        break :entries list;
    };
    const THEME_ENTRIES = [_]Entry{
        .{
            .name = "/theme targino",
            .description = "Targino dark palette (default)",
            .source = .argument,
            .command = .theme,
        },
        .{
            .name = "/theme terminal",
            .description = "Inherited ANSI-16 palette",
            .source = .argument,
            .command = .theme,
        },
    };

    pub const Entry = struct {
        name: []const u8,
        description: []const u8,
        source: Source,
        /// The built-in command of a `.builtin` entry.
        command: ?Command = null,
        skill_name: []const u8 = "",
        skill_on: bool = false,
    };

    pub const Match = struct {
        index: u32,
        score: i32,
    };

    const COMMANDS_COUNT = std.enums.values(Command).len;

    arena: std.heap.ArenaAllocator,
    /// The built-ins whose wire method the host serves, in the order of `Command`.
    builtins: [COMMANDS_COUNT]Entry = undefined,
    builtin_count: u8 = 0,
    thinking_entries: [THINKING_VALUES.len]Entry = THINKING_ENTRIES,
    thinking_count: u8 = THINKING_VALUES.len,
    remote: std.ArrayList(Entry) = .empty,
    /// The paths or definitions the last find reply gave; their text is in `found_arena`.
    found_arena: std.heap.ArenaAllocator,
    found: std.ArrayList(Entry) = .empty,
    matches: std.ArrayList(Match) = .empty,
    open: bool = false,
    listing: Listing = .commands,
    /// Where the `@` of the mention starts in the editor text.
    mention_start: u32 = 0,
    /// The mention the last find call asked for; its listing is `asked_listing`.
    asked_bytes: [QUERY_BYTES_MAX]u8 = undefined,
    asked_len: u16 = 0,
    asked_listing: Listing = .commands,
    dismissed: bool = false,
    selected: u32 = 0,
    scroll: u32 = 0,
    query_bytes: [QUERY_BYTES_MAX]u8 = undefined,
    query_len: u16 = 0,

    pub fn init(gpa: Allocator) CommandPopup {
        var popup: CommandPopup = .{ .arena = .init(gpa), .found_arena = .init(gpa) };
        popup.set_served(.full);
        return popup;
    }

    /// Lists the built-ins that need no method or a method in `served`.
    pub fn set_served(popup: *CommandPopup, served: std.EnumSet(wire.Method)) void {
        popup.builtin_count = 0;
        for (std.enums.values(Command)) |command| {
            const info = command.info();
            if (info.method) |method| {
                if (!served.contains(method)) continue;
            }
            popup.builtins[popup.builtin_count] = .{
                .name = info.name,
                .description = info.description,
                .source = .builtin,
                .command = command,
            };
            popup.builtin_count += 1;
        }
        popup.matches.clearRetainingCapacity();
        popup.selected = 0;
        popup.scroll = 0;
    }

    /// Limits `/thinking ` completions to the thinking levels supported by the active model.
    pub fn set_thinking_options(
        popup: *CommandPopup,
        options: client_file.status.ThinkingSet,
    ) void {
        var count: u8 = 0;
        var iter = options.iterator();
        while (iter.next()) |level| {
            const idx = @backingInt(level);
            if (idx < THINKING_ENTRIES.len) {
                popup.thinking_entries[count] = THINKING_ENTRIES[idx];
                count += 1;
            }
        }
        if (count == 0) {
            popup.thinking_entries = THINKING_ENTRIES;
            popup.thinking_count = THINKING_VALUES.len;
        } else {
            popup.thinking_count = count;
        }
    }

    pub fn deinit(popup: *CommandPopup) void {
        const gpa = popup.arena.child_allocator;
        popup.matches.deinit(gpa);
        popup.remote.deinit(gpa);
        popup.found.deinit(gpa);
        popup.found_arena.deinit();
        popup.arena.deinit();
        popup.* = undefined;
    }

    pub fn clear_remote(popup: *CommandPopup) void {
        popup.remote.clearRetainingCapacity();
        popup.matches.clearRetainingCapacity();
        _ = popup.arena.reset(.retain_capacity);
        popup.open = false;
        popup.dismissed = false;
        popup.selected = 0;
        popup.scroll = 0;
        popup.query_len = 0;
        popup.found.clearRetainingCapacity();
        _ = popup.found_arena.reset(.retain_capacity);
        popup.asked_len = 0;
        popup.asked_listing = .commands;
    }

    pub fn total_count(popup: *const CommandPopup) u32 {
        return switch (popup.listing) {
            .commands => @intCast(popup.builtin_count + popup.remote.items.len),
            .mode_values => MODE_ENTRIES.len,
            .thinking_values => popup.thinking_count,
            .theme_values => THEME_ENTRIES.len,
            .files, .symbols => @intCast(popup.found.items.len),
        };
    }

    pub fn entry_at(popup: *const CommandPopup, index: u32) *const Entry {
        switch (popup.listing) {
            .commands => {},
            .mode_values => return &MODE_ENTRIES[index],
            .thinking_values => return &popup.thinking_entries[index],
            .theme_values => return &THEME_ENTRIES[index],
            .files, .symbols => return &popup.found.items[index],
        }
        if (index < popup.builtin_count) return &popup.builtins[index];
        return &popup.remote.items[index - popup.builtin_count];
    }
    /// True when an `@` mention query does not start with `-` (guarding against CLI flags
    /// like `@-foo` or `@path:-f` being misparsed by underlying search/filter paths).
    pub fn is_safe_mention_query(query_text: []const u8) bool {
        if (query_text.len == 0) return true;
        if (query_text[0] == '-') return false;
        if (std.mem.findScalar(u8, query_text, ':')) |colon| {
            const sym = query_text[colon + 1 ..];
            if (sym.len > 0 and sym[0] == '-') return false;
        }
        return true;
    }

    /// The find call the mention in the editor needs: none when the last call asked for it.
    pub fn find_wanted(popup: *const CommandPopup) ?Find {
        if (!popup.open) return null;
        switch (popup.listing) {
            .commands, .mode_values, .thinking_values, .theme_values => return null,
            .files, .symbols => {},
        }
        const mention = popup.query();
        if (!is_safe_mention_query(mention)) return null;
        const asked = popup.asked_bytes[0..popup.asked_len];
        if (popup.asked_listing == popup.listing and std.mem.eql(u8, asked, mention)) return null;
        if (popup.listing == .files) return .{ .listing = .files, .path = "", .query = mention };
        // A query cut at `QUERY_BYTES_MAX` may lose its `:`.
        const colon = std.mem.findScalar(u8, mention, ':') orelse return null;
        return .{ .listing = .symbols, .path = mention[0..colon], .query = mention[colon + 1 ..] };
    }
    /// The find call for the mention in the editor went.
    pub fn mark_asked(popup: *CommandPopup) void {
        @memcpy(popup.asked_bytes[0..popup.query_len], popup.query());
        popup.asked_len = popup.query_len;
        popup.asked_listing = popup.listing;
    }

    /// The paths of a files find reply, best first.
    pub fn set_found_files(
        popup: *CommandPopup,
        result: wire.FilesFindResult,
    ) Allocator.Error!void {
        const gpa = popup.arena.child_allocator;
        popup.found.clearRetainingCapacity();
        _ = popup.found_arena.reset(.retain_capacity);
        const a = popup.found_arena.allocator();
        for (result.paths[0..@min(result.paths.len, ENTRIES_MAX)]) |path| {
            try popup.found.append(gpa, .{
                .name = try a.dupe(u8, path),
                .description = "",
                .source = .file,
            });
        }
        if (popup.open) try popup.rebuild_matches(popup.query());
    }

    /// The definitions of a symbols find reply, best first, each as `path:name`.
    pub fn set_found_symbols(
        popup: *CommandPopup,
        result: wire.SymbolsFindResult,
    ) Allocator.Error!void {
        const gpa = popup.arena.child_allocator;
        popup.found.clearRetainingCapacity();
        _ = popup.found_arena.reset(.retain_capacity);
        const a = popup.found_arena.allocator();
        for (result.symbols[0..@min(result.symbols.len, ENTRIES_MAX)]) |symbol| {
            try popup.found.append(gpa, .{
                .name = try a.print("{s}:{s}", .{ symbol.path, symbol.name }),
                .description = "",
                .source = .symbol,
            });
        }
        if (popup.open) try popup.rebuild_matches(popup.query());
    }

    /// A built-in name, listed or not, or a listed server command or skill.
    fn contains_name(popup: *const CommandPopup, name: []const u8) bool {
        for (std.enums.values(Command)) |command| {
            if (std.ascii.eqlIgnoreCase(command.info().name, name)) return true;
        }
        for (popup.remote.items) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return true;
        }
        return false;
    }

    pub fn set_remote(popup: *CommandPopup, listed: wire.CommandsListResult) Allocator.Error!void {
        popup.remote.clearRetainingCapacity();
        _ = popup.arena.reset(.retain_capacity);
        const a = popup.arena.allocator();
        const gpa = popup.arena.child_allocator;

        for (listed.commands) |cmd| {
            if (popup.total_count() >= ENTRIES_MAX) break;
            const raw = std.mem.trimStart(u8, std.mem.trim(u8, cmd.name, " \t"), "/");
            if (raw.len == 0) continue;
            const name = try std.fmt.allocPrint(a, "/{s}", .{raw});
            if (popup.contains_name(name)) continue;
            try popup.remote.append(gpa, .{
                .name = name,
                .description = try a.dupe(u8, cmd.description),
                .source = .server,
            });
        }
        for (listed.skills) |sk| {
            if (popup.total_count() >= ENTRIES_MAX) break;
            const raw = std.mem.trim(u8, sk.name, " \t");
            if (raw.len == 0) continue;
            const name = try std.fmt.allocPrint(a, "/skill:{s}", .{raw});
            if (popup.contains_name(name)) continue;
            try popup.remote.append(gpa, .{
                .name = name,
                .description = try a.dupe(u8, sk.description),
                .source = .skill,
                .skill_name = try a.dupe(u8, raw),
                .skill_on = sk.on,
            });
        }
        if (popup.open) try popup.rebuild_matches(popup.query());
    }

    pub fn skill_on(popup: *const CommandPopup, name: []const u8) ?bool {
        for (popup.remote.items) |entry| {
            if (entry.source == .skill and std.mem.eql(u8, entry.skill_name, name)) {
                return entry.skill_on;
            }
        }
        return null;
    }

    pub fn set_skill_on(popup: *CommandPopup, name: []const u8, on: bool) void {
        for (popup.remote.items) |*entry| {
            if (entry.source == .skill and std.mem.eql(u8, entry.skill_name, name)) {
                entry.skill_on = on;
                return;
            }
        }
    }

    pub fn query(popup: *const CommandPopup) []const u8 {
        return popup.query_bytes[0..popup.query_len];
    }

    /// What the popup lists for `editor_text`: a command name, `/mode ` and a word, or the
    /// `@` mention that ends the text. The third value is where the listed word starts.
    fn listing_of(editor_text: []const u8) ?struct { Listing, []const u8, u32 } {
        if (editor_text.len == 0) return null;
        if (editor_text[0] != '/') {
            const start: u32 = if (std.mem.findLastAny(u8, editor_text, " \t\r\n")) |space|
                @intCast(space + 1)
            else
                0;
            const word = editor_text[start..];
            if (word.len == 0 or word[0] != '@') return null;
            const mention = word[1..];
            if (!is_safe_mention_query(mention)) return null;
            const listing: Listing = if (std.mem.findScalar(u8, word, ':') != null)
                .symbols
            else
                .files;
            return .{ listing, mention, start };
        }
        const end = std.mem.findAny(u8, editor_text, " \t\r\n") orelse
            return .{ .commands, editor_text[1..], 0 };
        const cmd = Command.parse(editor_text[0..end]) orelse return null;
        if (editor_text[end] != ' ') return null;
        const word = editor_text[end + 1 ..];
        if (std.mem.findAny(u8, word, " \t\r\n") != null) return null;
        return switch (cmd) {
            .mode => .{ .mode_values, word, @intCast(end + 1) },
            .thinking => .{ .thinking_values, word, @intCast(end + 1) },
            .theme => .{ .theme_values, word, @intCast(end + 1) },
            else => null,
        };
    }

    pub fn sync_editor(popup: *CommandPopup, editor_text: []const u8) Allocator.Error!void {
        const listing, const q, const start = listing_of(editor_text) orelse {
            popup.open = false;
            popup.dismissed = false;
            popup.query_len = 0;
            popup.selected = 0;
            popup.scroll = 0;
            return;
        };
        if (popup.dismissed) {
            popup.open = false;
            return;
        }
        const capped_len: u16 = @intCast(@min(q.len, popup.query_bytes.len));
        const capped = q[0..capped_len];
        const changed = !popup.open or listing != popup.listing or
            !std.mem.eql(u8, capped, popup.query());
        popup.open = true;
        popup.listing = listing;
        popup.mention_start = start;
        if (changed) {
            @memcpy(popup.query_bytes[0..capped_len], capped);
            popup.query_len = capped_len;
            try popup.rebuild_matches(popup.query());
        }
    }

    pub fn close(popup: *CommandPopup) void {
        popup.open = false;
        popup.dismissed = false;
    }

    pub fn dismiss(popup: *CommandPopup) void {
        popup.open = false;
        popup.dismissed = true;
    }

    fn rebuild_matches(popup: *CommandPopup, q: []const u8) Allocator.Error!void {
        const gpa = popup.arena.child_allocator;
        popup.matches.clearRetainingCapacity();
        const total = popup.total_count();
        for (0..total) |idx| {
            const entry = popup.entry_at(@intCast(idx));
            if (fuzzy_score(entry, q)) |score| {
                try popup.matches.append(gpa, .{
                    .index = @intCast(idx),
                    .score = score,
                });
            }
        }
        std.mem.sort(Match, popup.matches.items, {}, struct {
            fn less_than(_: void, a: Match, b: Match) bool {
                if (a.score != b.score) return a.score > b.score;
                return a.index < b.index;
            }
        }.less_than);
        popup.selected = 0;
        popup.scroll = 0;
    }

    pub fn match_count(popup: *const CommandPopup) u32 {
        return @intCast(popup.matches.items.len);
    }

    pub fn matched_entry(popup: *const CommandPopup, match_idx: u32) ?*const Entry {
        if (match_idx >= popup.matches.items.len) return null;
        return popup.entry_at(popup.matches.items[match_idx].index);
    }

    pub fn selected_entry(popup: *const CommandPopup) ?*const Entry {
        return popup.matched_entry(popup.selected);
    }

    pub fn move_up(popup: *CommandPopup) void {
        popup.selected -|= 1;
        popup.adjust_scroll(VISIBLE_ROWS_MAX);
    }

    pub fn move_down(popup: *CommandPopup) void {
        const count = popup.match_count();
        if (count == 0) return;
        popup.selected = @min(popup.selected + 1, count - 1);
        popup.adjust_scroll(VISIBLE_ROWS_MAX);
    }

    pub fn adjust_scroll(popup: *CommandPopup, visible_rows: u16) void {
        const count = popup.match_count();
        if (count == 0 or visible_rows == 0) {
            popup.selected = 0;
            popup.scroll = 0;
            return;
        }
        if (popup.selected >= count) popup.selected = count - 1;
        if (popup.selected < popup.scroll) {
            popup.scroll = popup.selected;
        } else if (popup.selected >= popup.scroll + visible_rows) {
            popup.scroll = popup.selected - visible_rows + 1;
        }
        const max_scroll = count -| visible_rows;
        if (popup.scroll > max_scroll) popup.scroll = max_scroll;
    }

    /// ASCII case-insensitive fuzzy ranker over command name (preferred) and description.
    pub fn fuzzy_score(entry: *const Entry, q: []const u8) ?i32 {
        if (q.len == 0) return 0;
        switch (entry.source) {
            .builtin, .server, .skill => {},
            // A value matches by its start: `/mode a` lists `ask` and `auto`.
            .argument => {
                const value = entry.name[std.mem.findScalar(u8, entry.name, ' ').? + 1 ..];
                return if (starts_with_ascii_ci(value, q)) 0 else null;
            },
            // The host found and ranked them for this query.
            .file, .symbol => return 0,
        }
        const candidate = if (entry.name.len > 0 and entry.name[0] == '/')
            entry.name[1..]
        else
            entry.name;
        const len_penalty: i32 = @intCast(@min(candidate.len, 256));
        if (std.ascii.eqlIgnoreCase(candidate, q)) return 10_000;
        if (starts_with_ascii_ci(candidate, q)) return 5_000 - len_penalty;
        if (find_ascii_ci(candidate, q)) |pos| {
            return 3_000 - @as(i32, @intCast(@min(pos, 200))) * 10 - len_penalty;
        }
        if (subsequence_score(candidate, q)) |sub| return sub;
        if (find_ascii_ci(entry.description, q)) |pos| {
            return 500 - @as(i32, @intCast(@min(pos, 400)));
        }
        return null;
    }
};

fn starts_with_ascii_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn find_ascii_ci(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return start;
    }
    return null;
}

fn is_word_separator(ch: u8) bool {
    return ch == '-' or ch == '_' or ch == ':' or ch == '/';
}

fn subsequence_score(candidate: []const u8, query: []const u8) ?i32 {
    var score: i32 = 1_000 - @as(i32, @intCast(@min(candidate.len, 256)));
    var q_idx: usize = 0;
    var prev_match: ?usize = null;
    for (candidate, 0..) |ch, c_idx| {
        if (q_idx >= query.len) break;
        if (std.ascii.toLower(ch) == std.ascii.toLower(query[q_idx])) {
            if (c_idx == 0) score += 25;
            if (c_idx > 0 and is_word_separator(candidate[c_idx - 1])) score += 20;
            if (prev_match) |prev| {
                if (c_idx == prev + 1) {
                    score += 15;
                } else {
                    score -= @as(i32, @intCast(@min(c_idx - prev - 1, 50))) * 2;
                }
            }
            prev_match = c_idx;
            q_idx += 1;
        }
    }
    if (q_idx != query.len) return null;
    return score;
}

/// Scrollable keymap overlay opened via `/help` or `?` on an empty prompt.
pub const HelpOverlay = struct {
    pub const Group = enum(u8) {
        editor,
        navigation,
        overlays,
        session,

        pub fn title(group: Group) []const u8 {
            return switch (group) {
                .editor => "Editor",
                .navigation => "Navigation",
                .overlays => "Overlays",
                .session => "Session",
            };
        }
    };

    pub const Binding = struct {
        group: Group,
        keys: []const u8,
        description: []const u8,
    };

    pub const Action = enum(u8) {
        none,
        close,
    };

    pub const BINDINGS = [_]Binding{
        .{
            .group = .editor,
            .keys = "Enter",
            .description = "Send prompt or command; while busy, steer the turn",
        },
        .{
            .group = .editor,
            .keys = "Shift+Enter / Alt+Enter",
            .description = "Newline (Alt+Enter while busy: queue a follow-up)",
        },
        .{ .group = .editor, .keys = "Alt+Up", .description = "Edit the last queued prompt" },
        .{ .group = .editor, .keys = "Left / Right", .description = "Move cursor" },
        .{
            .group = .editor,
            .keys = "Ctrl+Left / Ctrl+Right",
            .description = "Move by word (also Alt+B / Alt+F)",
        },
        .{
            .group = .editor,
            .keys = "Home / End",
            .description = "Move to line start / end (also Ctrl+A / Ctrl+E)",
        },
        .{ .group = .editor, .keys = "Backspace / Delete", .description = "Erase character" },
        .{
            .group = .editor,
            .keys = "Ctrl+W / Alt+Backspace",
            .description = "Erase word before cursor (Alt+D: after)",
        },
        .{
            .group = .editor,
            .keys = "Ctrl+U / Ctrl+K",
            .description = "Erase to line start / end",
        },
        .{
            .group = .editor,
            .keys = "Ctrl+Y / Alt+Y",
            .description = "Paste erased text / older one",
        },
        .{ .group = .editor, .keys = "Ctrl+_", .description = "Undo" },
        .{
            .group = .editor,
            .keys = "Up / Down",
            .description = "Move line; on the first / last line recall prompts",
        },
        .{ .group = .editor, .keys = "Ctrl+G", .description = "Edit prompt in $VISUAL or $EDITOR" },
        .{ .group = .navigation, .keys = "PageUp / PageDown", .description = "Scroll transcript" },
        .{ .group = .navigation, .keys = "Ctrl+T", .description = "Show or hide thinking" },
        .{
            .group = .navigation,
            .keys = "Esc",
            .description = "Interrupt running turn or close overlay",
        },
        .{
            .group = .overlays,
            .keys = "/",
            .description = "Open slash command popup (Tab complete, Enter run)",
        },
        .{
            .group = .overlays,
            .keys = "? or /help",
            .description = "Open this keymap help overlay",
        },
        .{
            .group = .overlays,
            .keys = "/settings",
            .description = "Change model, effort, and access mode",
        },
        .{
            .group = .overlays,
            .keys = "/resume",
            .description = "Browse and resume a previous session",
        },
        .{ .group = .overlays, .keys = "Ctrl+L", .description = "Fuzzy model selector" },
        .{
            .group = .overlays,
            .keys = "Ctrl+P / Shift+Ctrl+P",
            .description = "Cycle next / previous model",
        },
        .{ .group = .overlays, .keys = "Shift+Tab", .description = "Cycle thinking effort" },
        .{
            .group = .overlays,
            .keys = "Ctrl+O",
            .description = "Expand or collapse tool outputs",
        },
        .{
            .group = .overlays,
            .keys = "Ctrl+T",
            .description = "Expand or collapse thinking blocks",
        },
        .{ .group = .overlays, .keys = "Ctrl+X", .description = "Copy last assistant reply" },
        .{ .group = .overlays, .keys = "F3", .description = "Toggle provider usage panel" },
        .{ .group = .overlays, .keys = "Ctrl+S", .description = "Show subagents" },
        .{ .group = .session, .keys = "/new", .description = "Start a new session" },
        .{ .group = .session, .keys = "/fork", .description = "Fork from an earlier user message" },
        .{ .group = .session, .keys = "/clone", .description = "Clone the full session" },
        .{
            .group = .session,
            .keys = "/compact [text]",
            .description = "Compact conversation context",
        },
        .{
            .group = .session,
            .keys = "/thinking [level]",
            .description = "Set or pick thinking effort (/effort)",
        },
        .{
            .group = .session,
            .keys = "/theme [name]",
            .description = "Switch TUI theme (targino, terminal)",
        },
        .{ .group = .session, .keys = "/quit", .description = "Exit ymir" },
        .{ .group = .session, .keys = "Ctrl+D", .description = "Exit when prompt is empty" },
        .{ .group = .session, .keys = "Ctrl+Z", .description = "Suspend ymir" },
    };

    open: bool = false,
    scroll: u32 = 0,

    pub fn show(overlay: *HelpOverlay) void {
        overlay.open = true;
        overlay.scroll = 0;
    }

    pub fn close(overlay: *HelpOverlay) void {
        overlay.open = false;
        overlay.scroll = 0;
    }

    pub fn total_lines() u32 {
        // 4 group headers + 3 blank separators between groups + all bindings.
        const group_count = std.enums.values(Group).len;
        return @intCast(group_count + (group_count - 1) + BINDINGS.len);
    }

    pub fn handle_key(overlay: *HelpOverlay, key: event.Key, page_rows: u32) Action {
        const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
        const page = @max(1, page_rows);
        const max_scroll = total_lines() -| page;
        switch (key.code) {
            .escape => {
                overlay.close();
                return .close;
            },
            .up => overlay.scroll -|= 1,
            .down => overlay.scroll = @min(overlay.scroll + 1, max_scroll),
            .page_up => overlay.scroll -|= page,
            .page_down => overlay.scroll = @min(overlay.scroll +| page, max_scroll),
            .home => overlay.scroll = 0,
            .end => overlay.scroll = max_scroll,
            .codepoint => {
                if (!plain) return .none;
                switch (key.codepoint) {
                    'q', 'Q' => {
                        overlay.close();
                        return .close;
                    },
                    'k' => overlay.scroll -|= 1,
                    'j' => overlay.scroll = @min(overlay.scroll + 1, max_scroll),
                    else => {},
                }
            },
            else => {},
        }
        return .none;
    }
};

/// Interactive fuzzy model selector overlay (`Ctrl+L`).
pub const ModelPicker = struct {
    pub const FILTER_BYTES_MAX: u32 = 128;

    pub const Action = union(enum) {
        none,
        close,
        select: u32,
    };

    pub const Match = struct {
        index: u32,
        score: i32,
    };

    open: bool = false,
    filter_bytes: [FILTER_BYTES_MAX]u8 = undefined,
    filter_len: u16 = 0,
    selected: u32 = 0,
    matches: std.ArrayList(Match) = .empty,

    pub fn deinit(picker: *ModelPicker, gpa: Allocator) void {
        picker.matches.deinit(gpa);
    }

    pub fn close(picker: *ModelPicker) void {
        picker.open = false;
        picker.filter_len = 0;
        picker.selected = 0;
    }

    pub fn filter(picker: *const ModelPicker) []const u8 {
        return picker.filter_bytes[0..picker.filter_len];
    }

    pub fn open_with(
        picker: *ModelPicker,
        gpa: Allocator,
        models: []const wire.ModelInfo,
        current: []const u8,
    ) Allocator.Error!void {
        picker.open = true;
        picker.filter_len = 0;
        picker.selected = 0;
        try picker.rebuild(gpa, models);
        var buf: [256]u8 = undefined;
        for (picker.matches.items, 0..) |m, idx| {
            const model = models[m.index];
            const full = std.mem.print(
                &buf,
                "{s}/{s}",
                .{ model.provider, model.id },
            ) catch continue;
            if (std.mem.eql(u8, full, current)) {
                picker.selected = @intCast(idx);
                break;
            }
        }
    }

    pub fn visible_count(picker: *const ModelPicker) u32 {
        return @intCast(picker.matches.items.len);
    }

    pub fn visible_model(
        picker: *const ModelPicker,
        models: []const wire.ModelInfo,
        index: u32,
    ) ?wire.ModelInfo {
        if (index >= picker.matches.items.len) return null;
        const model_idx = picker.matches.items[index].index;
        if (model_idx >= models.len) return null;
        return models[model_idx];
    }

    pub fn handle_key(
        picker: *ModelPicker,
        gpa: Allocator,
        models: []const wire.ModelInfo,
        key: event.Key,
        typed: []const u8,
        page_rows: u32,
    ) Allocator.Error!Action {
        const page = @max(1, page_rows);
        const count = picker.visible_count();
        switch (key.code) {
            .escape => {
                picker.close();
                return .close;
            },
            .enter => {
                if (picker.selected < picker.matches.items.len) {
                    const idx = picker.matches.items[picker.selected].index;
                    picker.close();
                    return .{ .select = idx };
                }
                return .none;
            },
            .up => picker.selected -|= 1,
            .down => if (count > 0) {
                picker.selected = @min(picker.selected + 1, count - 1);
            },
            .page_up => picker.selected -|= page,
            .page_down => if (count > 0) {
                picker.selected = @min(picker.selected +| page, count - 1);
            },
            .home => picker.selected = 0,
            .end => if (count > 0) {
                picker.selected = count - 1;
            },
            .backspace => {
                if (picker.filter_len > 0) {
                    picker.filter_len -= 1;
                    try picker.rebuild(gpa, models);
                }
            },
            .codepoint => {
                if (key.mods.ctrl and !key.mods.alt and !key.mods.super) {
                    if (key.codepoint == 'u') {
                        picker.filter_len = 0;
                        try picker.rebuild(gpa, models);
                    } else if (key.codepoint == 'p') {
                        picker.selected -|= 1;
                    } else if (key.codepoint == 'n' and count > 0) {
                        picker.selected = @min(picker.selected + 1, count - 1);
                    }
                    return .none;
                }
                if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and typed.len > 0) {
                    const room = picker.filter_bytes.len - picker.filter_len;
                    const take = @min(room, typed.len);
                    if (take > 0) {
                        @memcpy(picker.filter_bytes[picker.filter_len..][0..take], typed[0..take]);
                        picker.filter_len += @intCast(take);
                        try picker.rebuild(gpa, models);
                    }
                }
            },
            else => {},
        }
        return .none;
    }

    fn rebuild(
        picker: *ModelPicker,
        gpa: Allocator,
        models: []const wire.ModelInfo,
    ) Allocator.Error!void {
        picker.matches.clearRetainingCapacity();
        const q = picker.filter();
        var full_buf: [256]u8 = undefined;
        for (models, 0..) |model, idx| {
            if (q.len == 0) {
                try picker.matches.append(gpa, .{ .index = @intCast(idx), .score = 0 });
                continue;
            }
            const full = std.mem.print(
                &full_buf,
                "{s}/{s}",
                .{ model.provider, model.id },
            ) catch model.id;
            const s1 = score_text(full, q);
            const s2 = score_text(model.name, q);
            const best: ?i32 = if (s1 != null and s2 != null)
                @max(s1.?, s2.?)
            else
                s1 orelse s2;
            if (best) |score| {
                try picker.matches.append(gpa, .{ .index = @intCast(idx), .score = score });
            }
        }
        if (q.len > 0) {
            std.mem.sort(Match, picker.matches.items, {}, struct {
                fn less_than(_: void, a: Match, b: Match) bool {
                    if (a.score != b.score) return a.score > b.score;
                    return a.index < b.index;
                }
            }.less_than);
        }
        picker.selected = 0;
    }

    fn score_text(candidate: []const u8, q: []const u8) ?i32 {
        if (q.len == 0) return 0;
        const len_penalty: i32 = @intCast(@min(candidate.len, 256));
        if (std.ascii.eqlIgnoreCase(candidate, q)) return 10_000;
        if (starts_with_ascii_ci(candidate, q)) return 5_000 - len_penalty;
        if (find_ascii_ci(candidate, q)) |pos| {
            return 3_000 - @as(i32, @intCast(@min(pos, 200))) * 10 - len_penalty;
        }
        return subsequence_score(candidate, q);
    }
};

/// Interactive picker over user messages for `/fork`.
pub const ForkPicker = struct {
    pub const Entry = struct {
        item_id: []const u8,
        text: []const u8,
        turn_index: u32,
    };

    pub const Action = union(enum) {
        none,
        close,
        fork: Entry,
    };

    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    open: bool = false,
    selected: u32 = 0,

    pub fn init(gpa: Allocator) ForkPicker {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(picker: *ForkPicker) void {
        picker.entries.deinit(picker.arena.child_allocator);
        picker.arena.deinit();
    }

    pub fn close(picker: *ForkPicker) void {
        picker.open = false;
        picker.selected = 0;
    }

    pub fn open_from_timeline(
        picker: *ForkPicker,
        timeline: *const client_file.timeline.Timeline,
    ) Allocator.Error!void {
        const gpa = picker.arena.child_allocator;
        picker.entries.clearRetainingCapacity();
        _ = picker.arena.reset(.retain_capacity);
        const alloc = picker.arena.allocator();

        // Count user messages first so each entry carries its 1-based user turn index.
        var total_user: u32 = 0;
        const count = timeline.row_count();
        for (0..count) |i| {
            const row = timeline.row(@intCast(i));
            if (row.kind == .user_message and row.id.len > 0) total_user += 1;
        }
        // Populate newest first.
        var turn_num = total_user;
        var idx = count;
        while (idx > 0) {
            idx -= 1;
            const row = timeline.row(idx);
            if (row.kind != .user_message or row.id.len == 0) continue;
            try picker.entries.append(gpa, .{
                .item_id = try alloc.dupe(u8, row.id),
                .text = try alloc.dupe(u8, row.body),
                .turn_index = turn_num,
            });
            turn_num -= 1;
        }
        picker.selected = 0;
        picker.open = picker.entries.items.len > 0;
    }

    pub fn handle_key(picker: *ForkPicker, key: event.Key, page_rows: u32) Action {
        const page = @max(1, page_rows);
        const count: u32 = @intCast(picker.entries.items.len);
        switch (key.code) {
            .escape => {
                picker.close();
                return .close;
            },
            .enter => {
                if (picker.selected < picker.entries.items.len) {
                    const entry = picker.entries.items[picker.selected];
                    picker.close();
                    return .{ .fork = entry };
                }
                return .none;
            },
            .up => picker.selected -|= 1,
            .down => if (count > 0) {
                picker.selected = @min(picker.selected + 1, count - 1);
            },
            .page_up => picker.selected -|= page,
            .page_down => if (count > 0) {
                picker.selected = @min(picker.selected +| page, count - 1);
            },
            .home => picker.selected = 0,
            .end => if (count > 0) {
                picker.selected = count - 1;
            },
            .codepoint => {
                const plain = !key.mods.ctrl and !key.mods.alt and !key.mods.super;
                if (!plain) return .none;
                switch (key.codepoint) {
                    'q', 'Q' => {
                        picker.close();
                        return .close;
                    },
                    'k' => picker.selected -|= 1,
                    'j' => if (count > 0) {
                        picker.selected = @min(picker.selected + 1, count - 1);
                    },
                    else => {},
                }
            },
            else => {},
        }
        return .none;
    }
};

test "tui u1: command popup merges builtins, server commands, skills, and fuzzy ranks" {
    var cmd = CommandPopup.init(testing.allocator);
    defer cmd.deinit();
    // A host with no method for the built-ins: only the ones that need none show.
    cmd.set_served(.empty);
    try testing.expectEqual(@as(u32, 5), cmd.total_count());
    cmd.set_served(.initMany(&.{ .@"project/sessions", .@"session/create", .@"model/list" }));

    try cmd.set_remote(.{
        .commands = &.{
            .{ .name = "reload_settings", .description = "reload config", .source = "extension" },
            .{ .name = "/ymir-trust", .description = "trust working tree", .source = "extension" },
            .{ .name = "help", .description = "duplicate ignored", .source = "extension" },
        },
        .skills = &.{
            .{ .name = "zig-lang", .description = "Zig 0.17.1 guidance", .on = false },
        },
    });
    // 8 builtins + 2 unique server commands + 1 skill = 11 total.
    try testing.expectEqual(@as(u32, 11), cmd.total_count());

    try cmd.sync_editor("/");
    try testing.expect(cmd.open);
    try testing.expectEqual(@as(u32, 11), cmd.match_count());
    try testing.expectEqualStrings("/help", cmd.selected_entry().?.name);

    // Move down past visible window (8 rows) scrolls window smoothly.
    for (0..10) |_| cmd.move_down();
    try testing.expectEqual(@as(u32, 10), cmd.selected);
    try testing.expectEqual(@as(u32, 3), cmd.scroll);
    try testing.expectEqualStrings("/skill:zig-lang", cmd.selected_entry().?.name);

    // Fuzzy query "he" ranks /help first.
    try cmd.sync_editor("/he");
    try testing.expectEqualStrings("/help", cmd.selected_entry().?.name);

    // Fuzzy query "zig" matches /skill:zig-lang.
    try cmd.sync_editor("/zig");
    try testing.expectEqual(@as(u32, 1), cmd.match_count());
    try testing.expectEqualStrings("/skill:zig-lang", cmd.selected_entry().?.name);

    // Dismiss stays closed until editor stops starting with '/'.
    cmd.dismiss();
    try testing.expect(!cmd.open);
    try cmd.sync_editor("/zigl");
    try testing.expect(!cmd.open);
    try cmd.sync_editor("");
    try cmd.sync_editor("/");
    try testing.expect(cmd.open);
}

test "tui u1: help overlay scrolls and closes on Esc or q" {
    var help: HelpOverlay = .{};
    help.show();
    try testing.expect(help.open);
    try testing.expectEqual(@as(u32, 0), help.scroll);

    try testing.expectEqual(HelpOverlay.Action.none, help.handle_key(.{ .code = .down }, 10));
    try testing.expectEqual(@as(u32, 1), help.scroll);
    try testing.expectEqual(HelpOverlay.Action.none, help.handle_key(.{ .code = .page_down }, 10));
    try testing.expectEqual(@as(u32, 11), help.scroll);
    try testing.expectEqual(HelpOverlay.Action.none, help.handle_key(.{ .code = .home }, 10));
    try testing.expectEqual(@as(u32, 0), help.scroll);

    try testing.expectEqual(
        HelpOverlay.Action.close,
        help.handle_key(.{ .code = .codepoint, .codepoint = 'q' }, 10),
    );
    try testing.expect(!help.open);

    help.show();
    try testing.expectEqual(HelpOverlay.Action.close, help.handle_key(.{ .code = .escape }, 10));
    try testing.expect(!help.open);
}

test "tui popup: ResumePicker prefill cursor at end and Shift+Backspace/Shift+Delete" {
    var picker = ResumePicker.init(testing.allocator);
    defer picker.deinit();
    picker.reset_open();
    _ = try picker.append_page(.{
        .sessions = &.{.{
            .id = "s1",
            .title = "hello",
            .last_active = "2026-12-13T00:00:00Z",
            .status = .idle,
            .events = 2,
        }},
    });
    const shift: event.Modifiers = .{ .shift = true };
    // Ctrl+R prefills rename buffer with cursor at end (byte 5, not 0).
    const ctrl_r: event.Key = .{ .code = .codepoint, .codepoint = 'r', .mods = .{ .ctrl = true } };
    _ = picker.handle_key(ctrl_r, "", true, 10);
    try testing.expectEqual(ResumePicker.Mode.rename, picker.mode);
    try testing.expectEqual(@as(u16, 5), picker.rename_cursor);

    // Shift+Backspace deletes the last char; Left + Shift+Delete deletes forward.
    _ = picker.handle_key(.{ .code = .backspace, .mods = shift }, "", true, 10);
    try testing.expectEqualStrings("hell", picker.rename_text());
    try testing.expectEqual(@as(u16, 4), picker.rename_cursor);

    _ = picker.handle_key(.{ .code = .left }, "", true, 10);
    _ = picker.handle_key(.{ .code = .delete, .mods = shift }, "", true, 10);
    try testing.expectEqualStrings("hel", picker.rename_text());
    try testing.expectEqual(@as(u16, 3), picker.rename_cursor);
}

test "tui popup: @ mention query guards hyphen-prefixed queries" {
    var cmd = CommandPopup.init(testing.allocator);
    defer cmd.deinit();

    // Flag-like hyphen-prefixed queries do not open the mention picker or ask find.
    for ([_][]const u8{ "@-foo", "@-f", "@--help", "run @-x", "@ui/tui/app.zig:-f" }) |bad| {
        try cmd.sync_editor(bad);
        try testing.expect(!cmd.open);
        try testing.expectEqual(@as(?CommandPopup.Find, null), cmd.find_wanted());
    }

    // Empty @ and non-leading hyphens still open and produce find queries normally.
    try cmd.sync_editor("check @ui/tui/my-file.zig");
    try testing.expect(cmd.open);
    const find = cmd.find_wanted().?;
    try testing.expectEqual(CommandPopup.Listing.files, find.listing);
    try testing.expectEqualStrings("ui/tui/my-file.zig", find.query);

    try cmd.sync_editor("check @ui/tui/my-file.zig:my_fn");
    try testing.expect(cmd.open);
    const sym_find = cmd.find_wanted().?;
    try testing.expectEqual(CommandPopup.Listing.symbols, sym_find.listing);
    try testing.expectEqualStrings("ui/tui/my-file.zig", sym_find.path);
    try testing.expectEqualStrings("my_fn", sym_find.query);
}

test "tui popup: /thinking and /effort parse and filter model thinking options" {
    try testing.expectEqual(Command.thinking, Command.parse("/thinking").?);
    try testing.expectEqual(Command.thinking, Command.parse("/effort").?);

    var cmd = CommandPopup.init(testing.allocator);
    defer cmd.deinit();
    const opts = client_file.status.thinking_options_for("anthropic", "claude-opus-4-6");
    cmd.set_thinking_options(opts);

    try cmd.sync_editor("/thinking ");
    try testing.expect(cmd.open);
    try testing.expectEqual(CommandPopup.Listing.thinking_values, cmd.listing);
    try testing.expectEqual(@as(u32, 5), cmd.match_count());

    try cmd.sync_editor("/effort hi");
    try testing.expect(cmd.open);
    try testing.expectEqual(CommandPopup.Listing.thinking_values, cmd.listing);
    try testing.expectEqual(@as(u32, 1), cmd.match_count());
    try testing.expectEqualStrings("/thinking high", cmd.selected_entry().?.name);
}
