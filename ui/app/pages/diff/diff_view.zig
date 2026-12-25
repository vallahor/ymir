//! The right pane: its tab strip (the `Diff` tab with its close button, `+` and the expand
//! button) and the Changes view of the diff. The view's toolbar has the source picker, the
//! `head → base` branches, the line totals and the icon buttons (refresh, collapse or expand
//! all, stacked or split, wrap, whitespace, file tree); under it each changed file has a row:
//! its arrow, its status pill, the folder (dim) and the name (bright), the copy and view buttons
//! and its `+N ~N -N` lines. The file tree beside the list shows `Files N` and the names.
//!
//! This view is for review only: the Git panel has each action that changes the repository.
//!
//! The client supplies a unified patch per file. Drawing uses the decoded rows only.

const std = @import("std");
const titan = @import("titan");
const view_key = @import("../../state/view_key.zig");
const patch = @import("diff_patch.zig");
const body_file = @import("diff_body.zig");
const DiffFind = @import("diff_find.zig");
const App = @import("../../app.zig").App;
const subagent_activity = @import("../chat/subagents/subagent_activity.zig");
const frame_layout = @import("../../layouts/shell/frame_layout.zig");
pub const git_panel = @import("../source_control/git_panel.zig");
pub const jj_panel = @import("../source_control/jj_panel.zig");

const Context = titan.Context;
const Metrics = titan.Metrics;
const ColorToken = titan.command.ColorToken;
const Icon = titan.command.Icon;
const SourceLocation = std.lang.SourceLocation;
const Key = @FieldType(titan.element.BoxOptions, "key");
const elements = titan.elements;
const Element = elements.Element;
const div = elements.div;
const Cx = elements.Cx(DiffView);
const DiffStat = titan.components.DiffStat;
const TriStat = titan.components.TriStat;
const status_pill = @import("status_pill.zig");
const Gap = titan.components.Gap;
const IconButton = titan.components.IconButton;
const Tab = titan.components.Tab;
const ListRow = titan.components.ListRow;
const Picker = titan.components.Picker;
const assert = std.debug.assert;

pub const Error = titan.context.Error;

/// The files the view keeps; the rest of a longer list does not show.
pub const FILES_MAX: u32 = 4096;
/// The bytes of all the paths of the list (backed by a dynamic buffer).
pub const PATH_BYTES_MAX: u32 = 1 << 20;
/// Maximum bytes of a single directory path while compacting folder chains.
const SINGLE_PATH_BYTES_MAX: usize = 4096;
/// Files preserved in fixed-size per-session `PanelKeep.open_mask`.
const KEEP_FILES_MAX: u32 = 512;
pub const BRANCH_BYTES_MAX: u32 = 128;
/// The copy button shows its check this long after a click.
pub const COPIED_MS: u64 = 1500;
const REVEAL_MS: u32 = 1200;
const FileIndex = enum(u32) { _ };
const Reveal = struct { file: FileIndex, chip: titan.Id };
const RevealTint = struct { file: FileIndex, percent: u8 };
/// The bytes of a test tag with a row number (`copy_N`).
const TAG_BYTES_MAX = 24;
/// The bytes of a compact count with its sign (`+12.3k`).
const COUNT_BYTES_MAX = DiffStat.COUNT_BYTES_MAX;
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
    icon: titan.command.FileIcon,
    path_start: u32,
    path_len: u32,
    old_path_start: u32 = 0,
    old_path_len: u32 = 0,
    add: u32,
    del: u32,
    status: wire.VcsFileStatus = .modified,
    is_test: bool = false,
    /// Patch was omitted because the diff exceeded the output limit.
    omitted: bool = false,
    /// Omitted file is binary.
    binary: bool = false,
    /// Its section is open: the arrow points down.
    open: bool,
    /// Reviewed / marked as viewed by the user (tracked across reloads by `content_hash`).
    viewed: bool = false,
    /// Content fingerprint (`path` + patch bytes + line counts) for viewed-state persistence.
    content_hash: u64 = 0,
    /// The sideways scroll of its code, in px.
    scroll_x: f32 = 0,
};

/// Metadata for the active subagent worktree diff source (`app_panel.odin:485-550`).
pub const SubagentContext = struct {
    active: bool = false,
    shared: bool = false,
    removed: bool = false,
    worktree_bytes: [256]u8 = undefined,
    worktree_len: u16 = 0,
    base_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    base_len: u8 = 0,

    pub fn worktree(ctx: *const SubagentContext) []const u8 {
        return ctx.worktree_bytes[0..ctx.worktree_len];
    }

    pub fn base(ctx: *const SubagentContext) []const u8 {
        return ctx.base_bytes[0..ctx.base_len];
    }

    pub fn set(
        ctx: *SubagentContext,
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

    pub fn clear(ctx: *SubagentContext) void {
        ctx.* = .{};
    }
};

const FOLDED_DIRS_MAX = 128;
const TREE_NODES_MAX = FILES_MAX * 2;
const TREE_INDENT_PX: f32 = 8;
const ERROR_BYTES_MAX = 256;
/// After this many failed reads in sequence only the user, or an open, starts another one.
pub const FAILED_ASKS_MAX: u8 = 3;
const VIEWED_LABEL_BYTES_MAX = 32;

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
            .{ .color = .accent_text, .letter = "M" },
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
    /// The selected lines and the comment as a prompt now.
    send_selection,
    open_file: FileIndex,
    focus_terminal,
    close_terminal: TerminalTabs.Id,
};

pub const Launcher = enum { closed, center, right, subagent, session };
pub const Surface = enum(u8) { diff, git, files, plan, pulls };
pub const LauncherChoice = enum(u8) { diff, files, git, plan, pulls, terminal };
pub const LauncherRequest = struct { choice: LauncherChoice, owner: Launcher, leaf: ?u32 = null };
const TerminalTabs = @import("../terminal/TerminalTabs.zig");

/// Per-session preserved state for the Changes/Diff panel (`src/gui/app_panel_keep.odin:19-29`).
pub const PanelKeep = struct {
    seen: bool = false,
    query: [DiffFind.QUERY_BYTES_MAX]u8 = undefined,
    query_len: u32 = 0,
    finding: bool = false,
    pick: Pick = .changes,
    turn: u32 = 0,
    split: bool = false,
    wrap: bool = true,
    whitespace: bool = false,
    hide_tests: bool = false,
    tree: bool = false,
    picked_file: ?u32 = null,
    open_mask: [KEEP_FILES_MAX]bool = @splat(false),
    open_hashes: [KEEP_FILES_MAX]u64 = @splat(0),
    open_count: u32 = 0,
    scroll: f32 = 0,
    scroll_h: f32 = 0,
    first: u32 = 0,
    selection: @FieldType(body_file.Body, "selection") = null,
};

const SourceKey = struct {
    pick: Pick = .changes,
    turn: u32 = 0,
    base_hash: u64 = 0,
    subagent_hash: u64 = 0,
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
    /// Minimum text widths for the source picker and head branch before compact two-row mode.
    source_min: f32,
    head_min: f32,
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
        .strip = 40,
        .tab_height = Tab.Sizes.PIXELS.height,
        .tab_pad = Tab.Sizes.PIXELS.pad,
        .tab_gap = Tab.Sizes.PIXELS.gap,
        .tab_close = Tab.Sizes.PIXELS.close,
        .strip_button = IconButton.DEFAULT_SIDE,
        .hover_top = Tab.Sizes.PIXELS.hover_top,
        .hover_height = Tab.Sizes.PIXELS.hover_height,
        .launcher_width = 236,
        .toolbar = 34,
        .label_button = 26,
        .tool_button = IconButton.DEFAULT_SIDE,
        .segment = IconButton.DEFAULT_SIDE,
        .source_min = 48,
        .head_min = 48,
        .head_max = 192,
        .narrow = 320,
        .row = 32,
        .row_icon = 16,
        .row_button = IconButton.DEFAULT_SIDE,
        .tree = 200,
    };

    const CELLS: Sizes = .{
        .strip = 1,
        .tab_height = Tab.Sizes.CELLS.height,
        .tab_pad = Tab.Sizes.CELLS.pad,
        .tab_gap = Tab.Sizes.CELLS.gap,
        .tab_close = Tab.Sizes.CELLS.close,
        .strip_button = 2,
        .hover_top = Tab.Sizes.CELLS.hover_top,
        .hover_height = Tab.Sizes.CELLS.hover_height,
        .launcher_width = 28,
        .toolbar = 1,
        .label_button = 1,
        .tool_button = 2,
        .segment = 2,
        .source_min = 6,
        .head_min = 4,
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
    /// The file of the sideways bar: the last one hovered or scrolled.
    bar_file: ?u32 = null,
    bar_grab: f32 = 0,
    vbar_grab: f32 = 0,
    has_vbar: bool = false,
    find: DiffFind = .{},
    request: ?@import("DiffPending.zig") = null,
    /// A diff load waits: Refresh spins (src/gui/app_panel.odin:387).
    loading: bool = false,
    wants_refresh: bool = false,
    surface: Surface = .diff,
    /// An opened file has its own tab beside Diff; true while that tab is on screen
    /// (reference: src/gui/app_panel.odin:91-110, app_surfaces.odin:132-135).
    file_shown: bool = false,
    git_is_jj: bool = false,
    launcher_choice: ?LauncherChoice = null,
    launcher_request: ?LauncherRequest = null,
    terminal_requested: bool = false,
    pull_tab: ?@import("../source_control/github.zig").Number = null,
    source: enum { pending, git, recorded } = .pending,
    probe_source: bool = false,
    /// The source picker's choice; `turn` is its turn number (1: the first) for `.turn`.
    pick: Pick = .changes,
    turn: u32 = 0,
    /// Git has no worktree here: the picker offers only the recorded sources.
    no_git: bool = false,
    source_menu: bool = false,
    source_button: titan.Id = .none,
    base_menu: bool = false,
    base_button: titan.Id = .none,
    jump: ?u32 = null,
    layout_cache: std.ArrayList(SectionLayout) = .empty,
    scroll_anchor: ?ScrollAnchor = null,
    layout_key: LayoutKey = .{},
    launcher: Launcher = .closed,
    launcher_leaf: ?u32 = null,
    launcher_button_id: titan.Id = .none,
    subagent_menu_owner: titan.Id = .none,
    /// The tabs that drag a panel to another dock place: Main (the chat) and the panel tab.
    dock_main: titan.Id = .none,
    dock_views: titan.Id = .none,
    /// Horizontal scroll state of the center tab strip when tabs overflow.
    center_tabs_scroll: @import("../../layouts/shell/tabs.zig").StripScroll = .{},
    /// Horizontal scroll state of the right panel tab strip when tabs overflow.
    panel_tabs_scroll: @import("../../layouts/shell/tabs.zig").StripScroll = .{},
    /// User-ordered right panel tabs (pinned first, then unpinned).
    panel_tab_order: [PANEL_TABS_MAX]PanelTabEntry = undefined,
    panel_tab_order_len: u8 = 0,
    files_list: std.ArrayList(File) = .empty,
    files: []File = &.{},
    count: u32 = 0,
    paths_buf: std.ArrayList(u8) = .empty,
    paths: []u8 = &.{},
    paths_len: u32 = 0,
    viewed_hashes: std.hash_map.Auto(u64, void) = .empty,
    /// Per-(source, path) user expand/collapse overrides preserved across live diff refreshes.
    open_choices: std.hash_map.Auto(u64, bool) = .empty,
    loaded_source: ?SourceKey = null,
    default_open_latched: bool = false,
    default_open_locked: bool = false,
    default_open: bool = true,
    reanchor_scroll: bool = false,
    head_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    head_len: u8 = 0,
    base_bytes: [BRANCH_BYTES_MAX]u8 = undefined,
    base_len: u8 = 0,
    reveal: ?Reveal = null,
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
    /// The reads that failed since the last good one.
    failed_asks: u8 = 0,
    subagent: SubagentContext = .{},
    tree: bool = false,
    folded_dirs: [FOLDED_DIRS_MAX]u64 = undefined,
    folded_dirs_len: u8 = 0,
    picked_file: ?u32 = null,
    /// The toolbar's controls, kept while its retained view replays: their tooltips.
    tool_ids: std.enums.EnumArray(Tool, titan.Id) = .initFill(.none),
    /// The file whose path was copied last, and when.
    copied: ?u32 = null,
    copied_at_ms: u64 = 0,

    /// A snapshot has no Git stat stream. Use the default tracked-path order.
    pub fn load(
        view: *DiffView,
        files: []const FileInput,
        head_name: []const u8,
        base_name: []const u8,
    ) LoadError!void {
        if (files.len > FILES_MAX) return error.TooManyFiles;
        for (files) |file| if (file.path.len > PATH_BYTES_MAX) return error.PathsTooLong;
        // Only the descriptors move. Patch bytes and their highlights stay together.
        const items = try view.gpa.dupe(FileInput, files);
        defer view.gpa.free(items);
        std.sort.pdq(FileInput, items, {}, path_less);
        return view.load_ordered(items, head_name, base_name);
    }

    fn path_less(_: void, lhs: FileInput, rhs: FileInput) bool {
        return std.mem.order(u8, lhs.path, rhs.path) == .lt;
    }

    fn compute_file_hash(file: FileInput) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(file.path);
        hasher.update(&.{0});
        hasher.update(file.old_path);
        hasher.update(&.{0});
        hasher.update(std.mem.asBytes(&file.add));
        hasher.update(std.mem.asBytes(&file.del));
        hasher.update(file.patch);
        for (file.parts) |part| {
            hasher.update(&.{1});
            hasher.update(part.text);
        }
        return hasher.final();
    }

    fn source_key_for(view: *const DiffView, base_name: []const u8) SourceKey {
        return .{
            .pick = view.pick,
            .turn = if (view.pick == .turn) view.turn else 0,
            .base_hash = std.hash.Wyhash.hash(0, base_name),
            .subagent_hash = if (view.subagent.active)
                std.hash.Wyhash.hash(1, view.subagent.worktree())
            else
                0,
        };
    }

    fn current_source_key(view: *const DiffView) SourceKey {
        return view.source_key_for(view.base_bytes[0..view.base_len]);
    }

    fn section_open_key(source: SourceKey, path_bytes: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0x517cc1b727220a95);
        const pick_tag: u8 = @backingInt(source.pick);
        hasher.update(&.{pick_tag});
        hasher.update(std.mem.asBytes(&source.turn));
        hasher.update(std.mem.asBytes(&source.base_hash));
        hasher.update(std.mem.asBytes(&source.subagent_hash));
        hasher.update(&.{0});
        hasher.update(path_bytes);
        return hasher.final();
    }

    fn path_hash(path_bytes: []const u8) u64 {
        return std.hash.Wyhash.hash(0x9e3779b97f4a7c15, path_bytes);
    }

    /// Sets `index`'s open state and remembers it across live diff reloads for this source.
    pub fn set_file_open(view: *DiffView, index: u32, open: bool) void {
        assert(index < view.count);
        view.files[index].open = open;
        const source = view.loaded_source orelse view.current_source_key();
        view.open_choices.put(
            view.gpa,
            section_open_key(source, view.path(index)),
            open,
        ) catch |err| {
            std.log.warn("diff_view: open_choices put failed: {t}", .{err});
        };
    }
    fn file_of_row(view: *const DiffView, row: u32) ?struct { file: u32, offset: u32 } {
        for (0..view.count) |i| {
            const idx: u32 = @intCast(i);
            const sec = view.rows.section(idx);
            if (row >= sec.first and row < sec.first + sec.count) {
                return .{ .file = idx, .offset = row - sec.first };
            }
        }
        return null;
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

        const next_source = view.source_key_for(base_name);
        const same_source = if (view.loaded_source) |prev|
            std.meta.eql(prev, next_source)
        else
            false;

        // Capture live browsing state before replacing rows/paths on an in-place refresh.
        var picked_buf: [1024]u8 = undefined;
        var picked_len: usize = 0;
        var sel_path_buf: [1024]u8 = undefined;
        var sel_path_len: usize = 0;
        var sel_anchor_off: u32 = 0;
        var sel_end_off: u32 = 0;
        var prev_selection: ?@import("diff_selection.zig").Selection = null;
        var prev_comment_open = false;
        var prev_comment_now = false;
        var prev_comment_focus = false;
        var prev_comment_len: u32 = 0;
        var prev_comment_bytes: [4096]u8 = undefined;
        var prev_top: titan.scroll.Top = .{};
        var anchor_path_buf: [1024]u8 = undefined;
        var anchor_path_len: usize = 0;
        var anchor_row_off: ?u32 = null;
        var anchor_at_end = false;

        if (same_source) {
            prev_top = view.body.top();
            if (view.picked_file) |pf| if (pf < view.count) {
                const p = view.path(pf);
                if (p.len <= picked_buf.len) {
                    @memcpy(picked_buf[0..p.len], p);
                    picked_len = p.len;
                }
            };
            if (view.scroll_anchor) |anchor| {
                anchor_at_end = anchor.at_end;
                if (anchor.file < view.count) {
                    const p = view.path(anchor.file);
                    if (p.len <= anchor_path_buf.len) {
                        @memcpy(anchor_path_buf[0..p.len], p);
                        anchor_path_len = p.len;
                        if (anchor.row) |r| {
                            const sec = view.rows.section(anchor.file);
                            if (r >= sec.first and r < sec.first + sec.count) {
                                anchor_row_off = r - sec.first;
                            }
                        }
                    }
                }
            }
            if (view.body.selection) |s| {
                if (view.file_of_row(s.anchor.row)) |a_loc| {
                    if (view.file_of_row(s.end.row)) |e_loc| {
                        if (a_loc.file == e_loc.file) {
                            const p = view.path(a_loc.file);
                            if (p.len <= sel_path_buf.len) {
                                @memcpy(sel_path_buf[0..p.len], p);
                                sel_path_len = p.len;
                                sel_anchor_off = a_loc.offset;
                                sel_end_off = e_loc.offset;
                                prev_selection = s;
                                prev_comment_open = view.body.comment_open;
                                prev_comment_now = view.body.comment_now;
                                prev_comment_focus = view.body.comment_focus;
                                prev_comment_len = view.body.comment_len;
                                @memcpy(
                                    prev_comment_bytes[0..prev_comment_len],
                                    view.body.comment_bytes[0..prev_comment_len],
                                );
                            }
                        }
                    }
                }
            }
        } else {
            view.default_open_latched = false;
            view.default_open_locked = false;
            view.default_open = true;
        }

        try view.rows.load(view.gpa, files);
        view.clear_layout_cache();
        try view.files_list.resize(view.gpa, files.len);
        try view.layout_cache.resize(view.gpa, files.len);
        for (view.layout_cache.items) |*entry| entry.* = .{};
        try view.paths_buf.resize(view.gpa, bytes);
        view.files = view.files_list.items;
        view.paths = view.paths_buf.items;
        view.find.invalidate();
        view.source = .git;
        view.jump = null;
        view.body = .{};
        view.paths_len = 0;
        view.tests_count = 0;
        view.error_len = 0;
        view.failed_asks = 0;
        view.reanchor_scroll = false;

        // Latch `default_open = true` once a source has <= DEFAULT_OPEN_LINES so live edits
        // passing 400 lines never collapse files the user is reading. Only an explicit
        // Collapse/Expand all (`default_open_locked`) locks `false` when the diff shrinks back.
        const body_lines = view.rows.body_lines();
        if (!view.default_open_locked and body_lines > 0) {
            if (!view.default_open_latched) {
                view.default_open = body_lines <= DEFAULT_OPEN_LINES;
                view.default_open_latched = true;
            } else if (!view.default_open and body_lines <= DEFAULT_OPEN_LINES) {
                view.default_open = true;
            }
        }
        const fallback_open = if (view.default_open_latched)
            view.default_open
        else
            body_lines <= DEFAULT_OPEN_LINES;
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
            const hash = compute_file_hash(file);
            const is_viewed = view.viewed_hashes.contains(hash);
            const open_pref = view.open_choices.get(section_open_key(next_source, file.path)) orelse
                fallback_open;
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
                .omitted = file.omitted,
                .binary = file.binary,
                .open = if (file.omitted or is_viewed) false else open_pref,
                .viewed = is_viewed,
                .content_hash = hash,
            };
        }
        view.count = @intCast(files.len);
        @memcpy(view.head_bytes[0..head_name.len], head_name);
        view.head_len = @intCast(head_name.len);
        @memcpy(view.base_bytes[0..base_name.len], base_name);
        view.base_len = @intCast(base_name.len);
        view.loaded_source = next_source;
        view.copied = null;
        view.reveal = null;
        view.picked_file = null;
        view.bar_file = null;

        if (same_source) {
            view.body.set_top(prev_top, .{ .row = std.math.maxInt(u32) });
            if (picked_len > 0) {
                view.picked_file = view.find_path(picked_buf[0..picked_len]);
            }
            if (anchor_path_len > 0) {
                if (view.find_path(anchor_path_buf[0..anchor_path_len])) |af| {
                    const sec = view.rows.section(af);
                    const remapped_row: ?u32 = if (anchor_row_off) |off|
                        if (off < sec.count) sec.first + off else null
                    else
                        null;
                    view.scroll_anchor = .{
                        .file = af,
                        .row = remapped_row,
                        .at_end = anchor_at_end,
                    };
                    if (prev_top.row > 0) view.reanchor_scroll = true;
                }
            }
            if (prev_selection) |saved_sel| {
                if (sel_path_len > 0) {
                    if (view.find_path(sel_path_buf[0..sel_path_len])) |sf| {
                        const sec = view.rows.section(sf);
                        var restored = saved_sel;
                        restored.file = sf;
                        restored.anchor.row = sec.first + sel_anchor_off;
                        restored.end.row = sec.first + sel_end_off;
                        restored.dragging = false;
                        if (view.files[sf].open and restored.fits(&view.rows)) {
                            view.body.selection = restored;
                            view.body.comment_open = prev_comment_open;
                            view.body.comment_now = prev_comment_now;
                            view.body.comment_focus = prev_comment_focus;
                            view.body.comment_len = prev_comment_len;
                            @memcpy(
                                view.body.comment_bytes[0..prev_comment_len],
                                prev_comment_bytes[0..prev_comment_len],
                            );
                        }
                    }
                }
            }
        }
    }

    /// A timeline path chip opens its matching section even if it was already visible.
    pub fn reveal_file(
        view: *DiffView,
        ctx: *Context,
        chip: titan.Id,
        path_bytes: []const u8,
    ) Error!void {
        if (view.find_path(path_bytes)) |index| {
            try titan.animation.animate(ctx, @src(), chip, 0, .{
                .from = 32,
                .to = 0,
                .duration_ms = REVEAL_MS,
                .easing = .linear,
                .pacing = .decorative,
            });
            view.set_file_open(index, true);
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
        view.set_file_open(file, true);
        view.body.selection = null;
        const row = if (line) |number| view.rows.line_row(file, number) else null;
        view.body.revealed_row = row;
        view.jump = first + if (row) |index| 1 + index - view.rows.section(file).first else 0;
        view.surface = .diff;
        view.file_shown = false;
        return true;
    }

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

    /// A read failed: its error shows with a Retry, and the files of the last good read stay.
    pub fn ask_failed(view: *DiffView, message: []const u8) void {
        assert(message.len > 0);
        const len = @min(message.len, ERROR_BYTES_MAX);
        @memcpy(view.error_bytes[0..len], message[0..len]);
        view.error_len = @intCast(len);
        view.failed_asks +|= 1;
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
        const value = try titan.animation.animation_value(ctx, @src(), reveal.chip, 0) orelse 0;
        if (value > 0) return .{ .file = reveal.file, .percent = @intFromFloat(@round(value)) };
        view.reveal = null;
        return null;
    }

    fn clear_layout_cache(view: *DiffView) void {
        for (view.layout_cache.items) |*entry| entry.deinit(view.gpa);
        view.scroll_anchor = null;
        view.layout_key = .{};
    }

    pub fn deinit(view: *DiffView) void {
        view.clear();
    }

    pub fn clear(view: *DiffView) void {
        view.clear_layout_cache();
        view.layout_cache.deinit(view.gpa);
        view.files_list.deinit(view.gpa);
        view.paths_buf.deinit(view.gpa);
        view.viewed_hashes.deinit(view.gpa);
        view.open_choices.deinit(view.gpa);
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
    pub const ViewedCounts = struct { viewed: u32 = 0, total: u32 = 0 };

    /// Count of viewed and total visible files (respecting `hide_tests`).
    pub fn viewed_counts(view: *const DiffView) ViewedCounts {
        var counts: ViewedCounts = .{};
        for (view.files[0..view.count]) |file| {
            if (view.hide_tests and file.is_test) continue;
            counts.total += 1;
            if (file.viewed) counts.viewed += 1;
        }
        return counts;
    }

    /// Marks `index` as viewed or unviewed, updating hash tracking and collapsing viewed files.
    pub fn set_viewed(view: *DiffView, index: u32, viewed: bool) std.mem.Allocator.Error!void {
        assert(index < view.count);
        const file = &view.files[index];
        file.viewed = viewed;
        if (viewed) {
            try view.viewed_hashes.put(view.gpa, file.content_hash, {});
            file.open = false;
            view.body.clear_selection();
            if (view.bar_file == index) view.bar_file = null;
        } else {
            _ = view.viewed_hashes.remove(file.content_hash);
            if (!file.omitted) file.open = true;
        }
    }

    /// Toggles viewed state for `index` and returns the new state.
    pub fn toggle_viewed(view: *DiffView, index: u32) std.mem.Allocator.Error!bool {
        assert(index < view.count);
        const next = !view.files[index].viewed;
        try view.set_viewed(index, next);
        return next;
    }

    /// First visible file index (skipping hidden tests), or null when none are visible.
    pub fn first_visible_file(view: *const DiffView) ?u32 {
        for (view.files[0..view.count], 0..) |file, i| {
            if (view.hide_tests and file.is_test) continue;
            return @intCast(i);
        }
        return null;
    }

    /// Finds the next (or previous when `reverse`) visible unviewed file index, wrapping around.
    pub fn next_unviewed(view: *const DiffView, from: ?u32, reverse: bool) ?u32 {
        if (view.count == 0) return null;
        const n = view.count;
        const start: u32 = if (from) |cur|
            if (reverse) (cur + n - 1) % n else (cur + 1) % n
        else if (reverse)
            n - 1
        else
            0;
        var step: u32 = 0;
        while (step < n) : (step += 1) {
            const idx: u32 = if (reverse)
                (start + n - (step % n)) % n
            else
                (start + step) % n;
            const file = view.files[idx];
            if (view.hide_tests and file.is_test) continue;
            if (!file.viewed) return idx;
        }
        return null;
    }

    /// Handles diff-pane keyboard shortcuts: `v` toggles viewed on active file; `n`/`p` jump to
    /// next/previous unviewed file. Returns true when the key was handled.
    pub fn handle_viewed_key(view: *DiffView, key: titan.event.Key) bool {
        if (key.action != .press or key.code != .codepoint or !key.mods.is_none()) return false;
        if (view.count == 0) return false;
        switch (key.codepoint) {
            'v' => {
                const target = view.picked_file orelse
                    view.bar_file orelse
                    view.first_visible_file() orelse
                    return false;
                if (target >= view.count) return false;
                view.picked_file = target;
                _ = view.toggle_viewed(target) catch return false;
                return true;
            },
            'n', 'p' => {
                const reverse = key.codepoint == 'p';
                const target = view.next_unviewed(view.picked_file, reverse) orelse return false;
                view.picked_file = target;
                if (!view.files[target].omitted) view.set_file_open(target, true);
                view.jump_to(target);
                return true;
            },
            else => return false,
        }
    }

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
            if (file.omitted or (view.hide_tests and file.is_test)) continue;
            if (file.open) return true;
        }
        return false;
    }

    /// The changed lines of a file. A removed line and the line that replaces it count once,
    /// as modified. A file with no patch keeps the plain totals.
    pub fn line_counts(view: *const DiffView, index: u32) TriStat.Counts {
        const file = &view.files[index];
        const modified = @min(view.rows.section(index).modified, file.add, file.del);
        return .{ .add = file.add - modified, .mod = modified, .del = file.del - modified };
    }

    /// Saves the current DiffView browsing state into `keep` (`src/gui/app_panel_keep.odin:123-139`).
    pub fn save_keep(view: *const DiffView, keep: *PanelKeep, scroll: f32, scroll_h: f32) void {
        keep.seen = true;
        keep.pick = view.pick;
        keep.turn = view.turn;
        keep.split = view.split;
        keep.wrap = view.wrap;
        keep.whitespace = view.whitespace;
        keep.hide_tests = view.hide_tests;
        keep.tree = view.tree;
        keep.picked_file = view.picked_file;
        const saved = @min(view.count, KEEP_FILES_MAX);
        keep.open_count = saved;
        for (view.files[0..saved], 0..) |file, i| {
            keep.open_mask[i] = file.open;
            keep.open_hashes[i] = path_hash(view.path(@intCast(i)));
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
        const saved = @min(keep.open_count, KEEP_FILES_MAX);
        if (saved > 0) {
            for (0..view.count) |i| {
                const idx: u32 = @intCast(i);
                if (view.files[idx].omitted or view.files[idx].viewed) continue;
                const h = path_hash(view.path(idx));
                for (0..saved) |k| {
                    if (keep.open_hashes[k] == h) {
                        view.set_file_open(idx, keep.open_mask[k]);
                        break;
                    }
                }
            }
        }
        view.picked_file = null;
        if (keep.picked_file) |file| if (file < view.count) {
            view.picked_file = file;
        };
        view.body.first = keep.first;
        view.body.selection = keep.selection;
        if (keep.selection) |s| {
            if (!s.fits(&view.rows)) view.body.selection = null;
        }
    }

    /// Restores DiffView browsing state from `keep` (`src/gui/app_panel_keep.odin:141-165`).
    pub fn load_keep(view: *DiffView, keep: *const PanelKeep) void {
        if (!keep.seen) return;
        view.pick = keep.pick;
        view.turn = keep.turn;
        view.split = keep.split;
        view.wrap = keep.wrap;
        view.whitespace = keep.whitespace;
        view.hide_tests = keep.hide_tests;
        view.tree = keep.tree;
        view.picked_file = keep.picked_file;
        const saved = @min(keep.open_count, KEEP_FILES_MAX);
        if (saved > 0) {
            for (0..view.count) |i| {
                const idx: u32 = @intCast(i);
                if (view.files[idx].omitted or view.files[idx].viewed) continue;
                const h = path_hash(view.path(idx));
                for (0..saved) |k| {
                    if (keep.open_hashes[k] == h) {
                        view.set_file_open(idx, keep.open_mask[k]);
                        break;
                    }
                }
            }
        }
    }
};

