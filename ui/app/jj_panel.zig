//! Native Jujutsu (`jj`) panel state, change-stack parsing, conflict banner, bookmarks, log,
//! and operations views. Used by `git_panel.zig` when the repository is a colocated jj repo.
//!
//! Reference layout and labels: `src/gui/app_jj.odin`, `src/git/jj.odin`,
//! `src/gui/app_git_tabs.odin`, and `src/gui/app_commits.odin` at `a0301b53d`.

const std = @import("std");
const ymui = @import("ymui");

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Icon = ymui.command.Icon;
const ColorToken = ymui.command.ColorToken;
const assert = std.debug.assert;

pub const Error = ymui.context.Error;

/// Maximum changes listed under `@` in the composer stack (`src/gui/app_jj.odin:18`).
pub const STACK_ROWS_MAX: usize = 3;
/// Maximum operations shown in the Operations tab.
pub const OPS_MAX: usize = 128;
/// Maximum bookmarks shown in the Bookmarks tab.
pub const BOOKMARKS_MAX: usize = 128;
/// Maximum bytes for a bookmark name or change description input.
pub const INPUT_BYTES_MAX: usize = 256;

/// Exact user-visible strings (`src/i18n/i18n.odin`).
pub const Strings = struct {
    pub const bare_jj_notice =
        "This jj repository has no git working copy. Run `jj git init --colocate` in it to use this panel.";
    pub const working_copy_fmt = "Working copy @ ({d})";
    pub const commit_file = "Commit";
    pub const commit_hunk = "Commit hunk";
    pub const commit_lines = "Commit lines";
    pub const split_hunk = "Split out";
    pub const discard = "Discard";
    pub const msg_hint = "Message";
    pub const need_msg = "Write a commit message first";
    pub const nothing = "No changes in the working copy";
    pub const squash = "Squash";
    pub const edit = "Edit";
    pub const abandon = "Abandon";
    pub const describe = "Describe";
    pub const no_description = "(no description)";
    pub const conflict_banner = "Conflicts in @ · edit the files";
    pub const resolve_with_agent = "Resolve with agent";
    pub const new_bookmark_hint = "New bookmark on @-…";
    pub const no_bookmarks = "No bookmarks yet: name one above to put it on @-";
    pub const new_on = "New change on it";
    pub const create = "Create";
    pub const delete = "Delete";
    pub const copy_name = "Copy name";
    pub const copy_hash = "Copy hash";
    pub const undo_last = "Undo last operation";
    pub const operations = "Operations";
    pub const restore = "Restore to here";
    pub const loading = "Loading…";

    pub const toast_commit = "Committed";
    pub const toast_split = "Committed into a change of its own";
    pub const toast_describe = "Described";
    pub const toast_squash = "Squashed into the change under it";
    pub const toast_abandon = "Abandoned the change";
    pub const toast_edit = "Editing that change";
    pub const toast_discard = "Discarded";
    pub const toast_pushed = "Pushed";
    pub const toast_undone = "Undid the last jj operation";
};

/// One change of the jj stack (`src/git/jj.odin:51`).
pub const Change = struct {
    id: []const u8,
    commit: []const u8,
    bookmarks: []const u8,
    flags: []const u8,
    summary: []const u8,

    pub fn is_empty(c: Change) bool {
        return std.mem.indexOfScalar(u8, c.flags, 'E') != null;
    }

    pub fn is_conflict(c: Change) bool {
        return std.mem.indexOfScalar(u8, c.flags, 'C') != null;
    }

    pub fn is_immutable(c: Change) bool {
        return std.mem.indexOfScalar(u8, c.flags, 'I') != null;
    }

    pub fn is_divergent(c: Change) bool {
        return std.mem.indexOfScalar(u8, c.flags, 'D') != null;
    }
};

/// One entry in the jj operation log (`src/gui/app_git_tabs.odin:1565`).
pub const Operation = struct {
    hash: []const u8,
    short: []const u8,
    subject: []const u8,
    age: []const u8 = "",
};

