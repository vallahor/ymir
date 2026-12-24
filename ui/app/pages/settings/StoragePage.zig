//! Settings → Storage: what ymir and its helpers keep on disk, with a way to see it and to drop
//! what ymir can rebuild. The GUI loop measures the sizes when the page opens and on Refresh,
//! and does the Show and Delete requests.
const StoragePage = @This();
const std = @import("std");
const titan = @import("titan");
const controls = @import("settings_controls.zig");
const EmptyState = titan.components.EmptyState;
const LoadingRow = titan.components.LoadingRow;
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;

pub const Size = union(enum) { bytes: u64, missing, unreadable, limit };
pub const Sizes = struct { state: Size, pastes: Size, tool_outputs: ?Size = null };
/// A folder of the page that can be revealed on disk: global state root or `pastes`.
pub const Item = enum { sessions, pastes };
/// Storage rows shown on the page.
const Row = enum { sessions, pastes, tool_outputs };

/// Finished threshold: untouched for 6 hours (reference: src/gui/app_disk.odin:26 WT_IDLE_S).
pub const WORKTREE_IDLE_S: i64 = 6 * 3600;
pub const WORKTREES_MAX = 32;
pub const RUN_ID_BYTES_MAX = 64;
pub const PATH_BYTES_MAX = 256;
pub const BRANCH_BYTES_MAX = 128;