/// A toolbar control with a tooltip.
const Tool = enum { source, counts, search, refresh, all, stacked, split, wrap, ws, tests, tree };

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
        .search => if (view.find.shown) "Hide search" else "Find in changes",
        .refresh => if (view.loading) "Refreshing diff…" else "Refresh diff",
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
        if (id != .none) try titan.Tooltip.new(id)
            .text(tool_tip(view, control, &buf))
            .side(.below)
            .show(ctx);
    }
}

pub const DrawOptions = struct {
    width: f32,
    code_font: i32,
    project_open: bool = false,
    terminals: ?*TerminalTabs = null,
    /// The opened file: its tab stays beside Diff while the diff shows.
    files: ?*@import("../files/files_view.zig") = null,
    /// The turns with recorded changes, newest first: the picker's Runs rows.
    turns: []const TurnRef = &.{},
    /// A diff load waits.
    loading: bool = false,
    /// False when a surrounding dock tab strip already draws the strip chrome.
    show_strip: bool = true,
};

/// The pane: the tab strip, then the Changes view. `maxed`: the pane covers the frame, and the
/// strip offers "Restore layout" in place of the expand button.
pub fn draw(
    view: *DiffView,
    ctx: *Context,
    maxed: bool,
    app: ?*App,
    options: DrawOptions,
) Error!Action {
    const width = options.width;
    const sizes: Sizes = .of(&ctx.metrics);
    view.loading = options.loading or view.request != null;
    const pane_id = try ctx.make_id(@src(), .none);
    const pane = try elements.open(ctx).begin_and_close(ctx, div().with_id(pane_id)
        .tag("diff_view").flex_col().w(.grow).h(.grow));
    const cell_border: f32 = if (ctx.metrics.unit == .cell) blk: {
        if (ctx.box_of(pane_id)) |box| {
            if (box.width < width and width - box.width <= 1) break :blk width - box.width;
        }
        break :blk 0;
    } else 0;
    const pane_width = @max(width - cell_border, 0);
    const action: Action = if (options.show_strip)
        try panel_strip(view, ctx, sizes, maxed, app, options.files, options.terminals)
    else
        .none;
    if (ctx.metrics.unit == .pixel) try frame_layout.body_begin(ctx, @src());
    if (try draw_toolbar(view, ctx, sizes, pane_width, width)) ctx.refresh(@src());
    if (view.subagent.active) try draw_subagent_source_context(view, ctx, sizes, pane_width);
    if (try source_menu(view, ctx, options.turns)) view.wants_refresh = true;
    if (try base_menu(view, ctx)) view.wants_refresh = true;
    if (view.truncated) {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, div().at(@src()).tag("diff_truncated").w(.grow).px(.md).py(.xs)
            .bg(.code).border(.thin).border_sides(.{ .left = false, .right = false, .top = false })
            .child(elements.text("This preview exceeds the size limit. " ++
            "Changes shown are incomplete. Totals include all changes.")
            .text_role(.small).text_color(.muted)));
    }
    const visible = view.visible_count();
    if (view.error_len > 0 and visible > 0) try draw_old_note(view, ctx);
    const body_id = try ctx.make_id(@src(), .none);
    const body = try elements.open(ctx).begin_and_close(
        ctx,
        div().with_id(body_id).w(.grow).h(.grow),
    );
    const show_empty = view.request == null and visible == 0 and
        (view.error_len > 0 or view.source != .pending);
    const files_action: Action = if (show_empty) empty: {
        var empty_buf: [192]u8 = undefined;
        {
            var tree = elements.open(ctx);
            defer tree.close();
            var empty = try tree.begin(ctx, div().at(@src()).tag("diff_empty").flex_col().w(.grow)
                .h(.grow).items_center().justify_center().px(.md).gap(.sm));
            defer empty.end(ctx);
            try empty.lower(ctx, titan.components.Icon.new(.file_diff).icon_size(.normal)
                .text_color(.faint));
            try empty.lower(ctx, elements.text(empty_state_text(view, &empty_buf)).text_role(.small)
                .text_color(if (view.error_len > 0) .danger else .faint));
            if (view.error_len > 0) try retry_button(view, ctx);
        }
        if (ctx.box_of(body_id)) |area| {
            try view.find.bar(ctx, &view.rows, area);
        } else if (view.find.shown) ctx.refresh(@src());
        break :empty .none;
    } else try draw_files(view, ctx, sizes, pane_width, options);
    if (view.tree and visible > 0) try draw_tree(view, ctx, sizes);
    body.end(ctx);
    if (ctx.metrics.unit == .pixel) titan.column_end(ctx);
    pane.end(ctx);
    if (view.wants_refresh) {
        view.wants_refresh = false;
        return .refresh;
    }
    return if (action == .none) files_action else action;
}

/// The row over the files of the last good read when a later read failed.
fn draw_old_note(view: *DiffView, ctx: *Context) Error!void {
    var note_buf: [ERROR_BYTES_MAX + 64]u8 = undefined;
    const note = std.mem.print(
        &note_buf,
        "Old diff. Refresh failed: {s}",
        .{view.error_text()},
    ) catch unreachable;
    var tree = elements.open(ctx);
    defer tree.close();
    var row = try tree.begin(ctx, div().at(@src()).tag("diff_old").w(.grow).px(.md).py(.xs)
        .gap(.md).items_center().bg(.code).border(.thin)
        .border_sides(.{ .left = false, .right = false, .top = false }));
    defer row.end(ctx);
    try row.lower(ctx, div().at(@src()).w(.grow)
        .child(elements.text(note).text_role(.small).text_color(.danger)));
    try retry_button(view, ctx);
}

fn retry_button(view: *DiffView, ctx: *Context) Error!void {
    if (try titan.Button.draw(ctx, @src(), "Retry", .{
        .tag = "diff_retry",
        .variant = .secondary,
        .size = .compact,
        .icon = .refresh,
    })) view.wants_refresh = true;
}

pub fn strip_begin(ctx: *Context, sizes: Sizes, tag: []const u8) Error!void {
    const outline = Tab.outline(ctx);
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var tree = elements.open(ctx);
    defer tree.close();
    var strip = try tree.begin(ctx, div().at(@src()).tag(tag).w(.grow)
        .h(.{ .fixed = sizes.strip }).bg(if (pixels) .tab_bar else .none)
        .fill_override(if (pixels) tokens.bg else ctx.options.theme.rgba(.none))
        .border(if (outline) .hairline else if (pixels) .thin else .none)
        .border_color(if (outline) .tab_outline else .border_variant)
        .border_rgba(if (!outline and pixels) tokens.border_soft else null)
        .border_sides(.{ .left = false, .top = false, .right = false, .bottom = true })
        .overlay_border().items_end());
    _ = try strip.begin(ctx, div().at(@src()).w(.grow).h(.{ .fixed = sizes.tab_height })
        .gap(.tab_gap));
}

/// Closes the two rows of `strip_begin`.
pub fn strip_end(ctx: *Context) void {
    titan.row_end(ctx);
    titan.row_end(ctx);
}

const PANEL_TABS_MAX: usize = 2 + TerminalTabs.TABS_MAX;

const PanelTabKind = union(enum) {
    surface,
    file,
    terminal: TerminalTabs.Id,

    fn eql(a: PanelTabKind, b: PanelTabKind) bool {
        return switch (a) {
            .surface => b == .surface,
            .file => b == .file,
            .terminal => |id| switch (b) {
                .terminal => |other| id == other,
                else => false,
            },
        };
    }
};

const PanelTabEntry = struct {
    kind: PanelTabKind,
    pinned: bool = false,
};

const TabMenuAction = enum {
    none,
    pin,
    move_start,
    move_end,
    close,
    close_others,
    close_right,
};

const TabMenuOptions = struct {
    pinned: bool = false,
    can_pin: bool = true,
    can_move_start: bool = false,
    can_move_end: bool = false,
    can_close: bool = true,
    can_close_others: bool = false,
    can_close_right: bool = false,
    pin_tag: []const u8 = "subagent_pin",
};

fn tab_context_menu(
    view: *DiffView,
    ctx: *Context,
    id: titan.Id,
    opts: TabMenuOptions,
) Error!TabMenuAction {
    if (ctx.target_of(id)) |target| for (ctx.frame_events()) |*event| {
        if (event.data != .mouse or ctx.match(event, target, @src()) != .yes) continue;
        const mouse = event.data.mouse;
        if (mouse.button != .right or mouse.action != .press) continue;
        ctx.handle(event, @src());
        view.subagent_menu_owner = id;
        view.launcher = .subagent;
        ctx.refresh(@src());
    };
    var open = view.launcher == .subagent and view.subagent_menu_owner == id;
    var items: [7]titan.Menu.Item = undefined;
    var actions: [7]TabMenuAction = undefined;
    var count: usize = 0;
    if (opts.can_pin) {
        items[count] = .{
            .label = if (opts.pinned) "Unpin tab" else "Pin tab",
            .tag = opts.pin_tag,
            .icon = .oct_pin,
        };
        actions[count] = .pin;
        count += 1;
    }
    items[count] = .{
        .label = "Move to start",
        .tag = "tab_move_start",
        .disabled = !opts.can_move_start,
    };
    actions[count] = .move_start;
    count += 1;
    items[count] = .{
        .label = "Move to end",
        .tag = "tab_move_end",
        .disabled = !opts.can_move_end,
    };
    actions[count] = .move_end;
    count += 1;
    items[count] = .{ .kind = .separator };
    actions[count] = .none;
    count += 1;
    items[count] = .{
        .label = "Close tab",
        .tag = "tab_close",
        .disabled = !opts.can_close,
    };
    actions[count] = .close;
    count += 1;
    items[count] = .{
        .label = "Close other tabs",
        .tag = "tab_close_others",
        .disabled = !opts.can_close_others,
    };
    actions[count] = .close_others;
    count += 1;
    items[count] = .{
        .label = "Close tabs to right",
        .tag = "tab_close_right",
        .disabled = !opts.can_close_right,
    };
    actions[count] = .close_right;
    count += 1;

    const result = try titan.Menu.new().tag("view_menu").key(.{ .number = @backingInt(id) })
        .show(ctx, @src(), id, &open, items[0..count]);
    if (!open and view.launcher == .subagent and view.subagent_menu_owner == id) {
        view.launcher = .closed;
    }
    if (result.picked) |picked| return actions[picked];
    return .none;
}

/// What a click on a subagent tab or its menu does.
const TabAction = enum {
    none,
    select,
    close,
    pin,
    move_start,
    move_end,
    close_others,
    close_right,
};