/// One jj bookmark entry (`src/gui/app_git_tabs.odin:1103`).
pub const Bookmark = struct {
    name: []const u8,
    target: []const u8 = "",
    remote: bool = false,
};

/// Completed jj mutation kind for toast/state updates (`src/gui/app_jj.odin:41-69`).
pub const DoneOp = enum(u8) {
    commit,
    split,
    describe,
    squash,
    abandon,
    edit,
    discard,
    push,
    undo,
    restore,
};

/// Toast emitted by a jj operation.
pub const Toast = struct {
    message: []const u8,
    undoable: bool = false,
    op_id: []const u8 = "",
};

/// Action requested by user interaction in the jj panel.
pub const Action = union(enum) {
    commit: []const u8,
    split_file: struct { path: []const u8, message: []const u8 },
    split_hunk: struct { path: []const u8, hunk: u32, message: []const u8 },
    describe: struct { change_id: []const u8, message: []const u8 },
    squash: []const u8,
    edit: []const u8,
    abandon: []const u8,
    discard_file: []const u8,
    push,
    undo: []const u8,
    restore: []const u8,
    create_bookmark: []const u8,
    delete_bookmark: []const u8,
    new_on: []const u8,
    resolve_conflicts,
    copy_text: []const u8,
};

/// Result of parsing `jj_log` text into owned `Change` slices.
pub const ParsedChanges = struct {
    items: []Change = &.{},
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ParsedChanges) void {
        self.arena.deinit();
        self.items = &.{};
    }
};

/// Parses tab-separated `jj log` lines (`id\tcommit\tbookmarks\tflags\tsummary`), unquoting
/// JSON-escaped summary strings (`\"`, `\t`, `\\`).
/// reference: src/git/jj.odin:56-73 (jj_changes)
pub fn parse_changes(gpa: Allocator, text: []const u8) Allocator.Error!ParsedChanges {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var list: std.ArrayListUnmanaged(Change) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        var fields: [5][]const u8 = undefined;
        var count: usize = 0;
        var parts = std.mem.splitScalar(u8, line, '\t');
        while (parts.next()) |part| {
            if (count >= 5) {
                count = 6;
                break;
            }
            fields[count] = part;
            count += 1;
        }
        if (count != 5) continue;

        var sum = fields[4];
        if (sum.len >= 2 and sum[0] == '"' and sum[sum.len - 1] == '"') {
            sum = sum[1 .. sum.len - 1];
        } else {
            if (sum.len > 0 and sum[0] == '"') sum = sum[1..];
            if (sum.len > 0 and sum[sum.len - 1] == '"') sum = sum[0 .. sum.len - 1];
        }

        const unescaped = if (std.mem.indexOfScalar(u8, sum, '\\') != null)
            try unescape_summary(alloc, sum)
        else
            try alloc.dupe(u8, sum);

        try list.append(alloc, .{
            .id = try alloc.dupe(u8, fields[0]),
            .commit = try alloc.dupe(u8, fields[1]),
            .bookmarks = try alloc.dupe(u8, fields[2]),
            .flags = try alloc.dupe(u8, fields[3]),
            .summary = unescaped,
        });
    }

    return .{
        .items = try list.toOwnedSlice(alloc),
        .arena = arena,
    };
}

