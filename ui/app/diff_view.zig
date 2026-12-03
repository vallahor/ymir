//! The right pane: its tab strip (the `Diff` tab with its close button, `+` and the expand
//! button) and the Changes view of the diff. The view's toolbar has the source picker, the
//! `head → base` branches, the line totals and the icon buttons (refresh, collapse or expand
//! all, stacked or split, wrap, whitespace, file tree); under it each changed file has a row:
//! its arrow, a file icon, the folder (dim) and the name (bright), the copy and open buttons and
//! its `+N -M` totals. The file tree beside the list shows `Files N` and the names.
//!
//! The client supplies a unified patch per file. Drawing uses the decoded rows only.

const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const patch = @import("diff_patch.zig");
const body_file = @import("diff_body.zig");
const DiffFind = @import("diff_find.zig");
const App = @import("app.zig").App;
const frame_layout = @import("frame_layout.zig");
pub const git_panel = @import("git_panel.zig");
pub const jj_panel = @import("jj_panel.zig");

const Context = ymui.Context;
const Metrics = ymui.Metrics;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
const SourceLocation = std.lang.SourceLocation;
const Key = @FieldType(ymui.element.BoxOptions, "key");
const assert = std.debug.assert;

pub const Error = ymui.context.Error;

/// The files the view keeps; the rest of a longer list does not show.
pub const FILES_MAX: u32 = 256;
/// The bytes of all the paths of the list.
pub const PATH_BYTES_MAX: u32 = 32 << 10;
/// The bytes of a branch name.
pub const BRANCH_BYTES_MAX: u32 = 128;
/// The toolbar's mark of a stale Git view (src/i18n/i18n.odin:1542).
const STALE_LABEL = "Changed";
/// The copy button shows its check this long after a click.
pub const COPIED_MS: u64 = 1500;
const REVEAL_MS: u32 = 1200;
const FileIndex = enum(u32) { _ };
const Reveal = struct { file: FileIndex, chip: ymui.Id };
const RevealTint = struct { file: FileIndex, percent: u8 };
/// The bytes of a test tag with a row number (`copy_N`).
const TAG_BYTES_MAX = 24;
/// The bytes of a compact count with its sign (`+12.3k`).
const COUNT_BYTES_MAX = 24;
/// The line height of the pixel metrics at the ui scale 1.
const PIXEL_LINE: f32 = 20;

/// A source with at most this many body lines starts with its sections open; a larger source
/// starts with them closed, so that one big file does not push the other files out of view
/// (reference: src/gui/app_diff.odin:26).
pub const DEFAULT_OPEN_LINES = 400;

pub const LoadError = patch.LoadError || error{ TooManyFiles, PathsTooLong, BranchTooLong };

const ymir_client = @import("ymir_client");
const wire = ymir_client.wire;
/// A changed file as the data gives it.
pub const FileInput = ymir_client.diff.FileInput;
const TurnRef = ymir_client.diff.TurnRef;
const TURNS_MAX = ymir_client.diff.TURNS_MAX;

/// The source picker's choice: what the panel lists.
pub const Pick = enum {
    /// The working tree against its base (`diff_changes`).
    changes,
    /// Every recorded edit of the session (`diff_all`).
    all,
    /// The uncommitted changes (`tab_uncommitted`).
    uncommitted,
    /// The newest turn with changes (`diff_last`): it follows each new turn.
    last,
    /// The turn `DiffView.turn` (`diff_turn`).
    turn,

    /// The source comes from the timeline's recorded edits, not from Git.
    pub fn recorded(pick: Pick) bool {
        return switch (pick) {
            .changes, .uncommitted => false,
            .all, .last, .turn => true,
        };
    }
};

/// The bytes of a source label (`Turn N · prompt`).
const SOURCE_LABEL_BYTES_MAX = 96;

/// A changed file of the list.
pub const File = struct {
    icon: ymui.command.FileIcon,
    path_start: u32,
    path_len: u32,
    old_path_start: u32 = 0,
    old_path_len: u32 = 0,
    add: u32,
    del: u32,
    status: wire.VcsFileStatus = .modified,
    is_test: bool = false,
    /// Its section is open: the arrow points down.
    open: bool,
};

/// Metadata for the active worker worktree diff source (`app_panel.odin:485-550`).
pub const WorkerContext = struct {
    active: bool = false,
    shared: bool = false,
    removed: bool = false,
    worktree_bytes: [256]u8 = undefined,
    worktree_len: u16 = 0,
    base_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    base_len: u8 = 0,

    pub fn worktree(ctx: *const WorkerContext) []const u8 {
        return ctx.worktree_bytes[0..ctx.worktree_len];
    }

    pub fn base(ctx: *const WorkerContext) []const u8 {
        return ctx.base_bytes[0..ctx.base_len];
    }

    pub fn set(
        ctx: *WorkerContext,
        active: bool,
        wt: []const u8,
        base_ref: []const u8,
        shared: bool,
        removed: bool,
    ) void {
        ctx.active = active;
        ctx.shared = shared;
        ctx.removed = removed;
        const wlen = @min(wt.len, ctx.worktree_bytes.len);
        @memcpy(ctx.worktree_bytes[0..wlen], wt[0..wlen]);
        ctx.worktree_len = @intCast(wlen);
        const blen = @min(base_ref.len, ctx.base_bytes.len);
        @memcpy(ctx.base_bytes[0..blen], base_ref[0..blen]);
        ctx.base_len = @intCast(blen);
    }

    pub fn clear(ctx: *WorkerContext) void {
        ctx.* = .{};
    }
};

const FOLDED_DIRS_MAX = 128;
const TREE_NODES_MAX = FILES_MAX * 2;
const TREE_INDENT_PX: f32 = 8;
const ERROR_BYTES_MAX = 256;

const TreeNode = struct {
    is_dir: bool,
    depth: u8,
    file_index: u32,
    /// Path in `tree_text` (folder path for dirs, full path for files).
    path_start: u32,
    path_len: u32,
    /// Display name in `tree_text` (compacted `"a / b"` for dirs, basename for files).
    name_start: u32,
    name_len: u32,
};

pub const FileStatusBadge = struct {
    color: ColorToken,
    letter: []const u8,
};

/// Choose a semantic color and status letter for each tree file.
/// reference: src/gui/app_panel.odin:680-688 (file_status)
pub fn file_status(file: File) FileStatusBadge {
    return switch (file.status) {
        .added => .{ .color = .success, .letter = "A" },
        .deleted => .{ .color = .danger, .letter = "D" },
        .renamed => .{ .color = .warning, .letter = "R" },
        .modified => if (file.old_path_len > 0)
            .{ .color = .warning, .letter = "R" }
        else
            .{ .color = .accent, .letter = "M" },
    };
}

/// What a click in the pane asks of the frame.
pub const Action = union(enum) {
    none,
    refresh,
    /// The tab's ✕: the pane hides (as Cmd+D).
    close,
    /// The expand button: the pane takes the whole frame.
    maximize,
    /// "Restore layout": the cards come back.
    restore,
    add_selection,
    open_file: FileIndex,
    focus_terminal,
    close_terminal: TerminalTabs.Id,
};

pub const Launcher = enum { closed, center, right, worker, session };
pub const Surface = enum(u8) { diff, git, files, plan, nets, pulls };
pub const LauncherChoice = enum(u8) { diff, files, plan, nets, terminal };
pub const LauncherRequest = struct { choice: LauncherChoice, owner: Launcher };
const TerminalTabs = @import("TerminalTabs.zig");

/// Optional inline staging action requested from a file row in `DiffView`.
pub const StageAction = union(enum) {
    stage_file: u32,
    unstage_file: u32,
    discard_file: u32,
};

/// Per-session preserved state for the Changes/Diff panel (`src/gui/app_panel_keep.odin:19-29`).
pub const PanelKeep = struct {
    seen: bool = false,
    pick: Pick = .changes,
    turn: u32 = 0,
    picked_file: ?u32 = null,
    open_mask: [FILES_MAX]bool = @splat(false),
    open_count: u32 = 0,
    scroll: f32 = 0,
    scroll_h: f32 = 0,
    scroll_x: f32 = 0,
    /// The list's top row (`Body.first`) and its line selection: the view's own scroll.
    first: u32 = 0,
    selection: @FieldType(body_file.Body, "selection") = null,
};

/// Which git streams have answered for a parked project (`src/gui/app_panel_keep.odin:87-91`).
pub const GitHold = enum(u8) {
    unc,
    br,
    cm,
};

/// Bitset of held/stale git streams.
pub const GitHoldSet = struct {
    bits: u8 = 0,

    pub const empty: GitHoldSet = .{};

    fn mask(kind: GitHold) u8 {
        return @as(u8, 1) << @as(u3, @intCast(@backingInt(kind)));
    }

    pub fn contains(self: GitHoldSet, kind: GitHold) bool {
        return (self.bits & mask(kind)) != 0;
    }

    pub fn insert(self: *GitHoldSet, kind: GitHold) void {
        self.bits |= mask(kind);
    }

    pub fn remove(self: *GitHoldSet, kind: GitHold) void {
        self.bits &= ~mask(kind);
    }

    pub fn count(self: GitHoldSet) u32 {
        return @popCount(self.bits);
    }
};

/// Parked per-project git summary while another project is on screen (`src/gui/app_panel_keep.odin:94-103`).
pub const GitParkEntry = struct {
    dir_bytes: [256]u8 = undefined,
    dir_len: u16 = 0,
    first_path_bytes: [256]u8 = undefined,
    first_path_len: u16 = 0,
    file_count: u32 = 0,
    have: GitHoldSet = .empty,
    stamp: u64 = 0,

    pub fn dir(entry: *const GitParkEntry) []const u8 {
        return entry.dir_bytes[0..entry.dir_len];
    }

    pub fn first_path(entry: *const GitParkEntry) []const u8 {
        return entry.first_path_bytes[0..entry.first_path_len];
    }
};

/// Bounded LRU store of parked project git views (max `git_panel.PARK_MAX`).
/// reference: src/gui/app_panel_keep.odin:103, 180-247
pub const GitParkStore = struct {
    entries: [git_panel.PARK_MAX]GitParkEntry = undefined,
    len: usize = 0,
    clock: u64 = 0,
    hold: GitHoldSet = .empty,
    stale: GitHoldSet = .empty,

    pub fn park(
        store: *GitParkStore,
        dir: []const u8,
        first_path: []const u8,
        file_count: u32,
        have: GitHoldSet,
    ) void {
        store.clock += 1;
        var slot: usize = store.len;
        for (store.entries[0..store.len], 0..) |*e, i| {
            if (std.mem.eql(u8, e.dir(), dir)) {
                slot = i;
                break;
            }
        }
        if (slot == store.len) {
            if (store.len < git_panel.PARK_MAX) {
                store.len += 1;
            } else {
                // Evict least recently parked entry.
                slot = 0;
                for (store.entries[1..store.len], 1..) |e, i| {
                    if (e.stamp < store.entries[slot].stamp) slot = i;
                }
            }
        }
        var entry: GitParkEntry = .{
            .file_count = file_count,
            .have = have,
            .stamp = store.clock,
        };
        const dlen = @min(dir.len, entry.dir_bytes.len);
        @memcpy(entry.dir_bytes[0..dlen], dir[0..dlen]);
        entry.dir_len = @intCast(dlen);
        const plen = @min(first_path.len, entry.first_path_bytes.len);
        @memcpy(entry.first_path_bytes[0..plen], first_path[0..plen]);
        entry.first_path_len = @intCast(plen);
        store.entries[slot] = entry;
    }

    pub fn unpark(store: *GitParkStore, dir: []const u8) ?GitParkEntry {
        store.hold = .empty;
        store.stale = .empty;
        for (store.entries[0..store.len], 0..) |e, i| {
            if (std.mem.eql(u8, e.dir(), dir)) {
                store.hold = e.have;
                store.entries[i] = store.entries[store.len - 1];
                store.len -= 1;
                return e;
            }
        }
        return null;
    }

    /// Checks whether the next answer for `kind` is held; returns true if held (caller keeps
    /// old view), marking `stale` when `same` is false (`src/gui/app_panel_keep_test.odin:68-72`).
    pub fn check_held(store: *GitParkStore, kind: GitHold, same: bool) bool {
        if (!store.hold.contains(kind)) return false;
        store.hold.remove(kind);
        if (!same) store.stale.insert(kind);
        return true;
    }
};

/// The sizes of the pane in the unit of its metrics.
pub const Sizes = struct {
    /// The tab strip, its active tab, the space before a tab's icon, its close button and
    /// the strip's square buttons.
    strip: f32,
    tab_height: f32,
    tab_pad: f32,
    tab_gap: f32,
    tab_close: f32,
    strip_button: f32,
    hover_top: f32,
    hover_height: f32,
    launcher_width: f32,
    /// The toolbar's row, its labelled buttons and its square icon buttons.
    toolbar: f32,
    label_button: f32,
    tool_button: f32,
    /// A button of the stacked or split pair.
    segment: f32,
    /// The widest head branch name, and the pane width up to which "vs" replaces the arrow.
    head_max: f32,
    narrow: f32,
    /// A file's row, the arrow's and the icon's width, and the row's buttons.
    row: f32,
    row_icon: f32,
    row_button: f32,
    /// The file tree's width.
    tree: f32,

    const PIXELS: Sizes = .{
        .strip = 32,
        .tab_height = 30,
        .tab_pad = 10,
        .tab_gap = 7,
        .tab_close = 14,
        .strip_button = 24,
        .hover_top = 2,
        .hover_height = 25,
        .launcher_width = 236,
        .toolbar = 34,
        .label_button = 26,
        .tool_button = 24,
        .segment = 20,
        .head_max = 192,
        .narrow = 320,
        .row = 32,
        .row_icon = 16,
        .row_button = 20,
        .tree = 200,
    };

    const CELLS: Sizes = .{
        .strip = 1,
        .tab_height = 1,
        .tab_pad = 1,
        .tab_gap = 1,
        .tab_close = 1,
        .strip_button = 2,
        .hover_top = 0,
        .hover_height = 1,
        .launcher_width = 28,
        .toolbar = 1,
        .label_button = 1,
        .tool_button = 2,
        .segment = 2,
        .head_max = 20,
        .narrow = 36,
        .row = 1,
        .row_icon = 2,
        .row_button = 2,
        .tree = 16,
    };

    pub fn of(frame_metrics: *const Metrics) Sizes {
        return switch (frame_metrics.unit) {
            .cell => CELLS,
            .pixel => scaled(frame_metrics.line / PIXEL_LINE),
        };
    }

    fn scaled(scale: f32) Sizes {
        assert(scale > 0);
        var sizes = PIXELS;
        inline for (@typeInfo(Sizes).@"struct".field_names) |name| {
            @field(sizes, name) = @field(PIXELS, name) * scale;
        }
        return sizes;
    }
};

