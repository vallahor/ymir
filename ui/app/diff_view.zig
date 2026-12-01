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

pub const LoadError = patch.LoadError || error{ TooManyFiles, PathsTooLong, BranchTooLong };

/// A changed file as the data gives it.
pub const FileInput = @import("ymir_client").diff.FileInput;
const TurnRef = @import("ymir_client").diff.TurnRef;
const TURNS_MAX = @import("ymir_client").diff.TURNS_MAX;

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
    add: u32,
    del: u32,
    /// Its section is open: the arrow points down.
    open: bool,
};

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
pub const Surface = enum(u8) { diff, files, plan, nets, pulls };
pub const LauncherChoice = enum(u8) { diff, files, plan, nets, pulls, terminal };
const TerminalTabs = @import("TerminalTabs.zig");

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
    surface: Surface = .diff,
    launcher_choice: ?LauncherChoice = null,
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
    jump: ?u32 = null,
    launcher: Launcher = .closed,
    worker_menu_owner: ymui.Id = .none,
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
    tree: bool = false,
    /// The toolbar's controls, kept while its retained view replays: their tooltips.
    tool_ids: std.enums.EnumArray(Tool, ymui.Id) = .initFill(.none),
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
        for (files) |file| bytes += file.path.len;
        if (bytes > PATH_BYTES_MAX) return error.PathsTooLong;
        try view.rows.load(view.gpa, files);
        view.find.invalidate();
        view.source = .git;
        view.jump = null;
        view.body = .{};
        view.paths_len = 0;
        for (files, 0..) |file, index| {
            const start = view.paths_len;
            @memcpy(view.paths[start..][0..file.path.len], file.path);
            view.paths_len += @intCast(file.path.len);
            view.files[index] = .{
                .icon = .from_path(file.path),
                .path_start = start,
                .path_len = @intCast(file.path.len),
                .add = file.add,
                .del = file.del,
                .open = true,
            };
        }
        view.count = @intCast(files.len);
        @memcpy(view.head_bytes[0..head_name.len], head_name);
        view.head_len = @intCast(head_name.len);
        @memcpy(view.base_bytes[0..base_name.len], base_name);
        view.base_len = @intCast(base_name.len);
        view.copied = null;
        view.reveal = null;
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
        return true;
    }

    /// Scroll the list so that the file's header row is a third down the view.
    pub fn jump_to(view: *DiffView, file: u32) void {
        assert(file < view.count);
        var first: u32 = 0;
        for (view.files[0..file], 0..) |other, i| {
            first += 1;
            if (other.open) first += view.rows.section(@intCast(i)).count;
        }
        view.jump = first;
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

    /// The added and the removed lines of all the files.
    pub fn totals(view: *const DiffView) struct { add: u64, del: u64 } {
        var add: u64 = 0;
        var del: u64 = 0;
        for (view.files[0..view.count]) |file| {
            add += file.add;
            del += file.del;
        }
        return .{ .add = add, .del = del };
    }

    /// One section is open: the toolbar offers Collapse all, else Expand all.
    pub fn any_open(view: *const DiffView) bool {
        for (view.files[0..view.count]) |file| {
            if (file.open) return true;
        }
        return false;
    }
};

/// A toolbar control with a tooltip.
const Tool = enum { source, counts, refresh, all, stacked, split, wrap, ws, tree };

/// The tooltip of a toolbar control in the view's state: the EN strings of the reference
/// (src/gui/app_panel.odin:346 toolbar_items, :405 toolbar_views).
fn tool_tip(view: *const DiffView, control: Tool) []const u8 {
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
        .tree => if (view.tree) "Hide file tree" else "Show file tree",
    };
}

/// The hovered control's tooltip, also while the toolbar's view replays.
fn tool_tips(view: *const DiffView, ctx: *Context) Error!void {
    for (std.enums.values(Tool)) |control| {
        const id = view.tool_ids.get(control);
        if (id != .none) try ymui.tooltip(ctx, id, tool_tip(view, control), .below);
    }
}