pub fn main_strip(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    app: *App,
    underlined: bool,
    width: f32,
) Error!bool {
    const StripScroll = @import("../../layouts/shell/tabs.zig").StripScroll;
    const subagents_max = @import("../chat/subagents/subagent_tabs.zig").SUBAGENTS_MAX;
    const active = app.active_subagent_tab();
    const btw_on = app.btw_active();
    const btw_shown = app.btw_tab();
    const sub_count = app.subagent_tab_count();
    const pixels = ctx.metrics.unit == .pixel;

    view.dock_main = try ctx.make_id(@src(), .none);
    const btw_id = if (btw_shown) try ctx.make_id(@src(), .none) else titan.Id.none;
    var ids: [subagents_max]titan.Id = undefined;
    for (0..sub_count) |i| {
        const subagent: u32 = @intCast(i);
        // Use the session identity: a fresh roster may assign the subagent another index.
        ids[i] = try ctx.make_id(@src(), .{
            .number = app.subagents.view_keys[app.subagents.index_at(subagent)],
        });
    }

    const strip_id = try ctx.make_id(@src(), .none);
    const tab_gap: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.tab_gap)) else 0;
    const tab_chrome = Tab.chrome(.of(&ctx.metrics));

    // Measure each tab's start/width using last frame's box (falling back to chrome + text).
    var starts: [subagents_max + 2]f32 = undefined;
    var widths: [subagents_max + 2]f32 = undefined;
    var tab_count: usize = 0;
    var cursor_x: f32 = 0;

    const main_w = if (ctx.box_of(view.dock_main)) |b|
        b.width
    else
        tab_chrome + ctx.text_size(.small, "Main").width;
    starts[tab_count] = cursor_x;
    widths[tab_count] = main_w;
    cursor_x += main_w + tab_gap;
    tab_count += 1;

    if (btw_shown) {
        const btw_w = if (ctx.box_of(btw_id)) |b|
            b.width
        else
            tab_chrome + ctx.text_size(.small, "/btw").width;
        starts[tab_count] = cursor_x;
        widths[tab_count] = btw_w;
        cursor_x += btw_w + tab_gap;
        tab_count += 1;
    }

    // Account for the `+` launcher button between Main/btw and subagent tabs.
    const plus_w: f32 = if (pixels) sizes.strip_button + tab_gap else 2;
    cursor_x += plus_w;

    for (0..sub_count) |i| {
        const subagent: u32 = @intCast(i);
        var title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
        var label_buf: [SUBAGENT_TAB_BYTES_MAX]u8 = undefined;
        const caption = subagent_tab_caption(
            app.subagent_tab_display_title(subagent, &title_buf),
            &label_buf,
        );
        const w = if (ctx.box_of(ids[i])) |b|
            b.width
        else
            tab_chrome + ctx.text_size(.small, caption).width;
        starts[tab_count] = cursor_x;
        widths[tab_count] = w;
        cursor_x += w + tab_gap;
        tab_count += 1;
    }
    const content_width = @max(@as(f32, 0), cursor_x - tab_gap);
    const strip_width = if (pixels and width > 0)
        width
    else if (ctx.box_of(strip_id)) |b|
        b.width
    else
        content_width;
    const overflow = pixels and strip_width > 0 and content_width > strip_width + 0.5;
    const active_slot: u32 = if (active) |sub_idx|
        sub_idx + (if (btw_shown) @as(u32, 2) else 1)
    else if (btw_on and btw_shown)
        1
    else
        0;
    var scroll = &view.center_tabs_scroll;
    const btn_step = sizes.strip_button + tab_gap;
    var viewport_width = strip_width;
    if (overflow) {
        // Reserve room for any visible scroll chevron buttons at the edges.
        const tentative_left = scroll.offset > 0.5;
        const tentative_right = scroll.offset + strip_width < content_width - 0.5;
        const reserved = (if (tentative_left) btn_step else 0) +
            (if (tentative_right) btn_step else 0);
        viewport_width = @max(@as(f32, 1), strip_width - reserved);
        scroll.offset = StripScroll.clamp(scroll.offset, content_width, viewport_width);

        if (scroll.last_active != active_slot or scroll.last_count != tab_count) {
            scroll.offset = StripScroll.reveal(
                starts[0..tab_count],
                widths[0..tab_count],
                content_width,
                viewport_width,
                scroll.offset,
                active_slot,
            );
        }
        if (ctx.target_of(strip_id)) |target| {
            for (ctx.frame_events()) |*event| {
                if (event.data != .wheel or ctx.match(event, target, @src()) != .yes) continue;
                const delta = StripScroll.wheel_step(
                    event.data.wheel.delta.x,
                    event.data.wheel.delta.y,
                    app.client_settings.tabs_wheel_reverse,
                );
                if (delta != 0) {
                    const next = StripScroll.clamp(
                        scroll.offset + delta,
                        content_width,
                        viewport_width,
                    );
                    if (next != scroll.offset) {
                        scroll.offset = next;
                        ctx.refresh(@src());
                    }
                    ctx.handle(event, @src());
                }
            }
        }
    } else {
        scroll.offset = 0;
    }
    scroll.last_active = active_slot;
    scroll.last_count = @intCast(tab_count);

    const show_left = overflow and scroll.offset > 0.5;
    const show_right = overflow and scroll.offset + viewport_width < content_width - 0.5;

    const outline = Tab.outline(ctx);
    var outer_tree = elements.open(ctx);
    defer outer_tree.close();
    var strip = try outer_tree.begin(ctx, div().with_id(strip_id).tag("center_tabs")
        .w(if (pixels and width > 0) .{ .fixed = strip_width } else .grow)
        .h(.{ .fixed = sizes.strip }).bg(if (pixels) .tab_bar else .none)
        .border(if (outline) .hairline else .none).border_color(.tab_outline)
        .border_sides(.{ .left = false, .top = false, .right = false }).overlay_border()
        .items_end());
    defer strip.end(ctx);
    if (show_left) {
        var btn_box = try strip.begin(ctx, div().at(@src()).h(.{ .fixed = sizes.tab_height })
            .items_center());
        if (try square(
            ctx,
            @src(),
            .chevron_left,
            sizes.strip_button,
            false,
            false,
            "tabs_scroll_left",
        )) {
            scroll.offset = StripScroll.step_prev(
                starts[0..tab_count],
                widths[0..tab_count],
                content_width,
                viewport_width,
                scroll.offset,
            );
            ctx.refresh(@src());
        }
        btn_box.end(ctx);
    }

    var viewport = try strip.begin(ctx, if (overflow)
        div().at(@src()).w(.{ .fixed = viewport_width }).h(.{ .fixed = sizes.tab_height })
            .gap(.tab_gap).overflow_x_hidden().child_offset(-scroll.offset, 0)
    else
        div().at(@src()).w(.grow).h(.{ .fixed = sizes.tab_height }).gap(.tab_gap));
    {
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, Tab.new("Main", .{
            .active = active == null and !btw_on,
            .underlined = underlined,
            .join = .flush_left,
            // Main drags the chat panel anywhere; a subagent tab moves along its strip.
            .drag = .both,
        }).with_id(view.dock_main).tag("main_tab"));
    }
    const main_select = Tab.action(ctx, view.dock_main) == .select;
    var btw_action: Tab.Action = .none;
    if (btw_shown) {
        {
            var tree = elements.open(ctx);
            defer tree.close();
            try tree.lower(ctx, Tab.new("/btw", .{
                .active = active == null and btw_on,
                .close_tag = "btw_close",
            }).with_id(btw_id).tag("btw_tab"));
        }
        try titan.Tooltip.new(btw_id)
            .text(@import("../chat/Btw.zig").TEXT_TIP)
            .side(.below)
            .show(ctx);
        btw_action = Tab.action(ctx, btw_id);
    }
    const picked_diff_or_files = try view_launcher(
        view,
        ctx,
        sizes,
        .center,
        null,
        "center_plus",
        app,
        &app.terminals,
    );
    var act: TabAction = .none;
    var index: u32 = 0;
    for (0..sub_count) |i| {
        const subagent: u32 = @intCast(i);
        var buf: [TAG_BYTES_MAX]u8 = undefined;
        var title_buf: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
        var label_buf: [SUBAGENT_TAB_BYTES_MAX]u8 = undefined;
        const pinned = app.subagent_tab_pinned(subagent);
        const menu_act = try tab_context_menu(view, ctx, ids[i], .{
            .pinned = pinned,
            .can_move_start = app.subagents.destination(subagent, 0) != subagent,
            .can_move_end = app.subagents.destination(subagent, sub_count) != subagent,
            .can_close = true,
            .can_close_others = sub_count > 1,
            .can_close_right = subagent + 1 < sub_count,
        });
        {
            var tree = elements.open(ctx);
            defer tree.close();
            const caption = subagent_tab_caption(
                app.subagent_tab_display_title(subagent, &title_buf),
                &label_buf,
            );
            const tag = std.mem.print(&buf, "subagent_tab_{d}", .{subagent}) catch unreachable;
            try tree.lower(ctx, Tab.new(caption, .{
                .active = active == subagent,
                .role_icon = app.subagents.role_icon(subagent),
                .role_color = app.subagents.icon_color(subagent),
                .pinned = pinned,
                .close_tag = "subagent_close",
                .drag = .horizontal,
            }).with_id(ids[i]).tag(tag));
        }
        const result: TabAction = switch (menu_act) {
            .pin => .pin,
            .move_start => .move_start,
            .move_end => .move_end,
            .close => .close,
            .close_others => .close_others,
            .close_right => .close_right,
            .none => switch (Tab.action(ctx, ids[i])) {
                .none => .none,
                .select => .select,
                .close => .close,
            },
        };
        if (result != .none) {
            act = result;
            index = subagent;
        }
    }
    try drop_subagent(ctx, app, ids[0..sub_count]);
    viewport.end(ctx);

    if (show_right) {
        var btn_box = try strip.begin(ctx, div().at(@src()).h(.{ .fixed = sizes.tab_height })
            .items_center());
        if (try square(
            ctx,
            @src(),
            .chevron_right,
            sizes.strip_button,
            false,
            false,
            "tabs_scroll_right",
        )) {
            scroll.offset = StripScroll.step_next(
                starts[0..tab_count],
                widths[0..tab_count],
                content_width,
                viewport_width,
                scroll.offset,
            );
            ctx.refresh(@src());
        }
        btn_box.end(ctx);
    }

    // The tab list must stay valid until all its elements close.
    if (main_select) {
        if (active != null) app.activate_subagent_tab(null);
        if (btw_on) app.ask(.btw_leave);
        if (active != null or btw_on) ctx.refresh(@src());
        return picked_diff_or_files;
    }
    switch (btw_action) {
        .none => {},
        .select => {
            if (active != null) app.activate_subagent_tab(null);
            if (!btw_on) app.ask(.{ .btw = .side });
            ctx.refresh(@src());
            return picked_diff_or_files;
        },
        .close => {
            app.ask(.btw_close);
            ctx.refresh(@src());
            return picked_diff_or_files;
        },
    }
    switch (act) {
        .none => return picked_diff_or_files,
        .select => app.activate_subagent_tab(index),
        .close => app.close_subagent_tab(index),
        .pin => app.toggle_subagent_tab_pin(index),
        .move_start => {
            const dest = app.subagents.destination(index, 0);
            app.subagents.move(index, dest);
        },
        .move_end => {
            const dest = app.subagents.destination(index, app.subagent_tab_count());
            app.subagents.move(index, dest);
        },
        .close_others => {
            var k = app.subagent_tab_count();
            while (k > 0) {
                k -= 1;
                if (k != index) app.close_subagent_tab(k);
            }
        },
        .close_right => {
            var k = app.subagent_tab_count();
            while (k > index + 1) {
                k -= 1;
                app.close_subagent_tab(k);
            }
        },
    }
    ctx.refresh(@src());
    return picked_diff_or_files;
}

const SUBAGENT_TAB_RUNES: usize = 28;
const SUBAGENT_TAB_BYTES_MAX: usize = SUBAGENT_TAB_RUNES * 4 + 3;

/// Truncate a subagent tab label to `SUBAGENT_TAB_RUNES` codepoints with "…"
/// (app_tabs.odin:397-407).
fn subagent_tab_caption(raw: []const u8, buffer: *[SUBAGENT_TAB_BYTES_MAX]u8) []const u8 {
    var count: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        if (count == SUBAGENT_TAB_RUNES) {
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
fn drop_subagent(ctx: *Context, app: *App, ids: []const titan.Id) Error!void {
    if (ctx.drag.name != .tab or ctx.drag.phase == .idle or ctx.drag.phase == .armed) return;
    const from: u32 = @intCast(std.mem.findScalar(titan.Id, ids, ctx.drag.owner) orelse return);
    const strip_id = ctx.scope.items[ctx.scope.items.len - 1];
    const strip = ctx.target_of(strip_id) orelse return;
    if (!titan.drag.over(ctx, @src(), strip, .tab)) return;
    var slot: u32 = 0;
    for (ids) |id| {
        const box = ctx.box_of(id) orelse return;
        if (ctx.drag.position.x < box.center().x) break;
        slot += 1;
    }
    const dest = app.subagents.destination(from, slot);
    if (titan.drag.take(ctx, @src(), strip, .tab) != null) {
        app.subagents.move(from, dest);
        ctx.refresh(@src());
        return;
    }
    if (dest == from) return;
    const edge = ctx.box_of(ids[dest]) orelse return;
    const line: f32 = @floatFromInt(ctx.metrics.border(.thin));
    const x = if (from < dest) edge.x + edge.width else edge.x;
    try titan.drag.preview(ctx, @src(), .{
        .x = x - line,
        .y = edge.y,
        .width = line * 2,
        .height = edge.height,
    }, .{ .fill = .accent, .tag = "tab_insertion" });
}

fn sync_panel_tabs(
    view: *DiffView,
    has_file: bool,
    terminals: ?*TerminalTabs,
) void {
    var live: [PANEL_TABS_MAX]PanelTabKind = undefined;
    var live_len: usize = 0;
    live[live_len] = .surface;
    live_len += 1;
    if (has_file) {
        live[live_len] = .file;
        live_len += 1;
    }
    if (terminals) |tabs| {
        for (tabs.slots) |slot| {
            const terminal = slot orelse continue;
            if (live_len < PANEL_TABS_MAX) {
                live[live_len] = .{ .terminal = terminal.id };
                live_len += 1;
            }
        }
    }

    var next: [PANEL_TABS_MAX]PanelTabEntry = undefined;
    var next_len: usize = 0;
    for ([_]bool{ true, false }) |pinned_pass| {
        for (view.panel_tab_order[0..view.panel_tab_order_len]) |entry| {
            if (entry.pinned != pinned_pass) continue;
            var is_live = false;
            for (live[0..live_len]) |kind| {
                if (kind.eql(entry.kind)) {
                    is_live = true;
                    break;
                }
            }
            if (!is_live) continue;
            next[next_len] = entry;
            next_len += 1;
        }
    }
    for (live[0..live_len]) |kind| {
        var present = false;
        for (next[0..next_len]) |entry| {
            if (entry.kind.eql(kind)) {
                present = true;
                break;
            }
        }
        if (!present) {
            next[next_len] = .{ .kind = kind, .pinned = false };
            next_len += 1;
        }
    }
    @memcpy(view.panel_tab_order[0..next_len], next[0..next_len]);
    view.panel_tab_order_len = @intCast(next_len);
}
const PanelTabRange = struct { low: usize, high: usize };

fn panel_tab_group(entries: []const PanelTabEntry, index: usize) PanelTabRange {
    var pinned_count: usize = 0;
    for (entries) |entry| {
        if (entry.pinned) pinned_count += 1;
    }
    if (entries[index].pinned) return .{ .low = 0, .high = pinned_count };
    return .{ .low = pinned_count, .high = entries.len };
}

fn panel_tab_move(entries: []PanelTabEntry, from: usize, to: usize) bool {
    if (from >= entries.len) return false;
    const range = panel_tab_group(entries, from);
    var dest = std.math.clamp(to, range.low, range.high);
    if (dest > from) dest -= 1;
    if (dest == from) return false;
    const item = entries[from];
    if (dest < from) {
        @memmove(entries[dest + 1 .. from + 1], entries[dest..from]);
    } else {
        @memmove(entries[from..dest], entries[from + 1 .. dest + 1]);
    }
    entries[dest] = item;
    return true;
}

fn panel_tab_pin(entries: []PanelTabEntry, index: usize, on: bool) void {
    if (index >= entries.len or entries[index].pinned == on) return;
    entries[index].pinned = on;
    var at = index;
    if (on) {
        while (at > 0 and !entries[at - 1].pinned) : (at -= 1) {
            std.mem.swap(PanelTabEntry, &entries[at], &entries[at - 1]);
        }
    } else {
        while (at + 1 < entries.len and entries[at + 1].pinned) : (at += 1) {
            std.mem.swap(PanelTabEntry, &entries[at], &entries[at + 1]);
        }
    }
}

fn close_panel_tab_kind(
    view: *DiffView,
    kind: PanelTabKind,
    app: ?*App,
    files: ?*@import("../files/files_view.zig"),
    terminals: ?*TerminalTabs,
    action: *Action,
) void {
    switch (kind) {
        .surface => action.* = .close,
        .file => {
            if (files) |state| state.close();
            view.file_shown = false;
        },
        .terminal => |tid| {
            if (terminals) |tabs| {
                if (app) |a| {
                    tabs.close(a.gpa, tid);
                } else if (action.* == .none) {
                    action.* = .{ .close_terminal = tid };
                }
            } else if (action.* == .none) {
                action.* = .{ .close_terminal = tid };
            }
        },
    }
}

pub fn panel_strip(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    maxed: bool,
    app: ?*App,
    files: ?*@import("../files/files_view.zig"),
    terminals: ?*TerminalTabs,
) Error!Action {
    const StripScroll = @import("../../layouts/shell/tabs.zig").StripScroll;
    var action: Action = .none;
    const pixels = ctx.metrics.unit == .pixel;
    const dock_manages_file = if (app) |current|
        current.dock.find_opt(.file) != null or current.dock.find_opt(.files) != null
    else
        false;
    const opened = if (dock_manages_file)
        null
    else if (files) |state|
        state.open_path()
    else
        null;
    // reference: src/gui/app_panel.odin:91-110: over Diff an opened file is its own tab. A click
    // on Diff hides the file (surf_hide), a click on the file tab shows it (surf_show).
    const beside_diff = view.surface == .diff and opened != null;
    const terminal_on = terminals != null and terminals.?.selected != null;
    const icon: Icon = switch (view.surface) {
        .diff => .file_diff,
        .git => .git_branch,
        .files => .folder,
        .plan => .list_todo,
        .pulls => .git_pull_request,
    };
    const title = switch (view.surface) {
        .diff => "Diff",
        .git => if (view.git_is_jj) "jj" else "Git",
        .files => "Files",
        .plan => "Plan",
        .pulls => "Pull requests",
    };

    sync_panel_tabs(view, opened != null, terminals);
    const tab_count: usize = view.panel_tab_order_len;

    const strip_id = try ctx.make_id(@src(), .none);
    const viewport_id = try ctx.make_id(@src(), .none);
    view.dock_views = try ctx.make_id(@src(), .none);
    const file_id = if (opened != null) try ctx.make_id(@src(), .none) else titan.Id.none;
    var tab_ids: [PANEL_TABS_MAX]titan.Id = undefined;
    var term_titles: [PANEL_TABS_MAX][24]u8 = undefined;
    var starts: [PANEL_TABS_MAX]f32 = undefined;
    var widths: [PANEL_TABS_MAX]f32 = undefined;
    const tab_gap: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.tab_gap)) else 0;
    const tab_chrome = Tab.chrome(.of(&ctx.metrics));

    var active_slot: u32 = 0;
    var cursor_x: f32 = 0;
    for (view.panel_tab_order[0..tab_count], 0..) |entry, i| {
        const id: titan.Id = switch (entry.kind) {
            .surface => view.dock_views,
            .file => file_id,
            .terminal => |tid| try ctx.make_id(@src(), .{ .number = @backingInt(tid) }),
        };
        tab_ids[i] = id;
        const label: []const u8 = switch (entry.kind) {
            .surface => title,
            .file => std.fs.path.basenamePosix(opened.?),
            .terminal => |tid| std.mem.print(
                &term_titles[i],
                "Terminal {d}",
                .{@backingInt(tid)},
            ) catch unreachable,
        };
        const is_active = switch (entry.kind) {
            .surface => !terminal_on and !(beside_diff and view.file_shown),
            .file => (!beside_diff or view.file_shown) and !terminal_on,
            .terminal => |tid| terminals != null and terminals.?.selected == tid,
        };
        if (is_active) active_slot = @intCast(i);
        const w = if (ctx.box_of(id)) |b|
            b.width
        else
            tab_chrome + ctx.text_size(.small, label).width;
        starts[i] = cursor_x;
        widths[i] = w;
        cursor_x += w + tab_gap;
    }

    const content_width = @max(@as(f32, 0), cursor_x - tab_gap);
    const trailing_w: f32 = if (pixels)
        sizes.strip_button * 2 + tab_gap * 3 + (if (maxed) @as(f32, 96) else 0)
    else
        0;
    const strip_width: f32 = if (ctx.box_of(strip_id)) |b|
        @max(@as(f32, 0), b.width - trailing_w)
    else if (ctx.box_of(viewport_id)) |b|
        b.width
    else
        content_width;
    const overflow = pixels and strip_width > 0 and content_width > strip_width + 0.5;
    var scroll = &view.panel_tabs_scroll;
    const btn_step = sizes.strip_button + tab_gap;
    var viewport_width = strip_width;
    if (overflow) {
        const tentative_left = scroll.offset > 0.5;
        const tentative_right = scroll.offset + strip_width < content_width - 0.5;
        const reserved = (if (tentative_left) btn_step else 0) +
            (if (tentative_right) btn_step else 0);
        viewport_width = @max(@as(f32, 1), strip_width - reserved);
        scroll.offset = StripScroll.clamp(scroll.offset, content_width, viewport_width);

        if (scroll.last_active != active_slot or scroll.last_count != tab_count) {
            scroll.offset = StripScroll.reveal(
                starts[0..tab_count],
                widths[0..tab_count],
                content_width,
                viewport_width,
                scroll.offset,
                active_slot,
            );
        }
        if (ctx.target_of(strip_id)) |target| {
            for (ctx.frame_events()) |*event| {
                if (event.data != .wheel or ctx.match(event, target, @src()) != .yes) continue;
                const reverse = if (app) |a| a.client_settings.tabs_wheel_reverse else false;
                const delta = StripScroll.wheel_step(
                    event.data.wheel.delta.x,
                    event.data.wheel.delta.y,
                    reverse,
                );
                if (delta == 0) continue;
                const next = StripScroll.clamp(
                    scroll.offset + delta,
                    content_width,
                    viewport_width,
                );
                if (next != scroll.offset) {
                    scroll.offset = next;
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                }
            }
        }
    } else {
        scroll.offset = 0;
    }
    scroll.last_active = active_slot;
    scroll.last_count = @intCast(tab_count);

    const show_left = overflow and scroll.offset > 0.5;
    const show_right = overflow and scroll.offset + viewport_width < content_width - 0.5;

    const outline = Tab.outline(ctx);
    var outer_tree = elements.open(ctx);
    defer outer_tree.close();
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var strip_div = div().with_id(strip_id).tag("panel_tabs").w(.grow)
        .h(.{ .fixed = sizes.strip }).bg(if (pixels) .background else .none)
        .border(if (outline) .hairline else if (pixels) .thin else .none)
        .border_color(if (outline) .tab_outline else .border_variant)
        .border_rgba(if (!outline and pixels) tokens.border_soft else null)
        .border_sides(.{ .left = false, .top = false, .right = false, .bottom = true })
        .overlay_border().items_end();
    if (pixels) strip_div = strip_div.fill_override(tokens.bg);
    var strip = try outer_tree.begin(ctx, strip_div);
    defer strip.end(ctx);
    var row = try strip.begin(ctx, div().at(@src()).w(.grow)
        .h(.{ .fixed = sizes.tab_height }).gap(.tab_gap));
    defer row.end(ctx);

    if (show_left) {
        var btn_box = try row.begin(ctx, div().at(@src()).h(.{ .fixed = sizes.tab_height })
            .items_center());
        if (try square(
            ctx,
            @src(),
            .chevron_left,
            sizes.strip_button,
            false,
            false,
            "panel_tabs_scroll_left",
        )) {
            scroll.offset = StripScroll.step_prev(
                starts[0..tab_count],
                widths[0..tab_count],
                content_width,
                viewport_width,
                scroll.offset,
            );
            ctx.refresh(@src());
        }
        btn_box.end(ctx);
    }

    var menu_action: TabMenuAction = .none;
    var menu_index: usize = 0;

    var viewport = if (overflow)
        try row.begin(ctx, div().with_id(viewport_id).w(.{ .fixed = viewport_width })
            .h(.{ .fixed = sizes.tab_height }).gap(.tab_gap).overflow_x_hidden()
            .child_offset(-scroll.offset, 0))
    else
        null;
    {
        for (view.panel_tab_order[0..tab_count], 0..) |entry, i| {
            const id = tab_ids[i];
            const range = panel_tab_group(view.panel_tab_order[0..tab_count], i);
            const m_act = try tab_context_menu(view, ctx, id, .{
                .pinned = entry.pinned,
                .can_pin = true,
                .can_move_start = i > range.low,
                .can_move_end = i + 1 < range.high,
                .can_close = true,
                .can_close_others = tab_count > 1,
                .can_close_right = i + 1 < tab_count,
                .pin_tag = "panel_tab_pin",
            });
            if (m_act != .none) {
                menu_action = m_act;
                menu_index = i;
            }
            switch (entry.kind) {
                .surface => {
                    {
                        var tree = elements.open(ctx);
                        defer tree.close();
                        const surface_active = !terminal_on and !(beside_diff and view.file_shown);
                        try tree.lower(ctx, Tab.new(title, .{
                            .active = surface_active,
                            .underlined = surface_active and pixels,
                            .icon = icon,
                            .close_tag = "tab_close",
                            .join = if (i == 0) .flush_left else .curved,
                            .drag = .both,
                            .tab_stop = true,
                        }).with_id(id).tag("panel_tab"));
                    }
                    switch (Tab.action(ctx, id)) {
                        .none => {},
                        .close => action = .close,
                        .select => {
                            if (terminals) |tabs| tabs.selected = null;
                            if (beside_diff) {
                                view.file_shown = false;
                            } else if (opened != null or view.pull_tab != null) {
                                if (files) |state| state.close();
                                view.pull_tab = null;
                            }
                            ctx.refresh(@src());
                        },
                    }
                },
                .file => {
                    const name = opened.?;
                    const file_on = !beside_diff or view.file_shown;
                    {
                        var tree = elements.open(ctx);
                        defer tree.close();
                        const file_active = file_on and !terminal_on;
                        try tree.lower(ctx, Tab.new(std.fs.path.basenamePosix(name), .{
                            .active = file_active,
                            .underlined = file_active and pixels,
                            .icon = .file,
                            .file_icon = titan.command.FileIcon.from_path(name),
                            .pinned = entry.pinned,
                            .close_tag = "file_tab_close",
                            .join = if (i == 0) .flush_left else .curved,
                        }).with_id(id).tag("open_file_tab"));
                    }
                    switch (Tab.action(ctx, id)) {
                        .none => {},
                        .close => {
                            if (files) |state| state.close();
                            view.file_shown = false;
                            ctx.refresh(@src());
                        },
                        .select => if (!file_on or terminal_on) {
                            if (terminals) |tabs| tabs.selected = null;
                            view.file_shown = true;
                            ctx.refresh(@src());
                        },
                    }
                },
                .terminal => |tid| {
                    const number = @backingInt(tid);
                    var label_buf: [24]u8 = undefined;
                    const label = std.mem.print(
                        &label_buf,
                        "Terminal {d}",
                        .{number},
                    ) catch unreachable;
                    {
                        var tree = elements.open(ctx);
                        defer tree.close();
                        const term_active = terminals != null and terminals.?.selected == tid;
                        try tree.lower(ctx, Tab.new(label, .{
                            .active = term_active,
                            .underlined = term_active and pixels,
                            .pinned = entry.pinned,
                            .close_tag = "terminal_close",
                            .join = if (i == 0) .flush_left else .curved,
                        }).with_id(id).tag("terminal_tab"));
                    }
                    switch (Tab.action(ctx, id)) {
                        .none => {},
                        .select => {
                            if (terminals) |tabs| tabs.selected = tid;
                            action = .focus_terminal;
                        },
                        .close => action = .{ .close_terminal = tid },
                    }
                },
            }
        }
    }
    if (viewport) |*vp| vp.end(ctx);

    if (show_right) {
        var btn_box = try row.begin(ctx, div().at(@src()).h(.{ .fixed = sizes.tab_height })
            .items_center());
        if (try square(
            ctx,
            @src(),
            .chevron_right,
            sizes.strip_button,
            false,
            false,
            "panel_tabs_scroll_right",
        )) {
            scroll.offset = StripScroll.step_next(
                starts[0..tab_count],
                widths[0..tab_count],
                content_width,
                viewport_width,
                scroll.offset,
            );
            ctx.refresh(@src());
        }
        btn_box.end(ctx);
    }

    const controls_action = try strip_controls(
        view,
        ctx,
        sizes,
        maxed,
        true,
        null,
        "surf_plus",
        app,
        terminals,
    );
    if (controls_action != .none) action = controls_action;
    switch (menu_action) {
        .none => {},
        .pin => {
            const entries = view.panel_tab_order[0..tab_count];
            panel_tab_pin(entries, menu_index, !entries[menu_index].pinned);
            ctx.refresh(@src());
        },
        .move_start => {
            const entries = view.panel_tab_order[0..tab_count];
            const range = panel_tab_group(entries, menu_index);
            if (panel_tab_move(entries, menu_index, range.low)) ctx.refresh(@src());
        },
        .move_end => {
            const entries = view.panel_tab_order[0..tab_count];
            const range = panel_tab_group(entries, menu_index);
            if (panel_tab_move(entries, menu_index, range.high)) ctx.refresh(@src());
        },
        .close => {
            close_panel_tab_kind(
                view,
                view.panel_tab_order[menu_index].kind,
                app,
                files,
                terminals,
                &action,
            );
            ctx.refresh(@src());
        },
        .close_others => {
            var k = tab_count;
            while (k > 0) {
                k -= 1;
                if (k != menu_index) {
                    close_panel_tab_kind(
                        view,
                        view.panel_tab_order[k].kind,
                        app,
                        files,
                        terminals,
                        &action,
                    );
                }
            }
            ctx.refresh(@src());
        },
        .close_right => {
            var k = tab_count;
            while (k > menu_index + 1) {
                k -= 1;
                close_panel_tab_kind(
                    view,
                    view.panel_tab_order[k].kind,
                    app,
                    files,
                    terminals,
                    &action,
                );
            }
            ctx.refresh(@src());
        },
    }

    return action;
}
/// Right-side tab strip controls: spacer, `+` view launcher, and optional expand/restore button.
pub fn strip_controls(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    maxed: bool,
    show_expand: bool,
    leaf: ?u32,
    plus_tag: []const u8,
    app: ?*App,
    terminals: ?*TerminalTabs,
) Error!Action {
    try titan.spacer(ctx, @src(), .none);
    _ = try view_launcher(view, ctx, sizes, .right, leaf, plus_tag, app, terminals);
    if (!show_expand) return .none;
    if (maxed) {
        if (try titan.Button.wide(ctx, @src(), "Restore layout", .{
            .tag = "panel_restore",
            .variant = .subtle,
            .on = true,
        })) {
            return .restore;
        }
    } else if (try square(ctx, @src(), .expand, sizes.strip_button, false, false, "panel_max")) {
        return .maximize;
    }
    return .none;
}