fn unescape_summary(alloc: Allocator, input: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.ensureTotalCapacity(alloc, input.len);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '\\' and i + 1 < input.len) {
            switch (input[i + 1]) {
                '"' => {
                    try out.append(alloc, '"');
                    i += 2;
                    continue;
                },
                't' => {
                    try out.append(alloc, '\t');
                    i += 2;
                    continue;
                },
                '\\' => {
                    try out.append(alloc, '\\');
                    i += 2;
                    continue;
                },
                else => {},
            }
        }
        try out.append(alloc, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

/// Persistent state for the Jujutsu views inside the Git panel.
pub const State = struct {
    gpa: Allocator,
    /// True when `.jj` exists without a colocated `.git` directory.
    bare_jj: bool = false,
    busy: bool = false,
    /// Parsed `@` and ancestor changes (`changes.items[0]` is `@`).
    changes: ParsedChanges,
    /// Current `@` description text.
    desc_bytes: [INPUT_BYTES_MAX]u8 = undefined,
    desc_len: u16 = 0,
    /// Conflicted files in `@`.
    conflict_files: std.ArrayListUnmanaged([]u8) = .empty,
    /// Operation log entries (Operations tab).
    ops: std.ArrayListUnmanaged(Operation) = .empty,
    ops_loaded: bool = false,
    ops_arena: std.heap.ArenaAllocator,
    /// Expanded operation hash (Operations tab).
    open_op_bytes: [64]u8 = undefined,
    open_op_len: u8 = 0,
    /// Bookmarks (Bookmarks tab).
    bookmarks: std.ArrayListUnmanaged(Bookmark) = .empty,
    bookmarks_arena: std.heap.ArenaAllocator,
    /// Expanded bookmark name (Bookmarks tab).
    open_bm_bytes: [128]u8 = undefined,
    open_bm_len: u8 = 0,
    /// Input buffer for `"New bookmark on @-…"`.
    new_bookmark_bytes: [INPUT_BYTES_MAX]u8 = undefined,
    new_bookmark_len: u32 = 0,
    /// Pending user action to be executed by the host/wire caller.
    pending_action: ?Action = null,
    /// Most recent toast emitted by a jj action or completion.
    last_toast: ?Toast = null,

    pub fn init(gpa: Allocator) State {
        return .{
            .gpa = gpa,
            .changes = .{ .items = &.{}, .arena = std.heap.ArenaAllocator.init(gpa) },
            .ops_arena = std.heap.ArenaAllocator.init(gpa),
            .bookmarks_arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *State) void {
        self.changes.deinit();
        for (self.conflict_files.items) |f| self.gpa.free(f);
        self.conflict_files.deinit(self.gpa);
        self.ops.deinit(self.gpa);
        self.ops_arena.deinit();
        self.bookmarks.deinit(self.gpa);
        self.bookmarks_arena.deinit();
    }

    pub fn desc(self: *const State) []const u8 {
        return self.desc_bytes[0..self.desc_len];
    }

    pub fn set_desc(self: *State, text: []const u8) void {
        const n = @min(text.len, self.desc_bytes.len);
        @memcpy(self.desc_bytes[0..n], text[0..n]);
        self.desc_len = @intCast(n);
    }

    pub fn open_op(self: *const State) []const u8 {
        return self.open_op_bytes[0..self.open_op_len];
    }

    pub fn toggle_open_op(self: *State, hash: []const u8) void {
        if (std.mem.eql(u8, self.open_op(), hash)) {
            self.open_op_len = 0;
            return;
        }
        const n = @min(hash.len, self.open_op_bytes.len);
        @memcpy(self.open_op_bytes[0..n], hash[0..n]);
        self.open_op_len = @intCast(n);
    }

    pub fn open_bookmark(self: *const State) []const u8 {
        return self.open_bm_bytes[0..self.open_bm_len];
    }

    pub fn toggle_open_bookmark(self: *State, name: []const u8) void {
        if (std.mem.eql(u8, self.open_bookmark(), name)) {
            self.open_bm_len = 0;
            return;
        }
        const n = @min(name.len, self.open_bm_bytes.len);
        @memcpy(self.open_bm_bytes[0..n], name[0..n]);
        self.open_bm_len = @intCast(n);
    }

    pub fn take_action(self: *State) ?Action {
        const a = self.pending_action;
        self.pending_action = null;
        return a;
    }

    pub fn has_conflicts(self: *const State) bool {
        if (self.conflict_files.items.len > 0) return true;
        if (self.changes.items.len > 0 and self.changes.items[0].is_conflict()) return true;
        return false;
    }

    /// Loads `jj log` output and `@`'s description (`src/gui/app_jj.odin:33-38`).
    pub fn set_log(self: *State, log_text: []const u8, wc_desc: []const u8) Allocator.Error!void {
        const parsed = try parse_changes(self.gpa, log_text);
        self.changes.deinit();
        self.changes = parsed;
        self.set_desc(wc_desc);
    }

    pub fn set_conflicts(self: *State, files: []const []const u8) Allocator.Error!void {
        for (self.conflict_files.items) |f| self.gpa.free(f);
        self.conflict_files.clearRetainingCapacity();
        for (files) |f| {
            try self.conflict_files.append(self.gpa, try self.gpa.dupe(u8, f));
        }
    }

    pub fn set_ops(self: *State, items: []const Operation) Allocator.Error!void {
        self.ops.clearRetainingCapacity();
        _ = self.ops_arena.reset(.retain_capacity);
        const alloc = self.ops_arena.allocator();
        const limit = @min(items.len, OPS_MAX);
        for (items[0..limit]) |op| {
            try self.ops.append(self.gpa, .{
                .hash = try alloc.dupe(u8, op.hash),
                .short = try alloc.dupe(u8, op.short),
                .subject = try alloc.dupe(u8, op.subject),
                .age = try alloc.dupe(u8, op.age),
            });
        }
        self.ops_loaded = true;
    }

    pub fn set_bookmarks(self: *State, items: []const Bookmark) Allocator.Error!void {
        self.bookmarks.clearRetainingCapacity();
        _ = self.bookmarks_arena.reset(.retain_capacity);
        const alloc = self.bookmarks_arena.allocator();
        const limit = @min(items.len, BOOKMARKS_MAX);
        for (items[0..limit]) |bm| {
            try self.bookmarks.append(self.gpa, .{
                .name = try alloc.dupe(u8, bm.name),
                .target = try alloc.dupe(u8, bm.target),
                .remote = bm.remote,
            });
        }
    }

    /// Requests a file split (`jj split`) using the provided message. Refuses with `stg_need_msg`
    /// when the message is blank (`src/gui/app_jj.odin:77-88`).
    pub fn request_split_file(self: *State, path: []const u8, message: []const u8) bool {
        const trimmed = std.mem.trim(u8, message, " \t\r\n");
        if (self.busy or trimmed.len == 0) {
            if (!self.busy) {
                self.last_toast = .{ .message = Strings.need_msg, .undoable = false };
            }
            return false;
        }
        self.pending_action = .{ .split_file = .{ .path = path, .message = trimmed } };
        return true;
    }

    /// Requests a hunk split (`jj split`) using the provided message.
    pub fn request_split_hunk(self: *State, path: []const u8, hunk: u32, message: []const u8) bool {
        const trimmed = std.mem.trim(u8, message, " \t\r\n");
        if (self.busy or trimmed.len == 0) {
            if (!self.busy) {
                self.last_toast = .{ .message = Strings.need_msg, .undoable = false };
            }
            return false;
        }
        self.pending_action = .{ .split_hunk = .{ .path = path, .hunk = hunk, .message = trimmed } };
        return true;
    }

    /// Handles completion of a jj mutation (`src/gui/app_jj.odin:41-69`).
    /// Returns true when the caller should clear the commit message composer.
    pub fn apply_done(self: *State, op: DoneOp, op_id: []const u8) bool {
        self.busy = false;
        switch (op) {
            .commit => {
                self.last_toast = .{ .message = Strings.toast_commit, .undoable = true, .op_id = op_id };
                return true;
            },
            .split => {
                self.last_toast = .{ .message = Strings.toast_split, .undoable = true, .op_id = op_id };
                return true;
            },
            .describe => {
                self.last_toast = .{ .message = Strings.toast_describe, .undoable = true, .op_id = op_id };
                return false;
            },
            .squash => {
                self.last_toast = .{ .message = Strings.toast_squash, .undoable = true, .op_id = op_id };
                return false;
            },
            .abandon => {
                self.last_toast = .{ .message = Strings.toast_abandon, .undoable = true, .op_id = op_id };
                return false;
            },
            .edit => {
                self.last_toast = .{ .message = Strings.toast_edit, .undoable = true, .op_id = op_id };
                return false;
            },
            .discard => {
                self.last_toast = .{ .message = Strings.toast_discard, .undoable = true, .op_id = op_id };
                return false;
            },
            .push => {
                self.last_toast = .{ .message = Strings.toast_pushed, .undoable = false };
                return false;
            },
            .undo => {
                self.last_toast = .{ .message = Strings.toast_undone, .undoable = false };
                return false;
            },
            .restore => {
                self.last_toast = .{ .message = Strings.toast_undone, .undoable = false };
                return false;
            },
        }
    }

    /// Draws the bare-jj notice when `.jj` has no colocated `.git` (`jj_no_git.txt`).
    pub fn draw_bare_notice(ctx: *Context) Error!void {
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "jj_bare_notice",
            .width = .grow,
            .padding_x = .md,
            .padding_y = .md,
            .gap = .sm,
        });
        defer ymui.column_end(ctx);

        _ = try ymui.label(ctx, @src(), Strings.bare_jj_notice, .{
            .tag = "jj_bare_text",
            .color = .muted,
        });
    }

    /// Draws the conflict banner when `@` has conflicts (`src/gui/app_commits.odin:249-310`).
    pub fn draw_conflict_banner(self: *State, ctx: *Context) Error!void {
        if (!self.has_conflicts()) return;

        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "jj_conflict_banner",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .xs,
            .gap = .xs,
            .fill = .code,
            .border = .hairline,
            .border_color = .border,
        });
        defer ymui.column_end(ctx);

        {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .gap = .sm,
                .align_y = .center,
            });
            defer ymui.row_end(ctx);

            _ = try ymui.label(ctx, @src(), "", .{
                .icon = .triangle_alert,
                .color = .warning,
            });
            _ = try ymui.label(ctx, @src(), Strings.conflict_banner, .{
                .tag = "jj_conflict_title",
                .color = .text,
                .role = .small,
            });
            try ymui.spacer(ctx, @src(), .none);

            if (try ymui.buttons.button(ctx, @src(), Strings.resolve_with_agent, .{
                .tag = "jj_resolve_agent",
                .variant = .secondary,
                .size = .compact,
            })) {
                self.pending_action = .resolve_conflicts;
                ctx.refresh(@src());
            }
        }

        if (self.conflict_files.items.len > 0) {
            var count_buf: [32]u8 = undefined;
            const count_text = std.mem.print(
                &count_buf,
                "{d} conflicted",
                .{self.conflict_files.items.len},
            ) catch "conflicted";
            _ = try ymui.label(ctx, @src(), count_text, .{
                .tag = "jj_conflict_count",
                .color = .warning,
                .role = .small,
            });
        }
    }

    /// Draws the changes under `@` (up to `STACK_ROWS_MAX`) in the commit composer
    /// (`src/gui/app_jj.odin:91-124`).
    pub fn draw_stack(self: *State, ctx: *Context) Error!void {
        if (self.changes.items.len <= 1) return;
        const tail = self.changes.items[1..@min(self.changes.items.len, STACK_ROWS_MAX + 1)];

        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "jj_stack",
            .width = .grow,
            .gap = .xs,
        });
        defer ymui.column_end(ctx);

        for (tail, 0..) |ch, idx| {
            _ = try ymui.row_begin(ctx, @src(), .{
                .key = .{ .number = idx },
                .tag = "jj_stack_row",
                .width = .grow,
                .padding_x = .xs,
                .gap = .sm,
                .align_y = .center,
            });
            defer ymui.row_end(ctx);

            _ = try ymui.label(ctx, @src(), ch.id, .{
                .color = .accent,
                .role = .small,
            });
            if (ch.bookmarks.len > 0) {
                _ = try ymui.label(ctx, @src(), ch.bookmarks, .{
                    .color = .text,
                    .role = .small,
                });
            }
            const summary = if (ch.summary.len > 0) ch.summary else Strings.no_description;
            _ = try ymui.label(ctx, @src(), summary, .{
                .color = if (ch.summary.len > 0) .muted else .muted,
                .role = .small,
            });
            try ymui.spacer(ctx, @src(), .none);

            if (!ch.is_immutable()) {
                if (try ymui.buttons.button(ctx, @src(), Strings.edit, .{
                    .key = .{ .number = idx * 2 },
                    .tag = "jj_stack_edit",
                    .variant = .subtle,
                    .size = .compact,
                    .disabled = self.busy,
                })) {
                    self.pending_action = .{ .edit = ch.id };
                    ctx.refresh(@src());
                }
                if (try ymui.buttons.button(ctx, @src(), Strings.abandon, .{
                    .key = .{ .number = idx * 2 + 1 },
                    .tag = "jj_stack_abandon",
                    .variant = .danger,
                    .size = .compact,
                    .disabled = self.busy,
                })) {
                    self.pending_action = .{ .abandon = ch.id };
                    ctx.refresh(@src());
                }
            }
        }
    }

    /// Draws the jj Bookmarks tab body (`src/gui/app_git_tabs.odin:1103-1235`).
    pub fn draw_bookmarks_tab(self: *State, ctx: *Context) Error!void {
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "jj_bookmarks_tab",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .sm,
            .gap = .sm,
        });
        defer ymui.column_end(ctx);

        {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .gap = .xs,
                .align_y = .center,
            });
            defer ymui.row_end(ctx);

            var buf: ymui.text_input.TextBuffer = .{
                .bytes = &self.new_bookmark_bytes,
                .len = self.new_bookmark_len,
            };
            const res = try ymui.text_input.text_input(ctx, @src(), &buf, .{
                .tag = "jj_new_bookmark",
                .placeholder = Strings.new_bookmark_hint,
                .enter = .submit,
                .height = .{ .fixed = ctx.metrics.control_height(.medium) },
            });
            self.new_bookmark_len = buf.len;

            const name = std.mem.trim(u8, buf.text(), " \t\r\n");
            const clicked = try ymui.buttons.button(ctx, @src(), Strings.create, .{
                .tag = "jj_create_bookmark",
                .variant = .primary,
                .size = .compact,
                .disabled = self.busy or name.len == 0,
            });
            if ((clicked or res.submitted) and name.len > 0 and !self.busy) {
                self.pending_action = .{ .create_bookmark = name };
                self.new_bookmark_len = 0;
                ctx.refresh(@src());
            }
        }

        if (self.bookmarks.items.len == 0) {
            _ = try ymui.label(ctx, @src(), Strings.no_bookmarks, .{
                .tag = "jj_no_bookmarks",
                .color = .muted,
                .role = .small,
            });
            return;
        }

        for (self.bookmarks.items, 0..) |bm, idx| {
            const is_open = std.mem.eql(u8, self.open_bookmark(), bm.name);
            _ = try ymui.column_begin(ctx, @src(), .{
                .key = .{ .number = idx },
                .width = .grow,
                .gap = .xs,
            });
            defer ymui.column_end(ctx);

            if (try ymui.buttons.button(ctx, @src(), bm.name, .{
                .key = .{ .number = idx },
                .tag = "jj_bookmark_row",
                .variant = .subtle,
                .size = .compact,
                .on = is_open,
            })) {
                self.toggle_open_bookmark(bm.name);
                ctx.refresh(@src());
            }

            if (is_open) {
                _ = try ymui.row_begin(ctx, @src(), .{
                    .width = .grow,
                    .padding_x = .sm,
                    .gap = .xs,
                });
                defer ymui.row_end(ctx);

                if (try ymui.buttons.button(ctx, @src(), Strings.new_on, .{
                    .key = .{ .number = idx * 3 },
                    .tag = "jj_bm_new_on",
                    .variant = .secondary,
                    .size = .compact,
                    .disabled = self.busy,
                })) {
                    self.pending_action = .{ .new_on = bm.name };
                    ctx.refresh(@src());
                }
                if (!bm.remote) {
                    if (try ymui.buttons.button(ctx, @src(), Strings.delete, .{
                        .key = .{ .number = idx * 3 + 1 },
                        .tag = "jj_bm_delete",
                        .variant = .danger,
                        .size = .compact,
                        .disabled = self.busy,
                    })) {
                        self.pending_action = .{ .delete_bookmark = bm.name };
                        ctx.refresh(@src());
                    }
                }
                if (try ymui.buttons.button(ctx, @src(), Strings.copy_name, .{
                    .key = .{ .number = idx * 3 + 2 },
                    .tag = "jj_bm_copy",
                    .variant = .subtle,
                    .size = .compact,
                })) {
                    self.pending_action = .{ .copy_text = bm.name };
                    ctx.refresh(@src());
                }
            }
        }
    }

    /// Draws the jj Operations tab (`src/gui/app_git_tabs.odin:1565-1623`).
    pub fn draw_operations_tab(self: *State, ctx: *Context) Error!void {
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "jj_ops_tab",
            .width = .grow,
            .padding_x = .sm,
            .padding_y = .sm,
            .gap = .sm,
        });
        defer ymui.column_end(ctx);

        if (try ymui.buttons.button(ctx, @src(), Strings.undo_last, .{
            .tag = "jj_undo_last",
            .icon = .rotate_ccw,
            .variant = .secondary,
            .size = .compact,
            .disabled = self.busy,
        })) {
            self.pending_action = .{ .undo = "" };
            ctx.refresh(@src());
        }

        _ = try ymui.label(ctx, @src(), Strings.operations, .{
            .tag = "jj_ops_header",
            .color = .muted,
            .role = .small,
        });

        if (!self.ops_loaded) {
            _ = try ymui.label(ctx, @src(), Strings.loading, .{
                .tag = "jj_ops_loading",
                .color = .muted,
                .role = .small,
            });
            return;
        }

        for (self.ops.items, 0..) |op, idx| {
            const is_open = std.mem.eql(u8, self.open_op(), op.hash);
            _ = try ymui.column_begin(ctx, @src(), .{
                .key = .{ .number = idx },
                .width = .grow,
                .gap = .xs,
            });
            defer ymui.column_end(ctx);

            var label_buf: [192]u8 = undefined;
            const row_label = std.mem.print(&label_buf, "{s}  {s}", .{ op.short, op.subject }) catch op.short;
            if (try ymui.buttons.button(ctx, @src(), row_label, .{
                .key = .{ .number = idx },
                .tag = "jj_op_row",
                .variant = .subtle,
                .size = .compact,
                .on = is_open,
            })) {
                self.toggle_open_op(op.hash);
                ctx.refresh(@src());
            }

            if (is_open and idx > 0) {
                _ = try ymui.row_begin(ctx, @src(), .{
                    .width = .grow,
                    .padding_x = .sm,
                    .gap = .xs,
                });
                defer ymui.row_end(ctx);

                if (try ymui.buttons.button(ctx, @src(), Strings.restore, .{
                    .key = .{ .number = idx * 2 },
                    .tag = "jj_op_restore",
                    .variant = .danger,
                    .size = .compact,
                    .disabled = self.busy,
                })) {
                    self.pending_action = .{ .restore = op.hash };
                    ctx.refresh(@src());
                }
                if (try ymui.buttons.button(ctx, @src(), Strings.copy_hash, .{
                    .key = .{ .number = idx * 2 + 1 },
                    .tag = "jj_op_copy",
                    .variant = .subtle,
                    .size = .compact,
                })) {
                    self.pending_action = .{ .copy_text = op.hash };
                    ctx.refresh(@src());
                }
            }
        }
    }
};