pub const DrawOptions = struct {
    width: f32,
    code_font: i32,
    project_open: bool = false,
    terminals: ?*TerminalTabs = null,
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
    const action = try panel_strip(view, ctx, sizes, maxed, null, options.terminals);
    if (ctx.metrics.unit == .pixel) try frame_layout.body_begin(ctx, @src());
    if (try draw_toolbar(view, ctx, sizes, pane_width, width)) ctx.refresh(@src());
    if (try source_menu(view, ctx, options.turns)) view.wants_refresh = true;
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
    const files_action: Action = if (view.source == .recorded and view.count == 0) empty: {
        _ = try ymui.column_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
            .padding_x = .md,
            .gap = .sm,
        });
        const icon: Icon = .file_diff;
        _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = .faint });
        _ = try ymui.label(ctx, @src(), "No recorded patches.", .{
            .role = .small,
            .color = .faint,
        });
        ymui.column_end(ctx);
        break :empty .none;
    } else try draw_files(view, ctx, sizes, options);
    if (view.tree and view.count > 0) try draw_tree(view, ctx, sizes);
    ymui.row_end(ctx);
    if (ctx.metrics.unit == .pixel) ymui.column_end(ctx);
    ymui.column_end(ctx);
    if (view.wants_refresh) {
        view.wants_refresh = false;
        return .refresh;
    }
    return if (action == .none) files_action else action;
}

fn strip_begin(ctx: *Context, sizes: Sizes, tag: []const u8) Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = tag,
        .width = .grow,
        .height = .{ .fixed = sizes.strip },
        .fill = if (ctx.metrics.unit == .pixel) .background else .none,
        .align_y = .end,
    });
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = sizes.tab_height },
        .gap = .tab_gap,
    });
}

fn strip_end(ctx: *Context) void {
    ymui.row_end(ctx);
    ymui.row_end(ctx);
}

const PanelTab = enum { panel_tab, open_file_tab };

fn tab_begin(
    ctx: *Context,
    sizes: Sizes,
    tab: PanelTab,
    insets: ymui.element.Insets,
) Error!ymui.Id {
    const id = try ymui.row_begin(ctx, @src(), .{
        .tag = @tagName(tab),
        .height = .{ .fixed = sizes.tab_height },
        .insets = insets,
        .square_bottom = ctx.metrics.unit == .pixel,
        .join = if (ctx.metrics.unit == .pixel) .flush_left else .none,
        .fill = if (ctx.metrics.unit == .pixel) ctx.options.theme.panel_fill else .raised,
        .radius = .round,
        .align_y = .center,
    });
    const inset = switch (tab) {
        .panel_tab => sizes.tab_pad,
        .open_file_tab => @max(sizes.tab_pad, ctx.text_advance(.small, " ") + 1),
    };
    try space(ctx, @src(), inset);
    return id;
}

const TabAction = enum { none, select, close, pin };
const CenterTab = struct {
    id: ymui.Id,
    tag: []const u8,
    label: []const u8,
    worker: bool = false,
    pinned: bool = false,
    icon_color: ColorToken = .muted,
    active: bool,
    underlined: bool = false,
};