/// Both strips open the same choices. Keep rows disabled until their views exist.
fn view_launcher(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    owner: Launcher,
    leaf: ?u32,
    tag: []const u8,
    app: ?*App,
    terminals: ?*TerminalTabs,
) Error!bool {
    assert(owner != .closed);
    // Center the launcher in the same content lane as the tab label. Its hit box
    // remains the button size; the strip, not the icon, provides the alignment.
    const center = owner == .center;
    const is_open = view.launcher == owner and view.launcher_leaf == leaf;
    const row = try elements.open(ctx).begin_and_close(ctx, div().id(tag)
        .h(if (center) .{ .fixed = sizes.tab_height } else .fit)
        .pt(if (center) .xs else .none).pb(if (center) .tab_gap else .none).items_center());
    defer row.end(ctx);
    if (try square(ctx, @src(), .plus, sizes.strip_button, is_open, false, tag)) {
        view.launcher = if (is_open) .closed else owner;
        view.launcher_leaf = if (is_open) null else leaf;
        view.launcher_button_id = if (is_open) .none else row.id;
        view.launcher_choice = null;
        ctx.refresh(@src());
    }
    return draw_launcher_menu(view, ctx, sizes, owner, leaf, row.id, app, terminals);
}

/// Draws the view launcher dropdown anchored to `anchor_id` when `owner` is open.
pub fn draw_launcher_menu(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    owner: Launcher,
    leaf: ?u32,
    anchor_id: titan.Id,
    app: ?*App,
    terminals: ?*TerminalTabs,
) Error!bool {
    const EntryAction = enum { diff, files, git, plan, pulls, terminal, btw };
    const items_max = @typeInfo(EntryAction).@"enum".field_names.len;
    comptime assert(items_max <= titan.Menu.ITEMS_MAX);
    var open = view.launcher == owner and view.launcher_leaf == leaf;
    if (open) view.launcher_button_id = anchor_id;
    var items: [items_max]titan.Menu.Item = undefined;
    var actions: [items_max]EntryAction = undefined;
    var count: usize = 0;
    if (open) {
        items[count] = .{
            .label = "Diff",
            .shortcut = "D",
            .tag = "view_diff",
            .icon = .file_diff,
        };
        actions[count] = .diff;
        count += 1;
        items[count] = .{
            .label = "Files",
            .shortcut = "F",
            .tag = "view_files",
            .icon = .folder,
        };
        actions[count] = .files;
        count += 1;
        items[count] = .{
            .label = "Git",
            .shortcut = "G",
            .tag = "view_git",
            .icon = .git_branch,
        };
        actions[count] = .git;
        count += 1;
        items[count] = .{
            .label = "Plan",
            .shortcut = "P",
            .tag = "view_plan",
            .icon = .list_todo,
        };
        actions[count] = .plan;
        count += 1;
        if (if (app) |current| current.pulls.project else false) {
            items[count] = .{
                .label = "Pull requests",
                .shortcut = "L",
                .tag = "view_pulls",
                .icon = .git_pull_request,
            };
            actions[count] = .pulls;
            count += 1;
        }
        if (terminals) |tabs| {
            if (ctx.metrics.unit == .pixel and tabs.available) {
                const full = tabs.full();
                items[count] = .{
                    .label = if (full) "Terminal (3 of 3 open)" else "Terminal",
                    .shortcut = "T",
                    .tag = "view_terminal",
                    .icon = .terminal,
                    .disabled = full,
                };
                actions[count] = .terminal;
                count += 1;
            }
        }
        const can_btw = if (app) |current| current.current() != null else false;
        items[count] = .{
            .label = "/btw",
            .icon = .message_square,
            .disabled = !can_btw,
        };
        actions[count] = .btw;
        count += 1;
    }
    const menu_key: u64 = if (leaf) |leaf_id|
        0x100 + @as(u64, leaf_id)
    else
        @backingInt(owner);
    const result = try titan.Menu.new()
        .tag("view_menu")
        .key(.{ .number = menu_key })
        .side(.below)
        .align_to(if (owner == .center) .start else .end)
        .width(sizes.launcher_width)
        .show(ctx, @src(), anchor_id, &open, items[0..count]);
    if (!open and view.launcher == owner and view.launcher_leaf == leaf) {
        view.launcher = .closed;
        view.launcher_leaf = null;
        view.launcher_button_id = .none;
        view.launcher_choice = null;
    }
    var picked_diff_or_files = false;
    if (result.picked) |picked| {
        switch (actions[picked]) {
            .diff => {
                if (terminals) |tabs| tabs.selected = null;
                launch(view, ctx, owner, leaf, .diff);
                picked_diff_or_files = true;
            },
            .files => {
                if (terminals) |tabs| tabs.selected = null;
                launch(view, ctx, owner, leaf, .files);
                picked_diff_or_files = true;
            },
            .plan => {
                if (terminals) |tabs| tabs.selected = null;
                launch(view, ctx, owner, leaf, .plan);
            },
            .git => {
                if (terminals) |tabs| tabs.selected = null;
                launch(view, ctx, owner, leaf, .git);
            },
            .pulls => {
                if (terminals) |tabs| tabs.selected = null;
                launch(view, ctx, owner, leaf, .pulls);
            },
            .terminal => launch(view, ctx, owner, leaf, .terminal),
            .btw => if (app) |current| {
                current.ask(.{ .btw = .side });
                current.focus = .composer;
                view.launcher = .closed;
                view.launcher_leaf = null;
                view.launcher_button_id = .none;
                ctx.refresh(@src());
            },
        }
    }
    return picked_diff_or_files;
}

/// Closes the launcher and asks for `choice` in `owner`'s place.
fn launch(
    view: *DiffView,
    ctx: *Context,
    owner: Launcher,
    leaf: ?u32,
    choice: LauncherChoice,
) void {
    view.launcher_request = .{ .choice = choice, .owner = owner, .leaf = leaf };
    view.launcher = .closed;
    view.launcher_leaf = null;
    view.launcher_button_id = .none;
    ctx.refresh(@src());
}

/// Source-specific empty state message (`app_panel.odin:236-246`).
pub fn empty_state_text(view: *const DiffView, buffer: *[192]u8) []const u8 {
    if (view.error_len > 0) return view.error_text();
    if (view.pick.recorded() or view.source == .recorded) return "No recorded patches.";
    if (view.pick == .uncommitted) return "No uncommitted changes";
    if (view.subagent.active and view.subagent.removed) return "Subagent worktree was removed";
    const base_name = if (view.subagent.active and view.subagent.base().len > 0)
        view.subagent.base()
    else
        view.base();
    return std.mem.print(buffer, "No changes vs {s}", .{base_name}) catch "No changes vs HEAD";
}

/// Layout widths of the toolbar's non-shrinking clusters, measured from Levi's own boxes.
const ToolbarMeasure = struct {
    content_key: u64 = 0,
    measured: bool = false,
    right_id: titan.Id = .none,
    views_id: titan.Id = .none,
    branches_id: titan.Id = .none,
    head_id: titan.Id = .none,
    right_width: f32 = 0,
    views_width: f32 = 0,
    branches_fixed: f32 = 0,
};

/// How the toolbar fits its pane: one row or two compact rows, the source Picker's outer max
/// width (0 = unlimited), and the head branch box width.
const ToolbarFit = struct {
    compact: bool,
    source_max: f32,
    head_width: f32,
};

/// Fits the toolbar to `pane_width` using Levi's measured cluster widths: the head branch and
/// source label ellipsize first down to their minimums, then the view toggles move to a second
/// compact row so the right cluster (counts, stale, refresh, expand/collapse) never clips.
/// reference: src/gui/app_panel.odin:279-445 (toolbar_rows, toolbar_items, toolbar_views)
fn toolbar_fit(
    view: *const DiffView,
    ctx: *const Context,
    sizes: Sizes,
    pane_width: f32,
    source: []const u8,
    measure: *const ToolbarMeasure,
) ToolbarFit {
    const m = &ctx.metrics;
    const has_branches = view.head_len > 0 and !view.subagent.active;
    const head_full: f32 = if (has_branches) blk: {
        const label = ctx.label_size(.{ .role = .small, .style = .caption }, view.head());
        break :blk @min(m.text_width(label.width) + m.gap(.label_overhang), sizes.head_max);
    } else 0;
    if (!measure.measured) {
        return .{ .compact = false, .source_max = 0, .head_width = head_full };
    }
    const gap = m.gap(if (m.unit == .pixel) .sm else .xs);
    const inner = @max(pane_width - 2 * m.gap(.toolbar_pad), 0);
    const body: titan.metrics.LabelType = .{ .role = .ui, .style = .body };
    const source_chrome = Picker.chrome_width(ctx);
    const source_text = m.text_width(ctx.label_size(body, source).width);
    const source_full = source_chrome + source_text;
    const source_min = source_chrome + @min(source_text, sizes.source_min);
    const head_min: f32 = if (has_branches) @min(head_full, sizes.head_min) else 0;
    const row1_gaps: f32 = if (has_branches) 3 * gap else 2 * gap;
    const row1_fixed = measure.right_width + measure.branches_fixed + row1_gaps;
    const one_row_fixed = row1_fixed + gap + measure.views_width;
    const compact = one_row_fixed + source_min + head_min > inner;
    const avail = @max(inner - (if (compact) row1_fixed else one_row_fixed), 0);
    if (avail >= source_full + head_full) {
        return .{ .compact = compact, .source_max = 0, .head_width = head_full };
    }
    var deficit = (source_full + head_full) - avail;
    var head_w = head_full;
    var source_w = source_full;
    const head_cut = @min(deficit, @max(head_w - head_min, 0));
    head_w -= head_cut;
    deficit -= head_cut;
    const source_cut = @min(deficit, @max(source_w - source_min, 0));
    source_w -= source_cut;
    deficit -= source_cut;
    if (deficit > 0) {
        const head_extra = @min(deficit, head_w);
        head_w -= head_extra;
        deficit -= head_extra;
        const source_extra = @min(deficit, @max(source_w - source_chrome, 0));
        source_w -= source_extra;
    }
    return .{
        .compact = compact,
        .source_max = if (source_w < source_full) source_w else 0,
        .head_width = head_w,
    };
}

/// Harvests the toolbar cluster widths from Levi's previous layout pass when the content matches.
fn sync_toolbar_measure(
    ctx: *const Context,
    measure: *ToolbarMeasure,
    content_key: u64,
    has_branches: bool,
) void {
    if (measure.content_key != content_key) {
        measure.* = .{ .content_key = content_key };
        return;
    }
    if (measure.measured) return;
    const right_box = ctx.box_of(measure.right_id) orelse return;
    const views_box = ctx.box_of(measure.views_id) orelse return;
    var branches_fixed: f32 = 0;
    if (has_branches) {
        const branches_box = ctx.box_of(measure.branches_id) orelse return;
        const head_box = ctx.box_of(measure.head_id) orelse return;
        branches_fixed = @max(branches_box.width - head_box.width, 0);
    }
    measure.right_width = right_box.width;
    measure.views_width = views_box.width;
    measure.branches_fixed = branches_fixed;
    measure.measured = true;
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
    const before = controls(view);
    const before_search = view.find.shown;
    const totals = view.totals();
    const viewed = view.viewed_counts();
    const has_branches = view.head_len > 0 and !view.subagent.active;
    const narrow = pane_width <= sizes.narrow;
    const toolbar_id = try ctx.make_id(@src(), .none);
    const measure = try ctx.state(ToolbarMeasure, toolbar_id, 0, .{});
    const viewed_mix: u64 = (@as(u64, viewed.viewed) *% 0x9e3779b97f4a7c15) ^
        (@as(u64, viewed.total) *% 0xbf58476d1ce4e5b9);
    const search_mix: u64 = if (view.find.shown) 0x517cc1b727220a95 else 0;
    const content_key = view_key.hash(.{ .toolbar_measure = .{
        .unit = @backingInt(ctx.metrics.unit),
        .line = ctx.metrics.line,
        .density = ctx.metrics.density,
        .has_files = view.count > 0,
        .added = totals.add,
        .deleted = totals.del,
        .tests_present = view.tests_count > 0,
        .has_branches = has_branches,
        .base = if (has_branches) view.base() else "",
        .narrow = has_branches and narrow,
    } }) ^ viewed_mix;
    sync_toolbar_measure(ctx, measure, content_key, has_branches);
    if (!measure.measured) ctx.redo_frame(@src());

    var label_buffer: [SOURCE_LABEL_BYTES_MAX]u8 = undefined;
    const source = source_label(&label_buffer, view);
    const fit = toolbar_fit(view, ctx, sizes, pane_width, source, measure);
    const compact = fit.compact;
    const key = view_key.hash(.{ .toolbar = .{
        .source = source,
        .source_max = fit.source_max,
        .width = width,
        .pane_width = pane_width,
        .head_width = fit.head_width,
        .narrow = narrow,
        .head = view.head(),
        .base = view.base(),
        .has_files = view.count > 0,
        .added = totals.add,
        .deleted = totals.del,
        .controls = before,
        .tests_present = view.tests_count > 0,
        .compact = compact,
        .measured = measure.measured,
        .loading = view.loading,
        .spin_ms = if (view.loading) ctx.now_ms else 0,
    } }) ^ viewed_mix ^ search_mix;
    var pass: ToolbarPass = .{
        .view = view,
        .sizes = sizes,
        .pane_width = pane_width,
        .head_width = fit.head_width,
        .source = source,
        .source_max = fit.source_max,
        .totals = totals,
        .viewed = viewed,
        .part = .all,
    };
    const cells = ctx.metrics.unit == .cell;
    const row_gap: titan.metrics.Space = if (cells) .xs else .sm;
    const bottom_line: titan.element.Sides = .{ .left = false, .right = false, .top = false };
    if (compact) {
        const column = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("diff_toolbar_compact").flex_col().w(.grow));
        defer column.end(ctx);
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const first = try elements.open(ctx).begin_and_close(ctx, toolbar_row(sizes).at(@src())
            .tag("diff_toolbar").gap(row_gap)
            .border(.thin).border_rgba(if (!cells) tokens.border_soft else null)
            .border_sides(bottom_line).overlay_border());
        pass.part = .items;
        try mount_toolbar(ctx, &pass, measure);
        first.end(ctx);
        // The second row has no border (app_panel.odin:330-342).
        const second = try elements.open(ctx).begin_and_close(ctx, toolbar_row(sizes)
            .at(@src()).tag("diff_toolbar_row2").gap(row_gap));
        pass.part = .views;
        try mount_toolbar(ctx, &pass, measure);
        second.end(ctx);
        try tool_tips(view, ctx);
        return !std.meta.eql(before, controls(view));
    }
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const row = try elements.open(ctx).begin_and_close(ctx, toolbar_row(sizes).at(@src())
        .tag("diff_toolbar").gap(row_gap)
        .border(.thin).border_rgba(if (!cells) tokens.border_soft else null)
        .border_sides(bottom_line).overlay_border());
    if (try titan.view.begin(ctx, @src(), key)) {
        defer titan.view.end(ctx);
        try mount_toolbar(ctx, &pass, measure);
    } else {
        row.end(ctx);
        try tool_tips(view, ctx);
        return false;
    }
    row.end(ctx);
    try tool_tips(view, ctx);
    return !std.meta.eql(before, controls(view)) or before_search != view.find.shown;
}

/// The states the toolbar's toggles change.
fn controls(view: *const DiffView) [6]bool {
    return .{ view.split, view.wrap, view.whitespace, view.hide_tests, view.tree, view.any_open() };
}

/// What the toolbar's tree reads: the view and what `draw_toolbar` measured. It lives for
/// one `mount`, so its listeners reach the view through it.
const ToolbarPass = struct {
    view: *DiffView,
    sizes: Sizes,
    pane_width: f32,
    head_width: f32,
    source: []const u8,
    source_max: f32,
    totals: DiffView.Totals,
    viewed: DiffView.ViewedCounts = .{},
    /// A compact toolbar puts the items and the views on two rows.
    part: enum { items, views, all },
    head_buffer: [BRANCH_BYTES_MAX + Picker.ELLIPSIS.len]u8 = undefined,
    viewed_buffer: [VIEWED_LABEL_BYTES_MAX]u8 = undefined,
};
const ToolbarCx = elements.Cx(ToolbarPass);
fn mount_toolbar(ctx: *Context, pass: *ToolbarPass, measure: *ToolbarMeasure) Error!void {
    const view = pass.view;
    if (pass.part != .views) view.wants_refresh = false;
    try elements.mount(ctx, ToolbarPass, pass, render_toolbar);
    const ids = &view.tool_ids;
    if (pass.part != .views) {
        view.source_button = ctx.find_tag("source") orelse .none;
        view.base_button = ctx.find_tag("base") orelse view.base_button;
        ids.set(.source, view.source_button);
        ids.set(.counts, ctx.find_tag("diff_counts") orelse .none);
        ids.set(.search, ctx.find_tag("diff_search") orelse .none);
        ids.set(.refresh, ctx.find_tag("refresh") orelse .none);
        ids.set(.all, ctx.find_tag("all") orelse .none);
        measure.right_id = ctx.find_tag("diff_toolbar_right") orelse .none;
        measure.branches_id = ctx.find_tag("diff_toolbar_branches") orelse .none;
        measure.head_id = ctx.find_tag("head") orelse .none;
    }
    if (pass.part != .items) {
        ids.set(.stacked, ctx.find_tag("stacked") orelse .none);
        ids.set(.split, ctx.find_tag("split") orelse .none);
        ids.set(.wrap, ctx.find_tag("wrap") orelse .none);
        ids.set(.ws, ctx.find_tag("ws") orelse .none);
        const tests = if (view.tests_count > 0) ctx.find_tag("tests") orelse .none else .none;
        ids.set(.tests, tests);
        ids.set(.tree, ctx.find_tag("tree") orelse .none);
        measure.views_id = ctx.find_tag("diff_toolbar_views") orelse .none;
    }
}

/// The source picker, the branches, the counts, refresh and expand all, then the views.
fn render_toolbar(pass: *ToolbarPass, window: *elements.Window, cx: *ToolbarCx) Element {
    const view = pass.view;
    const sizes = pass.sizes;
    const m = window.metrics_of();
    const gap: titan.metrics.Space = if (m.unit == .pixel) .sm else .xs;
    var row = div().flex_row().w(.{ .percent = 1.0 }).h(.grow).gap(gap);
    if (sizes.toolbar > 1) row = row.items_center();
    if (pass.part == .views) return row.child(toolbar_views(pass, window, cx));
    var source_picker = Picker.new("source").tag("source").label(pass.source).no_tab_stop()
        .h(.{ .fixed = sizes.label_button }).on_click(cx.listener(toggle_source_menu));
    if (pass.source_max > 0) source_picker = source_picker.max_w(pass.source_max);
    row = row.child(source_picker);
    if (view.head_len > 0 and !view.subagent.active) {
        row = row.child(toolbar_branches(pass, window, cx, gap));
    }
    row = row.child(div().flex_1());
    var right = div().tag("diff_toolbar_right").flex_row().gap(gap).items_center();
    if (view.count > 0) {
        if (pass.viewed.total > 0 and pass.viewed.viewed > 0) {
            const viewed_lbl = std.mem.print(
                &pass.viewed_buffer,
                "{d} / {d} viewed",
                .{ pass.viewed.viewed, pass.viewed.total },
            ) catch "";
            const viewed_color: ColorToken = if (pass.viewed.viewed == pass.viewed.total)
                .success
            else
                .muted;
            right = right.child(div().tag("diff_viewed_progress").flex_row().items_center()
                .child(elements.text(viewed_lbl).text_role(.small).text_color(viewed_color)
                .whitespace_nowrap()))
                .child(Gap.w(m.gap(.xs)));
        }
        const stat = DiffStat.new(pass.totals.add, pass.totals.del, m.gap(.sm));
        right = right.child(div().tag("diff_counts").flex_row().items_center().child(stat))
            .child(Gap.w(m.gap(.xs)));
    }
    var tip: [64]u8 = undefined;
    const search_btn = IconButton.fixed("diff_search", .search, sizes.tool_button)
        .tag("diff_search")
        .accessible_label(tool_tip(view, .search, &tip))
        .no_tab_stop()
        .selected(view.find.shown)
        .on_click(cx.listener(toggle_search));
    right = right.child(search_btn);
    const refresh = IconButton.fixed("refresh", .refresh, sizes.tool_button)
        .accessible_label(tool_tip(view, .refresh, &tip)).loading(view.loading);
    right = right.child(refresh.tag("refresh").no_tab_stop().on_click(cx.listener(refresh_now)));
    if (view.count > 0) {
        const icon: Icon = if (view.any_open()) .collapse_all else .expand_all;
        right = right.child(IconButton.fixed("all", icon, sizes.tool_button).tag("all")
            .accessible_label(tool_tip(view, .all, &tip)).no_tab_stop()
            .on_click(cx.listener(toggle_all)));
    }
    row = row.child(right);
    if (pass.part == .items) return row;
    return row.child(toolbar_views(pass, window, cx));
}