pub const Worktree = struct {
    run_id_bytes: [RUN_ID_BYTES_MAX]u8 = undefined,
    run_id_len: u8 = 0,
    path_bytes: [PATH_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    branch_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    branch_len: u8 = 0,
    size: u64 = 0,
    merged: bool = false,
    clean: bool = true,
    idle_s: i64 = 0,
    in_use: bool = false,

    pub fn init(
        id: []const u8,
        wt_path: []const u8,
        wt_branch: []const u8,
        size: u64,
        merged: bool,
        clean: bool,
        idle_s: i64,
        in_use: bool,
    ) Worktree {
        var entry: Worktree = .{
            .size = size,
            .merged = merged,
            .clean = clean,
            .idle_s = idle_s,
            .in_use = in_use,
        };
        const rlen = @min(id.len, RUN_ID_BYTES_MAX);
        @memcpy(entry.run_id_bytes[0..rlen], id[0..rlen]);
        entry.run_id_len = @intCast(rlen);
        const plen = @min(wt_path.len, PATH_BYTES_MAX);
        @memcpy(entry.path_bytes[0..plen], wt_path[0..plen]);
        entry.path_len = @intCast(plen);
        const blen = @min(wt_branch.len, BRANCH_BYTES_MAX);
        @memcpy(entry.branch_bytes[0..blen], wt_branch[0..blen]);
        entry.branch_len = @intCast(blen);
        return entry;
    }

    pub fn run_id(entry: *const Worktree) []const u8 {
        return entry.run_id_bytes[0..entry.run_id_len];
    }

    pub fn path(entry: *const Worktree) []const u8 {
        return entry.path_bytes[0..entry.path_len];
    }

    pub fn branch(entry: *const Worktree) []const u8 {
        return entry.branch_bytes[0..entry.branch_len];
    }

    /// reference: src/gui/app_disk.odin:144 (disk_tree_finished)
    pub fn finished(entry: Worktree) bool {
        return entry.merged and entry.clean and !entry.in_use and entry.idle_s >= WORKTREE_IDLE_S;
    }
};

/// What a Delete or Remove click takes from the disk: the old pasted texts, every finished
/// worktree, or one worktree by its place in the list.
const Removal = union(enum) { pastes, tool_outputs, finished, worktree: u8 };

pub const WorktreesState = enum(u8) { idle, requested, ready, busy };

/// `measuring`: a worker walks the folders (the gui's StorageJob).
state: union(enum) { idle, requested, measuring, ready: Sizes } = .idle,
/// Show in Finder, asked by a click.
show: ?Item = null,
/// Delete the pasted texts older than a day, asked by a click.
drop: bool = false,
/// Prune old cached tool outputs, asked by a click.
prune_tools: bool = false,
worktrees_state: WorktreesState = .idle,
worktrees_buf: [WORKTREES_MAX]Worktree = undefined,
worktrees_len: u8 = 0,
/// The removal that waits for the user's answer.
asked: ?Removal = null,
/// The last frame that drew the page: a question does not outlive a visit.
drawn_frame: u64 = 0,
cleanup_buf: [WORKTREES_MAX][RUN_ID_BYTES_MAX]u8 = undefined,
cleanup_lens: [WORKTREES_MAX]u8 = @splat(0),
cleanup_len: u8 = 0,

pub fn take_show(page: *StoragePage) ?Item {
    defer page.show = null;
    return page.show;
}

pub fn take_drop(page: *StoragePage) bool {
    defer page.drop = false;
    return page.drop;
}
pub fn take_prune_tools(page: *StoragePage) bool {
    defer page.prune_tools = false;
    return page.prune_tools;
}

pub fn take_worktrees_refresh(page: *StoragePage) bool {
    if (page.worktrees_state != .requested) return false;
    page.worktrees_state = .busy;
    return true;
}

pub fn set_worktrees(page: *StoragePage, entries: []const Worktree) void {
    const count = @min(entries.len, WORKTREES_MAX);
    @memcpy(page.worktrees_buf[0..count], entries[0..count]);
    page.worktrees_len = @intCast(count);
    page.worktrees_state = .ready;
    if (page.asked) |asked| if (asked != .pastes and asked != .tool_outputs) {
        page.asked = null;
    };
}

pub fn worktrees(page: *const StoragePage) []const Worktree {
    return page.worktrees_buf[0..page.worktrees_len];
}

/// Copies pending cleanup run IDs into `out` and clears the queue.
pub fn take_cleanup_runs(page: *StoragePage, out: *[WORKTREES_MAX][]const u8) []const []const u8 {
    const count = page.cleanup_len;
    if (count == 0) return &.{};
    for (0..count) |i| {
        out[i] = page.cleanup_buf[i][0..page.cleanup_lens[i]];
    }
    page.cleanup_len = 0;
    return out[0..count];
}

fn queue_cleanup(page: *StoragePage, run_id: []const u8) void {
    if (run_id.len == 0 or page.cleanup_len >= WORKTREES_MAX) return;
    const len = @min(run_id.len, RUN_ID_BYTES_MAX);
    @memcpy(page.cleanup_buf[page.cleanup_len][0..len], run_id[0..len]);
    page.cleanup_lens[page.cleanup_len] = @intCast(len);
    page.cleanup_len += 1;
}

/// reference: src/gui/app_storage.odin:105 (page_storage); EN strings of
/// src/i18n/i18n.odin:2382-2390.
pub fn draw(page: *StoragePage, ctx: *titan.Context) titan.context.Error!void {
    if (page.drawn_frame +| 1 < ctx.frame_index) page.asked = null;
    page.drawn_frame = ctx.frame_index;
    if (page.state == .idle) page.state = .requested;
    if (page.worktrees_state == .idle) page.worktrees_state = .requested;
    _ = try titan.label(
        ctx,
        @src(),
        "What ymir and its helpers keep on this Mac. Every session is kept whole, " ++
            "with its pictures and tool outputs.",
        .{ .role = .small, .color = .muted },
    );
    const sizes: ?Sizes = switch (page.state) {
        .idle => unreachable,
        .requested, .measuring => null,
        .ready => |sizes| sizes,
    };
    for (std.enums.values(Row)) |item| {
        const size: ?Size = if (sizes) |found| switch (item) {
            .sessions => found.state,
            .pastes => found.pastes,
            .tool_outputs => found.tool_outputs,
        } else null;
        try page.row(ctx, item, size, sizes != null);
    }
    if (try titan.Button.wide(ctx, @src(), "Refresh sizes", .{ .tag = "storage_refresh" })) {
        page.state = .requested;
        page.worktrees_state = .requested;
        ctx.refresh(@src());
    }
    try page.draw_worktrees(ctx);
    try page.draw_question(ctx);
}

/// The question before a removal. Its accept queues the work; anything else keeps the files.
fn draw_question(page: *StoragePage, ctx: *titan.Context) titan.context.Error!void {
    var open = page.asked != null;
    const asked = page.asked orelse .pastes;
    var message_buf: [PATH_BYTES_MAX + 64]u8 = undefined;
    const title, const action, const message = switch (asked) {
        .pastes => .{
            "Delete pasted texts?",
            "Delete",
            "The pasted texts older than a day are deleted. You cannot undo this.",
        },
        .tool_outputs => .{
            "Prune old tool outputs?",
            "Prune",
            "Old cached tool outputs are removed. Active sessions stay intact. " ++
                "You cannot undo this.",
        },
        .finished => blk: {
            const done = page.finished_total();
            var size_buf: [32]u8 = undefined;
            break :blk .{
                "Remove the finished worktrees?",
                "Remove",
                std.mem.print(&message_buf, "{d} worktree{s}, {s}. {s} branch{s} stay{s}.", .{
                    done.count,
                    if (done.count == 1) "" else "s",
                    size_text(&size_buf, done.bytes),
                    if (done.count == 1) "Its" else "Their",
                    if (done.count == 1) "" else "es",
                    if (done.count == 1) "s" else "",
                }) catch unreachable,
            };
        },
        .worktree => |at| .{
            "Remove this worktree?",
            "Remove",
            std.mem.print(&message_buf, "{s}\nIts branch stays.", .{
                page.worktrees()[at].path(),
            }) catch unreachable,
        },
    };
    const choice = try titan.AlertDialog.new(message)
        .dialog(titan.Dialog.new().title(title).tag("storage_confirm")
            .close_on_outside_press(false))
        .action(action, "storage_confirm_yes")
        .cancel("Cancel", "storage_confirm_no")
        .destructive(true)
        .show(ctx, @src(), &open);
    if (page.asked == null or open) return;
    page.asked = null;
    ctx.refresh(@src());
    if (choice != .action) return;
    switch (asked) {
        .pastes => page.drop = true,
        .tool_outputs => page.prune_tools = true,
        .finished => for (page.worktrees()) |entry| {
            if (entry.finished()) page.queue_cleanup(entry.run_id());
        },
        .worktree => |at| page.queue_cleanup(page.worktrees()[at].run_id()),
    }
    if (page.cleanup_len > 0) page.worktrees_state = .busy;
}

fn finished_total(page: *const StoragePage) struct { count: u32, bytes: u64 } {
    var count: u32 = 0;
    var bytes: u64 = 0;
    for (page.worktrees()) |entry| {
        if (!entry.finished()) continue;
        count += 1;
        bytes += entry.size;
    }
    return .{ .count = count, .bytes = bytes };
}

/// The worktrees of the projects: size, state, Remove, and all the finished ones at once.
/// reference: src/gui/app_storage.odin:53-103 (storage_worktrees)
fn draw_worktrees(page: *StoragePage, ctx: *titan.Context) titan.context.Error!void {
    try SectionHeader.new("Worktrees").tag("storage_worktrees").show(ctx, @src());
    _ = try titan.label(
        ctx,
        @src(),
        "Checkouts the agents made beside the projects, each with its own build. " ++
            "Finished: merged, nothing uncommitted and untouched for 6 h. " ++
            "Removing one keeps its branch",
        .{ .role = .small, .color = .muted },
    );
    if (page.worktrees_state == .requested or page.worktrees_state == .idle or
        (page.worktrees_state == .busy and page.worktrees_len == 0))
    {
        try LoadingRow.show(ctx, @src(), "Looking for worktrees…", .{});
        return;
    }
    const items = page.worktrees();
    if (items.len == 0) {
        _ = try EmptyState.new("No worktrees besides the projects themselves")
            .variant(.compact)
            .tag("storage_worktrees_empty")
            .show(ctx, @src());
        return;
    }
    const busy = page.worktrees_state == .busy;
    const done = page.finished_total();
    if (done.count > 0) {
        var size_buf: [32]u8 = undefined;
        var btn_buf: [64]u8 = undefined;
        const label = std.mem.print(
            &btn_buf,
            "Remove {d} finished ({s})",
            .{ done.count, size_text(&size_buf, done.bytes) },
        ) catch "Remove finished";
        if (try titan.Button.wide(ctx, @src(), label, .{ .tag = "wt_all", .disabled = busy })) {
            page.asked = .finished;
            ctx.refresh(@src());
        }
    }
    for (items, 0..) |entry, i| {
        const key: titan.id.Key = .{ .number = i };
        var idle_buf: [24]u8 = undefined;
        const idle_str = disk_idle(&idle_buf, entry.idle_s);
        var state_buf: [256]u8 = undefined;
        const branch_name = if (entry.branch().len > 0) entry.branch() else "(detached)";
        const merged_str = if (entry.merged) "merged" else "not merged";
        const clean_str = if (entry.clean) "clean" else "uncommitted changes";
        const state_str = std.mem.print(
            &state_buf,
            "{s} · {s} · {s} · idle {s}",
            .{ branch_name, merged_str, clean_str, idle_str },
        ) catch branch_name;
        _ = try SettingsRow.new(entry.path()).key(key).description(state_str).begin(ctx, @src());
        defer SettingsRow.end(ctx);
        var size_buf: [32]u8 = undefined;
        _ = try titan.label(ctx, @src(), size_text(&size_buf, entry.size), .{
            .key = key,
            .role = .small,
            .color = .muted,
        });
        if (entry.clean and !entry.in_use and !busy) {
            var tag_buf: [24]u8 = undefined;
            const rm_tag = std.mem.print(&tag_buf, "wt_rm_{d}", .{i}) catch "wt_rm";
            if (try titan.Button.wide(ctx, @src(), "Remove", .{
                .key = key,
                .tag = rm_tag,
            })) {
                page.asked = .{ .worktree = @intCast(i) };
                ctx.refresh(@src());
            }
        } else {
            _ = try titan.label(ctx, @src(), "in use", .{
                .key = key,
                .role = .small,
                .color = .faint_text,
            });
        }
    }
}

/// "12 h" / "3 d" / "5 min".
/// reference: src/gui/app_disk.odin:194-200 (disk_idle)
pub fn disk_idle(buffer: *[24]u8, seconds: i64) []const u8 {
    const s = @max(seconds, 0);
    if (s < 3600) return std.mem.print(buffer, "{d} min", .{@divTrunc(s, 60)}) catch "0 min";
    if (s < 48 * 3600) return std.mem.print(buffer, "{d} h", .{@divTrunc(s, 3600)}) catch "1 h";
    return std.mem.print(buffer, "{d} d", .{@divTrunc(s, 86400)}) catch "2 d";
}

fn row(
    page: *StoragePage,
    ctx: *titan.Context,
    item: Row,
    size: ?Size,
    ready: bool,
) titan.context.Error!void {
    const key: titan.id.Key = .{ .number = @backingInt(item) };
    _ = try SettingsRow.new(switch (item) {
        .sessions => "Sessions",
        .pastes => "Pasted texts",
        .tool_outputs => "Old tool outputs",
    })
        .key(key)
        .description(switch (item) {
            .sessions => "Your chats. ymir never deletes them; delete old ones in Finder.",
            .pastes => "Long pastes saved as files for the agent to read. " ++
                "Delete keeps the last day's.",
            .tool_outputs => "Cached tool outputs from finished turns. Prune removes old entries.",
        })
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    var buffer: [32]u8 = undefined;
    const value = if (!ready)
        "Measuring…"
    else if (size) |found| switch (found) {
        .bytes => |bytes| size_text(&buffer, bytes),
        .missing => "None",
        .unreadable => "Cannot read folder",
        .limit => "Folder exceeds scan limit",
    } else "Stored in sessions";
    _ = try titan.label(ctx, @src(), value, .{ .key = key, .role = .small, .color = .muted });
    const bytes: u64 = if (size) |found| switch (found) {
        .bytes => |bytes| bytes,
        else => 0,
    } else 0;
    const exists = if (size) |found| found != .missing else false;
    if (item == .pastes and bytes > 0) {
        if (try titan.Button.wide(ctx, @src(), "Delete", .{ .tag = "storage_delete" })) {
            page.asked = .pastes;
            ctx.refresh(@src());
        }
    }
    const can_prune_tools = ready and (size == null or bytes > 0);
    if (item == .tool_outputs and can_prune_tools) {
        if (try titan.Button.wide(ctx, @src(), "Prune", .{ .tag = "storage_prune_tools" })) {
            page.asked = .tool_outputs;
            ctx.refresh(@src());
        }
    }
    const show_item: ?Item = switch (item) {
        .sessions => .sessions,
        .pastes => .pastes,
        .tool_outputs => null,
    };
    if (exists) {
        if (show_item) |target| {
            const tag = switch (target) {
                .sessions => "storage_show_sessions",
                .pastes => "storage_show_pastes",
            };
            if (try titan.Button.wide(ctx, @src(), "Show", .{ .key = key, .tag = tag })) {
                page.show = target;
                ctx.refresh(@src());
            }
        }
    }
}

/// reference: src/gui/app_files.odin:233 (size_text): GB and MB with one decimal, else whole KB
/// rounded up.
pub fn size_text(buffer: *[32]u8, bytes: u64) []const u8 {
    const gib: u64 = 1 << 30;
    const mib: u64 = 1 << 20;
    if (bytes >= mib) {
        const unit: u64 = if (bytes >= gib) gib else mib;
        const name = if (bytes >= gib) "GB" else "MB";
        const value = @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(unit));
        return std.mem.print(buffer, "{d:.1} {s}", .{ value, name }) catch unreachable;
    }
    return std.mem.print(buffer, "{d} KB", .{(bytes + 1023) / 1024}) catch unreachable;
}