/// The hit box stays the full height, even when its background is the shorter hover pill.
fn center_tab(view: *DiffView, ctx: *Context, sizes: Sizes, tab: CenterTab) Error!TabAction {
    const id = tab.id;
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null, .click = false });
    try ymui.element.box_open(ctx, id, .{
        .tag = tab.tag,
        .height = .{ .fixed = sizes.tab_height },
        .direction = .column,
        .fill = if (tab.active)
            if (ctx.metrics.unit == .pixel) ctx.options.theme.panel_fill else .surface
        else
            .none,
        .radius = .round,
        .square_bottom = true,
        .join = if (!tab.active) .none else if (!tab.worker) .flush_left else .curved,
    });
    _ = try ymui.box_begin(ctx, @src(), .{ .height = .{ .fixed = sizes.hover_top } });
    ymui.box_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{
        .height = .{ .fixed = sizes.hover_height },
        .fill = if (!tab.active and hit.hovered) .hover else .none,
        .radius = .inner,
        .align_y = .center,
    });
    try space(ctx, @src(), sizes.tab_pad);
    if (tab.worker) {
        _ = try ymui.label(ctx, @src(), Icon.square.glyph(), .{
            .icon = .square,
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
    _ = try ymui.label(ctx, @src(), tab.label, .{
        .role = .small,
        .color = if (tab.active) .text else .muted,
        .wrap = .none,
    });
    var closed = false;
    if (tab.worker) {
        try space(ctx, @src(), sizes.tab_gap);
        closed = try square(ctx, @src(), .close, sizes.tab_close, false, false, "worker_close");
    }
    try space(ctx, @src(), if (tab.worker) sizes.tab_pad / 2 else sizes.tab_pad);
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
        const selected = if (tab.worker)
            ymui.drag.source(ctx, @src(), target, .tab, .horizontal)
        else
            ymui.element.clicked(ctx, @src(), target);
        if (selected) return .select;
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
    const main = try center_tab(view, ctx, sizes, .{
        .id = try ctx.make_id(@src(), .none),
        .tag = "main_tab",
        .label = "Main",
        .active = active == null,
        .underlined = underlined,
    });
    if (main == .select and active != null) {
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
        const result = try center_tab(view, ctx, sizes, .{
            .id = ids[i],
            .tag = std.mem.print(&buf, "worker_tab_{d}", .{worker}) catch unreachable,
            .label = app.worker_tab_label(worker),
            .active = active == worker,
            .worker = true,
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
    const base = try tab_begin(ctx, sizes, .panel_tab, .{ .top = .xs, .bottom = .tab_gap });
    const icon: Icon = switch (view.surface) {
        .diff => .file_diff,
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
        .files => "Files",
        .plan => "Plan",
        .pulls => "Pull requests",
        .nets => "Nets",
    };
    const opened = if (files) |state| state.open_path() else null;
    if (opened != null or view.pull_tab != null) {
        if (try ymui.button(ctx, @src(), title, .{
            .style = .subtle,
            .tag = "files_back",
            .role = .small,
        })) {
            if (files) |state| state.open_len = 0;
            view.pull_tab = null;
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
        _ = try tab_begin(ctx, sizes, .open_file_tab, .{ .top = .xs, .bottom = .tab_gap });
        _ = try ymui.label(ctx, @src(), std.fs.path.basenamePosix(name), .{
            .color = .text,
            .role = .small,
            .type_style = .caption,
            .wrap = .none,
        });
        ymui.row_end(ctx);
    }
    if (terminals) |tabs| {
        if (tabs.selected != null and action != .close) {
            if (ctx.target_of(base)) |target| {
                if (ymui.element.clicked(ctx, @src(), target)) {
                    tabs.selected = null;
                    ctx.refresh(@src());
                }
            }
        }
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
        view.surface = .files;
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    const plan_picked = try ymui.component.menu_item(ctx, @src(), "Plan", "P", .{
        .tag = "view_plan",
        .icon = .list_todo,
        .selected = view.launcher_choice == .plan,
    });
    if (plan_picked) {
        view.surface = .plan;
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    const nets_picked = try ymui.component.menu_item(ctx, @src(), "Nets", "N", .{
        .tag = "view_nets",
        .icon = .layers,
        .selected = view.launcher_choice == .nets,
    });
    if (nets_picked) {
        view.surface = .nets;
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    const pulls_picked = ctx.metrics.unit == .pixel and try ymui.component.menu_item(
        ctx,
        @src(),
        "Pull requests",
        "L",
        .{
            .tag = "view_pulls",
            .icon = .git_pull_request,
            .selected = view.launcher_choice == .pulls,
        },
    );
    if (pulls_picked) {
        view.surface = .pulls;
        view.pull_tab = null;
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
                view.terminal_requested = true;
                view.launcher = .closed;
                ctx.refresh(@src());
            }
        }
        if (picked or files_picked or plan_picked or nets_picked or pulls_picked) tabs.selected = null;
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
        view.surface = .diff;
        view.launcher = .closed;
        ctx.refresh(@src());
    }
    return picked or files_picked or nets_picked or pulls_picked;
}

/// Draws the toolbar; true when a toggle changed the view.
fn draw_toolbar(
    view: *DiffView,
    ctx: *Context,
    sizes: Sizes,
    pane_width: f32,
    width: f32,
) Error!bool {
    const before: [5]bool = .{ view.split, view.wrap, view.whitespace, view.tree, view.any_open() };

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
    const totals = view.totals();
    var label_buffer: [SOURCE_LABEL_BYTES_MAX]u8 = undefined;
    const source = source_label(&label_buffer, view.pick, view.turn);
    const key = view_key.hash(.{ .toolbar = .{
        .source = source,
        .width = width,
        .narrow = pane_width <= sizes.narrow,
        .head = view.head(),
        .base = view.base(),
        .has_files = view.count > 0,
        .added = totals.add,
        .deleted = totals.del,
        .controls = before,
        .spin_ms = if (view.loading) ctx.now_ms else 0,
    } });
    if (try ymui.view.begin(ctx, @src(), key)) {
        defer ymui.view.end(ctx);
        const picker = try label_button(ctx, @src(), sizes, "source", source, .ui);
        view.source_button = picker.id;
        view.tool_ids.set(.source, picker.id);
        view.tool_ids.set(.counts, .none);
        if (picker.fired) {
            view.source_menu = !view.source_menu;
            ctx.refresh(@src());
        }
        if (view.head_len > 0) try draw_branches(view, ctx, sizes, pane_width);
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
        const refresh = if (view.loading)
            try square_with(ctx, @src(), .none, .loader_circle, .medium, button, .{
                .tag = "refresh",
                .spin = true,
            })
        else
            try tool(ctx, @src(), .refresh, button, false, false, "refresh");
        ids.set(.refresh, refresh.id);
        view.wants_refresh = refresh.fired;
        ids.set(.all, .none);
        if (view.count > 0) {
            const open = view.any_open();
            const icon: Icon = if (open) .collapse_all else .expand_all;
            const all = try tool(ctx, @src(), icon, sizes.tool_button, false, false, "all");
            ids.set(.all, all.id);
            if (all.fired) {
                for (view.files[0..view.count]) |*file| file.open = !open;
                view.body.clear_selection();
            }
        }
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "views",
            .padding = .xs,
            .gap = .xs,
            .fill = .background,
            .radius = .card,
            .align_y = .center,
        });
        const segment = sizes.segment;
        const stacked = try tool(ctx, @src(), .stacked, segment, !view.split, false, "stacked");
        ids.set(.stacked, stacked.id);
        if (stacked.fired) view.split = false;
        const split = try tool(ctx, @src(), .split, sizes.segment, view.split, false, "split");
        ids.set(.split, split.id);
        if (split.fired) view.split = true;
        ymui.row_end(ctx);
        const wrap = try tool(ctx, @src(), .wrap, sizes.tool_button, view.wrap, false, "wrap");
        ids.set(.wrap, wrap.id);
        if (wrap.fired) view.wrap = !view.wrap;
        // Whitespace is a Git flag of the Branch source: recorded patches are what they are.
        const branch = view.pick == .changes;
        const ws_on = !view.whitespace and branch;
        const ws = try tool(ctx, @src(), .whitespace, sizes.tool_button, ws_on, !branch, "ws");
        ids.set(.ws, ws.id);
        if (ws.fired) view.whitespace = !view.whitespace;
        const tree = try tool(ctx, @src(), .tree, sizes.tool_button, view.tree, false, "tree");
        ids.set(.tree, tree.id);
        if (tree.fired) view.tree = !view.tree;
    } else {
        ymui.row_end(ctx);
        try tool_tips(view, ctx);
        return false;
    }
    ymui.row_end(ctx);
    try tool_tips(view, ctx);
    const after: [5]bool = .{ view.split, view.wrap, view.whitespace, view.tree, view.any_open() };
    return !std.meta.eql(before, after);
}

/// `head → base`: the head branch (dim, cut at `head_max`), an arrow ("vs" in a narrow pane)
/// and the base branch's picker.
fn draw_branches(view: *const DiffView, ctx: *Context, sizes: Sizes, pane_width: f32) Error!void {
    const label = ctx.label_size(.{ .role = .small, .style = .caption }, view.head());
    const head = ctx.metrics.text_width(label.width);
    const head_width = @min(head + ctx.metrics.gap(.label_overhang), sizes.head_max);
    _ = try ymui.box_begin(ctx, @src(), .{
        .tag = "head",
        .width = .{ .fixed = head_width },
        .clip_x = true,
    });
    _ = try ymui.label(ctx, @src(), view.head(), .{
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
    _ = (try label_button(ctx, @src(), sizes, "base", view.base(), .small)).fired;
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
    if (options.project_open and view.count == 0 and ctx.metrics.unit == .pixel) {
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
    const color: ColorToken = switch (view.rows.section(index).kind) {
        .added => .success,
        .deleted => .danger,
        .changed => .strong,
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
    try ymui.spacer(ctx, @src(), .none);
    const overhang = ctx.metrics.gap(.label_overhang);
    const gap = if (pixels) ctx.metrics.gap(.toolbar_pad) + overhang else 0;
    try counts(ctx, file.add, file.del, gap);
    try space(ctx, @src(), overhang);
    ymui.box_end(ctx);
    // The row takes the press after its buttons: a press on a button is the button's.
    const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab = null });
    if (hit.clicked and !copy_clicked and !open_clicked) {
        file.open = !file.open;
        if (!file.open) view.body.clear_selection();
    }
    if (open_clicked) return .open;
    return if (hit.clicked or copy_clicked) .changed else .none;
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

/// The file tree beside the list: `Files N`, then the file names.
fn draw_tree(view: *DiffView, ctx: *Context, sizes: Sizes) Error!void {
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
    // reference: src/gui/app_panel.odin:563 tree_layout: "Files", a spacer, the count.
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    _ = try ymui.label(ctx, @src(), "Files", .{ .color = .strong, .wrap = .none });
    try ymui.spacer(ctx, @src(), .none);
    var count_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    const count_text = std.mem.print(&count_buffer, "{d}", .{view.count}) catch unreachable;
    _ = try ymui.label(ctx, @src(), count_text, .{
        .role = .small,
        .color = .faint_text,
        .wrap = .none,
    });
    ymui.row_end(ctx);
    for (0..view.count) |index_usize| {
        const index: u32 = @intCast(index_usize);
        const full = view.path(index);
        const cut = std.mem.findScalarLast(u8, full, '/');
        const name = if (cut) |at| full[at + 1 ..] else full;
        const file = view.files[index];
        var tag_buffer: [TAG_BYTES_MAX]u8 = undefined;
        const row = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .tag = std.mem.print(&tag_buffer, "tree_{d}", .{index}) catch unreachable,
            .width = .grow,
            .gap = .sm,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), name, .{ .role = .small, .wrap = .none });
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
        ymui.row_end(ctx);
        // draw_tree (:591): a file row scrolls the list to its section; again on a second click.
        const hit = try ymui.element.interact(ctx, @src(), row, .{ .tab = null });
        if (hit.clicked) {
            view.jump_to(index);
            ctx.refresh(@src());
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
fn source_label(buffer: []u8, pick: Pick, turn: u32) []const u8 {
    assert(buffer.len >= SOURCE_LABEL_BYTES_MAX);
    return switch (pick) {
        .uncommitted => "Uncommitted", // tab_uncommitted
        .changes => "Changes", // diff_changes
        .last => "Last run", // diff_last
        .turn => std.mem.print(buffer, "Turn {d}", .{turn}) catch unreachable, // diff_turn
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
        items[count] = .{ .label = "Changes", .tag = "source_changes", .kind = .{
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
    if (repo) {
        items[count] = .{ .label = "Uncommitted", .tag = "source_uncommitted", .kind = .{
            .radio = pick == .uncommitted,
        } };
        entries[count] = .{ .pick = .uncommitted };
        count += 1;
    }
    if (turns.len > 0) {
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
