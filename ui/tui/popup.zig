//! Interactive popup overlays for the terminal client (resume picker, slash commands, help).

const std = @import("std");
const client_file = @import("ymir_client");
const event = @import("event.zig");
const wire = client_file.wire;
const time = client_file.time;
const Allocator = std.mem.Allocator;

/// Interactive picker for `/resume` and `-r` / `--resume`.
pub const ResumePicker = struct {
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
    scroll: u32 = 0,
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
        picker.scroll = 0;
        picker.filter_len = 0;
        picker.rename_len = 0;
        picker.rename_cursor = 0;
    }

    pub fn close(picker: *ResumePicker) void {
        picker.open = false;
        picker.mode = .browse;
        picker.scroll = 0;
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
        picker.next_cursor = if (page.next) |cursor| try a.dupe(u8, cursor) else null;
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
                picker.scroll = 0;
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
                    picker.scroll = 0;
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

    pub fn scroll_wheel(picker: *ResumePicker, delta: i32, page_rows: u32) Action {
        if (picker.mode != .browse) return .none;
        const count = picker.visible_count();
        if (count == 0) return .none;
        scroll_list(&picker.scroll, &picker.selected, count, page_rows, delta);
        if (delta > 0 and picker.next_cursor != null and
            picker.selected + FETCH_MARGIN >= count)
        {
            return .fetch_more;
        }
        return .none;
    }

    pub fn open_at(picker: *ResumePicker, visible_index: u32) Action {
        if (picker.mode != .browse) return .none;
        const count = picker.visible_count();
        if (visible_index >= count) return .none;
        picker.selected = visible_index;
        const entry = picker.selected_entry() orelse return .none;
        return .{ .open = entry.id };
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

    pub fn paste(picker: *ResumePicker, text: []const u8) void {
        switch (picker.mode) {
            .browse => {
                const next = paste_append(&picker.filter_bytes, picker.filter_len, text);
                if (next != picker.filter_len) {
                    picker.filter_len = next;
                    picker.selected = 0;
                    picker.scroll = 0;
                    picker.clamp_selection();
                }
            },
            .rename => {
                paste_insert(
                    &picker.rename_bytes,
                    &picker.rename_len,
                    &picker.rename_cursor,
                    text,
                );
            },
            .confirm_trash => {},
        }
    }
};

/// Keeps `scroll` fixed unless `selected` moves outside `[scroll, scroll + page)`.
pub fn adjust_scroll(scroll: *u32, selected: u32, total: u32, page: u32) void {
    const visible = @max(1, page);
    if (selected < scroll.*) {
        scroll.* = selected;
    } else if (selected >= scroll.* + visible) {
        scroll.* = selected + 1 - visible;
    }
    const max_scroll = total -| visible;
    if (scroll.* > max_scroll) scroll.* = max_scroll;
}

/// Advances a scrollable list by `delta` rows (`< 0` up, `> 0` down) while keeping `selected`
/// inside the visible window so `adjust_scroll` during the next draw never snaps `scroll` back.
pub fn scroll_list(scroll: *u32, selected: *u32, total: u32, page: u32, delta: i32) void {
    if (total == 0 or delta == 0) return;
    const visible = @max(1, page);
    const max_scroll = total -| visible;
    const step: u32 = @intCast(@min(@abs(delta), total));
    const prev_scroll = scroll.*;
    if (delta < 0) {
        scroll.* -|= step;
        if (scroll.* == prev_scroll) {
            selected.* -|= step;
        } else {
            const bottom = @min(total - 1, scroll.* + visible - 1);
            if (selected.* > bottom) selected.* = bottom;
            if (selected.* < scroll.*) selected.* = scroll.*;
        }
    } else {
        scroll.* = @min(scroll.* +| step, max_scroll);
        if (scroll.* == prev_scroll) {
            selected.* = @min(selected.* +| step, total - 1);
        } else {
            const bottom = @min(total - 1, scroll.* + visible - 1);
            if (selected.* < scroll.*) selected.* = scroll.*;
            if (selected.* > bottom) selected.* = bottom;
        }
    }
}

fn paste_append(buffer: []u8, len: u16, text: []const u8) u16 {
    var out_len = len;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == '\r' or b == '\n') break;
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > text.len) break;
        _ = std.unicode.utf8Decode(text[i..][0..seq_len]) catch {
            i += 1;
            continue;
        };
        if (out_len + seq_len > buffer.len) break;
        @memcpy(buffer[out_len..][0..seq_len], text[i..][0..seq_len]);
        out_len += @intCast(seq_len);
        i += seq_len;
    }
    return out_len;
}

fn paste_insert(buffer: []u8, len: *u16, cursor: *u16, text: []const u8) void {
    var tmp: [512]u8 = undefined;
    const take = paste_append(&tmp, 0, text);
    if (take == 0) return;
    const room = buffer.len - len.*;
    var fit = @min(@as(usize, take), room);
    while (fit > 0 and fit < take and tmp[fit] & 0xc0 == 0x80) fit -= 1;
    if (fit == 0) return;
    const size: u16 = @intCast(fit);
    const tail = len.* - cursor.*;
    @memmove(
        buffer[cursor.* + size ..][0..tail],
        buffer[cursor.*..][0..tail],
    );
    @memcpy(buffer[cursor.*..][0..size], tmp[0..size]);
    len.* += size;
    cursor.* += size;
}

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