// reference: src/gui/app_storage.odin:53-103 (storage_worktrees)
test "storage page: worktrees refresh, list storage, and cleanup queue" {
    var page: StoragePage = .{};
    try std.testing.expect(!page.take_worktrees_refresh());
    const entries = [_]Worktree{
        Worktree.init(
            "run_1",
            "/tmp/w1",
            "w1",
            2 * 1024 * 1024,
            true,
            true,
            WORKTREE_IDLE_S + 10,
            false,
        ),
        Worktree.init("run_2", "/tmp/w2", "w2", 1024, false, true, 0, true),
    };
    page.set_worktrees(&entries);
    try std.testing.expectEqual(@as(usize, 2), page.worktrees().len);
    try std.testing.expectEqualStrings("run_1", page.worktrees()[0].run_id());
    try std.testing.expect(!page.worktrees()[0].in_use);
    try std.testing.expect(page.worktrees()[1].in_use);
    page.queue_cleanup("run_1");
    var out: [WORKTREES_MAX][]const u8 = undefined;
    const queued = page.take_cleanup_runs(&out);
    try std.testing.expectEqual(@as(usize, 1), queued.len);
    try std.testing.expectEqualStrings("run_1", queued[0]);
    try std.testing.expectEqual(@as(usize, 0), page.take_cleanup_runs(&out).len);
}