/// The Changes view: the files, the branches and the toolbar's toggles.
pub const DiffView = struct {
    gpa: std.mem.Allocator,
    rows: patch.Store = .{},
    body: body_file.Body = .{},
    find: DiffFind = .{},
    /// A diff load waits: Refresh spins (src/gui/app_panel.odin:387).
    loading: bool = false,
    wants_refresh: bool = false,
    /// The Git view was kept from before, and Git now says otherwise: "Changed" until a
    /// Refresh (src/gui/app_panel.odin:385).
    stale: bool = false,
    surface: Surface = .diff,
    /// An opened file has its own tab beside Diff; true while that tab is on screen
    /// (reference: src/gui/app_panel.odin:91-110, app_surfaces.odin:132-135).
    file_shown: bool = false,
    git_is_jj: bool = false,
    launcher_choice: ?LauncherChoice = null,
    launcher_request: ?LauncherRequest = null,
    terminal_requested: bool = false,
    pull_tab: ?@import("github.zig").Number = null,
    source: enum { pending, git, recorded } = .pending,
    probe_source: bool = false,
    /// The source picker's choice; `turn` is its turn number (1: the first) for `.turn`.
    pick: Pick = .changes,
    turn: u32 = 0,
    /// Git has no worktree here: the picker offers only the recorded sources.
    no_git: bool = false,
    source_menu: bool = false,
    source_button: ymui.Id = .none,
    base_menu: bool = false,
    base_button: ymui.Id = .none,
    jump: ?u32 = null,
    launcher: Launcher = .closed,
    worker_menu_owner: ymui.Id = .none,
    /// The tabs that drag a panel to another dock place: Main (the chat) and the panel tab.
    dock_main: ymui.Id = .none,
    dock_views: ymui.Id = .none,
    files: [FILES_MAX]File = undefined,
    count: u32 = 0,
    paths: [PATH_BYTES_MAX]u8 = undefined,
    paths_len: u32 = 0,
    head_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    head_len: u8 = 0,
    base_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    base_len: u8 = 0,
    reveal: ?Reveal = null,
    /// The toolbar's toggles.
    split: bool = false,
    wrap: bool = true,
    /// Show whitespace-only changes. Pilcrow selects the inverse (ignore whitespace).
    whitespace: bool = false,
    /// Hide files flagged `is_test` by the server (`app_panel.odin:431-439`).
    hide_tests: bool = false,
    tests_count: u32 = 0,
    /// Server truncated the diff preview (`app_panel.odin:222-230`).
    truncated: bool = false,
    error_bytes: [ERROR_BYTES_MAX]u8 = undefined,
    error_len: u16 = 0,
    worker: WorkerContext = .{},
    tree: bool = false,
    folded_dirs: [FOLDED_DIRS_MAX]u64 = undefined,
    folded_dirs_len: u8 = 0,
    picked_file: ?u32 = null,
    /// The toolbar's controls, kept while its retained view replays: their tooltips.
    tool_ids: std.enums.EnumArray(Tool, ymui.Id) = .initFill(.none),
    /// The file whose path was copied last, and when.
    copied: ?u32 = null,
    copied_at_ms: u64 = 0,
    /// When enabled, file rows render inline stage (`+`) buttons.
    stage_buttons: bool = false,
    pending_stage_action: ?StageAction = null,

    /// A snapshot has no Git stat stream. Use the default tracked-path order.
    pub fn load(
        view: *DiffView,
        files: []const FileInput,
        head_name: []const u8,
        base_name: []const u8,
    ) LoadError!void {
        if (files.len > FILES_MAX) return error.TooManyFiles;
        // Only the descriptors move. Patch bytes and their highlights stay together.
        var sorted: [FILES_MAX]FileInput = undefined;
        const items = sorted[0..files.len];
        @memcpy(items, files);
        for (items) |file| if (file.path.len > PATH_BYTES_MAX) return error.PathsTooLong;
        std.sort.pdq(FileInput, items, {}, path_less);
        return view.load_ordered(items, head_name, base_name);
    }

    fn path_less(_: void, lhs: FileInput, rhs: FileInput) bool {
        return std.mem.order(u8, lhs.path, rhs.path) == .lt;
    }

    /// Git already put the files in its configured order. Keep it.
    pub fn load_ordered(
        view: *DiffView,
        files: []const FileInput,
        head_name: []const u8,
        base_name: []const u8,
    ) LoadError!void {
        if (files.len > FILES_MAX) return error.TooManyFiles;
        if (head_name.len > BRANCH_BYTES_MAX) return error.BranchTooLong;
        if (base_name.len > BRANCH_BYTES_MAX) return error.BranchTooLong;
        var bytes: usize = 0;
        for (files) |file| bytes += file.path.len + file.old_path.len;
        if (bytes > PATH_BYTES_MAX) return error.PathsTooLong;
        try view.rows.load(view.gpa, files);
        view.find.invalidate();
        view.source = .git;
        view.jump = null;
        view.body = .{};
        view.paths_len = 0;
        view.tests_count = 0;
        view.error_len = 0;
        const open = view.rows.body_lines() <= DEFAULT_OPEN_LINES;
        for (files, 0..) |file, index| {
            const start = view.paths_len;
            @memcpy(view.paths[start..][0..file.path.len], file.path);
            view.paths_len += @intCast(file.path.len);
            const old_start = view.paths_len;
            if (file.old_path.len > 0) {
                @memcpy(view.paths[old_start..][0..file.old_path.len], file.old_path);
                view.paths_len += @intCast(file.old_path.len);
            }
            const status: wire.VcsFileStatus = if (file.status != .modified)
                file.status
            else switch (view.rows.section(@intCast(index)).kind) {
                .added => .added,
                .deleted => .deleted,
                .changed => if (file.old_path.len > 0) .renamed else .modified,
            };
            if (file.is_test) view.tests_count += 1;
            view.files[index] = .{
                .icon = .from_path(file.path),
                .path_start = start,
                .path_len = @intCast(file.path.len),
                .old_path_start = old_start,
                .old_path_len = @intCast(file.old_path.len),
                .add = file.add,
                .del = file.del,
                .status = status,
                .is_test = file.is_test,
                .open = open,
            };
        }
        view.count = @intCast(files.len);
        @memcpy(view.head_bytes[0..head_name.len], head_name);
        view.head_len = @intCast(head_name.len);
        @memcpy(view.base_bytes[0..base_name.len], base_name);
        view.base_len = @intCast(base_name.len);
        view.copied = null;
        view.reveal = null;
        view.picked_file = null;
    }

    /// A timeline path chip opens its matching section even if it was already visible.
    pub fn reveal_file(
        view: *DiffView,
        ctx: *Context,
        chip: ymui.Id,
        path_bytes: []const u8,
    ) Error!void {
        if (view.find_path(path_bytes)) |index| {
            try ymui.animation.animate(ctx, @src(), chip, 0, .{
                .from = 32,
                .to = 0,
                .duration_ms = REVEAL_MS,
                .easing = .linear,
                .pacing = .decorative,
            });
            view.files[index].open = true;
            view.reveal = .{ .file = @fromBackingInt(index), .chip = chip };
            ctx.refresh(@src());
        }
    }

    pub fn find_path(view: *const DiffView, path_bytes: []const u8) ?u32 {
        for (0..view.count) |i| {
            const index: u32 = @intCast(i);
            if (std.mem.eql(u8, view.path(index), path_bytes)) return index;
        }
        return null;
    }

    /// The file chip opens at an exact or nearest new-side line.
    pub fn focus_recorded(view: *DiffView, path_bytes: []const u8, line: ?u32) bool {
        if (view.source != .recorded) return false;
        const file = view.find_path(path_bytes) orelse return false;
        var first: u32 = 0;
        for (view.files[0..file], 0..) |other, i| {
            first += 1;
            if (other.open) first += view.rows.section(@intCast(i)).count;
        }
        view.files[file].open = true;
        view.body.selection = null;
        const row = if (line) |number| view.rows.line_row(file, number) else null;
        view.body.revealed_row = row;
        view.jump = first + if (row) |index| 1 + index - view.rows.section(file).first else 0;
        view.surface = .diff;
        view.file_shown = false;
        return true;
    }

    /// Scroll the list so that the file's header row is a third down the view.
    pub fn jump_to(view: *DiffView, file: u32) void {
        assert(file < view.count);
        var first: u32 = 0;
        for (view.files[0..file], 0..) |other, i| {
            if (view.hide_tests and other.is_test) continue;
            first += 1;
            if (other.open) first += view.rows.section(@intCast(i)).count;
        }
        view.jump = first;
    }

    pub fn set_base(view: *DiffView, name: []const u8) void {
        const len = @min(name.len, BRANCH_BYTES_MAX);
        @memcpy(view.base_bytes[0..len], name[0..len]);
        view.base_len = @intCast(len);
    }

    pub fn set_error(view: *DiffView, message: []const u8) void {
        const len = @min(message.len, ERROR_BYTES_MAX);
        @memcpy(view.error_bytes[0..len], message[0..len]);
        view.error_len = @intCast(len);
    }

    pub fn error_text(view: *const DiffView) []const u8 {
        return view.error_bytes[0..view.error_len];
    }

    pub fn visible_count(view: *const DiffView) u32 {
        if (!view.hide_tests) return view.count;
        var n: u32 = 0;
        for (view.files[0..view.count]) |file| {
            if (!file.is_test) n += 1;
        }
        return n;
    }

    fn is_dir_folded(view: *const DiffView, dir_path: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, dir_path);
        for (view.folded_dirs[0..view.folded_dirs_len]) |item| {
            if (item == h) return true;
        }
        return false;
    }

    fn set_dir_folded(view: *DiffView, dir_path: []const u8, folded: bool) void {
        const h = std.hash.Wyhash.hash(0, dir_path);
        for (view.folded_dirs[0..view.folded_dirs_len], 0..) |item, i| {
            if (item == h) {
                if (!folded) {
                    view.folded_dirs[i] = view.folded_dirs[view.folded_dirs_len - 1];
                    view.folded_dirs_len -= 1;
                }
                return;
            }
        }
        if (folded and view.folded_dirs_len < FOLDED_DIRS_MAX) {
            view.folded_dirs[view.folded_dirs_len] = h;
            view.folded_dirs_len += 1;
        }
    }

    fn reveal_tint(view: *DiffView, ctx: *Context) Error!?RevealTint {
        const reveal = view.reveal orelse return null;
        const value = try ymui.animation.animation_value(ctx, @src(), reveal.chip, 0) orelse 0;
        if (value > 0) return .{ .file = reveal.file, .percent = @intFromFloat(@round(value)) };
        view.reveal = null;
        return null;
    }

    pub fn clear(view: *DiffView) void {
        view.rows.deinit(view.gpa);
        view.* = .{ .gpa = view.gpa };
    }

    pub fn path(view: *const DiffView, index: u32) []const u8 {
        assert(index < view.count);
        const file = view.files[index];
        return view.paths[file.path_start..][0..file.path_len];
    }

    pub fn head(view: *const DiffView) []const u8 {
        return view.head_bytes[0..view.head_len];
    }

    /// The base branch; HEAD when the data names none.
    pub fn base(view: *const DiffView) []const u8 {
        if (view.base_len == 0) return "HEAD";
        return view.base_bytes[0..view.base_len];
    }

    pub const Totals = struct { add: u64, del: u64 };

    /// The added and the removed lines of all visible files (excluding hidden test files).
    pub fn totals(view: *const DiffView) Totals {
        var add: u64 = 0;
        var del: u64 = 0;
        for (view.files[0..view.count]) |file| {
            if (view.hide_tests and file.is_test) continue;
            add += file.add;
            del += file.del;
        }
        return .{ .add = add, .del = del };
    }

    /// One visible section is open: the toolbar offers Collapse all, else Expand all.
    pub fn any_open(view: *const DiffView) bool {
        for (view.files[0..view.count]) |file| {
            if (view.hide_tests and file.is_test) continue;
            if (file.open) return true;
        }
        return false;
    }

    pub fn take_stage_action(view: *DiffView) ?StageAction {
        const a = view.pending_stage_action;
        view.pending_stage_action = null;
        return a;
    }

    /// Saves the current DiffView browsing state into `keep` (`src/gui/app_panel_keep.odin:123-139`).
    pub fn save_keep(view: *const DiffView, keep: *PanelKeep, scroll: f32, scroll_h: f32) void {
        keep.seen = true;
        keep.pick = view.pick;
        keep.turn = view.turn;
        keep.picked_file = view.picked_file;
        keep.open_count = view.count;
        for (view.files[0..view.count], 0..) |file, i| {
            keep.open_mask[i] = file.open;
        }
        keep.scroll = scroll;
        keep.scroll_h = scroll_h;
        keep.first = view.body.first;
        keep.selection = view.body.selection;
    }

    /// Puts a view's kept choices back on the files of its source, after they loaded: the
    /// open sections, the picked file, the scroll and the selection (`d.put`,
    /// src/gui/app_panel_keep.odin:159).
    pub fn put_keep(view: *DiffView, keep: *const PanelKeep) void {
        assert(keep.seen);
        if (keep.open_count == view.count) {
            for (view.files[0..view.count], keep.open_mask[0..view.count]) |*file, open| {
                file.open = open;
            }
        }
        view.picked_file = null;
        if (keep.picked_file) |file| if (file < view.count) {
            view.picked_file = file;
        };
        view.body.first = keep.first;
        view.body.selection = keep.selection;
    }

    /// Restores DiffView browsing state from `keep` (`src/gui/app_panel_keep.odin:141-165`).
    pub fn load_keep(view: *DiffView, keep: *const PanelKeep) void {
        if (!keep.seen) return;
        view.pick = keep.pick;
        view.turn = keep.turn;
        view.picked_file = keep.picked_file;
        const n = @min(view.count, keep.open_count);
        for (0..n) |i| {
            view.files[i].open = keep.open_mask[i];
        }
    }
};

/// A toolbar control with a tooltip.
const Tool = enum { source, counts, refresh, all, stacked, split, wrap, ws, tests, tree };

/// The tooltip of a toolbar control in the view's state: the EN strings of the reference
/// (src/gui/app_panel.odin:346 toolbar_items, :405 toolbar_views).
fn tool_tip(view: *const DiffView, control: Tool, buffer: *[64]u8) []const u8 {
    return switch (control) {
        .source => if (view.pick.recorded()) "Exact recorded edit/write patches only, " ++
            "not all worktree changes. Repeated edits count again. Shell commands and " ++
            "missing patches are not included." else "",
        .counts => if (view.pick.recorded()) "Recorded patch totals for all visible files " ++
            "in the selected session or turn, not just the selected file. Repeated edits " ++
            "count again. Hidden test files and unrecorded changes are excluded. Git " ++
            "worktree totals are net changes." else "Net Git changes for all visible files " ++
            "in this source, not just the selected file. Hidden test files are excluded. " ++
            "Transcript edit totals can count repeated edits and omit command-produced changes.",
        .refresh => if (view.loading)
            "Refreshing diff…"
        else if (view.stale)
            "Changed since you were here: refresh"
        else
            "Refresh diff",
        .all => if (view.any_open()) "Collapse all files" else "Expand all files",
        .stacked => "Stacked view",
        .split => "Split view",
        .wrap => if (view.wrap) "Disable line wrapping" else "Enable line wrapping",
        .ws => if (view.pick != .changes)
            "Hiding whitespace works on the Branch source only (staging needs exact patches)"
        else if (view.whitespace)
            "Hide whitespace changes"
        else
            "Show whitespace changes",
        .tests => if (!view.hide_tests)
            "Hide test files"
        else if (view.tests_count == 1)
            "Show 1 hidden test file"
        else
            std.mem.print(
                buffer,
                "Show {d} hidden test files",
                .{view.tests_count},
            ) catch "Show hidden test files",
        .tree => if (view.tree) "Hide file tree" else "Show file tree",
    };
}

/// The hovered control's tooltip, also while the toolbar's view replays.
fn tool_tips(view: *const DiffView, ctx: *Context) Error!void {
    for (std.enums.values(Tool)) |control| {
        const id = view.tool_ids.get(control);
        var buf: [64]u8 = undefined;
        if (id != .none) try ymui.tooltip(ctx, id, tool_tip(view, control, &buf), .below);
    }
}

pub const DrawOptions = struct {
    width: f32,
    code_font: i32,
    project_open: bool = false,
    terminals: ?*TerminalTabs = null,
    /// The opened file: its tab stays beside Diff while the diff shows.
    files: ?*@import("files_view.zig") = null,
    /// The turns with recorded changes, newest first: the picker's Runs rows.
    turns: []const TurnRef = &.{},
    /// A diff load waits.
    loading: bool = false,
};