/// The head (ellipsized in its box, src/gui/app_panel.odin:361-362), "vs" or an arrow, and
/// the base picker.
fn toolbar_branches(
    pass: *ToolbarPass,
    window: *elements.Window,
    cx: *ToolbarCx,
    gap: titan.metrics.Space,
) Element {
    const view = pass.view;
    const ctx = window.context();
    const caption: titan.metrics.LabelType = .{ .role = .small, .style = .caption };
    const room = @max(pass.head_width - ctx.metrics.gap(.label_overhang), 0);
    const head = Picker.clip_head_utf8(ctx, caption, view.head(), room, &pass.head_buffer);
    const head_text = if (head.len > Picker.ELLIPSIS.len)
        elements.text(head).text_role(.small).type_style(.caption).text_color(.muted)
            .whitespace_nowrap()
    else
        Element.none;
    var head_box = div().tag("head").w(.{ .fixed = pass.head_width }).overflow_x_hidden()
        .child(head_text);
    if (head.ptr != view.head().ptr) head_box = head_box.tooltip(view.head());
    const join = if (pass.pane_width <= pass.sizes.narrow)
        elements.text("vs").text_role(.small).text_color(.faint).whitespace_nowrap()
    else
        titan.components.Icon.new(.arrow_right).text_role(.small).text_color(.faint)
            .icon_size(.small);
    return div().tag("diff_toolbar_branches").flex_row().gap(gap).items_center()
        .child(head_box)
        .child(join)
        .child(Picker.new("base").tag("base").label(view.base()).text_role(.small)
        .no_tab_stop().h(.{ .fixed = pass.sizes.label_button })
        .on_click(cx.listener(toggle_base_menu)));
}

fn toggle_source_menu(pass: *ToolbarPass, cx: *ToolbarCx) void {
    pass.view.source_menu = !pass.view.source_menu;
    pass.view.base_menu = false;
    cx.window.context().refresh(@src());
}

fn toggle_base_menu(pass: *ToolbarPass, cx: *ToolbarCx) void {
    pass.view.base_menu = !pass.view.base_menu;
    pass.view.source_menu = false;
    cx.window.context().refresh(@src());
}

fn toggle_search(pass: *ToolbarPass, cx: *ToolbarCx) void {
    const view = pass.view;
    view.find.shown = !view.find.shown;
    if (view.find.shown) {
        view.find.focus = true;
    } else if (view.find.field != .none and cx.window.context().focus == view.find.field) {
        cx.window.context().focus = .none;
        view.find.field = .none;
    }
    cx.window.context().refresh(@src());
}
fn refresh_now(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.wants_refresh = true;
}

fn toggle_all(pass: *ToolbarPass, _: *ToolbarCx) void {
    const view = pass.view;
    const open = view.any_open();
    view.default_open = !open;
    view.default_open_latched = true;
    view.default_open_locked = true;
    for (view.files[0..view.count], 0..) |file, i| {
        if (file.omitted or (view.hide_tests and file.is_test)) continue;
        view.set_file_open(@intCast(i), !open);
    }
    if (open) view.bar_file = null;
    view.body.clear_selection();
}

fn toolbar_views(pass: *ToolbarPass, window: *elements.Window, cx: *ToolbarCx) Element {
    const view = pass.view;
    const sizes = pass.sizes;
    const gap: titan.metrics.Space = if (window.metrics_of().unit == .pixel) .sm else .xs;
    var tip: [64]u8 = undefined;
    // Whitespace is a Git flag of the Branch source: recorded patches are what they are.
    const branch = view.pick == .changes;
    const pixels = window.metrics_of().unit == .pixel;
    const tokens = titan.themes.tokens_of(&window.context().options.theme);
    var views_group = div().tag("views").flex_row().p(.xs).gap(.xs).bg(.background).rounded(.card)
        .items_center();
    if (pixels) {
        views_group = views_group.fill_override(tokens.surface_2)
            .border(.thin).border_color(.border_variant).border_override(tokens.border_soft)
            .overlay_border();
    }
    var row = div().tag("diff_toolbar_views").flex_row().gap(gap).items_center()
        .child(
            views_group
                .child(
                    IconButton.fixed("stacked", .stacked, sizes.segment)
                        .tag("stacked")
                        .accessible_label(tool_tip(view, .stacked, &tip))
                        .no_tab_stop()
                        .selected(!view.split)
                        .on_click(cx.listener(pick_stacked)),
                )
                .child(
                IconButton.fixed("split", .split, sizes.segment)
                    .tag("split")
                    .accessible_label(tool_tip(view, .split, &tip))
                    .no_tab_stop()
                    .selected(view.split)
                    .on_click(cx.listener(pick_split)),
            ),
        )
        .child(
            IconButton.fixed("wrap", .wrap, sizes.tool_button)
                .tag("wrap")
                .accessible_label(tool_tip(view, .wrap, &tip))
                .no_tab_stop()
                .selected(view.wrap)
                .on_click(cx.listener(toggle_wrap)),
        )
        .child(
        IconButton.fixed("ws", .whitespace, sizes.tool_button)
            .tag("ws")
            .accessible_label(tool_tip(view, .ws, &tip))
            .no_tab_stop()
            .selected(!view.whitespace and branch)
            .disabled(!branch)
            .on_click(cx.listener(toggle_ws)),
    );
    if (view.tests_count > 0) {
        row = row.child(
            IconButton.fixed("tests", .flask_conical_off, sizes.tool_button)
                .tag("tests")
                .accessible_label(if (view.hide_tests) "Show test files" else "Hide test files")
                .no_tab_stop()
                .selected(view.hide_tests)
                .on_click(cx.listener(toggle_tests)),
        );
    }
    return row.child(
        IconButton.fixed("tree", .tree, sizes.tool_button)
            .tag("tree")
            .accessible_label(tool_tip(view, .tree, &tip))
            .no_tab_stop()
            .selected(view.tree)
            .on_click(cx.listener(toggle_tree)),
    );
}

fn pick_stacked(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.split = false;
}

fn pick_split(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.split = true;
}

fn toggle_wrap(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.wrap = !pass.view.wrap;
}

fn toggle_ws(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.whitespace = !pass.view.whitespace;
}

fn toggle_tests(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.hide_tests = !pass.view.hide_tests;
}

fn toggle_tree(pass: *ToolbarPass, _: *ToolbarCx) void {
    pass.view.tree = !pass.view.tree;
}

/// Subagent source context row: read-only subagent Git or shared worktree notice, tail-clipped
/// worktree path, and `merge-base(base, HEAD)` comparison label.
/// reference: src/gui/app_panel.odin:485-550 (subagent_source_context, subagent_source_detail)
fn draw_subagent_source_context(
    view: *const DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
) Error!void {
    const git_source = !view.pick.recorded();
    const label = if (!git_source)
        "Transcript patches"
    else if (view.subagent.shared)
        "Shared worktree changes"
    else
        "Read-only subagent Git";
    const help = if (!git_source)
        "Exact recorded edit/write patches only, not all worktree changes. " ++
            "Repeated edits count again. Shell commands and missing patches are not included."
    else if (view.subagent.shared)
        "Changes in the shared worktree, including edits by other agents. " ++
            "These are not changes attributed to this subagent."
    else
        label;
    // The details share the row evenly and clip inside their share (app_panel.odin:489-492:
    // grow boxes with no minimum, 6 px side padding, 8 px gaps).
    const wt = if (git_source) view.subagent.worktree() else "";
    const base_ref = if (git_source) view.subagent.base() else "";
    const details: f32 = 1 + @as(f32, @floatFromInt(@intFromBool(wt.len > 0))) +
        @as(f32, @floatFromInt(@intFromBool(base_ref.len > 0)));
    const free = pane_width - 2 * ctx.metrics.gap(.toolbar_pad) -
        (details - 1) * ctx.metrics.gap(.md);
    const share = @max(free / details, 0);
    var clip_buf: [300]u8 = undefined;
    var cmp_buf: [BRANCH_BYTES_MAX + 24]u8 = undefined;
    const cmp = std.mem.print(&cmp_buf, "merge-base({s}, HEAD)", .{base_ref}) catch base_ref;
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, toolbar_row(sizes).at(@src()).tag("subagent_source_context").gap(.md)
        .border(.thin).border_sides(.{ .left = false, .right = false, .top = false })
        .child(subagent_source_detail("subagent_source_help", label, help, share))
        .child(if (wt.len > 0) subagent_source_detail(
            "subagent_path",
            clip_tail_utf8(ctx, wt, share, &clip_buf),
            wt,
            share,
        ) else .none)
        .child(if (base_ref.len > 0)
        subagent_source_detail("subagent_comparison", cmp, cmp, share)
    else
        .none));
}

/// A row of the toolbar's height: side insets, items on its center line, clipped at its edge.
fn toolbar_row(sizes: Sizes) Element {
    var row = div().w(.grow).h(.{ .fixed = sizes.toolbar }).px(.toolbar_pad).gap(.sm)
        .overflow_x_hidden();
    if (sizes.toolbar > 1) row = row.items_center();
    return row;
}
/// Tail-clips `text` at a UTF-8 boundary with binary search so `"…tail"` fits in `budget`.
/// reference: src/gui/app_panel.odin:531-544 (subagent_source_detail.draw)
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

/// One detail of the subagent source row: `shown` clipped in a box `width` wide, `tip` below it.
fn subagent_source_detail(tag: []const u8, shown: []const u8, tip: []const u8, width: f32) Element {
    return div().tag(tag).w(.{ .fixed = width }).overflow_x_hidden()
        .tooltip(if (tip.len > 0) tip else shown)
        .child(elements.text(shown).text_role(.small).text_color(.muted).whitespace_nowrap());
}

/// `head → base`: the head branch (dim, cut at `head_max`), an arrow ("vs" in a narrow pane)
/// and the base branch's picker.
const JumpTarget = struct {
    file: u32,
    row: ?u32 = null,
};

const SplitPair = struct {
    left: u32,
    right: u32,

    const NONE: u32 = std.math.maxInt(u32);
};

const SectionLayout = struct {
    pairs: []SplitPair = &.{},
    pairs_built: bool = false,
    cum: []u32 = &.{},
    cum_cols: u32 = 0,
    cum_full: u32 = 0,
    cum_split: bool = false,

    fn deinit(self: *SectionLayout, gpa: std.mem.Allocator) void {
        if (self.pairs.len > 0) gpa.free(self.pairs);
        if (self.cum.len > 0) gpa.free(self.cum);
        self.* = .{};
    }
};

const SectionMetrics = struct {
    unit_count: u32,
    visual_total: u32,
    pairs: []const SplitPair,
    cum: []const u32,
};

const ScrollAnchor = struct {
    file: u32,
    row: ?u32,
    at_end: bool,
};

const LayoutKey = struct {
    width: u32 = 0,
    wrap: bool = true,
    split: bool = false,
    pitch_bits: u32 = 0,
    valid: bool = false,
};

fn row_visual_lines(store: *const patch.Store, row_id: u32, cols: u32) u32 {
    if (store.row(row_id).kind == .gap) return 1;
    return body_file.visual_lines(store.text(row_id), cols);
}

fn ensure_pairs(view: *DiffView, file_index: u32) []const SplitPair {
    const entry = &view.layout_cache.items[file_index];
    if (entry.pairs_built) return entry.pairs;
    const section = view.rows.section(file_index);
    var pair_count: usize = 0;
    var k: u32 = 0;
    while (k < section.count) {
        const kind = view.rows.row(section.first + k).kind;
        if (kind != .removed and kind != .added) {
            pair_count += 1;
            k += 1;
            continue;
        }
        var dels: u32 = 0;
        var adds: u32 = 0;
        while (k < section.count) {
            const rk = view.rows.row(section.first + k).kind;
            if (rk == .removed) {
                dels += 1;
            } else if (rk == .added) {
                adds += 1;
            } else break;
            k += 1;
        }
        pair_count += @max(dels, adds);
    }
    var pairs: []SplitPair = &.{};
    if (pair_count > 0) {
        pairs = view.gpa.alloc(SplitPair, pair_count) catch return &.{};
    }
    var out_i: usize = 0;
    k = 0;
    while (k < section.count) {
        const row_id = section.first + k;
        const kind = view.rows.row(row_id).kind;
        if (kind != .removed and kind != .added) {
            pairs[out_i] = .{ .left = row_id, .right = row_id };
            out_i += 1;
            k += 1;
            continue;
        }
        const block_start = k;
        var dels: u32 = 0;
        var adds: u32 = 0;
        while (k < section.count) {
            const rk = view.rows.row(section.first + k).kind;
            if (rk == .removed) {
                dels += 1;
            } else if (rk == .added) {
                adds += 1;
            } else break;
            k += 1;
        }
        const block_end = k;
        var di: u32 = block_start;
        var ai: u32 = block_start;
        for (0..@max(dels, adds)) |_| {
            while (di < block_end and
                view.rows.row(section.first + di).kind != .removed) : (di += 1)
            {}
            while (ai < block_end and
                view.rows.row(section.first + ai).kind != .added) : (ai += 1)
            {}
            const left = if (di < block_end) blk: {
                const r = section.first + di;
                di += 1;
                break :blk r;
            } else SplitPair.NONE;
            const right = if (ai < block_end) blk: {
                const r = section.first + ai;
                ai += 1;
                break :blk r;
            } else SplitPair.NONE;
            pairs[out_i] = .{ .left = left, .right = right };
            out_i += 1;
        }
    }
    assert(out_i == pair_count);
    entry.pairs = pairs;
    entry.pairs_built = true;
    return entry.pairs;
}

fn section_layout(
    view: *DiffView,
    file_index: u32,
    g: body_file.Geometry,
    list_width: f32,
    left_w: f32,
    pixel: bool,
) SectionMetrics {
    const section = view.rows.section(file_index);
    const pairs: []const SplitPair = if (view.split) ensure_pairs(view, file_index) else &.{};
    const unit_count: u32 = if (view.split) @intCast(pairs.len) else section.count;
    if (!view.wrap or unit_count == 0) {
        return .{
            .unit_count = unit_count,
            .visual_total = unit_count,
            .pairs = pairs,
            .cum = &.{},
        };
    }
    const cols = body_file.code_columns(g, left_w, section.digits, pixel);
    const full_cols = body_file.code_columns(g, list_width, section.digits, pixel);
    const entry = &view.layout_cache.items[file_index];
    if (entry.cum.len != unit_count + 1 or entry.cum_cols != cols or
        entry.cum_full != full_cols or entry.cum_split != view.split)
    {
        if (entry.cum.len != unit_count + 1) {
            if (entry.cum.len > 0) view.gpa.free(entry.cum);
            entry.cum = view.gpa.alloc(u32, unit_count + 1) catch {
                entry.cum = &.{};
                return .{
                    .unit_count = unit_count,
                    .visual_total = unit_count,
                    .pairs = pairs,
                    .cum = &.{},
                };
            };
        }
        entry.cum[0] = 0;
        for (0..unit_count) |u| {
            const h: u32 = if (!view.split)
                row_visual_lines(&view.rows, section.first + @as(u32, @intCast(u)), full_cols)
            else blk: {
                const p = pairs[u];
                if (p.left != SplitPair.NONE and p.left == p.right) {
                    const rk = view.rows.row(p.left).kind;
                    if (rk == .gap or rk == .note) {
                        break :blk row_visual_lines(&view.rows, p.left, full_cols);
                    }
                }
                const lh: u32 = if (p.left != SplitPair.NONE)
                    row_visual_lines(&view.rows, p.left, cols)
                else
                    1;
                const rh: u32 = if (p.right != SplitPair.NONE)
                    row_visual_lines(&view.rows, p.right, cols)
                else
                    1;
                break :blk @max(lh, rh);
            };
            entry.cum[u + 1] = entry.cum[u] + h;
        }
        entry.cum_cols = cols;
        entry.cum_full = full_cols;
        entry.cum_split = view.split;
    }
    return .{
        .unit_count = unit_count,
        .visual_total = entry.cum[unit_count],
        .pairs = pairs,
        .cum = entry.cum,
    };
}

fn find_unit_at_visual(cum: []const u32, target: u32) u32 {
    assert(cum.len >= 2);
    var lo: usize = 0;
    var hi: usize = cum.len - 2;
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        if (cum[mid] <= target) {
            lo = mid;
        } else {
            hi = mid - 1;
        }
    }
    return @intCast(lo);
}

fn flat_jump_target(view: *const DiffView, flat: u32) ?JumpTarget {
    var rem = flat;
    for (view.files[0..view.count], 0..) |file, i| {
        if (view.hide_tests and file.is_test) continue;
        const index: u32 = @intCast(i);
        if (rem == 0) return .{ .file = index, .row = null };
        rem -= 1;
        if (!file.open) continue;
        const section = view.rows.section(index);
        if (rem < section.count) return .{ .file = index, .row = section.first + rem };
        rem -= section.count;
    }
    return null;
}

fn flat_index_of(view: *const DiffView, file: u32, row: ?u32) u32 {
    var first: u32 = 0;
    for (view.files[0..file], 0..) |other, i| {
        if (view.hide_tests and other.is_test) continue;
        first += 1;
        if (other.open) first += view.rows.section(@intCast(i)).count;
    }
    if (row) |index| return first + 1 + index - view.rows.section(file).first;
    return first;
}

fn visual_offset_of(
    view: *DiffView,
    target: JumpTarget,
    g: body_file.Geometry,
    list_width: f32,
    left_w: f32,
    pixel: bool,
) u32 {
    var offset: u32 = 0;
    for (view.files[0..target.file], 0..) |other, i| {
        if (view.hide_tests and other.is_test) continue;
        offset += 1;
        if (other.open) {
            const m = section_layout(view, @intCast(i), g, list_width, left_w, pixel);
            offset += m.visual_total;
        }
    }
    const row = target.row orelse return offset;
    if (!view.files[target.file].open) return offset;
    offset += 1;
    const m = section_layout(view, target.file, g, list_width, left_w, pixel);
    if (!view.split) {
        const section = view.rows.section(target.file);
        if (row >= section.first and row < section.first + section.count) {
            const local = row - section.first;
            return offset + if (view.wrap and local < m.cum.len) m.cum[local] else local;
        }
        return offset;
    }
    for (m.pairs, 0..) |p, u| {
        if (p.left == row or p.right == row) {
            return offset + if (view.wrap and u < m.cum.len) m.cum[u] else @as(u32, @intCast(u));
        }
    }
    return offset;
}

/// The rows of the list for a scroll by pixels: a header for each file, then its lines.
const VisualRows = struct {
    view: *DiffView,
    g: body_file.Geometry,
    list_width: f32,
    left_w: f32,
    header: f32,
    pixel: bool,

    fn height_of(context: *const anyopaque, _: *const Context, row: u32) f32 {
        const rows: *const VisualRows = @ptrCast(@alignCast(context));
        const view = rows.view;
        var left = row;
        for (view.files[0..view.count], 0..) |file, i| {
            if (view.hide_tests and file.is_test) continue;
            if (left == 0) return rows.header;
            left -= 1;
            if (!file.open) continue;
            const lines = section_layout(
                view,
                @intCast(i),
                rows.g,
                rows.list_width,
                rows.left_w,
                rows.pixel,
            ).visual_total;
            if (left < lines) return rows.g.pitch + view.body.comment_height(row);
            left -= lines;
        }
        return rows.g.pitch;
    }
};
fn draw_split_pair(
    view: *DiffView,
    ctx: *Context,
    g: body_file.Geometry,
    file_index: u32,
    unit_index: u32,
    pair: SplitPair,
    y: f32,
    left_w: f32,
    divider_w: f32,
    right_w: f32,
    side_cols: u32,
    full_cols: u32,
    clip_cols: u32,
    sub_skip: u32,
    drawn_vis: u32,
    shift: f32,
) Error!f32 {
    const body = &view.body;
    if (pair.left != SplitPair.NONE and pair.left == pair.right) {
        const kind = view.rows.row(pair.left).kind;
        if (kind == .gap or kind == .note) {
            return body.draw_line(&view.rows, ctx, g, file_index, pair.left, y, .{
                .list_width = left_w + divider_w + right_w,
                .marks = view.find.marks(pair.left),
                .shift = shift,
                .wrap_cols = full_cols,
                .first_visual = sub_skip,
                .max_visual = drawn_vis,
            });
        }
    }
    const pair_h = @as(f32, @floatFromInt(drawn_vis)) * g.pitch;
    // "diff_pair_" (10) + u32 (10) + "_" (1) + u32 (10) = 31 <= 32.
    var pair_buf: [32]u8 = undefined;
    const pair_id = std.mem.print(
        &pair_buf,
        "diff_pair_{d}_{d}",
        .{ file_index, unit_index },
    ) catch unreachable;
    var tree = elements.open(ctx);
    defer tree.close();
    var pair_row = try tree.begin(ctx, div().id(pair_id).flex_row()
        .w(.{ .percent = 1 }).h(.{ .fixed = pair_h }));
    if (pair.left != SplitPair.NONE) {
        _ = try body.draw_line(&view.rows, ctx, g, file_index, pair.left, y, .{
            .marks = view.find.marks(pair.left),
            .shift = shift,
            .wrap_cols = side_cols,
            .first_visual = sub_skip,
            .max_visual = drawn_vis,
            .pad_to_visual = drawn_vis,
            .clip_cols = clip_cols,
            .width = left_w,
            .x = 0,
            .side = .old,
            .split_side_id = true,
        });
    } else {
        try pair_row.lower(ctx, div().w(.{ .fixed = left_w }).h(.{ .fixed = pair_h }).bg(.code));
    }
    if (divider_w > 0) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        var div_el = div().w(.{ .fixed = divider_w }).h(.{ .fixed = pair_h }).bg(.border);
        if (ctx.metrics.unit == .pixel) div_el = div_el.fill_override(tokens.border_soft);
        try pair_row.lower(ctx, div_el);
    }
    if (pair.right != SplitPair.NONE) {
        _ = try body.draw_line(&view.rows, ctx, g, file_index, pair.right, y, .{
            .marks = view.find.marks(pair.right),
            .shift = shift,
            .wrap_cols = side_cols,
            .first_visual = sub_skip,
            .max_visual = drawn_vis,
            .pad_to_visual = drawn_vis,
            .clip_cols = clip_cols,
            .width = right_w,
            .x = left_w + divider_w,
            .side = .new,
            .split_side_id = true,
        });
    } else {
        try pair_row.lower(ctx, div().w(.{ .fixed = right_w }).h(.{ .fixed = pair_h }).bg(.code));
    }
    pair_row.end(ctx);
    var added_h: f32 = 0;
    if (body.selection) |s| {
        const match_row = switch (s.side) {
            .old => pair.left,
            .new => pair.right,
            .stacked => SplitPair.NONE,
        };
        if (match_row != SplitPair.NONE) {
            added_h = try body.draw_comment_box(ctx, match_row);
        }
    }
    return pair_h + added_h;
}