test "storage page: old tool outputs confirmation and prune action dispatch" {
    // Also covers the live StorageJob default where tool_outputs is null (unmeasured on disk).
    var page: StoragePage = .{
        .state = .{ .ready = .{
            .state = .{ .bytes = 4096 },
            .pastes = .missing,
        } },
    };
    try std.testing.expect(!page.take_prune_tools());
    const ctx = try titan.Context.create(std.testing.allocator, .{});
    defer ctx.destroy(std.testing.allocator);
    var t: titan.testing.Testing = .init(
        std.testing.allocator,
        .pixels(.{ .width = 640, .height = 480 }, 1),
    );
    defer t.deinit();
    const Host = struct {
        p: *StoragePage,
        pub fn run(self: *@This(), c: *titan.Context) titan.context.Error!void {
            var tree = titan.elements.open(c);
            defer tree.close();
            const col = try tree.begin(c, titan.elements.div().flex_col().w(.grow).h(.grow));
            defer col.end(c);
            try self.p.draw(c);
        }
    };
    var host: Host = .{ .p = &page };
    _ = try t.settle(ctx, &host);
    try t.click_tag(ctx, "storage_prune_tools");
    _ = try t.settle(ctx, &host);
    try std.testing.expect(page.asked != null and page.asked.? == .tool_outputs);
    try t.click_tag(ctx, "storage_confirm_yes");
    _ = try t.settle(ctx, &host);
    try std.testing.expect(page.asked == null);
    try std.testing.expect(page.take_prune_tools());
    try std.testing.expect(!page.take_prune_tools());
}