/// The pane: the tab strip, then the Changes view. `maxed`: the pane covers the frame, and the
/// strip offers "Restore layout" in place of the expand button.
pub fn draw(view: *DiffView, ctx: *Context, maxed: bool, options: DrawOptions) Error!Action {
    const width = options.width;
    const sizes: Sizes = .of(&ctx.metrics);
    view.loading = options.loading;
    const pane = try ymui.column_begin(ctx, @src(), .{
        .tag = "diff_view",
        .width = .grow,
        .height = .grow,
    });
    const pane_width = if (ctx.box_of(pane)) |box| box.width else sizes.narrow + 1;
    const action = try panel_strip(view, ctx, sizes, maxed, options.files, options.terminals);
    if (ctx.metrics.unit == .pixel) try frame_layout.body_begin(ctx, @src());
    if (try draw_toolbar(view, ctx, sizes, pane_width, width)) ctx.refresh(@src());
    if (view.worker.active) try draw_worker_source_context(view, ctx, sizes, pane_width);
    if (try source_menu(view, ctx, options.turns)) view.wants_refresh = true;
    if (try base_menu(view, ctx)) view.wants_refresh = true;
    if (view.truncated) {
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "diff_truncated",
            .width = .grow,
            .padding_x = .md,
            .padding_y = .xs,
            .fill = .code,
            .border = .thin,
            .border_sides = .{ .left = false, .right = false, .top = false },
        });
        _ = try ymui.label(
            ctx,
            @src(),
            "This preview exceeds the size limit. Changes shown are incomplete. " ++
                "Totals include all changes.",
            .{ .role = .small, .color = .muted },
        );
        ymui.row_end(ctx);
    }
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
    const visible = view.visible_count();
    const show_empty = view.error_len > 0 or
        (view.source != .pending and visible == 0);
    const files_action: Action = if (show_empty) empty: {
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "diff_empty",
            .width = .grow,
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
            .padding_x = .md,
            .gap = .sm,
        });
        const icon: Icon = .file_diff;
        _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .faint });
        var empty_buf: [192]u8 = undefined;
        const msg = empty_state_text(view, &empty_buf);
        _ = try ymui.label(ctx, @src(), msg, .{
            .role = .small,
            .color = if (view.error_len > 0) .danger else .faint,
        });
        ymui.column_end(ctx);
        break :empty .none;
    } else try draw_files(view, ctx, sizes, options);
    if (view.tree and visible > 0) try draw_tree(view, ctx, sizes);
    ymui.row_end(ctx);
    if (ctx.metrics.unit == .pixel) ymui.column_end(ctx);
    ymui.column_end(ctx);
    if (view.wants_refresh) {
        view.wants_refresh = false;
        return .refresh;
    }
    return if (action == .none) files_action else action;
}

/// The theme draws the notebook outline: its `tab_outline` color has alpha.
fn tab_outline(ctx: *const Context) bool {
    return ctx.metrics.unit == .pixel and ctx.options.theme.rgba(.tab_outline).a != 0;
}

/// Opens the active tab at the bottom. Clay paints a border after the children, so the strip
/// line lies over the tab; a floating box paints after it. Its fill covers the line between
/// the two sides, and its own side borders keep the corners where the sides meet the line.
fn tab_opening(ctx: *Context) Error!void {
    const id = try ctx.make_id(@src(), .none);
    var declaration = ymui.element.box_declaration(ctx, .{
        .width = .grow,
        .height = .{ .fixed = 1 / ctx.metrics.density },
        .fill = .tab_active,
        .border = .hairline,
        .border_color = .tab_outline,
        .border_sides = .{ .top = false, .bottom = false },
        .overlay_border = true,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .attach_points = .{ .element = .left_bottom, .parent = .left_bottom },
        .pointer_capture_mode = .passthrough,
        .z_index = ctx.layer.z(),
    };
    try ctx.open(id, declaration, .{
        .color = .tab_active,
        .border = .hairline,
        .border_color = .tab_outline,
    });
    ctx.close();
}

pub fn strip_begin(ctx: *Context, sizes: Sizes, tag: []const u8) Error!void {
    const outline = tab_outline(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = tag,
        .width = .grow,
        .height = .{ .fixed = sizes.strip },
        .fill = if (ctx.metrics.unit == .pixel) .tab_bar else .none,
        .border = if (outline) .hairline else .none,
        .border_color = .tab_outline,
        .border_sides = .{ .left = false, .top = false, .right = false },
        .overlay_border = true,
        .align_y = .end,
    });
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = sizes.tab_height },
        .gap = .tab_gap,
    });
}

pub fn strip_end(ctx: *Context) void {
    ymui.row_end(ctx);
    ymui.row_end(ctx);
}

const PanelTab = enum { panel_tab, open_file_tab };

fn tab_begin(
    ctx: *Context,
    sizes: Sizes,
    tab: PanelTab,
    on: bool,
    insets: ymui.element.Insets,
) Error!ymui.Id {
    const outline = tab_outline(ctx);
    const id = try ymui.row_begin(ctx, @src(), .{
        .tag = @tagName(tab),
        .height = .{ .fixed = sizes.tab_height },
        .insets = insets,
        .square_bottom = ctx.metrics.unit == .pixel,
        .join = if (ctx.metrics.unit == .pixel and !outline) .flush_left else .none,
        .fill = if (!on) .none else if (ctx.metrics.unit == .pixel) .tab_active else .raised,
        .radius = if (outline) .none else .round,
        .border = if (outline) .hairline else .none,
        .border_color = .tab_outline,
        .border_sides = .{ .bottom = false },
        .overlay_border = true,
        .align_y = .center,
    });
    if (outline) try tab_opening(ctx);
    const inset = switch (tab) {
        .panel_tab => sizes.tab_pad,
        .open_file_tab => @max(sizes.tab_pad, ctx.text_advance(.small, " ") + 1),
    };
    try space(ctx, @src(), inset);
    return id;
}

pub const TabAction = enum { none, select, close, pin };
pub const CenterTab = struct {
    id: ymui.Id,
    tag: []const u8,
    label: []const u8,
    worker: bool = false,
    /// A worker tab's role icon (a supervisor's diamond); null: none.
    role_icon: ?Icon = null,
    pinned: bool = false,
    icon_color: ColorToken = .muted,
    active: bool,
    underlined: bool = false,
    /// The small icon before the label (a dock panel's kind); none: no icon.
    icon: Icon = .none,
    /// The tag of the × that closes the tab; empty: no ×. A worker tab always has one.
    close_tag: []const u8 = "",
    /// The strip's first tab: its left edge is the card's.
    first: bool = true,
};

/// The width of a tab with an icon and a × but no label: what a label leaves to the rest.
pub fn tab_chrome(sizes: Sizes) f32 {
    // The icon is no wider than the × button.
    return sizes.tab_pad + sizes.tab_close + 2 * sizes.tab_gap + sizes.tab_close +
        sizes.tab_pad / 2 + sizes.tab_gap;
}

/// The hit box stays the full height, even when its background is the shorter hover pill.
/// reference: src/gui/app_tabs.odin:262-330 (tab_strip_tab): pad, icon, label, ×, half a pad.
pub fn center_tab(view: *DiffView, ctx: *Context, sizes: Sizes, tab: CenterTab) Error!TabAction {
    const id = tab.id;
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null, .click = false });
    const outline = tab.active and tab_outline(ctx);
    try ymui.element.box_open(ctx, id, .{
        .tag = tab.tag,
        .height = .{ .fixed = sizes.tab_height },
        .direction = .column,
        .fill = if (tab.active)
            if (ctx.metrics.unit == .pixel) .tab_active else .surface
        else
            .none,
        .radius = if (outline) .none else .round,
        .square_bottom = true,
        .join = if (!tab.active or outline)
            .none
        else if (!tab.worker and tab.first) .flush_left else .curved,
        .border = if (outline) .hairline else .none,
        .border_color = .tab_outline,
        .border_sides = .{ .bottom = false },
        .overlay_border = true,
    });
    if (outline) try tab_opening(ctx);
    _ = try ymui.box_begin(ctx, @src(), .{ .height = .{ .fixed = sizes.hover_top } });
    ymui.box_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{
        .height = .{ .fixed = sizes.hover_height },
        .fill = if (!tab.active and hit.hovered) .hover else .none,
        .radius = .inner,
        .align_y = .center,
    });
    try space(ctx, @src(), sizes.tab_pad);
    if (tab.role_icon) |role_icon| {
        _ = try ymui.label(ctx, @src(), role_icon.glyph(), .{
            .icon = role_icon,
            .color = tab.icon_color,
        });
        try space(ctx, @src(), sizes.tab_gap);
    }
    if (tab.pinned) {
        _ = try ymui.label(ctx, @src(), Icon.oct_pin.glyph(), .{
            .icon = .oct_pin,
            .color = .muted,
        });
        try space(ctx, @src(), sizes.tab_gap);
    }
    if (tab.icon != .none) {
        _ = try ymui.label(ctx, @src(), tab.icon.glyph(), .{
            .icon = tab.icon,
            .icon_size = .small,
            .color = if (tab.active) .text else .muted,
            .wrap = .none,
        });
        try space(ctx, @src(), sizes.tab_gap);
    }
    _ = try ymui.label(ctx, @src(), tab.label, .{
        .role = .small,
        .color = if (tab.active) .text else .muted,
        .wrap = .none,
    });
    var closed = false;
    const close_tag = if (tab.worker) "worker_close" else tab.close_tag;
    if (close_tag.len > 0) {
        try space(ctx, @src(), sizes.tab_gap);
        closed = try square(ctx, @src(), .close, sizes.tab_close, false, false, close_tag);
    }
    try space(ctx, @src(), if (close_tag.len > 0) sizes.tab_pad / 2 else sizes.tab_pad);
    ymui.row_end(ctx);
    if (tab.underlined) {
        const thickness: f32 = @floatFromInt(ctx.metrics.border(.thin));
        _ = try ymui.box_begin(ctx, @src(), .{
            .height = .{ .fixed = sizes.tab_height - sizes.hover_top -
                sizes.hover_height - thickness },
        });
        ymui.box_end(ctx);
        _ = try ymui.box_begin(ctx, @src(), .{
            .tag = "active_tab_line",
            .width = .grow,
            .height = .{ .fixed = thickness },
            .fill = .accent,
        });
        ymui.box_end(ctx);
    }
    const pin = if (tab.worker) try worker_menu(view, ctx, id, hit, tab.pinned) else false;
    ymui.box_end(ctx);
    if (pin) return .pin;
    // Dispatch the close first so its events do not also select the tab.
    if (closed) return .close;
    if (hit.target) |target| {
        // Main drags the chat panel anywhere; a worker tab moves along its strip.
        const axis: ymui.drag.Axis = if (tab.worker) .horizontal else .both;
        if (ymui.drag.source(ctx, @src(), target, .tab, axis)) return .select;
    }
    return .none;
}

fn worker_menu(
    view: *DiffView,
    ctx: *Context,
    id: ymui.Id,
    hit: ymui.element.Interaction,
    pinned: bool,
) Error!bool {
    if (hit.target) |target| for (ctx.frame_events()) |*event| {
        if (event.data != .mouse or ctx.match(event, target, @src()) != .yes) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        ctx.handle(event, @src());
        view.worker_menu_owner = id;
        view.launcher = .worker;
        ctx.refresh(@src());
    };
    if (view.launcher != .worker or view.worker_menu_owner != id) return false;
    _ = try ymui.layer_begin(ctx, @src(), .{ .placement = .below, .trap = true, .card = .{
        .tag = "view_menu",
        .direction = .column,
        .padding = .sm,
        .fill = .surface,
        .border = .thin,
        .radius = .round,
    } });
    defer ymui.layer_end(ctx);
    if (try ymui.list_item(ctx, @src(), if (pinned) "Unpin tab" else "Pin tab", .{
        .tag = "worker_pin",
        .icon = .oct_pin,
    })) {
        view.launcher = .closed;
        return true;
    }
    return false;
}

pub fn main_strip(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    app: *App,
    underlined: bool,
) Error!bool {
    try strip_begin(ctx, sizes, "center_tabs");
    const active = app.active_worker_tab();
    view.dock_main = try ctx.make_id(@src(), .none);
    const main = try center_tab(view, ctx, sizes, .{
        .id = view.dock_main,
        .tag = "main_tab",
        .label = "Main",
        .active = active == null,
        .underlined = underlined,
    });
    if (main == .select and active != null) {
        const widx = app.workers.index_at(active.?);
        app.workers.plan_popups[widx] = false;
        app.worker_plan_popup_open = false;
        app.activate_worker_tab(null);
        ctx.refresh(@src());
    }
    const picked = try view_launcher(view, ctx, sizes, .center, app, &app.terminals);
    var act: TabAction = .none;
    var index: u32 = 0;
    var ids: [@import("worker_tabs.zig").WORKERS_MAX]ymui.Id = undefined;
    for (0..app.worker_tab_count()) |i| {
        const worker: u32 = @intCast(i);
        var buf: [TAG_BYTES_MAX]u8 = undefined;
        // Use the session identity: a fresh roster may assign the worker another index.
        ids[i] = try ctx.make_id(@src(), .{
            .number = app.workers.view_keys[app.workers.index_at(worker)],
        });
        var label_buf: [WORKER_TAB_BYTES_MAX]u8 = undefined;
        const result = try center_tab(view, ctx, sizes, .{
            .id = ids[i],
            .tag = std.mem.print(&buf, "worker_tab_{d}", .{worker}) catch unreachable,
            .label = worker_tab_caption(app.worker_tab_label(worker), &label_buf),
            .active = active == worker,
            .worker = true,
            .role_icon = app.workers.role_icon(worker),
            .icon_color = app.workers.icon_color(worker),
            .pinned = app.worker_tab_pinned(worker),
        });
        if (result != .none) {
            act = result;
            index = worker;
        }
    }
    try drop_worker(ctx, app, ids[0..app.worker_tab_count()]);
    strip_end(ctx);
    // The tab list must stay valid until all its elements close.
    switch (act) {
        .none => return picked,
        .select => app.activate_worker_tab(index),
        .close => app.close_worker_tab(index),
        .pin => app.toggle_worker_tab_pin(index),
    }
    ctx.refresh(@src());
    return picked;
}

const WORKER_TAB_RUNES: usize = 28;
const WORKER_TAB_BYTES_MAX: usize = WORKER_TAB_RUNES * 4 + 3;

/// Truncate a worker tab label to `WORKER_TAB_RUNES` codepoints with "…" (app_tabs.odin:397-407).
fn worker_tab_caption(raw: []const u8, buffer: *[WORKER_TAB_BYTES_MAX]u8) []const u8 {
    var count: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        if (count == WORKER_TAB_RUNES) {
            const trimmed = std.mem.trimEnd(u8, raw[0..index], " \t\r\n");
            const ellipsis = "…";
            @memcpy(buffer[0..trimmed.len], trimmed);
            @memcpy(buffer[trimmed.len..][0..ellipsis.len], ellipsis);
            return buffer[0 .. trimmed.len + ellipsis.len];
        }
        const seq = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
        index = @min(raw.len, index + seq);
        count += 1;
    }
    return raw;
}

/// Resolve both directions after all sources have seen the release. The insertion
/// marker uses the same group-clamped slot that will receive the drop.
fn drop_worker(ctx: *Context, app: *App, ids: []const ymui.Id) Error!void {
    if (ctx.drag.name != .tab or ctx.drag.phase == .idle or ctx.drag.phase == .armed) return;
    const from: u32 = @intCast(std.mem.findScalar(ymui.Id, ids, ctx.drag.owner) orelse return);
    const strip_id = ctx.scope.items[ctx.scope.items.len - 1];
    const strip = ctx.target_of(strip_id) orelse return;
    if (!ymui.drag.over(ctx, @src(), strip, .tab)) return;
    var slot: u32 = 0;
    for (ids) |id| {
        const box = ctx.box_of(id) orelse return;
        if (ctx.drag.position.x < box.center().x) break;
        slot += 1;
    }
    const dest = app.workers.destination(from, slot);
    if (ymui.drag.take(ctx, @src(), strip, .tab) != null) {
        app.workers.move(from, dest);
        ctx.refresh(@src());
        return;
    }
    if (dest == from) return;
    const edge = ctx.box_of(ids[dest]) orelse return;
    const line: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const x = if (from < dest) edge.x + edge.width else edge.x;
    try ymui.drag.preview(ctx, @src(), .{
        .x = x - line,
        .y = edge.y,
        .width = line * 2,
        .height = edge.height,
    }, .{ .fill = .accent, .tag = "tab_insertion" });
}