fn draw_files(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
    options: DrawOptions,
) Error!Action {
    const code_font = options.code_font;
    const list = try ctx.make_id(@src(), .none);
    const pixel = ctx.metrics.unit == .pixel;
    const empty = options.project_open and view.count == 0 and !view.loading;
    const vbar_gutter: f32 = if (pixel and view.has_vbar and !empty)
        titan.scroll.VerticalBar.gutter_width(ctx)
    else
        0;
    const list_open = elements.open(ctx);
    const list_box = div().with_id(list).tag("diff_list").w(.grow).h(.grow).overflow_hidden();
    const column = try list_open.begin_and_close(ctx, if (vbar_gutter > 0)
        list_box.flex_row()
    else
        list_box.flex_col());
    const content: ?elements.Tree = if (vbar_gutter > 0)
        try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).overflow_hidden())
    else
        null;
    // While a load runs the toolbar spins; the source's own empty text shows after it. With
    // no load (no session yet) the panel is the session's: src/gui/app_panel.odin:192,236.
    if (empty and pixel) {
        try elements.mount(ctx, DiffView, view, render_empty);
    }
    if (view.copied != null and ctx.now_ms >= view.copied_at_ms + COPIED_MS) view.copied = null;
    if (view.copied != null) ctx.wake_at(view.copied_at_ms + COPIED_MS, @src());
    const tint = try view.reveal_tint(ctx);
    const g: body_file.Geometry = .of(ctx, code_font);
    const height = if (ctx.box_of(list)) |box| box.height else ctx.metrics.size.height;
    const visible_files = view.visible_count();
    const expected_width = if (view.tree and visible_files > 0)
        @max(0, pane_width - sizes.tree)
    else
        pane_width;
    const raw_list_width = if (ctx.box_of(list)) |box|
        if (@abs(box.width - expected_width) <= 2) box.width else expected_width
    else
        expected_width;
    const list_width = @max(0, raw_list_width - vbar_gutter);
    const divider_w: f32 = if (view.split)
        (if (pixel) @floatFromInt(ctx.metrics.border(.thin)) else 1)
    else
        0;
    const left_w: f32 = if (view.split)
        @floor(@max(0, list_width - divider_w) / 2)
    else
        list_width;
    const right_w: f32 = if (view.split) @max(0, list_width - left_w - divider_w) else 0;

    // A list that was not in the last layout has a zero box until Levi lays it out: after a
    // switch from the file tab the next frame draws its rows.
    if (!ctx.previous_ids.contains(list)) ctx.refresh(@src());
    const body = &view.body;
    if (body.selection) |s| {
        if ((s.side == .stacked) == view.split) body.clear_selection();
    }
    const list_target = ctx.target_of(list);
    const bar_id = try ctx.make_id(@src(), .none);
    const vbar_id = try ctx.make_id(@src(), .none);
    if (view.wrap) {
        view.bar_file = null;
    } else if (view.bar_file) |file| {
        if (!file_bar_eligible(view, file)) {
            view.bar_file = null;
        } else if (list_target) |target| {
            var bar = file_bar(view, file, g, left_w);
            const visible = target.clip orelse target.box;
            const hbar_box: titan.metrics.Rect = .{
                .x = visible.x,
                .y = visible.y,
                .width = @max(0, visible.width - vbar_gutter),
                .height = visible.height,
            };
            titan.components.OverlayBar.drag(&view.bar_grab, ctx, bar_id, hbar_box, &bar);
            view.files[file].scroll_x = bar.offset;
        }
    }
    // With wrap off, rows end above the sideways bar's band so the bar never covers row text.
    const rows_end = if (view.wrap)
        height
    else
        height - titan.components.OverlayBar.band_height(ctx);
    // Work backwards in section-sized steps to find the last top row that fills the list.
    var left = rows_end;
    var total: u32 = 0;
    var tail: u32 = 0;
    // The room above the last whole rows, and the height of the row that it cuts.
    var spare: f32 = 0;
    var cut_row: f32 = 0;
    for (0..view.count) |back| {
        const i: u32 = @intCast(view.count - 1 - back);
        if (view.hide_tests and view.files[i].is_test) continue;
        const n = if (view.files[i].open)
            section_layout(view, i, g, list_width, left_w, pixel).visual_total
        else
            0;
        total += 1 + n;
        if (left <= 0) continue;
        const lines: u32 = @intFromFloat(@floor(left / g.pitch));
        const used = @min(n, lines);
        tail += used;
        left -= @as(f32, @floatFromInt(used)) * g.pitch;
        if (used < n or left < sizes.row) {
            spare = left;
            cut_row = if (used < n) g.pitch else sizes.row;
            left = 0;
        } else {
            tail += 1;
            left -= sizes.row;
        }
    }
    const max_first = total -| @max(1, tail);
    const needs_vbar = pixel and max_first > 0;
    if (needs_vbar != view.has_vbar) {
        view.has_vbar = needs_vbar;
        ctx.redo_frame(@src());
    }
    // The end of the list: in pixels its last row ends at the bottom of the view, so the first
    // row can be cut.
    const end: titan.scroll.Top = if (pixel and max_first > 0 and spare > 0)
        .{ .row = total - tail - 1, .px = cut_row - spare }
    else
        .{ .row = max_first };
    const visual_rows: VisualRows = .{
        .view = view,
        .g = g,
        .list_width = list_width,
        .left_w = left_w,
        .header = sizes.row,
        .pixel = pixel,
    };
    const heights: titan.scroll.RowHeights = .{
        .context = &visual_rows,
        .height_of = VisualRows.height_of,
    };
    const end_rows = heights.rows(ctx, end);
    body.set_top(body.top(), end);
    const visible_box: ?titan.metrics.Rect = if (list_target) |target|
        target.clip orelse target.box
    else
        null;
    const hit_box: ?titan.metrics.Rect = if (visible_box) |visible| .{
        .x = visible.x,
        .y = visible.y,
        .width = @max(0, visible.width - vbar_gutter),
        .height = visible.height,
    } else null;
    if (pixel and max_first > 0) if (visible_box) |visible| {
        var vbar: titan.scroll.VerticalBar = .{
            .offset = heights.rows(ctx, body.top()),
            .view_height = @as(f32, @floatFromInt(total)) - end_rows,
            .content_height = @floatFromInt(total),
        };
        if (titan.scroll.VerticalBar.drag(&view.vbar_grab, ctx, vbar_id, visible, &vbar)) {
            body.set_top(heights.at_rows(ctx, vbar.offset), end);
        }
    };
    try body.draw_selection(ctx, if (content) |c| c.id else list, g);
    if (body.wants_copy) {
        if (body.selection) |s| try s.copy(&view.rows, ctx);
        body.wants_copy = false;
    }
    body.input(ctx, list, &view.rows, g, hit_box);
    body.apply_wheel(ctx, heights, end);
    if (body.sideways_file) |file| {
        if (!view.wrap and list_target != null) {
            var bar = file_bar(view, file, g, left_w);
            bar.clamp_offset(bar.offset + body.sideways * 2 * ctx.metrics.line);
            view.files[file].scroll_x = bar.offset;
            view.bar_file = file;
        }
        body.sideways_file = null;
        body.sideways = 0;
    }
    body.count = 0;
    body.clear_skips();
    // A find hit opens its file and marks its row (src/gui/app_diff.odin:722).
    if (view.find.take()) |hit| {
        view.set_file_open(hit.file, true);
        view.body.revealed_row = hit.row;
        view.jump = flat_index_of(view, hit.file, hit.row);
    }
    // Keep the top section in view when wrap, split, pane width, or live diff content changes.
    const next_key: LayoutKey = .{
        .width = @intFromFloat(@round(@max(0, list_width))),
        .wrap = view.wrap,
        .split = view.split,
        .pitch_bits = @bitCast(g.pitch),
        .valid = true,
    };
    const should_reanchor = view.reanchor_scroll or
        (view.layout_key.valid and !std.meta.eql(view.layout_key, next_key));
    view.reanchor_scroll = false;
    if (should_reanchor) {
        if (view.jump == null and body.first > 0) {
            if (view.scroll_anchor) |anchor| {
                if (anchor.at_end) {
                    body.set_top(end, end);
                } else if (anchor.file < view.count) {
                    const px = body.top().px;
                    const first = visual_offset_of(
                        view,
                        .{ .file = anchor.file, .row = anchor.row },
                        g,
                        list_width,
                        left_w,
                        pixel,
                    );
                    body.set_top(heights.moved(ctx, .{ .row = first, .px = px }, 0, end), end);
                }
            }
        }
    }
    view.layout_key = next_key;
    if (view.jump) |flat| {
        if (ctx.box_of(list) != null) {
            const index = if (flat_jump_target(view, flat)) |target|
                visual_offset_of(view, target, g, list_width, left_w, pixel)
            else
                flat;
            const above: u32 = @intFromFloat(@max(0, @floor(height / (3 * g.pitch))));
            body.set_top(.{ .row = index -| above }, end);
            view.jump = null;
        } else ctx.refresh(@src());
    }
    body.set_top(body.top(), end);
    const at_end = max_first > 0 and body.first == end.row and body.top().px >= end.px;
    var skip = body.first;
    // The index of the next drawn row in the list.
    var visual = body.first;
    // Part of the first row can be above the view, and part of the last row below it.
    var y: f32 = -titan.scroll.snap_pixel(body.top().px, ctx.metrics.density);
    const cut = pixel and (max_first > 0 or body.comment_open);
    const rows_box: ?elements.Tree = if (cut) rows: {
        var rows_tree = elements.open(ctx);
        break :rows try rows_tree.begin_free(ctx, div().at(@src()).flex_col()
            .w(.{ .percent = 1 }).h(.{ .fixed = @max(0, rows_end) }).overflow_y_hidden()
            .child_offset(0, y));
    } else null;
    var open_file: ?FileIndex = null;
    var anchor_set = false;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    for (view.files[0..view.count], 0..) |*file, file_index| {
        if (view.hide_tests and file.is_test) continue;
        const index: u32 = @intCast(file_index);
        const header_visible = skip == 0;
        const will_draw_header = header_visible and
            !(if (pixel) y >= rows_end else y + sizes.row > rows_end);
        const metrics_opt = if (file.open)
            section_layout(view, index, g, list_width, left_w, pixel)
        else
            null;
        const body_visible = file.open and
            (if (header_visible)
                (if (pixel) y + sizes.row < rows_end else y + sizes.row + g.pitch <= rows_end)
            else
                skip - 1 < metrics_opt.?.visual_total);
        const file_card: ?elements.Tree = if (pixel and (will_draw_header or body_visible)) fc: {
            var fc_tree = elements.open(ctx);
            break :fc try fc_tree.begin_free(ctx, div().key(index).flex_col()
                .w(.{ .percent = 1 }).bg(.code).rounded(.group)
                .border(.thin).border_color(.border).border_override(tokens.border)
                .overlay_border().overflow_hidden());
        } else null;
        defer if (file_card) |fc| fc.end(ctx);
        if (skip > 0) {
            skip -= 1;
        } else {
            if (if (pixel) y >= rows_end else y + sizes.row > rows_end) break;
            if (!anchor_set) {
                view.scroll_anchor = .{ .file = index, .row = null, .at_end = at_end };
                anchor_set = true;
            }
            const percent = if (tint) |value|
                if (@backingInt(value.file) == index) value.percent else 0
            else
                0;
            switch (try file_row(view, ctx, index, percent)) {
                .none => {},
                .changed => ctx.refresh(@src()),
                .open => open_file = @fromBackingInt(index),
            }
            body.add_skip_band(y, sizes.row);
            y += sizes.row;
            visual += 1;
        }
        if (!file.open) continue;
        const metrics = section_layout(view, index, g, list_width, left_w, pixel);
        if (skip >= metrics.visual_total) {
            skip -= metrics.visual_total;
            continue;
        }
        var unit: u32 = 0;
        var sub_skip: u32 = 0;
        if (skip > 0) {
            if (view.wrap and metrics.cum.len >= 2) {
                unit = find_unit_at_visual(metrics.cum, skip);
                sub_skip = skip - metrics.cum[unit];
            } else {
                unit = skip;
            }
            skip = 0;
        }
        const section = view.rows.section(index);
        const side_cols = if (view.wrap)
            body_file.code_columns(g, left_w, section.digits, pixel)
        else
            0;
        const full_cols = if (view.wrap)
            body_file.code_columns(g, list_width, section.digits, pixel)
        else
            0;
        const clip_cols = if (!view.wrap and view.split)
            body_file.code_columns(g, left_w, section.digits, pixel)
        else
            0;
        for (unit..metrics.unit_count) |u_idx| {
            const u: u32 = @intCast(u_idx);
            const lines_left = @max(0, rows_end - y) / g.pitch;
            const max_vis: u32 = @intFromFloat(
                if (pixel) @ceil(lines_left) else @floor(lines_left),
            );
            if (max_vis == 0) break;
            const unit_visual: u32 = if (view.wrap and u + 1 < metrics.cum.len)
                metrics.cum[u + 1] - metrics.cum[u]
            else
                1;
            const avail = unit_visual -| sub_skip;
            const drawn_vis = @min(@max(1, avail), max_vis);
            const unit_y = y;
            if (!view.split) {
                const row: u32 = section.first + u;
                if (!anchor_set) {
                    view.scroll_anchor = .{ .file = index, .row = row, .at_end = at_end };
                    anchor_set = true;
                }
                const marks = view.find.marks(row);
                y += try body.draw_line(&view.rows, ctx, g, index, row, y, .{
                    .list_width = list_width,
                    .marks = marks,
                    .shift = if (view.wrap) 0 else file.scroll_x,
                    .wrap_cols = full_cols,
                    .first_visual = sub_skip,
                    .max_visual = drawn_vis,
                });
                y += try body.draw_comment_box(ctx, row);
            } else {
                const pair = metrics.pairs[u];
                const anchor_row = if (pair.right != SplitPair.NONE) pair.right else pair.left;
                if (!anchor_set) {
                    view.scroll_anchor = .{
                        .file = index,
                        .row = if (anchor_row != SplitPair.NONE) anchor_row else null,
                        .at_end = at_end,
                    };
                    anchor_set = true;
                }
                y += try draw_split_pair(
                    view,
                    ctx,
                    g,
                    index,
                    u,
                    pair,
                    y,
                    left_w,
                    divider_w,
                    right_w,
                    side_cols,
                    full_cols,
                    clip_cols,
                    sub_skip,
                    drawn_vis,
                    if (view.wrap) 0 else file.scroll_x,
                );
            }
            const box_height = y - unit_y - @as(f32, @floatFromInt(drawn_vis)) * g.pitch;
            visual += drawn_vis;
            body.note_comment(visual - 1, box_height);
            sub_skip = 0;
        }
    }
    if (rows_box) |rows| rows.end(ctx);
    if (pixel) body.cut_hits(rows_end);
    try body.draw_hover_plus(ctx, list, g);
    if (content) |c| c.end(ctx);
    if (vbar_gutter > 0) {
        var gutter_tree = elements.open(ctx);
        defer gutter_tree.close();
        try gutter_tree.lower(ctx, div().at(@src()).w(.{ .fixed = vbar_gutter }).h(.grow));
    }
    if (!view.wrap) {
        if (list_target) |target| {
            try draw_bar(view, ctx, target, bar_id, g, left_w, vbar_gutter);
        }
    }
    if (pixel and max_first > 0) if (visible_box) |visible| {
        try titan.scroll.VerticalBar.draw(ctx, vbar_id, "diff_vbar", visible, .{
            .offset = heights.rows(ctx, body.top()),
            .view_height = @as(f32, @floatFromInt(total)) - end_rows,
            .content_height = @floatFromInt(total),
        });
    };
    column.end(ctx);
    if (ctx.box_of(list)) |area| {
        try view.find.bar(ctx, &view.rows, area);
    } else if (view.find.shown) ctx.refresh(@src());
    if (open_file) |file| return .{ .open_file = file };
    return switch (body.pick) {
        .none => .none,
        .add => .add_selection,
        .send => .send_selection,
    };
}

/// The sideways bar over the bottom of the list `target`, for the file under the pointer;
/// while no file is under it, the last one hovered or scrolled. It shows while the pointer
/// is anywhere over the list, the bar's band included.
fn draw_bar(
    view: *DiffView,
    ctx: *Context,
    target: titan.context.Target,
    bar_id: titan.Id,
    g: body_file.Geometry,
    side_width: f32,
    vbar_gutter: f32,
) Error!void {
    var hovered: ?u32 = null;
    if (ctx.hovered(target)) {
        const y = ctx.pointer_tracked(target.box).y - target.box.y;
        for (view.body.hits[0..view.body.count]) |hit| {
            if (y < hit.y or y >= hit.y + hit.height) continue;
            hovered = hit.file;
            break;
        }
    }
    if (ctx.capture != bar_id) {
        if (hovered) |file| {
            if (file_bar_eligible(view, file)) view.bar_file = file;
        }
    }
    const file = view.bar_file orelse return;
    if (!file_bar_eligible(view, file)) {
        view.bar_file = null;
        return;
    }
    const bar = file_bar(view, file, g, side_width);
    const shown = ctx.hovered(target);
    const visible = target.clip orelse target.box;
    const hbar_box: titan.metrics.Rect = .{
        .x = visible.x,
        .y = visible.y,
        .width = @max(0, visible.width - vbar_gutter),
        .height = visible.height,
    };
    try titan.components.OverlayBar.draw(ctx, bar_id, "diff_hbar", hbar_box, shown, bar);
}

fn file_bar_eligible(view: *const DiffView, index: u32) bool {
    if (index >= view.count) return false;
    const file = view.files[index];
    return file.open and !(view.hide_tests and file.is_test);
}

/// The sideways scroll of file `index`: its widest line against the code column of a list
/// `width` wide.
fn file_bar(
    view: *const DiffView,
    index: u32,
    g: body_file.Geometry,
    width: f32,
) titan.components.OverlayBar {
    const section = view.rows.section(index);
    var widest: usize = 0;
    for (section.first..section.first + section.count) |row| {
        const text = view.rows.text(@intCast(row));
        widest = @max(widest, std.unicode.utf8CountCodepoints(text) catch text.len);
    }
    const lead = g.gutter(section.digits) + g.separator + g.text_pad;
    return .{
        .offset = view.files[index].scroll_x,
        .view_width = @max(0, width - lead),
        .content_width = @as(f32, @floatFromInt(widest)) * g.advance,
    };
}

/// What a file row's tree reads, and what its controls asked for. It lives for one `mount`.
const RowPass = struct {
    view: *DiffView,
    index: u32,
    percent: u8,
    /// The box of the path and the buttons, and its width in the last frame.
    lead_id: titan.Id,
    lead_width: ?f32,
    action: RowAction = .none,
};
const RowAction = enum(u8) { none, toggle, copy, open };
const RowCx = elements.Cx(RowPass);

/// A file's row: the arrow, the status pill, the path, the copy and view buttons, and the line
/// counts at the right edge. A click on the row opens or closes its section.
fn file_row(view: *DiffView, ctx: *Context, index: u32, percent: u8) Error!enum {
    none,
    changed,
    open,
} {
    const lead_id = try ctx.make_id(@src(), .{ .number = index });
    const lead_box = ctx.box_of(lead_id);
    if (lead_box == null) ctx.refresh(@src());
    var pass: RowPass = .{
        .view = view,
        .index = index,
        .percent = percent,
        .lead_id = lead_id,
        .lead_width = if (lead_box) |box| box.width else null,
    };
    try elements.mount(ctx, RowPass, &pass, render_file_row);
    const file = &view.files[index];
    switch (pass.action) {
        .none => return .none,
        .toggle => {
            if (file.omitted) return .none;
            view.set_file_open(index, !file.open);
            view.picked_file = index;
            if (!file.open) {
                view.body.clear_selection();
                if (view.bar_file == index) view.bar_file = null;
            }
        },
        .copy => {
            try ctx.copy(view.path(index));
            view.copied = index;
            view.copied_at_ms = ctx.now_ms;
            ctx.wake_at(ctx.now_ms + COPIED_MS, @src());
        },
        .open => return .open,
    }
    return .changed;
}

fn render_file_row(pass: *RowPass, window: *elements.Window, cx: *RowCx) Element {
    const view = pass.view;
    const index = pass.index;
    const file = &view.files[index];
    const m = window.metrics_of();
    const sizes: Sizes = .of(m);
    const pixels = m.unit == .pixel;
    const theme = &window.context().options.theme;
    const tokens = titan.themes.tokens_of(theme);
    const fill: ColorToken = if (pixels) .bubble else .raised;
    var row = ListRow.new().key(index).tag(frame_tag(window, "file", index))
        .w(.{ .percent = 1 }).h(.{ .fixed = sizes.row }).px(.md).bg(fill).items_center()
        .overflow_x_hidden();
    if (!file.omitted) row = row.on_click(row_listener(cx, .toggle));
    if (pixels) {
        row = row.pr(.lg).snap_fill_origin()
            .fill_override(tokens.surface_2)
            .border(if (file.open) .thin else .none).border_color(.border_variant)
            .border_override(tokens.border_soft)
            .overlay_border()
            .border_sides(.{ .top = false, .bottom = file.open, .left = false, .right = false });
    }
    if (pass.percent > 0) {
        row = row.fill_override(titan.themes.mix(
            if (pixels) tokens.surface_2 else theme.rgba(fill),
            theme.rgba(.accent),
            pass.percent,
        ));
    }
    const copied = view.copied == index;
    const gap = if (pixels) m.gap(.sm) else 0;
    const button = sizes.row_button;
    const lead = if (file.omitted)
        div().w(.{ .fixed = sizes.row_icon })
    else
        icon_cell(pixels, titan.components.Chevron.new(file.open), sizes.row_icon);
    const name_color: ColorToken = if (file.viewed) .muted else path_color(view, index);
    const overhang = m.gap(.label_overhang);
    const path_room = if (pass.lead_width) |width|
        width - 2 * (gap + button) - overhang
    else
        null;
    const full = view.path(index);
    const path = fit_path(window, full, path_room);
    if (path.cut) row = row.tooltip(full);
    const lead_part = div().with_id(pass.lead_id).flex_row().flex_1().min_w(0).items_center()
        .child(row_path(path, name_color))
        .child(Gap.w(gap))
        .child(IconButton.row("copy", if (copied) .check else .copy, button)
            .tag(frame_tag(window, "copy", index)).selected(copied)
            .tooltip(if (copied) "Copied" else "Copy path")
            .on_click(row_listener(cx, .copy)))
        .child(Gap.w(gap))
        .child(IconButton.row("open", .file, button)
        .tag(frame_tag(window, "open", index)).tooltip("View file")
        .on_click(row_listener(cx, .open)));
    const count_gap = if (pixels) m.gap(.toolbar_pad) + overhang else 0;
    row = row
        .child(lead)
        .child(Gap.w(if (pixels) m.gap(.xs) else 0))
        .child(lead_part);
    if (file.omitted) {
        const note = if (file.binary) "Binary · patch omitted" else "Patch omitted";
        row = row.child(elements.text(note).tag(frame_tag(window, "omitted", index))
            .text_role(.small).text_color(.muted).whitespace_nowrap());
        if (file.add > 0 or file.del > 0) {
            row = row.child(Gap.w(if (pixels) m.gap(.md) else m.gap(.sm)));
        }
    }
    return row
        .child(TriStat.from_counts(view.line_counts(index), count_gap))
        .child(Gap.w(if (pixels) m.gap(.sm) else m.gap(.xs)))
        .child(status_pill.new(window.context(), file.status)
            .tag(frame_tag(window, "status", index)))
        .child(Gap.w(overhang));
}
fn row_listener(cx: *const RowCx, action: RowAction) elements.Listener {
    return cx.listener_with(row_act, @backingInt(action));
}