test "tui session: the resume picker pages past 2048 sessions" {
    var picker: ResumePicker = .init(std.testing.allocator);
    defer picker.deinit();
    var ids: [200][8]u8 = undefined;
    var page: [200]wire.SessionSummary = undefined;
    for (0..12) |number| {
        for (&page, &ids, 0..) |*row, *id, index| {
            const text = try std.mem.print(id, "s_{d}", .{number * page.len + index});
            row.* = .{ .id = text, .status = .idle };
        }
        try std.testing.expectEqual(200, try picker.append_page(.{
            .sessions = &page,
            .next = "older",
        }));
        try std.testing.expect(picker.next_cursor != null);
    }
    try std.testing.expectEqual(2400, picker.visible_count());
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
    btw,
    model,
    subagents,
    settings,
    access,
    compact,
    name,
    session,
    mode,
    thinking,
    fast,
    thinking_display,
    theme,
    @"export",
    copy,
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
        .btw = .{
            .name = "/btw",
            .description = "Ask a side question without polluting this chat: /btw [question]",
            .method = .@"session/fork",
            .argument = .optional,
        },
        .model = .{
            .name = "/model",
            .description = "Choose the session model",
            .method = .@"model/list",
        },
        .subagents = .{
            .name = "/subagents",
            .description = "Show subagent runs and transcripts",
            .method = .@"subagents/list",
        },
        .settings = .{
            .name = "/settings",
            .description = "Open settings (General, Model, Policy, Sandbox, Account)",
            .method = .@"settings/read",
        },
        .access = .{
            .name = "/access",
            .description = "Configure policy, OS sandbox, and access rules",
            .method = .@"settings/write",
            .argument = .optional,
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
        .fast = .{
            .name = "/fast",
            .description = "Toggle fast output mode (higher token cost): /fast [on|off]",
            .method = .@"settings/write",
            .argument = .optional,
        },
        .thinking_display = .{
            .name = "/thinking-display",
            .description = "Toggle thinking display (omitted|summarized|updates)",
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
        workflow,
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
        access_values,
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
    const ACCESS_ENTRIES = [_]Entry{
        .{
            .name = "/access policy on",
            .description = "Enable agent policy gate",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access policy off",
            .description = "Disable agent policy gate",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access default ask",
            .description = "Policy fallback: ask user",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access default deny",
            .description = "Policy fallback: deny by default",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access sandbox on",
            .description = "Enable OS sandbox for shells",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access sandbox off",
            .description = "Disable OS sandbox for shells",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access allow-dir ",
            .description = "Allow directory in policy: /access allow-dir <path>",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access deny-dir ",
            .description = "Deny directory in policy: /access deny-dir <path>",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access allow-cmd ",
            .description = "Allow command in policy: /access allow-cmd <cmd>",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access deny-cmd ",
            .description = "Deny command in policy: /access deny-cmd <cmd>",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access allow-net ",
            .description = "Allow host in policy: /access allow-net <host>",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access deny-net ",
            .description = "Deny host in policy: /access deny-net <host>",
            .source = .argument,
            .command = .access,
        },
        .{
            .name = "/access net-allow ",
            .description = "Allow host in OS sandbox: /access net-allow <host>",
            .source = .argument,
            .command = .access,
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
            .access_values => ACCESS_ENTRIES.len,
            .files, .symbols => @intCast(popup.found.items.len),
        };
    }

    pub fn entry_at(popup: *const CommandPopup, index: u32) *const Entry {
        switch (popup.listing) {
            .commands => {},
            .mode_values => return &MODE_ENTRIES[index],
            .thinking_values => return &popup.thinking_entries[index],
            .theme_values => return &THEME_ENTRIES[index],
            .access_values => return &ACCESS_ENTRIES[index],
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
            .commands, .mode_values, .thinking_values, .theme_values, .access_values => return null,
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

    /// True when `name` matches a server-advertised slash command from `commands/list`.
    pub fn is_remote_command(popup: *const CommandPopup, name: []const u8) bool {
        for (popup.remote.items) |entry| {
            if (entry.source == .server and std.ascii.eqlIgnoreCase(entry.name, name)) {
                return true;
            }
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
        for (listed.workflows) |wf| {
            if (popup.total_count() >= ENTRIES_MAX) break;
            const raw = std.mem.trim(u8, wf.name, " \t");
            if (raw.len == 0) continue;
            const name = try std.fmt.allocPrint(a, "/workflow:{s}", .{raw});
            if (popup.contains_name(name)) continue;
            const desc = if (wf.description.len > 0) wf.description else wf.when;
            try popup.remote.append(gpa, .{
                .name = name,
                .description = try a.dupe(u8, desc),
                .source = .workflow,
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
        const last_start: u32 = if (std.mem.findLastAny(u8, editor_text, " \t\r\n")) |space|
            @intCast(space + 1)
        else
            0;
        const last_word = editor_text[last_start..];
        if (std.mem.startsWith(u8, last_word, "/workflow:")) {
            return .{ .commands, last_word[1..], last_start };
        }
        if (editor_text[0] != '/') {
            if (last_word.len == 0 or last_word[0] != '@') return null;
            const mention = last_word[1..];
            if (!is_safe_mention_query(mention)) return null;
            const listing: Listing = if (std.mem.findScalar(u8, last_word, ':') != null)
                .symbols
            else
                .files;
            return .{ listing, mention, last_start };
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
            .access => .{ .access_values, word, @intCast(end + 1) },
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

    pub fn scroll_wheel(popup: *CommandPopup, delta: i32) void {
        const count = popup.match_count();
        if (count == 0 or delta == 0) return;
        scroll_list(&popup.scroll, &popup.selected, count, VISIBLE_ROWS_MAX, delta);
    }

    pub fn select_at(popup: *CommandPopup, index: u32) ?*const Entry {
        const count = popup.match_count();
        if (index >= count) return null;
        popup.selected = index;
        popup.adjust_scroll(VISIBLE_ROWS_MAX);
        return popup.selected_entry();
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
            .builtin, .server, .skill, .workflow => {},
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
            .description = "Send prompt or command; while busy, queue it",
        },
        .{
            .group = .editor,
            .keys = "Shift+Enter / Alt+Enter",
            .description = "Newline (Alt+Enter while busy: steer the turn)",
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
        .{
            .group = .editor,
            .keys = "Backspace / Delete",
            .description = "Erase character; at the start, the last image",
        },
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
        .{ .group = .editor, .keys = "Ctrl+V", .description = "Attach the image in the clipboard" },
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
            .keys = "Alt+E",
            .description = "Show scripts formatted or as executed",
        },
        .{ .group = .overlays, .keys = "Alt+W", .description = "Wrap or cut long script lines" },
        .{ .group = .overlays, .keys = "Alt+A", .description = "Show all or less of open scripts" },
        .{ .group = .overlays, .keys = "Alt+C", .description = "Copy the code of the last script" },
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

    pub fn scroll_wheel(overlay: *HelpOverlay, delta: i32, page_rows: u32) void {
        if (delta == 0) return;
        const page = @max(1, page_rows);
        const max_scroll = total_lines() -| page;
        const step: u32 = @intCast(@min(@abs(delta), total_lines()));
        if (delta < 0) {
            overlay.scroll -|= step;
        } else {
            overlay.scroll = @min(overlay.scroll +| step, max_scroll);
        }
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
    scroll: u32 = 0,
    matches: std.ArrayList(Match) = .empty,

    pub fn deinit(picker: *ModelPicker, gpa: Allocator) void {
        picker.matches.deinit(gpa);
    }

    pub fn close(picker: *ModelPicker) void {
        picker.open = false;
        picker.filter_len = 0;
        picker.selected = 0;
        picker.scroll = 0;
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
        picker.scroll = 0;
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

    pub fn scroll_wheel(picker: *ModelPicker, delta: i32, page_rows: u32) void {
        scroll_list(&picker.scroll, &picker.selected, picker.visible_count(), page_rows, delta);
    }

    pub fn select_at(picker: *ModelPicker, visible_index: u32) Action {
        if (visible_index >= picker.matches.items.len) return .none;
        picker.selected = visible_index;
        const idx = picker.matches.items[visible_index].index;
        picker.close();
        return .{ .select = idx };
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
                    picker.filter_len = pop_utf8(&picker.filter_bytes, picker.filter_len);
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
                    const next = append_bytes(&picker.filter_bytes, picker.filter_len, typed);
                    if (next != picker.filter_len) {
                        picker.filter_len = next;
                        try picker.rebuild(gpa, models);
                    }
                }
            },
            else => {},
        }
        return .none;
    }

    pub fn paste(
        picker: *ModelPicker,
        gpa: Allocator,
        models: []const wire.ModelInfo,
        text: []const u8,
    ) Allocator.Error!void {
        const next = paste_append(&picker.filter_bytes, picker.filter_len, text);
        if (next != picker.filter_len) {
            picker.filter_len = next;
            try picker.rebuild(gpa, models);
        }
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
        picker.scroll = 0;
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
    scroll: u32 = 0,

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
        picker.scroll = 0;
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
        picker.scroll = 0;
        picker.open = picker.entries.items.len > 0;
    }

    pub fn scroll_wheel(picker: *ForkPicker, delta: i32, page_rows: u32) void {
        const count: u32 = @intCast(picker.entries.items.len);
        scroll_list(&picker.scroll, &picker.selected, count, page_rows, delta);
    }

    pub fn select_at(picker: *ForkPicker, index: u32) Action {
        if (index >= picker.entries.items.len) return .none;
        picker.selected = index;
        const entry = picker.entries.items[index];
        picker.close();
        return .{ .fork = entry };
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

/// Interactive Access & Security popup (`/access` and `/settings` -> Access): decoupled optional
/// Policy (agent rules) and OS Sandbox (shell isolation), both OFF by default, across
/// Global (`~/.ymir/settings.json`), Project (`.ymir/local/settings.json`), and Session DB.
pub const AccessPopup = struct {
    pub const INPUT_BYTES_MAX: u16 = 256;

    pub const Layer = enum(u8) {
        default,
        global,
        project_shared,
        project,
        session,

        pub fn from_wire(scope: wire.SettingLayer) Layer {
            return switch (scope) {
                .default => .default,
                .global => .global,
                .project_shared => .project_shared,
                .project => .project,
                .session => .session,
            };
        }

        pub fn label(layer: Layer) []const u8 {
            return switch (layer) {
                .default => "default",
                .global => "global",
                .project_shared => "project shared",
                .project => "project",
                .session => "session",
            };
        }
    };

    pub const PolicySwitch = enum(u8) {
        off,
        on,

        pub fn parse(text: []const u8) ?PolicySwitch {
            return std.meta.stringToEnum(PolicySwitch, text);
        }

        pub fn wire_str(val: PolicySwitch) []const u8 {
            return @tagName(val);
        }
    };

    pub const PolicyDefault = enum(u8) {
        ask,
        deny,

        pub fn parse(text: []const u8) ?PolicyDefault {
            return std.meta.stringToEnum(PolicyDefault, text);
        }

        pub fn wire_str(val: PolicyDefault) []const u8 {
            return @tagName(val);
        }

        fn strictness(val: PolicyDefault) u8 {
            return switch (val) {
                .deny => 0,
                .ask => 1,
            };
        }
    };

    pub const SandboxLevel = enum(u8) {
        off,
        floor_state,
        floor_secrets,
        floor_startup,
        open,
        standard,
        guarded,
        locked,

        pub fn parse(text: []const u8) ?SandboxLevel {
            return std.meta.stringToEnum(SandboxLevel, text);
        }

        pub fn wire_str(val: SandboxLevel) []const u8 {
            return @tagName(val);
        }

        fn rank(val: SandboxLevel) u8 {
            return @backingInt(val);
        }
    };

    pub const SandboxNet = enum(u8) {
        off,
        localhost,
        allowlist,
        on,

        pub fn parse(text: []const u8) ?SandboxNet {
            return std.meta.stringToEnum(SandboxNet, text);
        }

        pub fn wire_str(val: SandboxNet) []const u8 {
            return @tagName(val);
        }

        fn strictness(val: SandboxNet) u8 {
            return switch (val) {
                .off => 0,
                .localhost => 1,
                .allowlist => 2,
                .on => 3,
            };
        }
    };

    pub const SandboxBash = enum(u8) {
        ask,
        read,
        all,

        pub fn parse(text: []const u8) ?SandboxBash {
            return std.meta.stringToEnum(SandboxBash, text);
        }

        pub fn wire_str(val: SandboxBash) []const u8 {
            return @tagName(val);
        }

        fn strictness(val: SandboxBash) u8 {
            return switch (val) {
                .ask => 0,
                .read => 1,
                .all => 2,
            };
        }
    };

    pub const SimpleRuleList = enum(u8) {
        allow_dirs,
        deny_dirs,
        allow_cmds,
        deny_cmds,
        allow_net,
        deny_net,

        pub fn wire_key(list: SimpleRuleList) []const u8 {
            return @tagName(list);
        }

        pub fn label(list: SimpleRuleList) []const u8 {
            return switch (list) {
                .allow_dirs => "allow_dirs",
                .deny_dirs => "deny_dirs",
                .allow_cmds => "allow_cmds",
                .deny_cmds => "deny_cmds",
                .allow_net => "allow_net",
                .deny_net => "deny_net",
            };
        }
    };

    /// High-level capability classes that `policy.deny_caps` can disable when policy is enabled.
    pub const Capability = enum(u8) {
        shell,
        write,
        http,
        git,
        subagent,
        mcp,

        pub fn wire_name(cap: Capability) []const u8 {
            return @tagName(cap);
        }

        pub fn label(cap: Capability) []const u8 {
            return switch (cap) {
                .shell => "Deny shell",
                .write => "Deny write",
                .http => "Deny http",
                .git => "Deny git",
                .subagent => "Deny subagent",
                .mcp => "Deny mcp",
            };
        }
    };

    pub const ScalarKey = enum(u8) {
        policy_enabled,
        policy_default,
        sandbox,
        sandbox_level,
        sandbox_net,
        sandbox_bash,

        pub fn wire_key(key: ScalarKey) []const u8 {
            return @tagName(key);
        }

        pub fn label(key: ScalarKey) []const u8 {
            return switch (key) {
                .policy_enabled => "Policy",
                .policy_default => "Policy default",
                .sandbox => "OS Sandbox",
                .sandbox_level => "Sandbox level",
                .sandbox_net => "Sandbox net",
                .sandbox_bash => "Sandbox bash",
            };
        }
    };

    pub const RuleText = struct {
        bytes: [INPUT_BYTES_MAX]u8 = undefined,
        len: u16 = 0,

        pub fn slice(self: *const RuleText) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn init(raw: []const u8) ?RuleText {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0 or trimmed.len > INPUT_BYTES_MAX) return null;
            var out: RuleText = .{ .len = @intCast(trimmed.len) };
            @memcpy(out.bytes[0..trimmed.len], trimmed);
            return out;
        }
    };

    pub const EditTarget = union(enum) {
        policy_rule: SimpleRuleList,
        net_allow,
    };

    pub const Row = union(enum) {
        scope,
        scalar: ScalarKey,
        policy_add: SimpleRuleList,
        policy_item: struct { list: SimpleRuleList, index: u16 },
        net_allow_add,
        net_allow_item: u16,
    };

    pub const Action = union(enum) {
        none,
        close,
        write_scalar: struct {
            scope: wire.WriteScope,
            key: ScalarKey,
            /// null resets the setting on `scope` (inherit from lower layers).
            value: ?[]const u8,
        },
        add_policy_rule: struct {
            scope: wire.WriteScope,
            list: SimpleRuleList,
            text: RuleText,
        },
        remove_policy_rule: struct {
            scope: wire.WriteScope,
            list: SimpleRuleList,
            index: u16,
        },
        add_net_allow: struct {
            scope: wire.WriteScope,
            host: RuleText,
        },
        remove_net_allow: struct {
            scope: wire.WriteScope,
            index: u16,
        },
    };

    pub const Effective = struct {
        policy_enabled: PolicySwitch = .off,
        policy_enabled_from: Layer = .default,
        policy_default: PolicyDefault = .ask,
        policy_default_from: Layer = .default,
        sandbox: PolicySwitch = .off,
        sandbox_from: Layer = .default,
        sandbox_level: SandboxLevel = .standard,
        sandbox_level_from: Layer = .default,
        sandbox_net: SandboxNet = .allowlist,
        sandbox_net_from: Layer = .default,
        sandbox_bash: SandboxBash = .all,
        sandbox_bash_from: Layer = .default,
    };

    pub const PolicyScopeData = struct {
        lists: std.EnumArray(SimpleRuleList, std.ArrayList([]u8)) = .initFill(.empty),
        deny_caps: std.EnumSet(Capability) = .empty,
        extra_json: ?[]u8 = null,
        has_raw_rules: bool = false,

        pub fn clear(self: *PolicyScopeData, gpa: Allocator) void {
            for (std.enums.values(SimpleRuleList)) |kind| {
                const list = self.lists.getPtr(kind);
                for (list.items) |item| gpa.free(item);
                list.clearRetainingCapacity();
            }
            self.deny_caps = .empty;
            if (self.extra_json) |buf| gpa.free(buf);
            self.extra_json = null;
            self.has_raw_rules = false;
        }

        pub fn toggle_cap(self: *PolicyScopeData, cap: Capability) bool {
            if (self.deny_caps.contains(cap)) {
                self.deny_caps.remove(cap);
                return false;
            }
            self.deny_caps.insert(cap);
            return true;
        }

        pub fn deinit(self: *PolicyScopeData, gpa: Allocator) void {
            self.clear(gpa);
            for (std.enums.values(SimpleRuleList)) |kind| {
                self.lists.getPtr(kind).deinit(gpa);
            }
        }

        pub fn items_of(self: *const PolicyScopeData, kind: SimpleRuleList) []const []u8 {
            return self.lists.getPtrConst(kind).items;
        }

        pub fn add_item(
            self: *PolicyScopeData,
            gpa: Allocator,
            kind: SimpleRuleList,
            raw: []const u8,
        ) Allocator.Error!bool {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return false;
            const list = self.lists.getPtr(kind);
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, trimmed)) return false;
            }
            const copy = try gpa.dupe(u8, trimmed);
            errdefer gpa.free(copy);
            try list.append(gpa, copy);
            return true;
        }

        pub fn remove_item(
            self: *PolicyScopeData,
            gpa: Allocator,
            kind: SimpleRuleList,
            index: u16,
        ) bool {
            const list = self.lists.getPtr(kind);
            if (index >= list.items.len) return false;
            gpa.free(list.orderedRemove(index));
            return true;
        }

        pub fn remove_by_value(
            self: *PolicyScopeData,
            gpa: Allocator,
            kind: SimpleRuleList,
            value: []const u8,
        ) bool {
            const trimmed = std.mem.trim(u8, value, " \t\r\n");
            const list = self.lists.getPtr(kind);
            for (list.items, 0..) |item, idx| {
                if (std.mem.eql(u8, item, trimmed)) {
                    gpa.free(list.orderedRemove(idx));
                    return true;
                }
            }
            return false;
        }

        pub fn load_value(self: *PolicyScopeData, gpa: Allocator, val: wire.Value) void {
            self.clear(gpa);
            const obj = switch (val) {
                .object => |o| o,
                else => return,
            };
            var extras: std.json.ObjectMap = .empty;
            defer extras.deinit(gpa);
            var it = obj.iterator();
            const SpecialKey = enum { deny_caps, rules };
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.meta.stringToEnum(SimpleRuleList, key)) |kind| {
                    if (entry.value_ptr.* == .array) {
                        for (entry.value_ptr.array.items) |elem| {
                            if (elem != .string) continue;
                            _ = self.add_item(gpa, kind, elem.string) catch |err| {
                                std.log.warn("access: policy rule load: {s}", .{@errorName(err)});
                                return;
                            };
                        }
                    }
                } else if (std.meta.stringToEnum(SpecialKey, key) == .deny_caps) {
                    if (entry.value_ptr.* == .array) {
                        for (entry.value_ptr.array.items) |elem| {
                            if (elem != .string) continue;
                            if (std.meta.stringToEnum(Capability, elem.string)) |cap| {
                                self.deny_caps.insert(cap);
                            }
                        }
                    }
                } else {
                    if (std.meta.stringToEnum(SpecialKey, key) == .rules) self.has_raw_rules = true;
                    extras.put(gpa, key, entry.value_ptr.*) catch |err| {
                        std.log.warn("access: policy extra load: {s}", .{@errorName(err)});
                        return;
                    };
                }
            }
            if (extras.count() > 0) {
                self.extra_json = std.json.Stringify.valueAlloc(
                    gpa,
                    wire.Value{ .object = extras },
                    .{},
                ) catch null;
            }
        }

        pub fn build_wire_value(
            self: *const PolicyScopeData,
            arena: Allocator,
        ) Allocator.Error!wire.Value {
            var obj: std.json.ObjectMap = .empty;
            if (self.extra_json) |raw_json| {
                const parsed = std.json.parseFromSliceLeaky(
                    wire.Value,
                    arena,
                    raw_json,
                    .{},
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (parsed) |val| {
                    if (val == .object) {
                        var it = val.object.iterator();
                        const SkipKey = enum { deny_caps };
                        while (it.next()) |entry| {
                            if (std.meta.stringToEnum(SimpleRuleList, entry.key_ptr.*) != null or
                                std.meta.stringToEnum(SkipKey, entry.key_ptr.*) == .deny_caps)
                            {
                                continue;
                            }
                            try obj.put(
                                arena,
                                try arena.dupe(u8, entry.key_ptr.*),
                                entry.value_ptr.*,
                            );
                        }
                    }
                }
            }
            if (self.deny_caps.count() > 0) {
                var arr: std.json.Array = .empty;
                for (std.enums.values(Capability)) |cap| {
                    if (self.deny_caps.contains(cap)) {
                        try arr.append(arena, .{ .string = cap.wire_name() });
                    }
                }
                try obj.put(arena, "deny_caps", .{ .array = arr });
            }
            for (std.enums.values(SimpleRuleList)) |kind| {
                const items = self.lists.getPtrConst(kind).items;
                if (items.len == 0) continue;
                var arr: std.json.Array = .empty;
                for (items) |item| {
                    try arr.append(arena, .{ .string = try arena.dupe(u8, item) });
                }
                try obj.put(arena, kind.wire_key(), .{ .array = arr });
            }
            if (obj.count() == 0) return .null;
            return .{ .object = obj };
        }
    };

    pub const HostList = struct {
        items: std.ArrayList([]u8) = .empty,

        pub fn clear(self: *HostList, gpa: Allocator) void {
            for (self.items.items) |host| gpa.free(host);
            self.items.clearRetainingCapacity();
        }

        pub fn deinit(self: *HostList, gpa: Allocator) void {
            self.clear(gpa);
            self.items.deinit(gpa);
        }

        pub fn add(self: *HostList, gpa: Allocator, raw: []const u8) Allocator.Error!bool {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) return false;
            for (self.items.items) |existing| {
                if (std.mem.eql(u8, existing, trimmed)) return false;
            }
            const copy = try gpa.dupe(u8, trimmed);
            errdefer gpa.free(copy);
            try self.items.append(gpa, copy);
            return true;
        }

        pub fn remove_at(self: *HostList, gpa: Allocator, index: u16) bool {
            if (index >= self.items.items.len) return false;
            gpa.free(self.items.orderedRemove(index));
            return true;
        }

        pub fn remove_by_value(self: *HostList, gpa: Allocator, host: []const u8) bool {
            const trimmed = std.mem.trim(u8, host, " \t\r\n");
            for (self.items.items, 0..) |existing, idx| {
                if (std.mem.eql(u8, existing, trimmed)) {
                    gpa.free(self.items.orderedRemove(idx));
                    return true;
                }
            }
            return false;
        }

        pub fn load_value(self: *HostList, gpa: Allocator, val: wire.Value) void {
            self.clear(gpa);
            const arr = switch (val) {
                .array => |a| a,
                else => return,
            };
            for (arr.items) |elem| {
                if (elem != .string) continue;
                _ = self.add(gpa, elem.string) catch |err| {
                    std.log.warn("access: net_allow load: {s}", .{@errorName(err)});
                    return;
                };
            }
        }

        pub fn build_wire_value(
            self: *const HostList,
            arena: Allocator,
        ) Allocator.Error!wire.Value {
            if (self.items.items.len == 0) return .null;
            var arr: std.json.Array = .empty;
            for (self.items.items) |host| {
                try arr.append(arena, .{ .string = try arena.dupe(u8, host) });
            }
            return .{ .array = arr };
        }
    };

    pub fn allows_net_allow(scope: wire.WriteScope) bool {
        return switch (scope) {
            .global, .project => true,
            .session => false,
        };
    }

    pub fn scope_label(scope: wire.WriteScope) []const u8 {
        return switch (scope) {
            .global => "Global",
            .project => "Project",
            .session => "Session",
        };
    }

    pub fn scope_storage(scope: wire.WriteScope) []const u8 {
        return switch (scope) {
            .global => "~/.ymir/settings.json",
            .project => ".ymir/local/settings.json",
            .session => "Session DB",
        };
    }

    fn write_scope_of_layer(layer: wire.SettingLayer) ?wire.WriteScope {
        return switch (layer) {
            .global => .global,
            .project => .project,
            .session => .session,
            .default, .project_shared => null,
        };
    }

    gpa: Allocator,
    open: bool = false,
    scope: wire.WriteScope = .session,
    selected: u32 = 0,
    scroll: u32 = 0,
    editing: ?EditTarget = null,
    input_bytes: [INPUT_BYTES_MAX]u8 = @splat(0),
    input_len: u16 = 0,
    input_cursor: u16 = 0,
    policy_enabled_layers: std.EnumArray(Layer, ?PolicySwitch) = .initFill(null),
    policy_default_layers: std.EnumArray(Layer, ?PolicyDefault) = .initFill(null),
    sandbox_layers: std.EnumArray(Layer, ?PolicySwitch) = .initFill(null),
    sandbox_level_layers: std.EnumArray(Layer, ?SandboxLevel) = .initFill(null),
    sandbox_net_layers: std.EnumArray(Layer, ?SandboxNet) = .initFill(null),
    sandbox_bash_layers: std.EnumArray(Layer, ?SandboxBash) = .initFill(null),
    policy_scopes: std.EnumArray(wire.WriteScope, PolicyScopeData) = .initFill(.{}),
    net_allow_scopes: std.EnumArray(wire.WriteScope, HostList) = .initFill(.{}),

    pub fn init(gpa: Allocator) AccessPopup {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *AccessPopup) void {
        for (std.enums.values(wire.WriteScope)) |scope| {
            self.policy_scopes.getPtr(scope).deinit(self.gpa);
            self.net_allow_scopes.getPtr(scope).deinit(self.gpa);
        }
        self.* = undefined;
    }

    pub fn show(self: *AccessPopup) void {
        self.open = true;
        self.scroll = 0;
        self.editing = null;
        self.input_len = 0;
        self.input_cursor = 0;
        self.clamp_selection();
    }

    pub fn close(self: *AccessPopup) void {
        self.open = false;
        self.scroll = 0;
        self.editing = null;
        self.input_len = 0;
        self.input_cursor = 0;
    }

    pub fn paste(self: *AccessPopup, text: []const u8) void {
        if (self.editing == null) return;
        paste_insert(&self.input_bytes, &self.input_len, &self.input_cursor, text);
    }
    /// Clears cached server settings (scalar layers, policy rules, and allowed hosts).
    /// Call on session switch and before applying a full access `settings/read` snapshot.
    pub fn clear_settings(self: *AccessPopup) void {
        self.policy_enabled_layers = .initFill(null);
        self.policy_default_layers = .initFill(null);
        self.sandbox_layers = .initFill(null);
        self.sandbox_level_layers = .initFill(null);
        self.sandbox_net_layers = .initFill(null);
        self.sandbox_bash_layers = .initFill(null);
        for (std.enums.values(wire.WriteScope)) |sc| {
            self.policy_scopes.getPtr(sc).clear(self.gpa);
            self.net_allow_scopes.getPtr(sc).clear(self.gpa);
        }
        self.clamp_selection();
    }

    pub fn input_text(self: *const AccessPopup) []const u8 {
        return self.input_bytes[0..self.input_len];
    }

    pub fn take_setting(self: *AccessPopup, setting: wire.SettingValue) void {
        const Known = enum {
            policy_enabled,
            policy_default,
            policy,
            sandbox,
            sandbox_level,
            sandbox_net,
            net_allow,
            sandbox_bash,
        };
        const which = std.meta.stringToEnum(Known, setting.key) orelse return;
        switch (which) {
            .policy_enabled => load_layers(
                PolicySwitch,
                &self.policy_enabled_layers,
                setting,
                parse_switch,
            ),
            .policy_default => load_layers(
                PolicyDefault,
                &self.policy_default_layers,
                setting,
                parse_policy_default,
            ),
            .sandbox => load_layers(
                PolicySwitch,
                &self.sandbox_layers,
                setting,
                parse_switch,
            ),
            .sandbox_level => load_layers(
                SandboxLevel,
                &self.sandbox_level_layers,
                setting,
                parse_sandbox_level,
            ),
            .sandbox_net => load_layers(
                SandboxNet,
                &self.sandbox_net_layers,
                setting,
                parse_sandbox_net,
            ),
            .sandbox_bash => load_layers(
                SandboxBash,
                &self.sandbox_bash_layers,
                setting,
                parse_sandbox_bash,
            ),
            .policy => {
                if (setting.chain.len > 0) {
                    for (std.enums.values(wire.WriteScope)) |sc| {
                        self.policy_scopes.getPtr(sc).clear(self.gpa);
                    }
                    for (setting.chain) |entry| {
                        if (entry.refused) continue;
                        const sc = write_scope_of_layer(entry.scope) orelse continue;
                        self.policy_scopes.getPtr(sc).load_value(self.gpa, entry.value);
                    }
                } else if (setting.scope) |layer| {
                    if (write_scope_of_layer(layer)) |sc| {
                        self.policy_scopes.getPtr(sc).load_value(self.gpa, setting.value);
                    }
                } else if (setting.value == .null) {
                    for (std.enums.values(wire.WriteScope)) |sc| {
                        self.policy_scopes.getPtr(sc).clear(self.gpa);
                    }
                }
            },
            .net_allow => {
                if (setting.chain.len > 0) {
                    self.net_allow_scopes.getPtr(.global).clear(self.gpa);
                    self.net_allow_scopes.getPtr(.project).clear(self.gpa);
                    for (setting.chain) |entry| {
                        if (entry.refused) continue;
                        const sc = write_scope_of_layer(entry.scope) orelse continue;
                        if (!allows_net_allow(sc)) continue;
                        self.net_allow_scopes.getPtr(sc).load_value(self.gpa, entry.value);
                    }
                } else if (setting.scope) |layer| {
                    if (write_scope_of_layer(layer)) |sc| {
                        if (allows_net_allow(sc)) {
                            self.net_allow_scopes.getPtr(sc).load_value(self.gpa, setting.value);
                        }
                    }
                } else if (setting.value == .null) {
                    self.net_allow_scopes.getPtr(.global).clear(self.gpa);
                    self.net_allow_scopes.getPtr(.project).clear(self.gpa);
                }
            },
        }
        self.clamp_selection();
    }

    pub fn apply_scalar(
        self: *AccessPopup,
        scope: wire.WriteScope,
        key: ScalarKey,
        value: ?[]const u8,
    ) void {
        const layer = Layer.from_wire(scope.layer());
        switch (key) {
            .policy_enabled => self.policy_enabled_layers.set(
                layer,
                if (value) |v| PolicySwitch.parse(v) else null,
            ),
            .policy_default => self.policy_default_layers.set(
                layer,
                if (value) |v| PolicyDefault.parse(v) else null,
            ),
            .sandbox => self.sandbox_layers.set(
                layer,
                if (value) |v| PolicySwitch.parse(v) else null,
            ),
            .sandbox_level => self.sandbox_level_layers.set(
                layer,
                if (value) |v| SandboxLevel.parse(v) else null,
            ),
            .sandbox_net => self.sandbox_net_layers.set(
                layer,
                if (value) |v| SandboxNet.parse(v) else null,
            ),
            .sandbox_bash => self.sandbox_bash_layers.set(
                layer,
                if (value) |v| SandboxBash.parse(v) else null,
            ),
        }
    }

    pub fn scoped_scalar_text(
        self: *const AccessPopup,
        scope: wire.WriteScope,
        key: ScalarKey,
    ) ?[]const u8 {
        const layer = Layer.from_wire(scope.layer());
        return switch (key) {
            .policy_enabled => if (self.policy_enabled_layers.get(layer)) |v|
                v.wire_str()
            else
                null,
            .policy_default => if (self.policy_default_layers.get(layer)) |v|
                v.wire_str()
            else
                null,
            .sandbox => if (self.sandbox_layers.get(layer)) |v| v.wire_str() else null,
            .sandbox_level => if (self.sandbox_level_layers.get(layer)) |v|
                v.wire_str()
            else
                null,
            .sandbox_net => if (self.sandbox_net_layers.get(layer)) |v| v.wire_str() else null,
            .sandbox_bash => if (self.sandbox_bash_layers.get(layer)) |v| v.wire_str() else null,
        };
    }

    pub fn combine_layers(self: *const AccessPopup) Effective {
        var eff: Effective = .{};

        for ([_]Layer{ .default, .global }) |layer| {
            if (self.policy_enabled_layers.get(layer)) |v| {
                eff.policy_enabled = v;
                eff.policy_enabled_from = layer;
            }
            if (self.policy_default_layers.get(layer)) |v| {
                eff.policy_default = v;
                eff.policy_default_from = layer;
            }
            if (self.sandbox_layers.get(layer)) |v| {
                eff.sandbox = v;
                eff.sandbox_from = layer;
            }
            if (self.sandbox_level_layers.get(layer)) |v| {
                eff.sandbox_level = v;
                eff.sandbox_level_from = layer;
            }
            if (self.sandbox_net_layers.get(layer)) |v| {
                eff.sandbox_net = v;
                eff.sandbox_net_from = layer;
            }
            if (self.sandbox_bash_layers.get(layer)) |v| {
                eff.sandbox_bash = v;
                eff.sandbox_bash_from = layer;
            }
        }
        // project_shared narrows only.
        if (self.policy_enabled_layers.get(.project_shared)) |v| {
            if (v == .on and eff.policy_enabled == .off) {
                eff.policy_enabled = .on;
                eff.policy_enabled_from = .project_shared;
            }
        }
        if (self.policy_default_layers.get(.project_shared)) |v| {
            if (v.strictness() < eff.policy_default.strictness()) {
                eff.policy_default = v;
                eff.policy_default_from = .project_shared;
            }
        }
        if (self.sandbox_layers.get(.project_shared)) |v| {
            if (v == .on and eff.sandbox == .off) {
                eff.sandbox = .on;
                eff.sandbox_from = .project_shared;
            }
        }
        if (self.sandbox_level_layers.get(.project_shared)) |v| {
            if (v.rank() > eff.sandbox_level.rank()) {
                eff.sandbox_level = v;
                eff.sandbox_level_from = .project_shared;
            }
        }
        if (self.sandbox_net_layers.get(.project_shared)) |v| {
            if (v.strictness() < eff.sandbox_net.strictness()) {
                eff.sandbox_net = v;
                eff.sandbox_net_from = .project_shared;
            }
        }
        if (self.sandbox_bash_layers.get(.project_shared)) |v| {
            if (v.strictness() < eff.sandbox_bash.strictness()) {
                eff.sandbox_bash = v;
                eff.sandbox_bash_from = .project_shared;
            }
        }
        for ([_]Layer{ .project, .session }) |layer| {
            if (self.policy_enabled_layers.get(layer)) |v| {
                eff.policy_enabled = v;
                eff.policy_enabled_from = layer;
            }
            if (self.policy_default_layers.get(layer)) |v| {
                eff.policy_default = v;
                eff.policy_default_from = layer;
            }
            if (self.sandbox_layers.get(layer)) |v| {
                eff.sandbox = v;
                eff.sandbox_from = layer;
            }
            if (self.sandbox_level_layers.get(layer)) |v| {
                eff.sandbox_level = v;
                eff.sandbox_level_from = layer;
            }
            if (self.sandbox_net_layers.get(layer)) |v| {
                eff.sandbox_net = v;
                eff.sandbox_net_from = layer;
            }
            if (self.sandbox_bash_layers.get(layer)) |v| {
                eff.sandbox_bash = v;
                eff.sandbox_bash_from = layer;
            }
        }
        return eff;
    }

    pub fn format_effective_banner(eff: Effective, buf: []u8) []const u8 {
        if (eff.policy_enabled == .off and eff.sandbox == .off) {
            return std.mem.print(
                buf,
                "Effective: Policy OFF · OS Sandbox OFF (fast default)",
                .{},
            ) catch "Effective: Policy OFF · OS Sandbox OFF (fast default)";
        }
        var pol_buf: [64]u8 = undefined;
        const pol_part = if (eff.policy_enabled == .on)
            std.mem.print(
                &pol_buf,
                "Policy ON ({s}, {s})",
                .{ eff.policy_default.wire_str(), eff.policy_enabled_from.label() },
            ) catch "Policy ON"
        else
            "Policy OFF";

        var sb_buf: [80]u8 = undefined;
        const sb_part = if (eff.sandbox == .on)
            std.mem.print(
                &sb_buf,
                "OS Sandbox ON ({s}, net {s}, {s})",
                .{
                    eff.sandbox_level.wire_str(),
                    eff.sandbox_net.wire_str(),
                    eff.sandbox_from.label(),
                },
            ) catch "OS Sandbox ON"
        else
            "OS Sandbox OFF";

        return std.mem.print(buf, "Effective: {s} · {s}", .{ pol_part, sb_part }) catch
            "Effective: custom access";
    }

    pub fn row_count(self: *const AccessPopup) u32 {
        var count: u32 = 1 + std.enums.values(ScalarKey).len;
        const policy_data = self.policy_scopes.getPtrConst(self.scope);
        for (std.enums.values(SimpleRuleList)) |kind| {
            count += 1 + @as(u32, @intCast(policy_data.items_of(kind).len));
        }
        count += 1; // net_allow_add (or scope note on session)
        if (allows_net_allow(self.scope)) {
            const hosts = self.net_allow_scopes.getPtrConst(self.scope).items.items;
            count += @as(u32, @intCast(hosts.len));
        }
        return count;
    }

    pub fn row_at(self: *const AccessPopup, target: u32) Row {
        if (target == 0) return .scope;
        var cursor: u32 = 1;
        const scalars = std.enums.values(ScalarKey);
        if (target < cursor + scalars.len) {
            return .{ .scalar = scalars[target - cursor] };
        }
        cursor += scalars.len;
        const policy_data = self.policy_scopes.getPtrConst(self.scope);
        for (std.enums.values(SimpleRuleList)) |kind| {
            if (target == cursor) return .{ .policy_add = kind };
            cursor += 1;
            const len: u32 = @intCast(policy_data.items_of(kind).len);
            if (target < cursor + len) {
                return .{ .policy_item = .{ .list = kind, .index = @intCast(target - cursor) } };
            }
            cursor += len;
        }
        if (target == cursor) return .net_allow_add;
        cursor += 1;
        return .{ .net_allow_item = @intCast(target - cursor) };
    }

    pub fn clamp_selection(self: *AccessPopup) void {
        const count = self.row_count();
        if (count == 0) {
            self.selected = 0;
        } else if (self.selected >= count) {
            self.selected = count - 1;
        }
    }

    pub fn handle_key(self: *AccessPopup, key: event.Key) Action {
        if (self.editing) |target| return self.handle_edit_key(target, key);
        switch (key.code) {
            .escape => {
                self.close();
                return .close;
            },
            .up => self.selected -|= 1,
            .down => self.selected = @min(self.selected + 1, self.row_count() -| 1),
            .tab => self.cycle_scope(key.mods.shift),
            .left, .right, .enter => {
                const row = self.row_at(self.selected);
                const reverse = key.code == .left;
                switch (row) {
                    .scope => self.cycle_scope(reverse),
                    .scalar => |skey| return self.step_scalar(skey, reverse),
                    .policy_add => |list| if (key.code == .enter) {
                        self.start_edit(.{ .policy_rule = list });
                    },
                    .net_allow_add => if (key.code == .enter and allows_net_allow(self.scope)) {
                        self.start_edit(.net_allow);
                    },
                    .policy_item, .net_allow_item => {},
                }
            },
            .backspace, .delete => return self.handle_remove_or_reset(),
            .codepoint => {
                if (key.mods.ctrl or key.mods.alt or key.mods.super) return .none;
                switch (key.codepoint) {
                    'q' => {
                        self.close();
                        return .close;
                    },
                    'k' => self.selected -|= 1,
                    'j' => self.selected = @min(self.selected + 1, self.row_count() -| 1),
                    ' ' => {
                        const row = self.row_at(self.selected);
                        switch (row) {
                            .scope => self.cycle_scope(false),
                            .scalar => |skey| return self.step_scalar(skey, false),
                            else => {},
                        }
                    },
                    'a' => {
                        const row = self.row_at(self.selected);
                        switch (row) {
                            .policy_add => |list| self.start_edit(.{ .policy_rule = list }),
                            .policy_item => |it| self.start_edit(.{ .policy_rule = it.list }),
                            .net_allow_add, .net_allow_item => if (allows_net_allow(self.scope)) {
                                self.start_edit(.net_allow);
                            },
                            else => {},
                        }
                    },
                    'x', 'd', 'r' => return self.handle_remove_or_reset(),
                    else => {},
                }
            },
            else => {},
        }
        return .none;
    }

    fn cycle_scope(self: *AccessPopup, reverse: bool) void {
        self.scope = switch (self.scope) {
            .global => if (reverse) .session else .project,
            .project => if (reverse) .global else .session,
            .session => if (reverse) .project else .global,
        };
        self.scroll = 0;
        self.clamp_selection();
    }

    fn start_edit(self: *AccessPopup, target: EditTarget) void {
        self.editing = target;
        self.input_len = 0;
        self.input_cursor = 0;
    }

    fn handle_remove_or_reset(self: *AccessPopup) Action {
        return switch (self.row_at(self.selected)) {
            .scalar => |skey| .{ .write_scalar = .{
                .scope = self.scope,
                .key = skey,
                .value = null,
            } },
            .policy_item => |it| .{ .remove_policy_rule = .{
                .scope = self.scope,
                .list = it.list,
                .index = it.index,
            } },
            .net_allow_item => |idx| if (allows_net_allow(self.scope))
                .{ .remove_net_allow = .{ .scope = self.scope, .index = idx } }
            else
                .none,
            else => .none,
        };
    }

    pub fn step_scalar(self: *const AccessPopup, key: ScalarKey, reverse: bool) Action {
        const cur = self.scoped_scalar_text(self.scope, key);
        const choices: []const []const u8 = switch (key) {
            .policy_enabled, .sandbox => &.{ "off", "on" },
            .policy_default => &.{ "ask", "deny" },
            .sandbox_level => &.{
                "off",
                "floor_state",
                "floor_secrets",
                "floor_startup",
                "open",
                "standard",
                "guarded",
                "locked",
            },
            .sandbox_net => &.{ "off", "localhost", "allowlist", "on" },
            .sandbox_bash => &.{ "ask", "read", "all" },
        };
        // Ring: 0 = inherit (null), 1..choices.len = choices[i - 1].
        const total = choices.len + 1;
        var pos: usize = 0;
        if (cur) |val| {
            for (choices, 0..) |c, idx| {
                if (std.mem.eql(u8, c, val)) {
                    pos = idx + 1;
                    break;
                }
            }
        }
        const next_pos = if (reverse)
            (if (pos == 0) total - 1 else pos - 1)
        else
            (pos + 1) % total;
        const next_val: ?[]const u8 = if (next_pos == 0) null else choices[next_pos - 1];
        return .{ .write_scalar = .{
            .scope = self.scope,
            .key = key,
            .value = next_val,
        } };
    }

    fn handle_edit_key(self: *AccessPopup, target: EditTarget, key: event.Key) Action {
        switch (key.code) {
            .escape => {
                self.editing = null;
                self.input_len = 0;
                self.input_cursor = 0;
                return .none;
            },
            .enter => {
                const text_opt = RuleText.init(self.input_text());
                self.editing = null;
                self.input_len = 0;
                self.input_cursor = 0;
                const text = text_opt orelse return .none;
                return switch (target) {
                    .policy_rule => |list| .{ .add_policy_rule = .{
                        .scope = self.scope,
                        .list = list,
                        .text = text,
                    } },
                    .net_allow => if (allows_net_allow(self.scope))
                        .{ .add_net_allow = .{ .scope = self.scope, .host = text } }
                    else
                        .none,
                };
            },
            .left => self.input_cursor = prev_utf8(&self.input_bytes, self.input_cursor),
            .right => self.input_cursor = next_utf8(
                &self.input_bytes,
                self.input_len,
                self.input_cursor,
            ),
            .home => self.input_cursor = 0,
            .end => self.input_cursor = self.input_len,
            .backspace => {
                if (self.input_cursor > 0) {
                    const prev = prev_utf8(self.input_bytes[0..self.input_len], self.input_cursor);
                    const removed = self.input_cursor - prev;
                    std.mem.copyForwards(
                        u8,
                        self.input_bytes[prev .. self.input_len - removed],
                        self.input_bytes[self.input_cursor..self.input_len],
                    );
                    self.input_len -= removed;
                    self.input_cursor = prev;
                }
            },
            .delete => {
                if (self.input_cursor < self.input_len) {
                    const next = next_utf8(&self.input_bytes, self.input_len, self.input_cursor);
                    const removed = next - self.input_cursor;
                    std.mem.copyForwards(
                        u8,
                        self.input_bytes[self.input_cursor .. self.input_len - removed],
                        self.input_bytes[next..self.input_len],
                    );
                    self.input_len -= removed;
                }
            },
            .codepoint => {
                if (key.mods.ctrl or key.mods.alt or key.mods.super) return .none;
                if (key.codepoint < 0x20) return .none;
                var utf8: [4]u8 = undefined;
                const encoded = std.unicode.utf8Encode(key.codepoint, &utf8) catch return .none;
                if (self.input_len + encoded > INPUT_BYTES_MAX) return .none;
                std.mem.copyBackwards(
                    u8,
                    self.input_bytes[self.input_cursor + encoded .. self.input_len + encoded],
                    self.input_bytes[self.input_cursor..self.input_len],
                );
                @memcpy(self.input_bytes[self.input_cursor..][0..encoded], utf8[0..encoded]);
                self.input_len += @intCast(encoded);
                self.input_cursor += @intCast(encoded);
            },
            else => {},
        }
        return .none;
    }

    fn load_layers(
        comptime T: type,
        target: *std.EnumArray(Layer, ?T),
        setting: wire.SettingValue,
        parse_fn: fn (wire.Value) ?T,
    ) void {
        if (setting.chain.len > 0) {
            target.* = .initFill(null);
            for (setting.chain) |entry| {
                if (entry.refused) continue;
                target.set(Layer.from_wire(entry.scope), parse_fn(entry.value));
            }
        } else if (setting.scope) |scope| {
            target.set(Layer.from_wire(scope), parse_fn(setting.value));
        }
    }

    fn parse_switch(val: wire.Value) ?PolicySwitch {
        return switch (val) {
            .string => |s| PolicySwitch.parse(s),
            .bool => |b| if (b) .on else .off,
            else => null,
        };
    }

    fn parse_policy_default(val: wire.Value) ?PolicyDefault {
        return switch (val) {
            .string => |s| PolicyDefault.parse(s),
            else => null,
        };
    }

    fn parse_sandbox_level(val: wire.Value) ?SandboxLevel {
        return switch (val) {
            .string => |s| SandboxLevel.parse(s),
            else => null,
        };
    }

    fn parse_sandbox_net(val: wire.Value) ?SandboxNet {
        return switch (val) {
            .string => |s| SandboxNet.parse(s),
            else => null,
        };
    }

    fn parse_sandbox_bash(val: wire.Value) ?SandboxBash {
        return switch (val) {
            .string => |s| SandboxBash.parse(s),
            else => null,
        };
    }
};

/// Closed set of tabs for the unified TUI `/settings` & `/access` overlay.
pub const SettingsTab = enum(u8) {
    general,
    model,
    policy,
    sandbox,
    account,

    pub const COUNT: u8 = @intCast(std.enums.values(SettingsTab).len);

    pub fn number(tab: SettingsTab) u8 {
        return @as(u8, @backingInt(tab)) + 1;
    }

    pub fn label(tab: SettingsTab) []const u8 {
        return switch (tab) {
            .general => "General",
            .model => "Model",
            .policy => "Policy",
            .sandbox => "Sandbox",
            .account => "Account",
        };
    }

    pub fn short_label(tab: SettingsTab) []const u8 {
        return switch (tab) {
            .general => "Gen",
            .model => "Mod",
            .policy => "Pol",
            .sandbox => "Sbx",
            .account => "Acc",
        };
    }

    pub fn next(tab: SettingsTab) SettingsTab {
        return switch (tab) {
            .general => .model,
            .model => .policy,
            .policy => .sandbox,
            .sandbox => .account,
            .account => .general,
        };
    }

    pub fn prev(tab: SettingsTab) SettingsTab {
        return switch (tab) {
            .general => .account,
            .model => .general,
            .policy => .model,
            .sandbox => .policy,
            .account => .sandbox,
        };
    }

    pub fn from_digit(ch: u8) ?SettingsTab {
        return switch (ch) {
            '1' => .general,
            '2' => .model,
            '3' => .policy,
            '4' => .sandbox,
            '5' => .account,
            else => null,
        };
    }
};

/// Unified keyboard-first tabbed Settings overlay (`/settings` and `/access`).
/// Absorbs Policy & OS Sandbox controls from `AccessPopup` plus General, Model, and Account/Auth.
pub const SettingsOverlay = struct {
    pub const INPUT_BYTES_MAX: u16 = 512;
    pub const PROVIDERS_MAX: u8 = 32;

    pub const EffortEscalate = enum(u8) {
        off,
        on,
        force,

        pub fn parse(text: []const u8) ?EffortEscalate {
            return std.meta.stringToEnum(EffortEscalate, text);
        }

        pub fn wire_str(val: EffortEscalate) []const u8 {
            return @tagName(val);
        }

        pub fn next(val: EffortEscalate) EffortEscalate {
            return switch (val) {
                .off => .on,
                .on => .force,
                .force => .off,
            };
        }
    };

    pub const ThinkingDisplay = enum(u8) {
        omitted,
        summarized,
        updates,

        pub fn parse(text: []const u8) ?ThinkingDisplay {
            return std.meta.stringToEnum(ThinkingDisplay, text);
        }

        pub fn wire_str(val: ThinkingDisplay) []const u8 {
            return @tagName(val);
        }

        pub fn next(val: ThinkingDisplay) ThinkingDisplay {
            return switch (val) {
                .omitted => .summarized,
                .summarized => .updates,
                .updates => .omitted,
            };
        }
    };

    pub const KeepAwake = enum(u8) {
        when_working,
        never,

        pub fn parse(text: []const u8) ?KeepAwake {
            return std.meta.stringToEnum(KeepAwake, text);
        }

        pub fn wire_str(val: KeepAwake) []const u8 {
            return @tagName(val);
        }

        pub fn next(val: KeepAwake) KeepAwake {
            return switch (val) {
                .when_working => .never,
                .never => .when_working,
            };
        }
    };

    pub const SessionStart = enum(u8) {
        launch_folder,
        git_root,

        pub fn parse(text: []const u8) ?SessionStart {
            return std.meta.stringToEnum(SessionStart, text);
        }

        pub fn wire_str(val: SessionStart) []const u8 {
            return @tagName(val);
        }

        pub fn next(val: SessionStart) SessionStart {
            return switch (val) {
                .launch_folder => .git_root,
                .git_root => .launch_folder,
            };
        }
    };

    pub const GrammarOffer = enum(u8) {
        ask,
        never,

        pub fn parse(text: []const u8) ?GrammarOffer {
            return std.meta.stringToEnum(GrammarOffer, text);
        }

        pub fn wire_str(val: GrammarOffer) []const u8 {
            return @tagName(val);
        }

        pub fn next(val: GrammarOffer) GrammarOffer {
            return switch (val) {
                .ask => .never,
                .never => .ask,
            };
        }
    };

    pub const GeneralRow = enum(u8) {
        mode,
        theme,
        thinking,
        show_thinking,
        tools_expanded,
        codemode_stream,
        search,
        test_reuse,
        keep_awake,
        session_start,
        grammar_offer,

        pub fn label(row: GeneralRow) []const u8 {
            return switch (row) {
                .mode => "Access mode",
                .theme => "Theme",
                .thinking => "Thinking effort",
                .show_thinking => "Show thinking",
                .tools_expanded => "Tool output",
                .codemode_stream => "Codemode stream",
                .search => "Search backend",
                .test_reuse => "Test reuse",
                .keep_awake => "Keep awake",
                .session_start => "Session start",
                .grammar_offer => "Grammar offer",
            };
        }
    };

    pub const ModelRow = enum(u8) {
        model,
        provider,
        thinking,
        thinking_display,
        effort_escalate,
        fast_mode,
        tools_mode,
        codemode_preferred,
        fallback,

        pub fn label(row: ModelRow) []const u8 {
            return switch (row) {
                .model => "Model",
                .thinking_display => "Thinking display",
                .provider => "Provider",
                .thinking => "Thinking effort",
                .effort_escalate => "Effort escalate",
                .fast_mode => "Fast mode",
                .tools_mode => "Tools mode",
                .codemode_preferred => "Prefer codemode",
                .fallback => "Fallback model",
            };
        }
    };

    pub const AccountRow = union(enum) {
        active_login,
        active_logout,
        refresh,
        provider: u8,
        claude_info,
    };

    pub const Row = union(enum) {
        general: GeneralRow,
        model: ModelRow,
        scope,
        scalar: AccessPopup.ScalarKey,
        deny_cap: AccessPopup.Capability,
        policy_add: AccessPopup.SimpleRuleList,
        policy_item: struct { list: AccessPopup.SimpleRuleList, index: u16 },
        net_allow_add,
        net_allow_item: u16,
        account: AccountRow,
    };

    pub const EditTarget = union(enum) {
        policy_rule: AccessPopup.SimpleRuleList,
        net_allow,
        provider_key: u8,

        pub fn is_secret(target: EditTarget) bool {
            return switch (target) {
                .provider_key => true,
                .policy_rule, .net_allow => false,
            };
        }
    };

    pub const KeyText = struct {
        bytes: [INPUT_BYTES_MAX]u8 = undefined,
        len: u16 = 0,

        pub fn slice(self: *const KeyText) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn init(raw: []const u8) ?KeyText {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0 or trimmed.len > INPUT_BYTES_MAX) return null;
            var out: KeyText = .{ .len = @intCast(trimmed.len) };
            @memcpy(out.bytes[0..trimmed.len], trimmed);
            return out;
        }
    };

    pub const Action = union(enum) {
        none,
        close,
        tab_changed: SettingsTab,
        open_model_picker,
        toggle_show_thinking,
        toggle_tools_expanded,
        cycle_general: GeneralRow,
        cycle_model: ModelRow,
        clear_fallback,
        write_access_scalar: struct {
            scope: wire.WriteScope,
            key: AccessPopup.ScalarKey,
            value: ?[]const u8,
        },
        toggle_deny_cap: struct {
            scope: wire.WriteScope,
            cap: AccessPopup.Capability,
        },
        add_policy_rule: struct {
            scope: wire.WriteScope,
            list: AccessPopup.SimpleRuleList,
            text: AccessPopup.RuleText,
        },
        remove_policy_rule: struct {
            scope: wire.WriteScope,
            list: AccessPopup.SimpleRuleList,
            index: u16,
        },
        add_net_allow: struct {
            scope: wire.WriteScope,
            host: AccessPopup.RuleText,
        },
        remove_net_allow: struct {
            scope: wire.WriteScope,
            index: u16,
        },
        signin: struct {
            /// null = active provider of current model.
            provider_index: ?u8 = null,
            action: wire.SigninAction,
        },
        set_provider_key: struct {
            provider_index: u8,
            key: KeyText,
        },
        remove_provider_key: u8,
        refresh_providers,
    };

    pub const GeneralState = struct {
        mode_layer: AccessPopup.Layer = .default,
        theme_layer: AccessPopup.Layer = .default,
        thinking_layer: AccessPopup.Layer = .default,
        model_layer: AccessPopup.Layer = .default,
        tools_mode_layer: AccessPopup.Layer = .default,
        codemode_stream_layer: AccessPopup.Layer = .default,
        search_layer: AccessPopup.Layer = .default,
        codemode_preferred: bool = true,
        codemode_preferred_layer: AccessPopup.Layer = .default,
        effort_escalate: EffortEscalate = .off,
        effort_escalate_layer: AccessPopup.Layer = .default,
        fast_mode: bool = false,
        fast_mode_layer: AccessPopup.Layer = .default,
        thinking_display: ThinkingDisplay = .omitted,
        thinking_display_layer: AccessPopup.Layer = .default,
        test_reuse: AccessPopup.PolicySwitch = .on,
        test_reuse_layer: AccessPopup.Layer = .default,
        keep_awake: KeepAwake = .when_working,
        keep_awake_layer: AccessPopup.Layer = .default,
        session_start: SessionStart = .launch_folder,
        session_start_layer: AccessPopup.Layer = .default,
        grammar_offer: GrammarOffer = .ask,
        grammar_offer_layer: AccessPopup.Layer = .default,
        fallback_bytes: [128]u8 = @splat(0),
        fallback_len: u8 = 0,
        fallback_layer: AccessPopup.Layer = .default,

        pub fn fallback(self: *const GeneralState) []const u8 {
            return self.fallback_bytes[0..self.fallback_len];
        }

        pub fn set_fallback(self: *GeneralState, text: []const u8, layer: AccessPopup.Layer) void {
            const len: u8 = @intCast(@min(text.len, self.fallback_bytes.len));
            @memcpy(self.fallback_bytes[0..len], text[0..len]);
            self.fallback_len = len;
            self.fallback_layer = layer;
        }
    };

    pub const ProviderEntry = struct {
        id_bytes: [48]u8 = @splat(0),
        id_len: u8 = 0,
        name_bytes: [64]u8 = @splat(0),
        name_len: u8 = 0,
        key_env_bytes: [64]u8 = @splat(0),
        key_env_len: u8 = 0,
        key: wire.KeySource = .none,
        sign_in: bool = false,
        verify: bool = false,

        pub fn id(self: *const ProviderEntry) []const u8 {
            return self.id_bytes[0..self.id_len];
        }

        pub fn name(self: *const ProviderEntry) []const u8 {
            return if (self.name_len > 0) self.name_bytes[0..self.name_len] else self.id();
        }

        pub fn key_env(self: *const ProviderEntry) []const u8 {
            return self.key_env_bytes[0..self.key_env_len];
        }

        pub fn status_label(self: *const ProviderEntry) []const u8 {
            return switch (self.key) {
                .shell => "key (shell)",
                .file => if (self.sign_in) "signed in" else "key (env file)",
                .none => if (self.sign_in) "signed out" else "no key",
            };
        }
    };

    pub const ClaudeState = struct {
        known: bool = false,
        logged_in: bool = false,
        plan_bytes: [48]u8 = @splat(0),
        plan_len: u8 = 0,
        email_bytes: [96]u8 = @splat(0),
        email_len: u8 = 0,

        pub fn plan(self: *const ClaudeState) []const u8 {
            return self.plan_bytes[0..self.plan_len];
        }

        pub fn email(self: *const ClaudeState) []const u8 {
            return self.email_bytes[0..self.email_len];
        }
    };

    pub const ProvidersState = struct {
        loaded: bool = false,
        entries: [PROVIDERS_MAX]ProviderEntry = @splat(.{}),
        count: u8 = 0,
        env_file_bytes: [256]u8 = @splat(0),
        env_file_len: u16 = 0,
        signin_phase: wire.SigninPhase = .none,
        signin_message_bytes: [256]u8 = @splat(0),
        signin_message_len: u16 = 0,
        claude: ClaudeState = .{},

        pub fn env_file(self: *const ProvidersState) []const u8 {
            return self.env_file_bytes[0..self.env_file_len];
        }

        pub fn signin_message(self: *const ProvidersState) []const u8 {
            return self.signin_message_bytes[0..self.signin_message_len];
        }

        pub fn find(self: *const ProvidersState, provider_id: []const u8) ?*const ProviderEntry {
            for (self.entries[0..self.count]) |*entry| {
                if (std.mem.eql(u8, entry.id(), provider_id)) return entry;
            }
            return null;
        }

        pub fn load(self: *ProvidersState, result: wire.ProvidersResult) void {
            self.loaded = true;
            const n: u8 = @intCast(@min(result.providers.len, PROVIDERS_MAX));
            self.count = n;
            for (result.providers[0..n], 0..) |src, i| {
                var dst: ProviderEntry = .{
                    .key = src.key,
                    .sign_in = src.sign_in,
                    .verify = src.verify,
                };
                copy_bounded_u8(&dst.id_bytes, &dst.id_len, src.id);
                copy_bounded_u8(&dst.name_bytes, &dst.name_len, src.name);
                copy_bounded_u8(&dst.key_env_bytes, &dst.key_env_len, src.key_env);
                self.entries[i] = dst;
            }
            copy_bounded_u16(&self.env_file_bytes, &self.env_file_len, result.env_file);
            self.signin_phase = result.signin.phase;
            const msg = if (result.signin.message.len > 0)
                result.signin.message
            else
                result.message;
            copy_bounded_u16(&self.signin_message_bytes, &self.signin_message_len, msg);
            if (result.claude.known) {
                self.claude.known = true;
                self.claude.logged_in = result.claude.logged_in;
                copy_bounded_u8(&self.claude.plan_bytes, &self.claude.plan_len, result.claude.plan);
                copy_bounded_u8(
                    &self.claude.email_bytes,
                    &self.claude.email_len,
                    result.claude.email,
                );
            }
        }
    };

    const POLICY_SCALARS = [_]AccessPopup.ScalarKey{ .policy_enabled, .policy_default };
    const SANDBOX_SCALARS = [_]AccessPopup.ScalarKey{
        .sandbox,
        .sandbox_level,
        .sandbox_net,
        .sandbox_bash,
    };

    open: bool = false,
    tab: SettingsTab = .general,
    selected: std.EnumArray(SettingsTab, u32) = .initFill(0),
    scroll: std.EnumArray(SettingsTab, u32) = .initFill(0),
    editing: ?EditTarget = null,
    input_bytes: [INPUT_BYTES_MAX]u8 = @splat(0),
    input_len: u16 = 0,
    input_cursor: u16 = 0,
    general: GeneralState = .{},
    access: AccessPopup,
    providers: ProvidersState = .{},

    pub fn init(gpa: Allocator) SettingsOverlay {
        return .{ .access = .init(gpa) };
    }

    pub fn deinit(self: *SettingsOverlay) void {
        self.access.deinit();
        self.* = undefined;
    }

    pub fn show(self: *SettingsOverlay, tab: SettingsTab) void {
        self.open = true;
        self.tab = tab;
        self.editing = null;
        self.input_len = 0;
        self.input_cursor = 0;
        self.clamp_selection();
    }

    pub fn show_row(self: *SettingsOverlay, tab: SettingsTab, row: u32) void {
        self.show(tab);
        self.selected.set(tab, row);
        self.clamp_selection();
    }

    pub fn close(self: *SettingsOverlay) void {
        self.open = false;
        self.editing = null;
        self.input_len = 0;
        self.input_cursor = 0;
    }

    pub fn clear_settings(self: *SettingsOverlay) void {
        self.general = .{};
        self.access.clear_settings();
        self.clamp_selection();
    }

    pub fn clear_providers(self: *SettingsOverlay) void {
        self.providers = .{};
        self.clamp_selection();
    }

    pub fn input_text(self: *const SettingsOverlay) []const u8 {
        return self.input_bytes[0..self.input_len];
    }

    pub fn paste(self: *SettingsOverlay, text: []const u8) void {
        if (self.editing == null) return;
        paste_insert(&self.input_bytes, &self.input_len, &self.input_cursor, text);
    }

    pub fn current_selected(self: *const SettingsOverlay) u32 {
        return self.selected.get(self.tab);
    }

    pub fn current_scroll_ptr(self: *SettingsOverlay) *u32 {
        return self.scroll.getPtr(self.tab);
    }

    pub fn take_setting(self: *SettingsOverlay, setting: wire.SettingValue) void {
        self.access.take_setting(setting);
        const eff_layer = effective_layer_of(setting);
        const Known = enum {
            mode,
            theme,
            thinking,
            model,
            fallback,
            tools_mode,
            thinking_display,
            codemode_stream,
            codemode_preferred,
            effort_escalate,
            fast_mode,
            search,
            test_reuse,
            keep_awake,
            session_start,
            grammar_offer,
        };
        const which = std.meta.stringToEnum(Known, setting.key) orelse return;
        switch (which) {
            .mode => self.general.mode_layer = eff_layer,
            .theme => self.general.theme_layer = eff_layer,
            .thinking => self.general.thinking_layer = eff_layer,
            .model => self.general.model_layer = eff_layer,
            .tools_mode => self.general.tools_mode_layer = eff_layer,
            .codemode_stream => self.general.codemode_stream_layer = eff_layer,
            .search => self.general.search_layer = eff_layer,
            .fallback => switch (setting.value) {
                .string => |s| self.general.set_fallback(s, eff_layer),
                .null => self.general.set_fallback("", .default),
                else => {},
            },
            .codemode_preferred => switch (setting.value) {
                .bool => |b| {
                    self.general.codemode_preferred = b;
                    self.general.codemode_preferred_layer = eff_layer;
                },
                else => {},
            },
            .effort_escalate => if (setting.value == .string) {
                if (EffortEscalate.parse(setting.value.string)) |v| {
                    self.general.effort_escalate = v;
                    self.general.effort_escalate_layer = eff_layer;
                }
            },
            .fast_mode => switch (setting.value) {
                .bool => |b| {
                    self.general.fast_mode = b;
                    self.general.fast_mode_layer = eff_layer;
                },
                else => {},
            },
            .thinking_display => if (setting.value == .string) {
                if (ThinkingDisplay.parse(setting.value.string)) |v| {
                    self.general.thinking_display = v;
                    self.general.thinking_display_layer = eff_layer;
                }
            },
            .test_reuse => if (setting.value == .string) {
                if (AccessPopup.PolicySwitch.parse(setting.value.string)) |v| {
                    self.general.test_reuse = v;
                    self.general.test_reuse_layer = eff_layer;
                }
            },
            .keep_awake => if (setting.value == .string) {
                if (KeepAwake.parse(setting.value.string)) |v| {
                    self.general.keep_awake = v;
                    self.general.keep_awake_layer = eff_layer;
                }
            },
            .session_start => if (setting.value == .string) {
                if (SessionStart.parse(setting.value.string)) |v| {
                    self.general.session_start = v;
                    self.general.session_start_layer = eff_layer;
                }
            },
            .grammar_offer => if (setting.value == .string) {
                if (GrammarOffer.parse(setting.value.string)) |v| {
                    self.general.grammar_offer = v;
                    self.general.grammar_offer_layer = eff_layer;
                }
            },
        }
    }

    pub fn row_count(self: *const SettingsOverlay) u32 {
        return switch (self.tab) {
            .general => @intCast(std.enums.values(GeneralRow).len),
            .model => @intCast(std.enums.values(ModelRow).len),
            .policy => blk: {
                var count: u32 = 1 + POLICY_SCALARS.len +
                    @as(u32, @intCast(std.enums.values(AccessPopup.Capability).len));
                const policy_data = self.access.policy_scopes.getPtrConst(self.access.scope);
                for (std.enums.values(AccessPopup.SimpleRuleList)) |kind| {
                    count += 1 + @as(u32, @intCast(policy_data.items_of(kind).len));
                }
                break :blk count;
            },
            .sandbox => blk: {
                var count: u32 = 1 + SANDBOX_SCALARS.len + 1;
                if (AccessPopup.allows_net_allow(self.access.scope)) {
                    const hosts = self.access.net_allow_scopes.getPtrConst(
                        self.access.scope,
                    ).items.items;
                    count += @as(u32, @intCast(hosts.len));
                }
                break :blk count;
            },
            .account => 3 + @as(u32, self.providers.count) +
                @as(u32, @intFromBool(self.providers.claude.known)),
        };
    }

    pub fn row_at(self: *const SettingsOverlay, target: u32) Row {
        switch (self.tab) {
            .general => {
                const rows = std.enums.values(GeneralRow);
                return .{ .general = rows[@min(target, rows.len - 1)] };
            },
            .model => {
                const rows = std.enums.values(ModelRow);
                return .{ .model = rows[@min(target, rows.len - 1)] };
            },
            .policy => {
                if (target == 0) return .scope;
                var cursor: u32 = 1;
                if (target < cursor + POLICY_SCALARS.len) {
                    return .{ .scalar = POLICY_SCALARS[target - cursor] };
                }
                cursor += POLICY_SCALARS.len;
                const caps = std.enums.values(AccessPopup.Capability);
                if (target < cursor + caps.len) {
                    return .{ .deny_cap = caps[target - cursor] };
                }
                cursor += caps.len;
                const policy_data = self.access.policy_scopes.getPtrConst(self.access.scope);
                for (std.enums.values(AccessPopup.SimpleRuleList)) |kind| {
                    if (target == cursor) return .{ .policy_add = kind };
                    cursor += 1;
                    const items = policy_data.items_of(kind);
                    if (target < cursor + items.len) {
                        return .{ .policy_item = .{
                            .list = kind,
                            .index = @intCast(target - cursor),
                        } };
                    }
                    cursor += @intCast(items.len);
                }
                return .{ .policy_add = .deny_net };
            },
            .sandbox => {
                if (target == 0) return .scope;
                var cursor: u32 = 1;
                if (target < cursor + SANDBOX_SCALARS.len) {
                    return .{ .scalar = SANDBOX_SCALARS[target - cursor] };
                }
                cursor += SANDBOX_SCALARS.len;
                if (target == cursor) return .net_allow_add;
                cursor += 1;
                return .{ .net_allow_item = @intCast(target - cursor) };
            },
            .account => {
                if (target == 0) return .{ .account = .active_login };
                if (target == 1) return .{ .account = .active_logout };
                if (target == 2) return .{ .account = .refresh };
                const idx = target - 3;
                if (idx < self.providers.count) {
                    return .{ .account = .{ .provider = @intCast(idx) } };
                }
                return .{ .account = .claude_info };
            },
        }
    }

    pub fn clamp_selection(self: *SettingsOverlay) void {
        const total = self.row_count();
        const sel = self.selected.getPtr(self.tab);
        if (total == 0) {
            sel.* = 0;
        } else if (sel.* >= total) {
            sel.* = total - 1;
        }
    }

    pub fn switch_tab(self: *SettingsOverlay, next_tab: SettingsTab) Action {
        self.editing = null;
        self.input_len = 0;
        self.input_cursor = 0;
        if (self.tab == next_tab) return .none;
        self.tab = next_tab;
        self.clamp_selection();
        return .{ .tab_changed = next_tab };
    }

    pub fn scroll_wheel(self: *SettingsOverlay, delta: i32, page_rows: u32) void {
        if (self.editing != null) return;
        const total = self.row_count();
        if (total == 0) return;
        const sel = self.selected.getPtr(self.tab);
        const scroll = self.scroll.getPtr(self.tab);
        scroll_list(scroll, sel, total, page_rows, delta);
    }

    pub fn activate_at(self: *SettingsOverlay, row_index: u32, login_pending: bool) Action {
        self.editing = null;
        self.input_len = 0;
        self.input_cursor = 0;
        const total = self.row_count();
        if (row_index >= total) return .none;
        self.selected.set(self.tab, row_index);
        return self.activate_row(login_pending);
    }

    pub fn handle_key(
        self: *SettingsOverlay,
        key: event.Key,
        page_rows: u32,
        login_pending: bool,
    ) Action {
        if (self.editing) |target| return self.handle_edit_key(target, key);
        const total = self.row_count();
        const sel = self.selected.getPtr(self.tab);

        switch (key.code) {
            .escape => {
                self.close();
                return .close;
            },
            .tab => return self.switch_tab(
                if (key.mods.shift) self.tab.prev() else self.tab.next(),
            ),
            .left => return self.switch_tab(self.tab.prev()),
            .right => return self.switch_tab(self.tab.next()),
            .up => {
                sel.* -|= 1;
                return .none;
            },
            .down => {
                if (total > 0) sel.* = @min(sel.* + 1, total - 1);
                return .none;
            },
            .page_up => {
                sel.* -|= @max(1, page_rows);
                return .none;
            },
            .page_down => {
                if (total > 0) sel.* = @min(sel.* +| @max(1, page_rows), total - 1);
                return .none;
            },
            .enter => return self.activate_row(login_pending),
            .backspace, .delete => return self.handle_remove_or_reset(),
            .codepoint => if (!key.mods.ctrl and !key.mods.alt and !key.mods.super) {
                const cp = key.codepoint;
                if (cp >= '1' and cp <= '5') {
                    if (SettingsTab.from_digit(@intCast(cp))) |next_tab| {
                        return self.switch_tab(next_tab);
                    }
                }
                switch (cp) {
                    ' ' => return self.activate_row(login_pending),
                    'j' => {
                        if (total > 0) sel.* = @min(sel.* + 1, total - 1);
                        return .none;
                    },
                    'k' => {
                        sel.* -|= 1;
                        return .none;
                    },
                    's', 'S' => {
                        if (self.tab == .policy or self.tab == .sandbox) {
                            self.cycle_scope(cp == 'S');
                        }
                        return .none;
                    },
                    'a' => {
                        switch (self.row_at(sel.*)) {
                            .policy_add => |list| self.start_edit(.{ .policy_rule = list }),
                            .policy_item => |it| self.start_edit(.{ .policy_rule = it.list }),
                            .net_allow_add, .net_allow_item => {
                                if (AccessPopup.allows_net_allow(self.access.scope)) {
                                    self.start_edit(.net_allow);
                                }
                            },
                            else => {},
                        }
                        return .none;
                    },
                    'r' => {
                        if (self.tab == .account) return .refresh_providers;
                        return self.handle_remove_or_reset();
                    },
                    'x' => return self.handle_remove_or_reset(),
                    else => return .none,
                }
            },
            else => return .none,
        }
        return .none;
    }

    fn cycle_scope(self: *SettingsOverlay, reverse: bool) void {
        self.access.scope = switch (self.access.scope) {
            .global => if (reverse) .session else .project,
            .project => if (reverse) .global else .session,
            .session => if (reverse) .project else .global,
        };
        self.clamp_selection();
    }

    fn start_edit(self: *SettingsOverlay, target: EditTarget) void {
        self.editing = target;
        self.input_len = 0;
        self.input_cursor = 0;
    }

    fn activate_row(self: *SettingsOverlay, login_pending: bool) Action {
        const row = self.row_at(self.selected.get(self.tab));
        return switch (row) {
            .general => |g| switch (g) {
                .show_thinking => .toggle_show_thinking,
                .tools_expanded => .toggle_tools_expanded,
                else => .{ .cycle_general = g },
            },
            .model => |m| switch (m) {
                .model => .open_model_picker,
                .provider => self.switch_tab(.account),
                .fallback => .none,
                else => .{ .cycle_model = m },
            },
            .scope => {
                self.cycle_scope(false);
                return .none;
            },
            .scalar => |skey| switch (self.access.step_scalar(skey, false)) {
                .write_scalar => |ws| .{ .write_access_scalar = .{
                    .scope = ws.scope,
                    .key = ws.key,
                    .value = ws.value,
                } },
                else => .none,
            },
            .deny_cap => |cap| .{ .toggle_deny_cap = .{
                .scope = self.access.scope,
                .cap = cap,
            } },
            .policy_add => |list| {
                self.start_edit(.{ .policy_rule = list });
                return .none;
            },
            .policy_item => |it| {
                self.start_edit(.{ .policy_rule = it.list });
                return .none;
            },
            .net_allow_add, .net_allow_item => {
                if (AccessPopup.allows_net_allow(self.access.scope)) {
                    self.start_edit(.net_allow);
                }
                return .none;
            },
            .account => |acct| switch (acct) {
                .active_login => .{ .signin = .{
                    .provider_index = null,
                    .action = if (login_pending) .cancel else .sign_in,
                } },
                .active_logout => .{ .signin = .{
                    .provider_index = null,
                    .action = .sign_out,
                } },
                .refresh => .refresh_providers,
                .provider => |idx| blk: {
                    if (idx >= self.providers.count) break :blk .none;
                    const entry = self.providers.entries[idx];
                    if (entry.sign_in) {
                        const waiting = login_pending or self.providers.signin_phase == .waiting;
                        break :blk .{ .signin = .{
                            .provider_index = idx,
                            .action = if (waiting) .cancel else .sign_in,
                        } };
                    }
                    self.start_edit(.{ .provider_key = idx });
                    break :blk .none;
                },
                .claude_info => .none,
            },
        };
    }

    fn handle_remove_or_reset(self: *SettingsOverlay) Action {
        const row = self.row_at(self.selected.get(self.tab));
        return switch (row) {
            .model => |m| if (m == .fallback and self.general.fallback_len > 0)
                .clear_fallback
            else
                .none,
            .scalar => |skey| .{ .write_access_scalar = .{
                .scope = self.access.scope,
                .key = skey,
                .value = null,
            } },
            .policy_item => |it| .{ .remove_policy_rule = .{
                .scope = self.access.scope,
                .list = it.list,
                .index = it.index,
            } },
            .net_allow_item => |idx| if (AccessPopup.allows_net_allow(self.access.scope))
                .{ .remove_net_allow = .{ .scope = self.access.scope, .index = idx } }
            else
                .none,
            .account => |acct| switch (acct) {
                .provider => |idx| blk: {
                    if (idx >= self.providers.count) break :blk .none;
                    const entry = self.providers.entries[idx];
                    if (entry.sign_in) {
                        break :blk .{ .signin = .{
                            .provider_index = idx,
                            .action = .sign_out,
                        } };
                    }
                    if (entry.key == .file) break :blk .{ .remove_provider_key = idx };
                    break :blk .none;
                },
                else => .none,
            },
            else => .none,
        };
    }

    fn handle_edit_key(self: *SettingsOverlay, target: EditTarget, key: event.Key) Action {
        switch (key.code) {
            .escape => {
                self.editing = null;
                self.input_len = 0;
                self.input_cursor = 0;
                return .none;
            },
            .enter => {
                const raw = self.input_text();
                self.editing = null;
                self.input_len = 0;
                self.input_cursor = 0;
                return switch (target) {
                    .policy_rule => |list| blk: {
                        const text = AccessPopup.RuleText.init(raw) orelse break :blk .none;
                        break :blk .{ .add_policy_rule = .{
                            .scope = self.access.scope,
                            .list = list,
                            .text = text,
                        } };
                    },
                    .net_allow => blk: {
                        const host = AccessPopup.RuleText.init(raw) orelse break :blk .none;
                        break :blk .{ .add_net_allow = .{
                            .scope = self.access.scope,
                            .host = host,
                        } };
                    },
                    .provider_key => |idx| blk: {
                        const key_text = KeyText.init(raw) orelse break :blk .none;
                        break :blk .{ .set_provider_key = .{
                            .provider_index = idx,
                            .key = key_text,
                        } };
                    },
                };
            },
            .left => self.input_cursor = prev_utf8(&self.input_bytes, self.input_cursor),
            .right => self.input_cursor = next_utf8(
                &self.input_bytes,
                self.input_len,
                self.input_cursor,
            ),
            .home => self.input_cursor = 0,
            .end => self.input_cursor = self.input_len,
            .backspace => {
                if (self.input_cursor > 0) {
                    const prev = prev_utf8(&self.input_bytes, self.input_cursor);
                    const tail = self.input_len - self.input_cursor;
                    std.mem.copyForwards(
                        u8,
                        self.input_bytes[prev .. prev + tail],
                        self.input_bytes[self.input_cursor..self.input_len],
                    );
                    self.input_len -= self.input_cursor - prev;
                    self.input_cursor = prev;
                }
            },
            .delete => {
                if (self.input_cursor < self.input_len) {
                    const next = next_utf8(&self.input_bytes, self.input_len, self.input_cursor);
                    const tail = self.input_len - next;
                    std.mem.copyForwards(
                        u8,
                        self.input_bytes[self.input_cursor .. self.input_cursor + tail],
                        self.input_bytes[next..self.input_len],
                    );
                    self.input_len -= next - self.input_cursor;
                }
            },
            .codepoint => if (!key.mods.ctrl and !key.mods.alt and !key.mods.super and
                key.codepoint >= 0x20)
            {
                var buf: [4]u8 = undefined;
                const encoded = std.unicode.utf8Encode(key.codepoint, &buf) catch return .none;
                if (self.input_len + encoded <= INPUT_BYTES_MAX) {
                    std.mem.copyBackwards(
                        u8,
                        self.input_bytes[self.input_cursor + encoded .. self.input_len + encoded],
                        self.input_bytes[self.input_cursor..self.input_len],
                    );
                    @memcpy(
                        self.input_bytes[self.input_cursor .. self.input_cursor + encoded],
                        buf[0..encoded],
                    );
                    self.input_len += @intCast(encoded);
                    self.input_cursor += @intCast(encoded);
                }
            },
            else => {},
        }
        return .none;
    }

    fn effective_layer_of(setting: wire.SettingValue) AccessPopup.Layer {
        if (setting.scope) |sc| return AccessPopup.Layer.from_wire(sc);
        var best: AccessPopup.Layer = .default;
        for (setting.chain) |entry| {
            if (entry.refused or entry.value == .null) continue;
            const layer = AccessPopup.Layer.from_wire(entry.scope);
            if (@backingInt(layer) >= @backingInt(best)) best = layer;
        }
        return best;
    }

    fn copy_bounded_u8(dst: []u8, len_out: *u8, src: []const u8) void {
        const n: u8 = @intCast(@min(src.len, dst.len));
        @memcpy(dst[0..n], src[0..n]);
        len_out.* = n;
    }

    fn copy_bounded_u16(dst: []u8, len_out: *u16, src: []const u8) void {
        const n: u16 = @intCast(@min(src.len, dst.len));
        @memcpy(dst[0..n], src[0..n]);
        len_out.* = n;
    }
};

/// Parsed `/access ...` slash command arguments.
pub const AccessCommand = union(enum) {
    open_popup,
    invalid,
    net_allow_session_forbidden,
    set_scalar: struct {
        scope: wire.WriteScope,
        key: AccessPopup.ScalarKey,
        /// null resets (`inherit`) on `scope`.
        value: ?[]const u8,
    },
    add_policy_rule: struct {
        scope: wire.WriteScope,
        list: AccessPopup.SimpleRuleList,
        text: []const u8,
    },
    remove_policy_rule: struct {
        scope: wire.WriteScope,
        list: AccessPopup.SimpleRuleList,
        text: []const u8,
    },
    add_net_allow: struct {
        scope: wire.WriteScope,
        host: []const u8,
    },
    remove_net_allow: struct {
        scope: wire.WriteScope,
        host: []const u8,
    },
};

/// Parse `/access [global|project|session] <subcommand> <value>`.
pub fn parse_access_command(raw_arg: []const u8) AccessCommand {
    const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
    if (trimmed.len == 0) return .open_popup;

    const ScopeWord = enum { global, project, session };
    var scope_explicit: ?wire.WriteScope = null;
    var rest = trimmed;
    const first_end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
    if (std.meta.stringToEnum(ScopeWord, rest[0..first_end])) |sw| {
        scope_explicit = switch (sw) {
            .global => .global,
            .project => .project,
            .session => .session,
        };
        rest = std.mem.trim(u8, rest[first_end..], " \t");
        if (rest.len == 0) return .open_popup;
    }

    const sub_end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
    const sub_word = rest[0..sub_end];
    const value = std.mem.trim(u8, rest[sub_end..], " \t");
    if (value.len == 0) return .invalid;

    const Sub = enum {
        policy,
        default,
        sandbox,
        level,
        net,
        bash,
        @"allow-dir",
        @"deny-dir",
        @"allow-cmd",
        @"deny-cmd",
        @"allow-net",
        @"deny-net",
        @"remove-allow-dir",
        @"remove-deny-dir",
        @"remove-allow-cmd",
        @"remove-deny-cmd",
        @"remove-allow-net",
        @"remove-deny-net",
        @"net-allow",
        @"remove-net-allow",
    };
    const sub = std.meta.stringToEnum(Sub, sub_word) orelse return .invalid;
    const default_scope = scope_explicit orelse .session;
    const ResetWord = enum { inherit };
    const is_inherit = std.meta.stringToEnum(ResetWord, value) == .inherit;

    return switch (sub) {
        .policy => blk: {
            if (is_inherit) {
                break :blk .{ .set_scalar = .{
                    .scope = default_scope,
                    .key = .policy_enabled,
                    .value = null,
                } };
            }
            const sw = AccessPopup.PolicySwitch.parse(value) orelse break :blk .invalid;
            break :blk .{ .set_scalar = .{
                .scope = default_scope,
                .key = .policy_enabled,
                .value = sw.wire_str(),
            } };
        },
        .default => blk: {
            if (is_inherit) {
                break :blk .{ .set_scalar = .{
                    .scope = default_scope,
                    .key = .policy_default,
                    .value = null,
                } };
            }
            const d = AccessPopup.PolicyDefault.parse(value) orelse break :blk .invalid;
            break :blk .{ .set_scalar = .{
                .scope = default_scope,
                .key = .policy_default,
                .value = d.wire_str(),
            } };
        },
        .sandbox => blk: {
            if (is_inherit) {
                break :blk .{ .set_scalar = .{
                    .scope = default_scope,
                    .key = .sandbox,
                    .value = null,
                } };
            }
            const sw = AccessPopup.PolicySwitch.parse(value) orelse break :blk .invalid;
            break :blk .{ .set_scalar = .{
                .scope = default_scope,
                .key = .sandbox,
                .value = sw.wire_str(),
            } };
        },
        .level => blk: {
            if (is_inherit) {
                break :blk .{ .set_scalar = .{
                    .scope = default_scope,
                    .key = .sandbox_level,
                    .value = null,
                } };
            }
            const lvl = AccessPopup.SandboxLevel.parse(value) orelse break :blk .invalid;
            break :blk .{ .set_scalar = .{
                .scope = default_scope,
                .key = .sandbox_level,
                .value = lvl.wire_str(),
            } };
        },
        .net => blk: {
            if (is_inherit) {
                break :blk .{ .set_scalar = .{
                    .scope = default_scope,
                    .key = .sandbox_net,
                    .value = null,
                } };
            }
            const n = AccessPopup.SandboxNet.parse(value) orelse break :blk .invalid;
            break :blk .{ .set_scalar = .{
                .scope = default_scope,
                .key = .sandbox_net,
                .value = n.wire_str(),
            } };
        },
        .bash => blk: {
            if (is_inherit) {
                break :blk .{ .set_scalar = .{
                    .scope = default_scope,
                    .key = .sandbox_bash,
                    .value = null,
                } };
            }
            const b = AccessPopup.SandboxBash.parse(value) orelse break :blk .invalid;
            break :blk .{ .set_scalar = .{
                .scope = default_scope,
                .key = .sandbox_bash,
                .value = b.wire_str(),
            } };
        },
        .@"allow-dir" => .{ .add_policy_rule = .{
            .scope = default_scope,
            .list = .allow_dirs,
            .text = value,
        } },
        .@"deny-dir" => .{ .add_policy_rule = .{
            .scope = default_scope,
            .list = .deny_dirs,
            .text = value,
        } },
        .@"allow-cmd" => .{ .add_policy_rule = .{
            .scope = default_scope,
            .list = .allow_cmds,
            .text = value,
        } },
        .@"deny-cmd" => .{ .add_policy_rule = .{
            .scope = default_scope,
            .list = .deny_cmds,
            .text = value,
        } },
        .@"allow-net" => .{ .add_policy_rule = .{
            .scope = default_scope,
            .list = .allow_net,
            .text = value,
        } },
        .@"deny-net" => .{ .add_policy_rule = .{
            .scope = default_scope,
            .list = .deny_net,
            .text = value,
        } },
        .@"remove-allow-dir" => .{ .remove_policy_rule = .{
            .scope = default_scope,
            .list = .allow_dirs,
            .text = value,
        } },
        .@"remove-deny-dir" => .{ .remove_policy_rule = .{
            .scope = default_scope,
            .list = .deny_dirs,
            .text = value,
        } },
        .@"remove-allow-cmd" => .{ .remove_policy_rule = .{
            .scope = default_scope,
            .list = .allow_cmds,
            .text = value,
        } },
        .@"remove-deny-cmd" => .{ .remove_policy_rule = .{
            .scope = default_scope,
            .list = .deny_cmds,
            .text = value,
        } },
        .@"remove-allow-net" => .{ .remove_policy_rule = .{
            .scope = default_scope,
            .list = .allow_net,
            .text = value,
        } },
        .@"remove-deny-net" => .{ .remove_policy_rule = .{
            .scope = default_scope,
            .list = .deny_net,
            .text = value,
        } },
        .@"net-allow" => blk: {
            const sc = scope_explicit orelse .project;
            if (!AccessPopup.allows_net_allow(sc)) break :blk .net_allow_session_forbidden;
            break :blk .{ .add_net_allow = .{ .scope = sc, .host = value } };
        },
        .@"remove-net-allow" => blk: {
            const sc = scope_explicit orelse .project;
            if (!AccessPopup.allows_net_allow(sc)) break :blk .net_allow_session_forbidden;
            break :blk .{ .remove_net_allow = .{ .scope = sc, .host = value } };
        },
    };
}

test "tui u1: command popup merges builtins, server commands, skills, and fuzzy ranks" {
    var cmd = CommandPopup.init(testing.allocator);
    defer cmd.deinit();
    // A host with no method for the built-ins: only the ones that need none show.
    cmd.set_served(.empty);
    try testing.expectEqual(@as(u32, 5), cmd.total_count());
    cmd.set_served(.initMany(&.{
        .@"project/sessions",
        .@"session/create",
        .@"model/list",
        .@"settings/read",
    }));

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
    // 9 builtins + 2 unique server commands + 1 skill = 12 total.
    try testing.expectEqual(@as(u32, 12), cmd.total_count());

    try cmd.sync_editor("/");
    try testing.expect(cmd.open);
    try testing.expectEqual(@as(u32, 12), cmd.match_count());
    try testing.expectEqualStrings("/help", cmd.selected_entry().?.name);

    // Move down past visible window (8 rows) scrolls window smoothly.
    for (0..11) |_| cmd.move_down();
    try testing.expectEqual(@as(u32, 11), cmd.selected);
    try testing.expectEqual(@as(u32, 4), cmd.scroll);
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

test "tui popup: /access completion, quick parser, and AccessPopup scoped toggling and rules" {
    try testing.expectEqual(Command.access, Command.parse("/access").?);

    // CommandPopup lists /access when settings/write is served and completes /access subcommands.
    var cmd = CommandPopup.init(testing.allocator);
    defer cmd.deinit();
    cmd.set_served(.initOne(.@"settings/write"));
    try cmd.sync_editor("/acc");
    try testing.expect(cmd.open);
    try testing.expectEqualStrings("/access", cmd.selected_entry().?.name);

    try cmd.sync_editor("/access pol");
    try testing.expect(cmd.open);
    try testing.expectEqual(CommandPopup.Listing.access_values, cmd.listing);
    try testing.expectEqual(@as(u32, 2), cmd.match_count());

    // parse_access_command handles default and explicit scopes + net_allow session guard.
    try testing.expectEqual(AccessCommand.open_popup, parse_access_command(""));
    const pol_on = parse_access_command("policy on");
    try testing.expectEqual(wire.WriteScope.session, pol_on.set_scalar.scope);
    try testing.expectEqual(AccessPopup.ScalarKey.policy_enabled, pol_on.set_scalar.key);
    try testing.expectEqualStrings("on", pol_on.set_scalar.value.?);

    const glob_sb = parse_access_command("global sandbox on");
    try testing.expectEqual(wire.WriteScope.global, glob_sb.set_scalar.scope);
    try testing.expectEqual(AccessPopup.ScalarKey.sandbox, glob_sb.set_scalar.key);
    try testing.expectEqualStrings("on", glob_sb.set_scalar.value.?);

    const proj_def = parse_access_command("project default deny");
    try testing.expectEqual(wire.WriteScope.project, proj_def.set_scalar.scope);
    try testing.expectEqual(AccessPopup.ScalarKey.policy_default, proj_def.set_scalar.key);
    try testing.expectEqualStrings("deny", proj_def.set_scalar.value.?);

    const add_dir = parse_access_command("allow-dir src/ui");
    try testing.expectEqual(AccessPopup.SimpleRuleList.allow_dirs, add_dir.add_policy_rule.list);
    try testing.expectEqualStrings("src/ui", add_dir.add_policy_rule.text);

    try testing.expectEqual(
        AccessCommand.net_allow_session_forbidden,
        parse_access_command("session net-allow api.github.com"),
    );
    const na_proj = parse_access_command("net-allow api.github.com");
    try testing.expectEqual(wire.WriteScope.project, na_proj.add_net_allow.scope);
    try testing.expectEqualStrings("api.github.com", na_proj.add_net_allow.host);

    // AccessPopup defaults to both Policy OFF and OS Sandbox OFF.
    var ap = AccessPopup.init(testing.allocator);
    defer ap.deinit();
    const eff0 = ap.combine_layers();
    try testing.expectEqual(AccessPopup.PolicySwitch.off, eff0.policy_enabled);
    try testing.expectEqual(AccessPopup.PolicySwitch.off, eff0.sandbox);
    var banner_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "Effective: Policy OFF · OS Sandbox OFF (fast default)",
        AccessPopup.format_effective_banner(eff0, &banner_buf),
    );

    // Keyboard navigation: switch scope session -> global, toggle policy_enabled -> off -> on.
    ap.show();
    try testing.expectEqual(wire.WriteScope.session, ap.scope);
    _ = ap.handle_key(.{ .code = .tab });
    try testing.expectEqual(wire.WriteScope.global, ap.scope);

    // Row 1 = policy_enabled: step from inherit -> off -> on.
    _ = ap.handle_key(.{ .code = .down });
    const act1 = ap.handle_key(.{ .code = .right });
    try testing.expectEqual(wire.WriteScope.global, act1.write_scalar.scope);
    try testing.expectEqual(AccessPopup.ScalarKey.policy_enabled, act1.write_scalar.key);
    try testing.expectEqualStrings("off", act1.write_scalar.value.?);
    ap.apply_scalar(.global, .policy_enabled, act1.write_scalar.value);

    const act2 = ap.handle_key(.{ .code = .right });
    try testing.expectEqualStrings("on", act2.write_scalar.value.?);
    ap.apply_scalar(.global, .policy_enabled, act2.write_scalar.value);
    try testing.expectEqual(AccessPopup.PolicySwitch.on, ap.combine_layers().policy_enabled);
    try testing.expectEqual(AccessPopup.PolicySwitch.off, ap.combine_layers().sandbox);

    // Policy JSON preserves raw `rules` while adding and removing simple rules.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const raw_pol =
        \\{"rules":[{"match":"exec:git status","decision":"allow","why":"ok"}],"allow_cmds":["zig"]}
    ;
    const parsed = try std.json.parseFromSliceLeaky(wire.Value, arena, raw_pol, .{});
    ap.take_setting(.{
        .key = "policy",
        .chain = &.{.{ .scope = .global, .value = parsed }},
    });
    try testing.expect(try ap.policy_scopes.getPtr(.global).add_item(
        testing.allocator,
        .allow_dirs,
        "docs",
    ));
    try testing.expect(ap.policy_scopes.getPtr(.global).remove_item(
        testing.allocator,
        .allow_cmds,
        0,
    ));
    const built = try ap.policy_scopes.getPtrConst(.global).build_wire_value(arena);
    try testing.expect(built == .object);
    try testing.expect(built.object.get("rules") != null);
    try testing.expect(built.object.get("allow_cmds") == null);
    try testing.expectEqualStrings(
        "docs",
        built.object.get("allow_dirs").?.array.items[0].string,
    );
}

test "tui access: project storage label, clear_settings, and OOM propagation in build_wire_value" {
    try testing.expectEqualStrings(
        ".ymir/local/settings.json",
        AccessPopup.scope_storage(.project),
    );

    var ap = AccessPopup.init(testing.allocator);
    defer ap.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw_pol =
        \\{"rules":[{"match":"exec:git status","decision":"allow","why":"ok"}],"allow_dirs":["src"]}
    ;
    const parsed_pol = try std.json.parseFromSliceLeaky(wire.Value, arena, raw_pol, .{});
    const parsed_hosts = try std.json.parseFromSliceLeaky(
        wire.Value,
        arena,
        "[\"api.github.com\"]",
        .{},
    );
    ap.take_setting(.{
        .key = "policy_enabled",
        .chain = &.{.{ .scope = .session, .value = .{ .string = "on" } }},
    });
    ap.take_setting(.{
        .key = "policy",
        .chain = &.{.{ .scope = .session, .value = parsed_pol }},
    });
    ap.take_setting(.{
        .key = "net_allow",
        .chain = &.{.{ .scope = .project, .value = parsed_hosts }},
    });

    try testing.expectEqual(AccessPopup.PolicySwitch.on, ap.combine_layers().policy_enabled);
    try testing.expectEqual(
        @as(usize, 1),
        ap.policy_scopes.getPtrConst(.session).items_of(.allow_dirs).len,
    );
    try testing.expectEqual(
        @as(usize, 1),
        ap.net_allow_scopes.getPtrConst(.project).items.items.len,
    );

    // OOM while parsing extra_json must propagate instead of silently dropping raw rules.
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        ap.policy_scopes.getPtrConst(.session).build_wire_value(failing.allocator()),
    );

    // Clearing settings removes stale policy rules, allowed hosts, and scalar overrides.
    ap.clear_settings();
    try testing.expectEqual(AccessPopup.PolicySwitch.off, ap.combine_layers().policy_enabled);
    try testing.expectEqual(
        @as(usize, 0),
        ap.policy_scopes.getPtrConst(.session).items_of(.allow_dirs).len,
    );
    try testing.expect(!ap.policy_scopes.getPtrConst(.session).has_raw_rules);
    try testing.expectEqual(
        @as(usize, 0),
        ap.net_allow_scopes.getPtrConst(.project).items.items.len,
    );
}

test "tui popup: ModelPicker UTF-8 backspace and paste keep valid UTF-8 and scroll persists" {
    const gpa = testing.allocator;
    const models = [_]wire.ModelInfo{
        .{ .provider = "fake", .id = "alpha", .name = "Alpha" },
        .{ .provider = "fake", .id = "beta", .name = "Beta" },
        .{ .provider = "fake", .id = "gamma", .name = "Gamma" },
    };
    var picker: ModelPicker = .{};
    defer picker.deinit(gpa);
    try picker.open_with(gpa, &models, "fake/alpha");

    // Multi-byte UTF-8 input followed by Backspace removes one full codepoint, never splits bytes.
    _ = try picker.handle_key(gpa, &models, .{ .code = .codepoint, .codepoint = 'c' }, "c", 10);
    _ = try picker.handle_key(
        gpa,
        &models,
        .{ .code = .codepoint, .codepoint = 0x00e9 },
        "é",
        10,
    );
    try testing.expectEqualStrings("cé", picker.filter());
    try testing.expect(std.unicode.utf8ValidateSlice(picker.filter()));

    _ = try picker.handle_key(gpa, &models, .{ .code = .backspace }, "", 10);
    try testing.expectEqualStrings("c", picker.filter());
    try testing.expect(std.unicode.utf8ValidateSlice(picker.filter()));

    // Bracketed paste appends single-line UTF-8 cleanly and ignores trailing newlines.
    _ = try picker.handle_key(gpa, &models, .{ .code = .backspace }, "", 10);
    try picker.paste(gpa, &models, "beta\nignored");
    try testing.expectEqualStrings("beta", picker.filter());
    try testing.expectEqual(@as(u32, 1), picker.visible_count());

    // Persistent scroll helper keeps top offset fixed while moving within visible window.
    var scroll: u32 = 0;
    adjust_scroll(&scroll, 4, 20, 5);
    try testing.expectEqual(@as(u32, 0), scroll);
    adjust_scroll(&scroll, 5, 20, 5);
    try testing.expectEqual(@as(u32, 1), scroll);
    adjust_scroll(&scroll, 3, 20, 5);
    try testing.expectEqual(@as(u32, 1), scroll);
}

test "tui popup: SettingsOverlay tabs, deny_caps round-trip, and provider key edit" {
    var ov = SettingsOverlay.init(testing.allocator);
    defer ov.deinit();

    // Tab navigation: Tab, Shift+Tab, Left, Right, and 1..5 direct jumps.
    ov.show(.general);
    try testing.expectEqual(SettingsTab.general, ov.tab);
    try testing.expectEqual(
        SettingsTab.model,
        ov.handle_key(.{ .code = .tab }, 10, false).tab_changed,
    );
    try testing.expectEqual(
        SettingsTab.policy,
        ov.handle_key(.{ .code = .right }, 10, false).tab_changed,
    );
    try testing.expectEqual(
        SettingsTab.model,
        ov.handle_key(.{ .code = .left }, 10, false).tab_changed,
    );
    try testing.expectEqual(
        SettingsTab.general,
        ov.handle_key(.{ .code = .tab, .mods = .{ .shift = true } }, 10, false).tab_changed,
    );
    try testing.expectEqual(
        SettingsTab.account,
        ov.handle_key(.{ .code = .codepoint, .codepoint = '5' }, 10, false).tab_changed,
    );
    try testing.expectEqual(
        SettingsTab.policy,
        ov.handle_key(.{ .code = .codepoint, .codepoint = '3' }, 10, false).tab_changed,
    );

    // Policy tab: s switches scope, deny_caps toggles emit clean wire JSON.
    try testing.expectEqual(wire.WriteScope.session, ov.access.scope);
    _ = ov.handle_key(.{ .code = .codepoint, .codepoint = 's' }, 10, false);
    try testing.expectEqual(wire.WriteScope.global, ov.access.scope);
    // Row 0 = scope, 1 = policy_enabled, 2 = policy_default, 3 = deny_cap(.shell).
    _ = ov.handle_key(.{ .code = .codepoint, .codepoint = 'j' }, 10, false);
    _ = ov.handle_key(.{ .code = .codepoint, .codepoint = 'j' }, 10, false);
    _ = ov.handle_key(.{ .code = .codepoint, .codepoint = 'j' }, 10, false);
    const cap_act = ov.handle_key(.{ .code = .enter }, 10, false);
    try testing.expectEqual(wire.WriteScope.global, cap_act.toggle_deny_cap.scope);
    try testing.expectEqual(AccessPopup.Capability.shell, cap_act.toggle_deny_cap.cap);
    try testing.expect(ov.access.policy_scopes.getPtr(.global).toggle_cap(.shell));

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const wire_pol = try ov.access.policy_scopes.getPtrConst(.global).build_wire_value(arena);
    try testing.expect(wire_pol == .object);
    const caps_arr = wire_pol.object.get("deny_caps").?.array.items;
    try testing.expectEqual(@as(usize, 1), caps_arr.len);
    try testing.expectEqualStrings("shell", caps_arr[0].string);

    // Account tab: API-key provider opens secret edit and routes paste.
    ov.providers.load(.{
        .providers = &.{
            .{
                .id = "anthropic",
                .name = "Anthropic",
                .key_env = "ANTHROPIC_API_KEY",
                .key = .none,
            },
            .{ .id = "openai-chatgpt", .name = "ChatGPT", .sign_in = true, .key = .none },
        },
        .signin = .{ .phase = .none },
    });
    _ = ov.handle_key(.{ .code = .codepoint, .codepoint = '5' }, 10, false);
    // Rows: 0=active_login, 1=active_logout, 2=refresh, 3=anthropic, 4=openai-chatgpt.
    _ = ov.handle_key(.{ .code = .down }, 10, false);
    _ = ov.handle_key(.{ .code = .down }, 10, false);
    _ = ov.handle_key(.{ .code = .down }, 10, false);
    _ = ov.handle_key(.{ .code = .enter }, 10, false);
    try testing.expect(ov.editing != null);
    try testing.expect(ov.editing.?.is_secret());
    ov.paste("sk-test-secret\nignored");
    const key_act = ov.handle_key(.{ .code = .enter }, 10, false);
    try testing.expectEqual(@as(u8, 0), key_act.set_provider_key.provider_index);
    try testing.expectEqualStrings("sk-test-secret", key_act.set_provider_key.key.slice());
}

test "tui command popup: /workflow: lists catalog workflows and multi-chip completion" {
    var cmd = CommandPopup.init(testing.allocator);
    defer cmd.deinit();
    try cmd.set_remote(.{
        .workflows = &.{
            .{ .name = "adversarial", .description = "Red-team/blue-team hardening" },
            .{ .name = "review_panel", .description = "Parallel 3-lens review" },
        },
    });
    try cmd.sync_editor("/workflow:adv");
    try testing.expect(cmd.open);
    try testing.expectEqual(@as(u32, 0), cmd.mention_start);
    try testing.expectEqualStrings("/workflow:adversarial", cmd.selected_entry().?.name);
    try testing.expectEqual(CommandPopup.Source.workflow, cmd.selected_entry().?.source);

    // Mid-prompt second /workflow: chip opens at its own start offset.
    try cmd.sync_editor("/workflow:adversarial /workflow:rev");
    try testing.expect(cmd.open);
    try testing.expectEqual(@as(u32, 22), cmd.mention_start);
    try testing.expectEqualStrings("/workflow:review_panel", cmd.selected_entry().?.name);
}