pub fn panel_strip(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    maxed: bool,
    files: ?*@import("files_view.zig"),
    terminals: ?*TerminalTabs,
) Error!Action {
    var action: Action = .none;
    try strip_begin(ctx, sizes, "panel_tabs");
    const opened = if (files) |state| state.open_path() else null;
    // reference: src/gui/app_panel.odin:91-110: over Diff an opened file is its own tab. A click
    // on Diff hides the file (surf_hide), a click on the file tab shows it (surf_show).
    const beside_diff = view.surface == .diff and opened != null;
    const base = try tab_begin(ctx, sizes, .panel_tab, !(beside_diff and view.file_shown), .{
        .top = .xs,
        .bottom = .tab_gap,
    });
    const icon: Icon = switch (view.surface) {
        .diff => .file_diff,
        .git => .git_branch,
        .files => .folder,
        .plan => .list_todo,
        .pulls => .git_pull_request,
        .nets => .layers,
    };
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{
        .color = .strong,
        .icon = icon,
        .icon_size = .small,
        .wrap = .none,
    });
    try space(ctx, @src(), sizes.tab_gap);
    const title = switch (view.surface) {
        .diff => "Diff",
        .git => if (view.git_is_jj) "jj" else "Git",
        .files => "Files",
        .plan => "Plan",
        .pulls => "Pull requests",
        .nets => "Nets",
    };
    if (opened != null or view.pull_tab != null) {
        if (try ymui.button(ctx, @src(), title, .{
            .style = .subtle,
            .tag = "files_back",
            .role = .small,
        })) {
            if (beside_diff) {
                view.file_shown = false;
            } else {
                if (files) |state| state.open_len = 0;
                view.pull_tab = null;
            }
            ctx.refresh(@src());
        }
    } else {
        _ = try ymui.label(ctx, @src(), title, .{
            .color = .text,
            .role = .small,
            .type_style = .caption,
            .wrap = .none,
        });
    }
    try space(ctx, @src(), sizes.tab_gap);
    if (try square(ctx, @src(), .close, sizes.tab_close, false, false, "tab_close")) {
        action = .close;
    }
    try space(ctx, @src(), if (ctx.metrics.unit == .cell) sizes.tab_gap else sizes.tab_pad / 2);
    ymui.row_end(ctx);
    if (opened) |name| {
        // reference: src/gui/app_panel.odin:98 and app_surfaces.odin:132-135,163: the File
        // tab shows the .File icon, the base name and an x that closes the file.
        const file_on = !beside_diff or view.file_shown;
        const file_tab = try tab_begin(ctx, sizes, .open_file_tab, file_on, .{
            .top = .xs,
            .bottom = .tab_gap,
        });
        _ = try ymui.label(ctx, @src(), Icon.file.glyph(), .{
            .color = .strong,
            .icon = .file,
            .icon_size = .small,
            .wrap = .none,
        });
        try space(ctx, @src(), sizes.tab_gap);
        _ = try ymui.label(ctx, @src(), std.fs.path.basenamePosix(name), .{
            .color = .text,
            .role = .small,
            .type_style = .caption,
            .wrap = .none,
        });
        try space(ctx, @src(), sizes.tab_gap);
        const close_tag = "file_tab_close";
        const closed = try square(ctx, @src(), .close, sizes.tab_close, false, false, close_tag);
        if (closed) {
            if (files) |state| state.open_len = 0;
            view.file_shown = false;
            ctx.refresh(@src());
        }
        try space(ctx, @src(), if (ctx.metrics.unit == .cell) sizes.tab_gap else sizes.tab_pad / 2);
        ymui.row_end(ctx);
        if (!file_on and !closed) if (ctx.target_of(file_tab)) |target| {
            if (ymui.element.clicked(ctx, @src(), target)) {
                view.file_shown = true;
                ctx.refresh(@src());
            }
        };
    }
    // The panel tab drags the views panel; a click on it leaves a terminal for the surface.
    view.dock_views = base;
    if (ctx.target_of(base)) |target| {
        if (ymui.drag.source(ctx, @src(), target, .tab, .both) and action != .close) {
            if (terminals) |tabs| if (tabs.selected != null) {
                tabs.selected = null;
                ctx.refresh(@src());
            };
        }
    }
    if (terminals) |tabs| {
        const tab_action = try terminal_tabs(ctx, sizes, tabs);
        if (action == .none) action = tab_action;
    }
    try ymui.spacer(ctx, @src(), .none);
    _ = try view_launcher(view, ctx, sizes, .right, null, terminals);
    if (maxed) {
        if (try ymui.button(ctx, @src(), "Restore layout", .{
            .tag = "panel_restore",
            .style = .subtle,
            .on = true,
        })) {
            action = .restore;
        }
    } else if (try square(ctx, @src(), .expand, sizes.strip_button, false, false, "panel_max")) {
        action = .maximize;
    }
    strip_end(ctx);
    return action;
}

fn terminal_tabs(ctx: *Context, sizes: Sizes, tabs: *TerminalTabs) Error!Action {
    var action: Action = .none;
    for (tabs.slots) |slot| {
        const tab = slot orelse continue;
        const number = @backingInt(tab.id);
        const selected = tab.id == tabs.selected;
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = number },
            .height = .{ .fixed = sizes.tab_height },
            .gap = .tab_gap,
            .insets = .{ .left = .md, .right = .md, .top = .xs, .bottom = .tab_gap },
            .square_bottom = true,
            .radius = .round,
            .fill = if (selected) ctx.options.theme.panel_fill else .none,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);
        var title: [24]u8 = undefined;
        const label = std.mem.print(&title, "Terminal {d}", .{number}) catch unreachable;
        if (try ymui.button(ctx, @src(), label, .{
            .tag = "terminal_tab",
            .style = .subtle,
            .role = .small,
            .on = selected,
        })) {
            tabs.selected = tab.id;
            action = .focus_terminal;
        }
        if (try square(ctx, @src(), .close, sizes.tab_close, false, false, "terminal_close")) {
            action = .{ .close_terminal = tab.id };
        }
    }
    return action;
}

/// Both strips open the same choices. Keep rows disabled until their views exist.
fn view_launcher(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    owner: Launcher,
    app: ?*App,
    terminals: ?*TerminalTabs,
) Error!bool {
    assert(owner != .closed);
    const tag = if (owner == .center) "center_plus" else "surf_plus";
    // Center the launcher in the same content lane as the tab label. Its hit box
    // remains the button size; the strip, not the icon, provides the alignment.
    const center = owner == .center;
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .text = tag },
        .height = if (center) .{ .fixed = sizes.tab_height } else .fit,
        .insets = if (center) .{ .top = .xs, .bottom = .tab_gap } else .{},
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    if (try square(ctx, @src(), .plus, sizes.strip_button, view.launcher == owner, false, tag)) {
        view.launcher = if (view.launcher == owner) .closed else owner;
        view.launcher_choice = null;
        ctx.refresh(@src());
    }
    if (view.launcher != owner) return false;
    _ = try ymui.layer_begin(ctx, @src(), .{
        .placement = if (owner == .center) .below else .below_right,
        .trap = true,
        .card = .{
            .tag = "view_menu",
            .direction = .column,
            .width = .{ .fixed = sizes.launcher_width },
            .padding = .sm,
            .fill = .surface,
            .border = .thin,
            .radius = .round,
        },
    });
    defer ymui.layer_end(ctx);
    const picked = try ymui.list_item(ctx, @src(), "Diff", .{
        .tag = "view_diff",
        .icon = .file_diff,
        .selected = view.launcher_choice == .diff,
    });
    const files_picked = try ymui.list_item(ctx, @src(), "Files", .{
        .tag = "view_files",
        .icon = .folder,
        .selected = view.launcher_choice == .files,
    });
    if (files_picked) {
        view.launcher_request = .{ .choice = .files, .owner = owner };
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    const plan_picked = try ymui.component.menu_item(ctx, @src(), "Plan", "P", .{
        .tag = "view_plan",
        .icon = .list_todo,
        .selected = view.launcher_choice == .plan,
    });
    if (plan_picked) {
        view.launcher_request = .{ .choice = .plan, .owner = owner };
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    const nets_picked = try ymui.component.menu_item(ctx, @src(), "Nets", "N", .{
        .tag = "view_nets",
        .icon = .layers,
        .selected = view.launcher_choice == .nets,
    });
    if (nets_picked) {
        view.launcher_request = .{ .choice = .nets, .owner = owner };
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    if (terminals) |tabs| {
        if (ctx.metrics.unit == .pixel and tabs.available) {
            if (try ymui.component.menu_item(ctx, @src(), "Terminal", "T", .{
                .tag = "view_terminal",
                .icon = .terminal,
                .selected = view.launcher_choice == .terminal,
            })) {
                view.launcher_request = .{ .choice = .terminal, .owner = owner };
                view.launcher = .closed;
                ctx.refresh(@src());
            }
        }
        if (picked or files_picked or plan_picked or nets_picked) {
            tabs.selected = null;
        }
    }
    const names = .{ "Image", "/btw" };
    const icons = .{ .file, .message_square };
    inline for (names, icons) |name, icon| {
        _ = try ymui.list_item(ctx, @src(), name, .{
            .key = .{ .text = name },
            .icon = icon,
            .disabled = true,
        });
    }
    if (app) |current| for (0..current.worker_count()) |i| {
        const worker: u32 = @intCast(i);
        var buf: [TAG_BYTES_MAX]u8 = undefined;
        if (try ymui.list_item(ctx, @src(), current.worker_label(worker), .{
            .key = .{ .number = worker },
            .tag = std.mem.print(&buf, "worker_open_{d}", .{worker}) catch unreachable,
            .icon = .square,
        })) {
            current.open_worker(worker);
            view.launcher = .closed;
            ctx.refresh(@src());
        }
    };
    if (picked) {
        view.launcher_request = .{ .choice = .diff, .owner = owner };
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    return picked or files_picked or nets_picked;
}

/// Source-specific empty state message (`app_panel.odin:236-246`).
pub fn empty_state_text(view: *const DiffView, buffer: *[192]u8) []const u8 {
    if (view.error_len > 0) return view.error_text();
    if (view.pick.recorded() or view.source == .recorded) return "No recorded patches.";
    if (view.pick == .uncommitted) return "No uncommitted changes";
    if (view.worker.active and view.worker.removed) return "Worker worktree was removed";
    const base_name = if (view.worker.active and view.worker.base().len > 0)
        view.worker.base()
    else
        view.base();
    return std.mem.print(buffer, "No changes vs {s}", .{base_name}) catch "No changes vs HEAD";
}

/// Measure controls only: source details must never consume their width budget.
/// reference: src/gui/app_panel.odin:449-481 (worker_toolbar_width)
pub fn worker_toolbar_width(view: *const DiffView, ctx: *const Context, sizes: Sizes) f32 {
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / PIXEL_LINE else 1;
    var label_buffer: [SOURCE_LABEL_BYTES_MAX]u8 = undefined;
    const source = source_label(&label_buffer, view);
    var w: f32 = ctx.text_advance(.ui, source) + ctx.text_advance(.small, "▾") + 16 * scale;
    var n: u32 = 2; // source and grow spacer
    if (view.count > 0) {
        const t = view.totals();
        var add_buf: [COUNT_BYTES_MAX]u8 = undefined;
        var del_buf: [COUNT_BYTES_MAX]u8 = undefined;
        w += ctx.text_advance(.mono, signed_count(&add_buf, '+', t.add)) +
            ctx.text_advance(.mono, signed_count(&del_buf, '-', t.del)) +
            2 * scale;
        n += 3;
        w += sizes.tool_button;
        n += 1;
    }
    if (!view.pick.recorded()) {
        w += sizes.tool_button;
        n += 1;
        if (view.stale) {
            w += ctx.text_advance(.small, STALE_LABEL);
            n += 1;
        }
    }
    // Segmented pair + wrap + ws + tree.
    w += 2 * sizes.segment + 6 * scale + 3 * sizes.tool_button;
    n += 4;
    if (view.tests_count > 0) {
        w += sizes.tool_button;
        n += 1;
    }
    return w + (12 + @as(f32, @floatFromInt(n - 1)) * 4) * scale;
}

const ELLIPSIS = "…";
/// The source label keeps this many logical pixels of text before the head branch shrinks.
const SOURCE_TEXT_MIN = 48;

/// How the toolbar fits its pane: two rows or one, the room of the source label's text and
/// the width of the head branch's box.
const ToolbarFit = struct {
    compact: bool,
    source: []const u8,
    source_room: f32,
    head_width: f32,
};

/// The children of a toolbar row: their widths and their count.
const RowWidth = struct {
    width: f32 = 0,
    count: u32 = 0,

    fn add(row: *RowWidth, width: f32) void {
        row.width += width;
        row.count += 1;
    }

    fn total(row: RowWidth, pad: f32, gap: f32) f32 {
        assert(row.count > 0);
        return 2 * pad + row.width + gap * @as(f32, @floatFromInt(row.count - 1));
    }
};

/// Measures the toolbar's rows. The views move to a second row when one row does not fit
/// (src/gui/app_panel.odin:282, toolbar_rows :312-343); in the main pane too, so that no
/// control falls past the pane edge. Where the first row is still too wide, the source label
/// ellipsizes, then the head branch's box (already cut at `head_max`, :360) shrinks.
fn toolbar_fit(
    view: *const DiffView,
    ctx: *const Context,
    sizes: Sizes,
    pane_width: f32,
    source: []const u8,
) ToolbarFit {
    const m = &ctx.metrics;
    const branches = view.head_len > 0 and !view.worker.active;
    const head_label = ctx.label_size(.{ .role = .small, .style = .caption }, view.head());
    const head_full = @min(
        m.text_width(head_label.width) + m.gap(.label_overhang),
        sizes.head_max,
    );
    var fit: ToolbarFit = .{
        .compact = false,
        .source = source,
        .source_room = std.math.inf(f32),
        .head_width = head_full,
    };
    if (m.unit != .pixel) return fit;
    const gap = m.gap(.sm);
    const small_icon = command_icon_side(ctx, .small);
    const picker = m.gap(.picker_lead) + gap + small_icon + m.gap(.picker_tail);
    const source_label_size = ctx.label_size(.{ .role = .ui, .style = .body }, source);
    const source_text = m.text_width(source_label_size.width);
    var first: RowWidth = .{};
    first.add(picker + source_text);
    if (branches) {
        first.add(head_full);
        const vs = ctx.label_size(.{ .role = .small }, "vs").width;
        first.add(if (pane_width <= sizes.narrow) m.text_width(vs) else small_icon);
        const base = ctx.label_size(.{ .role = .small, .style = .caption }, view.base()).width;
        first.add(picker + m.text_width(base));
    }
    first.add(0); // the spacer
    if (view.count > 0) {
        const t = view.totals();
        var add_buffer: [COUNT_BYTES_MAX]u8 = undefined;
        var del_buffer: [COUNT_BYTES_MAX]u8 = undefined;
        const stat: ymui.metrics.LabelType = .{ .role = .mono, .style = .stat };
        var counts_width: f32 = 0;
        if (t.add > 0) {
            const add_text = signed_count(&add_buffer, '+', t.add);
            counts_width += m.text_width(ctx.label_size(stat, add_text).width);
        }
        if (t.del > 0) {
            if (t.add > 0) counts_width += gap;
            const del_text = signed_count(&del_buffer, '-', t.del);
            counts_width += m.text_width(ctx.label_size(stat, del_text).width);
        }
        first.add(counts_width);
        first.add(m.gap(.xs));
    }
    if (view.stale and !view.pick.recorded()) {
        first.add(m.text_width(ctx.label_size(.{ .role = .small }, STALE_LABEL).width));
    }
    first.add(sizes.tool_button); // refresh
    if (view.count > 0) first.add(sizes.tool_button); // expand or collapse all
    var one = first;
    one.add(3 * m.gap(.xs) + 2 * sizes.segment);
    one.add(sizes.tool_button); // wrap
    one.add(sizes.tool_button); // whitespace
    if (view.tests_count > 0) one.add(sizes.tool_button);
    one.add(sizes.tool_button); // tree
    const pad = m.gap(.toolbar_pad);
    fit.compact = if (view.worker.active)
        worker_toolbar_width(view, ctx, sizes) > pane_width
    else
        one.total(pad, gap) > pane_width;
    var excess = (if (fit.compact) first else one).total(pad, gap) - pane_width;
    if (excess <= 0) return fit;
    const scale = m.line / PIXEL_LINE;
    const source_cut = @min(excess, @max(source_text - SOURCE_TEXT_MIN * scale, 0));
    fit.source_room = source_text - source_cut;
    excess -= source_cut;
    if (branches) fit.head_width = @max(head_full - @max(excess, 0), 0);
    return fit;
}

/// The side of an icon label of `size` in a pixel frame (ymui measures icons by this rule).
fn command_icon_side(ctx: *const Context, size: ymui.command.IconSize) f32 {
    assert(ctx.metrics.unit == .pixel);
    return size.pixels(.chevron_down) * ctx.metrics.line / 20;
}

/// Keeps the head of `text` with "…" so that it fits in `max_width`, at a UTF-8 boundary.
fn clip_head_utf8(
    ctx: *const Context,
    kind: ymui.metrics.LabelType,
    text: []const u8,
    max_width: f32,
    buffer: []u8,
) []const u8 {
    assert(text.len + ELLIPSIS.len <= buffer.len);
    const m = &ctx.metrics;
    if (m.text_width(ctx.label_size(kind, text).width) <= max_width) return text;
    var lo: usize = 0;
    var hi: usize = text.len;
    // The longest head that fits: `lo` fits, `hi + 1` does not.
    while (lo < hi) {
        var mid = (lo + hi + 1) / 2;
        while (mid > lo and mid < text.len and (text[mid] & 0xC0) == 0x80) mid -= 1;
        if (mid == lo) break;
        @memcpy(buffer[0..mid], text[0..mid]);
        @memcpy(buffer[mid..][0..ELLIPSIS.len], ELLIPSIS);
        const width = m.text_width(ctx.label_size(kind, buffer[0 .. mid + ELLIPSIS.len]).width);
        if (width <= max_width) lo = mid else hi = mid - 1;
    }
    while (lo > 0 and lo < text.len and (text[lo] & 0xC0) == 0x80) lo -= 1;
    @memcpy(buffer[0..lo], text[0..lo]);
    @memcpy(buffer[lo..][0..ELLIPSIS.len], ELLIPSIS);
    return buffer[0 .. lo + ELLIPSIS.len];
}

/// Draws the toolbar (one row normally, two compact rows when a pane is narrow);
/// true when a toggle changed the view.
/// reference: src/gui/app_panel.odin:279-445 (toolbar, toolbar_rows, toolbar_items, toolbar_views)
fn draw_toolbar(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
    width: f32,
) Error!bool {
    const before: [6]bool = .{
        view.split,
        view.wrap,
        view.whitespace,
        view.hide_tests,
        view.tree,
        view.any_open(),
    };
    const totals = view.totals();
    var label_buffer: [SOURCE_LABEL_BYTES_MAX]u8 = undefined;
    const fit = toolbar_fit(view, ctx, sizes, pane_width, source_label(&label_buffer, view));
    const compact = fit.compact;
    var fit_buffer: [SOURCE_LABEL_BYTES_MAX + ELLIPSIS.len]u8 = undefined;
    const body: ymui.metrics.LabelType = .{ .role = .ui, .style = .body };
    const source = clip_head_utf8(ctx, body, fit.source, fit.source_room, &fit_buffer);
    const key = view_key.hash(.{ .toolbar = .{
        .source = source,
        .width = width,
        .head_width = fit.head_width,
        .narrow = pane_width <= sizes.narrow,
        .head = view.head(),
        .base = view.base(),
        .has_files = view.count > 0,
        .added = totals.add,
        .deleted = totals.del,
        .controls = before,
        .tests_present = view.tests_count > 0,
        .compact = compact,
        .loading = view.loading,
        .spin_ms = if (view.loading) ctx.now_ms else 0,
        .stale = view.stale,
    } });
    if (compact) {
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "diff_toolbar_compact",
            .width = .grow,
        });
        defer ymui.column_end(ctx);
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "diff_toolbar",
            .width = .grow,
            .height = .{ .fixed = sizes.toolbar },
            .padding_x = .toolbar_pad,
            .gap = .sm,
            .align_y = .center,
            .border = .thin,
            .border_sides = .{ .left = false, .right = false, .top = false },
            .clip_x = true,
        });
        try draw_toolbar_items(view, ctx, sizes, pane_width, fit.head_width, source, totals);
        ymui.row_end(ctx);
        // The second row has no border (app_panel.odin:330-342).
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "diff_toolbar_row2",
            .width = .grow,
            .height = .{ .fixed = sizes.toolbar },
            .padding_x = .toolbar_pad,
            .gap = .sm,
            .align_y = .center,
            .clip_x = true,
        });
        try draw_toolbar_views(view, ctx, sizes);
        ymui.row_end(ctx);
        try tool_tips(view, ctx);
        const after: [6]bool = .{
            view.split,
            view.wrap,
            view.whitespace,
            view.hide_tests,
            view.tree,
            view.any_open(),
        };
        return !std.meta.eql(before, after);
    }

    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "diff_toolbar",
        .width = .grow,
        .height = .{ .fixed = sizes.toolbar },
        // The bottom border must not move the single terminal row above its clip.
        .padding = if (ctx.metrics.unit == .cell) .sm else .none,
        .padding_x = .toolbar_pad,
        .gap = if (ctx.metrics.unit == .pixel) .sm else .xs,
        .align_y = .center,
        .border = .thin,
        .border_sides = .{ .left = false, .right = false, .top = false },
        .reserve_border = ctx.metrics.unit == .cell,
        .clip_x = true,
    });
    if (try ymui.view.begin(ctx, @src(), key)) {
        defer ymui.view.end(ctx);
        try draw_toolbar_items(view, ctx, sizes, pane_width, fit.head_width, source, totals);
        try draw_toolbar_views(view, ctx, sizes);
    } else {
        ymui.row_end(ctx);
        try tool_tips(view, ctx);
        return false;
    }
    ymui.row_end(ctx);
    try tool_tips(view, ctx);
    const after: [6]bool = .{
        view.split,
        view.wrap,
        view.whitespace,
        view.hide_tests,
        view.tree,
        view.any_open(),
    };
    return !std.meta.eql(before, after);
}

