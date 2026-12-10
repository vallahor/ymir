//! Interactive popup overlays for the terminal client (resume session picker).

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
    }

    pub fn close(picker: *ResumePicker) void {
        picker.open = false;
        picker.mode = .browse;
        picker.filter_len = 0;
        picker.rename_len = 0;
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
            .backspace => {
                picker.rename_len = pop_utf8(&picker.rename_bytes, picker.rename_len);
                return .none;
            },
            .codepoint => {
                if (plain and typed.len > 0) {
                    picker.rename_len = append_bytes(
                        &picker.rename_bytes,
                        picker.rename_len,
                        typed,
                    );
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
    if (len == 0) return 0;
    var at = len - 1;
    for (0..3) |_| {
        if (at == 0 or buffer[at] & 0xc0 != 0x80) break;
        at -= 1;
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