fn row_act(pass: *RowPass, cx: *RowCx) void {
    pass.action = @fromBackingInt(@as(u8, @intCast(cx.tag())));
}

/// The color of a file's name: its change.
fn path_color(view: *const DiffView, index: u32) ColorToken {
    return switch (view.files[index].status) {
        .added => .success,
        .deleted => .danger,
        .renamed => .warning,
        .modified => switch (view.rows.section(index).kind) {
            .added => .success,
            .deleted => .danger,
            .changed => .strong,
        },
    };
}

/// A box `width` wide with a muted icon in its middle; in a terminal at its start.
fn icon_cell(pixels: bool, icon: Element, width: f32) Element {
    const cell = div().w(.{ .fixed = width }).items_center()
        .child(icon.text_color(.muted).icon_size(.normal));
    return if (pixels) cell.justify_center() else cell;
}

/// The list's text while no file has changes.
fn render_empty(_: *DiffView, _: *elements.Window, _: *Cx) Element {
    return div().flex_col().w(.grow).h(.grow).p(.md).items_center().justify_center()
        .child(elements.text("No recorded patches.").text_color(.faint).text_role(.small));
}

/// A file row's path: its folder, then its name in the color of its change.
fn row_path(path: FitPath, color: ColorToken) Element {
    return div().flex_row().overflow_x_hidden().pr(.label_overhang)
        .child(if (path.folder.len > 0) path_text(path.folder, .muted) else .none)
        .child(path_text(path.name, color));
}

const FitPath = struct { folder: []const u8, name: []const u8, cut: bool };

/// The parts of a path that fit in `room`. The folder gives way first, then the name; a cut
/// part ends with "…". A null room is not measured yet: the path stays whole.
fn fit_path(window: *elements.Window, full: []const u8, room: ?f32) FitPath {
    const start = if (std.mem.findScalarLast(u8, full, '/')) |at| at + 1 else 0;
    const folder = full[0..start];
    const name = full[start..];
    const width = room orelse return .{ .folder = folder, .name = name, .cut = false };
    const kind: titan.metrics.LabelType = .{ .style = .body };
    const ctx = window.context();
    const name_width = ctx.metrics.text_width(ctx.label_size(kind, name).width);
    const fit_name = fit_text(window, kind, name, width);
    const fit_folder = if (folder.len == 0)
        folder
    else
        fit_text(window, kind, folder, width - name_width);
    return .{
        .folder = fit_folder,
        .name = fit_name,
        .cut = fit_folder.len != folder.len or fit_folder.ptr != folder.ptr or
            fit_name.ptr != name.ptr,
    };
}

/// `bytes`, or its head with "…" in the frame's text store.
fn fit_text(
    window: *elements.Window,
    kind: titan.metrics.LabelType,
    bytes: []const u8,
    room: f32,
) []const u8 {
    const store = window.bytes.unusedCapacitySlice();
    if (store.len < Picker.ELLIPSIS.len) return bytes;
    const made = Picker.clip_head_utf8(window.context(), kind, bytes, room, store);
    if (made.ptr == store.ptr) window.bytes.items.len += made.len;
    return made;
}

fn path_text(bytes: []const u8, color: ColorToken) Element {
    return elements.text(bytes).type_style(.body).text_color(color).whitespace_nowrap();
}

/// Builds a hierarchical pre-order folder tree from the visible files, compacting single-child
/// directory chains (`a/b` -> `"a / b"`).
/// reference: src/gui/app_panel.odin:563-670 (tree_layout, draw_tree)
const TreeBuffers = struct {
    nodes: std.ArrayList(TreeNode) = .empty,
    text: std.ArrayList(u8) = .empty,

    fn deinit(self: *TreeBuffers, gpa: std.mem.Allocator) void {
        self.nodes.deinit(gpa);
        self.text.deinit(gpa);
        self.* = .{};
    }
};

/// Builds a hierarchical pre-order folder tree from the visible files, compacting single-child
/// directory chains (`a/b` -> `"a / b"`).
/// reference: src/gui/app_panel.odin:563-670 (tree_layout, draw_tree)
fn build_tree_nodes(
    view: *const DiffView,
    gpa: std.mem.Allocator,
    out: *TreeBuffers,
) std.mem.Allocator.Error!void {
    out.nodes.clearRetainingCapacity();
    out.text.clearRetainingCapacity();
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(gpa);
    try indices.ensureTotalCapacity(gpa, view.count);
    for (0..view.count) |i_usize| {
        const i: u32 = @intCast(i_usize);
        if (view.hide_tests and view.files[i].is_test) continue;
        indices.appendAssumeCapacity(i);
    }
    if (indices.items.len == 0) return;
    // Sort indices by path lexicographically so siblings are contiguous.
    const Ctx = struct {
        v: *const DiffView,
        fn less(c: @This(), a: u32, b: u32) bool {
            return std.mem.order(u8, c.v.path(a), c.v.path(b)) == .lt;
        }
    };
    std.sort.pdq(u32, indices.items, Ctx{ .v = view }, Ctx.less);
    try build_tree_range(view, gpa, indices.items, "", 0, out);
}

fn push_tree_text(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    s: []const u8,
) std.mem.Allocator.Error!struct { start: u32, len: u32 } {
    const start: u32 = @intCast(buf.items.len);
    try buf.appendSlice(gpa, s);
    return .{ .start = start, .len = @intCast(s.len) };
}

fn build_tree_range(
    view: *const DiffView,
    gpa: std.mem.Allocator,
    indices: []const u32,
    prefix: []const u8,
    depth: u8,
    out: *TreeBuffers,
) std.mem.Allocator.Error!void {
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
        var comp_buf: [SINGLE_PATH_BYTES_MAX]u8 = undefined;
        var comp_len: usize = 0;
        const init_copy = @min(seg.len - 1, comp_buf.len);
        @memcpy(comp_buf[0..init_copy], seg[0..init_copy]);
        comp_len = init_copy;

        var next_prefix_buf: [SINGLE_PATH_BYTES_MAX]u8 = undefined;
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
        if (out.nodes.items.len < TREE_NODES_MAX) {
            const dir_path = next_prefix_buf[0 .. next_prefix_len - 1];
            const p_ref = try push_tree_text(gpa, &out.text, dir_path);
            const n_ref = try push_tree_text(gpa, &out.text, comp_buf[0..comp_len]);
            try out.nodes.append(gpa, .{
                .is_dir = true,
                .depth = depth,
                .file_index = 0,
                .path_start = p_ref.start,
                .path_len = p_ref.len,
                .name_start = n_ref.start,
                .name_len = n_ref.len,
            });
        }
        try build_tree_range(
            view,
            gpa,
            indices[i..j],
            next_prefix_buf[0..next_prefix_len],
            depth +| 1,
            out,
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
        if (out.nodes.items.len >= TREE_NODES_MAX) break;
        const p_ref = try push_tree_text(gpa, &out.text, full);
        const n_ref = try push_tree_text(gpa, &out.text, rel);
        try out.nodes.append(gpa, .{
            .is_dir = false,
            .depth = depth,
            .file_index = file_idx,
            .path_start = p_ref.start,
            .path_len = p_ref.len,
            .name_start = n_ref.start,
            .name_len = n_ref.len,
        });
    }
}

/// The hierarchical file tree beside the list: `Files N` + folder fold button, then folder and
/// file rows with icons, counts, status badge (`A`/`M`/`D`/`R`/`U`), and path tooltips.
/// reference: src/gui/app_panel.odin:563-688 (tree_layout, draw_tree, file_status)
fn draw_tree(view: *DiffView, ctx: *Context, sizes: Sizes) Error!void {
    var tree_bufs: TreeBuffers = .{};
    defer tree_bufs.deinit(view.gpa);
    build_tree_nodes(view, view.gpa, &tree_bufs) catch return;
    const nodes = tree_bufs.nodes.items;
    const text_slice = tree_bufs.text.items;

    var has_dirs = false;
    var any_dir_open = false;
    for (nodes) |node| {
        if (!node.is_dir) continue;
        has_dirs = true;
        if (!view.is_dir_folded(text_slice[node.path_start..][0..node.path_len])) {
            any_dir_open = true;
        }
    }

    var pass: TreePass = .{
        .view = view,
        .nodes = nodes,
        .text = text_slice,
        .sizes = sizes,
        .has_dirs = has_dirs,
        .any_dir_open = any_dir_open,
    };
    try elements.mount(ctx, TreePass, &pass, render_tree);
}
const TreePass = struct {
    view: *DiffView,
    nodes: []const TreeNode,
    text: []const u8,
    sizes: Sizes,
    has_dirs: bool,
    any_dir_open: bool,
};
const TreeCx = elements.Cx(TreePass);

/// reference: src/gui/app_panel.odin:570-583 tree_layout: "Files", spacer, count, fold all;
/// then a row per folder and file.
fn render_tree(pass: *TreePass, window: *elements.Window, cx: *TreeCx) Element {
    const view = pass.view;
    const m = window.metrics_of();
    const pixels = m.unit == .pixel;
    var head = div().flex_row().w(.grow).gap(.sm).items_center()
        .child(elements.text("Files").text_color(.strong).whitespace_nowrap())
        .child(div().flex_1())
        .child(cx.fmt("{d}", .{view.visible_count()}).text_role(.small)
        .text_color(.faint_text).whitespace_nowrap());
    if (pass.has_dirs) {
        const fold_icon: Icon = if (pass.any_dir_open) .collapse_all else .expand_all;
        const tip = if (pass.any_dir_open) "Collapse all folders" else "Expand all folders";
        head = head.child(IconButton.fixed("tree_folds", fold_icon, pass.sizes.tool_button)
            .tag("tree_folds").no_tab_stop().accessible_label(tip).tooltip(tip)
            .on_click(cx.listener(fold_all)));
    }
    var column = div().tag("files_tree").flex_col().w(.{ .fixed = pass.sizes.tree }).h(.grow)
        .p(.md).py(.sm).border(.thin)
        .border_sides(.{ .right = false, .top = false, .bottom = false })
        .overflow_x_hidden().child(head);
    const scale = if (pixels) m.line / PIXEL_LINE else 1;
    const ctx = window.context();
    const gap = m.gap(.xs);
    // The names have the width of the column without its insets and its left border.
    const row_width = pass.sizes.tree - 2 * m.gap(.md) - scale;
    const small: titan.metrics.LabelType = .{ .role = .small };
    const mono: titan.metrics.LabelType = .{ .role = .mono };
    var closed_depth: ?u8 = null;
    for (pass.nodes, 0..) |node, node_i| {
        if (closed_depth) |cd| {
            if (node.depth > cd) continue;
            closed_depth = null;
        }
        const node_path = pass.text[node.path_start..][0..node.path_len];
        const node_name = pass.text[node.name_start..][0..node.name_len];
        const shut = node.is_dir and view.is_dir_folded(node_path);
        if (shut) closed_depth = node.depth;
        const index: u32 = @intCast(node_i);
        const tag = if (node.is_dir)
            frame_tag(window, "tree_dir", index)
        else
            frame_tag(window, "tree", node.file_index);
        const picked = !node.is_dir and view.picked_file == node.file_index;
        var row = div().key(index).tag(tag).flex_row().w(.grow).gap(.xs).items_center()
            .bg(if (picked) .selection else .none).rounded(.inner).overflow_x_hidden()
            .on_click(cx.listener_with(tree_pick, index));
        var room = row_width;
        if (node.depth > 0) {
            const indent = if (pixels)
                @as(f32, @floatFromInt(@min(node.depth, 8))) * TREE_INDENT_PX * scale
            else
                @as(f32, @floatFromInt(@min(node.depth, 4)));
            row = row.child(Gap.w(indent));
            room -= indent + gap;
        }
        if (node.is_dir) {
            const chevron = if (pixels)
                titan.command.IconSize.small.pixels(.chevron_down) * scale
            else
                1;
            const shown = fit_text(window, small, node_name, room - chevron - gap);
            if (shown.ptr != node_name.ptr) row = row.tooltip(node_path);
            row = row.child(titan.components.Chevron.new(!shut).text_role(.small).text_color(.faint)
                .icon_size(.small))
                .child(elements.text(shown).text_role(.small).text_color(.muted)
                .whitespace_nowrap());
        } else {
            const file = view.files[node.file_index];
            const badge = file_status(file);
            // An empty label: the row keeps its gap where the file icon goes.
            if (pixels) row = row.child(elements.text("").text_role(.small));
            // tree_line_counts (:674): the counts, or none when the file has no line counts.
            var add_buffer: [COUNT_BYTES_MAX]u8 = undefined;
            var mod_buffer: [COUNT_BYTES_MAX]u8 = undefined;
            var del_buffer: [COUNT_BYTES_MAX]u8 = undefined;
            var counts_buffer: [3 * COUNT_BYTES_MAX + 4]u8 = undefined;
            const lines = view.line_counts(node.file_index);
            const add_text = DiffStat.compact_count(&add_buffer, lines.add);
            const del_text = DiffStat.compact_count(&del_buffer, lines.del);
            const counts_text = if (lines.mod > 0)
                std.mem.print(&counts_buffer, "+{s} ~{s} -{s}", .{
                    add_text,
                    DiffStat.compact_count(&mod_buffer, lines.mod),
                    del_text,
                }) catch unreachable
            else if (lines.total() > 0)
                std.mem.print(&counts_buffer, "+{s} -{s}", .{ add_text, del_text }) catch
                    unreachable
            else
                "";
            const counts = if (counts_text.len > 0)
                cx.fmt("{s}", .{counts_text}).text_role(.mono).text_color(.muted)
                    .whitespace_nowrap()
            else
                Element.none;
            // The spacer and the letter always follow the name; the icon slot leads it.
            room -= m.text_width(ctx.label_size(mono, badge.letter).width) + 2 * gap;
            if (pixels) room -= gap;
            if (counts_text.len > 0) {
                room -= m.text_width(ctx.label_size(mono, counts_text).width) + gap;
            }
            const shown = fit_text(window, small, node_name, room);
            row = row.tooltip(node_path)
                .child(elements.text(shown).text_role(.small).text_color(badge.color)
                    .whitespace_nowrap())
                .child(div().flex_1())
                .child(counts)
                .child(elements.text(badge.letter).text_role(.mono).text_color(badge.color)
                .whitespace_nowrap());
        }
        column = column.child(row);
    }
    return column;
}

fn fold_all(pass: *TreePass, cx: *TreeCx) void {
    for (pass.nodes) |node| {
        if (!node.is_dir) continue;
        const path = pass.text[node.path_start..][0..node.path_len];
        pass.view.set_dir_folded(path, pass.any_dir_open);
    }
    cx.window.context().refresh(@src());
}

/// A folder row opens or shuts it; a file row (draw_tree :591) scrolls the list to its
/// section.
fn tree_pick(pass: *TreePass, cx: *TreeCx) void {
    const node = pass.nodes[cx.tag()];
    const view = pass.view;
    if (node.is_dir) {
        const path = pass.text[node.path_start..][0..node.path_len];
        view.set_dir_folded(path, !view.is_dir_folded(path));
    } else {
        view.picked_file = node.file_index;
        view.jump_to(node.file_index);
    }
    cx.window.context().refresh(@src());
}

/// `name_N` in the frame's text store: a tag that lives until the tree is lowered.
fn frame_tag(window: *elements.Window, name: []const u8, n: u32) []const u8 {
    const made = std.mem.print(window.bytes.unusedCapacitySlice(), "{s}_{d}", .{ name, n }) catch
        return name;
    window.bytes.items.len += made.len;
    return made;
}

/// The label of the source on the picker. Reference: source_label, src/gui/app_diff.odin:356;
/// the texts are the i18n EN keys named on each row (src/i18n/i18n.odin:1511-1523).
fn source_label(buffer: []u8, view: *const DiffView) []const u8 {
    assert(buffer.len >= SOURCE_LABEL_BYTES_MAX);
    // A subagent's Branch source names its worktree (app_diff.odin:357-361).
    if (view.pick == .changes and view.subagent.active) return branch_row_label(view).?;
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

/// The picker's row of the Branch source: a subagent's names its worktree; null when the view
/// has neither a subagent nor a repository (src/gui/app_diff.odin:357-361 and 393).
fn branch_row_label(view: *const DiffView) ?[]const u8 {
    if (view.subagent.active) {
        return if (view.subagent.shared) "Shared worktree changes" else "Worktree changes";
    }
    if (view.no_git) return null;
    return "Changes";
}

/// The open source picker under its button: Changes (vs the base branch), All recorded edits,
/// Uncommitted, Last run, Runs ▸ (every turn with changes, newest first; the submenu opens on
/// hover). True: the user picked a source. Reference: diff_menu, src/gui/app_diff.odin:376.
/// Commits ▸ needs wire data that the client does not have yet.
fn source_menu(view: *DiffView, ctx: *Context, turns: []const TurnRef) Error!bool {
    if (!view.source_menu) return false;
    const Item = titan.Menu.Item;
    const Entry = struct { pick: Pick, turn: u32 = 0 };
    var items: [titan.Menu.ITEMS_MAX]Item = undefined;
    var entries: [titan.Menu.ITEMS_MAX]Entry = undefined;
    var labels: [TURNS_MAX][SOURCE_LABEL_BYTES_MAX]u8 = undefined;
    var tags: [TURNS_MAX][TAG_BYTES_MAX]u8 = undefined;
    var count: u32 = 0;
    const repo = !view.no_git;
    const pick = view.pick;
    if (branch_row_label(view)) |label| {
        items[count] = .{ .label = label, .tag = "source_changes", .kind = .{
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
    if (repo and !view.subagent.active) {
        items[count] = .{ .label = "Uncommitted", .tag = "source_uncommitted", .kind = .{
            .radio = pick == .uncommitted,
        } };
        entries[count] = .{ .pick = .uncommitted };
        count += 1;
    }
    if (turns.len > 0 and !view.subagent.active) {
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
    const result = try titan.Menu.new().tag("source_menu")
        .show(ctx, @src(), anchor, &view.source_menu, items[0..count]);
    const index = result.picked orelse return false;
    assert(index < count);
    view.pick = entries[index].pick;
    view.turn = entries[index].turn;
    return true;
}

/// The open base branch picker under the `base` button (`app_panel.odin:704`).
fn base_menu(view: *DiffView, ctx: *Context) Error!bool {
    if (!view.base_menu) return false;
    const Item = titan.Menu.Item;
    const defaults = [_][]const u8{ "HEAD", "main", "master" };
    var candidates: [6][]const u8 = undefined;
    var count: usize = 0;
    const cur = view.base();
    for (defaults) |cand| {
        candidates[count] = cand;
        count += 1;
    }
    const extra = [_][]const u8{ cur, view.subagent.base() };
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
    const result = try titan.Menu.new().tag("base_menu")
        .show(ctx, @src(), view.base_button, &view.base_menu, items[0..count]);
    const picked = result.picked orelse return false;
    if (picked >= count) return false;
    view.set_base(candidates[picked]);
    return true;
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
    return IconButton.button(ctx, src, icon, .{
        .tag = tag,
        .accessible_label = switch (icon) {
            .chevron_left => "Scroll tabs left",
            .chevron_right => "Scroll tabs right",
            .expand => "Maximize panel",
            .plus => "Add view",
            else => "",
        },
        .shape = .fixed,
        .side = size,
        .tab = false,
        .on = on,
        .disabled = disabled,
    });
}

test "diff view: only the revealed file pulses until its deadline" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var view: DiffView = .{ .gpa = gpa };
    defer view.clear();
    try view.load(&.{ .{ .path = "a" }, .{ .path = "b" } }, "main", "");
    const chip = titan.id.make(.none, @src(), .none);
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

// reference: src/gui/app_diff_test.odin:134
test "diff view: compact counts" {
    var buffer: [COUNT_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("999", DiffStat.compact_count(&buffer, 999));
    try std.testing.expectEqualStrings("1k", DiffStat.compact_count(&buffer, 1000));
    try std.testing.expectEqualStrings("1.2k", DiffStat.compact_count(&buffer, 1234));
    try std.testing.expectEqualStrings("12k", DiffStat.compact_count(&buffer, 12_345));
    try std.testing.expectEqualStrings("3.4m", DiffStat.compact_count(&buffer, 3_400_000));
    try std.testing.expectEqualStrings("5b", DiffStat.compact_count(&buffer, 5_000_000_000));
    try std.testing.expectEqualStrings("1200b", DiffStat.compact_count(&buffer, 1_200_000_000_000));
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
test "diff view: file_status badges, test-file filter, subagent toolbar width, and folder tree" {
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
    try std.testing.expectEqual(titan.command.ColorToken.success, file_status(f_add).color);
    try std.testing.expectEqualStrings("M", file_status(f_mod).letter);
    try std.testing.expectEqual(.accent_text, file_status(f_mod).color);
    try std.testing.expectEqualStrings("D", file_status(f_del).letter);
    try std.testing.expectEqual(titan.command.ColorToken.danger, file_status(f_del).color);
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

    var tree_bufs: TreeBuffers = .{};
    defer tree_bufs.deinit(std.testing.allocator);
    try build_tree_nodes(&view, std.testing.allocator, &tree_bufs);
    try std.testing.expectEqual(@as(usize, 2), tree_bufs.nodes.items.len);
    const n0 = tree_bufs.nodes.items[0];
    const n1 = tree_bufs.nodes.items[1];
    try std.testing.expect(n0.is_dir);
    const dir_path = tree_bufs.text.items[n0.path_start..][0..n0.path_len];
    try std.testing.expectEqualStrings("src/gui", dir_path);
    try std.testing.expect(!n1.is_dir);
    const file_name = tree_bufs.text.items[n1.name_start..][0..n1.name_len];
    try std.testing.expectEqualStrings("app_panel.zig", file_name);
    view.subagent.set(true, "/repo/.ymir/worktrees/w1", "main", false, false);
    try std.testing.expect(view.subagent.active);
    try std.testing.expectEqualStrings("/repo/.ymir/worktrees/w1", view.subagent.worktree());
    try std.testing.expectEqualStrings("main", view.subagent.base());
    const ctx = try Context.create(std.testing.allocator, .{});
    defer ctx.destroy(std.testing.allocator);
    var events: titan.event.EventList = .{};
    var measure = struct {
        pub fn measure_text(
            _: *@This(),
            _: titan.metrics.TextRole,
            bytes: []const u8,
        ) titan.metrics.Size {
            return .{ .width = @floatFromInt(bytes.len * 8), .height = 16 };
        }
    }{};
    try titan.context.begin(ctx, .{
        .metrics = .pixels(.{ .width = 800, .height = 600 }, 1),
        .events = &events,
        .measure = .of(&measure),
    });
    defer titan.context.cancel(ctx);
    try std.testing.expect(Picker.chrome_width(ctx) > 0);
}

// reference: src/gui/app_subagent_git_test.odin:135 (source_label(.Branch) of a shared subagent);
// the picker row is source_label(.Branch) when repo or a subagent (src/gui/app_diff.odin:393)
test "diff view: a subagent's picker row names its worktree" {
    var view: DiffView = .{ .gpa = std.testing.allocator };
    defer view.clear();
    view.no_git = true;
    try std.testing.expectEqual(null, branch_row_label(&view));
    view.subagent.set(true, "/shared", "base", true, false);
    try std.testing.expectEqualStrings("Shared worktree changes", branch_row_label(&view).?);
    view.subagent.set(true, "/repo/.ymir/worktrees/w1", "main", false, false);
    try std.testing.expectEqualStrings("Worktree changes", branch_row_label(&view).?);
    view.no_git = false;
    view.subagent.active = false;
    try std.testing.expectEqualStrings("Changes", branch_row_label(&view).?);
}

test "diff view: omitted files draw rows with counts, note, and aligned columns" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result: wire.VcsDiffResult = .{
        .diff = "diff --git a/src/a.zig b/src/a.zig\n--- a/src/a.zig\n+++ b/src/a.zig\n" ++
            "@@ -1 +1,2 @@\n-old\n+new1\n+new2\n",
        .files = &.{
            .{ .path = "src/a.zig", .status = .modified, .added = 2, .deleted = 1 },
        },
        .omitted = &.{
            .{ .path = "src/big.zig", .added = 1200, .removed = 400 },
            .{ .path = "assets/bin.dat", .binary = true },
        },
        .truncated = true,
    };
    const parsed = try ymir_client.diff.files_from_result(arena.allocator(), result, FILES_MAX);
    var view: DiffView = .{ .gpa = gpa };
    defer view.clear();
    try view.load_ordered(parsed.files, "main", "HEAD");
    view.truncated = result.truncated or parsed.truncated;

    try std.testing.expectEqual(3, view.count);
    try std.testing.expectEqual(1202, view.totals().add);
    try std.testing.expectEqual(401, view.totals().del);
    try std.testing.expect(view.files[0].open);
    try std.testing.expect(!view.files[1].open);
    try std.testing.expect(!view.files[2].open);
    try std.testing.expect(view.any_open());

    const Screen = struct {
        v: *DiffView,
        pub fn run(self: *@This(), ctx: *Context) !void {
            _ = try draw(self.v, ctx, false, null, .{
                .width = ctx.metrics.size.width,
                .code_font = 13,
            });
        }
    };
    for ([2]f32{ 480, 960 }) |width| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = width, .height = 400 }, 1));
        defer t.deinit();
        var screen: Screen = .{ .v = &view };
        _ = try t.settle(ctx, &screen);
        ctx.refresh(@src());
        _ = try t.settle(ctx, &screen);

        const rec = t.recorded();
        try std.testing.expect(ctx.find_tag("diff_truncated") != null);
        const r0 = ctx.box_of(ctx.find_tag("file_0") orelse return error.TagNotFound).?;
        const r1 = ctx.box_of(ctx.find_tag("file_1") orelse return error.TagNotFound).?;
        const r2 = ctx.box_of(ctx.find_tag("file_2") orelse return error.TagNotFound).?;
        // D3 & D4: rows share x/width and stack without overlap.
        try std.testing.expect(@abs(r0.x - r1.x) <= 1 and @abs(r1.x - r2.x) <= 1);
        try std.testing.expect(@abs(r0.width - r1.width) <= 1 and @abs(r1.width - r2.width) <= 1);
        try std.testing.expect(@abs((r0.x + r0.width) - (r1.x + r1.width)) <= 1);
        try std.testing.expect(@abs((r1.x + r1.width) - (r2.x + r2.width)) <= 1);
        try std.testing.expect(r1.y >= r0.y + r0.height);
        try std.testing.expect(r2.y >= r1.y + r1.height);
        // Normal row has no omitted tag; omitted rows have omitted note tags and text.
        try std.testing.expectEqual(null, ctx.find_tag("omitted_0"));
        try std.testing.expect(ctx.find_tag("omitted_1") != null);
        try std.testing.expect(ctx.find_tag("omitted_2") != null);
        try std.testing.expect(std.mem.find(u8, rec, "\"Patch omitted\"") != null);
        try std.testing.expect(std.mem.find(u8, rec, "\"Binary · patch omitted\"") != null);
        try std.testing.expect(std.mem.find(u8, rec, "\"+1.2k\"") != null);
        try std.testing.expect(std.mem.find(u8, rec, "\"-400\"") != null);
    }
}

test "diff view: file header controls keep clicks while code drags still cross the header" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var view: DiffView = .{ .gpa = gpa };
    defer view.clear();
    const patch_text = "@@ -1 +1 @@\n-old line\n+new line\n";
    try view.load(&.{
        .{ .path = "a.zig", .patch = patch_text },
        .{ .path = "b.zig", .patch = patch_text },
    }, "feat", "main");
    const Screen = struct {
        v: *DiffView,
        opened: ?FileIndex = null,
        pub fn run(self: *@This(), c: *Context) Error!void {
            const action = try draw(self.v, c, false, null, .{
                .width = c.metrics.size.width,
                .code_font = @import("../../layouts/shell/spacing.zig").CODE_FONT_DEFAULT,
            });
            switch (action) {
                .open_file => |file| self.opened = file,
                else => {},
            }
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 480 }, 1));
    defer t.deinit();
    var screen: Screen = .{ .v = &view };
    _ = try t.settle(ctx, &screen);

    // 1) Clicking open_0 on the first file header opens file 0 without starting selection.
    try t.click_tag(ctx, "open_0");
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(@as(?FileIndex, @fromBackingInt(0)), screen.opened);
    try testing.expect(view.body.selection == null);

    // 2) Clicking copy_0 copies file 0's path without starting selection.
    try t.click_tag(ctx, "copy_0");
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(@as(?u32, 0), view.copied);
    try testing.expect(view.body.selection == null);

    // 3) Clicking open_1 on a middle file header (between two open files) opens file 1.
    screen.opened = null;
    try t.click_tag(ctx, "open_1");
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(@as(?FileIndex, @fromBackingInt(1)), screen.opened);
    try testing.expect(view.body.selection == null);

    // 4) Dragging from a code line up onto file_0's header extends selection to start of row 0
    //    and does not toggle the file closed.
    const list_box = ctx.box_of(ctx.find_tag("diff_list") orelse return error.TagNotFound).?;
    const hdr0 = ctx.box_of(ctx.find_tag("file_0") orelse return error.TagNotFound).?;
    try testing.expect(view.body.count >= 2);
    const hit1 = view.body.hits[1];
    const start_pt: titan.event.Point = .{
        .x = list_box.x + hit1.text_x + 24,
        .y = list_box.y + hit1.y + 8,
    };
    const over_hdr: titan.event.Point = .{
        .x = hdr0.x + hdr0.width - 12,
        .y = hdr0.y + hdr0.height / 2,
    };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start_pt } });
    try t.push(.{ .motion = .{ .position = over_hdr, .button = .left } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = over_hdr } });
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.files[0].open);
    try testing.expect(view.body.selection != null);
    try testing.expectEqual(@as(u32, 0), view.body.selection.?.end.row);
    try testing.expectEqual(@as(u32, 0), view.body.selection.?.end.byte);

    // 5) Clicking the file_0 header row toggles it closed, then open again.
    try t.click(over_hdr);
    _ = try t.settle(ctx, &screen);
    try testing.expect(!view.files[0].open);
    try t.click(over_hdr);
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.files[0].open);
}