fn draw_toolbar_items(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
    head_width: f32,
    source: []const u8,
    totals: DiffView.Totals,
) Error!void {
    const picker = try label_button(ctx, @src(), sizes, "source", source, .ui);
    view.source_button = picker.id;
    view.tool_ids.set(.source, picker.id);
    view.tool_ids.set(.counts, .none);
    if (picker.fired) {
        view.source_menu = !view.source_menu;
        view.base_menu = false;
        ctx.refresh(@src());
    }
    if (view.head_len > 0 and !view.worker.active) {
        try draw_branches(view, ctx, sizes, pane_width, head_width);
    }
    try ymui.spacer(ctx, @src(), .none);
    if (view.count > 0) {
        const counts_id = try ymui.row_begin(ctx, @src(), .{
            .tag = "diff_counts",
            .align_y = .center,
        });
        try counts(ctx, totals.add, totals.del, ctx.metrics.gap(.sm));
        ymui.row_end(ctx);
        view.tool_ids.set(.counts, counts_id);
        try space(ctx, @src(), ctx.metrics.gap(.xs));
    }
    const button = sizes.tool_button;
    const ids = &view.tool_ids;
    const stale = view.stale and !view.pick.recorded();
    if (stale) {
        _ = try ymui.label(ctx, @src(), STALE_LABEL, .{
            .role = .small,
            .color = .warning,
            .wrap = .none,
        });
    }
    const refresh = if (view.loading)
        try square_with(ctx, @src(), .none, .loader_circle, .medium, button, .{
            .tag = "refresh",
            .spin = true,
        })
    else
        try tool(ctx, @src(), .refresh, button, stale, false, "refresh");
    ids.set(.refresh, refresh.id);
    view.wants_refresh = refresh.fired;
    if (refresh.fired) view.stale = false;
    ids.set(.all, .none);
    if (view.count > 0) {
        const open = view.any_open();
        const icon: Icon = if (open) .collapse_all else .expand_all;
        const all = try tool(ctx, @src(), icon, sizes.tool_button, false, false, "all");
        ids.set(.all, all.id);
        if (all.fired) {
            for (view.files[0..view.count]) |*file| {
                if (view.hide_tests and file.is_test) continue;
                file.open = !open;
            }
            view.body.clear_selection();
        }
    }
}

fn draw_toolbar_views(view: *DiffView, ctx: *Context, sizes: Sizes) Error!void {
    _ = sizes;
    try ymui.elements.mount(ctx, DiffView, view, render_toolbar_views);
    const ids = &view.tool_ids;
    ids.set(.stacked, ctx.find_tag("stacked") orelse .none);
    ids.set(.split, ctx.find_tag("split") orelse .none);
    ids.set(.wrap, ctx.find_tag("wrap") orelse .none);
    ids.set(.ws, ctx.find_tag("ws") orelse .none);
    ids.set(.tests, if (view.tests_count > 0) ctx.find_tag("tests") orelse .none else .none);
    ids.set(.tree, ctx.find_tag("tree") orelse .none);
}

fn render_toolbar_views(
    view: *DiffView,
    window: *ymui.elements.Window,
    cx: *ymui.elements.Cx(DiffView),
) ymui.elements.Element {
    const sizes: Sizes = .of(window.metrics_of());
    const gap: ymui.metrics.Space = if (window.metrics_of().unit == .pixel) .sm else .xs;
    const div = ymui.elements.div;
    const IconButton = ymui.components.IconButton;
    // Whitespace is a Git flag of the Branch source: recorded patches are what they are.
    const branch = view.pick == .changes;
    var row = div().flex_row().gap(gap).items_center()
        .child(
            div().tag("views").flex_row().p(.xs).gap(.xs).bg(.background).rounded(.card)
                .items_center()
                .child(
                    IconButton.fixed("stacked", .stacked, sizes.segment)
                        .tag("stacked")
                        .no_tab_stop()
                        .selected(!view.split)
                        .on_click(cx.listener(pick_stacked)),
                )
                .child(
                IconButton.fixed("split", .split, sizes.segment)
                    .tag("split")
                    .no_tab_stop()
                    .selected(view.split)
                    .on_click(cx.listener(pick_split)),
            ),
        )
        .child(
            IconButton.fixed("wrap", .wrap, sizes.tool_button)
                .tag("wrap")
                .no_tab_stop()
                .selected(view.wrap)
                .on_click(cx.listener(toggle_wrap)),
        )
        .child(
        IconButton.fixed("ws", .whitespace, sizes.tool_button)
            .tag("ws")
            .no_tab_stop()
            .selected(!view.whitespace and branch)
            .disabled(!branch)
            .on_click(cx.listener(toggle_ws)),
    );
    if (view.tests_count > 0) {
        row = row.child(
            IconButton.fixed("tests", .flask_conical_off, sizes.tool_button)
                .tag("tests")
                .no_tab_stop()
                .selected(view.hide_tests)
                .on_click(cx.listener(toggle_tests)),
        );
    }
    return row.child(
        IconButton.fixed("tree", .tree, sizes.tool_button)
            .tag("tree")
            .no_tab_stop()
            .selected(view.tree)
            .on_click(cx.listener(toggle_tree)),
    );
}

fn pick_stacked(view: *DiffView, _: *ymui.elements.Cx(DiffView)) void {
    view.split = false;
}

fn pick_split(view: *DiffView, _: *ymui.elements.Cx(DiffView)) void {
    view.split = true;
}

fn toggle_wrap(view: *DiffView, _: *ymui.elements.Cx(DiffView)) void {
    view.wrap = !view.wrap;
}

fn toggle_ws(view: *DiffView, _: *ymui.elements.Cx(DiffView)) void {
    view.whitespace = !view.whitespace;
}

fn toggle_tests(view: *DiffView, _: *ymui.elements.Cx(DiffView)) void {
    view.hide_tests = !view.hide_tests;
}

fn toggle_tree(view: *DiffView, _: *ymui.elements.Cx(DiffView)) void {
    view.tree = !view.tree;
}

/// Worker source context row: read-only worker Git or shared worktree notice, tail-clipped
/// worktree path, and `merge-base(base, HEAD)` comparison label.
/// reference: src/gui/app_panel.odin:485-550 (worker_source_context, worker_source_detail)
fn draw_worker_source_context(
    view: *const DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
) Error!void {
    const git_source = !view.pick.recorded();
    const label = if (!git_source)
        "Transcript patches"
    else if (view.worker.shared)
        "Shared worktree changes"
    else
        "Read-only worker Git";
    const help = if (!git_source)
        "Exact recorded edit/write patches only, not all worktree changes. " ++
            "Repeated edits count again. Shell commands and missing patches are not included."
    else if (view.worker.shared)
        "Changes in the shared worktree, including edits by other agents. " ++
            "These are not changes attributed to this worker."
    else
        label;
    // The details share the row evenly and clip inside their share (app_panel.odin:489-492:
    // grow boxes with no minimum, 6 px side padding, 8 px gaps).
    const wt = if (git_source) view.worker.worktree() else "";
    const base_ref = if (git_source) view.worker.base() else "";
    const details: f32 = 1 + @as(f32, @floatFromInt(@intFromBool(wt.len > 0))) +
        @as(f32, @floatFromInt(@intFromBool(base_ref.len > 0)));
    const free = pane_width - 2 * ctx.metrics.gap(.toolbar_pad) -
        (details - 1) * ctx.metrics.gap(.md);
    const share = @max(free / details, 0);
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "worker_source_context",
        .width = .grow,
        .height = .{ .fixed = sizes.toolbar },
        .padding_x = .toolbar_pad,
        .gap = .md,
        .align_y = .center,
        .border = .thin,
        .border_sides = .{ .left = false, .right = false, .top = false },
        .clip_x = true,
    });
    try draw_worker_source_detail(
        ctx,
        @src(),
        "worker_source_help",
        label,
        false,
        help,
        share,
    );
    if (wt.len > 0) {
        try draw_worker_source_detail(ctx, @src(), "worker_path", wt, true, wt, share);
    }
    if (base_ref.len > 0) {
        var cmp_buf: [BRANCH_BYTES_MAX + 24]u8 = undefined;
        const cmp = std.mem.print(&cmp_buf, "merge-base({s}, HEAD)", .{base_ref}) catch base_ref;
        try draw_worker_source_detail(ctx, @src(), "worker_comparison", cmp, false, cmp, share);
    }
    ymui.row_end(ctx);
}

/// Tail-clips `text` at a UTF-8 boundary with binary search so `"…tail"` fits in `budget`.
/// reference: src/gui/app_panel.odin:531-544 (worker_source_detail.draw)
pub fn clip_tail_utf8(
    ctx: *const Context,
    text: []const u8,
    max_width: f32,
    buffer: *[300]u8,
) []const u8 {
    if (max_width <= 0 or ctx.text_advance(.small, text) <= max_width) return text;
    const ellipsis = "…";
    const budget = @max(max_width - ctx.text_advance(.small, ellipsis) - 2, 0);
    var lo: usize = 0;
    var hi: usize = text.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        var probe = mid;
        while (probe < text.len and (text[probe] & 0xC0) == 0x80) probe += 1;
        if (ctx.text_advance(.small, text[probe..]) > budget) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    while (lo < text.len and (text[lo] & 0xC0) == 0x80) lo += 1;
    const tail = text[lo..];
    const fit = @min(tail.len, buffer.len - ellipsis.len);
    @memcpy(buffer[0..ellipsis.len], ellipsis);
    @memcpy(buffer[ellipsis.len..][0..fit], tail[0..fit]);
    return buffer[0 .. ellipsis.len + fit];
}

fn draw_worker_source_detail(
    ctx: *Context,
    src: SourceLocation,
    tag: []const u8,
    text: []const u8,
    tail: bool,
    tip: []const u8,
    width: f32,
) Error!void {
    const id = try ymui.box_begin(ctx, src, .{
        .tag = tag,
        .width = .{ .fixed = width },
        .clip_x = true,
    });
    var clip_buf: [300]u8 = undefined;
    const shown = if (tail) clip_tail_utf8(ctx, text, width, &clip_buf) else text;
    _ = try ymui.label(ctx, src, shown, .{
        .role = .small,
        .color = .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    try ymui.tooltip(ctx, id, if (tip.len > 0) tip else text, .below);
}

/// `head → base`: the head branch (dim, cut at `head_max`), an arrow ("vs" in a narrow pane)
/// and the base branch's picker.
fn draw_branches(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
    head_width: f32,
) Error!void {
    _ = try ymui.box_begin(ctx, @src(), .{
        .tag = "head",
        .width = .{ .fixed = head_width },
        .clip_x = true,
    });
    // The head ellipsizes in its box (src/gui/app_panel.odin:361-362, label_ellipsis).
    var head_buffer: [BRANCH_BYTES_MAX + ELLIPSIS.len]u8 = undefined;
    const caption: ymui.metrics.LabelType = .{ .role = .small, .style = .caption };
    const room = head_width - ctx.metrics.gap(.label_overhang);
    const head = clip_head_utf8(ctx, caption, view.head(), room, &head_buffer);
    if (head.len > ELLIPSIS.len) _ = try ymui.label(ctx, @src(), head, .{
        .role = .small,
        .type_style = .caption,
        .color = .muted,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    if (pane_width <= sizes.narrow) {
        _ = try ymui.label(ctx, @src(), "vs", .{ .role = .small, .color = .faint, .wrap = .none });
    } else {
        const arrow: Icon = .arrow_right;
        _ = try ymui.label(ctx, @src(), arrow.glyph(), .{
            .role = .small,
            .color = .faint,
            .icon = arrow,
            .icon_size = .small,
            .wrap = .none,
        });
    }
    const base_btn = try label_button(ctx, @src(), sizes, "base", view.base(), .small);
    view.base_button = base_btn.id;
    if (base_btn.fired) {
        view.base_menu = !view.base_menu;
        view.source_menu = false;
        ctx.refresh(@src());
    }
}

fn draw_files(view: *DiffView, ctx: *Context, sizes: Sizes, options: DrawOptions) Error!Action {
    const code_font = options.code_font;
    const list = try ymui.column_begin(ctx, @src(), .{
        .tag = "diff_list",
        .width = .grow,
        .height = .grow,
        .clip_x = true,
        .clip_y = true,
    });
    // While a load runs the toolbar spins; the source's own empty text shows after it. With
    // no load (no session yet) the panel is the session's: src/gui/app_panel.odin:192,236.
    const empty = options.project_open and view.count == 0 and !options.loading;
    if (empty and ctx.metrics.unit == .pixel) {
        _ = try ymui.column_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .padding = .md,
            .align_x = .center,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), "No recorded patches.", .{
            .color = .faint,
            .role = .small,
        });
        ymui.column_end(ctx);
    }
    if (view.copied != null and ctx.now_ms >= view.copied_at_ms + COPIED_MS) view.copied = null;
    if (view.copied != null) ctx.wake_at(view.copied_at_ms + COPIED_MS, @src());
    const tint = try view.reveal_tint(ctx);
    const g: body_file.Geometry = .of(ctx, code_font);
    const height = if (ctx.box_of(list)) |box| box.height else ctx.metrics.size.height;
    // A list that was not in the last layout has a zero box until Clay lays it out: after a
    // switch from the file tab the next frame draws its rows.
    if (!ctx.previous_ids.contains(list)) ctx.refresh(@src());
    const body = &view.body;
    const add_selection = try body.draw_selection(ctx, list, g);
    body.input(ctx, list, &view.rows, g);
    body.count = 0;
    // Work backwards in section-sized steps to find the last top row that fills the list.
    var left = height;
    var total: u32 = 0;
    var tail: u32 = 0;
    for (0..view.count) |back| {
        const i = view.count - 1 - back;
        if (view.hide_tests and view.files[i].is_test) continue;
        const n = if (view.files[i].open) view.rows.section(@intCast(i)).count else 0;
        total += 1 + n;
        if (left <= 0) continue;
        const lines: u32 = @intFromFloat(@floor(left / g.pitch));
        const used = @min(n, lines);
        tail += used;
        left -= @as(f32, @floatFromInt(used)) * g.pitch;
        if (used < n or left < sizes.row) {
            left = 0;
        } else {
            tail += 1;
            left -= sizes.row;
        }
    }
    // A find hit opens its file and marks its row (src/gui/app_diff.odin:722).
    if (view.find.take()) |hit| {
        if (!view.files[hit.file].open) total += view.rows.section(hit.file).count;
        view.files[hit.file].open = true;
        view.body.revealed_row = hit.row;
        view.jump_to(hit.file);
        view.jump.? += 1 + hit.row - view.rows.section(hit.file).first;
    }
    if (view.jump) |index| {
        if (ctx.box_of(list) != null) {
            const above: u32 = @intFromFloat(@max(0, @floor(height / (3 * g.pitch))));
            body.first = index -| above;
            view.jump = null;
        } else ctx.refresh(@src());
    }
    body.first = @min(body.first, total -| @max(1, tail));
    var skip = body.first;
    var y: f32 = 0;
    var open_file: ?FileIndex = null;
    for (view.files[0..view.count], 0..) |*file, file_index| {
        if (view.hide_tests and file.is_test) continue;
        if (y >= height) break;
        const index: u32 = @intCast(file_index);
        if (skip > 0) {
            skip -= 1;
        } else {
            const percent = if (tint) |value|
                if (@backingInt(value.file) == index) value.percent else 0
            else
                0;
            switch (try file_row(view, ctx, sizes, index, percent)) {
                .none => {},
                .changed => ctx.refresh(@src()),
                .open => open_file = @fromBackingInt(index),
            }
            y += sizes.row;
        }
        if (!file.open) continue;
        const section = view.rows.section(index);
        const skipped = @min(skip, section.count);
        skip -= skipped;
        for (section.first + skipped..section.first + section.count) |row_index| {
            if (y >= height) break;
            const row: u32 = @intCast(row_index);
            try body.draw_line(&view.rows, ctx, g, index, row, y, view.find.marks(row));
            y += g.pitch;
        }
    }
    try body.draw_hover_plus(ctx, list, g);
    ymui.column_end(ctx);
    if (ctx.box_of(list)) |area| {
        try view.find.bar(ctx, &view.rows, area);
    } else if (view.find.shown) ctx.refresh(@src());
    if (open_file) |file| return .{ .open_file = file };
    return if (add_selection) .add_selection else .none;
}

/// A file's row: the arrow, the file icon, the path, the copy and open buttons, the totals. A
/// click on the row opens or closes its section.
fn file_row(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    index: u32,
    percent: u8,
) Error!enum { none, changed, open } {
    const file = &view.files[index];
    const id = try ctx.make_id(@src(), .{ .number = index });
    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    const theme = &ctx.options.theme;
    const pixels = ctx.metrics.unit == .pixel;
    const fill: ColorToken = if (pixels) theme.panel_fill else .raised;
    try ymui.element.styled_open(ctx, id, .{
        .states = .{},
        .look = .{ .fill = fill },
        .fill_override = if (percent == 0) null else ymui.themes.mix(
            theme.rgba(fill),
            theme.rgba(.accent),
            percent,
        ),
        .radius = .none,
        .border = .none,
    }, .{
        .tag = std.mem.print(&tag_buffer, "file_{d}", .{index}) catch unreachable,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = sizes.row },
        .padding_x = .md,
        .insets = .{ .right = if (ctx.metrics.unit == .pixel) .lg else null },
        .gap = .none,
        .snap_fill_origin = pixels,
        .align_y = .center,
        .clip_x = true,
    });
    if (pixels) {
        if (ctx.target_of(id)) |target| {
            if (ctx.hovered(target)) try header_hover(ctx, sizes.row);
        }
    }
    const arrow: Icon = if (file.open) .chevron_down else .chevron_right;
    try icon_cell(ctx, @src(), arrow, null, sizes.row_icon, .muted);
    try icon_cell(ctx, @src(), .file, file.icon, sizes.row_icon, .muted);
    if (ctx.metrics.unit == .pixel) try space(ctx, @src(), ctx.metrics.gap(.toolbar_pad));
    const full = view.path(index);
    const cut = std.mem.findScalarLast(u8, full, '/');
    const folder = if (cut) |at| full[0 .. at + 1] else "";
    const name = if (cut) |at| full[at + 1 ..] else full;
    _ = try ymui.row_begin(ctx, @src(), .{
        .clip_x = true,
        .insets = .{ .right = .label_overhang },
    });
    if (folder.len > 0) {
        _ = try ymui.label(ctx, @src(), folder, .{
            .type_style = .body,
            .color = .muted,
            .wrap = .none,
        });
    }
    const color: ColorToken = switch (file.status) {
        .added => .success,
        .deleted => .danger,
        .renamed => .warning,
        .modified => switch (view.rows.section(index).kind) {
            .added => .success,
            .deleted => .danger,
            .changed => .strong,
        },
    };
    _ = try ymui.label(ctx, @src(), name, .{ .type_style = .body, .color = color, .wrap = .none });
    ymui.row_end(ctx);
    if (ctx.metrics.unit == .pixel) try space(ctx, @src(), ctx.metrics.gap(.sm));
    const copied = view.copied == index;
    const copy_icon: Icon = if (copied) .check else .copy;
    var copy_tag: [TAG_BYTES_MAX]u8 = undefined;
    const copy_name = std.mem.print(&copy_tag, "copy_{d}", .{index}) catch unreachable;
    var copy_clicked = false;
    if (try square_keyed(ctx, @src(), index, copy_icon, sizes.row_button, copied, copy_name)) {
        try ctx.copy(full);
        view.copied = index;
        view.copied_at_ms = ctx.now_ms;
        ctx.wake_at(ctx.now_ms + COPIED_MS, @src());
        copy_clicked = true;
    }
    var open_tag: [TAG_BYTES_MAX]u8 = undefined;
    const open_name = std.mem.print(&open_tag, "open_{d}", .{index}) catch unreachable;
    if (ctx.metrics.unit == .pixel) try space(ctx, @src(), ctx.metrics.gap(.sm));
    const open_clicked = try square_keyed(
        ctx,
        @src(),
        index,
        .file,
        sizes.row_button,
        false,
        open_name,
    );
    var stage_clicked = false;
    if (view.stage_buttons) {
        var stage_tag: [TAG_BYTES_MAX]u8 = undefined;
        const stage_name = std.mem.print(&stage_tag, "stage_{d}", .{index}) catch unreachable;
        if (ctx.metrics.unit == .pixel) try space(ctx, @src(), ctx.metrics.gap(.sm));
        if (try square_keyed(
            ctx,
            @src(),
            index,
            .plus,
            sizes.row_button,
            false,
            stage_name,
        )) {
            view.pending_stage_action = .{ .stage_file = index };
            stage_clicked = true;
        }
    }
    try ymui.spacer(ctx, @src(), .none);
    const overhang = ctx.metrics.gap(.label_overhang);
    const gap = if (pixels) ctx.metrics.gap(.toolbar_pad) + overhang else 0;
    try counts(ctx, file.add, file.del, gap);
    try space(ctx, @src(), overhang);
    ymui.box_end(ctx);
    // The row takes the press after its buttons: a press on a button is the button's.
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.clicked and !copy_clicked and !open_clicked and !stage_clicked) {
        file.open = !file.open;
        if (!file.open) view.body.clear_selection();
    }
    if (open_clicked) return .open;
    return if (hit.clicked or copy_clicked or stage_clicked) .changed else .none;
}

fn header_hover(ctx: *Context, height: f32) Error!void {
    const width = 3 * ctx.metrics.line / 20;
    var declaration = ymui.element.box_declaration(ctx, .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
        .fill = .text,
    });
    declaration.floating = .{ .attach_to = .parent, .pointer_capture_mode = .passthrough };
    const id = try ctx.make_id(@src(), .none);
    try ctx.open(id, declaration, .{ .color = .text, .fill_alpha_max = 61 });
    ctx.close();
}

/// Builds a hierarchical pre-order folder tree from the visible files, compacting single-child
/// directory chains (`a/b` -> `"a / b"`).
/// reference: src/gui/app_panel.odin:563-670 (tree_layout, draw_tree)
fn build_tree_nodes(
    view: *const DiffView,
    nodes: *[TREE_NODES_MAX]TreeNode,
    text_buf: *[PATH_BYTES_MAX * 2]u8,
) u32 {
    var indices: [FILES_MAX]u32 = undefined;
    var n_files: u32 = 0;
    for (0..view.count) |i_usize| {
        const i: u32 = @intCast(i_usize);
        if (view.hide_tests and view.files[i].is_test) continue;
        indices[n_files] = i;
        n_files += 1;
    }
    if (n_files == 0) return 0;
    // Sort indices by path lexicographically so siblings are contiguous.
    const Ctx = struct {
        v: *const DiffView,
        fn less(c: @This(), a: u32, b: u32) bool {
            return std.mem.order(u8, c.v.path(a), c.v.path(b)) == .lt;
        }
    };
    std.sort.pdq(u32, indices[0..n_files], Ctx{ .v = view }, Ctx.less);

    var node_count: u32 = 0;
    var text_len: u32 = 0;
    build_tree_range(view, indices[0..n_files], "", 0, nodes, &node_count, text_buf, &text_len);
    return node_count;
}

fn push_tree_text(
    buf: *[PATH_BYTES_MAX * 2]u8,
    len: *u32,
    s: []const u8,
) struct { start: u32, len: u32 } {
    const start = len.*;
    const copy = @min(s.len, buf.len - start);
    @memcpy(buf[start..][0..copy], s[0..copy]);
    len.* += @intCast(copy);
    return .{ .start = start, .len = @intCast(copy) };
}