test "diff view: uncapped >256 files load cleanly and build folder tree without TooManyFiles" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const count: usize = 300;
    var inputs = try gpa.alloc(FileInput, count);
    defer gpa.free(inputs);
    var path_names = try gpa.alloc([]u8, count);
    defer {
        for (path_names) |p| gpa.free(p);
        gpa.free(path_names);
    }
    for (0..count) |i| {
        path_names[i] = try std.fmt.allocPrint(gpa, "pkg_{d}/file_{d}.zig", .{ i / 20, i });
        inputs[i] = .{
            .path = path_names[i],
            .add = 2,
            .del = 1,
            .patch = "@@ -1,1 +1,2 @@\n-old\n+new1\n+new2\n",
        };
    }

    var view: DiffView = .{ .gpa = gpa };
    defer view.deinit();
    try view.load(inputs, "feat/big", "main");
    try testing.expectEqual(@as(u32, count), view.count);
    try testing.expectEqual(@as(u64, count * 2), view.totals().add);
    try testing.expectEqual(@as(u64, count), view.totals().del);

    var tree_bufs: TreeBuffers = .{};
    defer tree_bufs.deinit(gpa);
    try build_tree_nodes(&view, gpa, &tree_bufs);
    try testing.expect(tree_bufs.nodes.items.len > count);
}

test "diff view: viewed key, toolbar progress, reload hash tracking, and v/n/p keys" {
    const testing = std.testing;
    const gpa = testing.allocator;

    const files = [_]FileInput{
        .{ .path = "a.zig", .add = 1, .del = 0, .patch = "@@ -1,1 +1,2 @@\n a\n+b\n" },
        .{ .path = "b.zig", .add = 1, .del = 0, .patch = "@@ -1,1 +1,2 @@\n c\n+d\n" },
        .{ .path = "c.zig", .add = 1, .del = 0, .patch = "@@ -1,1 +1,2 @@\n e\n+f\n" },
    };

    var view: DiffView = .{ .gpa = gpa };
    defer view.deinit();
    try view.load(&files, "feat", "main");
    try testing.expectEqual(@as(u32, 0), view.viewed_counts().viewed);
    try testing.expectEqual(@as(u32, 3), view.viewed_counts().total);

    // `v` marks file 0 viewed and collapses it.
    try testing.expect(view.handle_viewed_key(.{
        .code = .codepoint,
        .codepoint = 'v',
        .action = .press,
    }));
    try testing.expect(view.files[0].viewed);
    try testing.expect(!view.files[0].open);
    try testing.expectEqual(@as(u32, 1), view.viewed_counts().viewed);

    // `n` jumps to next unviewed (file 1), then `n` again to file 2, then `p` back to file 1.
    try testing.expect(view.handle_viewed_key(.{
        .code = .codepoint,
        .codepoint = 'n',
        .action = .press,
    }));
    try testing.expectEqual(@as(?u32, 1), view.picked_file);
    try testing.expect(view.handle_viewed_key(.{
        .code = .codepoint,
        .codepoint = 'n',
        .action = .press,
    }));
    try testing.expectEqual(@as(?u32, 2), view.picked_file);
    try testing.expect(view.handle_viewed_key(.{
        .code = .codepoint,
        .codepoint = 'p',
        .action = .press,
    }));
    try testing.expectEqual(@as(?u32, 1), view.picked_file);

    // Reloading keeps viewed state for unchanged file 0 and resets if patch changes.
    var updated = files;
    updated[1].patch = "@@ -1,1 +1,2 @@\n c\n+d_changed\n";
    try view.set_viewed(1, true);
    try view.load(&updated, "feat", "main");
    try testing.expect(view.files[0].viewed);
    try testing.expect(!view.files[1].viewed);

    // Headless render: the toolbar shows `N / M viewed`; `v` marks the picked file.
    const Screen = struct {
        v: *DiffView,
        pub fn run(self: *@This(), ctx: *Context) Error!void {
            _ = try draw(self.v, ctx, false, null, .{
                .width = ctx.metrics.size.width,
                .code_font = 13,
            });
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    var screen: Screen = .{ .v = &view };
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("diff_viewed_progress") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "1 / 3 viewed") != null);

    view.picked_file = 1;
    try testing.expect(view.handle_viewed_key(.{
        .code = .codepoint,
        .codepoint = 'v',
        .action = .press,
    }));
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.files[1].viewed);
    try testing.expect(std.mem.find(u8, t.recorded(), "2 / 3 viewed") != null);
}

test "diff view: clicking and dragging vertical scrollbar scrolls without selecting text" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var patch_buf: std.Io.Writer.Allocating = .init(gpa);
    defer patch_buf.deinit();
    try patch_buf.writer.writeAll("@@ -1,40 +1,40 @@\n");
    for (1..41) |n| {
        try patch_buf.writer.print(" line {d} of diff content for vertical scrollbar\n", .{n});
    }
    const items = [_]FileInput{.{
        .path = "src/long.zig",
        .add = 0,
        .del = 0,
        .patch = patch_buf.written(),
    }};
    var view: DiffView = .{ .gpa = gpa };
    defer view.deinit();
    try view.load(&items, "feat", "main");

    const Screen = struct {
        v: *DiffView,
        pub fn run(self: *@This(), ctx: *Context) Error!void {
            _ = try draw(self.v, ctx, false, null, .{
                .width = ctx.metrics.size.width,
                .code_font = 13,
            });
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 240 }, 1));
    defer t.deinit();
    var screen: Screen = .{ .v = &view };
    _ = try t.settle(ctx, &screen);

    const vbar_box = ctx.box_of(ctx.find_tag("diff_vbar") orelse return error.TagNotFound).?;
    const list_box = ctx.box_of(ctx.find_tag("diff_list") orelse return error.TagNotFound).?;
    try testing.expectEqual(@as(u32, 0), view.body.first);

    // Drag thumb downward: scrolls diff without creating a text selection.
    const start_pt = vbar_box.center();
    const end_pt: titan.event.Point = .{ .x = start_pt.x, .y = list_box.y + list_box.height - 16 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start_pt } });
    try t.push(.{ .motion = .{ .position = end_pt, .button = .left } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end_pt } });
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.body.first > 0);
    try testing.expect(view.body.selection == null);
}

test "diff view: live reload preserves open files, scroll, picked file, and valid selection" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var big_patch: std.ArrayList(u8) = .empty;
    defer big_patch.deinit(gpa);
    try big_patch.appendSlice(gpa, "@@ -0,0 +1,420 @@\n");
    for (0..420) |i| {
        try big_patch.print(gpa, "+const line_{d}: u32 = {d};\n", .{ i, i });
    }
    const small_patch = "@@ -1,2 +1,3 @@\n alpha\n+beta\n gamma\n";

    var view: DiffView = .{ .gpa = gpa };
    defer view.deinit();

    // Large diff (>400 lines) defaults collapsed; user opens one file and selects lines in it.
    try view.load_ordered(&.{
        .{ .path = "src/big.zig", .patch = big_patch.items, .add = 420 },
        .{ .path = "src/target.zig", .patch = small_patch, .add = 1 },
    }, "feat", "main");
    try testing.expect(!view.files[0].open);
    try testing.expect(!view.files[1].open);

    view.set_file_open(1, true);
    view.picked_file = 1;
    view.body.first = 2;
    const sec = view.rows.section(1);
    view.body.selection = .{
        .file = 1,
        .anchor = .{ .row = sec.first, .byte = 0 },
        .end = .{ .row = sec.first + 1, .byte = 0 },
        .side = .new,
        .lines = true,
        .dragging = false,
    };

    // Live edit adds another file before target.zig and modifies target.zig:
    // target.zig stays open, picked_file follows its new index, and selection remaps cleanly.
    const edited_patch = "@@ -1,2 +1,4 @@\n alpha\n+beta\n+delta\n gamma\n";
    try view.load_ordered(&.{
        .{ .path = "src/a_new.zig", .patch = small_patch, .add = 1 },
        .{ .path = "src/big.zig", .patch = big_patch.items, .add = 420 },
        .{ .path = "src/target.zig", .patch = edited_patch, .add = 2 },
    }, "feat", "main");
    try testing.expect(!view.files[0].open);
    try testing.expect(!view.files[1].open);
    try testing.expect(view.files[2].open);
    const new_sec = view.rows.section(2);
    const restored_sel = view.body.selection orelse return error.SelectionLost;
    try testing.expectEqual(@as(u32, 2), restored_sel.file);
    try testing.expectEqual(new_sec.first, restored_sel.anchor.row);
    try testing.expectEqual(new_sec.first + 1, restored_sel.end.row);
    var keep: PanelKeep = .{};
    view.save_keep(&keep, 0, 0);
    var other: DiffView = .{ .gpa = gpa };
    defer other.deinit();
    try other.load_ordered(&.{
        .{ .path = "src/big.zig", .patch = big_patch.items, .add = 420 },
        .{ .path = "src/target.zig", .patch = edited_patch, .add = 2 },
    }, "feat", "main");
    other.put_keep(&keep);
    try testing.expect(!other.files[0].open);
    try testing.expect(other.files[1].open);
}

test "diff view: a reload drops a selection that its new text does not hold" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const full = "@@ -1,2 +1,3 @@\n alpha\n+const value = 17;\n gamma\n";
    const blank = "@@ -1,2 +1,3 @@\n alpha\n+\n gamma\n";
    const wide = "@@ -1,2 +1,3 @@\n alpha\n+const value = \u{e9}\u{e9}\u{e9};\n gamma\n";
    const gap = "@@ -1 +1 @@\n alpha\n@@ -40 +40 @@\n omega\n";
    const Case = struct { patch: []const u8, lines: bool, kept: bool };
    const cases = [_]Case{
        .{ .patch = full, .lines = false, .kept = true },
        .{ .patch = blank, .lines = false, .kept = false },
        .{ .patch = wide, .lines = false, .kept = false },
        .{ .patch = blank, .lines = true, .kept = true },
        .{ .patch = gap, .lines = true, .kept = false },
    };
    for (cases) |case| {
        var view: DiffView = .{ .gpa = gpa };
        defer view.deinit();
        try view.load_ordered(&.{.{ .path = "a.zig", .patch = full, .add = 1 }}, "feat", "main");
        try testing.expectEqualStrings("const value = 17;", view.rows.original(1));
        view.body.selection = .{
            .file = 0,
            .anchor = .{ .row = 1, .byte = 0 },
            .end = .{ .row = 1, .byte = 17 },
            .lines = case.lines,
            .dragging = false,
        };
        var keep: PanelKeep = .{};
        view.save_keep(&keep, 0, 0);

        const next = [_]FileInput{.{ .path = "a.zig", .patch = case.patch, .add = 1 }};
        try view.load_ordered(&next, "feat", "main");
        try testing.expectEqual(case.kept, view.body.selection != null);

        var other: DiffView = .{ .gpa = gpa };
        defer other.deinit();
        try other.load_ordered(&next, "feat", "main");
        other.put_keep(&keep);
        try testing.expectEqual(case.kept, other.body.selection != null);

        // The source has no file now: the kept rows do not exist.
        try other.load_ordered(&.{}, "feat", "main");
        other.put_keep(&keep);
        try testing.expect(other.body.selection == null);
    }
}

test "diff view: latched default_open does not collapse files when live edits cross 400 lines" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const small_patch = "@@ -1,2 +1,3 @@\n alpha\n+beta\n gamma\n";
    var big_patch: std.ArrayList(u8) = .empty;
    defer big_patch.deinit(gpa);
    try big_patch.appendSlice(gpa, "@@ -0,0 +1,420 @@\n");
    for (0..420) |i| {
        try big_patch.print(gpa, "+const line_{d}: u32 = {d};\n", .{ i, i });
    }

    var view: DiffView = .{ .gpa = gpa };
    defer view.deinit();
    try view.load_ordered(&.{
        .{ .path = "src/small.zig", .patch = small_patch, .add = 1 },
    }, "feat", "main");
    try testing.expect(view.files[0].open);

    // A live edit adds >400 lines on the same source: untouched files stay open.
    try view.load_ordered(&.{
        .{ .path = "src/small.zig", .patch = small_patch, .add = 1 },
        .{ .path = "src/big.zig", .patch = big_patch.items, .add = 420 },
    }, "feat", "main");
    try testing.expect(view.files[0].open);
    try testing.expect(view.files[1].open);
}

test {
    _ = git_panel;
    _ = jj_panel;
    _ = @import("../source_control/git_panel_test.zig");
    _ = @import("../source_control/jj_panel_test.zig");
    _ = @import("diff_toolbar_test.zig");
    _ = @import("diff_wrap_test.zig");
}
test "diff view: a long path keeps the header buttons and the tree counts in the pane" {
    const gpa = std.testing.allocator;
    const name = "component_registry_generated_with_a_very_long_name_that_does_not_fit.zig";
    var view: DiffView = .{ .gpa = gpa, .tree = true };
    defer view.clear();
    try view.load(&.{.{
        .path = "src/a/very/long/folder/path/" ++ name,
        .add = 1,
        .del = 1,
        .patch = "@@ -1 +1 @@\n-old\n+new\n",
    }}, "feat", "main");
    const Screen = struct {
        v: *DiffView,
        pub fn run(self: *@This(), c: *Context) Error!void {
            _ = try draw(self.v, c, false, null, .{
                .width = c.metrics.size.width,
                .code_font = 13,
            });
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer t.deinit();
    var screen: Screen = .{ .v = &view };
    _ = try t.settle(ctx, &screen);
    const row = ctx.box_of(ctx.find_tag("file_0") orelse return error.TagNotFound).?;
    for ([_][]const u8{ "status_0", "copy_0", "open_0" }) |tag| {
        const box = ctx.box_of(ctx.find_tag(tag) orelse return error.TagNotFound).?;
        try std.testing.expect(box.width > 0);
        try std.testing.expect(box.x + box.width <= row.x + row.width);
    }
    const tree = ctx.box_of(ctx.find_tag("files_tree") orelse return error.TagNotFound).?;
    const node = ctx.box_of(ctx.find_tag("tree_0") orelse return error.TagNotFound).?;
    try std.testing.expect(node.x + node.width <= tree.x + tree.width);
    // The whole name is not drawn: the tree and the header both end their cut in "…".
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"" ++ name ++ "\"") == null);
    try std.testing.expect(std.mem.find(u8, t.recorded(), "\"+0 ~1 -0\"") != null);
}
test "diff view: a file header is read-only and counts a replaced line once" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var view: DiffView = .{ .gpa = gpa };
    defer view.deinit();
    try view.load(&.{
        .{
            .path = "src/a.zig",
            .add = 5,
            .del = 2,
            // Two blocks: one replaced line and three new lines, then one more replaced line.
            .patch = "@@ -1,3 +1,6 @@\n-old\n+new\n+one\n+two\n+three\n same\n-x\n+y\n",
        },
        .{ .path = "src/b.zig", .add = 1, .patch = "@@ -0,0 +1 @@\n+b\n", .status = .added },
        .{ .path = "src/c.zig", .del = 1, .patch = "@@ -1 +0,0 @@\n-c\n", .status = .deleted },
    }, "feat", "main");
    try testing.expectEqual(TriStat.Counts{ .add = 3, .mod = 2, .del = 0 }, view.line_counts(0));
    try testing.expectEqual(TriStat.Counts{ .add = 1, .mod = 0, .del = 0 }, view.line_counts(1));
    try testing.expectEqual(TriStat.Counts{ .add = 0, .mod = 0, .del = 1 }, view.line_counts(2));

    const Screen = struct {
        v: *DiffView,
        pub fn run(self: *@This(), c: *Context) Error!void {
            _ = try draw(self.v, c, false, null, .{
                .width = c.metrics.size.width,
                .code_font = 13,
            });
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    var screen: Screen = .{ .v = &view };
    _ = try t.settle(ctx, &screen);

    var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
    for (0..3) |index| {
        const row_tag = try std.mem.print(&tag_buffer, "file_{d}", .{index});
        var end = ctx.box_of(ctx.find_tag(row_tag) orelse return error.TagNotFound).?.x;
        for ([_][]const u8{ "copy", "open", "status" }) |part| {
            const tag = try std.mem.print(&tag_buffer, "{s}_{d}", .{ part, index });
            const box = ctx.box_of(ctx.find_tag(tag) orelse return error.TagNotFound).?;
            try testing.expect(box.width > 0 and box.x > end);
            end = box.x + box.width;
        }
        for ([_][]const u8{ "viewed", "stage", "unstage", "discard" }) |part| {
            const tag = try std.mem.print(&tag_buffer, "{s}_{d}", .{ part, index });
            try testing.expectEqual(null, ctx.find_tag(tag));
        }
    }
    const recorded = t.recorded();
    for ([_][]const u8{ "\"M\"", "\"A\"", "\"D\"", "\"+3\"", "\"~2\"" }) |text| {
        try testing.expect(std.mem.find(u8, recorded, text) != null);
    }
}