fn build_tree_range(
    view: *const DiffView,
    indices: []const u32,
    prefix: []const u8,
    depth: u8,
    nodes: *[TREE_NODES_MAX]TreeNode,
    node_count: *u32,
    text_buf: *[PATH_BYTES_MAX * 2]u8,
    text_len: *u32,
) void {
    // First emit subdirectories (grouped by first segment under prefix), then direct files.
    var i: usize = 0;
    while (i < indices.len) {
        const full = view.path(indices[i]);
        const rel = if (prefix.len > 0 and std.mem.startsWith(u8, full, prefix))
            full[prefix.len..]
        else
            full;
        const slash = std.mem.findScalar(u8, rel, '/') orelse {
            i += 1;
            continue;
        };
        const seg = rel[0 .. slash + 1];
        var j = i + 1;
        while (j < indices.len) : (j += 1) {
            const other = view.path(indices[j]);
            const orel = if (prefix.len > 0 and std.mem.startsWith(u8, other, prefix))
                other[prefix.len..]
            else
                other;
            if (!std.mem.startsWith(u8, orel, seg)) break;
        }
        // Compact single-child directory chains where every item in [i..j] shares a deeper segment.
        var comp_buf: [PATH_BYTES_MAX]u8 = undefined;
        var comp_len: usize = 0;
        const init_copy = @min(seg.len - 1, comp_buf.len);
        @memcpy(comp_buf[0..init_copy], seg[0..init_copy]);
        comp_len = init_copy;

        var next_prefix_buf: [PATH_BYTES_MAX]u8 = undefined;
        var next_prefix_len: usize = 0;
        const pcopy = @min(prefix.len, next_prefix_buf.len);
        @memcpy(next_prefix_buf[0..pcopy], prefix[0..pcopy]);
        next_prefix_len = pcopy;
        const scopy = @min(seg.len, next_prefix_buf.len - next_prefix_len);
        @memcpy(next_prefix_buf[next_prefix_len..][0..scopy], seg[0..scopy]);
        next_prefix_len += scopy;

        while (true) {
            const first_full = view.path(indices[i]);
            if (first_full.len <= next_prefix_len) break;
            const first_rel = first_full[next_prefix_len..];
            const next_slash = std.mem.findScalar(u8, first_rel, '/') orelse break;
            const cand = first_rel[0 .. next_slash + 1];
            var all_match = true;
            for (indices[i + 1 .. j]) |other_idx| {
                const ofull = view.path(other_idx);
                if (ofull.len <= next_prefix_len or
                    !std.mem.startsWith(u8, ofull[next_prefix_len..], cand))
                {
                    all_match = false;
                    break;
                }
            }
            if (!all_match) break;
            if (next_prefix_len + cand.len > next_prefix_buf.len) break;
            if (comp_len + 3 + (cand.len - 1) > comp_buf.len) break;
            @memcpy(next_prefix_buf[next_prefix_len..][0..cand.len], cand);
            next_prefix_len += cand.len;
            @memcpy(comp_buf[comp_len..][0..3], " / ");
            comp_len += 3;
            @memcpy(comp_buf[comp_len..][0 .. cand.len - 1], cand[0 .. cand.len - 1]);
            comp_len += cand.len - 1;
        }
        if (node_count.* < TREE_NODES_MAX) {
            const dir_path = next_prefix_buf[0 .. next_prefix_len - 1];
            const p_ref = push_tree_text(text_buf, text_len, dir_path);
            const n_ref = push_tree_text(text_buf, text_len, comp_buf[0..comp_len]);
            nodes[node_count.*] = .{
                .is_dir = true,
                .depth = depth,
                .file_index = 0,
                .path_start = p_ref.start,
                .path_len = p_ref.len,
                .name_start = n_ref.start,
                .name_len = n_ref.len,
            };
            node_count.* += 1;
        }
        build_tree_range(
            view,
            indices[i..j],
            next_prefix_buf[0..next_prefix_len],
            depth +| 1,
            nodes,
            node_count,
            text_buf,
            text_len,
        );
        i = j;
    }
    // Now emit direct files at this level.
    for (indices) |file_idx| {
        const full = view.path(file_idx);
        const rel = if (prefix.len > 0 and std.mem.startsWith(u8, full, prefix))
            full[prefix.len..]
        else
            full;
        if (std.mem.findScalar(u8, rel, '/') != null) continue;
        if (node_count.* >= TREE_NODES_MAX) break;
        const p_ref = push_tree_text(text_buf, text_len, full);
        const n_ref = push_tree_text(text_buf, text_len, rel);
        nodes[node_count.*] = .{
            .is_dir = false,
            .depth = depth,
            .file_index = file_idx,
            .path_start = p_ref.start,
            .path_len = p_ref.len,
            .name_start = n_ref.start,
            .name_len = n_ref.len,
        };
        node_count.* += 1;
    }
}

/// The hierarchical file tree beside the list: `Files N` + folder fold button, then folder and
/// file rows with icons, counts, status badge (`A`/`M`/`D`/`R`/`U`), and path tooltips.
/// reference: src/gui/app_panel.odin:563-688 (tree_layout, draw_tree, file_status)
fn draw_tree(view: *DiffView, ctx: *Context, sizes: Sizes) Error!void {
    var nodes_buf: [TREE_NODES_MAX]TreeNode = undefined;
    var text_buf: [PATH_BYTES_MAX * 2]u8 = undefined;
    const node_count = build_tree_nodes(view, &nodes_buf, &text_buf);
    const nodes = nodes_buf[0..node_count];

    var has_dirs = false;
    var any_dir_open = false;
    for (nodes) |node| {
        if (!node.is_dir) continue;
        has_dirs = true;
        if (!view.is_dir_folded(text_buf[node.path_start..][0..node.path_len])) {
            any_dir_open = true;
        }
    }

    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "files_tree",
        .width = .{ .fixed = sizes.tree },
        .height = .grow,
        .padding = .md,
        .padding_y = .sm,
        .border = .thin,
        .border_sides = .{ .right = false, .top = false, .bottom = false },
        .clip_x = true,
    });
    // reference: src/gui/app_panel.odin:570-583 tree_layout: "Files", spacer, count, fold all.
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    _ = try ymui.label(ctx, @src(), "Files", .{ .color = .strong, .wrap = .none });
    try ymui.spacer(ctx, @src(), .none);
    var count_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    const count_text = std.mem.print(
        &count_buffer,
        "{d}",
        .{view.visible_count()},
    ) catch "";
    _ = try ymui.label(ctx, @src(), count_text, .{
        .role = .small,
        .color = .faint_text,
        .wrap = .none,
    });
    if (has_dirs) {
        const fold_icon: Icon = if (any_dir_open) .collapse_all else .expand_all;
        const folds_btn = try tool(
            ctx,
            @src(),
            fold_icon,
            sizes.tool_button,
            false,
            false,
            "tree_folds",
        );
        try ymui.tooltip(
            ctx,
            folds_btn.id,
            if (any_dir_open) "Collapse all folders" else "Expand all folders",
            .below,
        );
        if (folds_btn.fired) {
            for (nodes) |node| {
                if (!node.is_dir) continue;
                view.set_dir_folded(text_buf[node.path_start..][0..node.path_len], any_dir_open);
            }
            ctx.refresh(@src());
        }
    }
    ymui.row_end(ctx);

    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / PIXEL_LINE else 1;
    var closed_depth: ?u8 = null;
    for (nodes, 0..) |node, node_i| {
        if (closed_depth) |cd| {
            if (node.depth > cd) continue;
            closed_depth = null;
        }
        const node_path = text_buf[node.path_start..][0..node.path_len];
        const node_name = text_buf[node.name_start..][0..node.name_len];
        const shut = node.is_dir and view.is_dir_folded(node_path);
        if (shut) closed_depth = node.depth;

        var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const row_tag = if (node.is_dir)
            std.mem.print(&tag_buffer, "tree_dir_{d}", .{node_i}) catch "tree_dir"
        else
            std.mem.print(&tag_buffer, "tree_{d}", .{node.file_index}) catch "tree_file";
        const picked = !node.is_dir and view.picked_file == node.file_index;
        const row = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = node_i },
            .tag = row_tag,
            .width = .grow,
            .gap = .xs,
            .align_y = .center,
            .fill = if (picked) .selection else .none,
            .radius = .inner,
            .clip_x = true,
        });
        if (node.depth > 0) {
            const indent_w: f32 = if (ctx.metrics.unit == .pixel)
                @as(f32, @floatFromInt(@min(node.depth, 8))) * TREE_INDENT_PX * scale
            else
                @as(f32, @floatFromInt(@min(node.depth, 4)));
            try space(ctx, @src(), indent_w);
        }
        if (node.is_dir) {
            const chev: Icon = if (shut) .chevron_right else .chevron_down;
            _ = try ymui.label(ctx, @src(), chev.glyph(), .{
                .role = .small,
                .color = .faint,
                .icon = chev,
                .icon_size = .small,
                .wrap = .none,
            });
            _ = try ymui.label(ctx, @src(), node_name, .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            ymui.row_end(ctx);
            const hit = try ymui.element.interact(ctx, @src(), row, .{ .tab = null });
            if (hit.clicked) {
                view.set_dir_folded(node_path, !shut);
                ctx.refresh(@src());
            }
        } else {
            const file = view.files[node.file_index];
            const badge = file_status(file);
            if (ctx.metrics.unit == .pixel) {
                _ = try ymui.label(ctx, @src(), "", .{
                    .role = .small,
                    .color = .muted,
                    .file_icon = file.icon,
                    .wrap = .none,
                });
            }
            _ = try ymui.label(ctx, @src(), node_name, .{
                .role = .small,
                .color = badge.color,
                .wrap = .none,
            });
            try ymui.spacer(ctx, @src(), .none);
            // tree_line_counts (:674): both counts, or none when the file has no line counts.
            if (file.add > 0 or file.del > 0) {
                var add_buffer: [COUNT_BYTES_MAX]u8 = undefined;
                var del_buffer: [COUNT_BYTES_MAX]u8 = undefined;
                var line_buffer: [2 * COUNT_BYTES_MAX + 3]u8 = undefined;
                const line = std.mem.print(&line_buffer, "+{s} -{s}", .{
                    compact_count(&add_buffer, file.add),
                    compact_count(&del_buffer, file.del),
                }) catch unreachable;
                _ = try ymui.label(ctx, @src(), line, .{
                    .role = .mono,
                    .color = .muted,
                    .wrap = .none,
                });
            }
            _ = try ymui.label(ctx, @src(), badge.letter, .{
                .role = .mono,
                .color = badge.color,
                .wrap = .none,
            });
            ymui.row_end(ctx);
            try ymui.tooltip(ctx, row, node_path, .below);
            // draw_tree (:591): a file row scrolls the list to its section.
            const hit = try ymui.element.interact(ctx, @src(), row, .{ .tab = null });
            if (hit.clicked) {
                view.picked_file = node.file_index;
                view.jump_to(node.file_index);
                ctx.refresh(@src());
            }
        }
    }
    ymui.column_end(ctx);
}

/// `+N` in the add color and `-M` in the remove color; a zero total does not show.
pub fn counts(ctx: *Context, add: u64, del: u64, gap: f32) Error!void {
    var add_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    var del_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    if (add > 0) {
        const text = signed_count(&add_buffer, '+', add);
        _ = try ymui.label(ctx, @src(), text, .{
            .role = .mono,
            .type_style = .stat,
            .color = .success,
            .wrap = .none,
        });
    }
    if (del > 0) {
        if (add > 0) try space(ctx, @src(), gap);
        const text = signed_count(&del_buffer, '-', del);
        _ = try ymui.label(ctx, @src(), text, .{
            .role = .mono,
            .type_style = .stat,
            .color = .danger,
            .wrap = .none,
        });
    }
}

fn signed_count(buffer: *[COUNT_BYTES_MAX]u8, sign: u8, n: u64) []const u8 {
    buffer[0] = sign;
    const rest = compact_count(buffer[1..], n);
    return buffer[0 .. 1 + rest.len];
}

/// A count in few letters: 999, 1.2k, 12k, 3.4m, 5b. Under 10 of a unit it keeps one decimal
/// (without a `.0`); from 10 it rounds to a whole number.
pub fn compact_count(buffer: []u8, n: u64) []const u8 {
    assert(buffer.len >= COUNT_BYTES_MAX - 1);
    if (n < 1000) return std.mem.print(buffer, "{d}", .{n}) catch unreachable;
    const units = [_]u8{ 'k', 'm', 'b' };
    var value: f64 = @floatFromInt(n);
    for (units) |unit| {
        value /= 1000;
        if (value < 1000 or unit == 'b') {
            if (value < 10) {
                const tenths: u64 = @intFromFloat(@round(value * 10));
                const whole = tenths / 10;
                const part = tenths % 10;
                if (part == 0) return std.mem.print(buffer, "{d}{c}", .{ whole, unit }) catch
                    unreachable;
                const args = .{ whole, part, unit };
                return std.mem.print(buffer, "{d}.{d}{c}", args) catch unreachable;
            }
            const whole: u64 = @intFromFloat(value + 0.5);
            return std.mem.print(buffer, "{d}{c}", .{ whole, unit }) catch unreachable;
        }
    }
    unreachable;
}

/// The label of the source on the picker. Reference: source_label, src/gui/app_diff.odin:356;
/// the texts are the i18n EN keys named on each row (src/i18n/i18n.odin:1511-1523).
fn source_label(buffer: []u8, view: *const DiffView) []const u8 {
    assert(buffer.len >= SOURCE_LABEL_BYTES_MAX);
    // A worker's Branch source names its worktree (app_diff.odin:357-361).
    if (view.pick == .changes and view.worker.active) {
        return if (view.worker.shared) "Shared worktree changes" else "Worktree changes";
    }
    return switch (view.pick) {
        .uncommitted => "Uncommitted", // tab_uncommitted
        .changes => "Changes", // diff_changes
        .last => "Last run", // diff_last
        .turn => std.mem.print(buffer, "Turn {d}", .{view.turn}) catch unreachable, // diff_turn
        .all => "All recorded edits", // diff_all
    };
}

/// A Runs row: `Turn N · prompt` (diff_turn_prompt), or `Turn N` (diff_turn) with no prompt.
/// The prompt is cut to the buffer at a character boundary.
fn turn_label(buffer: []u8, turn: TurnRef) []const u8 {
    assert(buffer.len >= SOURCE_LABEL_BYTES_MAX);
    if (turn.prompt.len == 0) {
        return std.mem.print(buffer, "Turn {d}", .{turn.number}) catch unreachable;
    }
    const head = std.mem.print(buffer, "Turn {d} · ", .{turn.number}) catch unreachable;
    var end = @min(turn.prompt.len, buffer.len - head.len);
    while (end > 0 and end < turn.prompt.len and turn.prompt[end] & 0xC0 == 0x80) end -= 1;
    @memcpy(buffer[head.len..][0..end], turn.prompt[0..end]);
    return buffer[0 .. head.len + end];
}

/// The open source picker under its button: Changes (vs the base branch), All recorded edits,
/// Uncommitted, Last run, Runs ▸ (every turn with changes, newest first; the submenu opens on
/// hover). True: the user picked a source. Reference: diff_menu, src/gui/app_diff.odin:376.
/// Commits ▸ and the worker labels need wire data that the client does not have yet.
fn source_menu(view: *DiffView, ctx: *Context, turns: []const TurnRef) Error!bool {
    if (!view.source_menu) return false;
    const Item = ymui.menus.Item;
    const Entry = struct { pick: Pick, turn: u32 = 0 };
    var items: [ymui.menus.ITEMS_MAX]Item = undefined;
    var entries: [ymui.menus.ITEMS_MAX]Entry = undefined;
    var labels: [TURNS_MAX][SOURCE_LABEL_BYTES_MAX]u8 = undefined;
    var tags: [TURNS_MAX][TAG_BYTES_MAX]u8 = undefined;
    var count: u32 = 0;
    const repo = !view.no_git;
    const pick = view.pick;
    if (repo) {
        const changes_label: []const u8 = if (view.worker.active)
            (if (view.worker.shared) "Shared worktree changes" else "Worktree changes")
        else
            "Changes";
        items[count] = .{ .label = changes_label, .tag = "source_changes", .kind = .{
            .radio = pick == .changes,
        } };
        entries[count] = .{ .pick = .changes };
        count += 1;
    }
    items[count] = .{ .label = "All recorded edits", .tag = "source_all", .kind = .{
        .radio = pick == .all,
    } };
    entries[count] = .{ .pick = .all };
    count += 1;
    if (repo and !view.worker.active) {
        items[count] = .{ .label = "Uncommitted", .tag = "source_uncommitted", .kind = .{
            .radio = pick == .uncommitted,
        } };
        entries[count] = .{ .pick = .uncommitted };
        count += 1;
    }
    if (turns.len > 0 and !view.worker.active) {
        items[count] = .{ .label = "Last run", .tag = "source_last", .kind = .{
            .radio = pick == .last,
        } };
        entries[count] = .{ .pick = .last };
        count += 1;
        const runs: u8 = @intCast(count);
        items[count] = .{ .label = "Runs", .tag = "source_runs", .kind = .submenu };
        entries[count] = .{ .pick = .turn };
        count += 1;
        const shown = @min(turns.len, TURNS_MAX);
        for (turns[0..shown], labels[0..shown], tags[0..shown]) |turn, *label, *tag| {
            items[count] = .{
                .label = turn_label(label, turn),
                .tag = std.mem.print(tag, "source_turn_{d}", .{turn.number}) catch unreachable,
                .kind = .{ .radio = pick == .turn and view.turn == turn.number },
                .parent = runs,
            };
            entries[count] = .{ .pick = .turn, .turn = turn.number };
            count += 1;
        }
    }
    const anchor = view.source_button;
    const result = try ymui.menu(ctx, @src(), anchor, &view.source_menu, items[0..count], .{
        .tag = "source_menu",
    });
    const index = result.picked orelse return false;
    assert(index < count);
    view.pick = entries[index].pick;
    view.turn = entries[index].turn;
    return true;
}

/// The open base branch picker under the `base` button (`app_panel.odin:704`).
fn base_menu(view: *DiffView, ctx: *Context) Error!bool {
    if (!view.base_menu) return false;
    const Item = ymui.menus.Item;
    const defaults = [_][]const u8{ "HEAD", "main", "master" };
    var candidates: [6][]const u8 = undefined;
    var count: usize = 0;
    const cur = view.base();
    for (defaults) |cand| {
        candidates[count] = cand;
        count += 1;
    }
    const extra = [_][]const u8{ cur, view.worker.base() };
    for (extra) |cand| {
        if (cand.len == 0 or count >= candidates.len) continue;
        var seen = false;
        for (candidates[0..count]) |existing| {
            if (std.mem.eql(u8, existing, cand)) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            candidates[count] = cand;
            count += 1;
        }
    }
    var items: [6]Item = undefined;
    var tags: [6][TAG_BYTES_MAX]u8 = undefined;
    for (candidates[0..count], 0..) |cand, i| {
        items[i] = .{
            .label = cand,
            .tag = std.mem.print(&tags[i], "base_opt_{d}", .{i}) catch "base_opt",
            .kind = .{ .radio = std.mem.eql(u8, cand, cur) },
        };
    }
    const result = try ymui.menu(ctx, @src(), view.base_button, &view.base_menu, items[0..count], .{
        .tag = "base_menu",
    });
    const picked = result.picked orelse return false;
    if (picked >= count) return false;
    view.set_base(candidates[picked]);
    return true;
}

const LabelButton = struct { id: ymui.Id, fired: bool };

/// The picker's button: its text and a chevron.
fn label_button(
    ctx: *Context,
    src: SourceLocation,
    sizes: Sizes,
    tag: []const u8,
    text: []const u8,
    role: ymui.metrics.TextRole,
) Error!LabelButton {
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    const resolved = ymui.element.resolve(ctx, .subtle, .none, hit.states(false, false));
    try ymui.element.styled_open(ctx, id, resolved, .{
        .tag = tag,
        .semantic = .button,
        .height = .{ .fixed = sizes.label_button },
        .insets = .{ .left = .picker_lead, .right = .picker_tail },
        .gap = if (ctx.metrics.unit == .pixel) .sm else .xs,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), text, .{
        .role = role,
        .type_style = if (role == .small) .caption else .body,
        .color = resolved.text(),
        .wrap = .none,
    });
    const chevron: Icon = .chevron_down;
    _ = try ymui.label(ctx, @src(), chevron.glyph(), .{
        .role = .small,
        .color = .faint,
        .icon = chevron,
        .icon_size = .small,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return .{ .id = id, .fired = hit.fired() };
}

/// A cell `width` wide with an icon in its middle.
fn icon_cell(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    file_icon: ?ymui.command.FileIcon,
    width: f32,
    color: ColorToken,
) Error!void {
    _ = try ymui.box_begin(ctx, src, .{
        .width = .{ .fixed = width },
        .align_x = icon_align(ctx),
        .align_y = .center,
    });
    _ = try ymui.label(ctx, src, icon.glyph(), .{
        .color = color,
        .icon = icon,
        .file_icon = file_icon,
        .wrap = .none,
    });
    ymui.box_end(ctx);
}

/// A square icon button `size` wide, lit while `on`. True on a click.
fn square(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    disabled: bool,
    tag: []const u8,
) Error!bool {
    return (try tool(ctx, src, icon, size, on, disabled, tag)).fired;
}

/// A square toolbar button: its id (for its tooltip) and its click.
fn tool(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    disabled: bool,
    tag: []const u8,
) Error!LabelButton {
    const face: ymui.command.IconSize = if (icon == .close) .small else .medium;
    return square_with(ctx, src, .none, icon, face, size, .{
        .on = on,
        .disabled = disabled,
        .tag = tag,
    });
}

/// A square button of a list row: the row's index keeps its id apart.
fn square_keyed(
    ctx: *Context,
    src: SourceLocation,
    index: u32,
    icon: Icon,
    size: f32,
    on: bool,
    tag: []const u8,
) Error!bool {
    const key: Key = .{ .number = index };
    const button = try square_with(ctx, src, key, icon, .small, size, .{ .on = on, .tag = tag });
    return button.fired;
}

fn square_with(
    ctx: *Context,
    src: SourceLocation,
    key: Key,
    icon: Icon,
    icon_size: ymui.command.IconSize,
    size: f32,
    state: SquareState,
) Error!LabelButton {
    assert(icon != .none);
    const on = state.on;
    const disabled = state.disabled;
    const tag = state.tag;
    const id = try ctx.make_id(src, key);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null, .disabled = disabled });
    const row_action = key == .number;
    const states = hit.states(on and !row_action, disabled);
    var resolved = ymui.element.resolve(ctx, .icon, .none, states);
    if (row_action) {
        resolved.radius = .chip;
        resolved.look.fill = if (hit.hovered) .hover else .none;
        resolved.look.text = if (on) .success else if (hit.hovered) .text else .faint;
    }
    try ymui.element.styled_open(ctx, id, resolved, .{
        .tag = tag,
        .semantic = .button,
        .width = .{ .fixed = size },
        // A cell button is one line high.
        .height = .{ .fixed = switch (ctx.metrics.unit) {
            .cell => @min(size, ctx.metrics.line),
            .pixel => size,
        } },
        .align_x = icon_align(ctx),
        .align_y = .center,
    });
    // spin: the loader turns in place of the icon (src/gui/app_panel.odin:153).
    const progress = ymui.progress;
    const face: ?progress.SpinFace = if (state.spin) progress.spin_face(ctx, src) else null;
    _ = try ymui.label(ctx, src, if (face) |f| f.glyph else icon.glyph(), .{
        .color = resolved.text(),
        .icon_size = icon_size,
        .icon = icon,
        .rotation = if (face) |f| f.rotation else 0,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return .{ .id = id, .fired = hit.fired() };
}

const SquareState = struct {
    on: bool = false,
    disabled: bool = false,
    tag: []const u8 = "",
    spin: bool = false,
};

/// An icon in the middle of its box; in a terminal at its start, on a whole cell.
fn icon_align(ctx: *const Context) ymui.element.Align {
    return switch (ctx.metrics.unit) {
        .cell => .start,
        .pixel => .center,
    };
}

/// An empty place `width` wide; none for a width of 0.
fn space(ctx: *Context, src: SourceLocation, width: f32) Error!void {
    if (width <= 0) return;
    _ = try ymui.box_begin(ctx, src, .{ .width = .{ .fixed = width } });
    ymui.box_end(ctx);
}

test "diff view: only the revealed file pulses until its deadline" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: DiffView = .{ .gpa = gpa };
    defer view.clear();
    try view.load(&.{ .{ .path = "a" }, .{ .path = "b" } }, "main", "");
    const chip = ymui.id.make(.none, @src(), .none);
    view.files[1].open = false;
    try view.reveal_file(ctx, chip, "missing");
    try std.testing.expectEqual(null, try view.reveal_tint(ctx));
    ctx.now_ms = 100;
    try view.reveal_file(ctx, chip, "b");
    try std.testing.expect(view.files[1].open);
    const first = (try view.reveal_tint(ctx)).?;
    try std.testing.expectEqual(1, @backingInt(first.file));
    try std.testing.expectEqual(32, first.percent);
    ctx.now_ms += REVEAL_MS / 2;
    const halfway = (try view.reveal_tint(ctx)).?;
    try std.testing.expect(halfway.percent < first.percent);
    try std.testing.expect(halfway.percent > 0);
    ctx.reduce_motion = true;
    ctx.wake_at_ms = null;
    try std.testing.expectEqual(null, try view.reveal_tint(ctx));
    try std.testing.expectEqual(null, ctx.wake_at_ms);
    ctx.reduce_motion = false;
    try std.testing.expectEqual(null, try view.reveal_tint(ctx));
    try view.reveal_file(ctx, chip, "a");
    ctx.now_ms += REVEAL_MS;
    ctx.wake_at_ms = null;
    try std.testing.expectEqual(null, try view.reveal_tint(ctx));
    try std.testing.expectEqual(null, ctx.wake_at_ms);
}

test "diff view: compact counts" {
    var buffer: [COUNT_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("999", compact_count(&buffer, 999));
    try std.testing.expectEqualStrings("1k", compact_count(&buffer, 1000));
    try std.testing.expectEqualStrings("1.2k", compact_count(&buffer, 1234));
    try std.testing.expectEqualStrings("12k", compact_count(&buffer, 12_345));
    try std.testing.expectEqualStrings("3.4m", compact_count(&buffer, 3_400_000));
    try std.testing.expectEqualStrings("5b", compact_count(&buffer, 5_000_000_000));
    try std.testing.expectEqualStrings("1200b", compact_count(&buffer, 1_200_000_000_000));
}

// reference: src/gui/app_diff_refresh_test.odin:141 (DEFAULT_OPEN_LINES + 2 lines: closed)
// and :138 (a small source: open).
test "diff view: a source over DEFAULT_OPEN_LINES lines starts closed, one at the limit open" {
    const gpa = std.testing.allocator;
    var view: DiffView = .{ .gpa = gpa };
    defer view.clear();
    var large: std.Io.Writer.Allocating = .init(gpa);
    defer large.deinit();
    for (0..DEFAULT_OPEN_LINES + 2) |_| try large.writer.writeAll("+large source\n");
    try view.load_ordered(&.{
        .{ .path = "large.odin", .parts = &.{.{ .text = large.written() }} },
    }, "main", "main");
    try std.testing.expectEqual(DEFAULT_OPEN_LINES + 2, view.rows.section(0).count);
    try std.testing.expect(!view.files[0].open);
    var small: std.Io.Writer.Allocating = .init(gpa);
    defer small.deinit();
    for (0..DEFAULT_OPEN_LINES) |_| try small.writer.writeAll("+small source\n");
    try view.load_ordered(&.{
        .{ .path = "small.odin", .parts = &.{.{ .text = small.written() }} },
    }, "main", "main");
    try std.testing.expectEqual(DEFAULT_OPEN_LINES, view.rows.section(0).count);
    try std.testing.expect(view.files[0].open);
}

test "diff view: load keeps the files, and refuses too many" {
    var view: DiffView = .{ .gpa = std.testing.allocator };
    defer view.clear();
    try view.load(&.{
        .{ .path = "src/a.zig", .add = 3, .del = 1 },
        .{ .path = "b.md", .add = 2 },
    }, "main", "");
    try std.testing.expectEqual(2, view.count);
    try std.testing.expectEqualStrings("b.md", view.path(0));
    try std.testing.expectEqualStrings("src/a.zig", view.path(1));
    try std.testing.expectEqualStrings("HEAD", view.base());
    try std.testing.expectEqual(5, view.totals().add);
    try std.testing.expectEqual(1, view.totals().del);
    try std.testing.expect(view.any_open());
    const many: [FILES_MAX + 1]FileInput = @splat(.{ .path = "x" });
    try std.testing.expectError(error.TooManyFiles, view.load(&many, "main", "main"));
    const long: [BRANCH_BYTES_MAX + 1]u8 = @splat('a');
    try std.testing.expectError(error.BranchTooLong, view.load(&.{}, &long, "main"));
}

// reference: src/gui/app_panel.odin:595-621 (file_status, hide_tests, tree_layout)
test "diff view: file_status badges, test-file filter, worker toolbar width, and folder tree" {
    const base_file: File = .{
        .icon = .default,
        .path_start = 0,
        .path_len = 0,
        .add = 0,
        .del = 0,
        .open = false,
    };
    var f_add = base_file;
    f_add.status = .added;
    var f_mod = base_file;
    f_mod.status = .modified;
    var f_del = base_file;
    f_del.status = .deleted;
    var f_ren = base_file;
    f_ren.status = .renamed;
    try std.testing.expectEqualStrings("A", file_status(f_add).letter);
    try std.testing.expectEqual(ymui.command.ColorToken.success, file_status(f_add).color);
    try std.testing.expectEqualStrings("M", file_status(f_mod).letter);
    try std.testing.expectEqualStrings("D", file_status(f_del).letter);
    try std.testing.expectEqual(ymui.command.ColorToken.danger, file_status(f_del).color);
    try std.testing.expectEqualStrings("R", file_status(f_ren).letter);

    var view: DiffView = .{ .gpa = std.testing.allocator };
    defer view.clear();
    try view.load(&.{
        .{
            .path = "src/gui/app_panel.zig",
            .add = 4,
            .del = 1,
            .status = .modified,
            .is_test = false,
        },
        .{
            .path = "src/gui/app_panel_test.zig",
            .add = 10,
            .del = 0,
            .status = .added,
            .is_test = true,
        },
    }, "main", "HEAD");
    try std.testing.expectEqual(@as(u32, 1), view.tests_count);
    try std.testing.expectEqual(@as(u32, 2), view.visible_count());
    view.hide_tests = true;
    try std.testing.expectEqual(@as(u32, 1), view.visible_count());

    var nodes_buf: [TREE_NODES_MAX]TreeNode = undefined;
    var text_buf: [PATH_BYTES_MAX * 2]u8 = undefined;
    const node_count = build_tree_nodes(&view, &nodes_buf, &text_buf);
    try std.testing.expectEqual(@as(u32, 2), node_count);
    try std.testing.expect(nodes_buf[0].is_dir);
    const dir_path = text_buf[nodes_buf[0].path_start..][0..nodes_buf[0].path_len];
    try std.testing.expectEqualStrings("src/gui", dir_path);
    try std.testing.expect(!nodes_buf[1].is_dir);
    const file_name = text_buf[nodes_buf[1].name_start..][0..nodes_buf[1].name_len];
    try std.testing.expectEqualStrings("app_panel.zig", file_name);

    view.worker.set(true, "/repo/.ymir/worktrees/w1", "main", false, false);
    try std.testing.expect(view.worker.active);
    try std.testing.expectEqualStrings("/repo/.ymir/worktrees/w1", view.worker.worktree());
    try std.testing.expectEqualStrings("main", view.worker.base());
    const ctx = try Context.create(std.testing.allocator, .{});
    defer ctx.destroy(std.testing.allocator);
    var events: ymui.event.EventList = .{};
    var measure = struct {
        pub fn measure_text(
            _: *@This(),
            _: ymui.metrics.TextRole,
            bytes: []const u8,
        ) ymui.metrics.Size {
            return .{ .width = @floatFromInt(bytes.len * 8), .height = 16 };
        }
    }{};
    try ymui.context.begin(ctx, .{
        .metrics = .pixels(.{ .width = 800, .height = 600 }, 1),
        .events = &events,
        .measure = .of(&measure),
    });
    defer ymui.context.cancel(ctx);
    try std.testing.expect(worker_toolbar_width(&view, ctx, Sizes.of(&ctx.metrics)) > 0);
}

test {
    _ = git_panel;
    _ = jj_panel;
    _ = @import("git_panel_test.zig");
    _ = @import("jj_panel_test.zig");
    _ = @import("diff_toolbar_test.zig");
}
